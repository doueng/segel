;; Liquid Glass and damage-limited redraws (T403), headless at 2560x1600 @ 1.6
;; with real Ghostty windows (skipped without ghostty) and test/popup_client.c.
;;
;; 1. The damage property: from a seed, random actions (type into a window,
;;    move the pointer, the palette, notifications, the OSD, float toggles,
;;    workspace switches, a right-click menu on a glass window, a floating
;;    glass window typed into, glass turned off and on) while every composed
;;    frame is compared with a full redraw that rebuilds every glass blur
;;    (set-damage-check!). No frame may differ by a single pixel. A failure
;;    prints the seed and the actions so far; SEGEL_DAMAGE_DUMP=dir keeps the
;;    two pictures. GLASS_SEEDS (default 3) runs, GLASS_STEPS (60) actions each.
;; 2. The rules: a catch-all {:glass true}, the Chrome opt-out after it and a
;;    per-class map; a fullscreen window never gets glass.
;; 3. The caches and the budget: the wallpaper blur is built once; typing in
;;    the floating glass window reuses its live blur; typing into four glass
;;    windows and the floating one at a 60 Hz pace stays within 2 ms of GPU
;;    at the median, and glass adds at most 1 ms to a typing frame or a full
;;    redraw (GL_EXT_disjoint_timer_query); idle, segel draws no frame at all.
;; 4. The rim is a light catch: it peaks at the top-left corner and fades
;;    along the top and left edges, not a white outline.
;;
;;   SEGEL_BIN=build/segel ./build/segel --headless-eval '(load-file "test/glass_e2e.clj")'
(load-file "test/patience.clj")
(load-file "test/scratch.clj")

(ns glass-e2e
  (:require [babashka.fs :as fs]
            [babashka.process :as p]
            [clojure.string :as str]
            [segel.core :as core]
            [segel.default :as defaults]
            [segel.main :as vm]
            [segel.patience :as patience]
            [segel.scratch :as scratch]))

