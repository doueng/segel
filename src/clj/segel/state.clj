(ns segel.state
  "Pure functional window manager state: workspaces 1..10, window rules,
  declarative tab groups (including first-class Kaj reconciliation), focus
  history, floating windows, and fullscreen state.

  Mirrors specs/quint/segel.qnt so every transition preserves focus and
  membership invariants."
  (:require [segel.layout :as layout]))

(def default-rules
  "Rules every session starts with; init.clj adds its own with
  segel.main/set-rule!."
  [{:name "chrome-extension-popup"
    :title #"^_crx_.*"
    :float true :w 900 :h 520 :center true}])

(defn initial-state
  ([] (initial-state [1600 1000]))
  ([[vw vh]]
   {:output [vw vh]
    :active-ws 1
    :last-ws 1
    :focused nil
    :windows {}          ;; id -> {:id :class :title :tag :ws :floating :urgent :rect ...}
    :ws-order (into {} (for [i (range 1 11)] [i []]))
    :ws-trees {}         ;; optional explicit declarative tree per workspace (e.g., Kaj tabs!)
    :ws-hidden {}        ;; ws -> #{win-id} explicitly hidden (e.g., inactive Kaj tab panes)
    :ws-kaj-tabs {}      ;; ws -> {:tabs [w ...] :layouts {w {:tiled [...] :below ...}}} for atomic tab switches
    :ws-tab-labels {}    ;; ws -> {w label}: the Kaj tab bar's labels, from the reconcile that set its tabs
    :awaiting {}         ;; win id -> ms it mapped: held hidden until a reconcile places it (:await-place)
    :pending-tags {}     ;; win id -> tag announced before the window maps
    :stashed {}          ;; win id -> window a :stash rule keeps off every workspace until unstash
    :ws-focus {}         ;; ws -> last focused win id
    :focus-history {}    ;; ws -> win ids in the order they had focus, most recent last
    :ws-fullscreen {}    ;; ws -> win id or nil
    :rules default-rules
    ;; The drop-down terminal: windows a :dropdown rule claims live
    ;; here, on no workspace. :ids oldest first, the last one is the one that
    ;; shows; :wins their attributes; :shown it is down (and has the focus);
    ;; :leaving it slides up and still draws until release-dropdown;
    ;; :want a toggle asked for one before any mapped; :return the window
    ;; that had the focus before it came down.
    :dropdown {:ids [] :wins {} :shown false :leaving false :want false :return nil}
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

(defn- split-parts
  "Destructure a 3-element [:hsplit a b] or 4-element [:hsplit meta a b] split node."
  [node]
  (let [[tag meta-or-a b maybe-c] node]
    (if (map? meta-or-a)
      [tag meta-or-a b maybe-c]
      [tag nil meta-or-a b])))

(defn- make-split [tag m a b]
  (if m [tag m a b] [tag a b]))

(defn- clamp-ws [ws]
  (max 1 (min 10 (long ws))))

(defn- tree-ids
  "Return the set of all window IDs referenced inside a declarative layout tree."
  [node]
  (when node
    (case (first node)
      :win #{(second node)}
      :dwindle (set (second node))
      :tabs (set (nth node 2))
      (:hsplit :vsplit)
      (let [[_ _ a b] (split-parts node)]
        (into (or (tree-ids a) #{}) (tree-ids b)))
      #{})))

(declare prune-tree)

(defn- effective-tree
  "Build the workspace layout tree combining any explicit declarative tree (e.g.
  Kaj tab groups) with any other non-floating, non-hidden tiled windows on WS."
  [st ws]
  (let [tree (get-in st [:ws-trees ws])
        ;; A tree may name windows that are gone, elsewhere or floating (a
        ;; stale Kaj reconcile, a nil id, a tab made to float): they get no
        ;; tiled rect.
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

(declare solve-active)

(defn dropdown-current
  "The drop-down window that shows when the drop-down is down, or nil."
  [st]
  (peek (get-in st [:dropdown :ids])))

(defn dropdown?
  "ID is a drop-down window."
  [st id]
  (contains? (get-in st [:dropdown :wins]) id))

(defn drop-ms
  "How long the drop-down's slide takes (ms)."
  [st]
  (long (max 0 (:drop-ms (merge layout/default-opts (:opts st)) 0))))

(defn- dropdown-placement
  "The drop-down's entry in the layout: its rect, and :drop 1 while it comes
  or stays down, 2 while it slides up."
  [st]
  (let [{:keys [shown leaving wins]} (:dropdown st)
        cur (dropdown-current st)]
    (when (and cur (or shown leaving))
      (let [opts (merge layout/default-opts (:opts st))
            g (get-in wins [cur :glass])]
        (cond-> (assoc (layout/dropdown-rect (:output st) opts)
                       :id cur
                       :drop (if shown 1 2)
                       :drop-ms (drop-ms st))
          g (assoc :glass g))))))

(defn visible-ids
  "Return the set of window IDs currently visible on the active workspace."
  [st]
  (set (map :id (:windows (solve-active st)))))

(defn- floats-of
  "WS's visible floating windows, bottom to top: in the order they opened, with
  the workspace's focused window on top. Excludes explicitly hidden windows."
  [st ws]
  (let [f (get-in st [:ws-focus ws])
        hidden (get-in st [:ws-hidden ws] #{})
        fl (filterv #(and (get-in st [:windows % :floating])
                          (not (contains? hidden %)))
                    (get-in st [:ws-order ws] []))]
    (mapv #(get-in st [:windows %]) (cond-> (vec (remove #{f} fl)) (some #{f} fl) (conj f)))))

(defn solve-active
  "Compute {:windows [...] :tab-bars [...]} for the active workspace."
  [st]
  (let [ws (:active-ws st)
        floats (floats-of st ws)
        fs (get-in st [:ws-fullscreen ws])
        solved (layout/solve-workspace
                (effective-tree st ws)
                floats fs (:output st) (:opts st))]
    ;; Liquid Glass (a :glass rule) under each window that asked for it, never
    ;; under a fullscreen one, which should stay eligible for direct scanout.
    ;; The drop-down goes over everything, a fullscreen window too.
    (update solved :windows
            (fn [wins]
              (cond-> (mapv (fn [w]
                              (let [g (get-in st [:windows (:id w) :glass])]
                                (if (and g (not (:fullscreen w)))
                                  (assoc w :glass g)
                                  w)))
                            wins)
                (dropdown-placement st) (conj (dropdown-placement st)))))))

(declare map-window focus-fullscreen)

(defn solve-ws
  "Compute {:windows [...] :tab-bars [...]} for workspace WS as if it showed."
  [st ws]
  (solve-active (assoc st :active-ws ws)))

(defn predict-window
  "The rect window W ({:id :class :title :tag}) will get once it maps, for its
  initial configure: an app that draws its first frame at its final size opens
  without a resize. 0 x 0 for a dialog that picks its own size. Nil when it
  will not show (explicitly hidden)."
  [st {:keys [id] :as w}]
  (let [st' (map-window st w)
        ws (get-in st' [:windows id :ws])
        solved (solve-ws st' ws)]
    (or (when (dropdown? st' id)
          ;; Down or not, its first frame is at its own size.
          (assoc (layout/dropdown-rect (:output st') (:opts st')) :id id))
        (when-let [r (some #(when (= id (:id %)) %) (:windows solved))]
          (let [{:keys [own-size w]} (get-in st' [:windows id])]
            (if (and (:floating r) own-size (nil? w)) (assoc r :w 0 :h 0) r)))
        ;; One that waits for the hub will most likely be a new tab: the
        ;; tab group's rect, so it draws its first frame at that size.
        (when (contains? (:awaiting st') id)
          (when-let [bar (some #(when (= :kaj-tabs (:id %)) %) (:tab-bars solved))]
            (some #(when (= (:active bar) (:id %)) (assoc % :id id)) (:windows solved)))))))

(defn- build-kaj-tree
  "Build the declarative layout tree for a Kaj tab group TABS with ACTIVE
  showing, plus ACTIVE's own TILED splits and optional BELOW Tern pair."
  [tabs active tiled below]
  (let [tab-node (when (seq tabs) [:tabs {:id :kaj-tabs :active active :always-bar true} tabs])
        pair (when (and tab-node (some #{(:window below)} tiled)) below)
        tiled' (if pair (vec (remove #{(:window pair)} tiled)) tiled)
        top (cond
              (and tab-node (seq tiled'))
              [:hsplit {:ratio 0.55} tab-node [:dwindle tiled']]
              tab-node tab-node
              (seq tiled') [:dwindle tiled']
              :else nil)]
    (if pair
      [:vsplit {:bottom-px (max 40 (long (or (:px pair) 200)))} top [:win (:window pair)]]
      top)))

(defn- shown-kaj-tab
  "The active tab of workspace WS's tab group, or nil."
  [st ws]
  (some (fn [[_ m xs]] (when (map? m) (:active m)))
        (filter #(and (vector? %) (= :tabs (first %)))
                (tree-seq vector? seq (get-in st [:ws-trees ws])))))

(defn- activate-kaj-tab
  "Update workspace WS's :ws-trees and :ws-hidden in ST to show TAB-PRIMARY
  with its own splits and Tern pair from :ws-kaj-tabs, atomically."
  [st ws tab-primary]
  (if-let [{:keys [tabs layouts]} (get-in st [:ws-kaj-tabs ws])]
    (let [{:keys [tiled below]} (get layouts tab-primary)
          tiled (vec (or tiled []))
          ;; The other tabs' panes, and what was hidden for other reasons
          ;; (a window waiting for its place, one about to close, T440).
          ours (into (set tabs) (mapcat :tiled (vals layouts)))
          ;; A pane two tabs share shows with either.
          hidden (into (set (remove (set tiled) (mapcat :tiled (vals (dissoc layouts tab-primary)))))
                       (remove ours (get-in st [:ws-hidden ws])))
          tree (build-kaj-tree tabs tab-primary tiled below)]
      (if tree
        (-> st
            (assoc-in [:ws-trees ws] tree)
            (assoc-in [:ws-hidden ws] hidden))
        st))
    st))

(defn- kaj-tab-owner
  "When ID belongs to a tab in workspace WS's :ws-kaj-tabs (either as a tab's
  primary window or as one of its :tiled/:below panes), returns that tab's
  primary window id; nil otherwise."
  [st ws id]
  (when-let [{:keys [tabs layouts]} (get-in st [:ws-kaj-tabs ws])]
    (if (some #{id} tabs)
      id
      (some (fn [[tab {:keys [tiled]}]]
              (when (some #{id} tiled) tab))
            layouts))))

(defn- prune-kaj-tabs
  "Remove window ID from a workspace's :ws-kaj-tabs metadata."
  [rt id]
  (when rt
    (let [tabs (vec (remove #{id} (:tabs rt)))
          layouts (into {}
                        (for [t tabs
                              :let [{:keys [tiled below]} (get-in rt [:layouts t])
                                    tiled' (vec (remove #{id} tiled))
                                    below' (when (and below (not= id (:window below))) below)]]
                          [t (cond-> {:tiled tiled'} below' (assoc :below below'))]))]
      (when (seq tabs) {:tabs tabs :layouts layouts}))))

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

(defn- ws-all-placements
  "Window rects for workspace WS: the active layout plus, for Kaj tab groups
  with per-tab layouts, every inactive tab solved at its own split/pair layout
  so switching between single, split, and Tern-pair tabs never resizes any pane."
  [st ws]
  (let [solved (solve-ws st ws)]
    (if-let [{:keys [tabs layouts]} (get-in st [:ws-kaj-tabs ws])]
      (let [base (vec (:windows solved))
            seen (atom (set (map :id base)))
            extra (vec (for [t tabs
                             :when (not (@seen t))
                             :let [tab-ids (into #{t} (:tiled (get layouts t)))
                                   st' (activate-kaj-tab st ws t)]
                             r (:windows (solve-ws st' ws))
                             :when (and (contains? tab-ids (:id r)) (not (@seen (:id r))))]
                         (do (swap! seen conj (:id r)) r)))]
        (into base extra))
      (placements-with-tabs solved))))

(defn stashed
  "The stashed windows, oldest first."
  [st]
  (vec (sort-by :id (vals (:stashed st)))))

(defn hidden-placements
  "Rects for every window that does not show now but will once its workspace
  or tab does, so segel can size it ahead and a switch shows it at once."
  [st]
  (let [active (:active-ws st)
        shown (set (map :id (:windows (solve-active st))))
        wss (set (keep :ws (vals (:windows st))))]
    (into (vec (for [ws wss
                     r (ws-all-placements st ws)
                     :when (not (and (= ws active) (contains? shown (:id r))))]
                 (select-keys r [:id :w :h :fullscreen])))
          (concat
           ;; Drop-down windows out of sight, at the size they come down at.
           (let [{:keys [w h]} (layout/dropdown-rect (:output st) (:opts st))]
             (for [id (get-in st [:dropdown :ids])
                   :when (not (contains? shown id))]
               {:id id :w w :h h :fullscreen false}))
           ;; A stashed float at the size it will show at: no resize then.
           (for [w (stashed st)
                 :when (:floating w)
                 r (:windows (layout/solve-workspace [:dwindle []] [w] nil (:output st) (:opts st)))]
             (select-keys r [:id :w :h :fullscreen]))))))

(defn layout-key
  "What hidden-placements depends on (titles excluded: they change often)."
  [st]
  [(:output st) (:opts st) (:ws-order st) (:ws-trees st) (:ws-hidden st) (:ws-kaj-tabs st) (:ws-fullscreen st)
   (select-keys (:dropdown st) [:ids :shown :leaving])
   (into {} (map (fn [[id w]] [id (select-keys w [:ws :floating :w :h :center])])) (:windows st))
   (set (keys (:stashed st)))])

(defn- pick-focus
  "Select a valid focus target on workspace WS after a window closes or moves:
  the last focused window that shows, else the one focused before it (so
  closing a popup returns to the window it was opened over, not to the last one
  mapped), else the newest. Only a
  window that shows can have the focus, else keys go to one the person can't see."
  [st ws]
  (let [shows (set (map :id (:windows (solve-ws st ws))))
        ;; The drop-down is on no workspace: never a workspace's pick.
        ok? #(and % (shows %) (not (dropdown? st %)))]
    (some #(when (ok? %) %)
          (concat [(get-in st [:ws-focus ws])]
                  (rseq (get-in st [:focus-history ws] []))
                  (rseq (get-in st [:ws-order ws] []))))))

(defn- note-focus
  "Record ID as WS's focused window and the newest in its focus history."
  [st ws id]
  (-> st
      (assoc-in [:ws-focus ws] id)
      (update-in [:focus-history ws] #(conj (vec (remove #{id} %)) id))))

(defn- forget-focus
  "Drop ID from WS's focus memory."
  [st ws id]
  (-> st
      (update :ws-focus #(if (= (get % ws) id) (dissoc % ws) %))
      (update :focus-history #(if (contains? % ws) (update % ws (fn [xs] (vec (remove #{id} xs)))) %))))

(defn set-rule
  "Add or replace a named window rule in ST."
  [st rule]
  (let [n (:name rule)]
    (update st :rules (fn [rs] (conj (vec (remove #(= n (:name %)) rs)) rule)))))

(defn snapshot
  "What a restarted segel needs to put the windows back: the active workspace
  and each window's class, title, workspace and float, in workspace order."
  [st]
  {:active-ws (:active-ws st)
   :windows (vec (for [ws (sort (keys (:ws-order st)))
                       id (get-in st [:ws-order ws])
                       :let [w (get-in st [:windows id])]
                       :when w]
                   (select-keys w [:class :title :ws :floating])))})

(defn take-restore
  "[slot rest]: the first slot of RESTORE (a snapshot's :windows) for a
  window of CLASS and TITLE, else the first for CLASS, and RESTORE without
  it; [nil RESTORE] when none is for CLASS."
  [restore class title]
  (let [restore (vec restore)
        at (fn [ok?] (first (keep-indexed (fn [i r] (when (ok? r) i)) restore)))
        i (or (at #(and (= class (:class %)) (= title (:title %))))
              (at #(= class (:class %))))]
    (if i
      [(nth restore i) (into (subvec restore 0 i) (subvec restore (inc i)))]
      [nil restore])))

(declare show-dropdown map-workspace-window)

(defn- map-dropdown
  "Add drop-down window ID (its RULE says :dropdown): it is the one that
  shows from now on, and it comes down at once when the drop-down is down
  or a toggle asked for it (:want); else it waits out of sight."
  [st {:keys [id class title tag]} rule]
  (let [{:keys [shown want]} (:dropdown st)
        st (-> st
               (update-in [:dropdown :ids] (fnil conj []) id)
               (assoc-in [:dropdown :wins id] {:id id :class (or class "") :title (or title "")
                                               :tag (or tag "") :glass (:glass rule false)})
               (assoc-in [:dropdown :want] false))]
    (if (or shown want)
      (show-dropdown st)
      st)))

(defn map-window
  "Add a newly mapped window, applying window rules (workspace, floating,
  border). A window a restarted segel expects (:restore) goes back where it
  was, over a rule's workspace and float. One a rule says to :await-place
  (a Kaj pane window the hub has not placed yet, T440) maps hidden and
  without the focus until a reconcile names it or release-awaiting lets it
  show: tiled beside the tab group for a frame first, it would flicker. One a
  rule says to :fullscreen (a tiled window) covers its workspace's output from
  its first frame, with no gaps, border or glass. One a rule says to
  :dropdown goes to the drop-down (map-dropdown). One a rule says to :stash
  (Cmd+I's popup, started ahead so it shows at once) maps on no
  workspace, unseen and without the focus, until unstash shows it; :show
  maps it now instead. A :dialog (it has a parent window or a fixed size)
  floats centred at the size it drew, :w x :h, unless a rule says otherwise."
  [st {:keys [id class title tag at show] :as w}]
  (if (or (contains? (:windows st) id) (dropdown? st id) (contains? (:stashed st) id))
    st
    (let [tag (or (not-empty tag) (get-in st [:pending-tags id]) "")
          rule (match-rule (:rules st) {:class class :title title :tag tag})]
      (if (:dropdown rule)
        (map-dropdown (update st :pending-tags dissoc id) (assoc w :tag tag) rule)
        (map-workspace-window st w)))))

(defn- map-workspace-window
  [st {:keys [id class title tag at show dialog w h]}]
  (let [tag (or (not-empty tag) (get-in st [:pending-tags id]) "")
          st (update st :pending-tags dissoc id)
          [slot restore] (take-restore (:restore st) (or class "") (or title ""))
          st (if slot (assoc st :restore restore) st)
          rule (match-rule (:rules st) {:class class :title title :tag tag})
          ws (clamp-ws (or (:ws slot) (:workspace rule) (:active-ws st)))
          floating? (boolean (cond
                              slot (:floating slot)
                              (contains? rule :float) (:float rule)
                              :else (and dialog (not (:await-place rule)) (not (:fullscreen rule)))))
          own-size? (boolean (and dialog (not (:w rule)) (not (:h rule))))
          win {:id id
               :class (or class "")
               :title (or title "")
               :tag (or tag "")
               :ws ws
               :floating floating?
               :w (if own-size? w (:w rule))
               :h (if own-size? h (:h rule))
               ;; While it floats, its slot follows the size it draws (update-size).
               :own-size own-size?
               :center (:center rule)
               :border-w (:border-w rule 0)
               :border-color (:border-color rule)
               ;; true, false or a map of this window's own glass parameters.
               :glass (:glass rule false)
               :urgent false}
          await? (and (:await-place rule) (not floating?))]
      (if (and (:stash rule) (not slot) (not show))
        (assoc-in st [:stashed id] (dissoc win :ws))
        (let [st (cond-> (-> st
                             (assoc-in [:windows id] win)
                             (update-in [:ws-order ws] (fnil conj []) id))
                   await? (-> (update-in [:ws-hidden ws] (fnil conj #{}) id)
                              (assoc-in [:awaiting id] (or at 0))))
              st (cond
                   await? st
                   (and (= ws (:active-ws st)) (not (:no-focus rule)))
                   ;; A tiled window opened over a fullscreen one would take the keys
                   ;; unseen: the fullscreen ends, as when focusing a window under it.
                   ;; A float shows above the fullscreen, which stays (Cmd+I's popup
                   ;; over the YouTube workspace, T588).
                   (cond-> (-> st
                               (assoc :focused id)
                               (note-focus ws id))
                     (not floating?) (update :ws-fullscreen #(if (get % ws) (dissoc % ws) %)))
                   (and (= ws (:active-ws st)) (nil? (:focused st)))
                   (-> st (assoc :focused id) (note-focus ws id))
                   :else st)]
          (if (and (:fullscreen rule) (not floating?) (not await?))
            (-> st (assoc-in [:ws-fullscreen ws] id) (focus-fullscreen id))
            st)))))

(defn unstash
  "Show stashed window ID on the active workspace with the focus, placed by
  its rules as if it mapped now. Anything else: ST as it is."
  [st id]
  (if-let [w (get-in st [:stashed id])]
    (-> st
        (update :stashed dissoc id)
        (map-window {:id id :class (:class w) :title (:title w) :tag (:tag w) :show true
                     :dialog (:own-size w) :w (:w w) :h (:h w)}))
    st))

(defn heir
  "The tab that shows once ACTIVE goes from OLD, the tab order it was in,
  leaving the tabs NEW: ACTIVE when it stays, else its nearest neighbour on
  the right that stays, else on the left (Kaj's Tabs: close, T438), else
  NEW's first."
  [old active new]
  (let [stays (set new)
        old (vec old)
        i (or (first (keep-indexed (fn [i x] (when (= x active) i)) old)) -1)]
    (cond
      (stays active) active
      (neg? i) (first new)
      :else (or (some stays (subvec old (inc i)))
                (some stays (reverse (subvec old 0 i)))
                (first new)))))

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
                [:tabs (if (= (:active m) id) (assoc m :active (heir xs (:active m) xs')) m) xs']))
      (:hsplit :vsplit)
      (let [[tag m a b] (split-parts tree)
            a' (prune-tree a id)
            b' (prune-tree b id)]
        (cond
          (and a' b') (make-split tag m a' b')
          a' a'
          b' b'
          :else nil))
      tree)))

(defn- leave-tree
  "Window ID left WS: take it out of the workspace's tree, tabs and hidden
  panes. When it was the active tab, its heir shows with its own panes."
  [st ws id]
  (let [was (shown-kaj-tab st ws)
        st (-> st
               (update-in [:ws-trees ws] #(prune-tree % id))
               (update-in [:ws-hidden ws] #(disj (or % #{}) id))
               (update-in [:ws-kaj-tabs ws] #(prune-kaj-tabs % id)))
        now (shown-kaj-tab st ws)]
    (if (and now (= was id)) (activate-kaj-tab st ws now) st)))

(declare unmap-dropdown)

(defn unmap-window
  "Remove a closed/unmapped window cleanly from all workspaces, trees, and focus."
  [st id]
  (if-let [w (when-not (dropdown? st id) (get-in st [:windows id]))]
    (let [ws (:ws w)
          st (-> st
                 (update :windows dissoc id)
                 (update-in [:ws-order ws] #(vec (remove #{id} %)))
                 (leave-tree ws id)
                 (update :ws-fullscreen #(if (= (get % ws) id) (dissoc % ws) %))
                 (update :awaiting dissoc id)
                 (update :pending-tags dissoc id)
                 (update-in [:ws-tab-labels ws] dissoc id)
                 (forget-focus ws id))
          new-focus (if (= (:focused st) id)
                      (pick-focus st (:active-ws st))
                      (:focused st))]
      (-> st
          (assoc :focused new-focus)
          (cond-> new-focus (note-focus (:active-ws st) new-focus))))
    (cond
      (dropdown? st id) (unmap-dropdown st id)
      (contains? (:stashed st) id) (-> st (update :stashed dissoc id) (update :pending-tags dissoc id))
      :else st)))

(declare focus-window)

(defn release-awaiting
  "Show the windows that waited for a reconcile longer than MS (at NOW):
  the hub that would place them is gone or late, and a window must not stay
  unseen."
  [st now ms]
  (let [late (keep (fn [[id at]] (when (>= (- now at) ms) id)) (:awaiting st))]
    (if (empty? late)
      st
      (let [st' (reduce (fn [s id]
                          (let [ws (get-in s [:windows id :ws])]
                            (-> s
                                (update :awaiting dissoc id)
                                (update-in [:ws-hidden ws] #(disj (or % #{}) id)))))
                        st late)]
        (if (and (nil? (:focused st')) (seq (visible-ids st')))
          (if-let [nf (pick-focus st' (:active-ws st'))]
            (focus-window st' nf)
            st')
          st')))))

(defn update-size
  "A dialog drew itself at W x H: while it floats at its own size, its slot
  is that size."
  [st id w h]
  (let [{:keys [ws floating own-size]} (get-in st [:windows id])]
    (if (and floating own-size (not= id (get-in st [:ws-fullscreen ws])))
      (update-in st [:windows id] assoc :w w :h h)
      st)))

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
    (assoc-in st [:pending-tags id] (or tag ""))))

(defn mark-urgent [st id urgent?]
  (if (contains? (:windows st) id)
    (assoc-in st [:windows id :urgent] (boolean urgent?))
    st))

(defn focus-window
  "Focus ID, showing its workspace and tab. If ID belongs to a Kaj tab in
  :ws-kaj-tabs (including a currently hidden split or Tern-pair pane),
  atomically activates that tab's full layout. Otherwise a pane Kaj hides
  explicitly keeps hidden and does not take the focus."
  [st id]
  (let [w0 (get-in st [:windows id])
        ws (:ws w0)
        tab-owner (when w0 (kaj-tab-owner st ws id))]
    (if-let [w (when (and w0 (or tab-owner (not (get-in st [:ws-hidden ws id])))) w0)]
      (let [;; If ID is inside a :tabs node on WS, automatically activate that tab!
            activate-in-tree
            (fn rec [node]
              (when node
                (case (first node)
                  :tabs (let [[_ m xs] node]
                          (if (some #{id} xs)
                            [:tabs (assoc m :active id) xs]
                            node))
                  (:hsplit :vsplit)
                  (let [[tag m a b] (split-parts node)] (make-split tag m (rec a) (rec b)))
                  node)))
            ;; What shows already (a float, the tab that stands in for a
            ;; floated active one, a pane two tabs share) switches no tab.
            shows? (some #(= id (:id %)) (:windows (solve-ws st ws)))
            st' (-> st
                    (assoc :last-ws (if (= ws (:active-ws st)) (:last-ws st) (:active-ws st)))
                    (assoc :active-ws ws)
                    (assoc :focused id)
                    (note-focus ws id)
                    (assoc-in [:windows id :urgent] false)
                    (as-> s
                      (cond
                        shows? s
                        tab-owner (activate-kaj-tab s ws tab-owner)
                        :else (update-in s [:ws-trees ws] activate-in-tree))))
            fs (get-in st' [:ws-fullscreen ws])]
        ;; A window focused under another's fullscreen would take the keys
        ;; unseen: that fullscreen ends instead.
        (if (and fs (not= fs id)
                 (not-any? #(= id (:id %)) (:windows (solve-active st'))))
          (update st' :ws-fullscreen dissoc ws)
          st'))
      st)))

(defn focus-tab
  "Activate TAB-ID's tab first, then focus the most recently focused non-floating
  pane owned by that tab (else TAB-ID). Activating first ensures switching to a
  tab still switches even when its last-focused pane is already visible
  (floating or shared with another tab)."
  [st tab-id]
  (if-let [w0 (get-in st [:windows tab-id])]
    (let [ws (:ws w0)
          tab-owner (kaj-tab-owner st ws tab-id)]
      (if tab-owner
        (let [st1 (activate-kaj-tab st ws tab-owner)
              {:keys [tiled]} (get-in st1 [:ws-kaj-tabs ws :layouts tab-owner])
              hidden (get-in st1 [:ws-hidden ws] #{})
              owned (cons tab-owner tiled)
              non-float? (fn [id]
                           (when-let [w (get-in st1 [:windows id])]
                             (and (= ws (:ws w))
                                  (not (:floating w))
                                  (not (contains? hidden id)))))
              cands (set (filter non-float? owned))
              target (or (some cands (rseq (get-in st1 [:focus-history ws] [])))
                         (when (non-float? tab-owner) tab-owner)
                         (first (filter non-float? tiled))
                         tab-owner)]
          (focus-window st1 target))
        (focus-window st tab-id)))
    st))

(defn switch-workspace [st ws]
  (let [ws (max 1 (min 10 (long ws)))]
    (if (= ws (:active-ws st))
      st
      (let [nf (pick-focus st ws)]
        (cond-> (-> st
                    (assoc :last-ws (:active-ws st))
                    (assoc :active-ws ws)
                    (assoc :focused nf))
          nf (note-focus ws nf))))))

(defn move-to-workspace [st id ws]
  (let [ws (max 1 (min 10 (long ws)))]
    (if-let [w (get-in st [:windows id])]
      (let [old-ws (:ws w)]
        (if (= old-ws ws)
          st
          (let [st (-> st
                       (assoc-in [:windows id :ws] ws)
                       (update-in [:ws-order old-ws] #(vec (remove #{id} %)))
                       (leave-tree old-ws id)
                       ;; Its fullscreen stays behind, else it covers the old workspace.
                       (update :ws-fullscreen #(if (= (get % old-ws) id) (dissoc % old-ws) %))
                       (forget-focus old-ws id)
                       (update-in [:ws-order ws] (fnil conj []) id))
                active? (= ws (:active-ws st))]
            (cond
              (= (:focused st) id)
              (let [st (note-focus st ws id)
                    nf (pick-focus st (:active-ws st))]
                (cond-> (assoc st :focused nf) nf (note-focus (:active-ws st) nf)))
              ;; Moved onto the workspace that shows, with nothing focused there.
              (and active? (nil? (:focused st))) (-> st (note-focus ws id) (assoc :focused id))
              ;; Onto the workspace that shows, beside the focused window: focus stays.
              active? st
              ;; Elsewhere: it has the focus there when that workspace shows.
              :else (note-focus st ws id)))))
      st)))

(defn show-dropdown
  "Bring the drop-down down over the active workspace with the focus,
  remembering the window it takes the focus from. No drop-down window:
  unchanged."
  [st]
  (if-let [cur (dropdown-current st)]
    (let [f (:focused st)]
      (-> st
          (update :dropdown assoc :shown true :leaving false :want false
                  :return (if (and f (not (dropdown? st f))) f (get-in st [:dropdown :return])))
          (assoc :focused cur)))
    st))

(defn- give-focus-back
  "After the drop-down went up: the focus goes back to the window it came
  down over when that still shows, else to the active workspace's pick."
  [st]
  (let [r (get-in st [:dropdown :return])
        ws (:active-ws st)
        nf (if (and r (contains? (:windows st) r) (= ws (get-in st [:windows r :ws]))
                    (contains? (visible-ids st) r))
             r
             (pick-focus st ws))]
    (cond-> (-> st (assoc :focused nf) (assoc-in [:dropdown :return] nil))
      nf (note-focus ws nf))))

(defn hide-dropdown
  "Send the drop-down up (it slides out of sight, :leaving, until
  release-dropdown) and give the focus back. Not down: unchanged."
  [st]
  (if (get-in st [:dropdown :shown])
    (-> st
        (update :dropdown assoc :shown false :leaving true)
        give-focus-back)
    st))

(defn toggle-dropdown
  "Cmd+P: down when up, up when down. With no drop-down window yet it
  only marks that one is wanted (:want), so the window the caller launches
  comes down as it maps; a second toggle before it maps takes that back."
  [st]
  (cond
    (get-in st [:dropdown :shown]) (hide-dropdown st)
    (dropdown-current st) (show-dropdown st)
    :else (update-in st [:dropdown :want] not)))

(defn settle-dropdown
  "The drop-down shows only while it has the focus: when the focus went to
  another window (a click below it, a workspace switch, a new window) it
  goes up, and the focus stays where it went."
  [st]
  (let [{:keys [shown]} (:dropdown st)]
    (if (and shown (not= (:focused st) (dropdown-current st)))
      (update st :dropdown assoc :shown false :leaving true :return nil)
      st)))

(defn release-dropdown
  "Its slide up over, the drop-down leaves the layout."
  [st]
  (if (get-in st [:dropdown :leaving])
    (assoc-in st [:dropdown :leaving] false)
    st))

(defn- unmap-dropdown
  "Drop-down window ID closed. When it was the one down, the one before it
  comes down in its place, or, the last one gone, the focus goes back."
  [st id]
  (let [was (dropdown-current st)
        st (-> st
               (update-in [:dropdown :ids] #(vec (remove #{id} %)))
               (update-in [:dropdown :wins] dissoc id))]
    (cond
      (not= id was) st
      (not (get-in st [:dropdown :shown])) (assoc-in st [:dropdown :leaving] false)
      (dropdown-current st) (assoc st :focused (dropdown-current st))
      :else (-> st
                (update :dropdown assoc :shown false :leaving false)
                give-focus-back))))

(defn toggle-float
  "Float ID, or tile it. A focused float that tiles out of sight (under
  another's fullscreen, or into an inactive tab) would keep the keys unseen:
  they go to the fullscreen window, or what else shows. A window that floats
  into sight takes them, as one that opens there does."
  [st id]
  (let [{:keys [ws] :as w} (get-in st [:windows id])]
    (if (or (nil? w) (contains? (get-in st [:ws-hidden ws]) id))
      st
      (let [st' (update-in st [:windows id :floating] not)
            f (:focused st)
            vis (visible-ids st)
            vis' (visible-ids st')
            nf (cond
                 (and f (not (contains? vis' f))) (or (get-in st [:ws-fullscreen ws]) (pick-focus st' ws))
                 (and (contains? vis' id) (not (contains? vis id)) (not (dropdown? st f))) id
                 :else f)]
        (if (= nf f)
          st'
          (cond-> (assoc st' :focused nf) nf (note-focus ws nf)))))))

(defn- focus-fullscreen
  "A window that goes fullscreen has the focus on its workspace: the keys go to
  what covers the screen. A hidden pane that leaves fullscreen gives it up."
  [st id]
  (let [ws (get-in st [:windows id :ws])]
    (cond
      (= id (get-in st [:ws-fullscreen ws]))
      (cond-> (note-focus st ws id)
        (= ws (:active-ws st)) (assoc :focused id))
      (and (= id (:focused st)) (not (contains? (visible-ids st) id)))
      (let [nf (pick-focus st ws)]
        (cond-> (assoc st :focused nf) nf (note-focus ws nf)))
      :else st)))

(defn toggle-fullscreen [st id]
  (if-let [w (get-in st [:windows id])]
    (let [ws (:ws w)]
      (-> st
          (update-in [:ws-fullscreen ws] #(if (= % id) nil id))
          (focus-fullscreen id)))
    st))

(defn set-fullscreen
  "Make ID fullscreen on its workspace, or windowed, as its client asked: a
  request names the state it wants, so asking twice must not toggle."
  [st id on?]
  (if-let [w (get-in st [:windows id])]
    (let [ws (:ws w)]
      (cond
        on? (-> st (assoc-in [:ws-fullscreen ws] id) (focus-fullscreen id))
        (= id (get-in st [:ws-fullscreen ws])) (-> st (update :ws-fullscreen dissoc ws) (focus-fullscreen id))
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
        ;; Tiles swap places; a float holds none.
        target (layout/neighbor-in-direction (remove :floating (:windows solved)) cur dir)]
    (if (and cur target)
      (let [swap #(cond (= % cur) target (= % target) cur :else %)
            swap-in-vec #(mapv swap %)
            swap-in-tree (fn rec [node]
                           (when node
                             (case (first node)
                               :win [:win (swap (second node))]
                               :dwindle [:dwindle (swap-in-vec (second node))]
                               :tabs (let [[_ m xs] node] [:tabs (update m :active swap) (swap-in-vec xs)])
                               (:hsplit :vsplit) (let [[t m a b] (split-parts node)] (make-split t m (rec a) (rec b)))
                               node)))
            ;; Each takes the other's place in every tab, so a tab switch or a
            ;; focus rebuilds the tree as swapped.
            swap-in-tabs (fn [{:keys [tabs layouts]}]
                           {:tabs (swap-in-vec tabs)
                            :layouts (into {} (for [[t {:keys [tiled below]}] layouts]
                                                [(swap t) (cond-> {:tiled (swap-in-vec tiled)}
                                                            below (assoc :below (update below :window swap)))]))})]
        (cond-> (-> st
                    (update-in [:ws-order ws] swap-in-vec)
                    (update-in [:ws-trees ws] swap-in-tree))
          (get-in st [:ws-kaj-tabs ws]) (update-in [:ws-kaj-tabs ws] swap-in-tabs)))
      st)))

(defn reconcile-kaj-tabs
  "First-class declarative Kaj tab-group reconciliation (replaces 555 LOC of brygga.hypr!).
  Given {:workspace ws :tabs [w1 w2 ...] :active w1 :tiled [w4 w5] :hidden [w6] :focus w1
         :tab-layouts {w1 {:tiled [...] :below {:window w :px h}} ...}},
  produces an exact declarative layout tree with zero directional hacks or hidden workspaces.
  When :tab-layouts is provided, segel knows each tab's splits and Tern pairs ahead of time
  so hidden-placements sizes every tab at its own final rect and focus-window switches tabs
  atomically with zero intermediate layouts or resizes.
  :below {:window w :px h} (T415): tiled window w is the bottom pane of a
  Tern pair, stacked under the tab group, h logical px high, with the gap
  between them, so each shows as its own glass pane."
  [st {:keys [workspace tabs active tiled hidden focus ours? raise? below tab-layouts labels] :or {ours? true}}]
  (let [ws (clamp-ws (or workspace (:active-ws st)))
        valid? #(contains? (:windows st) %)
        ;; What shows now, so a spec without a valid :active (sent while
        ;; Kaj's view still had the closed tab) keeps it, or its heir.
        shown-tab (shown-kaj-tab st ws)
        old-tabs (or (get-in st [:ws-kaj-tabs ws :tabs])
                     (some (fn [n] (when (and (vector? n) (= :tabs (first n))) (nth n 2)))
                           (tree-seq vector? seq (get-in st [:ws-trees ws]))))
        ;; Each window goes in one place: a tab, else tiled, else hidden.
        tabs (vec (distinct (filter valid? tabs)))
        tab-set (set tabs)
        norm-layouts (when (and (map? tab-layouts) (seq tabs))
                       (into {}
                             (for [t tabs
                                   :let [{t-tiled :tiled t-below :below} (get tab-layouts t)
                                         ts (vec (distinct (remove tab-set (filter valid? t-tiled))))
                                         tb (when (and t-below (some #{(:window t-below)} ts)) t-below)]]
                               [t (cond-> {:tiled ts} tb (assoc :below tb))])))
        active (cond (some #{active} tabs) active
                     shown-tab (heir old-tabs shown-tab tabs)
                     :else (first tabs))
        tiled (vec (distinct (remove tab-set (filter valid? (if norm-layouts
                                                              (get-in norm-layouts [active :tiled])
                                                              tiled)))))
        below (if norm-layouts (get-in norm-layouts [active :below]) below)
        hidden (vec (distinct (remove (set (concat tabs tiled))
                                      (filter valid? (if norm-layouts
                                                       (concat hidden (mapcat :tiled (vals (dissoc norm-layouts active))))
                                                       hidden)))))
        tree (build-kaj-tree tabs active tiled below)
        all-ids (into (into tabs tiled) hidden)
        st (reduce (fn [s id] (move-to-workspace s id ws)) st all-ids)
        ;; Windows still waiting for their place stay hidden: this spec
        ;; was made before the hub knew them.
        st (update st :awaiting #(apply dissoc % all-ids))
        waiting (set (filter #(= ws (get-in st [:windows % :ws])) (keys (:awaiting st))))
        st (if (and (map? labels) (seq tabs))
             (assoc-in st [:ws-tab-labels ws] (into {} (for [t tabs :let [l (get labels t)] :when (string? l)] [t l])))
             (update st :ws-tab-labels dissoc ws))
        st (if tree
             (-> st
                 (assoc-in [:ws-trees ws] tree)
                 (assoc-in [:ws-hidden ws] (into (set hidden) waiting))
                 (as-> s
                   (if norm-layouts
                     (assoc-in s [:ws-kaj-tabs ws] {:tabs tabs :layouts norm-layouts})
                     (update s :ws-kaj-tabs dissoc ws))))
             (-> st
                 (update :ws-trees dissoc ws)
                 (update :ws-hidden #(if (seq waiting) (assoc % ws waiting) (dissoc % ws)))
                 (update :ws-kaj-tabs dissoc ws)))]
    (let [st (if (and focus (valid? focus) (or raise? (and ours? (= ws (:active-ws st)))))
               (focus-window st focus)
               st)
          vis (visible-ids st)]
      (cond
        ;; The focused window became an inactive tab or a hidden pane: keys go to
        ;; what shows in its place (the group's active tab, or pick-focus, else nil).
        (and (:focused st) (not (contains? vis (:focused st))))
        (let [f (:focused st)
              nf (or (when (and (= ws (:active-ws st)) (some #{f} tabs) (contains? vis active)) active)
                     (pick-focus st (:active-ws st)))]
          (if nf (focus-window st nf) (assoc st :focused nil)))

        ;; Nothing was focused (e.g. workspace only had hidden/awaiting windows)
        ;; and now at least one window shows on the active workspace.
        (and (nil? (:focused st)) (seq vis))
        (if-let [nf (pick-focus st (:active-ws st))]
          (focus-window st nf)
          st)

        :else st))))
