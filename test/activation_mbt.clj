;; Model-based test of xdg-activation focus rules (T399): replays traces of
;; specs/quint/activation.qnt (quint run --mbt --out-itf) against a headless
;; segel with three real clients (test/presence_client.c), windows 1 to 3 of
;; the model, tiled on one workspace.
;;
;; The model's actions map to: focus, segel.main's focus!; hover, the
;; pointer moved to the window's centre; token, the client's "token" (its
;; last input serial) or "token bare"; activate, the target client's
;; xdg_activation_v1.activate with that token. After each action, segel's
;; focused window and its urgent windows must be the model's (kb, urgent)
;; within 300 ms.
;;
;;   segel --headless-eval '(load-file "test/activation_mbt.clj")'
;;
;; ACTIVATION_ITF_DIR holds the traces (*.itf.json); PRESENCE_CLIENT, default
;; build/presence_client; VKBD, default build/vkbd_hold (a keyboard, so the
;; clients get wl_keyboard and its serials). Exits 1 if any trace disagrees,
;; printing its actions and where they parted.
(ns activation-mbt
  (:require [babashka.fs :as fs]
            [babashka.process :as p]
            [cheshire.core :as json]
            [segel.core :as core]
            [segel.default :as defaults]
            [segel.main :as vm]))

(def client-bin (or (System/getenv "PRESENCE_CLIENT") "build/presence_client"))
(def vkbd-bin (or (System/getenv "VKBD") "build/vkbd_hold"))
(def itf-dir (or (System/getenv "ACTIVATION_ITF_DIR") "build/activation-itf"))

