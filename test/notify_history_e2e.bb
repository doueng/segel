#!/usr/bin/env snabb
;; Notification history (T428), headless on a private D-Bus: notify-send
;; reaches segel's daemon, (notification-history) lists the items newest
;; first, a replacing notification (-r) takes its old item's place,
;; forget-notification! and clear-notification-history! drop items, and a
;; restarted segel still has them (notifications.edn).
;;
;; Usage: SEGEL_BIN=build/segel snabb test/notify_history_e2e.bb
(require '[babashka.fs :as fs]
         '[babashka.process :as p]
         '[clojure.string :as str])

(def segel-bin (str (fs/absolutize (or (System/getenv "SEGEL_BIN") "build/segel"))))
(def dir (str (fs/create-temp-dir {:prefix "segel-notify-"})))
(def sock (str dir "/segel.sock"))
(def bus (str "unix:path=" dir "/bus"))
(def env
  (-> (into {} (System/getenv))
      (dissoc "SEGEL_SOCKET")
      (merge {"XDG_CONFIG_HOME" (str dir "/config") "XDG_STATE_HOME" (str dir "/state")
              "XDG_RUNTIME_DIR" dir "HOME" (str dir "/home")
              "DBUS_SESSION_BUS_ADDRESS" bus "SEGEL_DBUS" "1"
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
(load-file (str (babashka.fs/path (babashka.fs/parent *file*) "patience.clj")))
(defn wait-until [f ms]
  (loop [t 0] (let [v (f)] (if (or v (>= t ms)) v (do (Thread/sleep 50) (recur (+ t 50)))))))
(defn notify! [& args]
  (str/trim (:out (apply p/shell {:env env :out :string :err :string :continue true} "notify-send" "--print-id" args))))
(defn start-segel! [n]
  (let [err (str dir "/segel" n ".err")
        pr (p/process [segel-bin "--headless"] {:env env :out (str dir "/segel" n ".out") :err err})]
    (gate! (wait-until #(and (fs/exists? err) (re-find #"WAYLAND_DISPLAY=" (slurp err))
                             (= 1 (ctl 1)))
                       segel.patience/hang-ms)
           (str "headless segel " n " started"))
    pr))
(defn stop-segel! [pr]
  (p/destroy pr)
  (deref pr 5000 nil))
(defn summaries [] (mapv :summary (ctl '(notification-history))))

(def daemon (p/process ["dbus-daemon" "--session" "--nofork" (str "--address=" bus)]
                       {:out (str dir "/bus.log") :err (str dir "/bus.log")}))
(try
  (fs/create-dirs (str dir "/home"))
  (fs/create-dirs (str dir "/config/segel"))
  (wait-until #(fs/exists? (str dir "/bus")) segel.patience/hang-ms)
  (let [s1 (start-segel! 1)]
    (gate! (wait-until #(= "org.freedesktop.Notifications"
                           (re-find #"org\.freedesktop\.Notifications"
                                    (:out (p/shell {:env env :out :string :err :string :continue true}
                                                   "dbus-send" "--session" "--print-reply" "--dest=org.freedesktop.DBus"
                                                   "/org/freedesktop/DBus" "org.freedesktop.DBus.ListNames"))))
                       segel.patience/hang-ms)
           "segel owns org.freedesktop.Notifications")
    (gate! (= [] (ctl '(notification-history))) "empty at first")
    (notify! "first" "one")
    (let [id2 (notify! "second" "two")]
      (notify! "-u" "critical" "third" "three")
      (gate! (wait-until #(= ["third" "second" "first"] (summaries)) segel.patience/hang-ms) "newest first")
      (gate! (= 2 (:urgency (first (ctl '(notification-history))))) "critical kept as urgency 2")
      (notify! "-r" id2 "second, replaced" "two again")
      (gate! (wait-until #(= ["second, replaced" "third" "first"] (summaries)) segel.patience/hang-ms)
             "a replacing notification takes its old item's place, on top"))
    (gate! (wait-until #(fs/exists? (str dir "/state/segel/notifications.edn")) segel.patience/hang-ms) "notifications.edn written")
    (let [{:keys [id at]} (second (ctl '(notification-history)))]
      (gate! (= :ok (ctl (list 'forget-notification! id at))) "forget-notification! answers :ok")
      (gate! (= ["second, replaced" "first"] (summaries)) "... and drops that item"))
    (stop-segel! s1))
  (let [s2 (start-segel! 2)]
    (gate! (= ["second, replaced" "first"] (summaries)) "a restarted segel still has them")
    ;; D-Bus ids start at 1 again: this one has "first"'s id.
    (gate! (= "1" (notify! "after restart" "new session")) "the new segel reuses id 1")
    (gate! (wait-until #(= ["after restart" "second, replaced" "first"] (summaries)) segel.patience/hang-ms)
           "a reused id after the restart does not replace the old item")
    (gate! (= :ok (ctl '(clear-notification-history!))) "clear-notification-history! answers :ok")
    (gate! (= [] (ctl '(notification-history))) "... and empties it")
    (gate! (= [] (ctl '(:notifications @ui-state))) "... and the toasts")
    (stop-segel! s2))
  (finally
    (p/destroy daemon)))

(if (seq @failures)
  (do (println "FAIL:" @failures "logs in" dir) (System/exit 1))
  (do (fs/delete-tree dir) (println "notification history: all gates pass")))
