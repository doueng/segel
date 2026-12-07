;; Generative properties of segel's xdg_popup handling (T363), on a live
;; headless segel with real Wayland clients (test/positioner_client.c).
;;
;; Each case is a random tree of 1-4 popups on window A, tiled beside window
;; B: every popup has a random parent (A or an earlier popup), a random anchor
;; rect inside its parent, size, anchor, gravity, constraint adjustment bits
;; and offset. The client opens them one by one. Then:
;;
;;   mapped       every popup is configured and draws, and segel counts them all
;;   placed       an axis with no adjustment bits keeps the position and size
;;                the positioner asks for; an axis the popup already fits on
;;                keeps its position; an axis that may slide or resize ends on
;;                the output when the popup fits it; only a resize may change
;;                the size
;;   on top       each popup shows its own colour where no other popup covers
;;                it, over its parent and over window B
;;   dismissed    the case ends by closing the popups (children first) or by
;;                focusing B, which dismisses every popup of A (popup_done to
;;                each); either way segel holds no popup and no grab after
;;
;; Then, once: unmapping A dismisses its popups.
;;
;;   segel --headless-eval '(load-file "test/popup_props.clj")'
;;
;; POSITIONER_CLIENT (default build/positioner_client), PROPS_N (default 40)
;; cases, PROPS_SEED (default 363). Exits 1 on a failure, after test.check
;; shrinks it to a smallest tree. PROPS_CASE='{:popups [...] :end :close}'
;; replays one printed case and shows the client's log.
(ns popup-props
  (:require [babashka.fs :as fs]
            [babashka.process :as p]
            [clojure.string :as str]
            [clojure.test.check :as tc]
            [clojure.test.check.generators :as gen]
            [clojure.test.check.properties :as prop]
            [segel.core :as core]
            [segel.default :as defaults]
            [segel.main :as vm]))

(def client-bin (or (System/getenv "POSITIONER_CLIENT") "build/positioner_client"))
(def n-tests (parse-long (or (System/getenv "PROPS_N") "40")))
(def seed (parse-long (or (System/getenv "PROPS_SEED") "363")))
(def out-dir (str (fs/create-temp-dir {:prefix "segel-popup-props-"})))

