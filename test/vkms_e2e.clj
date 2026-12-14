(ns vkms-e2e
  "segel on a real DRM card, vkms, which test/vkms_e2e.bb picks and points
  wlroots at (segel --drm-eval). The headless and nested backends have no
  KMS planes, so only here do these paths run:
    1. dmabuf feedback: a fullscreen window gets a scanout tranche, whose
       XRGB8888 modifiers are what the card's primary plane takes (LINEAR on
       vkms), and the client reallocates in it.
    2. Direct scanout: the client's dma-buf goes on the primary plane with no
       composition, frame after frame.
       3. Overlay plane: with no cursor plane (vkms.enable_cursor=0, as on the
       Apple DCP), the client's dma-buf cursor goes on the overlay plane and
       the window stays directly scanned out. Only when VKMS_OVERLAY=1.
    4. Video plane (T477): an NV12 video subsurface (VKMS_VIDEO_CMD, mpv
       --vo=dmabuf-wayland) goes on the overlay plane, its frames plane-only."
  (:require [babashka.fs :as fs]
            [babashka.process :as p]
            [clojure.string :as str]
            [segel.core :as core]
            [segel.main :as vm]))

(defn fail! [& msg]
  (throw (ex-info (str "VKMS E2E FAILED: " (str/join " " msg)) {})))

(defn pump-until! [pred timeout-ms]
  (let [deadline (+ (System/currentTimeMillis) timeout-ms)]
    (loop []
      (doseq [ev (core/step! 5)] (vm/handle-event! ev))
      (or (pred)
          (when (< (System/currentTimeMillis) deadline) (recur))))))

(defn counter [k] (get (core/perf) k 0))