(alter-var-root #'defaults/spawn! (constantly (fn [& _] nil)))
(def env {"WAYLAND_DISPLAY" (core/socket-name) "SEGEL_SOCKET" (core/ipc-path)})
(def clients (atom {}))

(defn drain! []
  (doseq [{:keys [rdr lines]} (vals @clients)]
    (while (.ready rdr) (swap! lines conj (.readLine rdr)))))
(defn step! [] (doseq [ev (core/step! 2)] (vm/handle-event! ev)) (drain!))
(defn now-ms [] (System/currentTimeMillis))
(defn pump! [ms] (let [d (+ (now-ms) ms)] (loop [] (step!) (when (< (now-ms) d) (recur)))))

(defn wait! [ok? ms]
  (let [d (+ (now-ms) ms)]
    (loop [] (step!) (cond (ok?) true (< (now-ms) d) (recur) :else false))))

(def counter (atom 0))

(defn spawn! [w]
  (let [title (str "act-mbt-" w "-" (swap! counter inc))
        proc (p/process [client-bin title] {:extra-env env :err :inherit})
        out (java.io.BufferedWriter. (java.io.OutputStreamWriter. (:in proc)))
        c {:proc proc :title title :lines (atom [])
           :rdr (java.io.BufferedReader. (java.io.InputStreamReader. (:out proc)))
           :send! (fn [s] (.write out (str s "\n")) (.flush out))}]
    (swap! clients assoc w c)
    (when-not (wait! #(and (some #{"ready"} @(:lines c)) (some (fn [x] (= title (:title x))) (vm/windows))) 5000)
      (println "activation mbt: client" w "never drew") (System/exit 1))
    c))

(defn quit-all! []
  (let [titles (set (map :title (vals @clients)))]
    (doseq [c (vals @clients)] ((:send! c) "quit") (p/destroy (:proc c)))
    (reset! clients {})
    (wait! #(not (some (fn [x] (titles (:title x))) (vm/windows))) 3000)))

(defn win-id [w]
  (let [t (:title (@clients w))]
    (some #(when (= t (:title %)) (:id %)) (vm/windows))))

(defn model-win [id] (some (fn [[w _]] (when (= id (win-id w)) w)) @clients))

(defn sync! [c]
  (let [n (str (rand-int 1000000))]
    ((:send! c) (str "sync " n))
    (wait! #(some #{(str "synced " n)} @(:lines c)) 2000)))

(defn hover! [w]
  (let [id (win-id w)
        r (some #(when (= id (:id %)) %) (core/scene-windows))]
    (core/inject-pointer! (+ (:x r) (/ (:w r) 2.0)) (+ (:y r) (/ (:h r) 2.0)))
    (sync! (@clients w))))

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

(defn read-trace [f] (mapv itf (get (json/parse-string (slurp (str f))) "states")))

(defn observed []
  {:kb (model-win (:focused @vm/wm))
   :urgent (set (keep (fn [[w _]] (when (get-in @vm/wm [:windows (win-id w) :urgent]) w)) @clients))})

(defn token! [w serial]
  (let [c (@clients w) from (count @(:lines c))]
    ((:send! c) (if serial "token" "token bare"))
    (sync! c)
    (some #(second (re-matches #"token (\S+)" %)) (drop from @(:lines c)))))

(defn act! [s strings]
  (let [{:keys [w t serial]} (:mbt::nondetPicks s)]
    (case (:mbt::actionTaken s)
      "focus" (do (vm/focus! (win-id w)) (sync! (@clients w)) strings)
      "hover" (do (hover! w) strings)
      "token" (assoc strings (count strings) (token! w serial))
      "activate" (let [c (@clients w)]
                   ((:send! c) (str "activate " (strings t)))
                   (sync! c)
                   strings)
      strings)))

(defn run-trace [states]
  (quit-all!)
  (vm/switch-workspace! 1)
  (doseq [w [1 2 3]] (spawn! w))
  (pump! 200)
  (vm/focus! (win-id 1))
  (hover! 1)
  (pump! 100)
  (let [want (fn [s] {:kb (:kb s) :urgent (:urgent s)})]
    (if (not= (want (first states)) (observed))
      {:at 0 :model (want (first states)) :segel (observed)}
      (loop [i 1 strings {}]
        (when (< i (count states))
          (let [s (states i)
                strings (act! s strings)]
            (if (wait! #(= (want s) (observed)) 300)
              (recur (inc i) strings)
              {:at i :model (want s) :segel (observed)})))))))

(defn describe [states]
  (mapv (fn [s] (let [{:keys [w t serial]} (:mbt::nondetPicks s)]
                  (case (:mbt::actionTaken s)
                    "token" (str "token w" w (when-not serial " bare"))
                    "activate" (str "activate t" t " w" w)
                    (str (:mbt::actionTaken s) (when w (str " w" w))))))
        states))

(def files (sort (map str (fs/glob itf-dir (or (System/getenv "ACTIVATION_ONLY") "*.itf.json")))))
(when (empty? files) (println "activation mbt: no traces in" itf-dir) (System/exit 1))
(println "activation mbt:" (count files) "traces")
;; The traces must reach the cases worth testing, or a green run means little.
(let [traces (map read-trace files)
      all-states (apply concat traces)
      seen {:focused-by-token (some #(not (:person (:cause %))) all-states)
            :urgent (some #(seq (:urgent %)) all-states)
            :hovered-token (some #(some (fn [t] (and (:serial t) (:valid t) (not (:fromFocused t)))) (vals (:tokens %))) all-states)
            :invalid-token (some #(some (fn [t] (not (:valid t))) (vals (:tokens %))) all-states)
            :reused (some (fn [[a b]] (and (= "activate" (:mbt::actionTaken b)) ((:used a) (:t (:mbt::nondetPicks b)))))
                          (mapcat #(partition 2 1 %) traces))}]
  (when-not (every? val seen)
    (println "activation mbt: the traces miss" (pr-str (keep #(when-not (val %) (key %)) seen)))
    (System/exit 1)))
(def vkbd (p/process [vkbd-bin] {:extra-env env :err :inherit}))
(pump! 300)
(def failures
  (vec (keep (fn [f]
               (let [states (read-trace f)
                     bad (run-trace states)]
                 (when bad
                   (println "  FAIL" (fs/file-name f) (pr-str bad))
                   (println "       actions:" (pr-str (describe states)))
                   f)))
             files)))
(quit-all!)
(p/destroy vkbd)
(step!)
(if (empty? failures)
  (println "  ok   segel's xdg-activation follows the Quint model" (str "(" (count files) " traces)"))
  (do (println "activation mbt: FAILED" (count failures) "of" (count files)) (System/exit 1)))
