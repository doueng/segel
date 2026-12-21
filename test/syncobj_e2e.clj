;; Explicit sync (linux-drm-syncobj-v1): segel must not show a client's buffer
;; before its acquire point signals (T420). segel advertises the protocol, so
;; Mesa's Vulkan WSI (oilfm, Zed) commits while its GPU is still drawing; segel
;; sampled such buffers straight away, and on the M1 half-drawn AGX tiles
;; showed as magenta blocks and streaks while oilfm's cursor moved.
;;
;; Runs inside `segel --headless-eval`. build/syncobj_client (test/syncobj_client.c)
;; shows a finished red buffer, then commits a buffer that stays blue until slow
;; GPU work paints it green, with that work's fence as the acquire point. segel
;; holds such a commit until the point signals, so a screenshot while the work
;; runs must still show the red buffer, and one after it ends the green one.
;; Green while the work runs is a failure too: Mesa's GL driver also fences the
;; dma-buf implicitly, so a buffer sampled too early comes out green here;
;; Vulkan clients (oilfm) have no such fence, and there it shows half-drawn tiles.
;;
;; Usage: SYNCOBJ_CLIENT=build/syncobj_client ./build/segel --headless-eval '(load-file "test/syncobj_e2e.clj")'
;; SYNCOBJ_OUT keeps the screenshots; SYNCOBJ_ITERATIONS sets the shader's work.
(ns syncobj-e2e
  (:require [babashka.fs :as fs]
            [babashka.process :as p]
            [clojure.string :as str]
            [segel.core :as core]
            [segel.default :as defaults]
            [segel.main :as vm]))

(alter-var-root #'defaults/spawn! (constantly (fn [& _] nil)))
(def out (or (System/getenv "SYNCOBJ_OUT") (str (fs/create-temp-dir {:prefix "segel-syncobj-"}))))
(fs/create-dirs out)
(def client-bin (or (System/getenv "SYNCOBJ_CLIENT") "build/syncobj_client"))
(def iterations (or (System/getenv "SYNCOBJ_ITERATIONS") "200000"))

(defn pump! [ms]
  (let [d (+ (System/currentTimeMillis) ms)]
    (loop []
      (doseq [ev (core/step! 2)] (vm/handle-event! ev))
      (when (< (System/currentTimeMillis) d) (recur)))))

(def client-out (str out "/client.out"))
(def client
  (p/process [client-bin iterations]
             {:extra-env {"WAYLAND_DISPLAY" (core/socket-name) "SEGEL_SOCKET" (core/ipc-path) "DISPLAY" ""}
              :out client-out :err :inherit}))

;; The client's lines, each with the time this script first saw it.
(def lines (atom []))
(defn read-lines! []
  (let [ls (if (fs/exists? client-out) (str/split-lines (slurp client-out)) [])
        ls (if (and (seq ls) (str/blank? (last ls))) (butlast ls) ls)
        now (System/currentTimeMillis)]
    (swap! lines (fn [seen] (into seen (map (fn [l] [now l]) (drop (count seen) ls)))))))

(defn await-line
  "Pump until the client prints a line starting with PREFIX; [ms line] or nil."
  [prefix ms]
  (let [d (+ (System/currentTimeMillis) ms)]
    (loop []
      (read-lines!)
      (or (some (fn [[t l]] (when (str/starts-with? l prefix) [t l])) @lines)
          (when-not (some (fn [[_ l]] (str/starts-with? l "error")) @lines)
            (when (< (System/currentTimeMillis) d)
              (doseq [ev (core/step! 1)] (vm/handle-event! ev))
              (recur)))))))

(defn shot! [name]
  (let [path (str out "/" name ".ppm")]
    (core/screenshot! path)
    (core/render-now!)
    (pump! 50)
    path))

(defn read-ppm [path]
  (let [bs (fs/read-all-bytes path)
        header (String. bs 0 (min 64 (alength bs)) "ISO-8859-1")
        [m w h] (re-find #"^P6\s+(\d+)\s+(\d+)\s+\d+\s" header)]
    {:w (parse-long w) :h (parse-long h) :bytes bs :off (count m)}))

(defn colours
  "How many of a 7x7 grid inside window WIN (logical, at SCALE) are red, green, blue or other."
  [path win scale]
  (let [{:keys [w ^bytes bytes off]} (read-ppm path)
        px (fn [x y] (let [i (+ off (* 3 (+ x (* y w))))]
                       (mapv #(bit-and 0xff (aget bytes (+ i %))) [0 1 2])))]
    (frequencies
     (for [fx (range 1 8) fy (range 1 8)
           :let [x (long (* scale (+ (:x win) (* (:w win) (/ fx 8.0)))))
                 y (long (* scale (+ (:y win) (* (:h win) (/ fy 8.0)))))
                 [r g b] (px x y)]]
       (cond (and (> r 200) (< g 60) (< b 60)) :red
             (and (> g 200) (< r 60) (< b 60)) :green
             (and (> b 200) (< r 60) (< g 60)) :blue
             :else :other)))))

(def failures (atom []))
(defn gate! [ok? what]
  (println (if ok? "  ok  " "  FAIL") what)
  (when-not ok? (swap! failures conj what)))

(let [red (await-line "red shown" 15000)]
  (gate! (some? red) (str "the client showed its red buffer " (pr-str (mapv second @lines))))
  (when red
    ;; Keep segel's cursor off the sampled grid.
    (core/inject-pointer! 0.0 0.0)
    (pump! 300)
    (let [win (first (core/scene-windows))
          scale (nth (core/output-size) 2)
          red-shot (shot! "red")
          waits0 (or (:acquire-waits (vm/perf)) 0)
          _ (doto ^java.io.OutputStream (:in client) (.write (.getBytes "go\n")) (.flush))
          committed (await-line "green committed" 10000)]
      (gate! (= {:red 49} (colours red-shot win scale)) "the finished red buffer shows red")
      (gate! (some? committed) "the client committed the slow green buffer")
      (when committed
        ;; Let segel take the commit, then capture at once, well before the shader ends.
        (pump! 30)
        (let [shot-at (System/currentTimeMillis)
              green-shot (shot! "green")
              done (await-line "green done" 20000)
              done-ms (some-> done second (str/split #" ") last parse-double)
              seen (colours green-shot win scale)
              waits (- (or (:acquire-waits (vm/perf)) 0) waits0)]
          (println "  window" (select-keys win [:x :y :w :h]) "shader" done-ms "ms, screenshot after" (- shot-at (first committed)) "ms")
          (gate! (and done-ms (> done-ms (+ 50 (- shot-at (first committed)))))
                 (str "the shader outlasts the screenshot (raise SYNCOBJ_ITERATIONS if not): " done-ms " ms"))
          (gate! (= {:red 49} seen) (str "the old red buffer stays up until the new one's acquire point signals " (pr-str seen)))
          (pump! 100)
          (let [after (colours (shot! "after") win scale)]
            (gate! (= {:green 49} after) (str "the green buffer shows once its point signals " (pr-str after))))
          (gate! (pos? waits) (str "segel counted the held commit (:acquire-waits " waits ")")))))))

(p/destroy client)
(pump! 200)
(println (if (seq @failures) (str (count @failures) " failed; screenshots in " out) "all passed"))
(System/exit (if (seq @failures) 1 0))
