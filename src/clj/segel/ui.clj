(ns segel.ui
  "Built-in Dusk replacement rendered directly by segel's GPU SDF + FreeType pass.

  Covers every visual surface Dusk + Hyprland groupbar draw:
    1. Tab group bars: glass pills like the panes, the active one tinted brighter
    2. Notification toasts (top-right stack, max 5, critical error border)
    3. OSD popup (volume / mic / brightness progress pill, bottom centre)
    4. Command Palette / Launcher (Cmd+Space) & Clipboard FTS5 picker (Cmd+Ctrl+V)
    5. Which-Key Leader Hint panel (Alt+Space ...)
    6. Window & Token Hints (Cmd+F / Cmd+Y)
    7. The HUD: a glass panel of sections a feed pushes (segel.main/open-hud!)

  Every colour, size, radius, padding and alpha comes from the design
  tokens (default-tokens, which a config replaces with set-tokens!), named
  by role: no surface has numbers of its own."
  (:require [clojure.string :as str]))

(def default-tokens
  "The look's design tokens, by role (Catppuccin Mocha, JetBrains Mono).
  A config passes its own to set-tokens!; keys it leaves out keep these."
  {:color {:bg "#1e1e2e" :bg-deep "#11111b" :raised "#313244" :outline "#45475a"
           :text "#cdd6f4" :text-dim "#a6adc8" :text-faint "#6c7086"
           :accent "#cba6f7" :current "#89b4fa"
           :danger "#f38ba8" :warn "#f9e2af" :ok "#a6e3a1"}
   ;; Logical px; :sm is the terminal's size.
   :font {:size {:xs 11 :sm 12.5 :md 14 :lg 18 :display 36}}
   :space {:1 2 :2 4 :3 6 :4 8 :6 12 :8 16 :tab 6 :card 12 :overlay 12}
   :radius {:lg 11 :md 7 :sm 4}
   :glass {:pane {:alpha 0.55 :bezel 24 :refraction 11 :sharp 0.6 :tint-alpha 0.12 :levels 2}
           :card {:alpha 0.85} :solid {:alpha 0.95} :wash {:alpha 0.25} :tint {:alpha 0.16}
           :lens {:pill {:bezel 6 :refraction 2 :sharp 0}}}
   :border {:card 1 :focus 2}})

(defn- deep-merge [a b]
  (if (and (map? a) (map? b)) (merge-with deep-merge a b) b))

(defonce ^:private tokens* (atom default-tokens))

(defn set-tokens!
  "Use the design tokens M (the shape of default-tokens, as in
  ~/.config/design/tokens.edn) over the defaults; nil restores them. The next
  scene sync draws with them."
  [m]
  (reset! tokens* (deep-merge default-tokens (or m {}))))

(defn tokens [] @tokens*)

(defn- tok [& path] (get-in @tokens* path))
(defn- color [role] (tok :color role))
(defn- size [step] (tok :font :size step))
(defn- space [step] (tok :space step))
(defn- rad [step] (tok :radius step))
(defn- alpha [material] (tok :glass material :alpha))

(defn hex-alpha
  "Append 2-digit hex alpha (0.0..1.0) to a #RRGGBB (or #RRGGBBAA) string."
  [hex a]
  (let [h (if (str/starts-with? hex "#") (subs hex 1) hex)
        rgb (if (= 8 (count h)) (subs h 0 6) h)
        byte-v (max 0 (min 255 (long (Math/round (* 255.0 (double a))))))]
    (format "#%s%02x" rgb byte-v)))

;; ---------------------------- fuzzy palette ranking ----------------------------

(defn subsequence? [item query]
  (loop [cs (seq query) from 0]
    (if-not cs
      true
      (when-let [i (str/index-of item (first cs) from)]
        (recur (next cs) (inc i))))))

(defn score-entry [{:keys [label keys shortcut]} query]
  (let [q (str/trim (or query ""))
        lq (str/lower-case q)
        ll (str/lower-case (or label ""))]
    (cond
      (str/blank? q) 0
      (and shortcut (= shortcut (str/replace q " " ""))) 4
      (str/starts-with? ll lq) 3
      (str/includes? ll lq) 2
      (subsequence? ll lq) 1
      (and keys (str/includes? (str/lower-case keys) lq)) 0.5
      :else nil)))

