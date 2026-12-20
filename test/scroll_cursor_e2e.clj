(load-file "test/fixtures.clj")

(ns scroll-cursor-e2e
  "End-to-end verification of the full native_full input -> scroll -> cursor ->
  framebuffer pipeline:
    EvdevManager -> EvdevDevice -> gesture.malm -> onInput -> wl_server ->
    real Wayland client (test/pointer_probe.c) -> SoftRaster/GLES + damage-check.
  Runs inside `segel --headless-eval` and prints SCROLL-CURSOR-E2E OK on success."
  (:require [babashka.fs :as fs]
            [babashka.process :as p]
            [clojure.string :as str]
            [segel.core :as core]
            [segel.keys :as keys]
            [segel.main :as vm]
            [segel.state :as state]))

(defn assert! [ok msg]
  (when-not ok (throw (ex-info (str "SCROLL-CURSOR-E2E FAILED: " msg) {})))
  (println "  ok:" msg))

(defn pump-until! [pred timeout-ms]
  (let [deadline (+ (System/currentTimeMillis) timeout-ms)]
    (loop []
      (doseq [ev (core/step! 5)] (vm/handle-event! ev))
      (or (pred) (if (< (System/currentTimeMillis) deadline) (recur) false)))))

(defn pump-ms! [ms] (pump-until! (constantly false) ms))

;; Linux evdev constants
(def EV_SYN 0)
(def EV_KEY 1)
(def EV_ABS 3)
(def SYN_REPORT 0)
(def ABS_MT_SLOT 0x2F)
(def ABS_MT_TOUCH_MAJOR 0x30)
(def ABS_MT_TOUCH_MINOR 0x31)
(def ABS_MT_POSITION_X 0x35)
(def ABS_MT_POSITION_Y 0x36)
(def ABS_MT_TRACKING_ID 0x39)
(def BTN_TOOL_FINGER 0x145)
(def BTN_TOUCH 0x14a)
(def BTN_TOOL_DOUBLETAP 0x14d)
(def BTN_TOOL_TRIPLETAP 0x14e)

(def KEY_A 30)
(def KEY_S 31)
(def KEY_H 35)
(def KEY_LEFTSHIFT 42)
(def KEY_LEFTMETA 125)

