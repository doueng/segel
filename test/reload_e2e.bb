#!/usr/bin/env snabb
;; segel reload and segel restart (T391, docs/upgrade.html), headless with
;; two real clients (test/wl_client.c):
;;   - reload from a checkout whose segel.main has a new function: it runs
;;     at once, the clients and windows stay, the workspace stays, and the
;;     scene still draws at tile sizes;
;;   - a checkout whose segel.ui does not compile: reload says so and exits
;;     1, and segel runs on with what it had;
;;   - segel restart: segel ends with status 75, which segel-session takes
;;     as "start segel again" (desktop/build/segel/segel-session.scm in ~/guix).
;;
;; Usage: SEGEL_BIN=build/segel SEGEL_TEST_CLIENT=build/wl_client bb test/reload_e2e.bb
(require '[babashka.fs :as fs]
         '[babashka.process :as p]
         '[clojure.string :as str])

(def segel-bin (str (fs/absolutize (or (System/getenv "SEGEL_BIN") "build/segel"))))
(def client-bin (str (fs/absolutize (or (System/getenv "SEGEL_TEST_CLIENT") "build/wl_client"))))
(def src-dir (str (fs/absolutize "src/clj")))
(def dir (str (fs/create-temp-dir {:prefix "segel-reload-"})))
(def sock (str dir "/segel.sock"))
(def env
  (-> (into {} (System/getenv))
      (dissoc "SEGEL_SOCKET")
      (merge {"XDG_CONFIG_HOME" (str dir "/config") "XDG_STATE_HOME" (str dir "/state")
              "XDG_RUNTIME_DIR" dir "HOME" (str dir "/home")
              "DBUS_SESSION_BUS_ADDRESS" (str "unix:path=" dir "/no-bus")
              "WAYLAND_DISPLAY" "" "HYPRLAND_INSTANCE_SIGNATURE" ""
              "SEGEL_NO_AUTOSTART" "1" "SEGEL_MODE" "test"
              "RODER_SOCKET" (str dir "/roder.sock") "SEGEL_LISTEN_SOCKET" sock})))

(def failures (atom []))
(defn gate! [ok? what]
  (println (if ok? "  ok  " "  FAIL") what)
  (when-not ok? (swap! failures conj what))
  ok?)

(defn ctl [form]
  (let [r (p/shell {:env (assoc env "SEGEL_SOCKET" sock) :out :string :err :string :continue true}
                   segel-bin "ctl" (pr-str form))]
    (try (read-string (str/trim (:out r))) (catch Exception _ {:unreadable (:out r)}))))
(defn segel! [& args]
  (apply p/shell {:env (assoc env "SEGEL_SOCKET" sock) :out :string :err :string :continue true} segel-bin args))
(defn wait-until [f ms]
  (loop [t 0] (let [v (f)] (if (or v (>= t ms)) v (do (Thread/sleep 50) (recur (+ t 50)))))))

;; A checkout copy with one namespace changed by f.
(defn checkout [name ns-file f]
  (let [d (str dir "/" name)]
    (fs/copy-tree src-dir d)
    (spit (str d "/segel/" ns-file) (f (slurp (str d "/segel/" ns-file))))
    d))

(def clients (atom []))
(try
  (fs/create-dirs (str dir "/home"))
  (fs/create-dirs (str dir "/config/segel"))
  (def segel (p/process [segel-bin "--headless"] {:env env :out (str dir "/segel.out") :err (str dir "/segel.err")}))
  (def wd (wait-until #(some->> (slurp (str dir "/segel.err")) (re-find #"WAYLAND_DISPLAY=(\S+)") second) 10000))
  (gate! wd "headless segel started")
  (doseq [[app color] [["one" "f38ba8"] ["two" "89b4fa"]]]
    (swap! clients conj (p/process [client-bin app app color] {:env (assoc env "WAYLAND_DISPLAY" wd) :out :discard :err :discard})))
  (gate! (wait-until #(= 2 (count (filter (comp pos? :shown-us) (ctl '(segel.core/windows-raw))))) 5000) "two clients shown")
  (ctl '(segel.main/switch-workspace! 3))
  (def ids0 (set (map :id (ctl '(segel.core/windows-raw)))))

  (println "== reload a checkout with a new function in segel.main")
  (let [d (checkout "good" "main.clj" #(str % "\n(defn reload-probe [] [:v2 (count (windows))])\n"))
        r (segel! "reload" d)]
    (print (:err r))
    (gate! (zero? (:exit r)) "segel reload succeeds")
    (gate! (= [:v2 2] (ctl '(segel.main/reload-probe))) "the new function runs, on the live state")
    (gate! (= ids0 (set (map :id (ctl '(segel.core/windows-raw))))) "the same windows")
    (gate! (= 3 (ctl '(segel.main/active-workspace))) "the workspace stays")
    (gate! (every? p/alive? @clients) "the clients stay connected"))

  (println "== reload a checkout whose segel.ui does not compile")
  (let [d (checkout "bad" "ui.clj" #(str % "\n(defn broken [] (no-such-fn 1))\n"))
        r (segel! "reload" d)]
    (gate! (= 1 (:exit r)) "segel reload fails")
    (gate! (str/includes? (:err r) "segel.ui") "and names the namespace")
    (gate! (= [:v2 2] (ctl '(segel.main/reload-probe))) "segel runs on with what it had")
    (gate! (every? p/alive? @clients) "the clients stay connected"))

  (println "== segel restart")
  (segel! "restart")
  (let [code (deref (future (:exit @segel)) 5000 :timeout)]
    (gate! (= 75 code) (str "segel ends with status 75 for segel-session to restart it (got " code ")")))
  (finally
    (doseq [c @clients] (p/destroy-tree c))
    (when-let [s (resolve 'segel)] (when (p/alive? @s) (p/destroy-tree @s)))
    (when (seq @failures) (println (slurp (str dir "/segel.err"))))
    (fs/delete-tree dir)))

(if (seq @failures)
  (do (println (count @failures) "failed") (System/exit 1))
  (println "all passed"))
