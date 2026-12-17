;; Generative properties of wl_surface.enter and leave (T399), on a live
;; headless segel with real Wayland clients (test/presence_client.c: a
;; toplevel with a 50x50 subsurface at 10,10, logging every enter and leave).
;;
;; Each case is a random list of up to 12 steps: open a client (at most 3),
;; close one, switch workspace, move a window to a workspace, plug in an
;; output of random size, unplug the last one, open or shut the lid. After
;; every step, for every client and both its surfaces:
;;
;;   geometry   the outputs it has entered (enter minus leave, minus outputs
;;              whose global went away) are exactly the enabled outputs whose
;;              logical box its box overlaps while segel shows its window, and
;;              none while the window is hidden
;;   stream     it never gets enter for an output it is on, nor leave for one
;;              it is not on
;;
;;   segel --headless-eval '(load-file "test/presence_props.clj")'
;;
;; PRESENCE_CLIENT (default build/presence_client), PROPS_N (default 25) cases,
;; PROPS_SEED (default 399). Exits 1 on a failure, after shrinking it.
(ns presence-props
  (:require [babashka.process :as p]
            [clojure.string :as str]
            [clojure.test.check :as tc]
            [clojure.test.check.generators :as gen]
            [clojure.test.check.properties :as prop]
            [segel.core :as core]
            [segel.default :as defaults]
            [segel.main :as vm]))

(def client-bin (or (System/getenv "PRESENCE_CLIENT") "build/presence_client"))
(def n-tests (parse-long (or (System/getenv "PROPS_N") "25")))
(def seed (parse-long (or (System/getenv "PROPS_SEED") "399")))

