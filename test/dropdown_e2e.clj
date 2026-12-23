;; The drop-down terminal on a headless segel with real Wayland clients:
;; toggle-dropdown! with none open launches one, which comes down from above
;; the screen to the top half (top-aligned, the tiled width) with a spring
;; that goes a little past and settles, and takes the focus; toggling again
;; slides it back up out of sight, takes it out of the layout and gives the
;; focus back; the same window (no relaunch) comes down again, over a
;; fullscreen window too.
;;   SEGEL_TEST_CLIENT=build/wl_client ./build/segel --headless-eval '(load-file "test/dropdown_e2e.clj")'
;; DROP_OUT=dir also writes screenshots (.ppm) early, mid-way, settled and up.
(load-file "test/patience.clj")
(load-file "test/held_clock.clj")

(ns dropdown-e2e
  (:require [babashka.process :as p]
            [segel.core :as core]
            [segel.held-clock :as clock]
            [segel.main :as vm]
            [segel.patience :as patience]
            [segel.state :as state]))

(def failures (atom []))
(defn check! [ok msg] (println (if ok "  ok  " "  FAIL") msg) (when-not ok (swap! failures conj msg)))

;; One step of segel.main/main's loop: events, then the drop-down's release.
(defn step! [n] (doseq [ev (core/step! n)] (vm/handle-event! ev)) (vm/release-dropdown!))

(defn pump! [ms] (patience/for-ms #(step! 2) ms))

(defn pump-until! [pred] (patience/until #(step! 2) pred))

(defn placed [id] (some #(when (= id (:id %)) %) (core/scene-windows)))
(defn focused [] (:focused @vm/wm))

(defn follow!
  "Tick while the drop-down ID slides: every distinct drawn [x y w h] with the
  ms since the start, until it is drawn at Y (or gone) or MS pass. TAG names
  the screenshots."
  [id y ms tag]
  (let [out (System/getenv "DROP_OUT")]
    (loop [dt clock/refresh-ms seen [] shots #{}]
      (clock/tick! #(step! 1))
      (let [w (placed id)
            sh (:shown w)
            moved (not= sh (second (peek seen)))
            seen (if (and w moved) (conj seen [dt sh]) seen)
            shots (if-let [k (and out w (some #(when (and (>= dt %) (not (shots %))) %) [40 120 220]))]
                    (do (core/screenshot! (str out "/drop-" tag "-" k "ms.ppm")) (conj shots k))
                    shots)]
        ;; Past its overshoot (passing Y on the way does not end it).
        (if (or (nil? w) (> dt ms) (and (> dt 250) (= y (second sh))))
          (do (when out (core/screenshot! (str out "/drop-" tag "-end.ppm")))
              {:seen seen :ms dt})
          (recur (+ dt clock/refresh-ms) seen shots))))))

(defn shows!
  "Wait, with the clock still, until the layout with the drop-down ID in it shows."
  [id]
  (and (pump-until! #(placed id)) (clock/flipped #(step! 2))))

(defn leaves!
  "Tick until the drop-down ID is out of the layout."
  [id]
  (patience/until #(clock/tick! (fn [] (step! 2))) #(nil? (placed id))))

(let [client (or (System/getenv "SEGEL_TEST_CLIENT") "build/wl_client")
      env {"WAYLAND_DISPLAY" (core/socket-name) "SEGEL_SOCKET" (core/ipc-path)}
      launches (atom [])
      [vw vh] (core/output-size)
      cs [(p/process [client "dev.engstrand.Test" "below" "89b4fa"] {:extra-env env})]]
  (try
    (check! (pump-until! #(= 1 (count (vm/windows)))) "an ordinary window maps")
    (pump! 300)
    (let [a (:id (first (vm/windows)))]
      (vm/set-dropdown! {:class "^dev\\.engstrand\\.Kaj\\.drop$" :ms 360
                         :launch #(swap! launches conj (p/process [client "dev.engstrand.Kaj.drop" "drop" "f38ba8"] {:extra-env env}))})
      (check! (= a (focused)) "the ordinary window has the focus")
      (clock/hold!)
      ;; Cmd+P with no drop-down: it launches one, which comes down as it maps.
      (vm/toggle-dropdown!)
      (check! (= 1 (count @launches)) "the first toggle launches the drop-down's program")
      (check! (pump-until! #(:shown (vm/dropdown))) "it maps and comes down")
      (let [d (peek (:ids (vm/dropdown)))
            slot-h (Math/round (* vh 0.5))
            _ (check! (shows! d) "its first layout shows")
            {:keys [seen ms]} (follow! d 0 1500 "down")
            ys (map (comp second second) seen)
            w (placed d)]
        (println "  down:" (count seen) "frames in" ms "ms, y:" (pr-str (take 40 ys)))
        (check! (= d (focused)) "the drop-down has the focus")
        (check! (and (= 0 (:y w)) (= slot-h (:h w)) (= 9 (:x w)) (= (- vw 18) (:w w)))
                (str "top-aligned, half the height, the tiled width: " (pr-str (select-keys w [:x :y :w :h]))))
        (check! (= d (:id (last (core/scene-windows)))) "drawn over everything")
        (check! (< (first ys) (- (quot slot-h 2))) (str "it starts above the screen (y " (first ys) ")"))
        (check! (some pos? ys) "it goes a little past its slot (the bubble)")
        (check! (<= (apply max ys) (* 0.09 slot-h)) (str "but only a little: " (apply max ys)))
        (check! (= (:shown w) [(:x w) (:y w) (:w w) (:h w)]) "it settles exactly in its slot")
        (check! (>= (count seen) 8) (str "a frame every refresh or so: " (count seen)))
        (check! (<= 250 ms (+ 360 (* 2 clock/refresh-ms))) (str "about :drop-ms (360) long: " ms " ms"))
        ;; Cmd+P again: up and out of sight, then out of the layout, focus back.
        (vm/toggle-dropdown!)
        (check! (= a (focused)) "the focus goes back to the window it came down over")
        (let [{:keys [seen]} (follow! d (- slot-h) 1500 "up")
              ys (map (comp second second) seen)]
          (println "  up:" (count seen) "frames, y:" (pr-str (take 40 ys)))
          (check! (<= (last ys) (- slot-h)) (str "it ends out of sight (y " (last ys) ")")))
        (check! (leaves! d) "then it leaves the layout")
        (check! (some #(= d (:id %)) (state/hidden-placements @vm/wm)) "and is sized ahead out of sight")
        ;; Down again over a fullscreen window: the same window, no relaunch.
        (vm/toggle-fullscreen!)
        (check! (clock/flipped #(step! 2)) "the fullscreen layout shows")
        (vm/toggle-dropdown!)
        (check! (pump-until! #(= 0 (:y (placed d)))) "the same window comes down again")
        (check! (shows! d) "its layout shows")
        (clock/for-ms #(step! 2) 500)
        (check! (= 1 (count @launches)) "without starting another")
        (check! (= d (:id (last (core/scene-windows)))) "over the fullscreen window")
        (check! (:fullscreen (placed a)) "which stays fullscreen under it")
        (when-let [out (System/getenv "DROP_OUT")] (core/screenshot! (str out "/drop-over-fullscreen.ppm")))
        (vm/toggle-dropdown!)
        (check! (leaves! d) "and goes up again")
        (check! (= a (focused)) "giving the focus back to the fullscreen window")))
    (finally
      (doseq [c (concat cs @launches)] (p/destroy-tree c))
      (pump! 200))))

(if (seq @failures)
  (do (println "drop-down e2e:" (count @failures) "failures") (System/exit 1))
  (println "drop-down e2e: ok"))
