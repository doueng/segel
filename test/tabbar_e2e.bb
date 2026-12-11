#!/usr/bin/env snabb
;; Does each tab pill keep its title inside it (T365), centred (T440)? Boots
;; headless segel (GLES, 2560x1600 @ 1.6) and draws a tab bar of four glass
;; pills: a short active one, then two titles far longer than a pill (one with
;; ● and ·, one with wide CJK and combining characters), then a short one. It
;; reads the frame: the gap after each pill and the next pill's padding hold
;; no glyph ink, every label draws, the long ones end in an ellipsis inside
;; their pill, and the short one sits in the middle of its pill.
;;
;; Usage: SEGEL_BIN=build/segel bb test/tabbar_e2e.bb
(require '[babashka.fs :as fs]
         '[babashka.process :as p])

(def segel-bin (str (fs/absolutize (or (System/getenv "SEGEL_BIN") "build/segel"))))
(def dir (str (fs/create-temp-dir {:prefix "segel-tabbar-"})))
(def out-dir (or (System/getenv "TABBAR_OUT") dir))
(fs/create-dirs out-dir)

(def scale 1.6)
(def bar {:x 0 :y 0 :w 1600 :h 26 :members [1 2 3 4] :active 1})
(def windows {1 {:title "1 shell"}
              2 {:title (apply str "3 jj ● guix  24 off-trunk · @ +87440 -0 · 7 extra ws" (repeat 8 " · more"))}
              3 {:title (apply str "4 " (repeat 12 "漢字のタイトル é́ ● "))}
              4 {:title "5 agy"}})
(def shot (str out-dir "/tabbar.ppm"))

;; The pills as segel.ui lays them out: equal widths, segel.ui/tab-gap (6)
;; apart, padded half their height on each side.
(def gap 6)
(def pad (/ (:h bar) 2))
(def n (count (:members bar)))
(def pill-w (/ (double (- (:w bar) (* gap (dec n)))) n))
(defn pill-x [i] (* i (+ pill-w gap)))

(defn segel-expr []
  ;; Glass off: its rim at a pill's ends would read as ink; this is about text.
  (str "(segel.core/set-visuals! {:glass false})"
       "(segel.core/commit-ui! (segel.ui/build-ui-tree {:tab-bars [" (pr-str bar) "] :windows " (pr-str windows) "} [1600 1000]))"
       "(segel.core/screenshot! " (pr-str shot) ")"
       "(segel.core/render-now!)"
       ":done"))

(defn read-ppm [path]
  (let [bs (fs/read-all-bytes path)
        header (String. bs 0 (min 64 (alength bs)) "ISO-8859-1")
        [m w h] (re-find #"^P6\s+(\d+)\s+(\d+)\s+\d+\s" header)]
    [(parse-long w) (parse-long h) bs (count m)]))

(defn ink-cols
  "The physical columns holding light glyph pixels (the inactive label colour
  on the dark pill) in the logical columns [X0 X1) of the bar's rows."
  [[w _ ^bytes bs off] x0 x1]
  (let [px0 (long (Math/ceil (* scale x0))) px1 (long (Math/floor (* scale x1)))
        py1 (long (* scale (:h bar)))]
    (for [y (range 0 py1) x (range px0 (min w px1))
          :let [i (+ off (* 3 (+ x (* y w))))
                r (bit-and 0xff (aget bs i)) g (bit-and 0xff (aget bs (inc i))) b (bit-and 0xff (aget bs (+ 2 i)))]
          :when (> (+ r g b) 330)]
      x)))

(defn ink [img x0 x1] (count (ink-cols img x0 x1)))

(def failures (atom []))
(defn gate! [ok? what]
  (println (if ok? "  ok  " "  FAIL") what)
  (when-not ok? (swap! failures conj what)))

(def env
  (-> (into {} (System/getenv))
      (merge {"XDG_CONFIG_HOME" (str dir "/config") "XDG_STATE_HOME" (str dir "/state")
              "HOME" (str dir "/home")
              "DBUS_SESSION_BUS_ADDRESS" (str "unix:path=" dir "/no-bus")
              "WAYLAND_DISPLAY" "" "SEGEL_SOCKET" "" "HYPRLAND_INSTANCE_SIGNATURE" ""
              "SEGEL_NO_AUTOSTART" "1" "SEGEL_MODE" "test"
              "RODER_SOCKET" (str dir "/roder.sock")})))

(try
  (fs/create-dirs (str dir "/home"))
  (fs/create-dirs (str dir "/config/segel"))
  (let [r (p/shell {:out :string :err :string :continue true :env env} segel-bin "--headless-eval" (segel-expr))]
    (when-not (zero? (:exit r)) (println (:out r) (:err r)))
    (gate! (and (zero? (:exit r)) (fs/exists? shot)) "headless segel drew the tab bar")
    (when (fs/exists? shot)
      (let [img (read-ppm shot)]
        (doseq [i (range 1 n)
                :let [label (ink img (+ (pill-x i) pad) (+ (pill-x i) pill-w (- pad)))
                      tail (ink img (+ (pill-x i) pill-w -40) (+ (pill-x i) pill-w (- pad)))]]
          (println "  pill" (inc i) "label ink" label "tail ink" tail)
          (gate! (pos? label) (str "pill " (inc i) "'s label draws"))
          (when (< i (dec n))
            (gate! (pos? tail) (str "pill " (inc i) "'s long title fills its pill to the ellipsis"))))
        ;; The short title is centred: its ink's middle is the pill's.
        (let [i (dec n)
              cols (ink-cols img (pill-x i) (+ (pill-x i) pill-w))
              mid (when (seq cols) (/ (+ (apply min cols) (apply max cols)) 2.0 scale))
              want (+ (pill-x i) (/ pill-w 2))]
          (println "  pill" n "label middle" mid "pill middle" want)
          (gate! (and mid (< (Math/abs (- mid want)) 3)) (str "pill " n "'s short label is centred")))
        (doseq [i (range 1 (dec n))
                :let [spill (ink img (+ (pill-x i) pill-w (- pad)) (+ (pill-x (inc i)) pad))]]
          (gate! (zero? spill) (str "nothing draws past pill " (inc i) " (" spill " px of ink in its padding, the gap and the next one's)"))))))
  (catch Exception e (gate! false (str "tab bar: " (ex-message e)))))

;; 2. The glass (T440): over a wallpaper of fine checks, a tab pill's own
;; lens (segel.ui/tab-glass) keeps its face smooth, where the same pill on
;; the panes' lens (:blur true) refracts the sharp backdrop into speckles.
;; Compared on the label-free left part of each face.
(def glass-shot (str dir "/tabbar-glass.ppm"))

(defn wallpaper! []
  (let [ppm (str dir "/wp.ppm") jpg (str dir "/wp.jpg") w 1280 h 800
        px (byte-array (* w h 3))]
    (dotimes [y h]
      (dotimes [x w]
        (let [i (* 3 (+ x (* y w)))
              v (unchecked-byte (if (zero? (mod (+ (quot x 3) (quot y 3)) 2)) 230 20))]
          (aset px i v) (aset px (+ i 1) v) (aset px (+ i 2) v))))
    (with-open [o (java.io.FileOutputStream. ppm)]
      (.write o (.getBytes (str "P6\n" w " " h "\n255\n")))
      (.write o px))
    (p/shell {:out jpg} "cjpeg" "-quality" "95" ppm)
    jpg))

(defn spread
  "Standard deviation of the summed RGB in logical box X Y W H."
  [[w _ ^bytes bs off] x y bw bh]
  (let [vs (vec (for [py (range (long (* scale y)) (long (* scale (+ y bh))))
                      px (range (long (* scale x)) (long (* scale (+ x bw))))
                      :let [i (+ off (* 3 (+ px (* py w))))]]
                  (+ (bit-and 0xff (aget bs i)) (bit-and 0xff (aget bs (inc i))) (bit-and 0xff (aget bs (+ 2 i))))))
        n (count vs) m (/ (reduce + vs) (double n))]
    (Math/sqrt (/ (reduce + (map #(let [d (- % m)] (* d d)) vs)) n))))

;; One tab, as segel.ui draws it at the session's 18 px, at the top; below
;; it the same pill with :blur true.
(def glass-expr
  (str "(segel.core/set-visuals! {:blur true :glass true})"
       "(segel.core/load-wallpaper! " (pr-str (str dir "/wp.jpg")) ")"
       "(let [t (segel.ui/build-ui-tree {:tab-bars [{:x 100 :y 100 :w 400 :h 18 :members [9] :active 0}] :windows {9 {:title \"9 x\"}}} [1600 1000])"
       "      pill (-> t :children first :children first)]"
       "  (segel.core/commit-ui! (update t :children conj {:kind :row :position :absolute :left 100 :top 200 :width 400 :height 18"
       "                                                   :children [(assoc pill :blur true)]})))"
       "(segel.core/screenshot! " (pr-str glass-shot) ")"
       "(segel.core/render-now!)"
       ":done"))

(when (fs/which "cjpeg")
  (try
    (fs/create-dirs (str dir "/home"))
    (fs/create-dirs (str dir "/config/segel"))
    (wallpaper!)
    (let [r (p/shell {:out :string :err :string :continue true :env env} segel-bin "--headless-eval" glass-expr)]
      (when-not (zero? (:exit r)) (println (:out r) (:err r)))
      (gate! (and (zero? (:exit r)) (fs/exists? glass-shot)) "headless segel drew the glass pills")
      (when (fs/exists? glass-shot)
        (let [img (read-ppm glass-shot)
              ;; The face between the round end and the centred label.
              tab (spread img 115 103 90 12)
              plain (spread img 115 203 90 12)]
          (println "  pill face spread: tab lens" (format "%.1f" tab) "panes' lens" (format "%.1f" plain))
          (gate! (< (* 2 tab) plain) "a tab pill's face is smooth glass, not the panes' lens squeezed into it"))))
    (finally (fs/delete-tree dir))))

(if (seq @failures)
  (do (println (count @failures) "failed") (System/exit 1))
  (println "all passed"))