(defn grows! [k by timeout-ms what]
  (let [k0 (counter k)]
    (when-not (pump-until! #(>= (counter k) (+ k0 by)) timeout-ms)
      (fail! what (str "(" k " went from " k0 " to " (counter k) ")")))))

(defn run! []
  (let [client (or (System/getenv "SEGEL_DMABUF_CLIENT") "build/dmabuf_client")
        overlay? (= "1" (System/getenv "VKMS_OVERLAY"))
        log (str (fs/create-temp-file {:prefix "segel-dmabuf-" :suffix ".log"}))
        lines #(str/split-lines (slurp log))
        line #(first (filter (fn [l] (re-find % l)) (lines)))
        env {"WAYLAND_DISPLAY" (core/socket-name) "SEGEL_SOCKET" (core/ipc-path)}
        proc (p/process [client "a6e3a1"] {:extra-env env :out (java.io.File. log) :err :inherit})]
    (println "INFO output" (pr-str (core/output-size)))
    (try
      (when-not (pump-until! #(= 1 (count (vm/windows))) 5000)
        (fail! "the dmabuf client did not map; its output:" (pr-str (lines))))
      (when-let [err (line #"^error")] (fail! "dmabuf client:" err))

      ;; 1. dmabuf feedback with a scanout tranche, and a buffer in its modifier.
      (when-not (pump-until! #(pos? (counter :dmabuf-feedback)) 5000)
        (fail! "segel sent no scanout feedback to the fullscreen window"))
      (when-not (pump-until! #(line #"^scanout-tranche") 3000)
        (fail! "the client got no scanout tranche:" (pr-str (lines))))
      ;; The card's primary plane modifiers (drm_info, via test/vkms_e2e.bb), else
      ;; LINEAR, the only one vkms planes take.
      (let [mods (some-> (line #"^scanout-tranche") (->> (re-find #"xrgb8888=(\S*)")) second (str/split #",") set)
            want (set (str/split (or (not-empty (System/getenv "VKMS_PRIMARY_MODIFIERS")) "0x0") #","))]
        (when-not (and (seq mods) (every? want mods))
          (fail! "the scanout tranche should offer XRGB8888 in the primary plane's modifiers" (pr-str want) "; got" (pr-str mods)))
        (when-not (pump-until! #(line #"^buffer .*scanout=1") 3000)
          (fail! "the client did not reallocate from the scanout tranche:" (pr-str (lines))))
        (let [m (some->> (line #"^buffer .*scanout=1") (re-find #"modifier=0x0*([0-9a-f]+)") second (str "0x"))]
          (when-not (contains? mods m)
            (fail! "the client's buffer modifier" m "is not in the scanout tranche" (pr-str mods)))))
      (println "INFO" (line #"^scanout-tranche") "|" (last (filter #(str/starts-with? % "buffer") (lines))))

      ;; 2. Direct scanout: the client's frames reach the primary plane uncomposited.
      (grows! :direct-scanout 20 5000 "direct scanout did not engage for the fullscreen dma-buf window")

      ;; 3. The dma-buf cursor on the overlay plane, scanout kept.
      (if (or (not overlay?) (= "1" (System/getenv "VKMS_SKIP_CURSOR")))
        (println "SKIPPED overlay: vkms was loaded without enable_overlay=1 or with a cursor plane, or VKMS_SKIP_CURSOR=1")
        (let [[w h] (core/output-size)]
          (core/inject-pointer! (/ w 2.0) (/ h 2.0))
          (when-not (pump-until! #(line #"^cursor set") 3000)
            (fail! "the pointer entered but the client set no cursor:" (pr-str (lines))))
          (let [o0 (counter :overlay-frames)
                deadline (+ (System/currentTimeMillis) 5000)]
            (loop [i 0]
              (core/inject-pointer! (+ (/ w 4.0) (mod (* 7 i) (/ w 2))) (/ h 2.0))
              (pump-until! (constantly false) 20)
              (when (and (< (counter :overlay-frames) (+ o0 10)) (< (System/currentTimeMillis) deadline))
                (recur (inc i))))
            (when (< (counter :overlay-frames) (+ o0 10))
              (fail! "the cursor did not go on the overlay plane (overlay-frames went from" o0 "to" (str (counter :overlay-frames) ")"))))))

      ;; 4. A video subsurface (T477): mpv --vo=dmabuf-wayland hands its NV12
      ;; dma-buf to segel in a subsurface, which goes on the overlay plane with
      ;; the rest composed on the primary; its frames then update only the plane.
      (if-let [cmd (and overlay? (not-empty (System/getenv "VKMS_VIDEO_CMD")))]
        (do (p/destroy-tree proc)
            (when-not (pump-until! #(empty? (vm/windows)) 5000) (fail! "the dmabuf client did not go away"))
            (let [vlog (str (fs/create-temp-file {:prefix "segel-video-" :suffix ".log"}))
                  video (p/process ["bash" "-c" cmd] {:extra-env env :out (java.io.File. vlog) :err (java.io.File. vlog)})]
              (try
                (when-not (pump-until! #(= 1 (count (vm/windows))) 15000)
                  (fail! "the video player did not map; its output:" (slurp vlog)))
                (grows! :video-plane 20 10000 (str "the NV12 video subsurface did not go on the overlay plane; the player said: " (slurp vlog)))
                ;; Video-only frames are plane updates: no composed frame each.
                (let [f0 (counter :frames) v0 (counter :video-plane) d0 (counter :direct-scanout)]
                  (pump-until! (constantly false) 2000)
                  (println "INFO video: frames" (- (counter :frames) f0) "on the plane" (- (counter :video-plane) v0)
                           "plane-only" (- (counter :direct-scanout) d0) "rejected" (counter :video-plane-rejected))
                  (when (< (- (counter :direct-scanout) d0) 10)
                    (fail! "the video's frames were composed, not plane-only updates")))
                (finally (p/destroy-tree video)))))
        (println "SKIPPED video plane: no overlay plane or no VKMS_VIDEO_CMD (test/vkms_e2e.bb sets it when mpv and an H.264 decoder are there)"))

      (println "PASS vkms DRM E2E" (pr-str (select-keys (core/perf) [:frames :direct-scanout :dmabuf-feedback :overlay-frames :video-plane :video-plane-rejected])))
      (finally
        (p/destroy-tree proc)))))

(run!)