(defn rank-entries [items query]
  (if (str/blank? query)
    (vec (map-indexed (fn [i it] (assoc it :idx i)) items))
    (->> items
         (keep-indexed (fn [i it]
                         (when-let [s (score-entry it query)]
                           [s i it])))
         (sort-by (fn [[s i]] [(- s) i]))
         (mapv (fn [[_ i it]] (assoc it :idx i))))))

(defn refresh-launcher
  "LAUNCHER with ITEMS in place of its own: the query stays, and so does the
  selection, on the entry with the same :value while one still matches."
  [{:keys [query matches selected] :as launcher} items]
  (let [items (vec items)
        matches' (rank-entries items query)
        picked (:value (get matches selected))
        same (when (some? picked)
               (first (keep-indexed (fn [i m] (when (= picked (:value m)) i)) matches')))]
    (assoc launcher :items items :matches matches'
           :selected (or same (max 0 (min selected (dec (count matches'))))))))

;; ---------------------------- UI tree builders ----------------------------

(def tab-gap
  "Logical px between two tab pills (the :tab space token's default; the
  layout keeps the same distance above the window)."
  6)

(defn- tab-bars-nodes
  "Each tab bar as a row of glass pills (T440): the panes' glass under a
  tint (:blur, so the same Liquid Glass parameters and rim), fully round
  ends, a bold title centred both ways, and a dedicated sliding active-pill
  indicator (:anim-id 1 + bar-idx) that springs smoothly across the track on
  tab switches. Over the wallpaper a pill reads the cached wallpaper blur, so
  the bar costs no live blur."
  [tab-bars windows]
  (map-indexed
   (fn [bar-idx {:keys [x y w h members active]}]
     (let [n (max 1 (count members))
           gap (space :tab)
           ;; Fractional, so the last pill ends at the window's edge.
           pill-w (max 20 (/ (double (- w (* gap (dec n)))) n))
           act-idx (or (first (keep-indexed (fn [i m] (when (= m active) i)) members)) 0)
           act-left (* act-idx (+ pill-w gap))
           indicator {:kind :box
                      :position :absolute
                      :left act-left :top 0 :width pill-w :height h
                      :radius (/ h 2.0)
                      :blur (tok :glass :lens :pill)
                      :bg (hex-alpha (color :current) (alpha :card))
                      :anim-id (+ 1 bar-idx)}
           pills (for [mid members
                       :let [act? (= mid active)
                             win (get windows mid)
                             title (let [t (or (:title win) (:class win) (str "tab " mid))]
                                     (if (str/blank? t) (str "pane " mid) t))]]
                   (cond-> {:kind :row
                            :width pill-w :height h :padding [0 (quot h 2)] :radius (/ h 2.0) :align :center :justify :center
                            :bg (if act? "#00000000" (hex-alpha (color :bg) (alpha :wash)))
                            ;; No border: the rim is the glass's own light catch, as on the panes.
                            :click-id (+ 10000 mid)
                            ;; Springs to its new place when tabs come and go (T440).
                            :anim-id (+ 100 mid)
                            :children [{:kind :text
                                        :text title
                                        :font-size (size :xs)
                                        :bold true
                                        :color (if act? (color :bg-deep) (color :text))}]}
                     ;; Inactive pills draw their own glass lens; the active tab sits
                     ;; cleanly over the sliding indicator's glass pill.
                     (not act?) (assoc :blur (tok :glass :lens :pill))))]
       {:kind :row
        :position :absolute
        :left x :top y :width w :height h :gap gap
        :children (into [indicator] pills)}))
   tab-bars))

(defn- card
  "A card on glass: the large radius, a 1 px outline and the card material
  (MATERIAL :solid for what must be read at once)."
  ([m] (card m :card))
  ([m material]
   (merge {:radius (rad :lg) :border (tok :border :card) :blur true
           :bg (hex-alpha (color :bg) (alpha material))
           :border-color (color :outline)}
          m)))

(def notification-width 360)

(defn- notifications-node [notifs vw top]
  (when (seq notifs)
    {:kind :column
     :position :absolute
     :left (- vw notification-width (space :overlay)) :top top
     :width notification-width :gap (space :4)
     :children
     (vec
      (for [{:keys [id summary body urgency]} (take 5 notifs)
            :let [sum-lines (when-not (str/blank? summary) (str/split-lines summary))
                  body-lines (when-not (str/blank? body) (str/split-lines body))
                  line-nodes
                  (vec
                   (concat
                    (map-indexed
                     (fn [i line]
                       ;; The first line names the notification: bold and a step up.
                       (let [title? (and (zero? i) (or (seq body-lines) (= 1 (count sum-lines))))]
                         {:kind :text
                          :width :full
                          :text line
                          :font-size (if title? (size :md) (size :sm))
                          :bold (boolean title?)
                          :color (color :text)}))
                     sum-lines)
                    (for [line body-lines]
                      {:kind :text :width :full :text line :font-size (size :sm) :color (color :text-dim)})))]]
        (card {:kind :column
               :width :full :padding (space :card) :gap (space :2) :shadow :md
               :border-color (if (= urgency 2) (color :danger) (color :outline))
               :click-id (+ 20000 id)
               :children line-nodes})))}))

(def banner-height
  "The config-error banner's logical height: one line of :sm text in its padding."
  36)

(def osd-size
  "The OSD pill's logical width and height."
  [270 46])

(def osd-icon-size
  "The OSD icon's logical width and height: every icon draws in this box."
  [23 20])

(defn- mix
  "Opaque #RRGGBB T of the way from hex A to hex B (overlapping dots of a
  translucent colour would show their seams)."
  [a b t]
  (let [ch (fn [h i] (Integer/parseInt (subs (str/replace h "#" "") i (+ i 2)) 16))]
    (apply str "#" (for [i [0 2 4]]
                      (format "%02x" (Math/round (+ (* (- 1.0 t) (ch a i)) (* t (ch b i)))))))))

(defn- dot
  "An absolutely placed rounded rect at X Y, W by H, filled with FILL: the
  OSD icons' only primitive. Radius R defaults to fully round."
  ([x y w h fill] (dot x y w h fill (/ (min w h) 2.0)))
  ([x y w h fill r]
   {:kind :box :position :absolute :left x :top y :width w :height h :radius r :bg fill}))

(defn- stroke
  "A round-capped line W wide from [X0 Y0] to [X1 Y1]: dots close enough to
  read as one stroke."
  [[x0 y0] [x1 y1] w fill]
  (let [n (max 1 (long (Math/ceil (/ (Math/sqrt (+ (Math/pow (- x1 x0) 2) (Math/pow (- y1 y0) 2))) (/ w 6.0)))))]
    (for [i (range (inc n)) :let [t (/ i (double n))]]
      (dot (- (+ x0 (* t (- x1 x0))) (/ w 2.0)) (- (+ y0 (* t (- y1 y0))) (/ w 2.0)) w w fill))))

(defn- arc
  "A round-capped arc W wide about [CX CY] at radius R from angle A0 to A1
  (radians, 0 pointing right)."
  [[cx cy] r a0 a1 w fill]
  (let [n (max 1 (long (Math/ceil (/ (* r (- a1 a0)) (/ w 6.0)))))]
    (for [i (range (inc n)) :let [a (+ a0 (* (- a1 a0) (/ i (double n))))]]
      (dot (- (+ cx (* r (Math/cos a))) (/ w 2.0)) (- (+ cy (* r (Math/sin a))) (/ w 2.0)) w w fill))))

(defn osd-icon
  "Nodes for the OSD icon ICON (segel.levels/volume-icon or brightness-icon),
  drawn in the accent from rounded rects so every level has one stroke
  weight and box at any font: a speaker whose three waves light with the
  level (a dimmed speaker and a cross when muted), or a sun whose rays
  grow from dots to strokes. Any other label (a string from an older config)
  is text."
  [icon]
  (let [[w h] osd-icon-size
        on (color :accent)
        off (mix (color :accent) (color :bg) 0.6)
        sw 2.2
        cy (/ h 2.0)
        box (fn [children] {:kind :box :width w :height h :children (vec children)})]
    (case icon
      (:volume-muted :volume-low :volume-medium :volume-high)
      (let [lit ({:volume-muted 0 :volume-low 1 :volume-medium 2 :volume-high 3} icon)
            body (if (zero? lit) (color :text-dim) on)
            cone (for [x (range 4 9.01 0.5)
                       :let [half (+ 3 (* 5 (/ (- x 4) 5.0)))]]
                   (dot x (- cy half) 1 (* 2 half) body 0.5))]
        (box (concat [(dot 0.5 (- cy 3) 5 6 body 1.5)]
                     cone
                     (if (zero? lit)
                       (concat (stroke [14 (- cy 3.5)] [20.5 (+ cy 3.5)] sw body)
                               (stroke [14 (+ cy 3.5)] [20.5 (- cy 3.5)] sw body))
                       (mapcat (fn [i r] (arc [8 cy] r (- (/ Math/PI 4)) (/ Math/PI 4) sw (if (< i lit) on off)))
                               (range 3) [6 9.5 13])))))
      (:brightness-low :brightness-high)
      (let [high? (= icon :brightness-high)
            c [(/ w 2.0) cy]
            core 7]
        (box (concat [(dot (- (first c) (/ core 2.0)) (- cy (/ core 2.0)) core core on)]
                     (mapcat (fn [k]
                               (let [a (* k (/ Math/PI 4))
                                     at (fn [r] [(+ (first c) (* r (Math/cos a))) (+ cy (* r (Math/sin a)))])]
                                 (if high?
                                   (stroke (at 6.5) (at 9) sw on)
                                   (stroke (at 7.5) (at 7.5) sw on))))
                             (range 8)))))
      {:kind :text :text (str icon) :width 42 :font-size (size :sm) :bold true :color on})))

(defn- osd-node
  "The volume or brightness pill, at the bottom centre: clear of the
  notifications in the top-right corner and of the tab bars along the top.
  While the palette or the leader card has the bottom centre (BOTTOM-BUSY?),
  it goes to the top centre, under the config-error banner when one shows
  (BANNER?), unless the output is too narrow to keep it beside the
  notifications."
  [osd vw vh top banner? bottom-busy?]
  (when-let [{:keys [label percent muted?]} osd]
    (let [pct (long (min 100 (max 0 (or percent 0))))
          [w h] osd-size
          edge (space :overlay)
          left (quot (- vw w) 2)
          beside? (<= (+ left w edge) (- vw notification-width edge))
          top (if (and bottom-busy? beside?)
                (if banner? (max top (+ edge banner-height (space :4))) top)
                (- vh h (* 2 edge)))]
      (card {:kind :row
             :width w :height h :padding [0 (space :card)] :gap (space :card)
             :align :center :shadow :md
             :position :absolute
             :left left :top top
             :children
             [(osd-icon (or label :volume-high))
              {:kind :progress :grow true :height 6
               :value (if muted? 0.0 (/ (double pct) 100.0))
               :fill (color :accent) :track (color :raised)}
              {:kind :text :text (if muted? "Off" (str pct "%")) :width 38 :font-size (size :sm) :color (color :text)}]}))))

(defn- secret-dots
  "A dot per character of S, at most 24, so a long secret stays in the field."
  [s]
  (apply str (repeat (min (count s) 24) "●")))

(defn- launcher-node [launcher vw vh]
  (when-let [{:keys [query matches selected prompt free secret glass]} launcher]
    (let [visible (if (seq matches)
                    (let [start (min (max 0 (- (count matches) 8)) (max 0 (- selected 7)))]
                      (map-indexed (fn [i m] [(+ start i) m])
                                   (subvec matches start (min (count matches) (+ start 8)))))
                    [])
          card-w 760
          card-h (+ (if (and free (empty? visible)) 56 78) (* 34 (count visible)))
          left (quot (- vw card-w) 2)
          top (max 24 (- vh card-h 24))]
      (card {:kind :column
             :position :absolute
             :left left :top top :width card-w :padding (space :card) :gap (space :3)
             :shadow :lg
             :children
             (into
              [{:kind :input
                :width :full :height 32 :padding [0 (space :card)] :radius (rad :md)
                :bg (hex-alpha (color :raised) (alpha :card))
                :text (if (str/blank? query) (or prompt "Search...")
                          ;; Dots alone would not say which password they are.
                          (if secret (str (or prompt "Password") ": " (secret-dots query) "_") (str query "_")))
                :font-size (size :md)
                :color (if (str/blank? query) (color :text-dim) (color :text))}]
              (for [[i {:keys [label keys source]}] visible
                    :let [chosen? (= i selected)
                          fg (if chosen? (color :bg-deep) (color :text))
                          dim (if chosen? (color :bg-deep) (color :text-dim))]]
                {:kind :row
                 :width :full :height 28 :padding [0 (space :card)] :gap (space :card) :radius (rad :md) :align :center
                 :bg (if chosen? (color :accent) "#00000000")
                 :click-id (+ 30000 i)
                 :children (vec (keep identity
                                      [{:kind :text :grow true :text (or label "") :font-size (size :sm) :color fg}
                                       (when keys {:kind :text :width 110 :text keys :font-size (size :xs) :color dim})
                                       (when source {:kind :text :width 64 :text source :font-size (size :xs) :color dim})]))}))}
            ;; The panes' clearer glass, as the HUD has.
            (if glass :pane :card)))))

(defn- leader-panel-node [leader-info vw vh]
  (when-let [{:keys [title rows]} leader-info]
    (when (seq rows)
      (let [card-w 420
            card-h (+ 58 (* 24 (count rows)))
            left (quot (- vw card-w) 2)
            top (max 24 (- vh card-h 24))]
        (card {:kind :column
               :position :absolute
               :left left :top top :width card-w :padding (space :card) :gap (space :2)
               :shadow :lg
               :children
               (-> [{:kind :text :text (or title "Leader") :font-size (size :sm) :bold true :color (color :text-dim)}]
                   (into (for [[k label] rows]
                           {:kind :row :height 22 :gap (space :card) :align :center
                            :children [{:kind :text :width 44 :text k :font-size (size :sm) :bold true :color (color :accent)}
                                       {:kind :text :text label :font-size (size :sm) :color (color :text)}]}))
                   (conj {:kind :text :text "Esc  Cancel" :font-size (size :xs) :color (color :text-faint)}))}
              :solid)))))

(def hud-width
  "The System HUD panel's logical width."
  640)

(defn- hud-height
  "About how tall the HUD panel draws HUD, for centring it: the header, each
  section's title and rows, the keys line and the gaps and padding between."
  [{:keys [sections keys]}]
  (+ (* 2 (space :overlay)) 26
     (reduce + (for [{:keys [rows]} sections] (+ (space :6) 18 (* 22 (count rows)))))
     (if (seq keys) (+ (space :6) 24) 0)))

(defn- tone-color [tone fallback]
  (if (#{:ok :warn :danger} tone) (color tone) fallback))

(defn- hud-row [{:keys [label value meter tone note]}]
  {:kind :row :width :full :height 22 :gap (space :card) :align :center
   :children
   ;; Fixed columns, a missing meter or note an empty slot, so every row's
   ;; meter and note line up.
   [{:kind :text :width 110 :text (str label) :font-size (size :sm) :color (color :text-dim)}
    {:kind :text :grow true :text (str value) :font-size (size :sm) :bold (boolean tone)
     :color (tone-color tone (color :text))}
    (if meter
      {:kind :progress :width 100 :height 6
       :value (max 0.0 (min 1.0 (double meter)))
       :fill (tone-color tone (color :accent)) :track (hex-alpha (color :outline) (alpha :card))}
      {:kind :box :width 100 :height 6})
    {:kind :text :width 170 :text (str note) :font-size (size :xs) :color (color :text-dim)}]})

(defn- hud-key-chip [i [k label]]
  {:kind :row :height 24 :gap (space :3) :align :center :click-id (+ 60000 i)
   :children [{:kind :row :height 20 :padding [0 (space :4)] :radius 10.0 :align :center :justify :center
               :blur (tok :glass :lens :pill) :bg (hex-alpha (color :raised) (alpha :card))
               :children [{:kind :text :text (str k) :font-size (size :xs) :bold true :color (color :accent)}]}
              {:kind :text :text (str label) :font-size (size :xs) :color (color :text-dim)}]})

(defn hud-node
  "The System HUD (T462): one Liquid Glass panel in the middle of the
  screen, on the panes' glass and rim at the :pane alpha as the greeter's
  panel is, holding HUD's sections of rows (label, value in its :tone's
  colour, an optional meter and note) and a line of key chips. Its data is
  whatever the HUD's feed pushed; segel.main keeps it."
  [hud vw vh]
  (when-let [{:keys [title note sections keys]} hud]
    (let [w (min hud-width (- vw (* 2 (space :overlay))))
          h (hud-height hud)]
      {:kind :column
       :position :absolute
       :left (quot (- vw w) 2) :top (max (space :overlay) (quot (- vh h) 2))
       :width w :padding (space :overlay) :gap (space :6)
       :radius (* 2 (rad :lg)) :blur true :shadow :lg
       :bg (hex-alpha (color :bg) (alpha :pane))
       :border (tok :border :card) :border-color (hex-alpha (color :outline) 0.6)
       :children
       (-> [{:kind :row :width :full :height 26 :align :center :gap (space :card)
             :children [{:kind :text :grow true :text (or title "System") :font-size (size :lg) :bold true :color (color :text)}
                        {:kind :text :text (str note) :font-size (size :xs) :color (color :text-dim)}]}]
           (into (for [{:keys [title rows]} sections]
                   {:kind :column :width :full :gap 0
                    :children (into [{:kind :text :height 18 :text (str title) :font-size (size :xs) :bold true :color (color :accent)}]
                                    (map hud-row rows))}))
           (cond-> (seq keys)
             (conj {:kind :row :width :full :height 24 :gap (space :8) :align :center
                    :children (vec (map-indexed hud-key-chip keys))})))})))

(defn token-hint-nodes
  "Tiny fingers' look for one token at X Y (its first cell) of W by H, CW a
  cell's width, all logical: a faint wash of the accent over the token, and
  over its first cells a chip of the accent as many cells wide as LABEL has
  letters, in the terminal's own size (JetBrains Mono's advance is 0.6 em),
  as tmux-fingers and Vimium label in place. The letters already TYPED dim."
  [idx {:keys [label x y w h cw]} typed]
  (let [cw (double (or cw 8.4))
        h (or h 18)
        n (count label)
        k (min (count typed) n)]
    [{:kind :box :position :absolute :left x :top y :width (max (or w 0) (* n cw)) :height h
      :radius (rad :sm) :bg (hex-alpha (color :accent) (alpha :tint))}
     {:kind :row :position :absolute
      :left x :top y :width (long (Math/ceil (* n cw))) :height h :align :center
      :radius (rad :sm) :bg (hex-alpha (color :accent) (alpha :solid))
      :click-id (+ 50000 idx)
      :children (vec (keep identity
                           [(when (pos? k)
                              {:kind :text :text (subs label 0 k) :font-size (/ cw 0.6) :bold true
                               :color (hex-alpha (color :bg-deep) 0.45)})
                            {:kind :text :text (subs label k) :font-size (/ cw 0.6) :bold true
                             :color (color :bg-deep)}]))}]))

(defn- winhints-nodes [hints]
  (when-let [{:keys [targets typed style]} hints]
    (mapcat
     (fn [idx {:keys [label x y w h id] :as t}]
       (if (= :token style)
         (token-hint-nodes idx t typed)
         [{:kind :column
           :position :absolute
           :left x :top y :width w :height h :align :center :justify :center
           :radius (rad :lg) :border (tok :border :focus) :border-color (color :accent)
           :bg (hex-alpha (color :bg) (alpha :wash))
           :click-id (if id (+ 40000 id) (+ 50000 idx))
           :children
           [(card {:kind :row :padding [(space :4) (space :8)] :shadow :lg :blur false
                   :children [{:kind :text :text label :font-size (size :display) :bold true :color (color :accent)}]}
                  :solid)]}]))
     (range)
     (filter (fn [{:keys [label x]}] (and x (str/starts-with? label typed))) targets))))

(defn- error-banner-node [err-msg vw]
  (when (and err-msg (not (str/blank? err-msg)))
    (card {:kind :row
           :position :absolute
           :left (quot (- vw 680) 2) :top (space :overlay) :width 680 :height banner-height
           :padding [0 (space :card)] :align :center
           :blur false :border-color (color :danger)
           :children [{:kind :text :text (str "segel config error: " err-msg) :font-size (size :sm) :bold true :color (color :danger)}]}
          :solid)))

(defn- top-clear
  "Where an overlay spanning X0..X1 along the top of the screen starts: the
  overlay edge, or under the tab bars there, so it covers no tab's label."
  [tab-bars x0 x1]
  (reduce max (space :overlay)
          (for [{:keys [x y w h]} tab-bars
                :when (and (< y (* 4 (space :overlay))) (< x x1) (< x0 (+ x w)))]
            (+ y h (space :4)))))

(defn build-ui-tree
  "Assemble the single unified declarative UI tree for the current frame.
  Returns nil when no UI element is visible (so direct scanout can engage!)."
  [{:keys [tab-bars windows notifications osd launcher leader-panel winhints error-msg hud]} [vw vh]]
  (let [children (vec (concat
                       (tab-bars-nodes tab-bars windows)
                       (keep identity
                             [(notifications-node notifications vw (top-clear tab-bars (- vw notification-width (space :overlay)) vw))
                              (osd-node osd vw vh (top-clear tab-bars (quot (- vw (first osd-size)) 2) (quot (+ vw (first osd-size)) 2)) (not (str/blank? error-msg)) (boolean (or launcher (seq (:rows leader-panel)))))
                              (hud-node hud vw vh)
                              (leader-panel-node leader-panel vw vh)
                              (launcher-node launcher vw vh)
                              (error-banner-node error-msg vw)])
                       (winhints-nodes winhints)))]
    (when (seq children)
      {:kind :box
       :width vw :height vh
       :children children})))