(alter-var-root #'defaults/spawn! (constantly (fn [& _] nil)))

(def env {"WAYLAND_DISPLAY" (core/socket-name) "SEGEL_SOCKET" (core/ipc-path)})
(def clients (atom []))

(defn drain! []
  (doseq [{:keys [rdr lines]} @clients]
    (while (.ready rdr)
      (swap! lines conj (.readLine rdr)))))

(defn step! []
  (doseq [ev (core/step! 2)] (vm/handle-event! ev))
  (drain!))

(defn pump! [ms]
  (let [d (+ (System/currentTimeMillis) ms)]
    (loop [] (step!) (when (< (System/currentTimeMillis) d) (recur)))))

(def counter (atom 0))

(defn win-id* [title]
  (some #(when (= title (:title %)) (:id %)) (vm/windows)))

(defn close! [c]
  (try ((:send! c) "quit") (catch Exception _ nil))
  (p/destroy (:proc c))
  (swap! clients (fn [cs] (vec (remove #(= (:title c) (:title %)) cs)))))

(defn spawn! []
  (let [title (str "presence-" (swap! counter inc))
        proc (p/process [client-bin title] {:extra-env env :err :inherit})
        w (java.io.BufferedWriter. (java.io.OutputStreamWriter. (:in proc)))
        c {:proc proc :title title :lines (atom [])
           :rdr (java.io.BufferedReader. (java.io.InputStreamReader. (:out proc)))
           :send! (fn [s] (.write w (str s "\n")) (.flush w))}]
    (swap! clients conj c)
    (let [d (+ (System/currentTimeMillis) 5000)]
      (loop [] (step!)
        (when (and (not (and (some #{"ready"} @(:lines c)) (win-id* title))) (< (System/currentTimeMillis) d)) (recur))))
    (when-not (and (some #{"ready"} @(:lines c)) (win-id* title))
      (close! c)
      (throw (ex-info (str "presence client " title " timed out before ready") {:title title :lines @(:lines c)})))
    c))

(defn win-id [c]
  (some #(when (= (:title c) (:title %)) (:id %)) (vm/windows)))

;; ------------------------------------------------------------------ the model

(defn overlaps? [[ax ay aw ah] [bx by bw bh]]
  (and (pos? aw) (pos? ah) (pos? bw) (pos? bh)
       (< ax (+ bx bw)) (< bx (+ ax aw)) (< ay (+ by bh)) (< by (+ ay ah))))

(defn output-boxes
  "Enabled outputs' logical boxes: segel puts each at 0,0."
  []
  (into {} (for [{:keys [name enabled w h scale]} (core/outputs) :when enabled]
             [name [0 0 (Math/round (/ (double w) scale)) (Math/round (/ (double h) scale))]])))

(defn expected
  "{surface #{output names}} for client C from segel's own state."
  [c]
  (let [id (win-id c)
        pw (some #(when (= id (:id %)) %) (core/scene-windows))
        outs (output-boxes)
        on (fn [box] (set (for [[n ob] outs :when (and pw (overlaps? box ob))] n)))]
    (if pw
      {"main" (on [(:x pw) (:y pw) (:w pw) (:h pw)])
       "sub" (on [(+ (:x pw) 10) (+ (:y pw) 10) 50 50])}
      {"main" #{} "sub" #{}})))

(defn observed
  "Replay C's log: {:entered {surface #{names}} :bad [stream violations]}."
  [c]
  (reduce (fn [{:keys [ids] :as st} line]
            (let [[k a b] (str/split line #" ")]
              (case k
                "output" (assoc-in st [:ids a] b)
                "gone" (update st :entered #(into {} (for [[k s] %] [k (disj s (ids a))])))
                "enter" (if (contains? (get-in st [:entered a]) b)
                          (update st :bad conj line)
                          (update-in st [:entered a] conj b))
                "leave" (if (contains? (get-in st [:entered a]) b)
                          (update-in st [:entered a] disj b)
                          (update st :bad conj line))
                st)))
          {:ids {} :entered {"main" #{} "sub" #{}} :bad []}
          @(:lines c)))

(defn mismatches []
  (vec (for [c @clients
             :let [o (observed c) e (expected c)]
             :when (or (not= e (:entered o)) (seq (:bad o)))]
         {:client (:title c) :expected e :entered (:entered o) :bad (:bad o)})))

(defn settle!
  "Pump until every client agrees with the model (or 1.5 s pass)."
  []
  (pump! 60)
  (let [d (+ (System/currentTimeMillis) 1500)]
    (loop []
      (step!)
      (let [m (mismatches)]
        (if (and (seq m) (< (System/currentTimeMillis) d)) (recur) m)))))

;; ------------------------------------------------------------------ steps

(def reach (atom {:spawns 0 :closes 0 :ws 0 :moves 0 :adds 0
                  :removes 0 :non-last-removes 0 :max-outputs-4 0 :lids 0}))

(def gen-step
  (gen/frequency
   [[4 (gen/return [:spawn])]
    [2 (gen/fmap (fn [i] [:close i]) (gen/choose 0 2))]
    [3 (gen/fmap (fn [ws] [:ws ws]) (gen/choose 1 3))]
    [3 (gen/fmap (fn [[i ws]] [:move i ws]) (gen/tuple (gen/choose 0 2) (gen/choose 1 3)))]
    [5 (gen/fmap (fn [[w h]] [:add w h]) (gen/tuple (gen/choose 640 3840) (gen/choose 480 2160)))]
    [3 (gen/fmap (fn [pick] [:remove pick]) (gen/choose 0 2))]
    [1 (gen/fmap (fn [b] [:lid b]) gen/boolean)]]))

(def gen-case (gen/vector gen-step 3 18))

(defn run-step! [[k a b]]
  (case k
    :spawn (when (< (count @clients) 3) (swap! reach update :spawns inc) (spawn!))
    :close (when-let [c (get @clients a)] (swap! reach update :closes inc) (close! c))
    :ws (do (swap! reach update :ws inc) (vm/switch-workspace! a))
    :move (when-let [id (some-> (get @clients a) win-id)] (swap! reach update :moves inc) (vm/move-window-to-workspace! id b))
    :add (let [n (count (core/outputs))]
           (when (< n 4)
             (swap! reach update :adds inc)
             (core/add-headless-output! a b)
             (when (= (inc n) 4) (swap! reach update :max-outputs-4 inc))))
    :remove (let [n (count (core/outputs))]
              (when (> n 1)
                ;; Keep slot 0 (internal panel) intact; pick any external output 1..(n-1),
                ;; exercising non-last output removal whenever n >= 3!
                (let [idx (+ 1 (mod a (dec n)))]
                  (swap! reach update :removes inc)
                  (when (< idx (dec n)) (swap! reach update :non-last-removes inc))
                  (core/remove-output! idx))))
    :lid (do (swap! reach update :lids inc) (core/set-lid! a))))

(defn reset-world! []
  (doseq [c @clients] (close! c))
  (core/set-lid! false)
  (while (> (count (core/outputs)) 1) (core/remove-output! -1))
  (vm/switch-workspace! 1)
  (pump! 150))

(defn run-case [steps]
  (reset-world!)
  (try
    (loop [[s & more] steps]
      (if-not s
        {:ok true}
        (do (run-step! s)
            (let [m (settle!)]
              (if (seq m) {:ok false :step s :mismatches m} (recur more))))))
    (catch Exception e
      {:ok false :error (ex-message e) :data (ex-data e)})))

(pump! 200)
(println "presence properties: seed" seed "cases" n-tests "outputs" (core/outputs))
(def first-failure (atom nil))
(def result
  (tc/quick-check n-tests
                  (prop/for-all [steps gen-case]
                    (let [r (run-case steps)]
                      (when (and (not (:ok r)) (nil? @first-failure)) (reset! first-failure (assoc r :steps steps)))
                      (:ok r)))
                  :seed seed :max-size 20))
(reset-world!)
(let [r @reach
      reach-ok (and (pos? (:spawns r)) (pos? (:closes r)) (pos? (:ws r))
                    (pos? (:moves r)) (pos? (:adds r)) (pos? (:removes r))
                    (pos? (:non-last-removes r)) (pos? (:max-outputs-4 r)) (pos? (:lids r)))
      ok (and (:pass? result) reach-ok)]
  (if (:pass? result)
    (println "  ok   enter and leave follow geometry and visibility" (str "(" (:num-tests result) " cases)"))
    (do (println "  FAIL enter/leave, first failure:" (pr-str @first-failure))
        (println "       smallest:" (pr-str (get-in result [:shrunk :smallest])))))
  (println "  reach:" r)
  (when-not reach-ok (println "  FAIL reach assertion:" r))
  (println (if ok "presence properties: all pass" "presence properties: FAILED"))
  (when-not ok (System/exit 1)))
