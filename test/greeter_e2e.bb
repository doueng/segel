#!/usr/bin/env snabb
;; The greeter end to end: `segel --greeter CONFIG --headless`, talking to
;; test/fake_greetd.bb over a real greetd socket, typed into through a real
;; Wayland virtual keyboard (wtype, its own keymap, so xkb's text path is the
;; one tested) and looked at with grim. Each scenario starts a fresh greeter
;; and greetd; what greetd was sent is read back from its log.
;;
;;   bb test/greeter_e2e.bb [build/segel]
;;
;; Prints startup and keypress-to-echo timings; exits non-zero on a failure.
;; Skipped (exit 77) without wtype or grim.
(require '[babashka.fs :as fs]
         '[babashka.process :as p]
         '[clojure.edn :as edn]
         '[clojure.java.io :as io]
         '[clojure.string :as str])

(def segel (str (fs/absolutize (or (first *command-line-args*) "build/segel"))))
(def here (str (fs/parent (fs/absolutize *file*))))
(def wallpaper (System/getenv "GREETER_WALLPAPER"))
(def fonts (into {} (keep (fn [k] (when-let [v (System/getenv k)] [k v])) ["SEGEL_FONT" "SEGEL_FONT_BOLD"])))

(when-not (and (fs/which "wtype") (fs/which "grim"))
  (println "greeter e2e: SKIPPED (needs wtype and grim)")
  (System/exit 77))

(def failures (atom []))
(defn check! [ok? what]
  (println (str (if ok? "  ok   " "  FAIL ") what))
  (when-not ok? (swap! failures conj what))
  ok?)

;; Timing budgets fail on a machine loaded by other work (T436), so they gate
;; only under SEGEL_PERF=1 (./check.sh perf); otherwise a miss is printed.
(defn budget! [ok? what]
  (if (= "1" (System/getenv "SEGEL_PERF"))
    (check! ok? what)
    (println (str (if ok? "  ok   " "  over budget, not gated (./check.sh perf gates it): ") what))))

(defn now [] (System/currentTimeMillis))

(load-file (str (babashka.fs/path (babashka.fs/parent *file*) "patience.clj")))
(defn wait-until [f]
  (let [end (segel.patience/deadline)]
    (loop []
      (or (f) (when (< (now) end) (Thread/sleep 20) (recur))))))

;; ------------------------------------------------------------------ setup

(defn make-dir [{:keys [last tokens]}]
  (let [d (str (fs/create-temp-dir {:prefix "segel-greeter-e2e-"}))]
    (doseq [s ["run" "sessions" "state" "bat"]] (fs/create-dirs (str d "/" s)))
    (fs/set-posix-file-permissions (str d "/run") "rwx------")
    (spit (str d "/sessions/segel.desktop") "[Desktop Entry]\nName=segel\nExec=segel-session\nDesktopNames=segel\n")
    (spit (str d "/sessions/sway.desktop") "[Desktop Entry]\nName=Sway\nExec=sway\nDesktopNames=sway\n")
    (spit (str d "/bat/capacity") "82\n")
    (spit (str d "/bat/status") "Discharging\n")
    (when last (spit (str d "/state/last.edn") (pr-str last)))
    (when tokens (spit (str d "/tokens.edn") (pr-str tokens)))
    (spit (str d "/greeter.edn")
          (pr-str (cond-> {:user "engstrand" :sessions-dir (str d "/sessions") :state-dir (str d "/state")
                           :battery (str d "/bat")
                           :wifi-command "printf 'yes:Skärgården:61\\n'"
                           :poweroff ["touch" (str d "/poweroff")] :reboot ["touch" (str d "/reboot")]}
                    wallpaper (assoc :wallpaper wallpaper)
                    tokens (assoc :tokens (str d "/tokens.edn")))))
    d))

(defn start-greetd [d env]
  (fs/delete-if-exists (str d "/greetd.sock"))
  (let [proc (p/process {:extra-env (merge {"FAKE_GREETD_SOCK" (str d "/greetd.sock")
                                            "FAKE_GREETD_LOG" (str d "/greetd.log")} env)
                         :out :inherit :err :inherit}
                        "bb" (str here "/fake_greetd.bb"))]
    (check! (wait-until #(fs/exists? (str d "/greetd.sock"))) "fake greetd listens")
    proc))

(defn requests [d]
  (if (fs/exists? (str d "/greetd.log"))
    (->> (str/split-lines (slurp (str d "/greetd.log"))) (map edn/read-string) (keep :req) vec)
    []))

(defn violations [d]
  (if (fs/exists? (str d "/greetd.log"))
    (->> (str/split-lines (slurp (str d "/greetd.log"))) (map edn/read-string) (filter :violation) vec)
    []))

;; The greeter's socket in its private runtime dir: a headless segel takes
;; the first free name from wayland-33 up (native/wayland_socket.zig).
(defn display [d]
  (some->> (fs/glob (str d "/run") "wayland-*")
           (map fs/file-name)
           (remove #(str/ends-with? % ".lock"))
           sort
           first))

(defn start-greeter [d]
  (let [t0 (now)
        ready (promise)
        proc (p/process {:extra-env (merge {"XDG_RUNTIME_DIR" (str d "/run")
                                            "GREETD_SOCK" (str d "/greetd.sock")
                                            "WAYLAND_DISPLAY" "" "SEGEL_SOCKET" ""}
                                           fonts)
                         :err (io/file (str d "/greeter.err"))}
                        segel "--greeter" (str d "/greeter.edn") "--headless")]
    (future (doseq [line (line-seq (io/reader (:out proc)))]
              (when (= line "segel-greeter: ready") (deliver ready (- (now) t0)))))
    (let [ms (deref ready 15000 nil)]
      (check! ms (str "greeter ready" (when ms (str " in " ms " ms"))))
      (check! (wait-until #(display d)) "it has a Wayland display")
      {:proc proc :ready-ms ms})))

(defn wl [d & args]
  (apply p/shell {:extra-env {"XDG_RUNTIME_DIR" (str d "/run") "WAYLAND_DISPLAY" (or (display d) "")}
                  :out :string :err :string :continue true}
         args))

;; 1 ms between keys, a thousand a second (wtype refuses -d 0).
(defn type! [d s] (wl d "wtype" "-d" "1" "--" s))
(defn key! [d k] (wl d "wtype" "-k" k))

;; The panel in logical px: segel.greeter/card-box, centred on the 1600x1000
;; output with its bottom at 670, tall enough for a message and a chip.
(def card "600,230 400x440")

(defn region-bytes [d geom]
  (let [f (str d "/region.ppm")]
    (wl d "grim" "-t" "ppm" "-g" geom f)
    (when (fs/exists? f) (vec (fs/read-all-bytes f)))))

(defn shot! [d name] (wl d "grim" (str d "/" name ".png")) (str d "/" name ".png"))

(defn count-color
  "Pixels in GEOM within 24 of RGB in every channel."
  [d geom [r g b]]
  (let [f (str d "/count.ppm")]
    (wl d "grim" "-t" "ppm" "-g" geom f)
    (let [bs (fs/read-all-bytes f)
          ;; P6\nW H\n255\n then RGB
          hdr-end (loop [i 0 nl 0] (if (= nl 3) i (recur (inc i) (if (= 10 (aget bs i)) (inc nl) nl))))
          px (fn [i] (bit-and 0xff (aget bs i)))]
      (loop [i hdr-end n 0]
        (if (>= (+ i 2) (alength bs)) n
            (recur (+ i 3) (if (and (<= (abs (- (px i) r)) 24) (<= (abs (- (px (inc i)) g)) 24)
                                    (<= (abs (- (px (+ i 2)) b)) 24))
                             (inc n) n)))))))

(defn with-greeter [opts f]
  (let [d (make-dir opts)
        greetd (start-greetd d (:greetd-env opts))
        g (start-greeter d)]
    (try (f d (assoc g :greetd greetd))
         (finally
           (p/destroy-tree (:proc g))
           (p/destroy-tree greetd)
           (when (seq (violations d)) (check! false (str "greetd saw requests out of order: " (violations d))))
           (if (System/getenv "KEEP") (println "  kept" d) (fs/delete-tree d))))))

(defn exits? [{:keys [proc]} ms]
  (let [r (deref proc ms nil)] (when r (:exit r))))

;; The :danger and :warn tokens: an error, and the Caps Lock chip.
(def danger [243 139 168])
(def warn [249 226 175])

;; -------------------------------------------------------------- scenarios

(println "greeter: wrong password, then the right one")
(def startup
  (with-greeter {}
    (fn [d g]
      (def card-ink (count-color d card danger))
      (type! d "wrongpass")
      (key! d "Return")
      (check! (wait-until #(some #{{:type "cancel_session"}} (requests d)))
              "a wrong password is answered with cancel_session")
      (check! (= [{:type "create_session" :username "engstrand"}
                  {:type "post_auth_message_response" :response "wrongpass"}
                  {:type "cancel_session"}]
                 (requests d))
              "greetd got create_session, the typed password, cancel_session")
      (check! (nil? (exits? g 200)) "the greeter stays up after a wrong password")
      (check! (> (count-color d card danger) (+ card-ink 1500)) "the panel shows the error in :danger")
      (type! d "hunter2")
      (key! d "Return")
      (check! (= 0 (exits? g 5000)) "the right password ends the greeter with exit 0")
      (let [rs (requests d)]
        (check! (= {:type "start_session" :cmd ["segel-session"]
                    :env ["XDG_SESSION_TYPE=wayland" "XDG_SESSION_DESKTOP=segel" "XDG_CURRENT_DESKTOP=segel"]}
                   (last rs))
                "start_session runs segel with the Wayland session environment")
        (check! (= "hunter2" (:response (nth rs 4 nil))) "the second attempt sent hunter2"))
      (check! (= "segel" (:session (edn/read-string (slurp (str d "/state/last.edn")))))
              "the started session is remembered")
      (:ready-ms g))))

(println "greeter: Caps Lock, long input, Escape and Ctrl+U")
(with-greeter {}
  (fn [d g]
    (let [before (count-color d card warn)]
      (wl d "wtype" "-M" "capslock" "-d" "1" "--" "abc")
      (check! (wait-until #(> (count-color d card warn) (+ before 2000)))
              "the Caps Lock chip shows while Caps Lock is on")
      (key! d "Escape")
      (type! d (apply str (repeat 300 "x")))
      (key! d "Return")
      (check! (wait-until #(some :response (requests d))) "a long password is sent")
      (check! (= 256 (count (:response (first (filter :response (requests d))))))
              "a long password is cut at 256 characters")
      (check! (wait-until #(some #{{:type "cancel_session"}} (requests d))) "greetd refuses it")
      (type! d "abc")
      (wl d "wtype" "-M" "ctrl" "u" "-m" "ctrl")
      (type! d "åäö é")
      (key! d "Return")
      (check! (wait-until #(= 2 (count (filter :response (requests d)))))
              "a second attempt is sent")
      (check! (= "åäö é" (:response (second (filter :response (requests d)))))
              "Ctrl+U clears the field; UTF-8 and spaces are typed as is"))))

(println "greeter: rapid typing and keypress-to-echo")
(def echo-ms
  (with-greeter {}
    (fn [d g]
      (let [echo (fn [press!]
                   (let [h0 (region-bytes d card)
                         _ (press!)
                         t0 (now)
                         shown? (wait-until #(not= h0 (region-bytes d card)))]
                     [(boolean shown?) (- (now) t0)]))
            ;; Typed and then deleted: the field is full at 16 dots, and a key
            ;; after that changes no pixel.
            echoes (vec (concat (for [i (range 10)] (echo #(type! d (str (char (+ 97 i))))))
                                (for [_ (range 10)] (echo #(key! d "BackSpace")))))
            samples (mapv second echoes)]
        (check! (every? first echoes) "every typed and deleted character shows")
        (key! d "Escape")
        (let [burst "The quick brown fox jumps over 13 lazy dogs!"]
          (type! d burst)
          (key! d "Return")
          (check! (wait-until #(some :response (requests d))) "a burst of typing is sent")
          (check! (= burst (:response (first (filter :response (requests d)))))
                  "no key of a 44-key burst is lost or reordered"))
        (sort samples)))))

(println "greeter: a session that fails to start")
(with-greeter {:greetd-env {"FAKE_FAIL_START" "1"}}
  (fn [d g]
    (type! d "hunter2")
    (key! d "Return")
    (check! (wait-until #(= "cancel_session" (:type (last (requests d)))))
            "a refused start_session is cancelled")
    (check! (nil? (exits? g 300)) "the greeter stays up when the session cannot start")))

(with-greeter {:last {:session "segel" :user "engstrand" :started-at (- (now) 3000)}}
  (fn [d g]
    (type! d "hunter2")
    (key! d "Return")
    (check! (= 0 (exits? g 5000)) "after segel ended at once, the next login starts")
    (check! (= ["sway"] (:cmd (last (requests d))))
            "…and it is the fallback session, sway")))

(println "greeter: the config's design tokens")
(with-greeter {:tokens {:color {:danger "#00ff00"}}}
  (fn [d g]
    (let [green [0 255 0]
          before (count-color d card green)]
      (type! d "wrongpass")
      (key! d "Return")
      (check! (wait-until #(> (count-color d card green) (+ before 1500)))
              "an error is drawn in the :danger of the config's :tokens file"))))

(println "greeter: greetd restarts")
(with-greeter {}
  (fn [d g]
    (def card-ink (count-color d card danger))
    (type! d "hunter2")
    (p/destroy-tree (:greetd g))
    (deref (:greetd g) 3000 nil)
    (let [greetd2 (start-greetd d {})]
      (try
        (check! (wait-until #(> (count-color d card danger) (+ card-ink 1500)))
                "the card says greetd went away")
        (Thread/sleep 1500)
        (type! d "hunter2")
        (key! d "Return")
        (check! (= 0 (exits? g 5000)) "logging in works through the new greetd")
        (finally (p/destroy-tree greetd2))))))

(println "greeter: keypress-to-frame inside segel")
(def inside
  (let [d (make-dir {})
        r (p/shell {:extra-env (merge {"XDG_RUNTIME_DIR" (str d "/run") "GREETER_CONFIG" (str d "/greeter.edn")
                                       "XDG_CONFIG_HOME" (str d "/config") "XDG_STATE_HOME" (str d "/state")
                                       "WAYLAND_DISPLAY" "" "SEGEL_SOCKET" ""} fonts)
                    :out :string :err :string :continue true}
                   segel "--headless-eval" (str "(load-file \"" here "/greeter_latency.clj\")"))
        m (some-> (re-find #"\{:samples-us.*\}" (:out r)) edn/read-string)]
    (fs/delete-tree d)
    (check! m "keypress-to-frame measured inside segel")
    (budget! (and m (< (nth (:samples-us m) (quot (count (:samples-us m)) 2)) 34000))
            "a key shows on the next frame or the one after (median under two 60 Hz frames)")
    m))

(let [pct (fn [xs q] (nth xs (min (dec (count xs)) (long (* q (count xs))))))
      us (:samples-us inside)]
  (println (format "timings: ready %d ms; keypress-to-frame in segel median %.1f ms, p95 %.1f ms (n=%d, render p50 %.1f ms); wtype-to-grim median %d ms, p95 %d ms (n=%d, tooling included)"
                   startup (/ (pct us 0.5) 1000.0) (/ (pct us 0.95) 1000.0) (count us) (/ (:render-p50-us inside) 1000.0)
                   (pct echo-ms 0.5) (pct echo-ms 0.95) (count echo-ms))))

(if (seq @failures)
  (do (println (count @failures) "failed") (System/exit 1))
  (println "greeter e2e: all passed"))
