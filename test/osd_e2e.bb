#!/usr/bin/env snabb
;; Do the default volume and brightness keys show the real level in the OSD?
;; Runs a private PipeWire and WirePlumber in a temp runtime dir with one
;; dummy (null) sink and no device monitors, so nothing reaches the session's
;; audio, and puts a fake brightnessctl, backed by a fake backlight in the
;; temp dir, first on PATH. Then boots headless segel with only segel.default
;; (an empty config dir, or $SEGEL_INIT, to check a config keeps the keys
;; working) and presses each key's action. After each press the
;; OSD's percent and mute state must equal `wpctl get-volume
;; @DEFAULT_AUDIO_SINK@` (or the fake backlight) and the expected level,
;; clamped to 0-100%, Off when muted, in one pill with one progress bar,
;; labelled by an icon for the level (:volume-muted, -low, -medium, -high;
;; :brightness-low, -high).
;; Saves the last frame as $OSD_OUT/osd.ppm when OSD_OUT is set.
;;
;; Usage: SEGEL_BIN=build/segel [SEGEL_INIT=path/to/init.clj] bb test/osd_e2e.bb
(require '[babashka.fs :as fs]
         '[babashka.process :as p]
         '[clojure.edn :as edn]
         '[clojure.string :as str])

(def segel-bin (str (fs/absolutize (or (System/getenv "SEGEL_BIN") "build/segel"))))
(def init-clj (System/getenv "SEGEL_INIT"))
(def dir (str (fs/create-temp-dir {:prefix "segel-osd-"})))
(def sink "segel-osd-test")
(def backlight (str dir "/backlight/test-bl"))
(def fake-bin (str dir "/bin"))

(def env
  (-> (into {} (System/getenv))
      (dissoc "PIPEWIRE_REMOTE" "PULSE_SERVER" "PIPEWIRE_CONFIG_DIR" "SEGEL_SOCKET")
      (merge {"XDG_RUNTIME_DIR" (str dir "/run")
              "PIPEWIRE_RUNTIME_DIR" (str dir "/run")
              "XDG_CONFIG_HOME" (str dir "/config")
              "XDG_STATE_HOME" (str dir "/state")
              "HOME" (str dir "/home")
              "PATH" (str fake-bin ":" (System/getenv "PATH"))
              "FAKE_BACKLIGHT" backlight
              "SEGEL_BACKLIGHT_DIR" (str dir "/backlight")
              "DBUS_SESSION_BUS_ADDRESS" (str "unix:path=" dir "/no-bus")
              "WAYLAND_DISPLAY" "" "SEGEL_SOCKET" "" "HYPRLAND_INSTANCE_SIGNATURE" ""
              "SEGEL_NO_AUTOSTART" "1" "SEGEL_MODE" "test"
              "RODER_SOCKET" (str dir "/roder.sock")})))

(def pipewire-conf
  (str "context.properties = { core.daemon = true core.name = pipewire-0 }\n"
       "context.spa-libs = { audio.convert.* = audioconvert/libspa-audioconvert\n"
       "  audio.adapt = audioconvert/libspa-audioconvert support.* = support/libspa-support }\n"
       "context.modules = [\n"
       "  { name = libpipewire-module-protocol-native\n"
       "    args = { sockets = [ { name = pipewire-0 } { name = pipewire-0-manager } ] } }\n"
       "  { name = libpipewire-module-metadata }\n"
       "  { name = libpipewire-module-spa-node-factory }\n"
       "  { name = libpipewire-module-client-node }\n"
       "  { name = libpipewire-module-access }\n"
       "  { name = libpipewire-module-adapter }\n"
       "  { name = libpipewire-module-link-factory } ]\n"
       "context.objects = [\n"
       "  { factory = spa-node-factory args = { factory.name = support.node.driver\n"
       "      node.name = Dummy-Driver priority.driver = 20000 } }\n"
       "  { factory = adapter args = { factory.name = support.null-audio-sink\n"
       "      node.name = " sink " node.description = \"segel OSD test sink\"\n"
       "      media.class = Audio/Sink audio.position = [ FL FR ]\n"
       "      monitor.channel-volumes = true } } ]\n"))

;; No device monitors: the private WirePlumber must never open the real card.
(def wireplumber-conf
  (str "wireplumber.profiles = { main = {\n"
       "  monitor.alsa = disabled monitor.alsa-midi = disabled monitor.bluez = disabled\n"
       "  monitor.bluez-midi = disabled monitor.v4l2 = disabled monitor.libcamera = disabled\n"
       "  support.dbus = disabled support.reserve-device = disabled\n"
       "  support.portal-permissionstore = disabled support.logind = disabled } }\n"))


;; brightnessctl -m set +N% | N%- against $FAKE_BACKLIGHT, as the real one
;; does against sysfs: steps of N% of max, clamped, one machine-readable line.
(def fake-brightnessctl
  (str "#!/usr/bin/env bb\n"
       "(let [d (System/getenv \"FAKE_BACKLIGHT\")\n"
       "      rd #(parse-long (clojure.string/trim (slurp (str d \"/\" %))))\n"
       "      mx (rd \"max_brightness\") cur (rd \"brightness\")\n"
       "      [_ sign n tail] (re-find #\"^([+]?)([0-9]+)%(-?)$\" (last *command-line-args*))\n"
       "      step (quot (* mx (parse-long n)) 100)\n"
       "      v (max 0 (min mx (cond (= sign \"+\") (+ cur step) (= tail \"-\") (- cur step) :else cur)))]\n"
       "  (spit (str d \"/brightness\") (str v \"\\n\"))\n"
       "  (println (str \"test-bl,backlight,\" v \",\" (Math/round (/ (* 100.0 v) mx)) \"%,\" mx)))\n"))

(defn wpctl [& args]
  (apply p/shell {:out :string :err :string :continue true :env env} "wpctl" args))

(defn parse-volume
  "{:percent :muted?} of `wpctl get-volume` output, parsed here, independently
  of segel.levels."
  [out]
  (let [[_ v] (re-find #"Volume: ([0-9.]+)" (str out))]
    (when v {:percent (long (Math/round (* 100 (Double/parseDouble v))))
             :muted? (str/includes? out "MUTED")})))

(def failures (atom []))
(defn gate! [ok? what]
  (println (if ok? "  ok  " "  FAIL") what)
  (when-not ok? (swap! failures conj what)))

(def procs (atom []))
(defn cleanup! []
  (doseq [pr (reverse @procs)] (p/destroy-tree pr))
  (doseq [pr @procs] (deref pr 3000 nil))
  (try (fs/delete-tree dir) (catch Exception _ nil)))

(load-file (str (babashka.fs/path (babashka.fs/parent *file*) "patience.clj")))
(defn wait-for-test-sink! []
  (loop [n 0]
    (let [out (:out (wpctl "inspect" "@DEFAULT_AUDIO_SINK@"))]
      (cond (str/includes? out (str "node.name = \"" sink "\"")) true
            (> (* 100 n) segel.patience/hang-ms) false
            :else (do (Thread/sleep 100) (recur (inc n)))))))

;; Each step: a key and the level it must leave, or a level set from outside.
(def steps
  [["XF86AudioRaiseVolume" 95 false]
   ["XF86AudioRaiseVolume" 100 false]
   ["XF86AudioRaiseVolume" 100 false]
   ["XF86AudioLowerVolume" 95 false]
   ["XF86AudioMute" 95 true]
   ["XF86AudioLowerVolume" 90 true]
   ["XF86AudioMute" 90 false]
   [:set-volume "0.07"]
   ["XF86AudioLowerVolume" 2 false]
   ["XF86AudioLowerVolume" 0 false]
   ["XF86AudioLowerVolume" 0 false]
   ["XF86AudioRaiseVolume" 5 false]
   ;; above 100% (set by another tool): the pill says 100%, not 150%
   [:set-volume "1.5"]
   ["XF86AudioMute" 100 true]
   ["XF86AudioMute" 100 false]
   ["XF86MonBrightnessUp" 55 false]
   ["XF86MonBrightnessDown" 50 false]
   [:set-brightness "410"]
   ["XF86MonBrightnessUp" 100 false]
   ["XF86MonBrightnessUp" 100 false]
   [:set-brightness "10"]
   ["XF86MonBrightnessDown" 0 false]
   ["XF86MonBrightnessUp" 5 false]])

(defn segel-expr
  "Clojure for segel to run: press each step's key and print, per press, the
  OSD, the number of OSD pills and progress bars in the UI tree, and the level
  read straight from wpctl or the fake backlight right after it."
  [shot]
  (str
   "(let [press (fn [chord]"
   "              (let [reg @segel.main/keyreg"
   "                    ids (keep (fn [b] (when (= chord (:chord b)) (:id b))) (:bindings reg))]"
   "                (doseq [id ids] ((get-in reg [:actions id :on-press])))"
   "                (count ids)))"
   "      nodes (fn [t] (tree-seq map? :children t))"
   "      tree (fn [] (segel.ui/build-ui-tree @segel.main/ui-state [1600 1000]))"
   "      wp (fn [& a] (:out (apply babashka.process/shell {:out :string :continue true} \"wpctl\" a)))"
   "      bl (fn [] (slurp (str (System/getenv \"FAKE_BACKLIGHT\") \"/brightness\")))]"
   "  (wp \"set-mute\" \"@DEFAULT_AUDIO_SINK@\" \"0\")"
   "  (wp \"set-volume\" \"@DEFAULT_AUDIO_SINK@\" \"0.90\")"
   "  (doseq [[k a] '" (pr-str steps) "]"
   "    (cond (= k :set-volume) (wp \"set-volume\" \"@DEFAULT_AUDIO_SINK@\" a)"
   "          (= k :set-brightness) (spit (str (System/getenv \"FAKE_BACKLIGHT\") \"/brightness\") a)"
   "          :else"
   "      (let [n (press k) t (tree)]"
   "        (println \"OSD-STEP\" (pr-str {:key k :bindings n :osd (:osd @segel.main/ui-state)"
   "                                     :bars (count (filter #(= :progress (:kind %)) (nodes t)))"
   "                                     :texts (vec (keep #(when (= :text (:kind %)) (:text %)) (nodes t)))"
   "                                     :wpctl (wp \"get-volume\" \"@DEFAULT_AUDIO_SINK@\")"
   "                                     :backlight (bl)})))))"
   (if shot (str "  (segel.main/sync-scene!) (segel.core/screenshot! " (pr-str shot) ") (segel.core/render-now!)") "")
   "  :done)"))

(defn run-segel! [shot]
  (fs/create-dirs (str dir "/config/segel"))
  (when init-clj (fs/copy init-clj (str dir "/config/segel/init.clj")))
  (fs/create-dirs (str dir "/home"))
  (p/shell {:out :string :err :string :continue true :env env}
           segel-bin "--headless-eval" (segel-expr shot)))

(try
  (fs/create-dirs (str dir "/run"))
  (fs/create-dirs backlight)
  (fs/create-dirs fake-bin)
  (spit (str backlight "/max_brightness") "420\n")
  (spit (str backlight "/brightness") "210\n")
  (spit (str fake-bin "/brightnessctl") fake-brightnessctl)
  (fs/set-posix-file-permissions (str fake-bin "/brightnessctl") "rwxr-xr-x")
  (fs/create-dirs (str dir "/config/wireplumber/wireplumber.conf.d"))
  (spit (str dir "/pipewire.conf") pipewire-conf)
  (spit (str dir "/config/wireplumber/wireplumber.conf.d/90-no-devices.conf") wireplumber-conf)
  (swap! procs conj (p/process {:env env :out (str dir "/pipewire.log") :err :out}
                               "pipewire" "-c" (str dir "/pipewire.conf")))
  (Thread/sleep 300)
  (swap! procs conj (p/process {:env env :out (str dir "/wireplumber.log") :err :out} "wireplumber"))
  (when-not (wait-for-test-sink!)
    (println (slurp (str dir "/pipewire.log")) (slurp (str dir "/wireplumber.log")))
    (throw (ex-info "the private test sink never became the default; not touching any audio" {})))
  (println "private PipeWire up; default sink is" sink)
  (let [shot (some-> (System/getenv "OSD_OUT") (doto fs/create-dirs) (str "/osd.ppm") fs/absolutize str)
        r (run-segel! shot)
        lines (str/split-lines (:out r))
        osd-steps (keep #(when (str/starts-with? % "OSD-STEP ") (edn/read-string (subs % 9))) lines)
        key-steps (remove #(keyword? (first %)) steps)]
    (when-not (zero? (:exit r)) (println (:out r) (:err r)))
    (gate! (zero? (:exit r)) "headless segel ran the steps")
    (gate! (= (count key-steps) (count osd-steps)) (str "every press reported (" (count osd-steps) "/" (count key-steps) ")"))
    (doseq [[[k want-pct want-muted] {:keys [osd bindings bars texts backlight] :as step}] (map vector key-steps osd-steps)
            :let [shown (select-keys osd [:percent :muted?])
                  volume? (str/starts-with? k "XF86Audio")]]
      (gate! (pos? bindings) (str k " is bound"))
      (if volume?
        (let [raw (parse-volume (:wpctl step))]
          (gate! (= (update raw :percent #(min 100 %)) shown)
                 (format "%-22s OSD equals wpctl get-volume, clamped (%s)" k (str/trim (str (:wpctl step))))))
        (gate! (= (Math/round (/ (* 100.0 (parse-long (str/trim backlight))) 420)) (:percent osd))
               (format "%-22s OSD equals the backlight (%s/420)" k (str/trim backlight))))
      (gate! (= {:percent want-pct :muted? want-muted} shown)
             (format "%-22s OSD %s, expected %d%%%s" k (pr-str shown) want-pct (if want-muted " muted" "")))
      (gate! (= (if volume?
                  (cond (or want-muted (zero? want-pct)) :volume-muted (<= want-pct 33) :volume-low (<= want-pct 66) :volume-medium :else :volume-high)
                  (if (<= want-pct 50) :brightness-low :brightness-high))
                (:label osd))
             (format "%-22s labels the pill %s" k (:label osd)))
      (gate! (= 1 bars) (format "%-22s one pill with one progress bar (%d)" k bars))
      (gate! (some #{(if want-muted "Off" (str want-pct "%"))} texts)
             (format "%-22s pill reads %s" k (if want-muted "Off" (str want-pct "%")))))
    (let [now (parse-volume (:out (wpctl "get-volume" "@DEFAULT_AUDIO_SINK@")))]
      (gate! (= 150 (:percent now)) (str "the sink is still at 150% after the mute toggles " (pr-str now))))
    (when shot (gate! (fs/exists? shot) (str "saved " shot))))
  (finally (cleanup!)))

(if (seq @failures)
  (do (println (count @failures) "failed") (System/exit 1))
  (println "all passed"))
