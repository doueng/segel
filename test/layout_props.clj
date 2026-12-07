;; Generative properties of segel's pure window model (segel.state + segel.layout),
;; in the style of xmonad's QuickCheck suite over its StackSet: random command
;; sequences (map, unmap, focus, workspace switch and move, float, fullscreen,
;; directional focus and swap, Rex tab reconciles, title churn) on random
;; outputs, with invariants checked after every step and algebraic laws
;; (inverse, idempotent, unrelated events change nothing) checked from every
;; reachable state. test.check shrinks a failure to a minimal command list.
;;
;;   segel --eval '(load-file "test/layout_props.clj")'   (or bb -cp src/clj ...)
;;
;; PROPS_N (default 300) cases per property, PROPS_SEED (default 335) the seed.
(load-file "test/fixtures.clj")

(ns layout-props
  (:require [clojure.test.check :as tc]
            [clojure.test.check.generators :as gen]
            [clojure.test.check.properties :as prop]
            [segel.layout :as layout]
            [segel.state :as state]
            [segel.test-fixtures :as fx]))

(def n-tests (parse-long (or (System/getenv "PROPS_N") "300")))
(def seed (parse-long (or (System/getenv "PROPS_SEED") "335")))

;; ------------------------------------------------------------------ commands

(def ids (range 1 9))
(def classes ["com.mitchellh.ghostty" "google-chrome" "jetbrains-idea" "dev.engstrand.VarvPopup" "dev.engstrand.RexPane"])

(def gen-id (gen/elements ids))
(def gen-ws (gen/elements [1 2 3 4]))
(def gen-dir (gen/elements [:left :right :up :down]))

(def gen-cmd
  (gen/frequency
   [[6 (gen/tuple (gen/return :map) gen-id (gen/elements classes) (gen/elements ["a" "_crx_popup" "b"]))]
    [3 (gen/tuple (gen/return :unmap) gen-id)]
    [3 (gen/tuple (gen/return :focus) gen-id)]
    [2 (gen/tuple (gen/return :switch) gen-ws)]
    [2 (gen/tuple (gen/return :move) gen-id gen-ws)]
    [1 (gen/tuple (gen/return :float) gen-id)]
    [1 (gen/tuple (gen/return :fullscreen) gen-id gen/boolean)]
    [1 (gen/tuple (gen/return :toggle-fullscreen) gen-id)]
    [2 (gen/tuple (gen/return :focus-dir) gen-dir)]
    [2 (gen/tuple (gen/return :swap-dir) gen-dir)]
    [1 (gen/tuple (gen/return :rex) gen-ws (gen/vector gen-id 0 3) (gen/vector gen-id 0 2) (gen/vector gen-id 0 1) gen/boolean)]
    [1 (gen/tuple (gen/return :title) gen-id gen/string-alphanumeric)]]))

(def gen-output (gen/elements [[1600 1000] [2560 1440] [1280 800] [640 400]]))

(defn apply-cmd [st [op a b c d e]]
  (case op
    :map (if (contains? (:windows st) a) st (state/map-window st {:id a :class b :title c}))
    :unmap (state/unmap-window st a)
    :focus (state/focus-window st a)
    :switch (state/switch-workspace st a)
    :move (state/move-to-workspace st a b)
    :float (state/toggle-float st a)
    :fullscreen (state/set-fullscreen st a b)
    :toggle-fullscreen (state/toggle-fullscreen st a)
    :focus-dir (state/focus-direction st a)
    :swap-dir (state/swap-direction st a)
    :rex (state/reconcile-rex-tabs st {:workspace a :tabs b :active (first b) :tiled c :hidden d :focus (first b) :ours? e})
    :title (state/update-title st a b)))

(defn run-cmds [output cmds]
  (reductions apply-cmd (fx/rules-state output) cmds))

;; ------------------------------------------------------------------ invariants

(defn overlap? [a b]
  (and (< (:x a) (+ (:x b) (:w b))) (< (:x b) (+ (:x a) (:w a)))
       (< (:y a) (+ (:y b) (:h b))) (< (:y b) (+ (:y a) (:h a)))))

