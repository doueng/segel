;; Resize glides (T447): with set-visuals! :resize-ms, a window whose slot
;; changes is drawn on the way from where it was to its new slot, easing out,
;; over that many ms, while its slot (input, configures) is the new one at
;; once; :resize-ms 0 shows a layout at once. Two real clients, headless.
;;   SEGEL_TEST_CLIENT=build/wl_client ./build/segel --headless-eval '(load-file "test/glide_e2e.clj")'
;; GLIDE_OUT=dir also writes a screenshot early in a glide, mid-way and after.
(ns glide-e2e
  (:require [babashka.process :as p]
            [segel.core :as core]
            [segel.main :as vm]))

(def failures (atom []))
(defn check! [ok msg] (when-not ok (swap! failures conj msg) (println "FAIL:" msg)))

(defn pump! [ms]
  (let [end (+ (System/currentTimeMillis) ms)]
    (loop [] (doseq [ev (core/step! 2)] (vm/handle-event! ev)) (when (< (System/currentTimeMillis) end) (recur)))))

(defn pump-until! [pred ms]
  (let [end (+ (System/currentTimeMillis) ms)]
    (loop [] (doseq [ev (core/step! 2)] (vm/handle-event! ev))
      (cond (pred) true (> (System/currentTimeMillis) end) false :else (recur)))))

(defn placed [id] (some #(when (= id (:id %)) %) (core/scene-windows)))
(defn slot [w] [(:x w) (:y w) (:w w) (:h w)])

(defn follow!
  "Pump until window ID is shown in its slot (or MS pass): every distinct
  shown width on the way, with the ms since the start it was first seen."
  [id ms]
  (let [t0 (System/currentTimeMillis)
        out (System/getenv "GLIDE_OUT")]
    (loop [seen [] shots #{}]
      (doseq [ev (core/step! 1)] (vm/handle-event! ev))
      (let [w (placed id)
            dt (- (System/currentTimeMillis) t0)
            sw (nth (:shown w) 2)
            seen (if (= sw (first (peek seen))) seen (conj seen [sw dt]))
            shots (if-let [k (and out (some #(when (and (>= dt %) (not (shots %))) %) [20 60]))]
                    (do (core/screenshot! (str out "/glide-" k "ms.ppm")) (conj shots k))
                    shots)]
        (if (or (= (:shown w) (slot w)) (> dt ms))
          (do (when out (pump! 50) (core/screenshot! (str out "/glide-end.ppm")) (pump! 50))
              {:seen seen :ms dt :done (= (:shown w) (slot w))})
          (recur seen shots))))))

(let [client (or (System/getenv "SEGEL_TEST_CLIENT") "build/wl_client")
      env {"WAYLAND_DISPLAY" (core/socket-name) "SEGEL_SOCKET" (core/ipc-path)}
      cs [(p/process [client "glide" "left" "89b4fa"] {:extra-env env})
          (p/process [client "glide" "right" "a6e3a1"] {:extra-env env})]]
  (try
    (check! (pump-until! #(= 2 (count (vm/windows))) 4000) "two clients map")
    (pump! 300)
    (let [[a b] (sort (map :id (vm/windows)))
          f0 (:frames (vm/perf))]
      (core/set-visuals! {:resize-ms 150})
      (vm/set-layout! [:hsplit {:ratio 0.75} [:win a] [:win b]])
      (let [w0 (:w (placed a))
            _ (check! (pump-until! #(not= w0 (:w (placed a))) 1000) "the new layout shows once its clients drew it")
            {:keys [seen ms done]} (follow! a 1000)
            target (:w (placed a))
            widths (map first seen)
            between (filter #(< (min (first widths) target) % (max (first widths) target)) widths)]
        (println "glide:" (count seen) "steps in" ms "ms:" (pr-str seen))
        (check! done "the glide ends in the slot")
        (check! (>= (count between) 3) (str "the glide draws in-between sizes, saw " (pr-str seen)))
        (check! (apply <= widths) "growing, it never shrinks back")
        (check! (<= 120 ms 400) (str "it takes about :resize-ms (150), took " ms " ms"))
        (check! (= target (:w (placed a))) "the slot was the new one throughout")
        (check! (>= (- (:frames (vm/perf)) f0) 5) "it drew a frame for each step")
        ;; Ease-out itself: src/tests.zig (easeOut, tickMotion).
        (check! (>= (count seen) 6) (str "a frame every refresh or so, saw " (count seen))))
      ;; :resize-ms 0, as :reduce in the motion token: at once.
      (core/set-visuals! {:resize-ms 0})
      (let [w0 (:w (placed a))
            _ (vm/set-layout! [:hsplit {:ratio 0.5} [:win a] [:win b]])
            _ (pump-until! #(not= w0 (:w (placed a))) 1000)
            {:keys [seen]} (follow! a 1000)]
        (check! (<= (count (filter #(< 600 (first %) 1100) seen)) 1)
                (str "with :resize-ms 0 no in-between sizes: " (pr-str seen)))))
    (finally
      (doseq [c cs] (p/destroy-tree c))
      (pump! 200))))

(if (seq @failures)
  (do (println "glide e2e:" (count @failures) "failures") (System/exit 1))
  (println "glide e2e: ok"))
