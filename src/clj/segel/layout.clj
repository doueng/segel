(ns segel.layout
  "Pure declarative window layout solver for segel.

  A workspace layout is Clojure data (Hiccup for windows):
    [:win id]
    [:hsplit {:ratio 0.55} left right]
    [:vsplit {:ratio 0.5}  top bottom]
    [:vsplit {:bottom-px 180} top bottom]   ; bottom keeps 180 px, top the rest
    [:tabs   {:id :kaj :active id :bar-height 18} [id1 id2 id3]]
    [:dwindle [id1 id2 id3 ...]]

  Solving takes (tree, bounds, opts) -> {:windows [...] :tab-bars [...]}
  with exact integer coordinates snapped cleanly for the M1 Air's 1.6x (8/5) scale."
  (:require [clojure.string :as str]))

(def default-opts
  {:gaps-in 5
   :gaps-out 9
   :radius 11
   :smart-gaps false
   :tab-bar-height 18
   ;; As far from its windows as its pills are apart (segel.ui/tab-gap).
   :tab-bar-gap 6
   :scale 1.6
   ;; The drop-down terminal: the share of the output's height it
   ;; covers from the top edge, and how long its spring slide takes (0: at
   ;; once).
   :drop-height 0.5
   :drop-ms 360})

(defn work-area
  "The part {:x :y :w :h} of a [VW VH] output windows tile in: all of it but
  what layer-shell exclusive zones (:reserved [top right bottom left] in
  OPTS, a bar's height say) keep, at least 1x1."
  [[vw vh] opts]
  (let [[t r b l] (or (:reserved opts) [0 0 0 0])
        x (max 0 (min l (dec vw)))
        y (max 0 (min t (dec vh)))]
    {:x x :y y :w (max 1 (- vw x (max 0 r))) :h (max 1 (- vh y (max 0 b)))}))

(defn snap-coord
  "Snap a logical coordinate so (logical * scale) lands near a physical pixel."
  [v]
  (long (Math/round (double v))))

(defn- clamp-ratio [raw]
  (let [d (double (if (number? raw) raw 0.5))]
    (if (Double/isNaN d) 0.5 (max 0.0 (min 1.0 d)))))

(defn- dwindle-tree
  "Build a dwindle spiral tree from a vector of window IDs, matching Hyprland's
  dwindle (force_split = 2, preserve_split = true). When remaining space W x H
  minus GAP would collapse a 0.5 spiral below 2 px, falls back to a balanced
  split so dense workspaces never overflow or overlap."
  ([ids horiz?] (dwindle-tree ids horiz? 1600 1000 5))
  ([ids horiz? w h gap]
   (let [n (count ids)]
     (cond
       (= n 0) nil
       (= n 1) [:win (first ids)]
       (= n 2) [(if horiz? :hsplit :vsplit) {:ratio 0.5} [:win (first ids)] [:win (second ids)]]
       :else
       (let [depth (quot (dec n) 2)
             g (max 0 gap)
             ;; Each halving on an axis consumes g plus half the remainder.
             spiral-ok? (and (>= w 4) (>= h 4)
                             (< depth 20)
                             (>= (min w h) (* (+ 2 g) (bit-shift-left 1 depth))))
             avail-w (max 2 (- w (min g (max 0 (- w 2)))))
             avail-h (max 2 (- h (min g (max 0 (- h 2)))))
             lw (if horiz? (quot avail-w 2) w)
             lh (if horiz? h (quot avail-h 2))
             rw (if horiz? (- avail-w lw) w)
             rh (if horiz? h (- avail-h lh))]
         (if spiral-ok?
           [(if horiz? :hsplit :vsplit)
            {:ratio 0.5}
            [:win (first ids)]
            (dwindle-tree (subvec (vec ids) 1) (not horiz?) rw rh g)]
           (let [half (quot n 2)]
             [(if horiz? :hsplit :vsplit)
              {:ratio 0.5}
              (dwindle-tree (subvec (vec ids) 0 half) (not horiz?) lw lh g)
              (dwindle-tree (subvec (vec ids) half) (not horiz?) rw rh g)])))))))

(defn solve-node
  "Recursively solve a declarative layout node within rect {:x :y :w :h}.
  Returns {:windows [...] :tab-bars [...]}."
  [node {:keys [x y w h]} opts]
  (if (or (nil? node) (<= w 0) (<= h 0))
    {:windows [] :tab-bars []}
    (let [tag (first node)
          gap (:gaps-in opts 5)
          rad (:radius opts 11)]
      (case tag
        :win
        (let [id (second node)]
          {:windows [{:id id
                      :x (snap-coord x)
                      :y (snap-coord y)
                      :w (max 1 (snap-coord w))
                      :h (max 1 (snap-coord h))
                      :radius rad
                      :border-w 0
                      :opacity 1.0
                      :floating false
                      :fullscreen false}]
           :tab-bars []})

        :dwindle
        (let [ids (vec (second node))]
          (if (empty? ids)
            {:windows [] :tab-bars []}
            (solve-node (dwindle-tree ids (>= w h) w h gap) {:x x :y y :w w :h h} opts)))

        :hsplit
        (let [[_ meta-or-a b maybe-c] node
              has-meta? (map? meta-or-a)
              ratio (clamp-ratio (if has-meta? (:ratio meta-or-a 0.5) 0.5))
              left-node (if has-meta? b meta-or-a)
              right-node (if has-meta? maybe-c b)]
          (if (< w 2)
            (let [lres (solve-node left-node {:x x :y y :w w :h h} opts)
                  rres (solve-node right-node {:x x :y y :w w :h h} opts)]
              {:windows (into (:windows lres) (:windows rres))
               :tab-bars (into (:tab-bars lres) (:tab-bars rres))})
            (let [eff-gap (min (max 0 gap) (- w 2))
                  avail (- w eff-gap)
                  lw (max 1 (min (dec avail) (snap-coord (* avail ratio))))
                  rw (- avail lw)
                  lres (solve-node left-node {:x x :y y :w lw :h h} opts)
                  rres (solve-node right-node {:x (+ x lw eff-gap) :y y :w rw :h h} opts)]
              {:windows (into (:windows lres) (:windows rres))
               :tab-bars (into (:tab-bars lres) (:tab-bars rres))})))

        :vsplit
        (let [[_ meta-or-a b maybe-c] node
              has-meta? (map? meta-or-a)
              ratio (clamp-ratio (if has-meta? (:ratio meta-or-a 0.5) 0.5))
              top-node (if has-meta? b meta-or-a)
              bot-node (if has-meta? maybe-c b)]
          (if (< h 2)
            (let [tres (solve-node top-node {:x x :y y :w w :h h} opts)
                  bres (solve-node bot-node {:x x :y y :w w :h h} opts)]
              {:windows (into (:windows tres) (:windows bres))
               :tab-bars (into (:tab-bars tres) (:tab-bars bres))})
            (let [eff-gap (min (max 0 gap) (- h 2))
                  avail (- h eff-gap)
                  ;; A fixed bottom (a terminal pane sized in rows, T415) keeps
                  ;; its height while the top takes the rest, at least a third.
                  bottom-px (when has-meta? (:bottom-px meta-or-a))
                  th (max 1 (min (dec avail)
                                 (if bottom-px
                                   (max (snap-coord (/ avail 3.0))
                                        (- avail (max 1 (snap-coord bottom-px))))
                                   (snap-coord (* avail ratio)))))
                  bh (- avail th)
                  tres (solve-node top-node {:x x :y y :w w :h th} opts)
                  bres (solve-node bot-node {:x x :y (+ y th eff-gap) :w w :h bh} opts)]
              {:windows (into (:windows tres) (:windows bres))
               :tab-bars (into (:tab-bars tres) (:tab-bars bres))})))

        :tabs
        (let [[_ meta-map members] node
              members (vec members)]
          (if (empty? members)
            {:windows [] :tab-bars []}
            (let [active (if (some #(= % (:active meta-map)) members)
                           (:active meta-map)
                           (first members))
                  show-bar? (or (> (count members) 1) (:always-bar meta-map true))
                  raw-bar-h (max 0 (snap-coord (or (:bar-height meta-map) (:tab-bar-height opts 18))))
                  raw-bar-gap (max 0 (snap-coord (:tab-bar-gap opts 2)))
                  bar-h (if show-bar? (min raw-bar-h (max 0 (- h 1))) 0)
                  bar-gap (if show-bar? (min raw-bar-gap (max 0 (- h bar-h 1))) 0)
                  win-y (+ y bar-h bar-gap)
                  win-h (max 1 (- h bar-h bar-gap))]
              {:windows [{:id active
                          :x (snap-coord x)
                          :y (snap-coord win-y)
                          :w (max 1 (snap-coord w))
                          :h (max 1 (snap-coord win-h))
                          :radius rad
                          :border-w 0
                          :opacity 1.0
                          :floating false
                          :fullscreen false}]
               :tab-bars (if (and show-bar? (pos? bar-h))
                           [{:id (:id meta-map :tabs)
                             :x (snap-coord x)
                             :y (snap-coord y)
                             :w (max 1 (snap-coord w))
                             :h bar-h
                             :members members
                             :active active}]
                           [])})))

        {:windows [] :tab-bars []}))))

(defn solve-workspace
  "Solve an entire workspace given:
    - tree: declarative layout tree for tiled windows (or nil)
    - floats: seq of {:id :w :h :x :y :center :border-w :border-color}
    - fullscreen-id: optional window ID occupying the entire output (direct scanout
      while no float shows above it; floats stay on top, T588)
    - [vw vh]: logical output dimensions (1600x1000 on M1 Air)
    - opts: gaps & corner radius"
  [tree floats fullscreen-id [vw vh] opts]
  (let [opts (merge default-opts opts)
        max-fw (max 1 (if (> vw 20) (- vw 20) vw))
        max-fh (max 1 (if (> vh 20) (- vh 20) vh))
        float-rects
        (fn [floats]
          (mapv (fn [{:keys [id x y w h center border-w border-color]}]
                  (let [fw (max 1 (min (snap-coord (or w 800)) max-fw))
                        fh (max 1 (min (snap-coord (or h 500)) max-fh))
                        fx (if (or center (nil? x)) (max 0 (quot (- vw fw) 2)) x)
                        fy (if (or center (nil? y)) (max 0 (quot (- vh fh) 2)) y)]
                    {:id id
                     :x (snap-coord fx)
                     :y (snap-coord fy)
                     :w (max 1 (snap-coord fw))
                     :h (max 1 (snap-coord fh))
                     :radius (:radius opts 11)
                     :border-w (or border-w 0)
                     :border-color border-color
                     :opacity 1.0
                     :floating true
                     :fullscreen false}))
                floats))]
    (if fullscreen-id
      {:windows (into [{:id fullscreen-id
                        :x 0 :y 0 :w (max 1 (snap-coord vw)) :h (max 1 (snap-coord vh))
                        :radius 0 :border-w 0 :opacity 1.0
                        :floating false :fullscreen true}]
                      (float-rects (remove #(= fullscreen-id (:id %)) floats)))
       :tab-bars []}
      (let [out (:gaps-out opts 9)
            area (work-area [vw vh] opts)
            inner {:x (+ (:x area) out) :y (+ (:y area) out) :w (- (:w area) (* 2 out)) :h (- (:h area) (* 2 out))}
            tiled (solve-node tree inner opts)
            solo-scanout? (and (:smart-gaps opts false)
                               (empty? floats)
                               (empty? (:tab-bars tiled))
                               (= 1 (count (:windows tiled))))
            tiled (if solo-scanout?
                    {:windows [(assoc (first (:windows tiled))
                                      :x (:x area) :y (:y area) :w (max 1 (snap-coord (:w area))) :h (max 1 (snap-coord (:h area)))
                                      :radius 0 :border-w 0)]
                     :tab-bars []}
                    tiled)]
        {:windows (into (:windows tiled) (float-rects floats))
         :tab-bars (:tab-bars tiled)}))))

(defn dropdown-rect
  "Where the drop-down shows on a [VW VH] output: top-aligned (its top on
  the output's top edge), :drop-height of the height, as wide as the tiled
  area (inset by :gaps-out on the sides)."
  [[vw vh] opts]
  (let [opts (merge default-opts opts)
        out (max 0 (min (snap-coord (:gaps-out opts 9)) (quot (dec (max 1 vw)) 2)))
        share (let [s (:drop-height opts)] (if (number? s) (max 0.1 (min 1.0 (double s))) 0.5))]
    {:x out
     :y 0
     :w (max 1 (- vw (* 2 out)))
     :h (max 1 (snap-coord (* vh share)))
     :radius (:radius opts 11)
     :border-w 0
     :opacity 1.0
     :floating true
     :fullscreen false}))

(defn neighbor-in-direction
  "Pure geometric directional focus/move lookup among placed window rects."
  [rects cur-id dir]
  (when-let [cur (some #(when (= (:id %) cur-id) %) rects)]
    (let [cx (+ (:x cur) (* 0.5 (:w cur)))
          cy (+ (:y cur) (* 0.5 (:h cur)))
          candidates
          (for [r rects
                :when (not= (:id r) cur-id)
                :let [rx (+ (:x r) (* 0.5 (:w r)))
                      ry (+ (:y r) (* 0.5 (:h r)))
                      dx (- rx cx)
                      dy (- ry cy)]
                :when (case dir
                        :left  (< dx -5)
                        :right (> dx 5)
                        :up    (< dy -5)
                        :down  (> dy 5)
                        false)]
            (let [primary (case dir
                            (:left :right) (Math/abs dx)
                            (:up :down)    (Math/abs dy))
                  perp    (case dir
                            (:left :right) (Math/abs dy)
                            (:up :down)    (Math/abs dx))]
              [(+ primary (* 2.5 perp)) (:id r)]))]
      (second (first (sort-by first candidates))))))
