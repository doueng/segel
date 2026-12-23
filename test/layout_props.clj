;; Generative properties of segel's pure window model (segel.state + segel.layout),
;; in the style of xmonad's QuickCheck suite over its StackSet: random command
;; sequences (map, unmap, focus, workspace switch and move, float, fullscreen,
;; directional focus and swap, Kaj tab reconciles with :tab-layouts/:below/:active nil,
;; awaiting/release-awaiting, 3-element split trees, title churn) on random outputs
;; (landscape, portrait, square, small) and varied :opts, with invariants checked after
;; every step, algebraic laws, direct layout/solve-node & neighbor-in-direction PBTs,
;; reach assertions, and a 20-30 window scale probe on 640x400.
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

(def ids (range 1 11))
(def classes ["com.mitchellh.ghostty" "google-chrome" "jetbrains-idea" "dev.engstrand.VarvPopup" "dev.engstrand.KajPane"])

(def gen-id (gen/elements ids))
(def gen-ws (gen/choose 1 10))
(def gen-ws-boundary (gen/frequency [[8 gen-ws] [1 (gen/elements [0 -1 11 99])]]))
(def gen-dir (gen/elements [:left :right :up :down]))

(def gen-opts
  (gen/hash-map
   :gaps-in (gen/elements [0 2 5 10])
   :gaps-out (gen/elements [0 4 9 16])
   :smart-gaps gen/boolean
   :tab-bar-height (gen/elements [12 18 28])
   ;; What layer surfaces' exclusive zones keep, [top right bottom left]: none,
   ;; a top or bottom bar, side docks, or all four.
   :reserved (gen/frequency [[4 (gen/return [0 0 0 0])]
                             [1 (gen/elements [[30 0 0 0] [0 0 40 0] [0 24 0 16] [12 8 20 4]])]])))

(def gen-output
  (gen/elements [[1600 1000] [2560 1440] [1280 800] [640 400]
                 [1000 1600] [800 800] [320 240]]))

;; A dialog's own size: polkit's, 1, around the largest float (20 less than an
;; output of gen-output) and far past it.
(def gen-side (gen/frequency [[3 (gen/elements [1 203 237 300 301 380 381 620 1580 1581 5000])] [1 (gen/choose 1 1600)]]))

(def gen-px (gen/elements [nil -50 0 40 120 200 5000]))

(def gen-cmd
  (gen/frequency
   [[6 (gen/tuple (gen/return :map) gen-id (gen/elements classes)
                  (gen/elements ["a" "_crx_popup" "b" "kaj-slot 1"]))]
    [3 (gen/tuple (gen/return :unmap) gen-id)]
    [3 (gen/tuple (gen/return :focus) gen-id)]
    [2 (gen/tuple (gen/return :focus-tab) gen-id)]
    [2 (gen/tuple (gen/return :switch) gen-ws-boundary)]
    [2 (gen/tuple (gen/return :move) gen-id gen-ws-boundary)]
    [2 (gen/tuple (gen/return :float) gen-id)]
    [1 (gen/tuple (gen/return :fullscreen) gen-id gen/boolean)]
    [1 (gen/tuple (gen/return :toggle-fullscreen) gen-id)]
    [2 (gen/tuple (gen/return :focus-dir) gen-dir)]
    [2 (gen/tuple (gen/return :swap-dir) gen-dir)]
    [2 (gen/tuple (gen/return :kaj) gen-ws-boundary
                  (gen/vector gen-id 0 3)
                  (gen/vector gen-id 0 2)
                  (gen/vector gen-id 0 2)
                  gen/boolean gen/boolean gen/boolean gen-px)]
    [1 (gen/tuple (gen/return :set-3elem-split) gen-ws (gen/elements [:hsplit :vsplit]) gen-id gen-id)]
    [1 (gen/tuple (gen/return :release-awaiting) (gen/elements [500 2000]))]
    [1 (gen/tuple (gen/return :title) gen-id gen/string-alphanumeric)]
    [2 (gen/tuple (gen/return :map-dialog) gen-id (gen/elements classes) gen-side gen-side)]
    [2 (gen/tuple (gen/return :draw) gen-id gen-side gen-side)]
    ;; Cmd+I's popup started ahead: it maps stashed, and Cmd+I shows it.
    [2 (gen/tuple (gen/return :map-warm) gen-id)]
    [2 (gen/tuple (gen/return :unstash) gen-id)]]))