(defn mt-frame
  "Build raw Linux input_event tuples for one Apple SPI Trackpad frame at T ms,
  including the kernel's MT Protocol B EV_KEY tool events (BTN_TOUCH,
  BTN_TOOL_FINGER, BTN_TOOL_DOUBLETAP, BTN_TOOL_TRIPLETAP).
  CONTACTS is a seq of {:slot :id :x :y :major :minor}; :id -1 lifts the slot."
  [t contacts]
  (let [n-down (count (remove #(neg? (:id %)) contacts))
        abs-evs (mapcat (fn [{:keys [slot id x y major minor]
                              :or {major 900 minor 800}}]
                          (if (neg? id)
                            [[t EV_ABS ABS_MT_SLOT slot]
                             [t EV_ABS ABS_MT_TRACKING_ID -1]]
                            [[t EV_ABS ABS_MT_SLOT slot]
                             [t EV_ABS ABS_MT_TRACKING_ID id]
                             [t EV_ABS ABS_MT_POSITION_X x]
                             [t EV_ABS ABS_MT_POSITION_Y y]
                             [t EV_ABS ABS_MT_TOUCH_MAJOR major]
                             [t EV_ABS ABS_MT_TOUCH_MINOR minor]]))
                        contacts)
        tool-evs [[t EV_KEY BTN_TOUCH (if (pos? n-down) 1 0)]
                  [t EV_KEY BTN_TOOL_FINGER (if (= n-down 1) 1 0)]
                  [t EV_KEY BTN_TOOL_DOUBLETAP (if (= n-down 2) 1 0)]
                  [t EV_KEY BTN_TOOL_TRIPLETAP (if (= n-down 3) 1 0)]]]
    (conj (vec (concat abs-evs tool-evs)) [t EV_SYN SYN_REPORT 0])))

(defn inject-tp! [frames]
  (doseq [f frames]
    (let [n (core/inject-evdev! :touchpad f)]
      (when (nil? n) (throw (ex-info "inject-evdev! returned nil (not native_full headless?)" {}))))))

(defn inject-kb! [events]
  (let [n (core/inject-evdev! :keyboard events)]
    (when (nil? n) (throw (ex-info "inject-evdev! :keyboard returned nil" {})))
    n))

(defn read-lines [path]
  (if (fs/exists? path)
    (remove str/blank? (str/split-lines (slurp path)))
    []))

(defn parse-axes [lines]
  (keep (fn [l]
          (when-let [[_ t ax v] (re-matches #"axis (\d+) (\d+) (-?\d+\.\d+)" l)]
            {:t (parse-long t) :axis (parse-long ax) :val (parse-double v)}))
        lines))

(defn rgb-at [path x y]
  (let [bs (fs/read-all-bytes path)
        [hdr w] (re-find #"^P6\s+(\d+)\s+\d+\s+255\s" (String. bs 0 32 "ISO-8859-1"))
        i (+ (count hdr) (* 3 (+ x (* y (parse-long w)))))]
    (mapv #(bit-and (aget bs (+ i %)) 0xff) [0 1 2])))

(defn box-pixels
  "All [r g b] pixels inside physical rect {:x :y :w :h} in PPM at PATH."
  [path {:keys [x y w h]}]
  (let [bs (fs/read-all-bytes path)
        [hdr pw] (re-find #"^P6\s+(\d+)\s+\d+\s+255\s" (String. bs 0 32 "ISO-8859-1"))
        pw (parse-long pw)
        off (count hdr)]
    (for [yy (range y (+ y h))
          xx (range x (+ x w))
          :let [i (+ off (* 3 (+ xx (* yy pw))))]]
      [(bit-and (aget bs i) 0xff)
       (bit-and (aget bs (+ i 1)) 0xff)
       (bit-and (aget bs (+ i 2)) 0xff)])))

(defn arrow-cursor-present? [path box]
  (let [pxs (box-pixels path box)
        black (count (filter #(every? (fn [c] (<= c 16)) %) pxs))
        white (count (filter #(every? (fn [c] (>= c 200)) %) pxs))]
    {:present (and (>= black 20) (>= white 15)) :black black :white white}))

(defn near-rgb? [a b tol]
  (every? true? (map #(<= (Math/abs (- %1 %2)) tol) a b)))

(def probe-bin (or (System/getenv "SEGEL_POINTER_PROBE") "build/pointer_probe"))
(def tmp-dir (str (fs/create-temp-dir {:prefix "segel-scroll-cursor-"})))
(def env {"WAYLAND_DISPLAY" (core/socket-name) "SEGEL_SOCKET" (core/ipc-path)})
(def shot-path (str tmp-dir "/frame.ppm"))
(def trace-path (str tmp-dir "/input.evtrace"))

(defn by-title [t] (some #(when (= t (:title %)) %) (vm/windows)))

(defn send-cmd! [proc line]
  (let [w (java.io.OutputStreamWriter. (:in proc))]
    (.write w (str line "\n"))
    (.flush w)))

(defn shoot! []
  (core/screenshot! shot-path)
  (assert! (core/render-now!) "render-now! succeeds")
  (pump-ms! 30))

;; Configure macOS touchpad & cursor defaults matching user's init.clj
(core/set-damage-check! true)
(core/set-touchpad! {:tap true :tap-button-map :lrm :tap-drag false :drag-lock :off
                     :three-finger-drag true :natural-scroll true :pointer-speed 0.55
                     :scroll-speed 1.0 :scroll-axis-lock true :dwt true :dwt-ms 180})
(core/set-cursor! {:size 20.0 :hide-on-type true :hide-idle-ms 0})

;; Bind Super+h so we can verify compositor shortcuts do NOT hide the cursor
(def bind-fired (atom 0))
(swap! vm/keyreg keys/register-bind "SUPER+H" {:label "Test Super+h" :on-press #(swap! bind-fired inc)})
(keys/sync-to-zig! @vm/keyreg)

(let [log-a (str tmp-dir "/probe-a.log")
      log-b (str tmp-dir "/probe-b.log")
      pa (p/process [probe-bin log-a "probe-a" "89b4fa"] {:extra-env env :in :pipe :out :discard :err :inherit})
      pb (p/process [probe-bin log-b "probe-b" "f38ba8"] {:extra-env env :in :pipe :out :discard :err :inherit})]
  (try
    (assert! (pump-until! #(and (by-title "probe-a") (by-title "probe-b")) 5000)
             "both pointer_probe windows map")
    (pump-until! #(pos? (:barriers (vm/perf))) 1000)
    (let [wa (:id (by-title "probe-a"))
          wb (:id (by-title "probe-b"))
          rects (into {} (for [w (:windows (state/solve-active @vm/wm))] [(:id w) w]))
          {:keys [x y w h]} (get rects wa)
          [_ _ s] (core/output-size)
          px (fn [lx ly] [(Math/round (* lx s)) (Math/round (* ly s))])
          [cx cy] [(+ x (quot w 2)) (+ y (quot h 2))]]

      (vm/focus! wa)
      (core/inject-pointer! (double cx) (double cy))
      (assert! (pump-until! #(some (fn [l] (str/starts-with? l "enter ")) (read-lines log-a)) 2000)
               "probe-a receives wl_pointer.enter")
      (let [lines-a (read-lines log-a)]
        (assert! (some #{"globals seat 9 gestures 3 cursor_shape 1"} lines-a)
                 "probe-a bound wl_seat v9, gestures v3, cursor_shape v1"))

      ;; --- 1. Slow 2f vertical scroll onset + lateral tremor (rail stability) ---
      ;; Apple SPI trackpad: 95 units/mm; 0.2mm = 19 units, 0.35mm wobble = 33 units.
      (let [base-t 1000
            x0 -800 x1 800 y0 -4000
            frames (concat
                    [(mt-frame base-t [{:slot 0 :id 10 :x x0 :y y0}
                                       {:slot 1 :id 11 :x x1 :y y0}])]
                    ;; 50 frames @ 8ms: steady +19 Y/frame (0.2mm/f -> 25mm/s slow scroll)
                    ;; with alternating +/-35 X/frame (+/-0.37mm tremor = 18.4mm unsigned!)
                    (for [i (range 1 51)
                          :let [t (+ base-t (* i 8))
                                wobble (if (even? i) 35 -35)
                                yy (+ y0 (* i 19))]]
                      (mt-frame t [{:slot 0 :id 10 :x (+ x0 wobble) :y yy}
                                   {:slot 1 :id 11 :x (+ x1 wobble) :y yy}]))
                    [(mt-frame (+ base-t 416) [{:slot 0 :id -1}
                                               {:slot 1 :id -1}])])]
        (inject-tp! frames)
        (assert! (pump-until! #(some (fn [l] (str/starts-with? l "axis_stop ")) (read-lines log-a)) 2000)
                 "probe-a receives axis_stop after 2f scroll lift")
        (let [lines (read-lines log-a)
              axes (parse-axes lines)
              v-axes (filter #(= 0 (:axis %)) axes)
              h-axes (filter #(= 1 (:axis %)) axes)]
          (assert! (some #{"hold_begin 2"} lines) "2f landing emits hold_begin 2")
          (assert! (some #{"hold_end 1"} lines) "crossing scroll slop cancels hold (hold_end 1)")
          (assert! (some #{"axis_source 1"} lines) "2f scroll emits axis_source=finger (1)")
          (assert! (some #{"axis_relative_direction 0 1"} lines) "natural scroll emits axis_relative_direction inverted (1)")
          (assert! (>= (count v-axes) 30) (str "received >=30 vertical axis frames: " (count v-axes)))
          (assert! (every? #(neg? (:val %)) v-axes) "all natural downward-finger scroll deltas are negative")
          (let [first-mag (Math/abs (:val (first v-axes)))]
            (assert! (< first-mag 6.0)
                     (format "smooth scroll onset without slop velocity spike (first |dy|=%.2f < 6.0)" first-mag)))
          (assert! (empty? h-axes)
                   (str "zero-mean lateral tremor (18mm unsigned) never breaks vertical rail; h-axes=" (count h-axes)))
          (assert! (not-any? #(str/starts-with? % "key ") lines)
                   "touchpad BTN_TOUCH/BTN_TOOL_* events never leak as wl_keyboard.key")
          (assert! (not (:compositor-hidden (core/cursor-info)))
                   "touchpad BTN_TOUCH/BTN_TOOL_* events never trigger hide-on-type")))

      ;; --- 2. Deliberate horizontal breakout past 7mm ---
      (let [before-h (count (filter #(= 1 (:axis %)) (parse-axes (read-lines log-a))))
            base-t 2000
            frames (concat
                    [(mt-frame base-t [{:slot 0 :id 20 :x -800 :y -4000}
                                       {:slot 1 :id 21 :x 800 :y -4000}])]
                    ;; Lock vertical rail first (+3mm Y)
                    [(mt-frame (+ base-t 16) [{:slot 0 :id 20 :x -800 :y -3700}
                                              {:slot 1 :id 21 :x 800 :y -3700}])]
                    ;; Deliberately sweep +10mm X across 8 frames (+120 units/frame)
                    (for [i (range 1 9)
                          :let [t (+ base-t 16 (* i 16))
                                dx (* i 120)]]
                      (mt-frame t [{:slot 0 :id 20 :x (+ -800 dx) :y -3680}
                                   {:slot 1 :id 21 :x (+ 800 dx) :y -3680}]))
                    [(mt-frame (+ base-t 200) [{:slot 0 :id -1} {:slot 1 :id -1}])])]
        (inject-tp! frames)
        (pump-ms! 80)
        (let [after-h (count (filter #(= 1 (:axis %)) (parse-axes (read-lines log-a))))]
          (assert! (> after-h before-h)
                   (str "deliberate +10mm horizontal sweep breaks out of vertical rail (" (- after-h before-h) " h-axes)"))))

      ;; --- 3. Atomic 2-finger DWT breakout (zero 1-finger cursor jump) ---
      (let [before-motion (count (filter #(str/starts-with? % "motion ") (read-lines log-a)))
            before-v (count (filter #(= 0 (:axis %)) (parse-axes (read-lines log-a))))]
        ;; Type KEY_S at t=5000ms (also verifies keycode anonymization in trace later!)
        (inject-kb! [[5000 EV_KEY KEY_S 1] [5020 EV_KEY KEY_S 0]])
        (pump-ms! 30)
        ;; Land 2 fingers inside 180ms DWT (t=5060ms), nudge slightly while in DWT,
        ;; then after DWT expires (t=5220ms) glide both fingers down together (finger 0 slightly ahead).
        (inject-tp!
         [(mt-frame 5060 [{:slot 0 :id 30 :x -800 :y -4000} {:slot 1 :id 31 :x 800 :y -4000}])
          (mt-frame 5100 [{:slot 0 :id 30 :x -800 :y -3900} {:slot 1 :id 31 :x 800 :y -3920}])
          ;; Still in DWT (5140 - 5000 = 140 < 180): suppressed
          (mt-frame 5140 [{:slot 0 :id 30 :x -800 :y -3800} {:slot 1 :id 31 :x 800 :y -3840}])
          ;; DWT expired (5220 - 5000 = 220 >= 180); both moved > 2.5mm (> 238 units) -> atomic breakout!
          (mt-frame 5220 [{:slot 0 :id 30 :x -800 :y -3700} {:slot 1 :id 31 :x 800 :y -3720}])
          (mt-frame 5236 [{:slot 0 :id 30 :x -800 :y -3500} {:slot 1 :id 31 :x 800 :y -3520}])
          (mt-frame 5252 [{:slot 0 :id 30 :x -800 :y -3300} {:slot 1 :id 31 :x 800 :y -3320}])
          (mt-frame 5268 [{:slot 0 :id -1} {:slot 1 :id -1}])])
        (pump-ms! 80)
        (let [after-motion (count (filter #(str/starts-with? % "motion ") (read-lines log-a)))
              after-v (count (filter #(= 0 (:axis %)) (parse-axes (read-lines log-a))))]
          (assert! (= before-motion after-motion)
                   (str "atomic 2f DWT breakout causes zero 1f pointer jump (motions: " before-motion " -> " after-motion ")"))
          (assert! (> after-v before-v)
                   (str "atomic 2f DWT breakout resumes 2f scrolling immediately (v-axes: +" (- after-v before-v) ")"))))

      ;; --- 4. Cursor visibility matrix (pixels + cursor-info + damage-check) ---
      ;; Move pointer (> 1.5px from previous position after Test 3's KEY_S) back to center of pane-a
      (core/inject-pointer! (double (+ cx 10)) (double cy))
      (core/inject-pointer! (double cx) (double cy))
      (shoot!)
      (let [ci (core/cursor-info)
            box (:drawn-box ci)
            body (px (+ cx 2.5) (+ cy 8.0))
            arr (arrow-cursor-present? shot-path box)]
        (assert! (and (not (:compositor-hidden ci)) (not (:client-hidden ci)) (= :shape (:mode ci))
                      (:visible (first (:cursors ci))) (some? box))
                 (str "cursor starts visible in :shape mode: " (select-keys ci [:compositor-hidden :client-hidden :mode :shape])))
        (assert! (:present arr)
                 (str "visible macOS Retina pointer drawn (black body + white outline): " arr))

        ;; 4a. Bare modifier key does NOT hide cursor
        (inject-kb! [[6000 EV_KEY KEY_LEFTSHIFT 1] [6020 EV_KEY KEY_LEFTSHIFT 0]])
        (shoot!)
        (assert! (not (:compositor-hidden (core/cursor-info))) "bare Shift modifier does not hide cursor")

        ;; 4b. Compositor keybinding (Super+h) does NOT hide cursor
        (inject-kb! [[6100 EV_KEY KEY_LEFTMETA 1]
                     [6110 EV_KEY KEY_H 1]
                     [6120 EV_KEY KEY_H 0]
                     [6130 EV_KEY KEY_LEFTMETA 0]])
        (pump-ms! 40)
        (shoot!)
        (assert! (pos? @bind-fired) "Super+h binding fired through evdev")
        (assert! (not (:compositor-hidden (core/cursor-info))) "compositor shortcut Super+h does not hide cursor")

        ;; 4c. Real typing (KEY_A forwarded to client) hides cursor AND erases pixels
        (inject-kb! [[6200 EV_KEY KEY_A 1] [6220 EV_KEY KEY_A 0]])
        (pump-ms! 30)
        (shoot!)
        (let [ci-h (core/cursor-info)]
          (assert! (and (:compositor-hidden ci-h) (= :hidden (:mode ci-h)) (not (:visible (first (:cursors ci-h)))))
                   "typing KEY_A hides cursor (:compositor-hidden true)")
          (assert! (near-rgb? (apply rgb-at shot-path body) [0x89 0xb4 0xfa] 24)
                   (str "hidden cursor pixels erased back to pane-a blue: " (apply rgb-at shot-path body))))

        ;; 4d. Sub-threshold micro-jitter (< 1.5 logical px, finger still down — not a tap!) keeps cursor hidden
        (inject-tp! [(mt-frame 6500 [{:slot 0 :id 40 :x 0 :y -3600}])
                     (mt-frame 6516 [{:slot 0 :id 40 :x 10 :y -3600}])]) ; ~0.10mm -> ~0.3px < 1.5px
        (shoot!)
        (assert! (:compositor-hidden (core/cursor-info)) "sub-threshold micro-jitter keeps cursor hidden")

        ;; 4e. Deliberate 1-finger touchpad move reveals cursor AND repaints pixels
        (inject-tp! [(mt-frame 6600 [{:slot 0 :id 40 :x 300 :y -3600}])
                     (mt-frame 6616 [{:slot 0 :id 40 :x 600 :y -3600}])
                     (mt-frame 6850 [{:slot 0 :id -1}])])
        (shoot!)
        (let [ci-r (core/cursor-info)
              arr-r (when-let [b (:drawn-box ci-r)] (arrow-cursor-present? shot-path b))]
          (assert! (and (not (:compositor-hidden ci-r)) (:visible (first (:cursors ci-r))))
                   "deliberate 1-finger trackpad motion reveals cursor")
          (assert! (:present arr-r)
                   (str "revealed pointer black body + white outline drawn at new position: " arr-r)))

        ;; Move back to center for client cursor tests
        (core/inject-pointer! (double cx) (double cy))
        (shoot!)

        ;; 4f. Client wl_pointer.set_cursor(NULL) hides cursor pixels
        (send-cmd! pa "cursor hide")
        (assert! (pump-until! #(:client-hidden (core/cursor-info)) 2000)
                 "client wl_pointer.set_cursor(NULL) sets :client-hidden true")
        (shoot!)
        (let [ci-ch (core/cursor-info)]
          (assert! (and (:client-hidden ci-ch) (not (:compositor-hidden ci-ch))
                        (= :hidden (:mode ci-ch)) (not (:visible (first (:cursors ci-ch)))))
                   "client-hidden cursor reports :client-hidden true, :compositor-hidden false, :visible false")
          (assert! (near-rgb? (apply rgb-at shot-path body) [0x89 0xb4 0xfa] 24)
                   "client-hidden cursor pixels erased back to pane-a blue"))

        ;; 4g. Client custom cursor surface (solid bright green 18x18 at hotspot 0,0)
        (send-cmd! pa "cursor surface 00ff00 18 18 0 0")
        (assert! (pump-until! #(= :surface (:mode (core/cursor-info))) 2000)
                 "client wl_pointer.set_cursor(surface) switches to :mode :surface")
        (shoot!)
        (let [ci-s (core/cursor-info)
              spx (px (+ cx 6.0) (+ cy 6.0))]
          (assert! (and (not (:client-hidden ci-s)) (pos? (:surface-id ci-s)) (:visible (first (:cursors ci-s))))
                   (str "custom cursor surface active: " (select-keys ci-s [:mode :surface-id :client-hidden])))
          (assert! (near-rgb? (apply rgb-at shot-path spx) [0 255 0] 24)
                   (str "custom green cursor surface pixels drawn: " (apply rgb-at shot-path spx))))

        ;; 4h. Client wp_cursor_shape_v1.set_shape(9 = text I-beam)
        (send-cmd! pa "cursor shape 9")
        (assert! (pump-until! #(and (= :shape (:mode (core/cursor-info))) (= 9 (:shape (core/cursor-info)))) 2000)
                 "wp_cursor_shape_v1.set_shape(9) switches to :mode :shape :shape 9")
        (shoot!)
        (assert! (:visible (first (:cursors (core/cursor-info)))) "text shape cursor visible"))

      ;; --- 5. Pointer focus + cursor sync when window closes under stationary cursor ---
      ;; Hide cursor from probe-a first, then close probe-a WITHOUT moving cursor!
      (send-cmd! pa "cursor hide")
      (assert! (pump-until! #(:client-hidden (core/cursor-info)) 2000) "probe-a hides cursor before closing")
      (vm/focus! wa)
      (vm/close-focused!)
      (assert! (pump-until! #(nil? (by-title "probe-a")) 3000) "probe-a closes")
      ;; probe-b expands under stationary cursor -> ptr-win must immediately become wb,
      ;; client-hidden must clear, and immediate 2f scroll must reach probe-b!
      (assert! (pump-until! #(= wb (:ptr-win (core/cursor-info))) 2000)
               (str "stationary cursor immediately transfers :ptr-win to probe-b: " (:ptr-win (core/cursor-info))))
      (let [ci-b (core/cursor-info)]
        (assert! (and (not (:client-hidden ci-b)) (:visible (first (:cursors ci-b))))
                 "closing client that hid cursor restores cursor visibility on probe-b immediately"))
      (assert! (pump-until! #(some (fn [l] (str/starts-with? l "enter ")) (read-lines log-b)) 2000)
               "probe-b receives wl_pointer.enter without moving cursor")
      ;; Immediate 2f scroll reaches probe-b!
      (inject-tp! [(mt-frame 8000 [{:slot 0 :id 50 :x -800 :y -4000} {:slot 1 :id 51 :x 800 :y -4000}])
                   (mt-frame 8016 [{:slot 0 :id 50 :x -800 :y -3600} {:slot 1 :id 51 :x 800 :y -3600}])
                   (mt-frame 8032 [{:slot 0 :id -1} {:slot 1 :id -1}])])
      (assert! (pump-until! #(seq (parse-axes (read-lines log-b))) 2000)
               "immediate 2f scroll after layout flip reaches probe-b without moving cursor")

      ;; --- 6. Privacy-safe flight recorder dump + anonymization + deterministic replay ---
      (let [dumped (core/dump-input-trace! trace-path)]
        (assert! (and (number? dumped) (> dumped 50)) (str "dump-input-trace! wrote " dumped " records"))
        (let [bs (fs/read-all-bytes trace-path)
              magic (String. bs 0 8 "ISO-8859-1")
              hdr-size 48
              rec-size 32
              recs (for [i (range dumped)
                         :let [off (+ hdr-size (* i rec-size))
                               u16 (fn [o] (bit-or (bit-and (aget bs o) 0xff)
                                                   (bit-shift-left (bit-and (aget bs (inc o)) 0xff) 8)))
                               code (u16 (+ off 18))
                               kind (bit-and (aget bs (+ off 24)) 0xff)]]
                     {:kind kind :code code})
              kb-codes (set (map :code (filter #(= 1 (:kind %)) recs)))]
          (assert! (= "SGLEVTR1" magic) (str "trace file magic is SGLEVTR1: " (pr-str magic)))
          (assert! (seq kb-codes) "trace contains keyboard timing records")
          (assert! (every? #{30 42} kb-codes)
                   (str "all recorded keyboard keycodes are anonymized to {30, 42} (no KEY_S=31 or KEY_H=35 leaked): " kb-codes)))
        (let [before-b (count (parse-axes (read-lines log-b)))
              replayed (core/replay-input-trace! trace-path)]
          (assert! (and (number? replayed) (pos? replayed)) (str "replay-input-trace! emitted " replayed " events"))
          (assert! (pump-until! #(> (count (parse-axes (read-lines log-b))) before-b) 2000)
                   "replayed trace delivers scroll events through full pipeline to probe-b")))

      ;; --- 7. Partial-damage integrity across all cursor/window redraws ---
      (shoot!)
      (let [{:keys [damage-checked damage-mismatch damage-mismatch-px]} (vm/perf)]
        (assert! (pos? damage-checked) (str "damage-check ran on " damage-checked " frames"))
        (assert! (zero? damage-mismatch)
                 (str "zero partial-damage pixel mismatches across cursor hide/reveal/shape/surface/redraw (mismatches="
                      damage-mismatch " max-px=" damage-mismatch-px ")"))))
    (finally
      (p/destroy-tree pa)
      (p/destroy-tree pb)
      (fs/delete-tree tmp-dir))))

(println "SCROLL-CURSOR-E2E OK")
