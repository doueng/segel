(ns segel.main
  "Main compositor event loop, Zig error boundary, IPC Clojure/EDN evaluator,
  live ~/.config/segel/init.clj hot-reload, and public scripting API."
  (:require [babashka.fs :as fs]
            [clojure.string :as str]
            [segel.clipboard :as clip]
            [segel.compat :as compat]
            [segel.core :as core]
            [segel.default :as defaults]
            [segel.facts :as sfacts]
            [segel.keys :as keys]
            [segel.state :as state]
            [segel.ui :as ui]))

(defonce wm (atom (state/initial-state)))
(defonce keyreg (atom (keys/make-registry)))
(defonce ui-state
  (atom {:notifications []
         :osd nil
         :osd-until 0
         :launcher nil
         :leader-panel nil
         :winhints nil
         :ipc-reply nil
         :error-msg nil}))

(defonce ^:private last-config-mtime (atom nil))

(defn config-path []
  (let [xdg (or (System/getenv "XDG_CONFIG_HOME")
                (str (System/getenv "HOME") "/.config"))]
    (str xdg "/segel/init.clj")))

(defn state-db-path
  "segel.db in the state folder. A vela.db left by vela, segel's old name, is
  renamed with its -wal and -shm."
  []
  (let [xdg (or (System/getenv "XDG_STATE_HOME")
                (str (System/getenv "HOME") "/.local/state"))
        dir (str xdg "/segel")
        db (str dir "/segel.db")
        old (str xdg "/vela")]
    ;; vela's state folder moves to segel's, leaving a vela link.
    (when (and (not (fs/exists? dir)) (fs/directory? old) (not (fs/sym-link? old)))
      (try (fs/move old dir)
           (fs/create-sym-link old "segel")
           (catch Exception _ nil)))
    (try (fs/create-dirs dir) (catch Exception _ nil))
    (when (and (not (fs/exists? db)) (fs/exists? (str dir "/vela.db")))
      (doseq [suffix ["" "-wal" "-shm"]]
        (try (when (fs/exists? (str dir "/vela.db" suffix))
               (fs/move (str dir "/vela.db" suffix) (str db suffix)))
             (catch Exception _ nil))))
    db))

;; ---------------------------- scene & UI commit ----------------------------

(defonce ^:private last-sync (atom {}))

;; When the drop-down began to slide up (us, on the clock that draws the
;; slide), until release-dropdown! takes it out of the layout.
(defonce ^:private dropdown-leaving-at (atom nil))

(defn sync-scene!
  "Commit active workspace layout + unified Dusk UI tree to Zig atomically.
  Only what changed goes to Zig: a title or an overlay does not re-commit the
  layout (each commit redraws the screen and its blur), and windows that do
  not show are sized ahead for their workspace or tab."
  []
  ;; The drop-down shows only while it has the focus (state/settle-dropdown).
  (let [st (swap! wm state/settle-dropdown)]
    (cond
      (not (get-in st [:dropdown :leaving])) (reset! dropdown-leaving-at nil)
      (nil? @dropdown-leaving-at) (reset! dropdown-leaving-at (core/clock-us))))
  (let [st @wm
        solved (state/solve-active st)
        ui-s @ui-state
        ;; The Kaj tab bar reads the labels of the reconcile that set its
        ;; tabs, so its members, active tab and numbers change together.
        labels (apply merge (vals (:ws-tab-labels st)))
        tree (ui/build-ui-tree
              (assoc ui-s
                     :tab-bars (:tab-bars solved)
                     :windows (reduce-kv (fn [ws id l] (if (contains? ws id) (assoc-in ws [id :title] l) ws))
                                         (:windows st) (or labels {})))
              (:output st))
        prev @last-sync
        lkey (state/layout-key st)]
    (when (not= (:windows solved) (:layout prev))
      (core/commit-layout! (:windows solved)))
    (when (not= tree (:tree prev))
      (core/commit-ui! tree))
    (core/focus! (or (:focused st) 0))
    (when (not= lkey (:layout-key prev))
      (core/preconfigure! (state/hidden-placements st)))
    (reset! last-sync {:layout (:windows solved) :tree tree :layout-key lkey})
    solved))

(defn resync!
  "Send the whole scene to Zig again, as after an output change."
  []
  (reset! last-sync {})
  (sync-scene!))

;; ---------------------------- public scripting API ----------------------------

(defn windows [] (vec (vals (:windows @wm))))
(defn active-workspace [] (:active-ws @wm))
(defn focused [] (:focused @wm))
(defn perf [] (core/perf))

;; A co-pilot (Spejare): marks on the screen, whether the screen changed, and
;; a seat for its input that the person's own input takes back.

(defn set-annotations!
  "Replaces the marks drawn over every window, at most 64. An op is
  {:kind :ring :x :y :r}, {:kind :box :x :y :w :h},
  {:kind :arrow :x1 :y1 :x2 :y2} or {:kind :label :x :y :label}, in the logical
  px of `windows`; each takes :label and :color, a \"#rrggbb\", \"#rrggbbaa\"
  or a u32 ARGB. They take no input, and Escape clears them. A bad op throws
  and leaves the marks as they were."
  [ops]
  {:ok true :count (core/set-annotations! ops)})

(defn clear-annotations! []
  (core/set-annotations! nil)
  {:ok true})

(defn annotations [] (core/annotations))

(defn frame-state
  "What the screen shows: :frame-hash, 16 hex digits that change when windows,
  their contents, segel's UI or the focus do, but not with the pointer or the
  annotations; :damage-seq, how many frames were composed; :focused-window."
  []
  (assoc (core/frame-state)
         :focused-window (get-in @wm [:windows (:focused @wm)])))

(defn agent-seat-state
  ":active when armed, :preempted when the person has used a key, the pointer
  or the touchpad since."
  []
  (core/agent-seat-state))

(defn set-agent-seat!
  "Arms the agent seat, clearing :preempted, or disarms it. agent-key!,
  agent-pointer! and agent-click! are dropped unless it is armed and not
  preempted. Returns agent-seat-state."
  [on?]
  (core/set-agent-seat! (boolean on?)))

