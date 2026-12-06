(ns vela.state
  "Pure functional window manager state: workspaces 1..10, window rules,
  declarative tab groups (including first-class Rex reconciliation), focus
  history, floating windows, and fullscreen state.

  Mirrors specs/quint/vela.qnt so every transition preserves focus and
  membership invariants."
  (:require [vela.layout :as layout]))

(def default-rules
  [{:name "intellij-workspace"
    :class #"^jetbrains-idea$"
    :workspace 4}
   {:name "chrome-extension-popup"
    :title #"^_crx_.*"
    :float true :w 900 :h 520 :center true}
   {:name "bbh-popup"
    :class #"^dev\.engstrand\.BbhPopup$"
    :float true :w 760 :h 300 :center true
    :border-w 1 :border-color "#4c4f69"}])

(defn initial-state
  ([] (initial-state [1600 1000]))
  ([[vw vh]]
   {:output [vw vh]
    :active-ws 1
    :last-ws 1
    :focused nil
    :windows {}          ;; id -> {:id :class :title :tag :ws :floating :urgent :rect ...}
    :ws-order (into {} (for [i (range 1 11)] [i []]))
    :ws-trees {}         ;; optional explicit declarative tree per workspace (e.g., Rex tabs!)
    :ws-hidden {}        ;; ws -> #{win-id} explicitly hidden (e.g., inactive Rex tab panes)
    :ws-focus {}         ;; ws -> last focused win id
    :focus-history {}    ;; ws -> win ids in the order they had focus, most recent last
    :ws-fullscreen {}    ;; ws -> win id or nil
    :rules default-rules
    :opts layout/default-opts}))

(defn match-rule [rules {:keys [class title tag]}]
  (reduce
   (fn [acc r]
     (let [ok-class (or (nil? (:class r)) (boolean (re-find (:class r) (or class ""))))
           ok-title (or (nil? (:title r)) (boolean (re-find (:title r) (or title ""))))
           ok-tag   (or (nil? (:tag r))   (boolean (re-find (:tag r)   (or tag ""))))]
       (if (and ok-class ok-title ok-tag)
         (merge acc (dissoc r :name :class :title :tag))
         acc)))
   {}
   rules))

