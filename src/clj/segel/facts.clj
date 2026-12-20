(ns segel.facts
  "virke.facts telemetry producer and Desktop Time Machine (live scrub +
   declarative layout diff replay + sub-2s reboot restore) for segel."
  (:require [clojure.string :as str]
            [segel.state :as state]))

(defonce ^:private ring-handle (atom nil))
(defonce ^:private ring-tried? (atom false))
;; Only the login session's segel writes facts. Headless, nested and eval
;; runs are tests, and their layouts would otherwise become the newest
;; :segel/checkpoint on desktop/session main, which a restore replays.
(defonce ^:private live-session? (atom false))

(defn live-session!
  "Marks this segel as the login session, the one whose state facts record."
  []
  (reset! live-session? true))
(defonce ^:private pre-scrub-stack (atom []))

(defn available? []
  (boolean (find-ns 'snabb.facts)))

(defn- producing?
  "True when this process may write facts: the login session, or a test
   that pointed VIRKE_FACTS_RUNTIME_DIR at a factd of its own."
  []
  (and (available?)
       (not= "1" (System/getenv "VIRKE_FACTS_DISABLE"))
       (or @live-session? (some? (System/getenv "VIRKE_FACTS_RUNTIME_DIR")))))

(defn- fvar [sym]
  (when-let [ns-obj (find-ns 'snabb.facts)]
    (ns-resolve ns-obj sym)))

(defn- ensure-ring! []
  (when (producing?)
    (or @ring-handle
        (when-not @ring-tried?
          (reset! ring-tried? true)
          (try
            (let [rh ((fvar 'ring-open) "segel" 2)]
              (reset! ring-handle rh)
              rh)
            (catch Throwable _ nil))))))

(defn stable-slot-id
  "Derives a stable cross-reboot slot key for window W (replacing ephemeral win-id)."
  [w idx]
  (let [tag (not-empty (:tag w))
        cls (or (not-empty (:class w)) "app")]
    (cond
      tag (str "slot:" tag)
      (str/starts-with? cls "kaj") (str "kaj:" (or (not-empty (:title w)) idx))
      (str/includes? cls "chrome") (str "chrome:win-" idx)
      :else (str "app:" cls "#" idx))))

(defn- symbolize-tree
  "Replaces ephemeral Wayland window IDs in a Hiccup layout tree with stable slot keys."
  [tree id->slot]
  (cond
    (number? tree) (get id->slot tree tree)
    (vector? tree) (mapv #(symbolize-tree % id->slot) tree)
    (map? tree) (into {} (map (fn [[k v]] [k (symbolize-tree v id->slot)]) tree))
    :else tree))

(defn checkpoint-of
  "Builds a full Desktop Time Machine keyframe from segel state ST."
  [st]
  (let [ordered-ids (vec (for [ws (sort (keys (:ws-order st)))
                               id (get-in st [:ws-order ws])
                               :when (get-in st [:windows id])]
                           id))
        id->slot (into {} (map-indexed (fn [i id] [id (stable-slot-id (get-in st [:windows id]) i)]) ordered-ids))
        windows (vec (for [id ordered-ids
                           :let [w (get-in st [:windows id])]]
                       (-> (select-keys w [:class :title :ws :floating :tag :fullscreen])
                           (assoc :slot (get id->slot id)))))
        ws-trees (into {} (for [[ws tree] (:ws-trees st) :when tree]
                            [ws (symbolize-tree tree id->slot)]))]
    {:active-ws (:active-ws st)
     :focus-slot (get id->slot (:focus st))
     :ws-trees ws-trees
     :windows windows
     :ts-ms (System/currentTimeMillis)}))

;; :segel/frame-draw-us and :segel/frame-miss? come from the render loop
;; itself (src/hal/frame_facts.zig, pushed by native_adapter.zig).

(defn emit-state-checkpoint!
  "Emit active workspace, focus class, and full stable-slot keyframe to virke.facts."
  [st & {:keys [durable?]}]
  (when (producing?)
    (let [ckpt (checkpoint-of st)
          eid-desk ((fvar 'entity-id) "desktop/session" "main")
          eid-seg ((fvar 'entity-id) "segel/state" "main")
          focus-cls (some-> (:focus st) (->> (get-in st [:windows])) :class)]
      (if durable?
        (try
          ((fvar 'emit-sync!)
           [{:e eid-desk :a :segel/checkpoint :v ckpt :op :keyframe :producer 2}
            {:e eid-seg  :a :segel/active-ws  :v (long (or (:active-ws st) 1)) :op :keyframe :producer 2}])
          (catch Throwable _ nil))
        (when-let [rh (ensure-ring!)]
          (when-let [push! (fvar 'ring-push!)]
            (try
              (push! rh eid-desk :segel/checkpoint ckpt :keyframe)
              (push! rh eid-seg :segel/active-ws (long (or (:active-ws st) 1)) :keyframe)
              (when focus-cls (push! rh eid-seg :segel/focus (str focus-cls)))
              (doseq [[ws tree] (:ws-trees ckpt)]
                (push! rh ((fvar 'entity-id) "segel/ws" (str ws)) :segel/ws-tree tree :keyframe))
              (catch Throwable _ nil))))))))

(defn latest-checkpoint
  "Reads the latest (or as-of T-NS) segel checkpoint directly from mmap'd virke.facts."
  ([] (latest-checkpoint nil))
  ([t-ns]
   (when (available?)
     (try
       (let [h ((fvar 'open))]
         (try
           (let [eid ((fvar 'entity-id) "desktop/session" "main")]
             ((fvar 'as-of) h eid :segel/checkpoint t-ns))
           (finally ((fvar 'close!) h))))
       (catch Throwable _ nil)))))

(defn list-keyframes
  "Returns recent historical Desktop Time Machine keyframes (newest first, up to LIMIT)."
  ([] (list-keyframes 40))
  ([limit]
   (when (available?)
     (try
       (let [h ((fvar 'open))]
         (try
           (let [eid ((fvar 'entity-id) "desktop/session" "main")
                 rows ((fvar 'entity) h eid {:attr :segel/checkpoint})]
             (->> rows
                  (filter #(= :keyframe (:op %)))
                  reverse
                  (take limit)
                  (mapv (fn [{:keys [t tx v]}]
                          {:t t :tx tx :active-ws (:active-ws v)
                           :window-count (count (:windows v))
                           :checkpoint v}))))
           (finally ((fvar 'close!) h))))
       (catch Throwable _ [])))))

(defn apply-checkpoint-diff
  "Pure declarative layout diff: repositions existing live windows in ST to match
   historical CKPT by stable slot / (class, title) with zero process restarts,
   and queues any missing windows into :restore."
  [st ckpt]
  (if-not (map? ckpt)
    st
    (let [live-wins (:windows st)
          ;; Match each checkpoint window slot to an existing live window ID if present.
          [matched unmatched]
          (reduce
           (fn [[acc rem-ckpt] [idx slot-w]]
             (let [match-id
                   (or (when-let [t (not-empty (:tag slot-w))]
                         (some (fn [[id w]] (when (and (not (contains? (:used acc) id)) (= t (:tag w))) id)) live-wins))
                       (some (fn [[id w]]
                               (when (and (not (contains? (:used acc) id))
                                          (= (:class slot-w) (:class w))
                                          (= (:title slot-w) (:title w)))
                                 id))
                             live-wins)
                       (some (fn [[id w]]
                               (when (and (not (contains? (:used acc) id))
                                          (= (:class slot-w) (:class w)))
                                 id))
                             live-wins))]
               (if match-id
                 [(-> acc
                      (update :used conj match-id)
                      (update :moves conj [match-id (:ws slot-w) (boolean (:floating slot-w))]))
                  rem-ckpt]
                 [acc (conj rem-ckpt slot-w)])))
           [{:used #{} :moves []} []]
           (map-indexed vector (:windows ckpt)))
          st2 (reduce (fn [s [id target-ws flt?]]
                        (-> s
                            (state/move-to-workspace id target-ws)
                            (assoc-in [:windows id :floating] flt?)))
                      st
                      (:moves matched))]
      (cond-> st2
        (:active-ws ckpt) (assoc :active-ws (:active-ws ckpt))
        (seq unmatched) (assoc :restore (vec unmatched)
                               :restore-until (+ (System/currentTimeMillis) 120000))))))

(defn push-undo-checkpoint! [st]
  (swap! pre-scrub-stack #(vec (take-last 16 (conj % (checkpoint-of st))))))

(defn pop-undo-checkpoint! []
  (let [cur @pre-scrub-stack]
    (when (seq cur)
      (reset! pre-scrub-stack (pop cur))
      (peek cur))))