(defn agent-key!
  "Presses and releases an evdev keycode in the focused window with mods
  (shift 1, ctrl 2, alt 4, super 8). False when dropped."
  [mods keycode]
  (core/agent-key! mods keycode))

(defn agent-pointer!
  "Moves the pointer to logical x y. False when dropped."
  [x y]
  (core/agent-pointer! x y))

(defn agent-click!
  "Clicks an evdev button (left 272) under the pointer. False when dropped."
  [button]
  (core/agent-click! button))

(def await-place-ms
  "How long a window an :await-place rule holds waits for a reconcile
  before it shows anyway."
  1500)

(defn- release-awaiting! []
  (when (seq (:awaiting @wm))
    (let [before @wm]
      (swap! wm state/release-awaiting (System/currentTimeMillis) await-place-ms)
      (when-not (identical? before @wm) (sync-scene!)))))

(defn- broadcast-focus-if-changed! [prev]
  (let [cur (:focused @wm)]
    (when (and cur (not= prev cur))
      (core/ipc-broadcast! (str (pr-str {:event :window-focus :id cur}) "\n")))))

(defn focus! [id]
  (let [prev (:focused @wm)]
    (swap! wm state/focus-window id)
    (sync-scene!)
    (broadcast-focus-if-changed! prev)
    id))

(defn focus-tab-pane!
  "Activate TAB-ID's tab and focus its most recently focused non-floating pane."
  [tab-id]
  (let [prev (:focused @wm)]
    (swap! wm state/focus-tab tab-id)
    (sync-scene!)
    (broadcast-focus-if-changed! prev)
    (:focused @wm)))

(defn switch-workspace! [ws]
  (let [prev (:focused @wm)]
    (swap! wm state/switch-workspace ws)
    (sync-scene!)
    (broadcast-focus-if-changed! prev)
    ws))

(defn move-window-to-workspace! [id ws]
  (when id
    (let [old-ws (get-in @wm [:windows id :ws])]
      (swap! wm state/move-to-workspace id ws)
      (sync-scene!)
      (let [new-ws (get-in @wm [:windows id :ws])]
        (when (and new-ws (not= old-ws new-ws))
          (core/ipc-broadcast! (str (pr-str {:event :window-move :id id :ws new-ws}) "\n"))))
      :ok)))

(defn move-to-workspace! [ws]
  (when-let [id (:focused @wm)]
    (move-window-to-workspace! id ws)))

(defn stashed
  "The windows a :stash rule holds unseen, as {:id :class :title ...}."
  []
  (state/stashed @wm))

(defn unstash!
  "Show stashed window ID on the active workspace with the focus (Cmd+I's
  popup, started ahead). Nil when ID is not stashed."
  [id]
  (when (get-in @wm [:stashed id])
    (let [prev (:focused @wm)]
      (swap! wm state/unstash id)
      (sync-scene!)
      (let [{:keys [class title tag]} (get-in @wm [:windows id])]
        (core/ipc-broadcast! (str (pr-str {:event :window-map :id id :class class :title title :tag tag}) "\n")))
      (broadcast-focus-if-changed! prev)
      id)))

(defn set-rule!
  "Add or replace a named window rule (accepting regex or pattern string)."
  [rule]
  (let [rule (cond-> rule
               (string? (:class rule)) (update :class re-pattern)
               (string? (:title rule)) (update :title re-pattern)
               (string? (:tag rule)) (update :tag re-pattern))]
    (swap! wm state/set-rule rule)
    :ok))

(defonce ^:private dropdown-launch (atom nil))

(defn set-dropdown!
  "Make windows of CLASS (a regex or pattern string) the drop-down terminal:
  LAUNCH (a fn) starts one when toggle-dropdown! finds none; HEIGHT is the
  share of the screen it covers from the top (0.5), MS its slide (360; 0 at
  once)."
  [{:keys [class launch height ms]}]
  (set-rule! {:name "dropdown" :class class :dropdown true})
  (reset! dropdown-launch launch)
  (swap! wm update :opts merge (cond-> {} height (assoc :drop-height height) ms (assoc :drop-ms ms)))
  (resync!)
  :ok)

(defn dropdown
  "The drop-down's state: its windows (:ids, the last one shows), :shown,
  :leaving (sliding up)."
  []
  (select-keys (:dropdown @wm) [:ids :shown :leaving :want :return]))

(defn toggle-dropdown!
  "Bring the drop-down terminal down over everything, or send it back up
  and give the focus back. With none open yet, set-dropdown!'s :launch
  starts one, which comes down as it maps."
  []
  (let [prev (:focused @wm)
        launch @dropdown-launch]
    (when (or launch (state/dropdown-current @wm))
      (swap! wm state/toggle-dropdown)
      (when (and launch (get-in @wm [:dropdown :want]))
        (launch))
      (sync-scene!)
      (broadcast-focus-if-changed! prev))
    (:shown (dropdown))))

(defn release-dropdown!
  "Take the drop-down out of the layout once its slide up is over (main's
  loop calls it every step)."
  []
  (when-let [at @dropdown-leaving-at]
    (when (>= (core/clock-us)
              (+ at (* 1000 (+ (state/drop-ms @wm) 40))))
      (swap! wm state/release-dropdown)
      (sync-scene!))))

(defn focus-dir! [dir]
  (let [prev (:focused @wm)]
    (swap! wm state/focus-direction dir)
    (sync-scene!)
    (broadcast-focus-if-changed! prev)))

(defn move-dir! [dir]
  (swap! wm state/swap-direction dir)
  (sync-scene!))

(defn toggle-float! []
  (when-let [id (:focused @wm)]
    (swap! wm state/toggle-float id)
    (sync-scene!)))

(defn toggle-fullscreen! []
  (when-let [id (:focused @wm)]
    (swap! wm state/toggle-fullscreen id)
    (sync-scene!)))

(defn close-focused! []
  (when-let [id (:focused @wm)]
    (core/close! id)))