(defn- tree-ids
  "Return the set of all window IDs referenced inside a declarative layout tree."
  [node]
  (when node
    (case (first node)
      :win #{(second node)}
      :dwindle (set (second node))
      :tabs (set (nth node 2))
      (:hsplit :vsplit)
      (let [[_ meta-or-a b maybe-c] node
            has-meta? (map? meta-or-a)
            a (if has-meta? b meta-or-a)
            b (if has-meta? maybe-c b)]
        (into (or (tree-ids a) #{}) (tree-ids b)))
      #{})))

(declare prune-tree)

(defn- effective-tree
  "Build the workspace layout tree combining any explicit declarative tree (e.g.
  Rex tab groups) with any other non-floating, non-hidden tiled windows on WS."
  [st ws]
  (let [tree (get-in st [:ws-trees ws])
        ;; A tree may name windows that are gone, elsewhere or floating (a
        ;; stale Rex reconcile, a nil id, a tab made to float): they get no
        ;; tiled rect (T317).
        tree (when tree
               (reduce prune-tree tree (remove #(let [w (get-in st [:windows %])]
                                                   (and (= ws (:ws w)) (not (:floating w))))
                                                (tree-ids tree))))
        order (get-in st [:ws-order ws] [])
        hidden (get-in st [:ws-hidden ws] #{})
        tiled-ids (vec (remove #(or (:floating (get-in st [:windows %]))
                                    (contains? hidden %))
                               order))]
    (if tree
      (let [in-tree (or (tree-ids tree) #{})
            extras (vec (remove in-tree tiled-ids))]
        (if (seq extras)
          [:hsplit {:ratio 0.65} tree [:dwindle extras]]
          tree))
      [:dwindle tiled-ids])))

(defn visible-ids
  "Return the set of window IDs currently visible on the active workspace."
  [st]
  (let [ws (:active-ws st)
        floats (filter #(and (= (:ws %) ws) (:floating %)) (vals (:windows st)))
        fs (get-in st [:ws-fullscreen ws])
        solved (layout/solve-workspace
                (effective-tree st ws)
                floats fs (:output st) (:opts st))]
    (set (map :id (:windows solved)))))

(defn solve-active
  "Compute {:windows [...] :tab-bars [...]} for the active workspace."
  [st]
  (let [ws (:active-ws st)
        floats (vec (filter #(and (= (:ws %) ws) (:floating %)) (vals (:windows st))))
        fs (get-in st [:ws-fullscreen ws])]
    (layout/solve-workspace
     (effective-tree st ws)
     floats fs (:output st) (:opts st))))

(declare map-window)

(defn solve-ws
  "Compute {:windows [...] :tab-bars [...]} for workspace WS as if it showed."
  [st ws]
  (solve-active (assoc st :active-ws ws)))

(defn predict-window
  "The rect window W ({:id :class :title :tag}) will get once it maps, for its
  initial configure: an app that draws its first frame at its final size opens
  without a resize. Nil when it will not show (explicitly hidden)."
  [st {:keys [id] :as w}]
  (let [st' (map-window st w)
        ws (get-in st' [:windows id :ws])]
    (some #(when (= id (:id %)) %) (:windows (solve-ws st' ws)))))

(defn- placements-with-tabs
  "SOLVED's window rects plus one for every tab member that does not show,
  at its tab group's rect: switching tabs then needs no resize."
  [solved]
  (let [by-id (into {} (map (juxt :id identity)) (:windows solved))]
    (into (vec (:windows solved))
          (for [bar (:tab-bars solved)
                :let [r (get by-id (:active bar))]
                :when r
                m (:members bar)
                :when (not (contains? by-id m))]
            (assoc r :id m)))))

(defn hidden-placements
  "Rects for every window that does not show now but will once its workspace
  or tab does, so vela can size it ahead and a switch shows it at once."
  [st]
  (let [active (:active-ws st)
        shown (set (map :id (:windows (solve-active st))))
        wss (set (keep :ws (vals (:windows st))))]
    (vec (for [ws wss
               r (placements-with-tabs (solve-ws st ws))
               :when (not (and (= ws active) (contains? shown (:id r))))]
           (select-keys r [:id :w :h :fullscreen])))))

(defn layout-key
  "What hidden-placements depends on (titles excluded: they change often)."
  [st]
  [(:output st) (:opts st) (:ws-order st) (:ws-trees st) (:ws-hidden st) (:ws-fullscreen st)
   (into {} (map (fn [[id w]] [id (select-keys w [:ws :floating :w :h :center])])) (:windows st))])

(defn- note-focus
  "Record that ID has focus on workspace WS."
  [st ws id]
  (-> st
      (assoc-in [:ws-focus ws] id)
      (update-in [:focus-history ws] #(conj (vec (remove #{id} %)) id))))

(defn- forget-focus
  "Drop ID from workspace WS's focus history, as it closes or leaves WS."
  [st ws id]
  (update-in st [:focus-history ws] #(vec (remove #{id} %))))

(defn- pick-focus
  "Select a valid focus target on workspace WS after a window closes or moves:
  the window that had focus most recently (T336: closing a popup returns to
  the window it was opened over, not to the last one mapped), else the last
  one mapped."
  [st ws]
  (let [on-ws? #(and % (contains? (:windows st) %) (= ws (get-in st [:windows % :ws])))
        last-f (get-in st [:ws-focus ws])
        order (get-in st [:ws-order ws] [])]
    (cond
      (on-ws? last-f) last-f
      :else (or (last (filter on-ws? (get-in st [:focus-history ws])))
                (peek order)))))

(defn set-rule
  "Add or replace a named window rule in ST."
  [st rule]
  (let [n (:name rule)]
    (update st :rules (fn [rs] (conj (vec (remove #(= n (:name %)) rs)) rule)))))

(defn map-window
  "Add a newly mapped window, applying window rules (workspace, floating, border)."
  [st {:keys [id class title tag]}]
  (let [rule (match-rule (:rules st) {:class class :title title :tag tag})
        ws (or (:workspace rule) (:active-ws st))
        floating? (boolean (:float rule))
        win {:id id
             :class (or class "")
             :title (or title "")
             :tag (or tag "")
             :ws ws
             :floating floating?
             :w (:w rule)
             :h (:h rule)
             :center (:center rule)
             :border-w (:border-w rule 0)
             :border-color (:border-color rule)
             :urgent false}
        st (-> st
               (assoc-in [:windows id] win)
               (update-in [:ws-order ws] (fnil conj []) id))]
    (if (and (= ws (:active-ws st)) (not (:no-focus rule)))
      (-> st
          (assoc :focused id)
          (note-focus ws id))
      st)))

(defn- prune-tree
  "Remove window ID from an explicit declarative layout tree."
  [tree id]
  (when tree
    (case (first tree)
      :win (when (not= (second tree) id) tree)
      :dwindle (let [xs (vec (remove #(= % id) (second tree)))]
                 (when (seq xs) [:dwindle xs]))
      :tabs (let [[_ m xs] tree
                  xs' (vec (remove #(= % id) xs))]
              (when (seq xs')
                [:tabs (if (= (:active m) id) (assoc m :active (first xs')) m) xs']))
      (:hsplit :vsplit)
      (let [[tag m a b] tree
            a' (prune-tree a id)
            b' (prune-tree b id)]
        (cond
          (and a' b') [tag m a' b']
          a' a'
          b' b'
          :else nil))
      tree)))

(defn unmap-window
  "Remove a closed/unmapped window cleanly from all workspaces, trees, and focus."
  [st id]
  (if-let [w (get-in st [:windows id])]
    (let [ws (:ws w)
          st (-> st
                 (update :windows dissoc id)
                 (update-in [:ws-order ws] #(vec (remove #{id} %)))
                 (update-in [:ws-trees ws] #(prune-tree % id))
                 (update-in [:ws-hidden ws] #(disj (or % #{}) id))
                 (update :ws-fullscreen #(if (= (get % ws) id) (dissoc % ws) %))
                 (update :ws-focus #(if (= (get % ws) id) (dissoc % ws) %))
                 (forget-focus ws id))
          new-focus (if (= (:focused st) id)
                      (pick-focus st (:active-ws st))
                      (:focused st))]
      (-> st
          (assoc :focused new-focus)
          (cond-> new-focus (note-focus (:active-ws st) new-focus))))
    st))

(defn update-title [st id title]
  (if (contains? (:windows st) id)
    (assoc-in st [:windows id :title] (or title ""))
    st))

(defn update-class [st id cls]
  (if (contains? (:windows st) id)
    (assoc-in st [:windows id :class] (or cls ""))
    st))

(defn update-tag [st id tag]
  (if (contains? (:windows st) id)
    (assoc-in st [:windows id :tag] (or tag ""))
    st))

(defn mark-urgent [st id urgent?]
  (if (contains? (:windows st) id)
    (assoc-in st [:windows id :urgent] (boolean urgent?))
    st))

(defn focus-window [st id]
  (if-let [w (get-in st [:windows id])]
    (let [ws (:ws w)
          ;; If ID is inside a :tabs node on WS, automatically activate that tab!
          activate-in-tree
          (fn rec [node]
            (when node
              (case (first node)
                :tabs (let [[_ m xs] node]
                        (if (some #{id} xs)
                          [:tabs (assoc m :active id) xs]
                          node))
                (:hsplit :vsplit)
                (let [[tag m a b] node] [tag m (rec a) (rec b)])
                node)))]
      (let [st' (-> st
                    (assoc :last-ws (if (= ws (:active-ws st)) (:last-ws st) (:active-ws st)))
                    (assoc :active-ws ws)
                    (assoc :focused id)
                    (note-focus ws id)
                    (assoc-in [:windows id :urgent] false)
                    (update-in [:ws-trees ws] activate-in-tree))
            fs (get-in st' [:ws-fullscreen ws])]
        ;; A window focused under another's fullscreen would take the keys
        ;; unseen: that fullscreen ends instead.
        (if (and fs (not= fs id)
                 (not-any? #(= id (:id %)) (:windows (solve-active st'))))
          (update st' :ws-fullscreen dissoc ws)
          st')))
    st))

(defn switch-workspace [st ws]
  (let [ws (max 1 (min 10 (long ws)))]
    (if (= ws (:active-ws st))
      st
      (let [nf (pick-focus st ws)]
        (-> st
            (assoc :last-ws (:active-ws st))
            (assoc :active-ws ws)
            (assoc :focused nf))))))

(defn move-to-workspace [st id ws]
  (let [ws (max 1 (min 10 (long ws)))]
    (if-let [w (get-in st [:windows id])]
      (let [old-ws (:ws w)]
        (if (= old-ws ws)
          st
          (let [st (-> st
                       (assoc-in [:windows id :ws] ws)
                       (update-in [:ws-order old-ws] #(vec (remove #{id} %)))
                       (update-in [:ws-trees old-ws] #(prune-tree % id))
                       (update-in [:ws-hidden old-ws] #(disj (or % #{}) id))
                       ;; Its fullscreen stays behind, else it covers the old workspace (T317).
                       (update :ws-fullscreen #(if (= (get % old-ws) id) (dissoc % old-ws) %))
                       (update-in [:ws-order ws] (fnil conj []) id)
                       (forget-focus old-ws id)
                       (note-focus ws id))]
            (if (= (:focused st) id)
              (assoc st :focused (pick-focus st old-ws))
              st))))
      st)))

(defn toggle-float [st id]
  (if (contains? (:windows st) id)
    (update-in st [:windows id :floating] not)
    st))

(defn toggle-fullscreen [st id]
  (if-let [w (get-in st [:windows id])]
    (let [ws (:ws w)]
      (update-in st [:ws-fullscreen ws] #(if (= % id) nil id)))
    st))

(defn set-fullscreen
  "Make ID fullscreen on its workspace, or windowed, as its client asked: a
  request names the state it wants, so asking twice must not toggle."
  [st id on?]
  (if-let [w (get-in st [:windows id])]
    (let [ws (:ws w)]
      (cond
        on? (assoc-in st [:ws-fullscreen ws] id)
        (= id (get-in st [:ws-fullscreen ws])) (update st :ws-fullscreen dissoc ws)
        :else st))
    st))

(defn focus-direction [st dir]
  (let [solved (solve-active st)]
    (if-let [target (layout/neighbor-in-direction (:windows solved) (:focused st) dir)]
      (focus-window st target)
      st)))

(defn swap-direction [st dir]
  (let [ws (:active-ws st)
        cur (:focused st)
        solved (solve-active st)
        target (layout/neighbor-in-direction (:windows solved) cur dir)]
    (if (and cur target)
      (let [swap-in-vec (fn [v]
                          (mapv #(cond (= % cur) target (= % target) cur :else %) v))
            swap-in-tree (fn rec [node]
                           (when node
                             (case (first node)
                               :win (let [x (second node)]
                                      [:win (cond (= x cur) target (= x target) cur :else x)])
                               :dwindle [:dwindle (swap-in-vec (second node))]
                               :tabs (let [[_ m xs] node] [:tabs m (swap-in-vec xs)])
                               (:hsplit :vsplit) (let [[t m a b] node] [t m (rec a) (rec b)])
                               node)))]
        (-> st
            (update-in [:ws-order ws] swap-in-vec)
            (update-in [:ws-trees ws] swap-in-tree)))
      st)))

(defn reconcile-rex-tabs
  "First-class declarative Rex tab-group reconciliation (replaces 555 LOC of rexg.hypr!).
  Given {:workspace ws :tabs [w1 w2 ...] :active w1 :tiled [w4 w5] :hidden [w6] :focus w1},
  produces an exact declarative layout tree with zero directional hacks or hidden workspaces."
  [st {:keys [workspace tabs active tiled hidden focus ours? raise?] :or {ours? true}}]
  (let [ws (or workspace (:active-ws st))
        valid? #(contains? (:windows st) %)
        tabs (vec (filter valid? tabs))
        tiled (vec (filter valid? tiled))
        hidden (vec (filter valid? hidden))
        active (if (some #{active} tabs) active (first tabs))
        tab-node (when (seq tabs) [:tabs {:id :rex-tabs :active active :always-bar true} tabs])
        tree (cond
               (and tab-node (seq tiled))
               [:hsplit {:ratio 0.55} tab-node [:dwindle tiled]]
               tab-node tab-node
               (seq tiled) [:dwindle tiled]
               :else nil)
        all-ids (into (into tabs tiled) hidden)
        st (reduce (fn [s id] (move-to-workspace s id ws)) st all-ids)
        st (if tree
             (-> st
                 (assoc-in [:ws-trees ws] tree)
                 (assoc-in [:ws-hidden ws] (set hidden)))
             (-> st
                 (update :ws-trees dissoc ws)
                 (update :ws-hidden dissoc ws)))]
    (if (and focus (valid? focus) (or raise? (and ours? (= ws (:active-ws st)))))
      (focus-window st focus)
      st)))
