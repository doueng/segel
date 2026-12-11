(ns segel.ui
  "Built-in Dusk replacement rendered directly by segel's GPU SDF + FreeType pass.

  Covers every visual surface Dusk + Hyprland groupbar draw:
    1. Tab group bars: glass pills like the panes, the active one tinted brighter
    2. Notification toasts (top-right stack, max 5, critical error border)
    3. OSD popup (volume / mic / brightness progress pill)
    4. Command Palette / Launcher (Cmd+Space) & Clipboard FTS5 picker (Cmd+Ctrl+V)
    5. Which-Key Leader Hint panel (Alt+Space ...)
    6. Window & Token Hints (Cmd+F / Cmd+Y)"
  (:require [clojure.string :as str]))

(def theme
  {:primary            "#cba6f7"
   :on-primary         "#11111b"
   :surface            "#1e1e2e"
   :on-surface         "#cdd6f4"
   :surface-variant    "#313244"
   :on-surface-variant "#a3b4eb"
   :outline            "#4c4f69"
   :error              "#f38ba8"
   ;; Tabs are glass (T440): these tints go over the blurred backdrop.
   :tab-active-bg      "#89b4fa"
   :tab-active-fg      "#11111b"
   :tab-inactive-bg    "#1e1e2e"
   :tab-inactive-fg    "#cdd6f4"})

(def radius 11.7)

(defn hex-alpha
  "Append 2-digit hex alpha (0.0..1.0) to a #RRGGBB string."
  [hex a]
  (let [h (if (str/starts-with? hex "#") (subs hex 1) hex)
        byte-v (max 0 (min 255 (long (Math/round (* 255.0 (double a))))))]
    (format "#%s%02x" h byte-v)))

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

;; ---------------------------- UI tree builders ----------------------------

(def tab-gap
  "Logical px between two tab pills."
  6)

(def tab-glass
  "A tab pill's glass: set-visuals!'s parameters (rim, tint, blur) with a
  lens band and shift that fit a bar 18 px high, and no sharp backdrop."
  {:bezel 6 :refraction 2 :sharp 0})

(defn- tab-bars-nodes
  "Each tab bar as a row of glass pills (T440): the panes' glass under a
  tint (:blur, so the same Liquid Glass parameters and rim), fully round
  ends, a bold title centred both ways, the active pill tinted brighter.
  Over the wallpaper a pill reads the cached wallpaper blur, so the bar
  costs no live blur."
  [tab-bars windows]
  (for [{:keys [x y w h members active]} tab-bars
        :let [n (max 1 (count members))
              gap tab-gap
              ;; Fractional, so the last pill ends at the window's edge.
              pill-w (max 20 (/ (double (- w (* gap (dec n)))) n))]]
    {:kind :row
     :position :absolute
     :left x :top y :width w :height h :gap gap
     :children
     (vec
      (for [mid members
            :let [act? (= mid active)
                  win (get windows mid)
                  title (let [t (or (:title win) (:class win) (str "tab " mid))]
                          (if (str/blank? t) (str "pane " mid) t))]]
        {:kind :row
         :width pill-w :height h :padding [0 (quot h 2)] :radius (/ h 2.0) :align :center :justify :center
         ;; The panes' glass and rim, its lens narrowed to the pill: the
         ;; default 24 px band would fill it and refract the sharp backdrop
         ;; into speckles.
         :blur tab-glass
         :bg (if act? (hex-alpha (:tab-active-bg theme) 0.85) (hex-alpha (:tab-inactive-bg theme) 0.25))
         ;; No border: the rim is the glass's own light catch, as on the panes.
         :click-id (+ 10000 mid)
         :children [{:kind :text
                     :text title
                     :font-size 11
                     :bold true
                     :color (if act? (:tab-active-fg theme) (:tab-inactive-fg theme))}]}))}))

(defn- notifications-node [notifs vw]
  (when (seq notifs)
    {:kind :column
     :position :absolute
     :left (- vw 374) :top 12 :width 360 :gap 8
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
                       {:kind :text
                        :width :full
                        :text line
                        :font-size (if (and (zero? i) (seq body-lines)) 14 13)
                        :bold (boolean (and (zero? i) (or (seq body-lines) (= 1 (count sum-lines)))))
                        :color (:on-surface theme)})
                     sum-lines)
                    (for [line body-lines]
                      {:kind :text :width :full :text line :font-size 12 :color (:on-surface-variant theme)})))]]
        {:kind :column
         :width :full :padding [10 12] :gap 4 :radius radius :border 1 :shadow :md :blur true
         :bg (hex-alpha (:surface theme) 0.78)
         :border-color (if (= urgency 2) (:error theme) (:outline theme))
         :click-id (+ 20000 id)
         :children line-nodes}))}))

(defn- osd-node [osd vw]
  (when-let [{:keys [label percent muted?]} osd]
    (let [pct (long (min 100 (max 0 (or percent 0))))]
      {:kind :row
       :position :absolute
       :left (- vw 284) :top 12 :width 270 :height 46 :padding [0 14] :gap 12
       :align :center :radius radius :border 1 :shadow :md :blur true
       :bg (hex-alpha (:surface theme) 0.72)
       :border-color (:outline theme)
       :children
       [{:kind :text :text (or label "Vol") :width 42 :font-size 12 :bold true :color (:primary theme)}
        {:kind :progress :grow true :height 6
         :value (if muted? 0.0 (/ (double pct) 100.0))
         :fill (:primary theme) :track (:surface-variant theme)}
        {:kind :text :text (if muted? "Off" (str pct "%")) :width 38 :font-size 12 :color (:on-surface theme)}]})))

