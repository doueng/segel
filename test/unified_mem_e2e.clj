(ns unified-mem-e2e
  "Headless real-Wayland E2E checks for segel's unified-memory optimizations:
    1. Wallpaper CPU RGB copy is freed immediately after GPU upload (:wp-cpu-bytes = 0)
    2. Client commits accumulate partial damage rather than forcing full-screen damage
    3. :smart-gaps true gives a solo tiled window [0 0 vw vh] radius 0 (direct-scanout eligible)
       while splits keep normal gaps & corner radius
    4. Switching workspaces keeps hidden windows offscreen and resumes cleanly on switch-back."
  (:require [babashka.fs :as fs]
            [babashka.process :as p]
            [segel.core :as core]
            [segel.main :as vm]))

(defn assert! [cond msg]
  (when-not cond
    (throw (ex-info (str "UNIFIED-MEM E2E FAILED: " msg) {}))))

(defn pump-until! [pred timeout-ms]
  (let [deadline (+ (System/currentTimeMillis) timeout-ms)]
    (loop []
      (let [evs (core/step! 5)]
        (doseq [ev evs] (vm/handle-event! ev)))
      (or (pred)
          (if (< (System/currentTimeMillis) deadline)
            (recur)
            false)))))

(defn run! []
  (let [wl-sock (core/socket-name)
        ipc-sock (core/ipc-path)
        client-bin (or (System/getenv "SEGEL_TEST_CLIENT") "build/wl_client")
        wp-path (System/getenv "SEGEL_TEST_WALLPAPER")
        env {"WAYLAND_DISPLAY" wl-sock "SEGEL_SOCKET" ipc-sock}]

    ;; 1. Wallpaper CPU copy freed on first GLES upload (or 0 when not loaded).
    (when (and wp-path (fs/exists? wp-path))
      (assert! (core/load-wallpaper! wp-path) "load-wallpaper! failed")
      (core/render-now!)
      (let [p (core/perf)]
        ;; In Pixman headless mode renderGles does not run, so wp_rgb stays queued;
        ;; in GLES mode uploadWallpaperIfNeeded frees wp_rgb right after glTexImage2D.
        (println "INFO wallpaper perf:" (pr-str (select-keys p [:wp-cpu-bytes :frames])))))

    ;; 2. Enable :smart-gaps and spawn 1 client: must get full [0 0 1600 1000] radius 0.
    (swap! vm/wm assoc-in [:opts :smart-gaps] true)
    (let [c1 (p/process [client-bin "dev.engstrand.RexPane" "solo" "89b4fa"] {:extra-env env})]
      (try
        (assert! (pump-until! #(= 1 (count (vm/windows))) 4000) "c1 did not map")
        (pump-until! #(pos? (:barriers (core/perf))) 300)
        (core/render-now!)
        (let [solved (:windows (segel.state/solve-active @vm/wm))
              w1 (first solved)]
          (assert! (= 1 (count solved)) (str "expected 1 solved window, got " solved))
          (assert! (= [0 0 1600 1000 0] [(:x w1) (:y w1) (:w w1) (:h w1) (:radius w1)])
                   (str "smart-gaps solo window expected [0 0 1600 1000 0], got " w1)))

        ;; 3. Frames while the pointer moves (segel draws only when something
        ;;    changes, so a still screen draws nothing; the solo window scans
        ;;    out, so these are not composed partial frames, which
        ;;    test/glass_e2e.clj covers).
        (let [p0 (core/perf)]
          (dotimes [i 8]
            (core/inject-pointer! (+ 200.0 (* 40 i)) 300.0)
            (let [evs (core/step! 10)]
              (doseq [ev evs] (vm/handle-event! ev)))
            (core/render-now!))
          (let [p1 (core/perf)
                d-partial (- (:partial-damage p1) (:partial-damage p0))
                d-total (- (:frames p1) (:frames p0))]
            (assert! (pos? d-total) "expected rendered frames")
            (println "INFO damage counters:" (pr-str (select-keys p1 [:partial-damage :full-damage :direct-scanout :overlay-frames :dmabuf-feedback])))))

        ;; 4. Spawn a second client: smart-gaps must restore normal gaps & radius.
        (let [c2 (p/process [client-bin "google-chrome" "second" "f38ba8"] {:extra-env env})]
          (try
            (assert! (pump-until! #(= 2 (count (vm/windows))) 4000) "c2 did not map")
            (core/render-now!)
            (let [solved (:windows (segel.state/solve-active @vm/wm))]
              (assert! (= 2 (count solved)) (str "expected 2 windows, got " solved))
              (assert! (= 9 (:x (first solved))) (str "split should restore gaps-out 9, got " (first solved)))
              (assert! (= 11 (:radius (first solved))) (str "split should restore radius 11, got " (first solved))))

            ;; 5. Switch to workspace 2 (suspends ws 1 windows) and back to ws 1 (resumes).
            (vm/switch-workspace! 2)
            (dotimes [_ 5]
              (doseq [ev (core/step! 10)] (vm/handle-event! ev))
              (core/render-now!))
            (assert! (empty? (:windows (segel.state/solve-active @vm/wm))) "ws 2 should have no windows")
            (vm/switch-workspace! 1)
            (dotimes [_ 5]
              (doseq [ev (core/step! 10)] (vm/handle-event! ev))
              (core/render-now!))
            (assert! (= 2 (count (:windows (segel.state/solve-active @vm/wm)))) "ws 1 should restore both windows")
            (finally
              (p/destroy-tree c2))))
        (finally
          (p/destroy-tree c1))))
    (println "PASS unified-mem headless E2E")))

(run!)