(defn reconcile-kaj!
  "Declarative Kaj tab-group reconciliation callable directly over segel.sock."
  [spec]
  (let [prev (:focused @wm)]
    (swap! wm state/reconcile-kaj-tabs spec)
    (sync-scene!)
    (broadcast-focus-if-changed! prev)
    :ok))

(defn reconcile-kaj-auto!
  "Single-round-trip atomic Kaj reconciliation: resolves `home` workspace and
  `ours?` focus ownership directly from live segel state inside one transaction,
  eliminating multi-RTT hyprctl queries and TOCTOU races."
  [{:keys [known ours remembered raise? tabs tiled] :as spec}]
  (let [st @wm
        wins-map (:windows st)
        shown (vec (concat tabs tiled))
        known-set (set known)
        pick-home (fn [ids]
                    (let [wss (keep #(get-in wins-map [% :ws]) ids)
                          freqs (frequencies wss)]
                      (when (seq wss)
                        (reduce (fn [best w] (if (> (freqs w) (freqs best)) w best)) wss))))
        ws (or (pick-home (filter known-set shown))
               (when remembered (parse-long (str remembered)))
               (pick-home shown)
               (:active-ws st)
               1)
        f (:focused st)
        ours-set (set ours)
        ours? (boolean (or raise?
                           (contains? ours-set f)
                           (and (nil? f)
                                (some #(= (:active-ws st) (get-in wins-map [% :ws])) ours-set))))
        prev f]
    (swap! wm state/reconcile-kaj-tabs (assoc spec :workspace ws :ours? ours?))
    (sync-scene!)
    (broadcast-focus-if-changed! prev)
    {:ok true :home (str ws)}))

(defn set-layout!
  "Set an explicit declarative layout tree for workspace WS (defaults to active)."
  ([tree] (set-layout! (:active-ws @wm) tree))
  ([ws tree]
   (swap! wm assoc-in [:ws-trees ws] tree)
   (sync-scene!)
   :ok))

;; ---------------------------- notification history ----------------------------
;; Toasts expire; the history keeps the last ones shown, newest first, in
;; notifications.edn beside segel.db, so a restart keeps them. Tern's SPC n
;; reads it over segel ctl. Items: {:id :summary :body :urgency :at :session}:
;; :id is the D-Bus id, which starts again at each segel start, so :session
;; (that start's time) tells a replacement from an old item with the same id.

(def history-limit 100)

;; A delay: segel's namespaces are compiled into its image, so a plain value
;; would be the build's time, the same at every start.
(defonce ^:private session (delay (System/currentTimeMillis)))

(defn remember
  "HISTORY with ITEM in front: one replacing an item of the same id and
  session moves up in its place, and only the newest LIMIT stay."
  [history item limit]
  (vec (take limit (cons item (remove #(= (select-keys % [:id :session]) (select-keys item [:id :session])) history)))))

(defn forget
  "HISTORY without notification ID shown at AT (every one of ID when AT is nil)."
  [history id at]
  (vec (remove #(and (= (:id %) id) (or (nil? at) (= (:at %) at))) history)))

(defn- history-path []
  (str (fs/parent (state-db-path)) "/notifications.edn"))

(defonce ^:private history
  (delay (atom (or (try (let [h (read-string (slurp (history-path)))] (when (vector? h) h))
                        (catch Exception _ nil))
                   []))))

(defn- save-history! [h]
  (try (spit (history-path) (pr-str h)) (catch Exception _ nil))
  h)

(defn notification-history
  "The notifications shown, newest first, up to history-limit."
  []
  @@history)

(defn forget-notification!
  "Drops notification ID shown at AT from the history, and ID from the screen."
  [id & [at]]
  (save-history! (swap! @history forget id at))
  (swap! ui-state update :notifications #(vec (remove (fn [n] (= (:id n) id)) %)))
  (sync-scene!)
  :ok)

(defn clear-notification-history!
  "Empties the history and the toasts on screen."
  []
  (save-history! (reset! @history []))
  (swap! ui-state assoc :notifications [])
  (sync-scene!)
  :ok)

;; Local notification IDs stay in 5000..9999 so (+ 20000 nid) stays inside
;; the 20000..29999 notification click-id band and never collides with D-Bus IDs
;; (1..4999) or launcher/winhint/HUD click-id ranges (>= 30000).
(defonce ^:private local-notif-id (atom 4999))

(defn- next-local-notif-id []
  (swap! local-notif-id #(let [n (inc %)] (if (>= n 10000) 5000 n))))

(defn notify! [summary body & {:keys [id urgency timeout-ms] :or {urgency 1 timeout-ms -1}}]
  (let [nid (or id (next-local-notif-id))
        effective-ms (cond
                       (nil? timeout-ms) 5000
                       (neg? timeout-ms) 5000
                       :else timeout-ms)
        expires-at (when (pos? effective-ms) (+ (System/currentTimeMillis) effective-ms))
        item {:id nid :summary (or summary "") :body (or body "") :urgency urgency :expires-at expires-at}]
    (swap! ui-state update :notifications
           (fn [ns]
             (vec (take 8 (cons item (remove #(= (:id %) nid) ns))))))
    (save-history! (swap! @history remember (-> item (dissoc :expires-at) (assoc :at (System/currentTimeMillis) :session @session)) history-limit))
    (sync-scene!)
    nid))

(defn dismiss-notification! [id]
  (swap! ui-state update :notifications #(vec (remove (fn [n] (= (:id n) id)) %)))
  (sync-scene!))

(defn show-osd! [label percent muted?]
  (swap! ui-state assoc
         :osd {:label label :percent percent :muted? muted?}
         :osd-until (+ (System/currentTimeMillis) 1400))
  (sync-scene!))

;; ---------------------------- overlays (Palette / Hints) ----------------------------

(defn- finish-ipc-reply! [val]
  (let [[old _] (swap-vals! ui-state assoc :ipc-reply nil)]
    (when-let [client-idx (:ipc-reply old)]
      (core/ipc-reply! client-idx (pr-str {:ok true :value val})))))

(defn close-overlays! []
  (finish-ipc-reply! nil)
  (swap! ui-state assoc :launcher nil :winhints nil :leader-panel nil :hud nil)
  (core/set-overlay-grab! false)
  (core/set-leader-active! nil)
  (sync-scene!))

(defn default-palette-entries []
  (concat
   ;; Windows that asked for attention (activation without the person's
   ;; input) come first, marked, so they are one key away.
   (for [w (sort-by (comp not :urgent) (vals (:windows @wm)))]
     {:label (str (when (:urgent w) "● ") (:class w) " — " (:title w))
      :keys (str "ws " (:ws w) (when (:urgent w) " · wants attention"))
      :source "win"
      :on-select #(focus! (:id w))})
   (for [b (:bindings @keyreg)]
     {:label (:label b)
      :keys (:chord b)
      :source "segel"
      :on-select (fn []
                   (when-let [f (get-in @keyreg [:actions (:id b) :on-press])]
                     (f)))})))

(defn open-palette!
  "Open the palette on ITEMS under PROMPT. OPTS: :on-pick gets the picked
  item's :value (else its :on-select runs); :free gives it the typed text
  when nothing matches; :secret draws the typed text as dots, for a password;
  :glass draws the card on the HUD's clearer glass;
  :id names the palette for update-palette!."
  ([] (open-palette! (vec (default-palette-entries)) "Command Palette" nil))
  ([items prompt] (open-palette! items prompt nil))
  ([items prompt opts]
   (finish-ipc-reply! nil)
   (let [items (vec items)]
     (swap! ui-state assoc
            :launcher {:items items
                       :matches (ui/rank-entries items "")
                       :query ""
                       :selected 0
                       :prompt prompt
                       :free (boolean (:free opts))
                       :secret (boolean (:secret opts))
                       :glass (boolean (:glass opts))
                       :id (:id opts)
                       :on-pick (:on-pick opts)}
            :winhints nil :leader-panel nil :hud nil
            :ipc-reply (:ipc-reply opts))
     (core/set-overlay-grab! true)
     (sync-scene!)
     :open)))

(defn update-palette!
  "Give the open palette named ID new ITEMS, for a list that fills in while
  it shows. The typed text stays, and so does the selection, by its item's
  :value. True when that palette was open."
  [id items]
  (if (and id (= id (:id (:launcher @ui-state))))
    (do (swap! ui-state update :launcher ui/refresh-launcher items)
        (sync-scene!)
        true)
    false))

;; ---------------------------- HUD ----------------------------
;; A glanceable panel whose rows a feed process pushes (T462). segel only
;; draws it and runs the feed while it shows: hidden, nothing runs.

(defonce ^:private hud-session
  ;; :gen counts the openings, so a feed from an earlier one stops; :data is
  ;; the last data shown, kept across closes so the next open draws at once.
  (atom {:gen 0 :open? false :opts nil :data nil}))

(defn- merge-hud-data
  "OLD with NEW over it, a section replacing the one with its :id in place
  (or added at the end), so a feed may push some sections at a time."
  [old new]
  (let [secs (reduce (fn [acc s]
                       (if-let [i (first (keep-indexed (fn [i o] (when (= (:id o) (:id s)) i)) acc))]
                         (assoc acc i s)
                         (conj acc s)))
                     (vec (:sections old)) (:sections new))]
    (assoc (merge old (dissoc new :sections)) :sections secs)))

(defn hud-open?
  "Whether the HUD shows: opened and not since closed, by its keys or by any
  close of the overlays (another overlay opening, a config error)."
  []
  (boolean (and (:open? @hud-session) (:hud @ui-state))))

(defn hud-update!
  "Show DATA ({:title :note :sections [{:id :title :rows [...]}] :keys
  [[key label]]}, merged over what shows) when the HUD from opening GEN is
  still open. True while it is, so the feed keeps going; false otherwise, its
  cue to exit."
  [gen data]
  (let [{g :gen} @hud-session]
    (if (and (hud-open?) (= g gen))
      (let [d (merge-hud-data (:data @hud-session) data)]
        (swap! hud-session assoc :data d)
        (swap! ui-state assoc :hud d)
        (sync-scene!)
        true)
      false)))

(defn close-hud! []
  (let [[old _] (swap-vals! hud-session assoc :open? false)]
    (when (:open? old) (close-overlays!))))

(defn open-hud!
  "Open the HUD: OPTS {:title :feed argv :chord :on-key}. It draws the last
  data at once and starts the feed with --gen N appended; the feed pushes
  with hud-update! until that answers false. OPTS' :chord (the chord bound to
  it) or Esc closes it, any other key goes to :on-key."
  [opts]
  (close-overlays!)
  (let [{:keys [gen]} (swap! hud-session (fn [s] (assoc s :gen (inc (:gen s)) :open? true :opts opts)))
        data (merge {:title (or (:title opts) "HUD") :sections []}
                    (:data @hud-session)
                    (when-not (:data @hud-session) {:note "gathering…"}))]
    (swap! ui-state assoc :hud data :launcher nil :winhints nil :leader-panel nil)
    (core/set-overlay-grab! true)
    (sync-scene!)
    (when-let [feed (seq (:feed opts))]
      (apply defaults/spawn! (concat feed ["--gen" (str gen)])))
    gen))

(defn toggle-hud!
  "Open the HUD with OPTS, or close it when it shows."
  [opts]
  (if (hud-open?) (close-hud!) (open-hud! opts)))

(defn- chord-of? [chord {:keys [keycode ctrl? shift? alt? super?]}]
  (when chord
    (let [{:keys [mods] kc :keycode} (try (keys/parse-chord chord) (catch Exception _ nil))]
      (and kc (= kc keycode)
           (= mods (cond-> 0 shift? (bit-or 1) ctrl? (bit-or 2) alt? (bit-or 4) super? (bit-or 8)))))))

(defn- handle-hud-key! [{:keys [key char] :as k}]
  (let [{:keys [chord on-key]} (:opts @hud-session)]
    (cond
      (or (= key "escape") (chord-of? chord k)) (close-hud!)
      (and on-key (or char key)) (on-key (str/lower-case (or char key))))))

(defn open-clipboard! []
  (let [entries (mapv (fn [e]
                        (assoc e :on-select #(defaults/spawn! "wl-copy" (:value e))))
                      (clip/search ""))]
    (open-palette! entries "Clipboard (FTS5)")))

(def ^:private hint-chars ["a" "s" "d" "f" "g" "h" "j" "k" "l" "q" "w" "e" "r" "u" "i" "o" "p"])

(defn open-winhints!
  ([]
   (let [solved (state/solve-active @wm)
         targets (vec (map-indexed
                       (fn [i r]
                         (assoc r :label (nth hint-chars (mod i (count hint-chars)))))
                       (:windows solved)))]
     (when (seq targets)
       (open-winhints! targets nil))))
  ([targets opts]
   (finish-ipc-reply! nil)
   (let [targets (vec targets)]
     (if (seq targets)
       (do (swap! ui-state assoc
                  :winhints {:targets targets
                             :typed ""
                             :style (:style opts)
                             :on-pick (:on-pick opts)}
                  :launcher nil :leader-panel nil :hud nil
                  :ipc-reply (:ipc-reply opts))
           (core/set-overlay-grab! true)
           (sync-scene!)
           :open)
       (when-let [client-idx (:ipc-reply opts)]
         (core/ipc-reply! client-idx (pr-str {:ok true :value nil})))))))

(defn- handle-launcher-key! [{:keys [key char ctrl? shift?]}]
  (let [{:keys [items query matches selected free on-pick]} (:launcher @ui-state)]
    (cond
      (= key "escape") (close-overlays!)
      (= key "enter")
      (let [choice (get matches selected)]
        (if on-pick
          (let [val (if choice (:value choice) (when free query))]
            (on-pick val)
            (close-overlays!))
          (do (close-overlays!)
              (when-let [f (:on-select choice)] (f)))))
      (or (= key "down") (and (= key "tab") (not shift?)) (and ctrl? (#{"n" "j"} key)))
      (when (pos? (count matches))
        (swap! ui-state update-in [:launcher :selected] #(mod (inc %) (count matches)))
        (sync-scene!))
      (or (= key "up") (and (= key "tab") shift?) (and ctrl? (#{"p" "k"} key)))
      (when (pos? (count matches))
        (swap! ui-state update-in [:launcher :selected] #(mod (dec %) (count matches)))
        (sync-scene!))
      (= key "backspace")
      (let [q' (if (pos? (count query)) (subs query 0 (dec (count query))) "")]
        (swap! ui-state assoc-in [:launcher :query] q')
        (swap! ui-state assoc-in [:launcher :matches] (ui/rank-entries items q'))
        (swap! ui-state assoc-in [:launcher :selected] 0)
        (sync-scene!))
      (and char (not ctrl?))
      (let [q' (str query char)]
        (swap! ui-state assoc-in [:launcher :query] q')
        (swap! ui-state assoc-in [:launcher :matches] (ui/rank-entries items q'))
        (swap! ui-state assoc-in [:launcher :selected] 0)
        (sync-scene!)))))

(defn- handle-winhints-key! [{:keys [key char]}]
  (let [{:keys [targets typed on-pick]} (:winhints @ui-state)]
    (cond
      (= key "escape") (close-overlays!)
      (= key "backspace")
      (do (swap! ui-state update-in [:winhints :typed] #(if (pos? (count %)) (subs % 0 (dec (count %))) ""))
          (sync-scene!))
      char
      (let [t' (str typed (str/lower-case char))
            hits (filter #(str/starts-with? (:label %) t') targets)]
        (cond
          (empty? hits) (close-overlays!)
          (= 1 (count hits))
          (let [target (first hits)]
            (if on-pick
              (do (on-pick target)
                  (close-overlays!))
              (do (close-overlays!)
                  (focus! (:id target)))))
          :else
          (do (swap! ui-state assoc-in [:winhints :typed] t')
              (sync-scene!)))))))

(defn- handle-ui-click! [click-id]
  (cond
    ;; Tab bar click: 10000 + win_id
    (and (>= click-id 10000) (< click-id 20000))
    (focus-tab-pane! (- click-id 10000))
    ;; Notification dismiss: 20000 + notif_id
    (and (>= click-id 20000) (< click-id 30000))
    (dismiss-notification! (- click-id 20000))
    ;; Launcher row click: 30000 + index
    (and (>= click-id 30000) (< click-id 40000))
    (let [{:keys [matches on-pick]} (:launcher @ui-state)
          choice (get matches (- click-id 30000))]
      (if on-pick
        (do (on-pick (:value choice))
            (close-overlays!))
        (do (close-overlays!)
            (when-let [f (:on-select choice)] (f)))))
    ;; Win-hint click by window id: 40000 + win_id
    (and (>= click-id 40000) (< click-id 50000))
    (do (close-overlays!)
        (focus! (- click-id 40000)))
    ;; HUD key chip: 60000 + index, as if its key were pressed
    (>= click-id 60000)
    (let [[k] (get (:keys (:hud @ui-state)) (- click-id 60000))
          k (some-> k str str/lower-case)
          {:keys [on-key]} (:opts @hud-session)]
      (cond (#{"esc" "escape"} k) (close-hud!)
            (and k on-key) (on-key k)))
    ;; Token/index hint click: 50000 + filtered index
    (>= click-id 50000)
    (let [{:keys [targets typed on-pick]} (:winhints @ui-state)
          vis (vec (filter (fn [{:keys [label x]}] (and x (str/starts-with? label typed))) targets))
          target (get vis (- click-id 50000))]
      (if (and target on-pick)
        (do (on-pick target)
            (close-overlays!))
        (do (close-overlays!)
            (when-let [id (:id target)] (focus! id)))))))

;; ---------------------------- config loading & hot reload ----------------------------

(defn reload-config!
  "Load defaults + optional ~/.config/segel/init.clj inside an error boundary.
  If user config throws, retains the last valid keymap/state and displays an error banner."
  []
  (let [prev-reg @keyreg]
    (try
      (let [reg (defaults/install-defaults!
                 (keys/make-registry)
                 {:focus-dir! focus-dir!
                  :move-dir! move-dir!
                  :switch-ws! switch-workspace!
                  :move-ws! move-to-workspace!
                  :close-focused! close-focused!
                  :toggle-float! toggle-float!
                  :toggle-fullscreen! toggle-fullscreen!
                  :open-palette! open-palette!
                  :open-clipboard! open-clipboard!
                  :open-winhints! open-winhints!
                  :show-osd! show-osd!})]
        (reset! keyreg reg)
        (let [cfg (config-path)]
          (when (fs/exists? cfg)
            (reset! last-config-mtime (fs/last-modified-time cfg))
            (load-file cfg)))
        (keys/sync-to-zig! @keyreg)
        (swap! ui-state assoc :error-msg nil)
        (sync-scene!)
        :ok)
      (catch Exception e
        (reset! keyreg prev-reg)
        (keys/sync-to-zig! prev-reg)
        (swap! ui-state assoc :error-msg (or (ex-message e) (str e)))
        (sync-scene!)
        :error))))

;; ---------------------------- live reload & restart ----------------------------
;; segel reload loads segel's own namespaces into this runtime (Clojure
;; changes, live); segel restart ends segel so segel-session starts the
;; newest one (Zig changes; the login stays). docs/upgrade.html.

(defn reload-ns!
  "Loads SRC, the source of segel namespace NS, over the running one; defonce
  state stays. :ok, or {:error msg}."
  [ns-name src]
  (try
    (load-string src)
    :ok
    (catch Exception e
      {:error (str ns-name ": " (or (ex-message e) (str e)))})))

;; Which build this segel runs: {:core id :clj id}, set at start from the
;; binary (segel --build-info) and :clj again by each segel reload.
(defonce build (atom {}))

(defn build-info [] @build)

(defn after-reload!
  "After segel reload: init.clj again (over the new defaults), and the whole
  scene redrawn by the new code. CLJ is the id of the sources it loaded."
  ([] (after-reload! nil))
  ([clj]
   (when clj (swap! build assoc :clj clj))
   (let [r (reload-config!)]
     (resync!)
     r)))

(defn hotswap-load!
  "Live-swaps a pre-flighted Malm .so into native HotSlot SLOT at the next frame boundary."
  [slot so-path]
  (let [seq-n (core/hotswap-load! slot so-path)]
    (when (:needs-reapply (core/hotswap-status slot))
      (resync!))
    {:ok true :slot slot :seq seq-n}))

(defn hotswap-schema
  "Returns the expected 64-bit hex schema_hash for native HotSlot SLOT."
  [slot]
  (core/hotswap-schema slot))

(defn hotswap-status
  "Returns live telemetry for native HotSlot SLOT."
  [slot]
  (core/hotswap-status slot))

(defonce restart-requested (atom false))

;; ---------------------------- restore after a restart ----------------------------
;; segel keeps restore.edn beside segel.db: where every window is (state/snapshot),
;; written when that changes, so a crash leaves it too. A segel that
;; segel-session started again (SEGEL_RESTARTED) reads it: windows whose
;; programs come back (Kaj panes via mux-terminal, Chrome via relaunch-on-restart!)
;; go back to their workspaces, as long as they map within restore-ms.

(def restore-ms 120000)

(defn- restore-path []
  (str (fs/parent (state-db-path)) "/restore.edn"))

(defonce ^:private saved-snapshot (atom nil))

(defn save-snapshot!
  "Writes restore.edn and emits a virke.facts Desktop Time Machine keyframe when windows moved."
  []
  ;; Windows still expected back stay in it, so a restart or crash before
  ;; they return keeps them.
  (let [s (update (state/snapshot @wm) :windows into (:restore @wm))]
    (when (not= s @saved-snapshot)
      (reset! saved-snapshot s)
      (sfacts/emit-state-checkpoint! @wm)
      (try (spit (restore-path) (pr-str s))
           (catch Exception _ nil)))))

;; Window class -> argv that brings that program's windows back after a
;; restart, for programs nothing else restarts. init.clj sets it.
(defonce relaunch (atom {}))

(defn relaunch-on-restart!
  "After a restart, start ARGV once for each CLASS -> ARGV of M that had a
  window, e.g. {\"google-chrome\" [\"chrome\" \"--restore-last-session\"]}."
  [m]
  (reset! relaunch m)
  :ok)

(defn restore-session!
  "In a restarted segel: reads the latest virke.facts keyframe (unless
  VIRKE_FACTS_RESTORE=0, falling back to restore.edn), pre-populates :restore
  rules so every relaunched window draws its first frame at its final rect,
  switches to the active workspace, and relaunches registered programs."
  []
  (let [now (System/currentTimeMillis)
        use-facts? (not= "0" (System/getenv "VIRKE_FACTS_RESTORE"))
        s (or (when use-facts? (sfacts/latest-checkpoint))
              (try (read-string (slurp (restore-path))) (catch Exception _ nil)))]
    (when (map? s)
      (swap! wm assoc :restore (vec (:windows s)) :restore-until (+ now restore-ms))
      (when-let [ws (:active-ws s)] (switch-workspace! ws))
      (vec (for [cls (distinct (map :class (:windows s)))
                 :let [argv (get @relaunch cls)]
                 :when (seq argv)]
             (do (apply defaults/spawn! argv) cls))))))

(defn scrub-to!
  "Desktop Time Machine live scrub: applies historical checkpoint at T-NS
  via declarative layout diff (100% reversible via scrub-undo!)."
  [t-ns]
  (if-let [ckpt (sfacts/latest-checkpoint t-ns)]
    (do
      (sfacts/push-undo-checkpoint! @wm)
      (swap! wm sfacts/apply-checkpoint-diff ckpt)
      (when-let [ws (:active-ws ckpt)] (switch-workspace! ws))
      {:scrubbed true :as-of t-ns :active-ws (:active-ws ckpt) :windows (count (:windows ckpt))})
    {:scrubbed false :reason :no-checkpoint}))

(defn scrub-undo!
  "Reverts the last Desktop Time Machine scrub back to the pre-scrub state."
  []
  (if-let [prev (sfacts/pop-undo-checkpoint!)]
    (do
      (swap! wm sfacts/apply-checkpoint-diff prev)
      (when-let [ws (:active-ws prev)] (switch-workspace! ws))
      {:undone true :active-ws (:active-ws prev)})
    {:undone false :reason :empty-undo-stack}))

(defn open-scrub-palette!
  "Opens a glass timeline picker overlay of recent virke.facts keyframes."
  []
  (let [kfs (sfacts/list-keyframes 40)
        items (mapv (fn [{:keys [t active-ws window-count]}]
                      {:label (str "ws " active-ws " · " window-count " windows · " (java.time.Instant/ofEpochMilli (quot t 1000000)))
                       :value t
                       :source :time-machine})
                    kfs)]
    (if (empty? items)
      {:open false :reason :no-keyframes}
      (do
        (open-palette! items "Time Machine Scrub..."
                       {:on-pick (fn [t-ns] (when t-ns (scrub-to! t-ns)))})
        {:open true :count (count items)}))))

(defn- expire-restore! []
  (when (some-> (:restore-until @wm) (< (System/currentTimeMillis)))
    (swap! wm dissoc :restore :restore-until)))

(defn restart!
  "Ends segel so its login session starts it again (segel-session): a new
  segel binary takes over, and windows close but you stay logged in; the
  restarted segel puts them back as their programs return (restore-session!)."
  []
  (sfacts/emit-state-checkpoint! @wm :durable? true)
  (save-snapshot!)
  (reset! restart-requested true)
  (core/quit!)
  :restarting)

(defn- maybe-hot-reload! []
  (let [cfg (config-path)]
    (when (fs/exists? cfg)
      (let [mt (fs/last-modified-time cfg)]
        (when (and @last-config-mtime (not= mt @last-config-mtime))
          (reload-config!))))))

;; ---------------------------- event dispatch ----------------------------

(defn- eval-ipc-expr [expr-str]
  (try
    (let [form (read-string expr-str)]
      (cond
        ;; Fast shorthand for hyprctl compat shim: [:hyprctl "clients"]
        (and (vector? form) (= :hyprctl (first form)))
        (compat/hyprctl-json @wm (core/output-size) (second form))

        ;; Desktop Time Machine IPC shorthands
        (= form [:state])
        (pr-str (sfacts/checkpoint-of @wm))

        (and (vector? form) (= :restore-checkpoint (first form)))
        (do
          (sfacts/push-undo-checkpoint! @wm)
          (swap! wm sfacts/apply-checkpoint-diff (second form))
          (when-let [ws (:active-ws (second form))] (switch-workspace! ws))
          (pr-str {:restored true :active-ws (:active-ws (second form))}))

        (= form [:scrub])
        (pr-str (open-scrub-palette!))

        (and (vector? form) (= :scrub-to (first form)))
        (pr-str (scrub-to! (second form)))

        (= form [:scrub-undo])
        (pr-str (scrub-undo!))

        :else
        (binding [*ns* (find-ns 'segel.main)]
          (pr-str (eval form)))))
    (catch Exception e
      (pr-str {:error (or (ex-message e) (str e))}))))

(defn- handle-ipc-request! [client-idx req]
  (let [req-name (or (:name req) (:op req))
        args (or (:args req) req)]
    (case req-name
      :palette
      (let [{:keys [prompt free secret glass id source entries]} args
            items (mapv (fn [e]
                          (if (vector? e)
                            {:label (first e) :value (first e) :keys (second e) :source source}
                            (cond-> e
                              (and source (nil? (:source e))) (assoc :source source))))
                        (or entries []))]
        (open-palette! items (or prompt "Search...")
                       {:free (boolean free)
                        :secret secret
                        :glass glass
                        :id id
                        :ipc-reply client-idx
                        :on-pick #(finish-ipc-reply! %)}))

      :window-hints
      (let [{:keys [targets style]} args]
        (open-winhints! (or targets [])
                        {:style style
                         :ipc-reply client-idx
                         :on-pick #(finish-ipc-reply! (:label %))}))

      (core/ipc-reply! client-idx (pr-str {:ok false :error (str "unknown request: " req-name)})))))

(defn- handle-ipc-eval! [client-idx expr-str]
  (let [form (try (read-string expr-str) (catch Exception e ::parse-error))]
    (cond
      (= form ::parse-error)
      (core/ipc-reply! client-idx (eval-ipc-expr expr-str))

      (and (vector? form) (= :request (first form)) (map? (second form)))
      (handle-ipc-request! client-idx (second form))

      (and (map? form) (= :request (:op form)))
      (handle-ipc-request! client-idx form)

      :else
      (core/ipc-reply! client-idx (eval-ipc-expr expr-str)))))

(defn handle-event! [{:keys [kind id a b text extra]}]
  (try
    (case kind
      :window-new
      (let [r (state/predict-window @wm {:id id :class text :title extra :dialog (= 1 a) :tag (get-in @wm [:pending-tags id] "")})]
        (core/initial-configure! id (long (:w r 0)) (long (:h r 0))
                                 (boolean (and r (not (:floating r))))
                                 (boolean (:fullscreen r))))

      (:output-change :lid-toggle)
      (let [[w h] (core/output-size)
            reserved (vec (core/layer-reserved))]
        ;; The layout follows the primary output: the panel, or the monitor
        ;; when the lid is closed, less what layer surfaces' exclusive zones
        ;; (a bar) keep.
        (when (not= [w h] (:output @wm))
          (swap! wm assoc :output [w h]))
        (when (not= reserved (get-in @wm [:opts :reserved] [0 0 0 0]))
          (swap! wm assoc-in [:opts :reserved] reserved))
        (resync!))

      :window-map
      (let [prev (:focused @wm)]
        (swap! wm state/map-window (cond-> {:id id :class text :title extra :at (System/currentTimeMillis)}
                                     (and (pos? a) (pos? b)) (assoc :dialog true :w a :h b)))
        (sync-scene!)
        ;; A stashed window maps for the world when unstash! shows it.
        (when-let [{:keys [tag]} (get-in @wm [:windows id])]
          (core/ipc-broadcast! (str (pr-str {:event :window-map :id id :class text :title extra :tag tag}) "\n")))
        (broadcast-focus-if-changed! prev))

      (:window-unmap :window-destroy)
      (let [prev (:focused @wm)]
        (swap! wm state/unmap-window id)
        (sync-scene!)
        (core/ipc-broadcast! (str (pr-str {:event kind :id id}) "\n"))
        (broadcast-focus-if-changed! prev))

      :window-size
      (do (swap! wm state/update-size id a b)
          (sync-scene!))

      :window-title
      (do (swap! wm state/update-title id text)
          ;; When reconcile-kaj! owns this window's tab label, skip redundant
          ;; UI rebuilds caused by async OSC-2 title updates.
          (when-not (some #(contains? % id) (vals (:ws-tab-labels @wm)))
            (sync-scene!)))

      :window-class
      (do (swap! wm state/update-class id text)
          (sync-scene!))

      :window-tag
      (do (swap! wm state/update-tag id text)
          (core/ipc-broadcast! (str (pr-str {:event :window-tag :id id :tag text}) "\n")))

      :window-urgent
      ;; Activation the person caused (a link clicked in a terminal brings
      ;; Chrome forward) focuses the window, on its workspace; any other
      ;; request only marks it urgent, so nothing steals focus (the focused
      ;; window has nothing to be urgent about).
      (cond (= 1 a) (focus! id)
            (= id (:focused @wm)) nil
            :else (do (swap! wm state/mark-urgent id true)
                      (sync-scene!)))

      :window-fullscreen-req
      (do (swap! wm state/set-fullscreen id (= 1 a))
          (sync-scene!))

      :window-focus
      (focus! id)

      :bind-fire
      (when-let [{:keys [on-press chord label]} (get-in @keyreg [:actions id])]
        (clip/log-key! :action chord label)
        (when on-press (on-press)))

      :hold-start
      (when-let [{:keys [on-press chord label]} (get-in @keyreg [:actions id])]
        (clip/log-key! :hold-start chord label)
        (when on-press
          (let [v (on-press)]
            (swap! keyreg assoc-in [:hold-values id] v))))

      :hold-end
      (when-let [{:keys [on-release]} (get-in @keyreg [:actions id])]
        (let [v (get-in @keyreg [:hold-values id])]
          (swap! keyreg update :hold-values dissoc id)
          (when on-release (on-release v))))

      :leader-enter
      (when-let [node (get-in @keyreg [:leader-nodes id])]
        (swap! ui-state assoc :leader-panel {:title (:title node) :rows (:rows node)})
        (sync-scene!))

      :leader-fire
      (do (swap! ui-state assoc :leader-panel nil)
          (sync-scene!)
          (when-let [{:keys [on-press chord label]} (get-in @keyreg [:actions id])]
            (clip/log-key! :leader chord label)
            (when on-press (on-press))))

      :leader-cancel
      (do (swap! ui-state assoc :leader-panel nil)
          (sync-scene!))

      :overlay-key
      (let [k (keys/decode-overlay-key a b)]
        (when (:pressed? k)
          (cond
            (:launcher @ui-state) (handle-launcher-key! k)
            (:winhints @ui-state) (handle-winhints-key! k)
            (:hud @ui-state) (handle-hud-key! k))))

      :ui-click
      (handle-ui-click! id)

      :notification
      (let [timeout-ms (if (>= b 0x80000000) (- b 0x100000000) b)]
        (notify! text extra :id (when (pos? id) id) :urgency a :timeout-ms timeout-ms))

      :notification-close
      (dismiss-notification! id)

      :ipc-eval
      (handle-ipc-eval! id text)

      :emergency-reload
      (reload-config!)

      nil)
    (catch Exception e
      (swap! ui-state assoc :error-msg (or (ex-message e) (str e)))
      (sync-scene!))))

(defn init-runtime!
  "Initialize output size, SQLite DB, wallpaper, and default/user config."
  []
  (let [[vw vh _] (core/output-size)]
    (reset! wm (state/initial-state [vw vh])))
  (clip/init! (state-db-path))
  ;; Load existing Dusk wallpaper if present on this machine.
  (let [wp (str (System/getenv "HOME") "/.config/dusk/wallpaper.jpg")]
    (when (fs/exists? wp)
      (core/load-wallpaper! wp)))
  (reload-config!)
  ;; segel-session started this segel again: say why.
  (when (System/getenv "SEGEL_RESTARTED") (restore-session!))
  (case (System/getenv "SEGEL_RESTARTED")
    "upgrade" (notify! "segel restarted" "A new segel build took over; you are still logged in." :timeout-ms 5000)
    "crash" (notify! "segel restarted after a crash" "You are still logged in. The log is in ~/.local/state/segel/session.log." :urgency 2 :timeout-ms 15000)
    nil))

(defn main []
  (init-runtime!)
  (loop [tick 0]
    (when (core/running?)
      (let [events (core/step! 16)]
        (doseq [ev events]
          (handle-event! ev))
        ;; Expire OSD popup & timed notifications cleanly
        (let [now (System/currentTimeMillis)
              {:keys [osd osd-until notifications]} @ui-state
              osd-expired? (and osd (>= now osd-until))
              notif-expired? (some #(and (:expires-at %) (>= now (:expires-at %))) notifications)]
          (release-dropdown!)
          (when (or osd-expired? notif-expired?)
            (swap! ui-state
                   (fn [u]
                     (cond-> u
                       osd-expired? (assoc :osd nil)
                       notif-expired? (update :notifications
                                              #(vec (remove (fn [n] (and (:expires-at n) (>= now (:expires-at n)))) %))))))
            (sync-scene!)))
        ;; Poll config hot-reload every ~0.5 s (30 ticks)
        (when (zero? (mod tick 30))
          (maybe-hot-reload!)
          (save-snapshot!)
          (expire-restore!)
          (release-awaiting!))
        (recur (inc tick))))))
