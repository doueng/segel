;; Model-based test of idle notification and inhibition (T399): replays
;; traces of specs/quint/idle.qnt (quint run --mbt --out-itf) against a
;; headless segel with two real clients (test/presence_client.c), windows 1
;; and 2 of the model.
;;
;; Each model tick is TICK ms of real time (IDLE_TICK_MS, default 500). The
;; model's instant actions run at the start of their tick: input is a
;; virtual pointer motion from client 1, inhibit and uninhibit create and
;; destroy client W's zwp_idle_inhibitor_v1, switchWs and moveWin go through
;; segel.main. Client 1 holds the model's three notifications (idle 3 ticks,
;; input-idle 3 ticks, idle 5 ticks). A quarter tick before each tick ends,
;; each notification's last idled or resumed must say what the model's
;; does: the timers due by then have fired and none due later has. And
;; within 150 ms of each instant action (a workspace change shows when its
;; layout flips), segel's inhibited flag (core/idle-state) must be the model's.
;;
;;   segel --headless-eval '(load-file "test/idle_mbt.clj")'
;;
;; IDLE_ITF_DIR holds the traces (*.itf.json); PRESENCE_CLIENT, default
;; build/presence_client. Exits 1 on the first trace that disagrees, printing
;; its actions and where they parted.
(ns idle-mbt
  (:require [babashka.fs :as fs]
            [babashka.process :as p]
            [cheshire.core :as json]
            [clojure.string :as str]
            [segel.core :as core]
            [segel.default :as defaults]
            [segel.main :as vm]))

(def client-bin (or (System/getenv "PRESENCE_CLIENT") "build/presence_client"))
(def itf-dir (or (System/getenv "IDLE_ITF_DIR") "build/idle-itf"))
(def tick-ms (parse-long (or (System/getenv "IDLE_TICK_MS") "500")))

