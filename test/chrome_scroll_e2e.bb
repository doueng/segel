#!/usr/bin/env snabb
;; Real Google Chrome scroll + cursor-visibility E2E under headless native_full segel.
;;
;; Feeds raw Apple SPI Trackpad & Keyboard evdev frames via segel.core/inject-evdev!
;; into real Google Chrome (Flatpak, --ozone-platform=wayland,
;; --enable-features=TouchpadOverscrollHistoryNavigation) on an isolated throwaway
;; profile, and asserts:
;;   1. Chrome receives wl_pointer v9 finger-source scroll + axis_relative_direction + axis_stop
;;   2. DOM window.scrollY advances smoothly on natural 2-finger upward glide
;;   3. First wheel event has no slop velocity spike
;;   4. Zero-mean lateral tremor produces zero horizontal drift (window.scrollX == 0)
;;   5. Screenshots show the page pixels scrolled
;;   6. Typing hides cursor over Chrome; 1-finger trackpad motion reveals it
;;
;; Usage: snabb test/chrome_scroll_e2e.bb  (SEGEL_BIN, default build-nf/segel)
;; Exits 77 when com.google.Chrome flatpak is missing.
(require '[babashka.fs :as fs]
         '[babashka.process :as p]
         '[clojure.edn :as edn]
         '[clojure.string :as str])

(def segel-bin (str (fs/absolutize (or (System/getenv "SEGEL_BIN") "build-nf/segel"))))
(def scenario (str (fs/absolutize "test/chrome_scroll_e2e.clj")))
(def dir (str (fs/create-temp-dir {:prefix "segel-chrome-scroll-"})))
(def profile-root (str (fs/home) "/.var/app/com.google.Chrome"))

(when-not (and (fs/which "flatpak")
               (zero? (:exit (p/sh "flatpak" "info" "com.google.Chrome"))))
  (println "skip: no com.google.Chrome flatpak")
  (System/exit 77))

(def failures (atom []))
(defn gate! [ok? what & [detail]]
  (println (if ok? "  ok  " "  FAIL") what (if (and (not ok?) detail) (pr-str detail) ""))
  (when-not ok? (swap! failures conj what)))

(defn parse-telem [title]
  (when-let [[_ nums] (some->> title (re-find #"TELEM:(-?\d+(?:,-?\d+){6})"))]
    (let [[sy sx wv sum-dx sum-dy first-dy se] (map parse-long (str/split nums #","))]
      {:scroll-y sy :scroll-x sx :wheel-count wv :sum-dx sum-dx :sum-dy sum-dy :first-dy first-dy :scrollend se})))

(defn read-ppm [path]
  (let [bs (fs/read-all-bytes path)
        [tokens end] (loop [i 0 toks [] cur (StringBuilder.)]
                       (let [ch (char (bit-and 0xff (aget bs i)))]
                         (if (Character/isWhitespace ch)
                           (let [toks (if (pos? (.length cur)) (conj toks (str cur)) toks)]
                             (if (= 4 (count toks)) [toks (inc i)] (recur (inc i) toks (StringBuilder.))))
                           (recur (inc i) toks (.append cur ch)))))
        [_ w h _] tokens]
    {:w (parse-long w) :h (parse-long h) :px bs :off end}))

(defn region-diff
  "Mean per-channel diff over a 16-px sampled grid in the lower half of the frame."
  [a b]
  (let [w (:w a) h (:h a)
        diffs (for [y (range (quot h 3) (- h 32) 16)
                    x (range 32 (- w 32) 16)
                    ch (range 3)
                    :let [i (+ ch (* 3 (+ x (* y w))))]]
                (Math/abs (- (bit-and 0xff (aget (:px a) (+ (:off a) i)))
                             (bit-and 0xff (aget (:px b) (+ (:off b) i))))))]
    (if (seq diffs) (/ (double (reduce + diffs)) (count diffs)) 0.0)))

(let [r (p/shell {:out :string :err :string :continue true
                  :extra-env {"WAYLAND_DISPLAY" "" "SEGEL_SOCKET" "" "HYPRLAND_INSTANCE_SIGNATURE" ""
                              "XDG_CONFIG_HOME" (str dir "/cfg")
                              "XDG_STATE_HOME" (str dir "/state")
                              "RODER_SOCKET" (str dir "/roder.sock")
                              "CHROME_OUT" dir "CHROME_PROFILE_ROOT" profile-root}}
                 "timeout" "120" segel-bin "--headless-eval" (str "(load-file " (pr-str scenario) ")"))
      facts (let [f (str dir "/facts.edn")] (when (fs/exists? f) (edn/read-string (slurp f))))
      wl-lines (let [f (str dir "/chrome.err")] (if (fs/exists? f) (str/split-lines (slurp f)) []))
      step (fn [k] (some #(when (= k (:step %)) %) (:steps facts)))
      s-focused (step :focused)
      s-scroll (step :after-vscroll)
      s-type (step :after-type)
      s-reveal (step :after-reveal)
      t-before (parse-telem (:title s-focused))
      t-after (parse-telem (:title s-scroll))]
  (when-not (zero? (:exit r)) (println (:out r) (:err r)))
  (gate! (zero? (:exit r)) "headless Chrome scroll scenario exited 0" (:exit r))
  (gate! (some? t-after) "Chrome reported DOM scroll telemetry via title" (:title s-scroll))
  (when t-after
    (println "  telemetry before:" t-before "after:" t-after)
    (gate! (> (:wheel-count t-after) 5) "Chrome received >5 wheel events from evdev 2f scroll" t-after)
    (gate! (> (:scroll-y t-after) 30) "Chrome DOM window.scrollY scrolled down (>30px)" t-after)
    (gate! (zero? (:scroll-x t-after)) "lateral hand tremor caused zero horizontal scroll (scrollX == 0)" t-after)
    (gate! (zero? (:sum-dx t-after)) "vertical axis rail suppressed all horizontal wheel deltaX" t-after)
    (gate! (< (Math/abs (:first-dy t-after)) 40) "first Chrome wheel event has no slop velocity spike" t-after))
  (gate! (some #(re-find #"wl_pointer#\d+\.axis_source\(1\)" %) wl-lines)
         "Chrome received wl_pointer.axis_source(finger=1)")
  (gate! (some #(re-find #"wl_pointer#\d+\.axis_relative_direction\(0, 1\)" %) wl-lines)
         "Chrome received wl_pointer.axis_relative_direction(vertical, inverted)")
  (gate! (some #(re-find #"wl_pointer#\d+\.axis_stop\(" %) wl-lines)
         "Chrome received wl_pointer.axis_stop on finger lift")
  (when (and (:shot s-focused) (:shot s-scroll) (fs/exists? (:shot s-focused)) (fs/exists? (:shot s-scroll)))
    (let [d (region-diff (read-ppm (:shot s-focused)) (read-ppm (:shot s-scroll)))]
      (gate! (> d 5.0) (format "Chrome page visibly scrolled in screenshots (diff=%.1f)" d))))
  (gate! (true? (get-in s-type [:cursor :compositor-hidden]))
         "typing hid cursor over real Chrome" (:cursor s-type))
  (gate! (and (false? (get-in s-reveal [:cursor :compositor-hidden]))
              (true? (get-in s-reveal [:cursor :cursors 0 :visible])))
         "1-finger trackpad glide revealed cursor over real Chrome" (:cursor s-reveal)))

(if (seq @failures)
  (do (println "chrome scroll e2e FAILED:" (count @failures) "gate(s); artifacts in" dir) (System/exit 1))
  (do (println "chrome scroll e2e passed") (fs/delete-tree dir)))