(def out-dir (scratch/dir "GLASS_OUT"))
(def popup-bin (or (System/getenv "POPUP_CLIENT") "build/popup_client"))
(alter-var-root #'defaults/spawn! (constantly (fn [& _] nil)))

(defn step! [] (doseq [ev (core/step! 2)] (vm/handle-event! ev)))

(defn pump! [ms] (patience/for-ms step! ms))

(defn fail! [& msg]
  (println "GLASS FAIL:" (apply str msg))
  (System/exit 1))

(defn assert! [ok & msg] (when-not ok (apply fail! msg)))
;; Timing budgets fail on a machine loaded by other work (T436), so they gate
;; only under SEGEL_PERF=1 (./check.sh perf); otherwise a miss is printed.
(defn budget! [ok & msg]
  (if (= "1" (System/getenv "SEGEL_PERF"))
    (apply assert! ok msg)
    (when-not ok (println (apply str "over budget, not gated (./check.sh perf gates it): " msg)))))

(when-not (and (fs/which "ghostty") (fs/which "wtype"))
  (println "SKIPPED: ghostty or wtype not on PATH")
  (System/exit 0))

;; A hermetic wallpaper with detail at every scale, so a blur that is wrong
;; anywhere shows.
(def wallpaper
  (let [ppm (str out-dir "/wp.ppm") jpg (str out-dir "/wp.jpg") w 1280 h 800
        px (byte-array (* w h 3))]
    (dotimes [y h]
      (dotimes [x w]
        (let [i (* 3 (+ x (* y w)))
              v (fn [k] (unchecked-byte (int (+ 128 (* 120 (Math/sin (+ (* x k 0.013) (* y 0.021) (* k 1.7))))))))]
          (aset px i (v 1)) (aset px (+ i 1) (v 2)) (aset px (+ i 2) (if (zero? (mod (quot x 40) 2)) (unchecked-byte 200) (v 3))))))
    (with-open [o (java.io.FileOutputStream. ppm)]
      (.write o (.getBytes (str "P6\n" w " " h "\n255\n")))
      (.write o px))
    (p/shell {:out jpg} "cjpeg" "-quality" "90" ppm)
    jpg))

(def env {"WAYLAND_DISPLAY" (core/socket-name) "SEGEL_SOCKET" (core/ipc-path) "PS1" "$ "})
(def procs (atom []))

(defn term!
  "Open a translucent Ghostty titled TITLE with class KLASS; its window id."
  [title klass]
  (let [n (count (vm/windows))]
    (swap! procs conj
           (p/process ["ghostty" "--config-default-files=false" "--gtk-single-instance=false"
                       "--window-decoration=none" "--resize-overlay=never" "--background-opacity=0.55"
                       ;; A blinking cursor is real damage; idle must be still.
                       "--cursor-style-blink=false"
                       "--background=#1e1e2e" "--foreground=#cdd6f4" "--font-size=11"
                       (str "--title=" title) (str "--class=" klass)
                       "-e" "sh" "-c" "printf 'glass test\\n'; exec sleep 3600"]
                      {:extra-env env :out :discard :err :discard}))
    (loop [i 0]
      (pump! 100)
      (when (and (< i 150) (<= (count (vm/windows)) n)) (recur (inc i))))
    (pump! 1200)
    (some #(when (= title (:title %)) (:id %)) (vm/windows))))

(defn popup-client! []
  (let [log (str out-dir "/popup.log")]
    (spit log "")
    (swap! procs conj (p/process [popup-bin log "glass-menu"] {:extra-env env :err :inherit}))
    (loop [i 0]
      (pump! 100)
      (when (and (< i 100) (not (some #(= "glass-menu" (:title %)) (vm/windows)))) (recur (inc i))))
    (pump! 500)
    (some #(when (= "glass-menu" (:title %)) (:id %)) (vm/windows))))

(defn shot!
  "Screenshot to OUT-DIR/NAME.ppm (the after pictures in docs/glass.html)."
  [name]
  (pump! 300)
  (core/screenshot! (str out-dir "/" name ".ppm"))
  (core/render-now!)
  (pump! 200))

(defn rect-of [id] (some #(when (= id (:id %)) %) (core/scene-windows)))
(defn type!
  "Type N characters into the focused window through segel's virtual
  keyboard (wtype), one every 17 ms, a 60 Hz pace."
  [n]
  (let [pr (p/process ["wtype" "-d" "17" (apply str (repeat n "a"))] {:extra-env env :out :discard :err :inherit})]
    (loop [i 0]
      (pump! 20)
      (when (and (< i 500) (p/alive? pr)) (recur (inc i))))
    (pump! 60)))

;; ---------------------------------------------------------------------------
;; 2. The rules, as in ~/.config/segel/init.clj.
(core/set-visuals! {:blur true :radius 11.0 :glass true :glass-layers true})
(assert! (core/load-wallpaper! wallpaper) "load-wallpaper! failed")
(vm/set-rule! {:name "glass-all" :glass true})
;; Chrome opts out by class in init.clj; GTK will not take google-chrome as a
;; Ghostty class, so the stand-in matches by title (segel.state's rule tests
;; cover classes).
(vm/set-rule! {:name "chrome-opaque" :title "^chrome stand-in" :glass false})
(vm/set-rule! {:name "popup" :class "^dev\\.engstrand\\.VarvPopup$" :float true :w 760 :h 300 :center true
               :glass {:tint-alpha 0.2 :bezel 28}})

(def a (term! "term a" "com.mitchellh.ghostty"))
(def b (term! "term b" "com.mitchellh.ghostty"))
(def chrome (term! "chrome stand-in" "google-chrome"))
(assert! (and a b chrome) "terminals did not map")
(let [glass-of #(get-in @vm/wm [:windows % :glass])]
  (assert! (true? (glass-of a)) "catch-all rule: no glass on a terminal")
  (assert! (false? (glass-of chrome)) "the Chrome opt-out after the catch-all lost: " (glass-of chrome)))
(def pop (term! "varv popup" "dev.engstrand.VarvPopup"))
(assert! (= {:tint-alpha 0.2 :bezel 28} (get-in @vm/wm [:windows pop :glass])) "per-class glass map lost")
(assert! (:floating (rect-of pop)) "the popup did not float")
(def menu-win (popup-client!))
(println "windows" {:a a :b b :chrome chrome :pop pop :menu menu-win})

;; ---------------------------------------------------------------------------
;; 3. Caches and budget, before the damage check doubles every frame.
(vm/focus! a)
(pump! 400)
(let [p0 (vm/perf)]
  (type! 30)
  (pump! 300)
  (let [p1 (vm/perf) d (fn [k] (- (k p1) (k p0)))
        frames (d :frames) px-per (quot (d :repaint-px) (max 1 frames))]
    (shot! "tiled-typed")
    (println "TILED TYPING" {:frames frames :repaint-px-per-frame px-per :glass-bg (d :glass-bg)})
    (assert! (zero? (d :glass-bg)) "typing rebuilt the wallpaper blur")
    ;; Ghostty (GTK 4's GL renderer) damages its whole window each frame, and
    ;; a frame repaints one box around what its buffer missed (2-3 frames), so
    ;; a typing frame repaints about that window, not the screen.
    (assert! (< px-per (* 0.8 2560 1600)) "a typing frame repainted " px-per " px, near the whole screen")))
(assert! (<= 1 (:glass-bg (vm/perf)) 3) "wallpaper blur built " (:glass-bg (vm/perf)) " times")

(vm/focus! pop)
(pump! 1000)
(println "seat focus" (:seat-focus (vm/perf)) "pop" pop (rect-of pop))
(let [p0 (vm/perf)]
  (type! 30)
  (pump! 300)
  (let [p1 (vm/perf) d (fn [k] (- (k p1) (k p0)))]
    (println "POPUP TYPING" {:frames (d :frames) :live-builds (d :glass-live) :reused (d :glass-reused)
                              :full (d :full-damage) :partial (d :partial-damage) :px (d :repaint-px)})
    ;; Its own frames never rebuild it; only the windows under it redrawing do.
    (assert! (>= (d :glass-reused) (* 3 (d :glass-live))) "typing in the floating glass window rebuilt its blur "
             (d :glass-live) " times and reused it " (d :glass-reused))))

;; Idle: segel draws no frame without a cause. Ghostty redraws its windows
;; on its own every ~600 ms (WAYLAND_DEBUG shows nothing from segel before
;; those commits), and segel must draw them, so the gate is that frames never
;; outnumber the clients' damaging commits.
(pump! 3000)
(let [p0 (vm/perf)]
  (pump! 3000)
  (let [p1 (vm/perf) frames (- (:frames p1) (:frames p0)) commits (- (:client-commits p1) (:client-commits p0))]
    (println "IDLE" {:frames frames :client-commits commits})
    (assert! (<= frames commits) "idle segel drew " frames " frames for " commits " client commits")))

;; Four tiled glass windows and the floating one, typed into at 60 Hz.
(def c (term! "term c" "com.mitchellh.ghostty"))
(def d (term! "term d" "com.mitchellh.ghostty"))
(defn typing-gpu
  "GPU time while typing into windows WS in turn, glass ON? or off."
  [on? ws]
  (core/set-visuals! {:glass on?})
  (vm/focus! a)
  (pump! 800)
  (core/reset-gpu-times!)
  (let [p0 (vm/perf)]
    (doseq [w ws] (vm/focus! w) (pump! 100) (type! 25))
    (pump! 300)
    (assoc (select-keys (vm/perf) [:gpu-p50-us :gpu-p99-us :p50-us :p99-us])
           :frames (- (:gpu-frames (vm/perf)) (:gpu-frames p0)))))
(defn full-gpu
  "GPU time of 120 full redraws at a 60 Hz pace, glass ON? or off."
  [on?]
  (core/set-visuals! {:glass on?})
  (pump! 500)
  (core/reset-gpu-times!)
  (dotimes [_ 120] (core/render-now! :full) (pump! 16))
  (pump! 100)
  (select-keys (vm/perf) [:gpu-p50-us :gpu-p99-us]))

;; The budget. A full redraw of these five windows costs this M1 about 1.8 ms
;; of GPU with glass off, so glass is held to what it adds: at most 1 ms at
;; the median, on typing frames and on full redraws, and a typing frame stays
;; within 2 ms at the median. The p99s are printed, not gated: they move with
;; whatever else the GPU runs (the live session shares it).
;; Gated: typing into the four tiled glass windows (the popup is a passing
;; thing, and typing into it reuses its blur). Printed: typing while the
;; popup floats over the windows typed into, which rebuilds its blur on
;; every frame (Ghostty damages its whole window per keystroke).
(vm/focus! pop)
(vm/move-to-workspace! 3)
(pump! 500)
(let [off (typing-gpu false [a b c d a])
      on (typing-gpu true [a b c d a])
      full-off (full-gpu false)
      full-on (full-gpu true)]
  (println "BUDGET typing glass off" off)
  (println "BUDGET typing glass on " on)
  (println "BUDGET full   glass off" full-off)
  (println "BUDGET full   glass on " full-on)
  (vm/switch-workspace! 3)
  (pump! 300)
  (vm/focus! pop)
  (vm/move-to-workspace! 1)
  (vm/switch-workspace! 1)
  (pump! 500)
  (println "BUDGET typing under the floating glass popup (not gated)" (typing-gpu true [a b c d pop a]))
  (if (and (pos? (:frames on)) (pos? (:gpu-p50-us on)))
    (do
      (budget! (<= (:gpu-p50-us on) 2000) "typing with glass: GPU p50 " (:gpu-p50-us on) " us, over 2 ms")
      (budget! (<= (- (:gpu-p50-us on) (:gpu-p50-us off)) 1000)
               "glass adds " (- (:gpu-p50-us on) (:gpu-p50-us off)) " us to a typing frame, over 1 ms")
      (budget! (<= (- (:gpu-p50-us full-on) (:gpu-p50-us full-off)) 1000)
               "glass adds " (- (:gpu-p50-us full-on) (:gpu-p50-us full-off)) " us to a full redraw, over 1 ms"))
    (println "SKIPPED budget: no GL_EXT_disjoint_timer_query on this renderer")))
(core/set-visuals! {:glass true})

;; ---------------------------------------------------------------------------
;; 4. The rim is a light catch, not a white outline: what :glass-highlight 1
;; adds over 0 peaks at the corner the light comes from (top left) and has
;; faded to at most a third of that peak at the far end of the top and left
;; edges. The old rim added near white along every lit edge.
(defn ppm-lum
  "Luminance at (x, y) of the screenshot NAME.ppm, as a function."
  [name]
  (let [b (fs/read-all-bytes (str out-dir "/" name ".ppm"))
        [w off] (loop [i 0 toks [] cur ""]
                  (if (= 4 (count toks))
                    [(parse-long (toks 1)) i]
                    (let [ch (char (bit-and 0xff (aget b i)))]
                      (if (Character/isWhitespace ch)
                        (recur (inc i) (if (seq cur) (conj toks cur) toks) "")
                        (recur (inc i) toks (str cur ch))))))]
    (fn [x y]
      (let [i (+ off (* 3 (+ x (* w y)))) v #(bit-and 0xff (aget b (+ i %)))]
        (+ (* 0.2126 (v 0)) (* 0.7152 (v 1)) (* 0.0722 (v 2)))))))
(vm/switch-workspace! 1)
(pump! 300)
(let [r (rect-of a)
      [x0 y0 w h] (map #(int (* 1.6 (% r))) [:x :y :w :h])
      _ (core/set-visuals! {:glass-highlight 0.0})
      _ (shot! "rim-off")
      _ (core/set-visuals! {:glass-highlight 1.0})
      _ (shot! "rim-on")
      off (ppm-lum "rim-off") on (ppm-lum "rim-on")
      add (fn [xs ys] (apply max (for [x xs y ys] (- (on x y) (off x y)))))
      top (fn [f] (add [(+ x0 (int (* f w)))] (range (- y0 2) (+ y0 6))))
      left (fn [f] (add (range (- x0 2) (+ x0 6)) [(+ y0 (int (* f h)))]))
      rim {:corner (add (range x0 (+ x0 14)) (range y0 (+ y0 14)))
           :top-near (top 0.1) :top-far (top 0.9) :left-near (left 0.1) :left-far (left 0.9)}]
  (println "RIM" rim)
  (assert! (>= (:corner rim) 80) "no light catch at the lit corner: " rim)
  (assert! (> (:top-near rim) (:top-far rim)) "the rim does not fade along the top edge: " rim)
  (assert! (> (:left-near rim) (:left-far rim)) "the rim does not fade down the left edge: " rim)
  (assert! (<= (max (:top-far rim) (:left-far rim)) (/ (:corner rim) 3.0)) "the rim is an outline, not a light catch: " rim))

;; ---------------------------------------------------------------------------
;; 1. The damage property.
(defn lcg [seed] (atom (long seed)))
(defn rnd! [st n] (int (mod (quot (swap! st #(unchecked-add (unchecked-multiply % 6364136223846793005) 1442695040888963407)) 65536) n)))

(def wins [a b c d chrome pop menu-win])

(defn act! [st]
  (let [k (rnd! st 14)]
    (case k
      (0 1 2) (let [w (nth wins (rnd! st (count wins)))] (vm/focus! w) (pump! 60) (type! (inc (rnd! st 6))) [:type w])
      3 (let [x (rnd! st 2560) y (rnd! st 1600)] (core/inject-pointer! (/ x 1.6) (/ y 1.6)) (pump! 40) [:move x y])
      4 (do (vm/open-palette!) (pump! 120) [:palette])
      5 (do (vm/close-overlays!) (pump! 120) [:close])
      6 (let [id (rnd! st 1000)] (vm/notify! (str "glass " id) "a notification card" :id id :timeout-ms 400) (pump! 120) [:notify id])
      7 (do (vm/show-osd! "Vol" (rnd! st 100) false) (pump! 120) [:osd])
      8 (let [w (nth [a b c d] (rnd! st 4))] (vm/focus! w) (vm/toggle-float!) (pump! 300) [:float w])
      9 (let [ws (inc (rnd! st 2))] (vm/switch-workspace! ws) (pump! 300) [:workspace ws])
      10 (if-let [r (rect-of menu-win)]
           (let [[x y] [(+ (:x r) 40 (rnd! st 100)) (+ (:y r) 40 (rnd! st 100))]]
             (core/inject-pointer! (double x) (double y)) (pump! 40)
             (core/inject-button! 273 true) (pump! 40) (core/inject-button! 273 false) (pump! 200)
             [:menu x y])
           [:menu-hidden])
      11 (do (core/inject-key! 0 1 true) (core/inject-key! 0 1 false) (pump! 120) [:escape])
      12 (let [on (zero? (rnd! st 2))] (core/set-visuals! {:glass on}) (pump! 120) [:glass on])
      13 (do (pump! 200) [:idle]))))

(defn run-seed! [seed steps]
  (core/set-visuals! {:glass true})
  (vm/switch-workspace! 1)
  (pump! 300)
  (core/set-damage-check! true)
  (let [st (lcg seed) p0 (vm/perf)]
    (loop [i 0 trace []]
      (when (< i steps)
        (let [step (act! st) trace (conj trace step) pf (vm/perf)]
          (when (> (:damage-mismatch pf) (:damage-mismatch p0))
            (core/set-damage-check! false)
            (fail! "seed " seed ": a damage-limited frame differs from a full redraw by up to "
                   (:damage-mismatch-px pf) " px after " (pr-str trace)))
          (recur (inc i) trace))))
    (let [pf (vm/perf)]
      (core/set-damage-check! false)
      (println "SEED" seed "checked" (- (:damage-checked pf) (:damage-checked p0)) "frames, 0 differ"))))

(def seeds (or (some-> (System/getenv "GLASS_SEED") parse-long vector)
               (range 1 (inc (or (some-> (System/getenv "GLASS_SEEDS") parse-long) 3)))))
(def steps (or (some-> (System/getenv "GLASS_STEPS") parse-long) 60))
(doseq [s seeds] (run-seed! s steps))
(assert! (pos? (:damage-checked (vm/perf))) "the damage check compared no frames")

(println "GLASS PASS" (select-keys (vm/perf) [:frames :glass-bg :glass-live :glass-reused :blur-run :blur-skipped :damage-checked :gpu-p99-us]))
(doseq [pr @procs] (p/destroy-tree pr))
(pump! 300)
(System/exit 0)
