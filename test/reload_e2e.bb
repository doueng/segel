#!/usr/bin/env snabb
;; segel reload and segel restart (T391, docs/upgrade.html), headless with
;; two real clients (test/wl_client.c):
;;   - reload from a checkout whose segel.main has a new function: it runs
;;     at once, the clients and windows stay, the workspace stays, and the
;;     scene still draws at tile sizes;
;;   - a checkout whose segel.ui does not compile: reload says so and exits
;;     1, and segel runs on with what it had;
;;   - build ids (segel --build-info): the running segel reports the
;;     binary's, a reload the id of the sources it loaded (a checkout of the
;;     binary's own sources gives the binary's), a failed one a partial id;
;;   - segel restart: segel ends with status 75, which segel-session takes
;;     as "start segel again" (desktop/build/segel/segel-session.scm in ~/guix);
;;     the segel it starts (SEGEL_RESTARTED=upgrade) relaunches init.clj's
;;     relaunch-on-restart! programs, and puts each window that comes back on
;;     its workspace, and the active workspace back.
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
(load-file (str (babashka.fs/path (babashka.fs/parent *file*) "patience.clj")))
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
  (spit (str dir "/config/segel/init.clj")
        (pr-str `(segel.main/relaunch-on-restart! {"one" [~client-bin "one" "one" "f38ba8"]})))
  ;; Locks on the first two names push this segel to wayland-2. They are gone before the
  ;; restart, so a restarted segel that took the first free name would land below it.
  (def blockers (mapv #(p/process ["flock" (str dir "/wayland-" % ".lock") "sleep" "600"]) [0 1]))
  (def segel (p/process [segel-bin "--headless"] {:env env :out (str dir "/segel.out") :err (str dir "/segel.err")}))
  (def wd (wait-until #(some->> (slurp (str dir "/segel.err")) (re-find #"WAYLAND_DISPLAY=(\S+)") second) segel.patience/hang-ms))
  (gate! wd "headless segel started")
  (doseq [[app color] [["one" "f38ba8"] ["two" "89b4fa"]]]
    (swap! clients conj (p/process [client-bin app app color] {:env (assoc env "WAYLAND_DISPLAY" wd) :out :discard :err :discard})))
  (gate! (wait-until #(= 2 (count (filter (comp pos? :shown-us) (ctl '(segel.core/windows-raw))))) segel.patience/hang-ms) "two clients shown")
  (ctl '(segel.main/switch-workspace! 3))
  (def ids0 (set (map :id (ctl '(segel.core/windows-raw)))))
  (def bin-build (read-string (:err (segel! "--build-info"))))
  (gate! (and (re-matches #"[0-9a-f]{16}" (str (:core bin-build))) (re-matches #"[0-9a-f]{16}" (str (:clj bin-build))))
         (str "segel --build-info names a core and a Clojure id: " bin-build))
  (gate! (= bin-build (ctl '(segel.main/build-info))) "the running segel reports the binary's build")

  (println "== reload a checkout with a new function in segel.main")
  (let [d (checkout "good" "main.clj" #(str % "\n(defn reload-probe [] [:v2 (count (windows))])\n"))
        r (segel! "reload" d)]
    (print (:err r))
    (gate! (zero? (:exit r)) "segel reload succeeds")
    (gate! (= [:v2 2] (ctl '(segel.main/reload-probe))) "the new function runs, on the live state")
    (gate! (= ids0 (set (map :id (ctl '(segel.core/windows-raw))))) "the same windows")
    (gate! (= 3 (ctl '(segel.main/active-workspace))) "the workspace stays")
    (gate! (every? p/alive? @clients) "the clients stay connected")
    (let [b (ctl '(segel.main/build-info))]
      (gate! (and (= (:core bin-build) (:core b)) (re-matches #"[0-9a-f]{16}" (str (:clj b))) (not= (:clj bin-build) (:clj b)))
             (str "it reports the same core and the checkout's Clojure id: " b))))

  (println "== reload a checkout whose segel.ui does not compile")
  (let [d (checkout "bad" "ui.clj" #(str % "\n(defn broken [] (no-such-fn 1))\n"))
        r (segel! "reload" d)]
    (gate! (= 1 (:exit r)) "segel reload fails")
    (gate! (str/includes? (:err r) "segel.ui") "and names the namespace")
    (gate! (= [:v2 2] (ctl '(segel.main/reload-probe))) "segel runs on with what it had")
    (gate! (every? p/alive? @clients) "the clients stay connected")
    (gate! (str/starts-with? (str (:clj (ctl '(segel.main/build-info)))) "partial-")
           "its Clojure id says the reload was partial, so it matches no build"))

  (println "== reload the binary's own sources from the checkout")
  (let [r (segel! "reload" src-dir)]
    (gate! (zero? (:exit r)) "segel reload succeeds")
    (gate! (= bin-build (ctl '(segel.main/build-info))) "the running segel reports the binary's build again"))

  (println "== segel restart, and the restarted segel restores the windows")
  (def ws-by-class #(ctl '(into {} (map (fn [[_ w]] [(:class w) (:ws w)])) (:windows @segel.main/wm))))
  (ctl (list 'segel.main/move-window-to-workspace! (some #(when (= "two" (:class %)) (:id %)) (ctl '(segel.core/windows-raw))) 5))
  (gate! (= {"one" 1 "two" 5} (ws-by-class)) "before: one on workspace 1, two on 5, workspace 3 active")
  (run! p/destroy-tree blockers)
  (segel! "restart")
  (let [code (deref (future (:exit @segel)) 5000 :timeout)]
    (gate! (= 75 code) (str "segel ends with status 75 for segel-session to restart it (got " code ")")))
  (gate! (wait-until #(not-any? p/alive? @clients) segel.patience/hang-ms) "its clients lost their connection")
  (def segel (p/process [segel-bin "--headless"] {:env (assoc env "SEGEL_RESTARTED" "upgrade")
                                                   :out (str dir "/segel2.out") :err (str dir "/segel2.err")}))
  (def wd2 (wait-until #(some->> (slurp (str dir "/segel2.err")) (re-find #"WAYLAND_DISPLAY=(\S+)") second) segel.patience/hang-ms))
  (gate! wd2 "the restarted segel is up")
  (gate! (= wd wd2) (str "it took back its display, " wd ", though a lower name was free (got " wd2 ")"))
  (swap! clients conj (p/process [client-bin "two" "two" "89b4fa"] {:env (assoc env "WAYLAND_DISPLAY" wd2) :out :discard :err :discard}))
  (gate! (wait-until #(= {"one" 1 "two" 5} (ws-by-class)) segel.patience/hang-ms)
         (str "one (relaunched by segel) is back on workspace 1, two on 5: " (ws-by-class)))
  (gate! (= 3 (ctl '(segel.main/active-workspace))) "workspace 3 is active again")
  (gate! (empty? (ctl '(:restore @segel.main/wm))) "no window is still expected")
  (finally
    (doseq [c @clients] (p/destroy-tree c))
    (when-let [b (resolve 'blockers)] (run! p/destroy-tree @b))
    (when-let [s (resolve 'segel)] (when (p/alive? @s) (p/destroy-tree @s)))
    (when (seq @failures) (println (slurp (str dir "/segel.err"))))
    (fs/delete-tree dir)))

(if (seq @failures)
  (do (println (count @failures) "failed") (System/exit 1))
  (println "all passed"))
