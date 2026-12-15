;; Tab pills spring (T440): with set-visuals! :tab-ms, a tab bar whose pills
;; change (a tab closes, the others grow) draws each pill on its way from
;; where it was to its new rect, a little past it and back, then stops
;; drawing; :tab-ms 0 shows the new bar at once. Headless, no clients: the
;; bar alone, its active pill tinted, read from screenshots.
;;   ./build/segel --headless-eval '(load-file "test/tabmotion_e2e.clj")'
;; TABMOTION_OUT=dir keeps the frames (PPM).
(ns tabmotion-e2e
  (:require [babashka.fs :as fs]
            [segel.core :as core]
            [segel.main :as vm]
            [segel.ui :as ui]))

(def failures (atom []))
(defn- abs [x] (if (neg? x) (- x) x))
(defn check! [ok msg] (when-not ok (swap! failures conj msg) (println "FAIL:" msg)))
(def out (or (System/getenv "TABMOTION_OUT") "/tmp"))

(defn pump! [ms]
  (let [end (+ (System/currentTimeMillis) ms)]
    (loop [] (doseq [ev (core/step! 2)] (vm/handle-event! ev)) (when (< (System/currentTimeMillis) end) (recur)))))

(def scale 1.6)
(defn bar! [members active]
  (core/commit-ui! (ui/build-ui-tree {:tab-bars [{:x 0 :y 0 :w 900 :h 18 :members members :active active}]
                                      :windows (into {} (for [m members] [m {:title (str m " tab")}]))}
                                     [1600 1000])))

(defn active-right
  "The logical x where the active (bright blue) pill that starts the bar
  ends, read along a row above its label: the end of the blue run from x 10."
  [path]
  (let [bs (fs/read-all-bytes path)
        hdr (String. bs 0 32 "ISO-8859-1")
        [m w] (re-find #"^P6\s+(\d+)\s+\d+\s+\d+\s" hdr)
        w (parse-long w) off (count m)
        y (long (* scale 2))
        blue? (fn [x] (let [i (+ off (* 3 (+ x (* y w))))]
                        (and (> (bit-and 255 (aget bs (+ i 2))) 200) (> (bit-and 255 (aget bs (inc i))) 150)
                             (< (bit-and 255 (aget bs i)) 170))))]
    (/ (or (first (remove blue? (range 16 (long (* scale 960))))) 0) scale)))

(defn film!
  "Screenshot every frame or so for MS after a change, then read them:
  [[ms right-edge] ..]. A screenshot costs a few frames at 2560x1600, so a
  slow spring (:tab-ms) gives more of them; its shape does not change."
  [tag ms]
  (let [t0 (System/currentTimeMillis)
        shots (loop [i 0 shots []]
                (let [dt (- (System/currentTimeMillis) t0)]
                  (if (> dt ms)
                    shots
                    (let [f (str out "/tabmotion-" tag "-" (subs (str (+ 1000 i)) 1) ".ppm")]
                      (core/screenshot! f)
                      (pump! 12)
                      (recur (inc i) (conj shots [dt f]))))))]
    ;; Two requests before one frame keep the second.
    (vec (for [[dt f] shots :when (fs/exists? f)] [dt (active-right f)]))))

(core/set-visuals! {:glass false :blur false :tab-ms 1000})
(bar! [1 2 3] 1)
(pump! 300)
(let [w3 (active-right (do (core/screenshot! (str out "/tabmotion-start.ppm")) (pump! 50) (str out "/tabmotion-start.ppm")))
      _ (bar! [1 2] 1)
      seen (film! "close" 1400)
      edges (map second seen)
      target (do (pump! 300) (core/screenshot! (str out "/tabmotion-end.ppm")) (pump! 50) (active-right (str out "/tabmotion-end.ppm")))]
  (println "3 pills: tab 1 ends at" w3 "; after the close:" (pr-str seen))
  (check! (< (abs (- (- target w3) (- (/ (- 900 6) 2.0) (/ (- 900 12) 3.0)))) 2) (str "tab 1 grows from a third to half the bar: " w3 " -> " target))
  ;; A screenshot takes about 90 ms at 2560x1600, so a 1000 ms spring gives a
  ;; few frames on its way up.
  (check! (>= (count (filter #(< (+ w3 5) % (- target 5)) edges)) 2) "it draws in-between widths")
  (check! (some #(> % (+ target 3)) edges) "it springs a little past its width")
  (check! (< (reduce max edges) (+ target 40)) "only a little")
  (check! (< (abs (- (last edges) target)) 1.5) (str "it settles at its width: " (last edges)))
  (let [f0 (:frames (vm/perf))]
    (pump! 300)
    (check! (<= (- (:frames (vm/perf)) f0) 1) "settled, it draws no more frames")))
;; :tab-ms 0, as :reduce: at once.
(core/set-visuals! {:tab-ms 0})
(bar! [1 2 3] 1)
(pump! 100)
(let [seen (film! "reduced" 150)
      w (second (first seen))]
  (check! (every? #(< (abs (- (second %) w)) 1.5) seen) (str "with :tab-ms 0 the bar changes at once: " (pr-str seen))))

(if (seq @failures)
  (do (println "tabmotion e2e:" (count @failures) "failures") (System/exit 1))
  (println "tabmotion e2e: ok"))
