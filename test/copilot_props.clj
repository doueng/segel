;; The co-pilot primitives as Spejare calls them: every call goes
;; through `segel ctl` to a live headless segel with a real client.
;;
;; Generative (test.check):
;;   marks  set-annotations! takes all of a valid list and none of a bad one
;;          (over 64, an unknown kind, no size, a bad colour, a long label);
;;          annotations reads back what is up; clear-annotations! and a
;;          physical Escape empty it, and any other key leaves it
;;   drawn  each mark puts its colour where its geometry says, and once
;;          cleared the screen is pixel for pixel what it was
;;   frame  marks and pointer motion leave :frame-hash alone; a new layout or
;;          focus, a client redrawing in place and segel's own UI change it, and
;;          :damage-seq never goes back
;;   seat   agent-seat-state follows arming and the person's keys, and
;;          agent-*! answer true exactly while the seat is armed and untouched
;;
;;   segel --headless-eval '(load-file "test/copilot_props.clj")'
;;
;; SEGEL_BIN, SEGEL_SCENE_CLIENT (default build/...), PROPS_N (default 30),
;; PROPS_SEED (default 820), COPILOT_OUT=dir keeps the screenshots.
(load-file "test/patience.clj")
(load-file "test/scratch.clj")

(ns copilot-props
  (:require [babashka.process :as p]
            [clojure.edn :as edn]
            [clojure.string :as str]
            [clojure.test.check :as tc]
            [clojure.test.check.generators :as gen]
            [clojure.test.check.properties :as prop]
            [segel.core :as core]
            [segel.default :as defaults]
            [segel.main :as vm]
            [segel.patience :as patience]
            [segel.scratch :as scratch]))

(def segel-bin (or (System/getenv "SEGEL_BIN") "build/segel"))
(def client-bin (or (System/getenv "SEGEL_SCENE_CLIENT") "build/scene_client"))
(def n-tests (parse-long (or (System/getenv "PROPS_N") "30")))
(def seed (parse-long (or (System/getenv "PROPS_SEED") "820")))
(def out-dir (scratch/dir "COPILOT_OUT"))
(def env {"WAYLAND_DISPLAY" (core/socket-name) "SEGEL_SOCKET" (core/ipc-path)})

