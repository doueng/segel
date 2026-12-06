#!/usr/bin/env bb
;; Proportions at the panel's scale: does segel show things at the size and
;; shape Hyprland does? Runs headless segel at 2560x1600 @ 1.6 and measures its
;; screenshots, so it never touches a live session.
;;
;; 1. Wallpaper. Under Hyprland the wallpaper is Dusk's, drawn with
;;    :fit :cover (desktop/configs/dusk/config.clj in ~/guix): scaled by one
;;    factor until it covers the panel, centred and cropped. The test
;;    wallpaper has the person's wallpaper's size (1672x941, 16:9 on a 16:10
;;    panel) and a white circle in its centre, which must come out a circle
;;    of the cover size, centred.
;;
;; 2. Windows. A client that draws at the fractional scale, as Chrome and GTK
;;    do (test/pattern_client.c: wp_fractional_scale_v1 and wp_viewporter),
;;    draws a disc; on screen it must stay round and keep its buffer size, one
;;    buffer pixel per panel pixel, as on Hyprland.
;;
;; 3. Viewport source. A client that rounds its buffer up, as Chrome does
;;    (pattern_client stripes: a 2532 px buffer for a 2531 px window, cropped
;;    with wp_viewport.set_source), draws 1-px black and white stripes; they
;;    must stay black and white across the whole window, not melt into grey
;;    where a squeezed buffer samples between pixels (docs/fonts.html, T337).
;;
;; Usage: bb test/aspect_e2e.bb  (SEGEL_BIN, default build/segel; PATTERN_CLIENT,
;; default build/pattern_client; needs cjpeg)
(require '[babashka.fs :as fs]
         '[babashka.process :as p]
         '[clojure.string :as str])

(def segel-bin (str (fs/absolutize (or (System/getenv "SEGEL_BIN") "build/segel"))))
(def pattern-bin (str (fs/absolutize (or (System/getenv "PATTERN_CLIENT") "build/pattern_client"))))
(def dir (str (fs/create-temp-dir {:prefix "segel-aspect-"})))
(def phys-w 2560)
(def phys-h 1600)

(def failures (atom []))
(defn gate! [ok? what]
  (println (if ok? "  ok  " "  FAIL") what)
  (when-not ok? (swap! failures conj what)))

(defn write-ppm!
  "A W x H PPM, black, with a white disc of radius R centred at CX CY."
  [path w h cx cy r]
  (with-open [out (java.io.BufferedOutputStream. (java.io.FileOutputStream. (str path)))]
    (.write out (.getBytes (str "P6\n" w " " h "\n255\n")))
    (let [row (byte-array (* 3 w))]
      (dotimes [y h]
        (java.util.Arrays/fill row (byte 0))
        (let [dy (- (+ y 0.5) cy)
              half2 (- (* r r) (* dy dy))]
          (when (pos? half2)
            (let [half (Math/sqrt half2)
                  x0 (max 0 (long (Math/round (- cx half))))
                  x1 (min w (long (Math/round (+ cx half))))]
              (when (< x0 x1)
                (java.util.Arrays/fill row (int (* 3 x0)) (int (* 3 x1)) (unchecked-byte 255))))))
        (.write out row)))))

(defn read-ppm
  "{:w :h :px bytes} of a binary PPM (P6, maxval 255)."
  [path]
  (let [bs (fs/read-all-bytes path)
        ;; header: four whitespace-separated tokens, then one whitespace byte
        [tokens end] (loop [i 0 toks [] cur (StringBuilder.)]
                       (let [ch (char (bit-and 0xff (aget bs i)))]
                         (if (Character/isWhitespace ch)
                           (let [toks (if (pos? (.length cur)) (conj toks (str cur)) toks)]
                             (if (= 4 (count toks))
                               [toks (inc i)]
                               (recur (inc i) toks (StringBuilder.))))
                           (recur (inc i) toks (.append cur ch)))))
        [_ w h _] tokens]
    {:w (parse-long w) :h (parse-long h) :px bs :off end}))

(defn luma [{:keys [w px off]} x y]
  (let [i (+ off (* 3 (+ x (* y w))))]
    (quot (+ (bit-and 0xff (aget px i)) (bit-and 0xff (aget px (+ i 1))) (bit-and 0xff (aget px (+ i 2)))) 3)))

(defn bright-run
  "[first last] index along a line of N samples where (f i) is bright, or nil."
  [n f]
  (let [hits (filter #(> (f %) 128) (range n))]
    (when (seq hits) [(first hits) (last hits)])))

(defn segel-shot!
  "Boot headless segel, run FORMS (Clojure source), screenshot to PATH."
  [path forms]
  (let [home (str dir "/home")
        pump "(fn [ms] (let [end (+ (System/currentTimeMillis) ms)] (while (< (System/currentTimeMillis) end) (doseq [ev (segel.core/step! 5)] (segel.main/handle-event! ev)))))"
        expr (str "(let [pump " pump "] (pump 100) " forms
                  " (pump 300) (segel.core/screenshot! \"" path "\") (segel.core/render-now!) (pump 100))")]
    (fs/create-dirs home)
    (let [r (p/shell {:out :string :err :string :continue true
                      :extra-env {"HOME" home "WAYLAND_DISPLAY" "" "SEGEL_SOCKET" ""
                                  "HYPRLAND_INSTANCE_SIGNATURE" ""
                                  "KEYWAY_SOCKET" (str dir "/keyway.sock")}}
                     segel-bin "--headless-eval" expr)]
      (when-not (and (zero? (:exit r)) (fs/exists? path))
        (println (:out r) (:err r))
        (throw (ex-info "segel did not produce a screenshot" {:exit (:exit r)}))))
    (read-ppm path)))

;; 1. Wallpaper: cover, not stretch.
(let [ww 1672 wh 941 r 250
      ppm (str dir "/wp.ppm") jpg (str dir "/wp.jpg")
      _ (write-ppm! ppm ww wh (/ ww 2.0) (/ wh 2.0) r)
      _ (p/shell "cjpeg" "-quality" "95" "-outfile" jpg ppm)
      shot (segel-shot! (str dir "/wallpaper.ppm") (str "(segel.core/load-wallpaper! \"" jpg "\")"))
      cover (max (/ phys-w (double ww)) (/ phys-h (double wh)))
      want (* 2 r cover)
      cx (quot phys-w 2) cy (quot phys-h 2)
      [x0 x1] (bright-run phys-w #(luma shot % cy))
      [y0 y1] (bright-run phys-h #(luma shot cx %))]
  (println "wallpaper" ww "x" wh "on" phys-w "x" phys-h
           "| circle" (when x0 (inc (- x1 x0))) "x" (when y0 (inc (- y1 y0)))
           "| cover wants" (format "%.0f" want))
  (gate! (and (= [phys-w phys-h] [(:w shot) (:h shot)])) "screenshot is the panel's 2560x1600")
  (gate! (and x0 y0) "the wallpaper's circle is on screen")
  (when (and x0 y0)
    (let [w (inc (- x1 x0)) h (inc (- y1 y0))]
      (gate! (< (Math/abs (- (/ w (double h)) 1.0)) 0.02)
             (format "the wallpaper's circle stays a circle (%d x %d, ratio %.3f)" w h (/ w (double h))))
      (gate! (and (< (Math/abs (- w want)) 6) (< (Math/abs (- h want)) 6))
             (format "the wallpaper is scaled to cover, as Dusk does (%.0f px wanted)" want))
      (gate! (and (< (Math/abs (- (/ (+ x0 x1) 2.0) cx)) 4) (< (Math/abs (- (/ (+ y0 y1) 2.0) cy)) 4))
             "the wallpaper is centred"))))

;; 2. A fractional-scale client's disc.
(let [log (str dir "/pattern.log")
      shot (segel-shot! (str dir "/window.ppm")
                       (str "(babashka.process/process [\"" pattern-bin "\" \"" log "\"]"
                            " {:extra-env {\"WAYLAND_DISPLAY\" (segel.core/socket-name)}})"
                            " (pump 1500)"))
      lines (when (fs/exists? log) (str/split-lines (slurp log)))
      commit (some->> lines (filter #(str/starts-with? % "commit")) last (re-seq #"\d+") (mapv parse-long))
      [lw lh pw ph s120 r] commit
      ;; the disc's bounding box, then its exact extent through its centre
      white? #(> (luma shot %1 %2) 200)
      rows (for [y (range 0 phys-h 2)
                 :let [run (bright-run phys-w #(if (white? % y) 255 0))]
                 :when run]
             [y run])
      y0 (ffirst rows) y1 (first (last rows))
      cy (when y0 (quot (+ y0 y1) 2))
      [x0 x1] (when cy (bright-run phys-w #(if (white? % cy) 255 0)))
      cx (when x0 (quot (+ x0 x1) 2))
      [ty0 ty1] (when cx (bright-run phys-h #(if (white? cx %) 255 0)))]
  (println "client" (first lines) "| last commit" commit
           "| disc on screen" (when x0 (inc (- x1 x0))) "x" (when ty0 (inc (- ty1 ty0))))
  (gate! (some? commit) "the pattern client committed a buffer")
  (gate! (= 192 s120) (str "the client is told the panel's scale, 1.6 (192/120), not " s120))
  (gate! (and x0 ty0) "the client's disc is on screen")
  (when (and commit x0 ty0)
    (let [w (inc (- x1 x0)) h (inc (- ty1 ty0))]
      (gate! (< (Math/abs (- (/ w (double h)) 1.0)) 0.02)
             (format "the client's disc stays a circle (%d x %d)" w h))
      (gate! (and (<= (Math/abs (- w (* 2 r))) 3) (<= (Math/abs (- h (* 2 r))) 3))
             (format "the client's buffer is shown 1:1, disc %d px as drawn (%d x %d)" (* 2 r) w h)))))

;; 3. A rounded-up buffer cropped by wp_viewport.set_source stays 1:1.
(let [log (str dir "/stripes.log")
      shot (segel-shot! (str dir "/stripes.ppm")
                       (str "(babashka.process/process [\"" pattern-bin "\" \"" log "\" \"stripes\"]"
                            " {:extra-env {\"WAYLAND_DISPLAY\" (segel.core/socket-name)}})"
                            " (pump 1500)"))
      lines (when (fs/exists? log) (str/split-lines (slurp log)))
      [lw lh pw ph] (some->> lines (filter #(str/starts-with? % "commit")) last (re-seq #"\d+") (mapv parse-long))
      ;; Columns along a row in the window's top half, rows down a column in
      ;; its bottom half, well inside its border and corners.
      row (mapv #(luma shot % 480) (range 160 2400))
      col (mapv #(luma shot 1280 %) (range 960 1440))
      grey (fn [xs] (count (remove #(or (<= % 16) (>= % 239)) xs)))
      flips (fn [xs] (count (filter (fn [[a b]] (> (Math/abs (- a b)) 200)) (partition 2 1 xs))))]
  (when-let [out (System/getenv "STRIPES_CROPS")]
    (fs/copy (str dir "/stripes.ppm") out {:replace-existing true}))
  (println "stripes: window" lw "x" lh "buffer" pw "x" ph
           "| grey pixels: row" (grey row) "of" (count row) ", column" (grey col) "of" (count col))
  (gate! (and pw lw (> pw (Math/round (* lw 1.6)))) "the stripes client rounds its buffer up, as Chrome does")
  (gate! (and (zero? (grey row)) (> (flips row) (* 0.95 (count row))))
         "1-px columns stay black and white across the window (wp_viewport source honoured)")
  (gate! (and (zero? (grey col)) (> (flips col) (* 0.95 (count col))))
         "1-px rows stay black and white down the window"))

(if (seq @failures)
  (do (println (count @failures) "aspect gate(s) failed; screenshots in" dir) (System/exit 1))
  (do (println "aspect gates pass") (fs/delete-tree dir)))