(defn- launcher-node [launcher vw vh]
  (when-let [{:keys [query matches selected prompt free]} launcher]
    (let [visible (if (seq matches)
                    (let [start (min (max 0 (- (count matches) 8)) (max 0 (- selected 7)))]
                      (map-indexed (fn [i m] [(+ start i) m])
                                   (subvec matches start (min (count matches) (+ start 8)))))
                    [])
          card-w 760
          card-h (+ (if (and free (empty? visible)) 56 78) (* 34 (count visible)))
          left (quot (- vw card-w) 2)
          top (max 24 (- vh card-h 24))]
      {:kind :column
       :position :absolute
       :left left :top top :width card-w :padding 12 :gap 6
       :radius radius :border 1 :shadow :lg :blur true
       :bg (hex-alpha (:surface theme) 0.88)
       :border-color (:outline theme)
       :children
       (into
        [{:kind :input
          :width :full :height 32 :padding [0 12] :radius 7.8
          :bg (hex-alpha (:surface-variant theme) 0.85)
          :text (if (str/blank? query) (or prompt "Search...") (str query "_"))
          :font-size 14
          :color (if (str/blank? query) (:on-surface-variant theme) (:on-surface theme))}]
        (for [[i {:keys [label keys source]}] visible
              :let [chosen? (= i selected)
                    fg (if chosen? (:on-primary theme) (:on-surface theme))
                    dim (if chosen? (:on-primary theme) (:on-surface-variant theme))]]
          {:kind :row
           :width :full :height 28 :padding [0 12] :gap 12 :radius 7.8 :align :center
           :bg (if chosen? (:primary theme) "#00000000")
           :click-id (+ 30000 i)
           :children (vec (keep identity
                                [{:kind :text :grow true :text (or label "") :font-size 12 :color fg}
                                 (when keys {:kind :text :width 110 :text keys :font-size 11 :color dim})
                                 (when source {:kind :text :width 64 :text source :font-size 10 :color dim})]))}))})))

(defn- leader-panel-node [leader-info vw vh]
  (when-let [{:keys [title rows]} leader-info]
    (when (seq rows)
      (let [card-w 420
            card-h (+ 58 (* 24 (count rows)))
            left (quot (- vw card-w) 2)
            top (max 24 (- vh card-h 24))]
        {:kind :column
         :position :absolute
         :left left :top top :width card-w :padding [10 14] :gap 4
         :radius radius :border 1 :shadow :lg :blur true
         :bg (hex-alpha (:surface theme) 0.92)
         :border-color (:outline theme)
         :children
         (-> [{:kind :text :text (or title "Leader") :font-size 13 :bold true :color (:on-surface-variant theme)}]
             (into (for [[k label] rows]
                     {:kind :row :height 22 :gap 12 :align :center
                      :children [{:kind :text :width 44 :text k :font-size 13 :bold true :color (:primary theme)}
                                 {:kind :text :text label :font-size 13 :color (:on-surface theme)}]}))
             (conj {:kind :text :text "Esc  Cancel" :font-size 11 :color (:on-surface-variant theme)}))}))))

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
      :radius 2 :bg (hex-alpha (:primary theme) 0.16)}
     {:kind :row :position :absolute
      :left x :top y :width (long (Math/ceil (* n cw))) :height h :align :center
      :radius 2 :bg (hex-alpha (:primary theme) 0.94)
      :click-id (+ 50000 idx)
      :children (vec (keep identity
                           [(when (pos? k)
                              {:kind :text :text (subs label 0 k) :font-size (/ cw 0.6) :bold true
                               :color (hex-alpha (:on-primary theme) 0.45)})
                            {:kind :text :text (subs label k) :font-size (/ cw 0.6) :bold true
                             :color (:on-primary theme)}]))}]))

(defn- winhints-nodes [hints]
  (when-let [{:keys [targets typed style]} hints]
    (mapcat
     (fn [idx {:keys [label x y w h id] :as t}]
       (if (= :token style)
         (token-hint-nodes idx t typed)
         [{:kind :column
           :position :absolute
           :left x :top y :width w :height h :align :center :justify :center
           :radius radius :border 2 :border-color (:primary theme)
           :bg (hex-alpha (:surface theme) 0.25)
           :click-id (if id (+ 40000 id) (+ 50000 idx))
           :children
           [{:kind :row :padding [8 18] :radius radius :border 1 :shadow :lg
             :bg (hex-alpha (:surface theme) 0.92) :border-color (:outline theme)
             :children [{:kind :text :text label :font-size 36 :bold true :color (:primary theme)}]}]}]))
     (range)
     (filter (fn [{:keys [label x]}] (and x (str/starts-with? label typed))) targets))))

(defn- error-banner-node [err-msg vw]
  (when (and err-msg (not (str/blank? err-msg)))
    {:kind :row
     :position :absolute
     :left (quot (- vw 680) 2) :top 12 :width 680 :padding [8 14] :radius 8 :border 1
     :bg (hex-alpha (:surface theme) 0.95) :border-color (:error theme)
     :children [{:kind :text :text (str "segel config error: " err-msg) :font-size 12 :bold true :color (:error theme)}]}))

(defn build-ui-tree
  "Assemble the single unified declarative UI tree for the current frame.
  Returns nil when no UI element is visible (so direct scanout can engage!)."
  [{:keys [tab-bars windows notifications osd launcher leader-panel winhints error-msg]} [vw vh]]
  (let [children (vec (concat
                       (tab-bars-nodes tab-bars windows)
                       (keep identity
                             [(notifications-node notifications vw)
                              (osd-node osd vw)
                              (leader-panel-node leader-panel vw vh)
                              (launcher-node launcher vw vh)
                              (error-banner-node error-msg vw)])
                       (winhints-nodes winhints)))]
    (when (seq children)
      {:kind :box
       :width vw :height vh
       :children children})))