(alter-var-root #'defaults/spawn! (constantly (fn [& _] nil)))

(defn step! [] (doseq [ev (core/step! 2)] (vm/handle-event! ev)))

(defn ctl
  "What `segel ctl` prints for FORM, read as EDN."
  [form]
  (let [proc (p/process [segel-bin "ctl" (pr-str form)] {:extra-env env :out :string :err :string})]
    (when-not (patience/until step! #(not (p/alive? proc)))
      (throw (ex-info "segel ctl did not answer" {:form form})))
    (try (edn/read-string (:out @proc)) (catch Exception _ (:out @proc)))))

(def reach (atom {}))
(defn hit! [k] (swap! reach update k (fnil inc 0)))

(def failures (atom []))
(defn check! [ok what & [detail]]
  (println (if ok "  ok  " "  FAIL") what)
  (when-not ok (swap! failures conj what) (when detail (prn detail))))

(defn holds! [label n property]
  (let [r (tc/quick-check n property :seed seed)]
    (check! (:pass? r) (str label " (" (:num-tests r) " cases, seed " seed ")")
            (when-not (:pass? r) {:shrunk (get-in r [:shrunk :smallest]) :result (str (:result r))}))))

(defn physical-key! [code]
  (core/inject-evdev! :keyboard [[1 1 code 1] [1 0 0 0] [2 1 code 0] [2 0 0 0]]))

(let [[w h s] (core/output-size)]
  (def out-w w) (def out-h h) (def scale s))

(def gen-argb (gen/fmap #(bit-or 0xff000000 %) (gen/choose 0 0xffffff)))

(def gen-color
  "[the :color given, the u32 it reads back as]"
  (gen/one-of [(gen/fmap (fn [c] [c c]) gen-argb)
               (gen/fmap (fn [c] [(format "#%06x" (bit-and c 0xffffff)) c]) gen-argb)
               (gen/fmap (fn [c] [(str (format "#%06x" (bit-and c 0xffffff)) "80") (bit-or 0x80000000 (bit-and c 0xffffff))]) gen-argb)
               (gen/return [nil 0xffe06c75])]))

(def gen-label (gen/elements ["a" "Click here" "1. Öppna menyn" "🙂" (apply str (repeat 128 "x"))]))

(def gen-coord (gen/one-of [(gen/choose -50 (int out-w)) (gen/fmap #(/ % 4.0) (gen/choose -200 6400))]))
(def gen-size (gen/one-of [(gen/choose 1 600) (gen/elements [0.25 1 5000])]))

(def gen-geometry
  (gen/one-of
   [(gen/let [x gen-coord y gen-coord r gen-size] {:kind :ring :x x :y y :r r})
    (gen/let [x gen-coord y gen-coord w gen-size h gen-size] {:kind :box :x x :y y :w w :h h})
    (gen/let [x gen-coord y gen-coord d (gen/such-that #(not= % [0 0]) (gen/tuple (gen/choose -500 500) (gen/choose -500 500)))]
      {:kind :arrow :x1 x :y1 y :x2 (+ x (first d)) :y2 (+ y (second d))})
    (gen/let [x gen-coord y gen-coord l gen-label] {:kind :label :x x :y y :label l})]))

(def gen-op
  "[op, what annotations reads back]"
  (gen/let [g gen-geometry [given argb] gen-color l (gen/frequency [[2 (gen/return nil)] [1 gen-label]])]
    (let [op (cond-> g l (assoc :label l))]
      [(cond-> op given (assoc :color given)) (assoc op :color argb)])))

(def gen-bad-op
  (gen/elements [{:kind :blob :x 1 :y 1} {:x 1 :y 1 :r 5} {:kind :ring :x 1 :y 1} {:kind :ring :x 1 :y 1 :r 0}
                 {:kind :box :x 1 :y 1 :w -4 :h 5} {:kind :arrow :x1 3 :y1 3 :x2 3 :y2 3} {:kind :label :x 1 :y 1}
                 {:kind :ring :x 1.0e30 :y 1 :r 5} {:kind :ring :x 1 :y 1 :r 5 :color "#12"}
                 {:kind :ring :x 1 :y 1 :r 5 :color "#gg0000"} {:kind :ring :x 1 :y 1 :r 5 :color -1}
                 {:kind :label :x 1 :y 1 :label (apply str (repeat 129 "x"))}]))

(def gen-count (gen/frequency [[6 (gen/choose 0 5)] [1 (gen/return 64)] [1 (gen/choose 65 70)]]))

(def gen-action
  (gen/frequency
   [[4 (gen/let [n gen-count ops (gen/vector gen-op n)] [:set ops])]
    [2 (gen/let [a (gen/vector gen-op 0 3) bad gen-bad-op b (gen/vector gen-op 0 3)] [:set-bad (concat (map first a) [bad] (map first b))])]
    [1 (gen/return [:clear])]
    [1 (gen/return [:escape])]
    [1 (gen/fmap (fn [k] [:key k]) (gen/elements [30 57 14 28]))]]))

(defn same-marks? [want got]
  (and (= (count want) (count got))
       (every? true? (map (fn [w g]
                            (and (= (set (keys w)) (set (keys g)))
                                 (every? (fn [[k v]] (if (and (number? v) (not= k :color)) (< (abs (- v (get g k))) 0.01) (= v (get g k)))) w)))
                          want got))))

(def prop-marks
  (prop/for-all [actions (gen/vector gen-action 1 6)]
    (ctl '(segel.main/clear-annotations!))
    (loop [[[kind arg] & more] actions up []]
      (if-not kind
        true
        (let [fits (and (= kind :set) (<= (count arg) 64))
              ok (case kind
                   :set (let [r (ctl (list 'segel.main/set-annotations! (mapv first arg)))]
                          (hit! (cond (not fits) :over-cap (= 64 (count arg)) :at-cap :else :set))
                          (if fits (= r {:ok true :count (count arg)}) (not (:ok (when (map? r) r)))))
                   :set-bad (let [r (ctl (list 'segel.main/set-annotations! (vec arg)))]
                              (when (seq up) (hit! :bad-over-marks))
                              (not (:ok (when (map? r) r))))
                   :clear (= {:ok true} (ctl '(segel.main/clear-annotations!)))
                   :escape (do (when (seq up) (hit! :escape-clears)) (physical-key! 1) true)
                   :key (do (when (seq up) (hit! :key-keeps)) (physical-key! arg) true))
              up (case kind
                   :set (if fits (mapv second arg) up)
                   (:clear :escape) []
                   up)]
          (and ok
               (same-marks? up (ctl '(segel.main/annotations)))
               (recur more up)))))))

(defn shot
  "The screen as {:w :h :px bytes}, 3 bytes a pixel."
  []
  (let [f (str out-dir "/copilot.ppm")]
    (babashka.fs/delete-if-exists f)
    (core/screenshot! f)
    (let [whole? (fn []
                   (when (babashka.fs/exists? f)
                     (let [b (babashka.fs/read-all-bytes f)
                           head (String. b 0 (min 64 (alength b)) "ISO-8859-1")]
                       (when-let [[m w h] (re-find #"^P6\s+(\d+)\s+(\d+)\s+255\s" head)]
                         (let [w (parse-long w) h (parse-long h)]
                           (when (= (alength b) (+ (count m) (* 3 w h)))
                             {:w w :h h :off (count m) :px b}))))))
          got (atom nil)]
      (when-not (patience/until step! #(reset! got (whole?)))
        (throw (ex-info "no screenshot" {})))
      @got)))

(defn pixel [{:keys [w off px]} x y]
  (let [i (+ off (* 3 (+ (int (* x scale)) (* w (int (* y scale))))))]
    (mapv #(bit-and 0xff (aget px (+ i %))) [0 1 2])))

(defn rgb [argb] [(bit-and 0xff (bit-shift-right argb 16)) (bit-and 0xff (bit-shift-right argb 8)) (bit-and 0xff argb)])
(defn near? [a b] (every? #(<= % 3) (map #(abs (- %1 %2)) a b)))

(def gen-drawn
  "A mark wholly on the screen, points it must colour, points it must not touch,
  and the top left of its label's pill, if it has one."
  (gen/let [x (gen/choose 200 (- (int out-w) 400)) y (gen/choose 200 (- (int out-h) 400))
            a (gen/choose 40 180) b (gen/choose 40 180) argb gen-argb
            kind (gen/elements [:ring :box :arrow :label])
            text (gen/fmap #(apply str %) (gen/vector gen/char-alphanumeric 1 8))
            labelled? (if (= :label kind) (gen/return true) gen/boolean)]
    (cond->
     (case kind
      :ring {:op {:kind :ring :x x :y y :r a :color argb} :argb argb
             :on [[(+ x (- a) 1.5) y] [(+ x a -1.5) y] [x (+ y a -1.5)]]
             :off [[x y] [(+ x a 6) y] [(+ x a) (+ y a)]]}
      :box {:op {:kind :box :x x :y y :w a :h b :color argb} :argb argb
            :on [[(+ x 1.5) (+ y (quot b 2))] [(+ x (quot a 2)) (+ y b -1.5)]]
            :off [[(+ x (quot a 2)) (+ y (quot b 2))] [(+ x a 4) (+ y b 4)]]}
      :arrow {:op {:kind :arrow :x1 x :y1 y :x2 (+ x a) :y2 (+ y b) :color argb} :argb argb
              :on [[x y] [(+ x a) (+ y b)]]
              :off [[(+ x a 8) (+ y b 8)] [(+ x a) y]]}
      :label {:op {:kind :label :x x :y y :color argb} :argb argb :on []
              :off [[(- x 4) (+ y 12)] [(+ x 12) (- y 4)]]})
     labelled? (assoc-in [:op :label] text)
      labelled? (assoc :pill (case kind
                               :ring [(- x a) (max 0 (- y a 28))]
                               :box [x (- y 28)]
                               [x y]))
      ;; The pill sits on the arrow's tail.
      (and labelled? (= :arrow kind)) (update :on subvec 1))))

(defn pill-drawn?
  "The pill's left edge has the mark's colour and light text is inside it."
  [up argb [x y]]
  (and (near? (rgb argb) (pixel up (+ x 0.3) (+ y 12)))
       (some (fn [[px py]] (every? #(> % 200) (pixel up px py)))
             (for [px (range (+ x 8) (+ x 18) 0.5) py (range (+ y 5) (+ y 20) 0.5)] [px py]))))

(defn drawn-prop [base]
  (prop/for-all [{:keys [op argb on off pill]} gen-drawn]
    (ctl (list 'segel.main/set-annotations! [op]))
    (let [up (shot)
          _ (ctl '(segel.main/clear-annotations!))
          after (shot)]
      (hit! (:kind op))
      (when pill (hit! :labelled))
      (and (or (nil? pill) (pill-drawn? up argb pill))
           (every? (fn [[x y]] (near? (rgb argb) (pixel up x y))) on)
           (every? (fn [[x y]] (= (pixel base x y) (pixel up x y))) off)
           (java.util.Arrays/equals (:px base) (:px after))))))

(defn frame [] (ctl '(segel.main/frame-state)))

(def gen-quiet
  (gen/one-of [(gen/fmap (fn [ops] [:marks (mapv first ops)]) (gen/vector gen-op 0 4))
               (gen/let [x (gen/choose 0 (int out-w)) y (gen/choose 0 (int out-h))] [:pointer x y])]))

(defn hash-now [] (:frame-hash (core/frame-state)))

(defn settle!
  "Pump until the hash stands still, so a client's late redraw is not taken for
  the change under test."
  []
  (patience/until step! #(let [h (hash-now)] (patience/for-ms step! 200) (= h (hash-now)))))

(defn frame-prop
  "A and B are window ids, PAINT! redraws a window's client in place. Every
  case makes each kind of change once, in any order."
  [a b paint!]
  (prop/for-all [quiet (gen/vector gen-quiet 1 4)
                 changes (gen/shuffle [:layout :focus :content :ui])
                 ratio (gen/elements [0.2 0.3 0.4 0.55 0.7 0.8])
                 painted (gen/elements [a b])
                 color (gen/choose 0 0xffffff)]
    (core/focus! a)
    (vm/set-layout! [:hsplit {:ratio 0.5} [:win a] [:win b]])
    (vm/focus! a)
    (settle!)
    (let [f0 (frame)]
      (doseq [[k x y] quiet]
        (case k
          :marks (ctl (list 'segel.main/set-annotations! x))
          :pointer (core/inject-pointer! x y))
        (hit! k)
        (patience/for-ms step! 20))
      (let [f1 (frame)]
        (and (re-matches #"[0-9a-f]{16}" (:frame-hash f0))
             (= a (get-in f0 [:focused-window :id]))
             (= (:frame-hash f0) (:frame-hash f1))
             (< (:damage-seq f0) (:damage-seq f1))
             (every? (fn [change]
                       (settle!)
                       (let [before (frame)]
                         (case change
                           :focus (vm/focus! b)
                           :layout (vm/set-layout! [:hsplit {:ratio ratio} [:win a] [:win b]])
                           :content (paint! painted color)
                           :ui (vm/open-palette!))
                         (patience/until step! #(not= (:frame-hash before) (hash-now)))
                         ;; The hash moves when a client commits, the frame
                         ;; count once that is drawn.
                         (patience/until step! #(< (:damage-seq before) (:damage-seq (core/frame-state))))
                         (hit! change)
                         (vm/close-overlays!)
                         true))
                     changes))))))

(def gen-seat-op
  (gen/frequency [[3 (gen/return [:arm true])] [1 (gen/return [:arm false])]
                  [2 (gen/fmap (fn [k] [:key k]) (gen/elements [30 42 1]))]
                  [1 (gen/return [:motion])]
                  [2 (gen/return [:agent '(segel.main/agent-key! 0 30)])]
                  [2 (gen/fmap (fn [[x y]] [:agent (list 'segel.main/agent-pointer! x y)]) (gen/tuple (gen/choose 0 500) (gen/choose 0 500)))]
                  [1 (gen/return [:agent '(segel.main/agent-click! 272)])]]))

(def prop-seat
  (prop/for-all [ops (gen/vector gen-seat-op 1 10)]
    (loop [[[k arg] & more] ops {:keys [active preempted] :as st} (ctl '(segel.main/set-agent-seat! false))]
      (if-not k
        true
        (let [lands (and active (not preempted))
              want (case k
                     :arm (cond-> (assoc st :active arg) arg (assoc :preempted false))
                     (:key :motion) (assoc st :preempted (or preempted active))
                     st)
              answer (case k
                       :arm (= want (ctl (list 'segel.main/set-agent-seat! arg)))
                       :key (do (physical-key! arg) true)
                       :motion (do (core/inject-evdev! :mouse [[1 2 0 3] [1 0 0 0]]) true)
                       :agent (do (hit! (cond lands :lands preempted :preempted :else :unarmed))
                                  (= lands (ctl arg))))]
          (and answer
               (= want (ctl '(segel.main/agent-seat-state)))
               (recur more want)))))))

(core/set-visuals! {:resize-ms 0})
(core/inject-pointer! 5 5)
(holds! "marks: a valid list is taken whole, a bad one not at all, Escape clears" n-tests prop-marks)
(ctl '(segel.main/clear-annotations!))
(patience/for-ms step! 200)
(holds! "drawn: marks colour what their geometry covers and leave no trace" n-tests (drawn-prop (shot)))

(ctl '(segel.main/set-annotations! [{:kind :ring :x 300 :y 300 :r 60 :label "Click here"}
                                    {:kind :box :x 500 :y 220 :w 260 :h 140 :color "#61afef" :label "2. This form"}
                                    {:kind :arrow :x1 700 :y1 650 :x2 380 :y2 340 :color "#98c379"}
                                    {:kind :label :x 720 :y 640 :label "Öppna menyn"}]))
(shot)
(babashka.fs/move (str out-dir "/copilot.ppm") (str out-dir "/marks.ppm") {:replace-existing true})
(ctl '(segel.main/clear-annotations!))

(let [cs (mapv #(p/process [client-bin "copilot" (str "win-" %) "89b4fa"] {:extra-env env}) ["a" "b"])]
  (try
    (check! (patience/until step! #(= 2 (count (vm/windows)))) "two clients map")
    (let [[a b] (sort (map :id (vm/windows)))
          client-of (into {} (for [w (vm/windows)] [(:id w) (cs (if (= "win-a" (:title w)) 0 1))]))
          paint! (fn [id color]
                   (doto (:in (client-of id))
                     (.write (.getBytes (format "paint %06x\n" color)))
                     (.flush)))]
      (holds! "frame: the hash follows what is drawn, not the marks or the pointer" (max 5 (quot n-tests 3)) (frame-prop a b paint!)))
    (holds! "seat: armed until the person's next event, over segel ctl" n-tests prop-seat)
    (finally (run! p/destroy-tree cs))))

(let [want [:set :over-cap :at-cap :bad-over-marks :escape-clears :key-keeps :ring :box :arrow
            :label :labelled :marks :pointer :layout :focus :content :ui :lands :preempted :unarmed]
      missed (remove @reach want)]
  (println "reach:" (pr-str @reach))
  (when (>= n-tests 30) (check! (empty? missed) "every case is reached" missed)))

(if (seq @failures)
  (do (println (count @failures) "copilot checks FAILED") (System/exit 1))
  (println "== copilot props pass"))
