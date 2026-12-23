;; Live hot-swap of the tab pills' ease (T693): malm swap builds .so files of
;; render/ui_motion.malm with a changed ease, segel loads them into its
;; ui-motion HotSlot while it runs, and the next frames move the pills by them.
;; HOTSWAP_JUMP_SO: :move eases to 1 at once, so a closed tab's neighbour
;; shows its new width from the first frame, with no spring. HOTSWAP_FAULT_SO:
;; :move reads address 0x10; the first frame that eases rolls the slot back
;; to the jump ease, and segel keeps drawing. check.sh builds both.
;;   HOTSWAP_JUMP_SO=.. HOTSWAP_FAULT_SO=.. ./build/segel --headless-eval '(load-file "test/hotswap_e2e.clj")'
(load-file "test/patience.clj")

(ns hotswap-e2e
  (:require [babashka.fs :as fs]
            [segel.core :as core]
            [segel.main :as vm]
            [segel.patience :as patience]
            [segel.ui :as ui]))

;; The bar and its reading, as test/tabmotion_e2e.clj does.
(defn step! [] (doseq [ev (core/step! 2)] (vm/handle-event! ev)))

(defn pump! [ms] (patience/for-ms step! ms))

(def scale 1.6)
(defn bar! [members active]
  (core/commit-ui! (ui/build-ui-tree {:tab-bars [{:x 0 :y 0 :w 900 :h 18 :members members :active active}]
                                      :windows (into {} (for [m members] [m {:title (str m " tab")}]))}
                                     [1600 1000])))

(defn active-right
  "The logical x where the active (bright blue) pill that starts the bar ends."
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

(defn shot-right! [dir tag]
  (let [f (str dir "/" tag ".ppm")] (core/screenshot! f) (pump! 50) (active-right f)))

(defn film!
  "Screenshot every frame or so for MS after a change: [[ms right-edge] ..]."
  [dir tag ms]
  (let [t0 (System/currentTimeMillis)
        shots (loop [i 0 shots []]
                (let [dt (- (System/currentTimeMillis) t0)]
                  (if (> dt ms)
                    shots
                    (let [f (str dir "/" tag "-" (subs (str (+ 1000 i)) 1) ".ppm")]
                      (core/screenshot! f)
                      (pump! 12)
                      (recur (inc i) (conj shots [dt f]))))))]
    (vec (for [[dt f] shots :when (fs/exists? f)] [dt (active-right f)]))))

(def failures (atom []))
(defn check! [ok msg] (println (if ok "ok  " "FAIL:") msg) (when-not ok (swap! failures conj msg)))
(defn- abs [x] (if (neg? x) (- x) x))

(def out (str (fs/create-temp-dir {:prefix "segel-hotswap-"})))

(defn close-tab!
  "Three pills, then tab 3 closes: tab 1's right edge on each frame filmed
  for 700 ms, and where it settles."
  [tag]
  (bar! [1 2 3] 1)
  (pump! 400)
  (let [w3 (shot-right! out (str tag "-start"))
        _ (bar! [1 2] 1)
        edges (map second (film! out tag 700))
        target (do (pump! 1200) (shot-right! out (str tag "-end")))]
    (println tag ": tab 1 ends at" w3 "then" (pr-str edges) "settles at" target)
    {:w3 w3 :edges edges :target target}))

(core/set-visuals! {:glass false :blur false :tab-ms 1000})
(let [static (close-tab! "static")]
  (check! (>= (count (filter #(< (+ (:w3 static) 5) % (- (:target static) 5)) (:edges static))) 2)
          "with the static ease, tab 1 springs through in-between widths")
  (let [r (vm/hotswap-load! :ui-motion (System/getenv "HOTSWAP_JUMP_SO"))]
    (check! (:ok r) (str "segel loads the jump .so into the ui-motion slot: " (pr-str r))))
  (let [jump (close-tab! "jump")]
    (check! (< (abs (- (:target jump) (:target static))) 1.5) "the swap keeps where tab 1 ends")
    (check! (every? #(< (abs (- % (:target jump))) 1.5) (:edges jump))
            "with the jump ease swapped in, tab 1 shows its new width from the first frame"))
  (let [r (vm/hotswap-load! :ui-motion (System/getenv "HOTSWAP_FAULT_SO"))]
    (check! (:ok r) (str "segel loads the faulting .so: " (pr-str r))))
  (let [f0 (:frames (vm/perf))
        fault (close-tab! "fault")
        st (vm/hotswap-status :ui-motion)]
    (check! (> (:frames (vm/perf)) f0) "segel keeps drawing after the ease faults")
    (check! (>= (:rollback-count st) 1) (str "the fault rolled the slot back: " (pr-str st)))
    (check! (= "SIGSEGV" (:last-fault st)) "and says it was SIGSEGV")
    (check! (every? #(< (abs (- % (:target fault))) 1.5) (:edges fault))
            "rolled back to the jump ease, in the same frame: tab 1 still jumps")))

(fs/delete-tree out)
(if (seq @failures)
  (do (println "hotswap e2e:" (count @failures) "failures") (System/exit 1))
  (println "hotswap e2e: ok"))
