#!/usr/bin/env snabb
;; Touchpad replay corpus: real human evdev logs from ChromiumOS touchpad-tests
;; (BSD, test/corpus/LICENSE.chromiumos), rescaled onto the M1 Apple SPI
;; trackpad and written as segel .evtrace files (SGLEVTR1, src/input/evdev.zig
;; TraceHeader/TraceRecord) for the Zig corpus PBT (src/tests.zig, "pbt: touchpad
;; corpus") and the Bombadil harness's replay action.
;;
;;   snabb test/touch_corpus.bb build OUT_DIR
;;       test/corpus/chromeos_touchpad.txt.gz -> OUT_DIR/NN.evtrace + OUT_DIR/manifest.tsv
;;   snabb test/touch_corpus.bb import CHECKOUT
;;       re-curate the vendored subset from a touchpad-tests checkout
;;
;; Rescaling: each platform's observed position box maps affinely onto the M1
;; range; touch size and pressure scale with it (the source pads' size in mm is
;; unknown, so palm sizes are approximate and nothing gates on them). Every trace
;; ends with all fingers and buttons up, as a real one does.
(require '[babashka.fs :as fs]
         '[clojure.java.io :as io]
         '[clojure.string :as str])

(def corpus "test/corpus/chromeos_touchpad.txt.gz")

;; M1 Apple SPI trackpad (evdev.zig TraceHeader defaults).
(def m1 {:x0 -5600 :x1 5705 :y0 -7400 :y1 200 :res 95.0 :major-res (/ 1600.0 22.0)})
(def m1-width-mm (/ (- (:x1 m1) (:x0 m1)) (:res m1)))
(def pressure-top 150) ; below segel's Force Touch deep-press threshold (180)

(def categories ["palm" "thumb" "pinch" "scroll" "swipe" "fling" "click" "tap" "drag"])
(def mice #{"magicmouse" "ms-precision-mouse-1.0" "logitech-m650-1.0" "logitech-t620"})

;; ---------------------------------------------------------------- import

(defn category [name]
  (some #(when (str/includes? (str/lower-case name) %) %) categories))

(defn validators
  "Validator class names the test's .py expects and forbids, e.g. ButtonDown."
  [py]
  (if-not (fs/exists? py)
    [[] []]
    (let [src (slurp py)
          [exp unexp] (str/split src #"fuzzy\.unexpected" 2)
          names #(vec (distinct (map second (re-seq #"(\w+)Validator\(" (or % "")))))]
      [(names (last (str/split (or exp "") #"fuzzy\.expected" 2))) (names unexp)])))

(defn abs-box
  "Observed position box, max touch major and max pressure over LOG-TEXTS."
  [log-texts]
  (let [vals (fn [code] (for [t log-texts
                              [_ v] (re-seq (re-pattern (str "(?m)^E: \\S+ 0003 " code " (-?\\d+)$")) t)]
                          (parse-long v)))
        xs (vals "0035") ys (vals "0036")]
    {:x0 (apply min xs) :x1 (apply max xs) :y0 (apply min ys) :y1 (apply max ys)
     :major (apply max 1 (vals "0030")) :pmax (apply max 1 (vals "003a"))}))

(defn import! [checkout]
  (let [tests (fs/path checkout "tests")
        commit (str/trim (:out (babashka.process/sh "git" "-C" (str checkout) "rev-parse" "HEAD")))
        logs (->> (fs/glob tests "**/*.log") (map str) sort)
        plat #(first (str/split (str (fs/relativize tests %)) #"/"))
        events #(count (re-seq #"(?m)^E:" (slurp %)))
        mt-b? #(str/includes? (slurp %) " 0003 002f ")
        cand (filter #(and (not (mice (plat %))) (category (fs/file-name %))
                           (<= (events %) 2500) (mt-b? %))
                     logs)
        ;; Up to 7 per category, round-robin over platforms for variety.
        sel (distinct
             (for [c categories
                   f (let [by-plat (vals (group-by plat (sort (filter #(= c (category (fs/file-name %))) cand))))]
                       (take 7 (remove nil? (apply concat (apply map vector (map #(take 7 (concat % (repeat nil))) by-plat))))))]
               f))
        boxes (into {} (for [[p fs*] (group-by plat (filter mt-b? logs))]
                         [p (abs-box (map slurp fs*))]))]
    (with-open [w (io/writer (java.util.zip.GZIPOutputStream. (io/output-stream corpus)))]
      (.write w (str "# chromiumos/platform/touchpad-tests " commit " (BSD, see LICENSE.chromiumos)\n"))
      (doseq [f sel
              :let [{:keys [x0 x1 y0 y1 major pmax]} (boxes (plat f))
                    [exp unexp] (validators (str/replace f #"\.log$" ".py"))]]
        (.write w (format "T %s cat=%s box=%d,%d,%d,%d major=%d pmax=%d expect=%s unexpect=%s\n"
                          (str (fs/relativize tests f)) (category (fs/file-name f))
                          x0 x1 y0 y1 major pmax (str/join "," exp) (str/join "," unexp)))
        (doseq [l (str/split-lines (slurp f)) :when (str/starts-with? l "E: ")]
          (.write w (str l "\n")))))
    (println "wrote" corpus (count sel) "traces from" commit)))

;; ---------------------------------------------------------------- build

(defn parse-corpus
  "[{:name :cat :box {...} :expect [..] :unexpect [..] :events [[sec usec type code value] ...]}]"
  []
  (with-open [r (io/reader (java.util.zip.GZIPInputStream. (io/input-stream corpus)))]
    (->> (line-seq r)
         (reduce (fn [acc l]
                   (cond
                     (str/starts-with? l "T ")
                     (let [[_ name & kvs] (str/split l #" ")
                           kv (into {} (map #(let [[k v] (str/split % #"=" 2)] [(keyword k) (or v "")]) kvs))
                           [x0 x1 y0 y1] (map parse-long (str/split (:box kv) #","))
                           names #(if (str/blank? %) [] (str/split % #","))]
                       (conj acc {:name name :cat (:cat kv)
                                  :box {:x0 x0 :x1 x1 :y0 y0 :y1 y1
                                        :major (parse-long (:major kv)) :pmax (parse-long (:pmax kv))}
                                  :expect (names (:expect kv)) :unexpect (names (:unexpect kv))
                                  :events []}))
                     (str/starts-with? l "E: ")
                     (let [[_ ts ty co v] (str/split l #" ")
                           [s u] (str/split ts #"\.")]
                       (update-in acc [(dec (count acc)) :events] conj
                                  [(parse-long s) (parse-long u) (Long/parseLong ty 16) (Long/parseLong co 16) (parse-long v)]))
                     :else acc))
                 []))))

(def kept-abs #{0x2f 0x30 0x31 0x35 0x36 0x39 0x3a})

(defn rescale
  "Map one source trace onto M1 units and time from 1 s; drop events segel
  ignores (single-touch ABS, MSC); end with every finger and button up."
  [{:keys [box events]}]
  (let [{:keys [x0 x1 y0 y1 pmax]} box
        sx (/ (- (:x1 m1) (:x0 m1)) (double (max 1 (- x1 x0))))
        sy (/ (- (:y1 m1) (:y0 m1)) (double (max 1 (- y1 y0))))
        ;; size: source units -> mm as if the pad were M1-wide -> M1 major units
        size-k (* (/ m1-width-mm (max 1 (- x1 x0))) (:major-res m1))
        [s0 u0] (first events)
        t0 (+ (* s0 1000000) u0)
        retime (fn [s u] (let [t (+ 1000000 (- (+ (* s 1000000) u) t0))] [(quot t 1000000) (mod t 1000000)]))
        conv (fn [[s u ty co v]]
               (let [[s' u'] (retime s u)]
                 (case (long ty)
                   0 [s' u' ty co v]
                   1 (when (or (= co 0x110) (<= 0x145 co 0x14f)) [s' u' ty co v])
                   3 (when (kept-abs co)
                       [s' u' ty co
                        (case (long co)
                          0x35 (Math/round (+ (:x0 m1) (* sx (- v x0))))
                          0x36 (Math/round (+ (:y0 m1) (* sy (- v y0))))
                          (0x30 0x31) (Math/round (* size-k v))
                          0x3a (Math/round (/ (* pressure-top (max 0 v)) (double pmax)))
                          v)])
                   nil)))
        out (vec (keep conv events))
        ;; what is still down at the end
        st (reduce (fn [st [_ _ ty co v]]
                     (cond (and (= ty 3) (= co 0x2f)) (assoc st :slot v)
                           (and (= ty 3) (= co 0x39)) (update st :ids (if (neg? v) disj conj) (:slot st))
                           (= ty 1) (update st :keys (if (zero? v) disj conj) co)
                           :else st))
                   {:slot 0 :ids #{} :keys #{}} out)
        [ls lu] (let [[s u] (peek out)] [s u])
        tl (+ (* ls 1000000) lu 10000)
        [es eu] [(quot tl 1000000) (mod tl 1000000)]
        tail (concat (mapcat (fn [slot] [[es eu 3 0x2f slot] [es eu 3 0x39 -1]]) (sort (:ids st)))
                     (map (fn [k] [es eu 1 k 0]) (sort (:keys st)))
                     [[es eu 0 0 0]])]
    (into out tail)))

(defn evtrace-bytes [events]
  (let [bb (doto (java.nio.ByteBuffer/allocate (+ 48 (* 32 (count events))))
             (.order java.nio.ByteOrder/LITTLE_ENDIAN))]
    (.put bb (.getBytes "SGLEVTR1" "US-ASCII"))
    (.putInt bb 1) (.putInt bb (count events))
    (.putInt bb (:x0 m1)) (.putInt bb (:x1 m1)) (.putInt bb (:y0 m1)) (.putInt bb (:y1 m1))
    (.putFloat bb (float (:res m1))) (.putFloat bb (float (:res m1)))
    (.putFloat bb (float (:major-res m1))) (.putFloat bb (float (:major-res m1)))
    (doseq [[s u ty co v] events]
      (.putLong bb s) (.putLong bb u) (.putShort bb (unchecked-short ty)) (.putShort bb (unchecked-short co))
      (.putInt bb (unchecked-int v)) (.put bb (byte 3)) (.put bb (byte 0)) (.put bb (byte-array 6)))
    (.array bb)))

(defn build! [out-dir]
  (fs/create-dirs out-dir)
  (let [traces (parse-corpus)
        lines (for [[i t] (map-indexed vector traces)
                    :let [file (format "%02d.evtrace" i)
                          evs (rescale t)]]
                (do (with-open [o (io/output-stream (str (fs/path out-dir file)))]
                      (.write o ^bytes (evtrace-bytes evs)))
                    ;; file, name, category, records, forbidden validators
                    (str/join "\t" [file (:name t) (:cat t) (count evs) (str/join "," (:unexpect t))])))]
    (spit (str (fs/path out-dir "manifest.tsv")) (str (str/join "\n" lines) "\n"))
    (println "built" (count traces) "traces in" out-dir)))

(let [[cmd arg] *command-line-args*]
  (case cmd
    "build" (build! (or arg (throw (ex-info "usage: build OUT_DIR" {}))))
    "import" (import! (or arg (throw (ex-info "usage: import CHECKOUT" {}))))
    (do (println "usage: snabb test/touch_corpus.bb build OUT_DIR | import CHECKOUT") (System/exit 2))))
