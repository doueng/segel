#!/usr/bin/env snabb
;; Does each tab pill keep its title inside it (T365)? Boots headless segel
;; (GLES, 2560x1600 @ 1.6) and draws a tab bar of four pills: a short active
;; one, then two titles far longer than a pill (one with ● and ·, one with
;; wide CJK and combining characters), then a short one. It reads the frame:
;; the gap after each pill and the next pill's left padding hold no glyph ink,
;; every label draws, and the long ones end in an ellipsis inside their pill.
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
              3 {:title (apply str "4 " (repeat 12 "漢字のタイトル é́ ● "))}
              4 {:title "5 agy"}})
(def shot (str out-dir "/tabbar.ppm"))

;; The pills as segel.ui lays them out: equal widths, 2 px apart, 8 px padding.
(def gap 2)
(def n (count (:members bar)))
(def pill-w (quot (- (:w bar) (* gap (dec n))) n))
(defn pill-x [i] (* i (+ pill-w gap)))

(defn segel-expr []
  (str "(segel.core/commit-ui! (segel.ui/build-ui-tree {:tab-bars [" (pr-str bar) "] :windows " (pr-str windows) "} [1600 1000]))"
       "(segel.core/screenshot! " (pr-str shot) ")"
       "(segel.core/render-now!)"
       ":done"))

(defn read-ppm [path]
  (let [bs (fs/read-all-bytes path)
        header (String. bs 0 (min 64 (alength bs)) "ISO-8859-1")
        [m w h] (re-find #"^P6\s+(\d+)\s+(\d+)\s+\d+\s" header)]
    [(parse-long w) (parse-long h) bs (count m)]))

(defn ink
  "Light glyph pixels (the inactive label colour on the dark pill) in the
  logical columns [X0 X1) of the bar's rows."
  [[w _ ^bytes bs off] x0 x1]
  (let [px0 (long (Math/ceil (* scale x0))) px1 (long (Math/floor (* scale x1)))
        py1 (long (* scale (:h bar)))]
    (count (for [y (range 0 py1) x (range px0 (min w px1))
                 :let [i (+ off (* 3 (+ x (* y w))))
                       r (bit-and 0xff (aget bs i)) g (bit-and 0xff (aget bs (inc i))) b (bit-and 0xff (aget bs (+ 2 i)))]
                 :when (> (+ r g b) 330)]
             1))))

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
                :let [label (ink img (+ (pill-x i) 8) (+ (pill-x i) 60))
                      tail (ink img (+ (pill-x i) pill-w -40) (+ (pill-x i) pill-w -8))]]
          (println "  pill" (inc i) "label ink" label "tail ink" tail)
          (gate! (pos? label) (str "pill " (inc i) "'s label draws"))
          (when (< i (dec n))
            (gate! (pos? tail) (str "pill " (inc i) "'s long title fills its pill to the ellipsis"))))
        (doseq [i (range 1 (dec n))
                :let [spill (ink img (+ (pill-x i) pill-w -8) (+ (pill-x (inc i)) 8))]]
          (gate! (zero? spill) (str "nothing draws past pill " (inc i) " (" spill " px of ink in its padding, the gap and the next one's)"))))))
  (finally (when-not (System/getenv "TABBAR_OUT") (fs/delete-tree dir))))

(if (seq @failures)
  (do (println (count @failures) "failed") (System/exit 1))
  (println "all passed"))