(alter-var-root #'defaults/spawn! (constantly (fn [& _] nil)))

(def clients (atom []))

(defn drain!
  "Read what each client has written so far, without blocking: a reader
  thread would not run while this one pumps segel."
  []
  (doseq [{:keys [rdr lines]} @clients]
    (while (.ready rdr)
      (swap! lines conj (.readLine rdr)))))

(defn step! []
  (doseq [ev (core/step! 2)] (vm/handle-event! ev))
  (drain!))

(defn pump! [ms]
  (let [d (+ (System/currentTimeMillis) ms)]
    (loop []
      (step!)
      (when (< (System/currentTimeMillis) d) (recur)))))

(def env {"WAYLAND_DISPLAY" (core/socket-name) "SEGEL_SOCKET" (core/ipc-path)})

;; ------------------------------------------------------------------ clients

(defn spawn-client [title]
  (let [proc (p/process [client-bin title] {:extra-env env :err :inherit})
        lines (atom [])
        w (java.io.BufferedWriter. (java.io.OutputStreamWriter. (:in proc)))
        rdr (java.io.BufferedReader. (java.io.InputStreamReader. (:out proc)))]
    (let [c {:proc proc :lines lines :title title :rdr rdr
             :send! (fn [s] (.write w (str s "\n")) (.flush w))}]
      (swap! clients conj c)
      c)))

(defn wait-line
  "Pump until client C has logged a line matching RE after index FROM; the
  match or nil."
  [c re from ms]
  (let [d (+ (System/currentTimeMillis) ms)]
    (loop []
      (step!)
      (or (some #(re-matches re %) (drop from @(:lines c)))
          (when (< (System/currentTimeMillis) d) (recur))))))

(defn window-of [c]
  (let [id (some #(when (= (:title c) (:title %)) (:id %)) (vm/windows))]
    (some #(when (= id (:id %)) %) (core/scene-windows))))

(defn popup-state
  "segel's {:popups :grab}, nil on a segel without it (before T343)."
  []
  (some-> (ns-resolve 'segel.core 'popup-state) deref (apply [])))

(def pixel-checks (atom 0))

;; ------------------------------------------------------------------ positioner

(defn axis-anchor [a [left? right?] pos len]
  (cond (left? a) pos (right? a) (+ pos len) :else (+ pos (quot len 2))))

;; xdg_positioner anchor/gravity: 1 top 2 bottom 3 left 4 right 5 top_left
;; 6 bottom_left 7 top_right 8 bottom_right, 0 none (centre).
(def xs [#{3 5 6} #{4 7 8}])
(def ys [#{1 5 7} #{2 6 8}])

(defn unconstrained
  "Where the positioner puts the popup, relative to its parent's geometry."
  [{:keys [ax ay aw ah w h anchor gravity ox oy]}]
  (let [px (axis-anchor anchor xs ax aw)
        py (axis-anchor anchor ys ay ah)
        x (cond ((first xs) gravity) (- px w) ((second xs) gravity) px :else (- px (quot w 2)))
        y (cond ((first ys) gravity) (- py h) ((second ys) gravity) py :else (- py (quot h 2)))]
    [(+ x ox) (+ y oy) w h]))

(def slide-x 1) (def slide-y 2) (def flip-x 4) (def flip-y 8) (def resize-x 16) (def resize-y 32)
(defn bit? [adj b] (pos? (bit-and adj b)))

;; ------------------------------------------------------------------ generators

(def gen-popup
  (gen/hash-map :parent-pick gen/nat
                :fx (gen/choose 0 99) :fy (gen/choose 0 99)
                :fw (gen/choose 1 100) :fh (gen/choose 1 100)
                :w (gen/frequency [[3 (gen/choose 8 400)] [1 (gen/choose 400 1200)]])
                :h (gen/frequency [[3 (gen/choose 8 300)] [1 (gen/choose 300 900)]])
                :anchor (gen/choose 0 8) :gravity (gen/choose 0 8)
                :adj (gen/frequency [[2 (gen/return 0)] [1 (gen/return 63)] [4 (gen/choose 0 63)]])
                :ox (gen/choose -40 40) :oy (gen/choose -40 40)))

(def gen-case
  (gen/hash-map :popups (gen/vector gen-popup 1 4)
                :end (gen/elements [:close :focus-away])))

;; ------------------------------------------------------------------ one case

(def a (atom nil))
(def b (atom nil))

(defn screenshot []
  (let [path (str out-dir "/shot.ppm")]
    (core/screenshot! path) (core/render-now!) (pump! 120)
    (let [bs (fs/read-all-bytes path)
          [toks end] (loop [i 0 toks [] cur ""]
                       (let [ch (char (bit-and 0xff (aget bs i)))]
                         (if (Character/isWhitespace ch)
                           (let [toks (if (seq cur) (conj toks cur) toks)]
                             (if (= 4 (count toks)) [toks (inc i)] (recur (inc i) toks "")))
                           (recur (inc i) toks (str cur ch)))))]
      {:w (parse-long (nth toks 1)) :h (parse-long (nth toks 2)) :px bs :off end})))

(defn rgb-at [{:keys [w px off]} x y]
  (let [i (+ off (* 3 (+ x (* y w))))]
    (mapv #(bit-and 0xff (aget px (+ i %))) [0 1 2])))

(def colours [[255 0 0] [0 255 0] [0 0 255] [255 255 0] [255 0 255] [0 255 255]
              [255 128 0] [128 0 255] [0 255 128] [0 128 255] [255 0 128] [128 255 0]])
(defn colour-of [id] (nth colours (mod id 12)))
(defn near? [c1 c2] (every? (fn [[p q]] (<= (Math/abs (- p q)) 40)) (map vector c1 c2)))

(defn inside? [[x y w h] [px py]] (and (<= x px) (< px (+ x w)) (<= y py) (< py (+ y h))))

(defn run-case
  "Open CASE's popups on A; return {:problems [...]} after closing them."
  [{:keys [popups end]}]
  (let [c @a
        send! (:send! c)
        win (window-of c)
        [ow oh] (core/output-size)
        problems (atom [])
        bad! (fn [& xs] (swap! problems conj (vec xs)))
        placed (atom {})] ; id -> {:abs [x y w h] :rel [..] :spec ..}
    (vm/focus! (:id win))
    (pump! 60)
    (doseq [[i spec] (map-indexed vector popups)
            :let [id (inc i)
                  parents (into [0] (keys @placed))
                  parent (nth parents (mod (:parent-pick spec) (count parents)))
                  [pw ph] (if (zero? parent) [(:w win) (:h win)] (drop 2 (:rel (@placed parent))))
                  ax (quot (* (:fx spec) pw) 100) ay (quot (* (:fy spec) ph) 100)
                  aw (max 1 (quot (* (:fw spec) (- pw ax)) 100)) ah (max 1 (quot (* (:fh spec) (- ph ay)) 100))
                  pos (merge spec {:ax ax :ay ay :aw aw :ah ah})
                  from (count @(:lines c))]]
      (send! (str/join " " (into ["popup" id parent ax ay aw ah] (map pos [:w :h :anchor :gravity :adj :ox :oy]))))
      (if-let [[_ x y w h] (wait-line c (re-pattern (str "configure " id " (-?\\d+) (-?\\d+) (\\d+) (\\d+)")) from 2000)]
        (let [rel (mapv parse-long [x y w h])
              [bx by] (if (zero? parent) [(:x win) (:y win)] (take 2 (:abs (@placed parent))))
              abs [(+ bx (rel 0)) (+ by (rel 1)) (rel 2) (rel 3)]]
          (swap! placed assoc id {:abs abs :rel rel :pos pos :parent parent :parent-abs [bx by]})
          (when-not (wait-line c (re-pattern (str "mapped " id " .*")) from 2000)
            (bad! :not-mapped id)))
        (bad! :not-configured id pos)))
    (pump! 200)
    (let [n (count @placed)
          st (popup-state)]
      (when-not (= n (:popups st)) (bad! :popup-count n st))
      ;; placed
      (doseq [[id {:keys [abs rel pos parent-abs]}] @placed
              :let [[ux uy uw uh] (unconstrained pos)
                    [px py] parent-abs
                    want-abs [(+ px ux) (+ py uy) uw uh]
                    [x y w h] abs
                    adj (:adj pos)]]
        (doseq [[axis pos-i size-i sl fl rs out-len] [[:x 0 2 slide-x flip-x resize-x ow] [:y 1 3 slide-y flip-y resize-y oh]]
                :let [moves? (or (bit? adj sl) (bit? adj fl) (bit? adj rs))
                      start (want-abs pos-i) len (want-abs size-i)
                      fits-unconstrained? (and (>= start 0) (<= (+ start len) out-len))]]
          (when-not moves?
            (when-not (and (= (abs pos-i) start) (= (abs size-i) len))
              (bad! :moved-without-adjustment id axis {:got abs :want want-abs :adj adj})))
          (when (and moves? fits-unconstrained?)
            (when-not (and (= (abs pos-i) start) (= (abs size-i) len))
              (bad! :moved-though-it-fit id axis {:got abs :want want-abs :adj adj})))
          (when (and (not (bit? adj rs)) (not= (abs size-i) len))
            (bad! :resized-without-resize id axis {:got abs :want want-abs :adj adj}))
          (when (and (or (bit? adj sl) (bit? adj rs)) (<= len out-len))
            (when-not (and (>= (abs pos-i) 0) (<= (+ (abs pos-i) (abs size-i)) out-len))
              (bad! :off-output id axis {:got abs :want want-abs :adj adj :output [ow oh]})))))
      ;; on top: each popup's own colour where no other popup covers it
      (when (and (pos? n) (empty? @problems))
        (let [shot (screenshot)
              scale (/ (double (:w shot)) ow)]
          (doseq [[id {:keys [abs]}] @placed
                  :let [[x y w h] abs
                        others (vals (dissoc @placed id))
                        pts (for [fx [0.5 0.2 0.8 0.35 0.65] fy [0.5 0.2 0.8 0.35 0.65]]
                              [(int (+ x (* fx w))) (int (+ y (* fy h)))])
                        pt (first (filter (fn [[px py :as pt]]
                                            (and (<= 3 px (- ow 4)) (<= 3 py (- oh 4))
                                                 (>= (- px x) 3) (>= (- (+ x w) px) 4) (>= (- py y) 3) (>= (- (+ y h) py) 4)
                                                 (not-any? #(inside? (mapv + (:abs %) [-3 -3 6 6]) pt) others)))
                                          pts))]
                  :when pt
                  :let [got (rgb-at shot (int (* scale (first pt))) (int (* scale (second pt))))]]
            (swap! pixel-checks inc)
            (when-not (near? got (colour-of id))
              (bad! :not-on-top id {:at pt :got got :want (colour-of id)})))))
      ;; dismissed
      (let [from (count @(:lines c))
            ids (keys @placed)]
        (case end
          :close (doseq [id (sort > ids)] (send! (str "close " id)))
          :focus-away (do (vm/focus! (:id (window-of @b))) (pump! 100)))
        (doseq [id ids]
          (when-not (wait-line c (re-pattern (str "closed " id)) from 2000)
            (bad! :not-closed id end)))
        (when (= end :focus-away)
          (doseq [id ids]
            (when-not (some #(= (str "done " id) %) (drop from @(:lines c)))
              (bad! :not-dismissed-on-focus-away id))))
        (pump! 150)
        (let [st (popup-state)]
          (when-not (= {:popups 0 :grab false} st) (bad! :left-over st)))
        ;; A client that hit a protocol error is gone; later cases would lie.
        (when-let [e (some #(when (str/starts-with? % "error") %) @(:lines c))]
          (bad! :client-error e))))
    {:problems @problems}))

;; ------------------------------------------------------------------ run

(defn up! [c]
  (or (wait-line c #"toplevel \d+ \d+" 0 5000)
      (do (println "popup properties:" (:title c) "never drew") (System/exit 1))))

(pump! 200)
(reset! a (spawn-client "props-a"))
(up! @a)
(reset! b (spawn-client "props-b"))
(up! @b)
(pump! 500)
(println "popup properties: seed" seed "cases" n-tests "windows" (window-of @a) (window-of @b) "output" (core/output-size))

(when-let [cs (System/getenv "PROPS_CASE")]
  ;; Replay one case (as printed by a failure) with the client's log.
  (let [from (count @(:lines @a))
        r (run-case (read-string cs))]
    (println "problems:" (pr-str (:problems r)))
    (doseq [l (drop from @(:lines @a))] (println "  a:" l))
    (System/exit (if (seq (:problems r)) 1 0))))

(def first-failure (atom nil))
(def props
  (prop/for-all [cs gen-case]
    (let [{:keys [problems]} (run-case cs)]
      (when (and (seq problems) (nil? @first-failure)) (reset! first-failure {:case cs :problems problems}))
      (empty? problems))))

(def result (tc/quick-check n-tests props :seed seed :max-size 30))

(if (:pass? result)
  (println "  ok   random popup trees" (str "(" (:num-tests result) " cases)"))
  (do (println "  FAIL random popup trees, first failure:" (pr-str @first-failure))
      (println "       smallest:" (pr-str (get-in result [:shrunk :smallest])))
      (println "       problems:" (pr-str (:problems (run-case (first (get-in result [:shrunk :smallest]))))))))

;; Unmapping the parent window dismisses its popups.
(def unmap-ok
  (let [c @a
        from (count @(:lines c))]
    ((:send! c) "popup 1 0 10 10 20 20 100 80 8 8 63 0 0")
    ((:send! c) "popup 2 1 10 10 20 20 100 80 8 8 63 0 0")
    (wait-line c #"mapped 2 .*" from 2000)
    (pump! 100)
    (let [before (popup-state)]
      ((:send! c) "unmap")
      (let [done? (and (wait-line c #"done 2" from 2000) (wait-line c #"done 1" from 2000))]
        (pump! 150)
        (let [after (popup-state)
              ok (and (= 2 (:popups before)) done? (= {:popups 0 :grab false} after))]
          (println (if ok "  ok  " "  FAIL") "unmapping the window dismisses its popups" (if ok "" (pr-str {:before before :done done? :after after})))
          ok)))))

(doseq [c [@a @b]] ((:send! c) "quit") (p/destroy (:proc c)))
(pump! 100)
(fs/delete-tree out-dir)
(let [ok (and (:pass? result) unmap-ok)]
  (println (if ok "popup properties: all pass" "popup properties: FAILED") (str "(" @pixel-checks " popups checked on top in screenshots)"))
  (when-not ok (System/exit 1)))