(defn tiled-shown
  "The windows of the active workspace that must have a tile."
  [st]
  (let [ws (:active-ws st)
        hidden (get-in st [:ws-hidden ws] #{})
        tree (get-in st [:ws-trees ws])
        tab-members (set (for [node (tree-seq vector? seq tree)
                               :when (and (vector? node) (= :tabs (first node)))
                               id (nth node 2)]
                           id))]
    (set (for [[id w] (:windows st)
               :when (and (= ws (:ws w)) (not (:floating w)) (not (hidden id)) (not (tab-members id)))]
           id))))

(defn problems
  "Every invariant ST breaks, as data (empty when it holds them all)."
  [st]
  (let [ws (:active-ws st)
        wins (:windows st)
        orders (:ws-order st)
        [vw vh] (:output st)
        out (get-in st [:opts :gaps-out] 9)
        gap (get-in st [:opts :gaps-in] 5)
        solved (state/solve-active st)
        shown (:windows solved)
        shown-ids (map :id shown)
        tiled (remove #(or (:floating %) (:fullscreen %)) shown)
        fs (get-in st [:ws-fullscreen ws])
        f (:focused st)
        inner {:x out :y out :w (- vw (* 2 out)) :h (- vh (* 2 out))}]
    (cond-> []
      ;; Membership (xmonad's invariant): each window in exactly one workspace order, its own.
      (not= (sort (keys wins)) (sort (mapcat val orders)))
      (conj [:membership (sort (keys wins)) orders])
      (some (fn [[w ids]] (some #(not= w (get-in wins [% :ws])) ids)) orders)
      (conj [:order-on-wrong-ws orders])
      ;; Focus is a window of the active workspace, and there is one when any shows.
      (and f (not= ws (get-in wins [f :ws])))
      (conj [:focus-off-workspace f ws])
      (and f (not= f (get-in st [:ws-focus ws])))
      (conj [:focus-memory-disagrees f (get-in st [:ws-focus ws])])
      (and (nil? f) (seq shown))
      (conj [:no-focus-but-windows-show shown-ids])
      (and f (not (some #{f} shown-ids)))
      (conj [:focus-not-shown f shown-ids])
      ;; Fullscreen belongs to a window of that workspace.
      (some (fn [[w id]] (and id (not= w (get-in wins [id :ws])))) (:ws-fullscreen st))
      (conj [:stale-fullscreen (:ws-fullscreen st)])
      ;; Every window that should tile shows exactly once, and nothing else tiles.
      (not= (count shown-ids) (count (set shown-ids)))
      (conj [:shown-twice shown-ids])
      (and (nil? fs) (not (every? (set shown-ids) (tiled-shown st))))
      (conj [:not-tiled (remove (set shown-ids) (tiled-shown st))])
      (some #(not= ws (get-in wins [(:id %) :ws])) shown)
      (conj [:shows-other-workspace shown-ids])
      ;; Geometry: positive sizes, inside the work area, no overlaps.
      (some #(or (< (:w %) 1) (< (:h %) 1)) shown)
      (conj [:empty-rect shown])
      (some #(or (< (:x %) (:x inner)) (< (:y %) (:y inner))
                 (> (+ (:x %) (:w %)) (+ (:x inner) (:w inner)))
                 (> (+ (:y %) (:h %)) (+ (:y inner) (:h inner))))
            tiled)
      (conj [:outside-work-area inner tiled])
      (some (fn [[a b]] (overlap? a b)) (for [a tiled b tiled :when (neg? (compare (:id a) (:id b)))] [a b]))
      (conj [:overlap tiled])
      ;; Coverage: with tiles and no tab bars, every point of the work area lies in a
      ;; tile or within one inner gap of one (no holes), when the gaps leave room.
      (and (seq tiled) (empty? (:tab-bars solved)) (nil? fs) (> (:w inner) (* 40 gap (count tiled)))
           (> (:h inner) (* 40 gap (count tiled)))
           (some (fn [[px py]]
                   (not-any? #(and (<= (- (:x %) gap) px (+ (:x %) (:w %) gap))
                                   (<= (- (:y %) gap) py (+ (:y %) (:h %) gap)))
                             tiled))
                 (for [i (range 1 40) j (range 1 25)]
                   [(+ (:x inner) (quot (* i (:w inner)) 40)) (+ (:y inner) (quot (* j (:h inner)) 25))])))
      (conj [:hole tiled])
      ;; Fullscreen covers the output alone.
      (and fs (some #{fs} shown-ids) (not= [{:x 0 :y 0 :w vw :h vh}] (map #(select-keys % [:x :y :w :h]) shown)))
      (conj [:fullscreen-not-alone shown]))))

(def layout-of #(mapv (fn [w] (select-keys w [:id :x :y :w :h :floating :fullscreen])) (:windows (state/solve-active %))))

;; ------------------------------------------------------------------ properties

(def gen-run (gen/tuple gen-output (gen/vector gen-cmd 0 40)))

(def invariants
  (prop/for-all [[output cmds] gen-run]
    (every? empty? (map problems (run-cmds output cmds)))))

(defn law
  "A property that F holds from every state reachable by a command list."
  [f]
  (prop/for-all [[output cmds] gen-run]
    (every? f (run-cmds output cmds))))

(def fresh-id 99)

(def laws
  {;; xmonad's prop_insert_delete: opening a window and closing it again restores
   ;; the layout and the focus (unless a window was fullscreen: opening one ends it).
   :map-then-unmap-is-identity
   (law (fn [st] (let [st' (-> st (state/map-window {:id fresh-id :class "foot"}) (state/unmap-window fresh-id))]
                   (or (get-in st [:ws-fullscreen (:active-ws st)])
                       (and (= (layout-of st) (layout-of st')) (= (:focused st) (:focused st')))))))
   ;; Switching away and back shows the same layout with the same focus.
   :switch-and-back
   (law (fn [st] (let [ws (:active-ws st)
                       other (if (= ws 1) 2 1)
                       st' (-> st (state/switch-workspace other) (state/switch-workspace ws))]
                   (and (= (layout-of st) (layout-of st')) (= (:focused st) (:focused st'))))))
   ;; Toggles undo themselves.
   :float-twice
   (law (fn [st] (let [f (:focused st)]
                   (or (nil? f) (= (layout-of st) (layout-of (-> st (state/toggle-float f) (state/toggle-float f))))))))
   :fullscreen-twice
   (law (fn [st] (let [f (:focused st)]
                   (or (nil? f) (= (layout-of st) (layout-of (-> st (state/toggle-fullscreen f) (state/toggle-fullscreen f))))))))
   ;; Idempotent: asking for what already holds changes nothing.
   :set-fullscreen-idempotent
   (law (fn [st] (let [f (:focused st)]
                   (or (nil? f) (let [once (state/set-fullscreen st f true)]
                                  (= once (state/set-fullscreen once f true)))))))
   :focus-focused-idempotent
   (law (fn [st] (let [f (:focused st)]
                   (or (nil? f) (= (layout-of st) (layout-of (state/focus-window st f)))))))
   :switch-to-current-idempotent
   (law (fn [st] (= st (state/switch-workspace st (:active-ws st)))))
   ;; Unrelated events leave the layout alone.
   :title-change-keeps-layout
   (law (fn [st] (every? #(= (layout-of st) (layout-of (state/update-title st % "new title"))) (keys (:windows st)))))
   :map-elsewhere-keeps-layout
   (law (fn [st] (or (= 4 (:active-ws st))
                     (let [st' (state/map-window st {:id fresh-id :class "jetbrains-idea"})]
                       (and (= (layout-of st) (layout-of st')) (= (:focused st) (:focused st')))))))
   ;; The size a new window is told before it maps is the tile it then gets, so
   ;; its first frame is final (no resize on open).
   :predicted-size-is-final
   (law (fn [st] (let [w {:id fresh-id :class "foot"}
                       p (state/predict-window st w)
                       st' (state/map-window st w)
                       r (some #(when (= fresh-id (:id %)) %) (:windows (state/solve-ws st' (get-in st' [:windows fresh-id :ws]))))]
                   (= (select-keys p [:w :h]) (select-keys r [:w :h])))))
   ;; A window sized ahead while hidden has the size it shows at once its
   ;; workspace shows (no resize on a workspace switch).
   :hidden-placement-is-final
   (law (fn [st] (every? (fn [{:keys [id w h]}]
                           (let [ws (get-in st [:windows id :ws])
                                 r (some #(when (= id (:id %)) %) (:windows (state/solve-ws st ws)))]
                             (or (nil? r) (= [w h] [(:w r) (:h r)]))))
                         (state/hidden-placements st))))
   ;; Under :smart-gaps true, a single tiled window with no floats or tab-bars
   ;; fills the output with radius 0 (direct-scanout eligible) and never breaks bounds.
   :smart-gaps-solo-is-direct-scanout
   (law (fn [st]
          (let [st' (assoc-in st [:opts :smart-gaps] true)
                ws (:active-ws st')
                [vw vh] (:output st')
                floats (state/floats-of st' ws)
                fs (get-in st' [:ws-fullscreen ws])
                {:keys [windows tab-bars]} (state/solve-active st')]
            (and (every? (fn [{:keys [x y w h]}]
                           (and (pos? w) (pos? h) (>= x 0) (>= y 0)
                                (<= (+ x w) vw) (<= (+ y h) vh)))
                         windows)
                 (if (and (nil? fs) (empty? floats) (empty? tab-bars) (= 1 (count windows)))
                   (let [r (first windows)]
                     (and (= 0 (:x r)) (= 0 (:y r)) (= vw (:w r)) (= vh (:h r)) (= 0 (:radius r))))
                   true)))))})

(defn check [k p]
  (let [r (tc/quick-check n-tests p :seed seed :max-size 40)]
    (if (:pass? r)
      (println "  ok  " k (str "(" (:num-tests r) " cases)"))
      (println "  FAIL" k "smallest:" (pr-str (get-in r [:shrunk :smallest]))))
    (assoc r :name k)))

(defn explain
  "For a failing invariants case, the first state's problems."
  [[output cmds]]
  (some (fn [[i st]] (when (seq (problems st)) [i (take i cmds) (problems st)]))
        (map-indexed vector (run-cmds output cmds))))

(def results
  (do (println "layout properties: seed" seed "cases" n-tests)
      (into [(check :invariants invariants)]
            (for [[k p] laws] (check k p)))))

(let [bad (remove :pass? results)]
  (doseq [r bad :when (= :invariants (:name r))]
    (println "  first broken state:" (pr-str (explain (first (get-in r [:shrunk :smallest]))))))
  (println (if (seq bad) (str "layout properties: " (count bad) " failed") "layout properties: all pass"))
  (when (seq bad) (System/exit 1)))
