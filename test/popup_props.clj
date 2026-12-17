;; Generative properties of segel's xdg_popup handling (T363), on a live
;; headless segel with real Wayland clients (test/positioner_client.c).
;;
;; Each case is a random tree of 1-4 popups on window A, tiled beside window
;; B: every popup has a random parent (A or an earlier popup), a random anchor
;; rect inside its parent, size, anchor, gravity, constraint adjustment bits,
;; offset and reactive flag. Either none grabs (a tooltip, a bubble) or each
;; grabs with a click's serial, opening on the one before (a menu). Up to 3
;; desync subsurfaces hang on A or a popup, above or below their parent (as
;; Chrome's bubbles do, above). The client opens them one by one. Then:
;;
;;   mapped       every popup is configured and draws, and segel counts them all
;;   placed       an axis with no adjustment bits keeps the position and size
;;                the positioner asks for; an axis the popup already fits on
;;                keeps its position; an axis that may slide or resize ends on
;;                the output when the popup fits it; only a resize may change
;;                the size
;;   grab         segel holds a grab exactly while grabbing popups are up
;;   reactive     when A moves and resizes, each reactive popup is configured
;;                again and placed by the rules above in its new spot; others
;;                are left alone
;;   on top       each popup shows its own colour where no other popup covers
;;                it, over its parent and over window B; each subsurface shows
;;                its own, or its parent's where it is below its parent
;;   frames       every visible surface's own redraw (the window's, each
;;                popup's, each subsurface's) gets its frame callback, and
;;                its wp_presentation feedback ends presented, not discarded:
;;                Chrome hides its fullscreen bubble only once it was
;;                presented (T396)
;;   dismissed    the case ends by closing the popups (children first), by
;;                focusing B or by clicking B, which dismisses every popup of A
;;                (popup_done to each); either way segel holds no popup and no
;;                grab after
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
(def reach (atom {:grab 0 :no-grab 0 :relayout 0 :reposition 0
                  :flip-x 0 :flip-y 0 :subs 0 :ends #{}}))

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

(def flip-x-map {3 4 4 3 5 7 7 5 6 8 8 6})
(def flip-y-map {1 2 2 1 5 6 6 5 7 8 8 7})

(defn flipped-axis-start
  "Where flipping AXIS (:x or :y) places POS relative to PARENT-ABS.
   Per xdg-shell, flip inverts anchor and gravity along the axis; offset is unchanged."
  [pos parent-abs axis]
  (let [pos' (if (= axis :x)
               (-> pos (update :anchor #(get flip-x-map % %))
                   (update :gravity #(get flip-x-map % %)))
               (-> pos (update :anchor #(get flip-y-map % %))
                   (update :gravity #(get flip-y-map % %))))
        [ux uy] (unconstrained pos')
        [px py] parent-abs]
    (if (= axis :x) (+ px ux) (+ py uy))))

;; ------------------------------------------------------------------ generators

(def gen-popup
  (gen/hash-map :parent-pick gen/nat
                :fx (gen/choose 0 99) :fy (gen/choose 0 99)
                :fw (gen/choose 1 100) :fh (gen/choose 1 100)
                :w (gen/frequency [[3 (gen/choose 8 400)] [1 (gen/choose 400 1200)]])
                :h (gen/frequency [[3 (gen/choose 8 300)] [1 (gen/choose 300 900)]])
                :anchor (gen/choose 0 8) :gravity (gen/choose 0 8)
                :adj (gen/frequency [[2 (gen/return 0)]
                                     [2 (gen/elements [flip-x flip-y (+ flip-x flip-y)])]
                                     [1 (gen/return 63)]
                                     [4 (gen/choose 0 63)]])
                :ox (gen/choose -40 40) :oy (gen/choose -40 40)
                :reactive gen/boolean))

;; A wl_subsurface of the window or of a popup, at a point inside its parent,
;; maybe hanging past it, above its parent (as Chrome's bubbles) or below.
(def gen-sub
  (gen/hash-map :parent-pick gen/nat
                :fx (gen/choose 0 99) :fy (gen/choose 0 99)
                :w (gen/choose 8 300) :h (gen/choose 8 300)
                :below (gen/frequency [[3 (gen/return false)] [1 (gen/return true)]])))

(def gen-case
  (gen/hash-map :popups (gen/vector gen-popup 1 4)
                ;; Grabbing popups (a menu) or none grabbing (a tooltip, a
                ;; bubble): with a grab each opens on the one before, as the
                ;; protocol requires of a grab.
                :grab gen/boolean
                :subs (gen/vector gen-sub 0 3)
                ;; Move and resize window A while the popups are up.
                :relayout gen/boolean
                ;; Reposition popup 1 via xdg_popup.reposition while open.
                :reposition gen/boolean
                :repos-spec gen-popup
                :ratio (gen/choose 25 75)
                :end (gen/elements [:close :focus-away :click-outside])))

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

(def grey [96 96 96])

(defn placement-problems
  "The positioner rules for popup ID placed at ABS under a parent at PARENT-ABS."
  [id {:keys [abs pos parent-abs]} [ow oh]]
  (let [[ux uy uw uh] (unconstrained pos)
        [px py] parent-abs
        want-abs [(+ px ux) (+ py uy) uw uh]
        adj (:adj pos)]
    (for [[axis pos-i size-i sl fl rs out-len rk] [[:x 0 2 slide-x flip-x resize-x ow :flip-x]
                                                   [:y 1 3 slide-y flip-y resize-y oh :flip-y]]
          :let [moves? (or (bit? adj sl) (bit? adj fl) (bit? adj rs))
                start (want-abs pos-i) len (want-abs size-i)
                fits-unconstrained? (and (>= start 0) (<= (+ start len) out-len))
                flip-only? (and (bit? adj fl) (not (bit? adj sl)) (not (bit? adj rs)))
                flipped (when (and (bit? adj fl) (not fits-unconstrained?))
                          (flipped-axis-start pos parent-abs axis))
                flipped-fits? (and flipped (>= flipped 0) (<= (+ flipped len) out-len))
                _ (when flipped-fits? (swap! reach update rk inc))
                info {:got abs :want want-abs :flipped flipped :adj adj :output [ow oh]}]
          p [(when (and (not moves?) (not (and (= (abs pos-i) start) (= (abs size-i) len))))
               [:moved-without-adjustment id axis info])
             (when (and moves? fits-unconstrained? (not (and (= (abs pos-i) start) (= (abs size-i) len))))
               [:moved-though-it-fit id axis info])
             (when (and (not (bit? adj rs)) (not= (abs size-i) len))
               [:resized-without-resize id axis info])
             ;; Flip: when unconstrained overflows and flipped fits, positioner MUST flip.
             (when (and (bit? adj fl) (not fits-unconstrained?) flipped-fits?
                        (not= (abs pos-i) flipped))
               [:did-not-flip id axis info])
             ;; Flip-only: if neither unconstrained nor flipped fits, keep unconstrained position.
             (when (and flip-only? (not fits-unconstrained?) (not flipped-fits?)
                        (not= (abs pos-i) start))
               [:moved-when-flip-did-not-fit id axis info])
             ;; A slide always brings it on; a resize only when part of it is
             ;; on already (wholly off, it would need a size below 1).
             (when (and (or (bit? adj sl) (and (bit? adj rs) (< start out-len) (> (+ start len) 0)))
                        (<= len out-len)
                        (not (and (>= (abs pos-i) 0) (<= (+ (abs pos-i) (abs size-i)) out-len))))
               [:off-output id axis info])]
          :when p]
      p)))

(defn last-configure [c id from]
  (some->> (drop from @(:lines c))
           (keep #(re-matches (re-pattern (str "configure " id " (-?\\d+) (-?\\d+) (\\d+) (\\d+)")) %))
           last rest (mapv parse-long)))

(defn absolutes
  "PLACED with :abs and :parent-abs from WIN's rect and each popup's :rel,
  parents first."
  [placed win]
  (reduce (fn [m id]
            (let [{:keys [parent rel]} (m id)
                  [bx by] (if (zero? parent) [(:x win) (:y win)] (take 2 (:abs (m parent))))]
              (update m id assoc :parent-abs [bx by] :abs [(+ bx (rel 0)) (+ by (rel 1)) (rel 2) (rel 3)])))
          placed (sort (keys placed))))

(defn click-at! [[x y]]
  (core/inject-pointer! (double x) (double y)) (pump! 60)
  (core/inject-button! 272 true) (pump! 60)
  (core/inject-button! 272 false) (pump! 100))

(defn run-case
  "Open CASE's popups and subsurfaces on A; return {:problems [...]} after
  closing them."
  [{:keys [popups end grab subs relayout reposition repos-spec ratio] :or {subs [] ratio 50}}]
  (let [c @a
        case-from (count @(:lines c))
        send! (:send! c)
        win (window-of c)
        out-size (core/output-size)
        [ow oh] out-size
        problems (atom [])
        bad! (fn [& xs] (swap! problems conj (vec xs)))
        placed (atom (sorted-map)) ; id -> {:rel [x y w h] :pos .. :parent ..}
        sub-specs (atom (sorted-map))] ; id -> {:parent :rel [x y w h] :below}
    (swap! reach update (if grab :grab :no-grab) inc)
    (when (seq subs) (swap! reach update :subs inc))
    (vm/focus! (:id win))
    (pump! 60)
    ;; A grab needs the serial of a button the client got.
    (when grab
      (let [from (count @(:lines c))]
        (click-at! [(+ (:x win) (quot (:w win) 2)) (+ (:y win) (quot (:h win) 2))])
        (when-not (wait-line c #"button \d+" from 1000) (bad! :no-button-serial))))
    (doseq [[i spec] (map-indexed vector popups)
            :let [id (inc i)
                  parents (into [0] (keys @placed))
                  parent (if grab (peek parents) (nth parents (mod (:parent-pick spec) (count parents))))
                  [pw ph] (if (zero? parent) [(:w win) (:h win)] (drop 2 (:rel (@placed parent))))
                  ax (quot (* (:fx spec) pw) 100) ay (quot (* (:fy spec) ph) 100)
                  aw (max 1 (quot (* (:fw spec) (- pw ax)) 100)) ah (max 1 (quot (* (:fh spec) (- ph ay)) 100))
                  pos (merge spec {:ax ax :ay ay :aw aw :ah ah})
                  from (count @(:lines c))]]
      (send! (str/join " " (concat ["popup" id parent ax ay aw ah] (map pos [:w :h :anchor :gravity :adj :ox :oy])
                                    [(if grab 1 0) (if (:reactive spec) 1 0)])))
      (if-let [[_ x y w h] (wait-line c (re-pattern (str "configure " id " (-?\\d+) (-?\\d+) (\\d+) (\\d+)")) from 2000)]
        (do (swap! placed assoc id {:rel (mapv parse-long [x y w h]) :pos pos :parent parent})
            (swap! placed absolutes win)
            (when-not (wait-line c (re-pattern (str "mapped " id " .*")) from 2000)
              (bad! :not-mapped id)))
        (bad! :not-configured id pos)))
    ;; Subsurfaces: ids after the popups', so every colour differs.
    (doseq [[i spec] (map-indexed vector subs)
            :let [id (+ 5 i)
                  parents (into [0] (keys @placed))
                  parent (nth parents (mod (:parent-pick spec) (count parents)))
                  [pw ph] (if (zero? parent) [(:w win) (:h win)] (drop 2 (:rel (@placed parent))))
                  rel [(quot (* (:fx spec) pw) 100) (quot (* (:fy spec) ph) 100) (:w spec) (:h spec)]
                  from (count @(:lines c))]]
      (send! (str/join " " (concat ["sub" id parent] rel [(if (:below spec) 1 0)])))
      (if (wait-line c (re-pattern (str "sub " id)) from 2000)
        (swap! sub-specs assoc id {:parent parent :rel rel :below (:below spec)})
        (bad! :sub-not-made id)))
    (pump! 200)
    (let [n (count @placed)
          st (popup-state)]
      (when-not (= n (:popups st)) (bad! :popup-count n st))
      (when-not (= (boolean (and grab (pos? n))) (:grab st)) (bad! :grab-state {:grab grab :segel st}))
      ;; placed
      (doseq [[id p] @placed, pr (placement-problems id p out-size)] (apply bad! pr))
      ;; reposition (xdg_popup.reposition via client `move` command)
      (when (and reposition repos-spec (contains? @placed 1) (empty? @problems))
        (let [from (count @(:lines c))
              [pw ph] [(:w win) (:h win)]
              ax (quot (* (:fx repos-spec) pw) 100)
              ay (quot (* (:fy repos-spec) ph) 100)
              aw (max 1 (quot (* (:fw repos-spec) (- pw ax)) 100))
              ah (max 1 (quot (* (:fh repos-spec) (- ph ay)) 100))
              rpos (merge repos-spec {:ax ax :ay ay :aw aw :ah ah :reactive (:reactive (:pos (@placed 1)))})]
          (send! (str/join " " (concat ["move" 1 ax ay aw ah] (map rpos [:w :h :anchor :gravity :adj :ox :oy]))))
          (if (wait-line c #"repositioned 1 \d+" from 2000)
            (if-let [[_ x y w h] (wait-line c #"configure 1 (-?\d+) (-?\d+) (\d+) (\d+)" from 2000)]
              (do (swap! reach update :reposition inc)
                  (swap! placed assoc-in [1 :rel] (mapv parse-long [x y w h]))
                  (swap! placed assoc-in [1 :pos] rpos)
                  (swap! placed absolutes win)
                  (pump! 100)
                  (doseq [pr (placement-problems 1 (@placed 1) out-size)] (apply bad! :after-reposition pr)))
              (bad! :reposition-no-configure 1))
            (bad! :reposition-no-ack 1))))
      ;; reactive: moving and resizing A places its reactive popups again
      (when (and relayout (pos? n) (empty? @problems))
        (swap! reach update :relayout inc)
        (let [from (count @(:lines c))
              ida (:id win) idb (:id (window-of @b))]
          (vm/set-layout! [:hsplit {:ratio (/ ratio 100.0)} [:win idb] [:win ida]])
          (wait-line c #"toplevel \d+ \d+" from 2000)
          (pump! 300)
          (let [win2 (window-of c)]
            (when (= (mapv win [:x :y :w :h]) (mapv win2 [:x :y :w :h])) (bad! :relayout-did-not-move win win2))
            (doseq [[id {:keys [pos]}] @placed
                    :let [again (last-configure c id from)]]
              (if (:reactive pos)
                (if again
                  (swap! placed assoc-in [id :rel] again)
                  (bad! :reactive-not-placed-again id))
                (when again (bad! :non-reactive-placed-again id again))))
            (swap! placed absolutes win2)
            (doseq [[id p] @placed :when (:reactive (:pos p)), pr (placement-problems id p out-size)]
              (apply bad! :after-relayout pr)))))
      ;; on top: each popup's own colour where no other popup covers it, and
      ;; each subsurface's where nothing else is, or its parent's when it is
      ;; below its parent
      (when (and (or (pos? n) (seq @sub-specs)) (empty? @problems))
        (let [shot (screenshot)
              scale (/ (double (:w shot)) ow)
              win-now (window-of c)
              win-rect (mapv win-now [:x :y :w :h])
              sub-abs (into {} (for [[id {:keys [parent rel]}] @sub-specs
                                     :let [[bx by] (if (zero? parent) [(:x win-now) (:y win-now)] (take 2 (:abs (@placed parent))))]]
                                 [id [(+ bx (rel 0)) (+ by (rel 1)) (rel 2) (rel 3)]]))
              grid (fn [[x y w h]]
                     (for [fx [0.5 0.2 0.8 0.35 0.65 0.1 0.9] fy [0.5 0.2 0.8 0.35 0.65 0.1 0.9]]
                       [(int (+ x (* fx w))) (int (+ y (* fy h)))]))
              clear? (fn [[x y w h] [px py :as pt] others]
                       (and (<= 3 px (- ow 4)) (<= 3 py (- oh 4))
                            (>= (- px x) 3) (>= (- (+ x w) px) 4) (>= (- py y) 3) (>= (- (+ y h) py) 4)
                            (not-any? #(inside? (mapv + % [-3 -3 6 6]) pt) others)))
              check! (fn [what id pt want]
                       (let [got (rgb-at shot (int (* scale (first pt))) (int (* scale (second pt))))]
                         (swap! pixel-checks inc)
                         (when-not (near? got want)
                           (bad! what id {:at pt :got got :want want}))))]
          (doseq [[id {:keys [abs]}] @placed
                  :let [others (concat (map :abs (vals (dissoc @placed id))) (vals sub-abs))
                        pt (first (filter #(clear? abs % others) (grid abs)))]
                  :when pt]
            (check! :not-on-top id pt (colour-of id)))
          (doseq [[id {:keys [parent below]}] @sub-specs
                  :let [r (sub-abs id)
                        parent-abs (when (pos? parent) (:abs (@placed parent)))
                        others (concat (map :abs (vals (dissoc @placed parent))) (vals (dissoc sub-abs id)))
                        ;; A window's subsurface is checked inside its window,
                        ;; where window B never draws.
                        pt (first (filter #(and (clear? r % others) (or (pos? parent) (inside? win-rect %)))
                                          (grid r)))]
                  :when pt]
            (check! :subsurface-not-drawn id pt
                    (cond (not below) (colour-of id)
                          (zero? parent) grey
                          (inside? parent-abs pt) (colour-of parent)
                          :else (colour-of id))))))
      ;; frames: each visible surface's own commit (a desync subsurface's
      ;; too) gets its frame callback, so a bubble that animates keeps
      ;; drawing (segel renders each output frame, so this guards the
      ;; frame-done walk, not the commit listener), and its presentation
      ;; feedback says presented (T396)
      (doseq [[cmd prefix id what] (concat [["topframe" "top" nil :window]]
                                           (for [id (keys @placed)] ["popframe" "pop" id :popup])
                                           (for [id (keys @sub-specs)] ["subframe" "" id :subsurface]))
              :let [from (count @(:lines c))
                    tag (fn [w] (re-pattern (str prefix w (when id (str " " id)))))]]
        (send! (if id (str cmd " " id) cmd))
        (when-not (wait-line c (tag "frame") from 1000)
          (bad! :no-frame what id))
        (let [fb (wait-line c (re-pattern (str prefix "(presented|discarded)" (when id (str " " id)))) from 1000)]
          (when-not (= "presented" (second fb))
            (bad! :not-presented what id (or (second fb) :no-feedback)))))
      ;; dismissed
      (let [from (count @(:lines c))
            ids (keys @placed)
            spot (when (= end :click-outside)
                   (let [wb (window-of @b)
                         rects (concat (map :abs (vals @placed)) [(mapv (window-of c) [:x :y :w :h])])]
                     (first (filter (fn [pt] (not-any? #(inside? (mapv + % [-2 -2 4 4]) pt) rects))
                                    (for [fx [0.5 0.1 0.9 0.3 0.7] fy [0.5 0.1 0.9 0.3 0.7]]
                                      [(int (+ (:x wb) (* fx (:w wb)))) (int (+ (:y wb) (* fy (:h wb))))])))))
            end (if (and (= end :click-outside) (nil? spot)) :focus-away end)]
        (swap! reach update :ends conj end)
        (case end
          :close (doseq [id (sort > ids)] (send! (str "close " id)))
          :focus-away (do (vm/focus! (:id (window-of @b))) (pump! 100))
          :click-outside (click-at! spot))
        (doseq [id ids]
          (when-not (wait-line c (re-pattern (str "closed " id)) from 2000)
            (bad! :not-closed id end)))
        (when (not= end :close)
          (doseq [id ids]
            (when-not (some #(= (str "done " id) %) (drop from @(:lines c)))
              (bad! :not-dismissed id end))))
        (doseq [[id {:keys [parent]}] @sub-specs :when (zero? parent)] (send! (str "unsub " id)))
        (doseq [id (keys @sub-specs)]
          (when-not (wait-line c (re-pattern (str "unsubbed " id)) from 2000)
            (bad! :sub-not-gone id)))
        (pump! 150)
        (let [st (popup-state)]
          (when-not (= {:popups 0 :grab false} st) (bad! :left-over st)))
        (when relayout
          (let [from (count @(:lines c))]
            (vm/set-layout! [:hsplit {:ratio 0.5} [:win (:id win)] [:win (:id (window-of @b))]])
            (wait-line c #"toplevel \d+ \d+" from 2000)
            (pump! 300)))
        ;; Scan ONLY this case's log lines so an earlier case's error never poisons shrinking!
        (when-let [e (some #(when (str/starts-with? % "error") %) (drop case-from @(:lines c)))]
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
(pump! 300)
;; A known layout: A left, B right, halves (a case that moves A puts it back).
(vm/set-layout! [:hsplit {:ratio 0.5} [:win (:id (window-of @a))] [:win (:id (window-of @b))]])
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
      (when (and (seq problems) (nil? @first-failure))
        (reset! first-failure {:case cs :problems problems})
        (println "  first failure:" (pr-str @first-failure))
        (flush))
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
(let [r @reach
      reach-ok (and (pos? @pixel-checks) (pos? (:grab r)) (pos? (:no-grab r))
                    (pos? (:relayout r)) (pos? (:reposition r))
                    (pos? (:flip-x r)) (pos? (:flip-y r)) (pos? (:subs r))
                    (= #{:close :focus-away :click-outside} (:ends r)))
      ok (and (:pass? result) unmap-ok reach-ok)]
  (println "  reach:" (assoc r :pixel-checks @pixel-checks))
  (when-not reach-ok
    (println "  FAIL reach assertion:" (assoc r :pixel-checks @pixel-checks)))
  (println (if ok "popup properties: all pass" "popup properties: FAILED") (str "(" @pixel-checks " popups checked on top in screenshots)"))
  (when-not ok (System/exit 1)))