(defn make-initial [output opts]
  (-> (fx/rules-state output)
      (update :opts merge opts)
      (state/set-rule {:name "kaj-await" :class #"^dev\.engstrand\.KajPane$"
                       :title #"^kaj-slot " :await-place true})
      (state/set-rule {:name "popup-warm" :class #"^dev\.engstrand\.VarvPopup$"
                       :title #"^varv: warm" :stash true})))

(defn apply-cmd [st [op a b c d e f g h]]
  (case op
    ;; Intentionally do NOT pre-check (contains? (:windows st) a): map-window itself must guard duplicate IDs.
    :map (state/map-window st {:id a :class b :title c :at 1000})
    :map-dialog (state/map-window st {:id a :class b :title "Authenticate" :at 1000 :dialog true :w c :h d})
    :draw (state/update-size st a b c)
    :unmap (state/unmap-window st a)
    :focus (state/focus-window st a)
    :focus-tab (state/focus-tab st a)
    :switch (state/switch-workspace st a)
    :move (state/move-to-workspace st a b)
    :float (state/toggle-float st a)
    :fullscreen (state/set-fullscreen st a b)
    :toggle-fullscreen (state/toggle-fullscreen st a)
    :focus-dir (state/focus-direction st a)
    :swap-dir (state/swap-direction st a)
    :kaj (let [tabs b
               tiled c
               hidden d
               ours? e
               use-tab-layouts? f
               nil-active? g
               below-px h
               active (when-not nil-active? (first tabs))
               below (when (and (seq tiled) (not= below-px 0)) {:window (first tiled) :px below-px})
               tab-layouts (when (and use-tab-layouts? (seq tabs))
                             (into {} (map-indexed
                                       (fn [i t]
                                         [t (if (and (zero? i) (seq tiled))
                                              (cond-> {:tiled tiled} below (assoc :below below))
                                              {:tiled (if (and (= i 1) (> (count tiled) 1)) [(second tiled)] [])})])
                                       tabs)))]
           (state/reconcile-kaj-tabs
            st
            (cond-> {:workspace a :tabs tabs :active active :tiled tiled :hidden hidden
                     :focus (when-not nil-active? (first tabs)) :ours? ours?}
              below (assoc :below below)
              tab-layouts (assoc :tab-layouts tab-layouts))))
    :set-3elem-split (let [ws (:active-ws st)
                           hidden (get-in st [:ws-hidden ws] #{})
                           cands (vec (filter #(and (not (get-in st [:windows % :floating]))
                                                    (not (contains? hidden %)))
                                              (get-in st [:ws-order ws] [])))]
                       (if (>= (count cands) 2)
                         (-> st
                             (assoc-in [:ws-trees ws] [b [:win (first cands)] [:win (second cands)]])
                             (update :ws-kaj-tabs dissoc ws))
                         st))
    :release-awaiting (state/release-awaiting st (+ 1000 a) 1500)
    :title (state/update-title st a b)
    :map-warm (state/map-window st {:id a :class "dev.engstrand.VarvPopup" :title "varv: warm popup" :at 1000})
    :unstash (state/unstash st a)))

(defn run-cmds [output opts cmds]
  (reductions apply-cmd (make-initial output opts) cmds))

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
        hidden-ws (get-in st [:ws-hidden ws] #{})
        solo-scanout? (and (get-in st [:opts :smart-gaps]) (nil? fs)
                           (empty? (filter :floating shown)) (empty? (:tab-bars solved))
                           (= 1 (count tiled)))
        ;; Windows tile in what exclusive zones leave.
        [rt rr rb rl] (get-in st [:opts :reserved] [0 0 0 0])
        area {:x rl :y rt :w (- vw rl rr) :h (- vh rt rb)}
        inner (if solo-scanout?
                area
                {:x (+ rl out) :y (+ rt out) :w (- (:w area) (* 2 out)) :h (- (:h area) (* 2 out))})]
    (cond-> []
      ;; Workspace bounds: active-ws and every window's :ws in 1..10.
      (not (<= 1 ws 10))
      (conj [:active-ws-out-of-bounds ws])
      (some (fn [[id w]] (not (<= 1 (:ws w) 10))) wins)
      (conj [:window-ws-out-of-bounds (keep (fn [[id w]] (when-not (<= 1 (:ws w) 10) [id (:ws w)])) wins)])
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
      ;; Explicitly hidden windows never show (unless fullscreen).
      (some #(and (not (:fullscreen %)) (contains? hidden-ws (:id %))) shown)
      (conj [:hidden-window-shown hidden-ws shown-ids])
      ;; A stashed window is on no workspace: not a window, never shown or focused.
      (some #(contains? wins %) (keys (:stashed st)))
      (conj [:stashed-and-mapped (keys (:stashed st))])
      (some #(contains? (:stashed st) %) (concat shown-ids [f] (mapcat val orders) (mapcat val (:focus-history st))))
      (conj [:stashed-window-in-use (keys (:stashed st)) shown-ids f])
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
      (and (seq tiled) (empty? (:tab-bars solved)) (nil? fs) (> (:w inner) (* 40 (max 1 gap) (count tiled)))
           (> (:h inner) (* 40 (max 1 gap) (count tiled)))
           (some (fn [[px py]]
                   (not-any? #(and (<= (- (:x %) gap) px (+ (:x %) (:w %) gap))
                                   (<= (- (:y %) gap) py (+ (:y %) (:h %) gap)))
                             tiled))
                 (for [i (range 1 40) j (range 1 25)]
                   [(+ (:x inner) (quot (* i (:w inner)) 40)) (+ (:y inner) (quot (* j (:h inner)) 25))])))
      (conj [:hole tiled])
      ;; Fullscreen covers the output, bottom-most, with only floats above it (T588).
      (and fs (some #{fs} shown-ids)
           (or (not= {:id fs :x 0 :y 0 :w vw :h vh} (select-keys (first shown) [:id :x :y :w :h]))
               (not-every? :floating (rest shown))))
      (conj [:fullscreen-not-alone shown]))))

(def layout-of #(mapv (fn [w] (select-keys w [:id :x :y :w :h :floating :fullscreen])) (:windows (state/solve-active %))))

;; ------------------------------------------------------------------ reach tracking

(def reach (atom {:fullscreen 0 :floating 0 :tabs 0 :tab-layouts 0 :below 0
                  :awaiting 0 :hidden 0 :portrait 0 :small-out 0 :smart-gaps 0 :reserved 0
                  :workspaces #{} :split3 0 :stashed 0 :stashed-over-fullscreen 0}))

(defn note-reach! [st]
  (let [[vw vh] (:output st)
        ws (:active-ws st)]
    (swap! reach
           (fn [r]
             (cond-> r
               (get-in st [:ws-fullscreen ws]) (update :fullscreen inc)
               (some :floating (vals (:windows st))) (update :floating inc)
               (seq (:ws-trees st)) (update :tabs inc)
               (some :tabs (vals (:ws-kaj-tabs st))) (update :tab-layouts inc)
               (some (fn [[_ rt]] (some :below (vals (:layouts rt)))) (:ws-kaj-tabs st)) (update :below inc)
               (seq (:awaiting st)) (update :awaiting inc)
               (some seq (vals (:ws-hidden st))) (update :hidden inc)
               (< vw vh) (update :portrait inc)
               (<= vw 320) (update :small-out inc)
               (get-in st [:opts :smart-gaps]) (update :smart-gaps inc)
               (some pos? (get-in st [:opts :reserved])) (update :reserved inc)
               (seq (:stashed st)) (update :stashed inc)
               (and (seq (:stashed st)) (get-in st [:ws-fullscreen ws])) (update :stashed-over-fullscreen inc)
               (some #(and (vector? %) (#{:hsplit :vsplit} (first %)) (= 3 (count %))) (vals (:ws-trees st))) (update :split3 inc)
               true (update :workspaces conj ws))))))

;; ------------------------------------------------------------------ properties

;; Half the runs start with the first few windows open: a Kaj spec then names
;; panes that exist, not mostly ids no window has.
(def gen-start
  (gen/frequency [[1 (gen/return [])]
                  [1 (gen/fmap (fn [n] (mapv #(vector :map % "com.mitchellh.ghostty" "a") (take n ids)))
                               (gen/choose 1 (count ids)))]]))

(def gen-run
  (gen/tuple gen-output gen-opts
             (gen/fmap (fn [[start cmds]] (into start cmds)) (gen/tuple gen-start (gen/vector gen-cmd 0 40)))))

(def invariants
  (prop/for-all [[output opts cmds] gen-run]
    (let [sts (run-cmds output opts cmds)]
      (doseq [st sts] (note-reach! st))
      (every? empty? (map problems sts)))))

(defn law
  "Whether F holds from every state a run ([output opts cmds]) reaches."
  [f]
  (fn [[output opts cmds]] (every? f (run-cmds output opts cmds))))

(def fresh-id 99)

(def dialog-reach (atom {:over-fullscreen 0 :beside-tiles 0 :larger-than-output 0 :redrawn 0 :ruled-tiled 0}))

(def prop-dialog-shows-as-drawn
  ;; A dialog opens focused and centred at the size it drew, as large as the
  ;; output lets it be, follows its later sizes, and moves no other window. A rule
  ;; that tiles it wins, and then what it draws moves nothing.
  (prop/for-all [[output opts cmds] gen-run
                 sizes (gen/vector (gen/tuple gen-side gen-side) 1 4)]
    (let [st (peek (vec (run-cmds output (assoc opts :smart-gaps false) cmds)))
          [vw vh] output
          dialog {:id fresh-id :class "polkit" :title "Authenticate" :dialog true :w (ffirst sizes) :h (second (first sizes))}
          sts (reductions (fn [s [w h]] (state/update-size s fresh-id w h)) (state/map-window st dialog) (rest sizes))
          others (fn [s] (set (remove #(= fresh-id (:id %)) (layout-of s))))
          tiled (state/map-window (state/set-rule st {:name "tile" :class #"^polkit$" :float false}) dialog)]
      (swap! dialog-reach
             #(cond-> %
                (get-in st [:ws-fullscreen (:active-ws st)]) (update :over-fullscreen inc)
                (some (complement :floating) (layout-of st)) (update :beside-tiles inc)
                (some (fn [[w h]] (or (> w vw) (> h vh))) sizes) (update :larger-than-output inc)
                (next sizes) (update :redrawn inc)
                (not (:floating (peek (:windows (state/solve-active tiled))))) (update :ruled-tiled inc)))
      (and (every? true?
                   (map (fn [s [w h]]
                          (let [r (peek (:windows (state/solve-active s)))]
                            (and (= fresh-id (:id r) (:focused s))
                                 (:floating r)
                                 (= [(min w (- vw 20)) (min h (- vh 20))] [(:w r) (:h r)])
                                 (<= 0 (- vw (:x r) (:x r) (:w r)) 1)
                                 (<= 0 (- vh (:y r) (:y r) (:h r)) 1)
                                 (= (others st) (others s)))))
                        sts sizes))
           (not (get-in tiled [:windows fresh-id :floating]))
           (= (layout-of tiled) (layout-of (state/update-size tiled fresh-id 300 301)))))))

(def laws
  {;; xmonad's prop_insert_delete: opening a window and closing it again restores
   ;; the layout and the focus (unless a window was fullscreen: opening one ends it).
   :map-then-unmap-is-identity
   (law (fn [st] (let [st' (-> st (state/map-window {:id fresh-id :class "foot"}) (state/unmap-window fresh-id))]
                   (or (get-in st [:ws-fullscreen (:active-ws st)])
                       (and (= (layout-of st) (layout-of st')) (= (:focused st) (:focused st')))))))
   ;; Duplicate map-window ID is a safe no-op (never duplicates in :ws-order).
   :duplicate-map-is-noop
   (law (fn [st] (every? (fn [id] (= st (state/map-window st {:id id :class "foot" :title "dup"})))
                         (concat (keys (:windows st)) (keys (:stashed st))))))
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
   ;; A float focused above another window's fullscreen (T588) takes the fullscreen over
   ;; on its first toggle, so the law holds where the focused window owns it or none does.
   :fullscreen-twice
   (law (fn [st] (let [f (:focused st)
                       fs (get-in st [:ws-fullscreen (:active-ws st)])]
                   (or (nil? f) (and fs (not= fs f))
                       (= (layout-of st) (layout-of (-> st (state/toggle-fullscreen f) (state/toggle-fullscreen f))))))))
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
   ;; Unrelated events leave the layout and layout-key alone.
   :title-change-keeps-layout-and-key
   (law (fn [st] (every? (fn [id]
                           (let [st' (state/update-title st id "new title")]
                             (and (= (layout-of st) (layout-of st'))
                                  (= (state/layout-key st) (state/layout-key st')))))
                         (keys (:windows st)))))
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
   ;; Non-vacuous hidden-placement oracle: every window in hidden-placements MUST
   ;; actually show when focused, with the exact [w h] predicted!
   ;; A stashed window shows by unstash, a fullscreen pane Kaj hides (focus-window
   ;; leaves those hidden) by a switch to its workspace, the rest by focus.
   :hidden-placement-is-final
   (law (fn [st] (every? (fn [{:keys [id w h]}]
                           (let [ws (get-in st [:windows id :ws])
                                 st' (cond (contains? (:stashed st) id) (state/unstash st id)
                                           (and (= id (get-in st [:ws-fullscreen ws])) (contains? (get-in st [:ws-hidden ws]) id)) (state/switch-workspace st ws)
                                           :else (state/focus-window st id))
                                 r (some #(when (= id (:id %)) %) (:windows (state/solve-active st')))]
                             (and (some? r) (= [w h] [(:w r) (:h r)]))))
                         (state/hidden-placements st))))
   ;; Under :smart-gaps true, a single tiled window with no floats or tab-bars
   ;; fills the output with radius 0 (direct-scanout eligible) and never breaks bounds.
   :smart-gaps-solo-is-direct-scanout
   (law (fn [st]
          (let [st' (assoc-in st [:opts :smart-gaps] true)
                ws (:active-ws st')
                [vw vh] (:output st')
                floats (filterv #(let [w (get-in st' [:windows %])]
                                   (and (:floating w) (not (contains? (get-in st' [:ws-hidden ws] #{}) %))))
                                (get-in st' [:ws-order ws] []))
                fs (get-in st' [:ws-fullscreen ws])
                {:keys [windows tab-bars]} (state/solve-active st')]
            (and (every? (fn [{:keys [x y w h]}]
                           (and (pos? w) (pos? h) (>= x 0) (>= y 0)
                                (<= (+ x w) vw) (<= (+ y h) vh)))
                         windows)
                 (if (and (nil? fs) (empty? floats) (empty? tab-bars) (= 1 (count windows)))
                   (let [r (first windows)
                         [rt rr rb rl] (get-in st' [:opts :reserved] [0 0 0 0])]
                     (and (= rl (:x r)) (= rt (:y r)) (= (- vw rl rr) (:w r)) (= (- vh rt rb) (:h r)) (= 0 (:radius r))))
                   true)))))
   ;; Cmd+I: a stashed popup shows at once on the workspace that shows,
   ;; above all else and with the keys, even over a fullscreen window, and
   ;; closing it gives the focus back to the window it opened over.
   :unstash-shows-focused-then-returns-focus
   (law (fn [st] (every? (fn [{:keys [id]}]
                           (let [st' (state/unstash st id)
                                 shown (:windows (state/solve-active st'))]
                             (and (= id (:focused st'))
                                  (= id (:id (last shown)))
                                  (= (:active-ws st) (get-in st' [:windows id :ws]))
                                  ;; The rest still show (where smart gaps allow; the focused float drew on top).
                                  (= (set (map :id (layout-of st))) (set (map :id (remove #(= id (:id %)) (layout-of st')))))
                                  (= (:focused st) (:focused (state/unmap-window st' id))))))
                         (state/stashed st))))
   ;; Starting the popup ahead changes nothing that shows; closing it unseen neither.
   :stash-is-unseen
   (law (fn [st] (let [st' (state/map-window st {:id fresh-id :class "dev.engstrand.VarvPopup" :title "varv: warm popup"})]
                   (and (contains? (:stashed st') fresh-id)
                        (= (layout-of st) (layout-of st'))
                        (= (:focused st) (:focused st'))
                        (= st (state/unmap-window st' fresh-id))))))
   ;; snapshot / take-restore round-trip preserves workspace and floating flags.
   :snapshot-restore-roundtrip
   (law (fn [st]
          (let [snap (state/snapshot st)
                rebuilt (reduce (fn [s [i w]]
                                  (state/map-window s {:id (+ 100 i) :class (:class w) :title (:title w)}))
                                (assoc (state/initial-state (:output st)) :restore (:windows snap))
                                (map-indexed vector (reverse (:windows snap))))]
            (and (empty? (:restore rebuilt))
                 (= (frequencies (map (juxt :class :title :ws :floating) (vals (:windows st))))
                    (frequencies (map (juxt :class :title :ws :floating) (vals (:windows rebuilt)))))))))})

;; Runs the properties above shrank to, each a bug fixed since: they run first,
;; against the invariants and every law.
(def shrunk-runs
  (let [term "com.mitchellh.ghostty"
        maps (fn [& ids] (mapv #(vector :map % term "a") ids))]
    (into {}
          (for [[k cmds]
                {:pane-two-tabs-share [[:map 8 term "a"] [:map 5 term "_crx_popup"] [:map 6 term "a"]
                                       [:kaj 2 [8 6] [1 5] [] false true false nil]]
                 :float-twice-over-fullscreen [[:map-dialog 4 term 1 1] [:map-dialog 2 term 1 1] [:map 1 term "a"]
                                               [:toggle-fullscreen 1] [:focus 4]]
                 :hidden-pane-leaves-fullscreen [[:map 2 "dev.engstrand.KajPane" "kaj-slot 1"]
                                                 [:toggle-fullscreen 2] [:fullscreen 2 false]]
                 :floated-active-tab [[:map-dialog 6 term 1 1] [:map 7 term "a"] [:map 8 term "a"]
                                      [:kaj 2 [6 8] [7] [] false true false nil]]
                 :floated-tab-tiles-back [[:map 1 term "a"] [:map 2 term "_crx_popup"]
                                          [:kaj 3 [1 2] [] [] false false false nil] [:switch 3] [:float 2]]
                 :swap-tab-with-window (into (maps 1 2) [[:kaj 1 [1] [] [] true true false nil] [:swap-dir :right]])
                 :swap-active-tab (into (maps 1 2 8) [[:kaj 1 [1 2] [8] [] false false false 0]
                                                      [:focus 2] [:focus 8] [:swap-dir :left]])
                 :swap-with-floated-tab (into (maps 1 2 3) [[:float 2] [:kaj 1 [3 2] [] [] false false false nil]
                                                            [:focus 1] [:swap-dir :left]])
                 :focused-stand-in-tab (into (maps 4 1) [[:map-dialog 10 term 1 1] [:focus 4]
                                                         [:kaj 1 [10 4] [1] [] false true false nil]])
                 :close-active-tab (into (maps 1 2 3 4) [[:kaj 8 [1 3] [2 4] [] false true false nil]
                                                         [:unmap 1] [:switch 8]])}]
            [k [[1600 1000] {:gaps-in 0 :gaps-out 0 :smart-gaps false :tab-bar-height 12 :reserved [0 0 0 0]} cmds]]))))

(def broken-shrunk-runs
  (vec (for [[k [output opts cmds :as run]] shrunk-runs
             [p holds?] (assoc laws :invariants (fn [_] (every? (comp empty? problems) (run-cmds output opts cmds))))
             :when (not (holds? run))]
         [k p])))

;; ------------------------------------------------------------------ direct pure PBTs

(def prop-heir
  (prop/for-all [old (gen/fmap vec (gen/set (gen/choose 1 12) {:min-elements 1 :max-elements 8}))
                 active (gen/choose 1 12)
                 new (gen/fmap vec (gen/set (gen/choose 1 12) {:min-elements 1 :max-elements 8}))]
    (let [h (state/heir old active new)
          stays (set new)]
      (and (contains? stays h)
           (if (contains? stays active) (= h active) true)))))

(def prop-workspace-rule-clamping
  (prop/for-all [bad-ws (gen/elements [-5 0 11 42])]
    (let [st (-> (state/initial-state)
                 (state/set-rule {:name "bad" :class #"bad" :workspace bad-ws})
                 (state/map-window {:id 1 :class "bad"}))]
      (and (<= 1 (get-in st [:windows 1 :ws]) 10)
           (empty? (problems st))))))

(def gen-direct-tree
  (gen/recursive-gen
   (fn [inner]
     (gen/one-of
      [(gen/tuple (gen/elements [:hsplit :vsplit]) inner inner) ; 3-element without meta
       (gen/tuple (gen/elements [:hsplit :vsplit])
                  (gen/hash-map :ratio (gen/elements [-1.0 0.0 0.01 0.5 0.99 1.0 2.5]))
                  inner inner)
       (gen/tuple (gen/return :vsplit)
                  (gen/hash-map :bottom-px (gen/elements [-100 -1 0 1 40 200 5000]))
                  inner inner)]))
   (gen/one-of
    [(gen/tuple (gen/return :win) (gen/choose 1 50))
     (gen/tuple (gen/return :tabs)
                (gen/hash-map :id (gen/return :t) :active (gen/choose 1 50)
                              :bar-height (gen/elements [0 18 60]) :always-bar gen/boolean)
                (gen/vector (gen/choose 1 50) 0 4))
     (gen/tuple (gen/return :dwindle) (gen/vector (gen/choose 1 50) 0 8))])))

(def prop-solve-node-bounds
  ;; Direct layout/solve-node property over extreme sizes, unclamped ratios, negative :bottom-px,
  ;; small :tabs heights, and 3-element splits: every output rect has w>=1, h>=1 and stays inside bounds!
  (prop/for-all [tree gen-direct-tree
                 bw (gen/elements [1 2 3 5 6 7 20 100 640])
                 bh (gen/elements [1 2 3 5 6 7 15 20 100 400])
                 gap (gen/elements [0 5 12])]
    (let [bounds {:x 10 :y 20 :w bw :h bh}
          {:keys [windows tab-bars]} (layout/solve-node tree bounds {:gaps-in gap :tab-bar-height 18 :tab-bar-gap 6})
          in-bounds? (fn [{:keys [x y w h]}]
                       (and (>= w 1) (>= h 1)
                            (>= x (:x bounds)) (>= y (:y bounds))
                            (<= (+ x w) (+ (:x bounds) (:w bounds)))
                            (<= (+ y h) (+ (:y bounds) (:h bounds)))))]
      (and (every? in-bounds? windows)
           (every? in-bounds? tab-bars)))))

(def prop-solve-workspace-tiny-and-zero
  ;; Fullscreen on 0x0 and floats on tiny viewports must always produce w>=1, h>=1 and non-negative centered coords.
  (prop/for-all [vw (gen/elements [0 1 10 20 21 320])
                 vh (gen/elements [0 1 10 20 21 240])
                 fs? gen/boolean
                 fw (gen/elements [nil -10 0 100 900])
                 fh (gen/elements [nil -10 0 100 900])]
    (let [floats [{:id 2 :w fw :h fh :center true}]
          {:keys [windows]} (layout/solve-workspace [:win 1] floats (when fs? 1) [vw vh] {})]
      (every? (fn [{:keys [x y w h]}] (and (>= w 1) (>= h 1) (>= x 0) (>= y 0))) windows))))

(def prop-neighbor-in-direction
  ;; neighbor-in-direction never returns cur-id, always returns an existing rect id, and strictly
  ;; respects the requested half-plane (> 5 px in direction).
  (prop/for-all [rects (gen/fmap (fn [rs] (vec (map-indexed (fn [i [x y w h]] {:id (inc i) :x x :y y :w w :h h}) rs)))
                                 (gen/vector (gen/tuple (gen/choose 0 1000) (gen/choose 0 1000)
                                                        (gen/choose 20 300) (gen/choose 20 300)) 1 12))
                 dir gen-dir]
    (let [cur (first rects)
          cur-id (:id cur)
          nb-id (layout/neighbor-in-direction rects cur-id dir)]
      (if (nil? nb-id)
        true
        (let [nb (some #(when (= nb-id (:id %)) %) rects)
              cx (+ (:x cur) (* 0.5 (:w cur))) cy (+ (:y cur) (* 0.5 (:h cur)))
              rx (+ (:x nb) (* 0.5 (:w nb))) ry (+ (:y nb) (* 0.5 (:h nb)))]
          (and (not= nb-id cur-id)
               (some? nb)
               (case dir
                 :left (< (- rx cx) -5)
                 :right (> (- rx cx) 5)
                 :up (< (- ry cy) -5)
                 :down (> (- ry cy) 5))))))))

(def prop-scale-dwindle-640x400
  ;; Scale probe: 20-30 windows tiled on 640x400 (and 320x240) must NEVER overflow,
  ;; overlap, or lose any window!
  (prop/for-all [n (gen/choose 20 30)
                 out (gen/elements [[640 400] [320 240]])]
    (let [st (reduce (fn [s id] (state/map-window s {:id id :class "foot" :title (str "w" id)}))
                     (state/initial-state out)
                     (range 1 (inc n)))]
      (empty? (problems st)))))

(def focus-tab-reach (atom {:shared-pane 0 :floating-pane 0 :recent-non-floating 0}))

(def prop-focus-tab-activates-and-picks-non-floating
  ;; Switching to a Kaj tab via state/focus-tab ALWAYS activates that tab first
  ;; (even if its most recently focused pane is floating or shared with the
  ;; currently active tab) and focuses its most recent non-floating pane.
  (prop/for-all [share-pane? gen/boolean
                 float-pane? gen/boolean
                 focus-seq (gen/vector (gen/elements [1 2 3 4]) 1 8)]
    (let [ws 1
          st0 (reduce (fn [s id] (state/map-window s {:id id :class "dev.engstrand.KajPane" :title (str "p" id)}))
                      (state/initial-state [1600 1000])
                      [1 2 3 4])
          tab1-tiled (if share-pane? [3] [])
          tab2-tiled [3 4]
          st1 (if float-pane? (state/toggle-float st0 4) st0)
          st2 (state/reconcile-kaj-tabs
               st1
               {:workspace ws
                :tabs [1 2]
                :active 1
                :tiled tab1-tiled
                :focus 1
                :tab-layouts {1 {:tiled tab1-tiled}
                              2 {:tiled tab2-tiled}}})
          st3 (reduce state/focus-window st2 focus-seq)
          ;; Ensure tab 1 is active before we switch to tab 2.
          st4 (state/focus-tab st3 1)
          ;; Focus pane 4 (or shared pane 3) so it sits at the tip of focus-history.
          st5 (cond-> st4
                float-pane? (state/focus-window 4)
                (and share-pane? (not float-pane?)) (state/focus-window 3))
          st6 (state/focus-tab st5 2)
          active-tab (some (fn [[_ m _]] (when (map? m) (:active m)))
                           (filter #(and (vector? %) (= :tabs (first %)))
                                   (tree-seq vector? seq (get-in st6 [:ws-trees ws]))))
          non-floating-owned (set (remove #(get-in st6 [:windows % :floating]) [2 3 4]))
          expected-focus (or (some non-floating-owned (rseq (get-in st5 [:focus-history ws] []))) 2)]
      (swap! focus-tab-reach
             #(cond-> %
                (and share-pane? (= 2 active-tab)) (update :shared-pane inc)
                (and float-pane? (= 2 active-tab) (not= 4 (:focused st6))) (update :floating-pane inc)
                (and (not= 2 expected-focus) (= expected-focus (:focused st6))) (update :recent-non-floating inc)))
      (and (empty? (problems st6))
           (= ws (:active-ws st6))
           (= 2 active-tab)
           (= expected-focus (:focused st6))
           (not (get-in st6 [:windows (:focused st6) :floating]))))))

;; ------------------------------------------------------------------ runner

(defn check [idx k p & {:keys [cases] :or {cases n-tests}}]
  (let [s (+ seed idx)
        r (tc/quick-check cases p :seed s :max-size 40)]
    (if (:pass? r)
      (println "  ok  " k (str "(" (:num-tests r) " cases, seed " s ")"))
      (println "  FAIL" k (str "(seed " s ")") "smallest:" (pr-str (get-in r [:shrunk :smallest]))))
    (assoc r :name k :seed s)))

(defn explain
  "For a failing invariants case, the first state's problems."
  [[output opts cmds]]
  (some (fn [[i st]] (when (seq (problems st)) [i (take i cmds) (problems st)]))
        (map-indexed vector (run-cmds output opts cmds))))

(def all-props
  (into [[:invariants invariants n-tests]
         [:dialog-shows-as-drawn prop-dialog-shows-as-drawn n-tests]
         [:heir prop-heir n-tests]
         [:workspace-rule-clamping prop-workspace-rule-clamping 40]
         [:solve-node-bounds prop-solve-node-bounds n-tests]
         [:solve-workspace-tiny-and-zero prop-solve-workspace-tiny-and-zero 200]
         [:neighbor-in-direction prop-neighbor-in-direction n-tests]
         [:scale-dwindle-640x400 prop-scale-dwindle-640x400 50]
         [:focus-tab prop-focus-tab-activates-and-picks-non-floating n-tests]]
        (for [[k holds?] laws] [k (prop/for-all [run gen-run] (holds? run)) n-tests])))

(def results
  (do (println "layout properties: base seed" seed "cases" n-tests)
      (vec (map-indexed (fn [i [k p c]] (check i k p :cases c)) all-props))))

(let [r @reach
      reach-ok (and (pos? (:fullscreen r)) (pos? (:floating r)) (pos? (:tabs r))
                    (pos? (:tab-layouts r)) (pos? (:below r)) (pos? (:awaiting r))
                    (pos? (:hidden r)) (pos? (:portrait r)) (pos? (:small-out r))
                    (pos? (:smart-gaps r)) (pos? (:reserved r)) (pos? (:split3 r)) (>= (count (:workspaces r)) 5)
                    (pos? (:stashed r)) (pos? (:stashed-over-fullscreen r))
                    (every? pos? (vals @dialog-reach))
                    (every? pos? (vals @focus-tab-reach)))
      bad (remove :pass? results)]
  (println "  reach:" (update r :workspaces count) "dialogs:" @dialog-reach "focus-tab:" @focus-tab-reach)
  (when-not reach-ok
    (println "  FAIL reach assertion:" r @dialog-reach))
  (doseq [[k p] broken-shrunk-runs]
    (println "  FAIL shrunk run" k "breaks" p))
  (doseq [res bad :when (= :invariants (:name res))]
    (println "  first broken state:" (pr-str (explain (first (get-in res [:shrunk :smallest]))))))
  (if (or (seq bad) (seq broken-shrunk-runs) (not reach-ok))
    (do (println "layout properties:" (+ (count bad) (count broken-shrunk-runs)) "failed") (System/exit 1))
    (println "layout properties: all pass")))