(alter-var-root #'defaults/spawn! (constantly (fn [& _] nil)))
(def env {"WAYLAND_DISPLAY" (core/socket-name) "SEGEL_SOCKET" (core/ipc-path)})
(def clients (atom {}))

(defn drain! []
  (doseq [{:keys [rdr lines]} (vals @clients)]
    (while (.ready rdr) (swap! lines conj (.readLine rdr)))))

(defn step! []
  (doseq [ev (core/step! 2)] (vm/handle-event! ev))
  (drain!))

(defn now-ms [] (System/currentTimeMillis))

(defn pump-until! [t] (loop [] (step!) (when (< (now-ms) t) (recur))))

(defn wait-line! [c line ms]
  (let [d (+ (now-ms) ms)]
    (loop [] (step!)
      (cond (some #{line} @(:lines c)) true
            (< (now-ms) d) (recur)
            :else false))))

(def counter (atom 0))

(defn spawn! [w]
  (let [title (str "idle-mbt-" w "-" (swap! counter inc))
        proc (p/process [client-bin title] {:extra-env env :err :inherit})
        out (java.io.BufferedWriter. (java.io.OutputStreamWriter. (:in proc)))
        c {:proc proc :title title :lines (atom [])
           :rdr (java.io.BufferedReader. (java.io.InputStreamReader. (:out proc)))
           :send! (fn [s] (.write out (str s "\n")) (.flush out))}]
    (swap! clients assoc w c)
    (when-not (wait-line! c "ready" 5000)
      (println "idle mbt: client" w "never drew") (System/exit 1))
    ;; segel.main learns of the window a little after it draws.
    (let [d (+ (now-ms) 3000)]
      (loop [] (step!)
        (when (and (not (some #(= title (:title %)) (vm/windows))) (< (now-ms) d)) (recur))))
    c))

(defn quit-all!
  "Close every client and wait until segel has let their windows go."
  []
  (let [titles (set (map :title (vals @clients)))]
    (doseq [c (vals @clients)] ((:send! c) "quit") (p/destroy (:proc c)))
    (reset! clients {})
    (let [d (+ (now-ms) 3000)]
      (loop [] (step!)
        (when (and (some #(titles (:title %)) (vm/windows)) (< (now-ms) d)) (recur))))))

(defn win-id [w]
  (let [t (:title (@clients w))]
    (some #(when (= t (:title %)) (:id %)) (vm/windows))))

;; ITF values: {"#bigint" "3"}, {"#map" [[k v] ...]}, {"#set" [...]}, records.
(defn itf [v]
  (cond (map? v) (cond (contains? v "#bigint") (parse-long (v "#bigint"))
                       (contains? v "#map") (into {} (for [[k x] (v "#map")] [(itf k) (itf x)]))
                       (contains? v "#set") (set (map itf (v "#set")))
                       (contains? v "#tup") (mapv itf (v "#tup"))
                       (contains? v "tag") (when (= "Some" (v "tag")) (itf (v "value")))
                       :else (into {} (for [[k x] v] [(keyword k) (itf x)])))
        (vector? v) (mapv itf v)
        :else v))

(defn read-trace [f]
  (mapv itf (get (json/parse-string (slurp (str f))) "states")))

(defn observed-idle
  "Client 1's notifications: {k idle?} from its last idled/resumed lines."
  []
  (reduce (fn [m line]
            (if-let [[_ ev k] (re-matches #"(idled|resumed) (\d+)" line)]
              (assoc m (parse-long k) (= ev "idled"))
              m))
          {0 false 1 false 2 false}
          @(:lines (@clients 1))))

(defn model-idle [s] (into {} (for [[k n] (:notes s)] [k (:idle n)])))

(defn sync! [c n]
  ((:send! c) (str "sync " n))
  (wait-line! c (str "synced " n) 2000))

(defn act! [s]
  (let [{:keys [w k]} (:mbt::nondetPicks s)]
    (case (:mbt::actionTaken s)
      "input" ((:send! (@clients 1)) "move")
      "inhibit" ((:send! (@clients w)) "inhibit")
      "uninhibit" ((:send! (@clients w)) "uninhibit")
      "switchWs" (vm/switch-workspace! k)
      "moveWin" (vm/move-window-to-workspace! (win-id w) k)
      nil)))

(defn run-trace [states]
  (quit-all!)
  (vm/switch-workspace! 1)
  (let [c1 (spawn! 1) c2 (spawn! 2)]
    (vm/move-window-to-workspace! (win-id 1) 1)
    (vm/move-window-to-workspace! (win-id 2) 2)
    (vm/switch-workspace! 1)
    (pump-until! (+ (now-ms) 300))
    (sync! c2 0)
    (doseq [[k n] (:notes (first states))]
      ((:send! c1) (str "notify " k " " (* tick-ms (:timeout n)) " " (if (:obeys n) 1 0))))
    (sync! c1 0)
    (let [t0 (now-ms)
          check (fn [s i]
                  ;; A quarter tick before the boundary after model time (:now s).
                  (pump-until! (+ t0 (* tick-ms (inc (:now s))) (- (quot tick-ms 4))))
                  (let [o (observed-idle) m (model-idle s)]
                    (when (not= o m) {:at i :now (:now s) :model m :observed o})))]
      (loop [i 1 prev (first states)]
        (if (>= i (count states))
          (check prev (dec i))
          (let [s (states i)]
            (if (= "tick" (:mbt::actionTaken s))
              (or (check prev (dec i))
                  (do (pump-until! (+ t0 (* tick-ms (:now s))))
                      (recur (inc i) s)))
              (do (act! s)
                  ;; A workspace change shows once its layout flips, within
                  ;; the barrier timeout (80 ms).
                  (let [d (+ (now-ms) 150)
                        st (loop [] (step!)
                             (let [st (core/idle-state)]
                               (if (and (not= (:inhibited st) (:inhibited s)) (< (now-ms) d)) (recur) st)))]
                    (if (not= (:inhibited st) (:inhibited s))
                      {:at i :now (:now s) :model-inhibited (:inhibited s) :segel st}
                      (recur (inc i) s)))))))))))

(defn describe [states]
  (mapv (fn [s] (let [{:keys [w k]} (:mbt::nondetPicks s)]
                  (str (:mbt::actionTaken s) (when w (str " w" w)) (when (#{"switchWs" "moveWin"} (:mbt::actionTaken s)) (str " ws" k)))))
        states))

(def files (sort (map str (fs/glob itf-dir (or (System/getenv "IDLE_ONLY") "*.itf.json")))))
(when (empty? files) (println "idle mbt: no traces in" itf-dir) (System/exit 1))
(println "idle mbt:" (count files) "traces, tick" tick-ms "ms")
;; The traces must reach the states worth testing, or a green run means little.
(let [all-states (mapcat read-trace files)
      seen {:idle (some #(some :idle (vals (:notes %))) all-states)
            :inhibited (some :inhibited all-states)
            :hidden-inhibitor (some #(and (seq (:inhibitors %)) (not (:inhibited %))) all-states)
            :input-idle-while-inhibited (some #(and (:inhibited %) (:idle ((:notes %) 1))) all-states)}]
  (when-not (every? val seen)
    (println "idle mbt: the traces miss" (pr-str (keep #(when-not (val %) (key %)) seen)))
    (System/exit 1)))
(def failures
  (vec (keep (fn [f]
               (let [states (read-trace f)
                     bad (run-trace states)]
                 (when bad
                   (println "  FAIL" (fs/file-name f) (pr-str bad))
                   (println "       actions:" (pr-str (describe states)))
                   (println "       client 1:" (pr-str (filterv #(re-find #"idled|resumed" %) @(:lines (@clients 1)))))
                   f)))
             files)))
(quit-all!)
(step!)
(if (empty? failures)
  (println "  ok   segel's idle notifications follow the Quint model" (str "(" (count files) " traces)"))
  (do (println "idle mbt: FAILED" (count failures) "of" (count files)) (System/exit 1)))
