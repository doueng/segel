#!/usr/bin/env snabb
;; Do notifications draw emoji in colour, ZWJ sequences as one glyph?
;; Boots headless segel (GLES, 2560x1600 @ 1.6) and shows one notification at
;; a time, saving each frame, then measures the toast's colourful pixels:
;; plain text has none, emoji have many, and the family emoji written with
;; ZWJs (one glyph) is far narrower than the same three people without them.
;; Saves sample.ppm, a notification with several emoji, ZWJ sequences and λ,
;; in $EMOJI_OUT when set.
;;
;; Usage: SEGEL_BIN=build/segel bb test/emoji_e2e.bb
(require '[babashka.fs :as fs]
         '[babashka.process :as p]
         '[clojure.string :as str])

(def segel-bin (str (fs/absolutize (or (System/getenv "SEGEL_BIN") "build/segel"))))
(def dir (str (fs/create-temp-dir {:prefix "segel-emoji-"})))
(def out-dir (or (System/getenv "EMOJI_OUT") dir))
(fs/create-dirs out-dir)

(def zwj "\u200D")
(def cases
  {:plain ["Build passed" ""]
   :family-zwj [(str "\uD83D\uDC68" zwj "\uD83D\uDC69" zwj "\uD83D\uDC67") ""]
   :family-apart ["\uD83D\uDC68\uD83D\uDC69\uD83D\uDC67" ""]
   :keycap ["1\uFE0F\u20E3" ""]
   :keycap-plain ["1" ""]
   :sample ["Build \uD83C\uDF89 passed \u03BB"
            (str "family \uD83D\uDC68" zwj "\uD83D\uDC69" zwj "\uD83D\uDC67" zwj "\uD83D\uDC66"
                 " thumbs \uD83D\uDC4D\uD83C\uDFFD\n"
                 "flag \uD83C\uDDF8\uD83C\uDDEA keycap 1\uFE0F\u20E3 heart \u2764\uFE0F\n"
                 "rainbow \uD83C\uDFF3\uFE0F" zwj "\uD83C\uDF08 \u03BBx.x \uD83D\uDE80")]})

(defn shot-path [k] (str out-dir "/" (name k) ".ppm"))

(defn segel-expr []
  ;; Plain cards: a glass card's bright rim would count as glyph ink.
  (str "(segel.core/set-visuals! {:blur false}) (doseq [[k [s b]] '" (pr-str (into [] (map (fn [[k v]] [(shot-path k) v]) cases))) "]"
       "  (swap! segel.main/ui-state assoc :notifications [])"
       "  (segel.main/notify! s b :timeout-ms 0 :id 1)"
       "  (segel.core/screenshot! k)"
       "  (segel.core/render-now!))"
       ":done"))

(defn read-ppm
  "[w h bytes] of a binary P6 PPM."
  [path]
  (let [bs (fs/read-all-bytes path)
        header (String. bs 0 (min 64 (alength bs)) "ISO-8859-1")
        [_ w h mx :as m] (re-find #"^P6\s+(\d+)\s+(\d+)\s+(\d+)\s" header)]
    [(parse-long w) (parse-long h) bs (count (first m))]))

(defn pixels-where
  "Count and x extent of the pixels in the toast's area (right 374 logical
  px of the top 160, at scale 1.6) that pass (PRED r g b)."
  [path pred]
  (let [[w h ^bytes bs off] (read-ppm path)
        x0 (long (* 1.6 (- (/ w 1.6) 374))) y1 (min h (long (* 1.6 160)))]
    (loop [y 0 x x0 n 0 lo Long/MAX_VALUE hi -1]
      (cond (>= y y1) {:n n :width (if (neg? hi) 0 (inc (- hi lo)))}
            (>= x w) (recur (inc y) x0 n lo hi)
            :else (let [i (+ off (* 3 (+ x (* y w))))
                        r (bit-and 0xff (aget bs i)) g (bit-and 0xff (aget bs (inc i))) b (bit-and 0xff (aget bs (+ 2 i)))]
                    (if (pred r g b)
                      (recur y (inc x) (inc n) (min lo x) (max hi x))
                      (recur y (inc x) n lo hi)))))))

(defn colourful [path]
  (pixels-where path (fn [r g b] (> (- (max r g b) (min r g b)) 60))))

(defn ink
  "Glyph pixels: much lighter than the toast's dark fill."
  [path]
  (pixels-where path (fn [r g b] (> (+ r g b) 330))))

(def failures (atom []))
(defn gate! [ok? what]
  (println (if ok? "  ok  " "  FAIL") what)
  (when-not ok? (swap! failures conj what)))

(def env
  (-> (into {} (System/getenv))
      (dissoc "SEGEL_SOCKET")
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
    (gate! (zero? (:exit r)) "headless segel showed the notifications")
    (gate! (every? #(fs/exists? (shot-path %)) (keys cases)) "every frame saved")
    (when (every? #(fs/exists? (shot-path %)) (keys cases))
      (let [m (into {} (map (fn [k] [k (colourful (shot-path k))]) (keys cases)))
            i (into {} (map (fn [k] [k (ink (shot-path k))]) [:family-zwj :family-apart :keycap :keycap-plain]))]
        (println "  colourful pixels:" (pr-str m))
        (println "  ink:" (pr-str i))
        (gate! (< (:n (:plain m)) 50) "plain text draws no colour")
        (gate! (> (:n (:family-apart m)) 300) "man, woman and girl draw in colour")
        (gate! (> (:n (:sample m)) 1500) "the sample's emoji draw in colour")
        ;; Noto draws the family as one grey tile, so measure its ink, not colour.
        (gate! (> (:n (:family-zwj i)) 150) "the ZWJ family draws")
        (gate! (> (:width (:family-apart i)) (* 2.2 (:width (:family-zwj i))))
               (format "the ZWJ family is one glyph: %d px wide, three apart %d px"
                       (:width (:family-zwj i)) (:width (:family-apart i))))
        (gate! (> (:n (:keycap i)) (* 3 (:n (:keycap-plain i))))
               (format "the keycap 1 is the emoji, not a plain 1 (%d vs %d px)"
                       (:n (:keycap i)) (:n (:keycap-plain i)))))))
  (finally (when-not (System/getenv "EMOJI_OUT") (fs/delete-tree dir))))

(if (seq @failures)
  (do (println (count @failures) "failed") (System/exit 1))
  (println "all passed"))
