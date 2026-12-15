#!/usr/bin/env snabb
;; Video playback cost in the running segel session, with the video on the
;; overlay plane and composed (set-video-plane!), T477. For each clip (1080p,
;; 4K H.264, decoded by AVD through VA-API) and window mode (tiled, full
;; screen) it plays mpv --vo=dmabuf-wayland, lets it settle, then samples for
;; SECONDS: segel's composed frames, plane frames and GPU time per composed
;; frame (perf), the SMC's total system and heatpipe (SoC) power, and mpv's
;; dropped frames (40 s clips, so the sample never spans a loop, which resets
;; mpv's counter). Prints a table and writes EDN to OUT.
;;
;;   bb test/video_power.bb [OUT] [SECONDS]
;;
;; Needs the session's segel (SEGEL_SOCKET, WAYLAND_DISPLAY) and plays on
;; the screen. VIDEO_POWER_CLIPS=1080 limits the clips; VIDEO_POWER_MODES=fs
;; the modes; VIDEO_POWER_REPEAT=N alternates off and on N times.
(require '[babashka.fs :as fs]
         '[babashka.process :as p]
         '[clojure.edn :as edn]
         '[clojure.string :as str])

(def out (or (first *command-line-args*) "/tmp/video-power.edn"))
(def seconds (parse-long (or (second *command-line-args*) "20")))
(def run-dir (str (System/getenv "XDG_RUNTIME_DIR")))
(def env (merge (into {} (System/getenv))
                {"SEGEL_SOCKET" (or (System/getenv "SEGEL_SOCKET") (str run-dir "/segel-wayland-0.sock"))
                 "WAYLAND_DISPLAY" (or (System/getenv "WAYLAND_DISPLAY") "wayland-0")}))

(defn ctl [form]
  (let [r (p/shell {:env env :out :string :err :string :continue true} "segel" "ctl" (pr-str form))]
    (when-not (zero? (:exit r)) (throw (ex-info (str "segel ctl: " (:err r) (:out r)) {})))
    (edn/read-string (:out r))))

(defn perf []
  (select-keys (ctl '(segel.core/perf))
               [:frames :gpu-frames :gpu-p50-us :gpu-p99-us :video-plane :video-plane-rejected :direct-scanout]))

(def hwmon
  "label -> input file of the SMC's power sensors (microwatts)."
  (into {} (for [d (map fs/real-path (fs/list-dir "/sys/class/hwmon"))
                 :when (= "macsmc_hwmon" (str/trim (slurp (str d "/name"))))
                 l (fs/list-dir d)
                 :when (re-matches #"power\d+_label" (str (fs/file-name l)))]
             [(str/trim (slurp (str l))) (str/replace (str l) "_label" "_input")])))

(defn watts [label]
  (when-let [f (hwmon label)] (/ (parse-long (str/trim (slurp f))) 1e6)))

(defn clip! [dir h]
  (let [w ({1080 1920 2160 3840} h) f (str dir "/clip40-" h ".mp4")]
    (when-not (fs/exists? f)
      (println "encoding" f)
      (p/shell "guix" "shell" "ffmpeg" "--" "ffmpeg" "-y" "-loglevel" "error" "-f" "lavfi"
               "-i" (str "testsrc2=size=" w "x" h ":rate=30:duration=40")
               "-c:v" "libx264" "-preset" "veryfast" "-pix_fmt" "yuv420p" f))
    f))

(defn mpv-prop [sock prop]
  (let [r (p/shell {:out :string :err :string :continue true :in (str "{\"command\":[\"get_property\",\"" prop "\"]}\n")}
                   "guix" "shell" "socat" "--" "socat" "-t" "1" "-" (str "UNIX-CONNECT:" sock))
        m (re-find #"\"data\":(-?[0-9.]+)" (:out r))]
    (some-> m second parse-double)))

(defn measure [file mode plane?]
  (ctl (list 'segel.core/set-video-plane! plane?))
  (let [sock (str (fs/create-temp-file {:prefix "mpv-ipc"}))
        _ (fs/delete sock)
        proc (p/process {:env env :out :string :err :string}
                        "guix" "shell" "mpv" "--" "mpv" "--no-config" "--really-quiet" "--vo=dmabuf-wayland"
                        "--hwdec=vaapi" "--loop=inf" "--no-audio" (str "--input-ipc-server=" sock)
                        file)]
    (try
      ;; segel tiles mpv's early --fs request; full screen it by hand.
      (Thread/sleep 3000)
      (when (= mode :fs)
        (ctl '(when-let [id (some #(when (= "mpv" (:class %)) (:id %)) (segel.main/windows))]
                (swap! segel.main/wm segel.state/set-fullscreen id true)
                (segel.main/sync-scene!))))
      (Thread/sleep 4000)
      (ctl '(segel.core/reset-gpu-times!))
      (let [p0 (perf) d0 (mpv-prop sock "frame-drop-count") t0 (System/nanoTime)
            samples (loop [acc [] n (* 2 seconds)]
                      (if (zero? n) acc
                          (do (Thread/sleep 500)
                              (recur (conj acc [(watts "Total System Power") (watts "Heatpipe Power")]) (dec n)))))
            p1 (perf) d1 (mpv-prop sock "frame-drop-count")
            dt (/ (- (System/nanoTime) t0) 1e9)
            avg (fn [i] (let [xs (keep #(nth % i) samples)] (when (seq xs) (/ (reduce + xs) (count xs)))))
            plane-frames (- (:video-plane p1 0) (:video-plane p0 0))
            ;; :frames counts every commit; the plane's own are not composed.
            composed (- (:frames p1) (:frames p0) plane-frames)]
        {:clip (fs/file-name file) :mode mode :plane plane? :seconds dt
         :composed-per-s (/ composed dt)
         :plane-per-s (/ plane-frames dt)
         :refused (- (:video-plane-rejected p1 0) (:video-plane-rejected p0 0))
         :gpu-p50-us (:gpu-p50-us p1)
         :gpu-busy-pct (/ (* composed (:gpu-p50-us p1 0)) (* dt 1e4))
         :system-w (avg 0) :soc-w (avg 1)
         :dropped (when (and d0 d1) (- d1 d0))
         :mpv-alive (p/alive? proc)})
      (finally
        (p/destroy-tree proc)
        (ctl '(segel.core/set-video-plane! true))
        (Thread/sleep 1500)))))

(let [dir (str (fs/create-dirs "/tmp/video-power"))
      heights (if (= "1080" (System/getenv "VIDEO_POWER_CLIPS")) [1080] [1080 2160])
      modes (case (System/getenv "VIDEO_POWER_MODES") "fs" [:fs] "tiled" [:tiled] [:tiled :fs])
      repeat (parse-long (or (System/getenv "VIDEO_POWER_REPEAT") "1"))
      rows (vec (for [h heights :let [f (clip! dir h)] m modes _ (range repeat) plane? [false true]]
                  (let [r (measure f m plane?)] (prn r) r)))]
  (spit out (with-out-str (clojure.pprint/pprint rows)))
  (println (format "%-14s %-6s %-6s %9s %9s %8s %8s %8s %8s %7s" "clip" "mode" "plane" "composed/s" "plane/s" "gpu-p50" "gpu%" "system W" "SoC W" "dropped"))
  (doseq [r rows]
    (println (format "%-14s %-6s %-6s %9.1f %9.1f %8d %8.1f %8.2f %8.2f %7s" (:clip r) (name (:mode r)) (str (:plane r))
                     (double (:composed-per-s r)) (double (:plane-per-s r)) (or (:gpu-p50-us r) 0) (double (:gpu-busy-pct r))
                     (double (or (:system-w r) 0)) (double (or (:soc-w r) 0)) (str (:dropped r)))))
  (println "wrote" out))
