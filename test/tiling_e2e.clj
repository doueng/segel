;; Tiling latency and correctness on real Wayland clients, headless.
;;
;; Runs inside `segel --headless-eval` with test/scene_client.c clients that take
;; 0 ms (fast), 25 ms (Ghostty), 60 ms (Chrome) or 1 s (stuck) to draw a new size.
;; In the spirit of sway's and Hyprland's suites, it drives segel the way the
;; person does (clients opening and closing, and requests over the IPC socket as
;; `segel ctl` sends them) and reads back what is on screen (core/scene-windows),
;; then checks it against the pure model (segel.state/solve-active):
;;
;;   - map-to-tiled: a window's map to the first frame that shows it in its tile
;;   - close-to-retiled: a close to the first frame that shows the others retiled
;;   - first frame at its final size, and no layout waiting out its timeout
;;   - redundant configures: ones that change nothing for the client (each makes
;;     Chrome or Ghostty redraw for nothing)
;;   - the screen matches the model: every tiled window once, no overlaps, all
;;     inside the work area, focus on a window that shows
;;
;; TILING_OUT (default /tmp/segel-tiling) gets metrics.edn. TILING_GATE=1 asserts
;; the gates at the end and exits 1 on a failure; the time budgets among them
;; only with SEGEL_PERF=1 (./check.sh perf), else a miss is printed.
(ns tiling-e2e
  (:require [babashka.fs :as fs]
            [babashka.process :as p]
            [clojure.string :as str]
            [segel.core :as core]
            [segel.default :as defaults]
            [segel.main :as vm]
            [segel.state :as state]))

(def out-dir (or (System/getenv "TILING_OUT") "/tmp/segel-tiling"))
(def gate? (= "1" (System/getenv "TILING_GATE")))
(def client-bin (or (System/getenv "SEGEL_SCENE_CLIENT") "build/scene_client"))
(def segel-bin (or (System/getenv "SEGEL_BIN") "build/segel"))
(fs/create-dirs out-dir)

;; Budgets (ms). A frame at 60 Hz is 16.7 ms; the layout may also wait for the
;; frame it was committed in, so two frames plus scheduling slack.
(def budget {:map-to-tiled-ms 40
             :close-to-retiled-fast-ms 40
             ;; A close waits for the neighbours that grow, up to the layout timeout.
             :close-to-retiled-max-ms 120})

(def metrics (atom {}))
(def failures (atom []))
(defn check! [ok? msg] (when-not ok? (swap! failures conj msg)) ok?)
;; Timing budgets fail on a machine loaded by other work (T436), so they gate
;; only under SEGEL_PERF=1 (./check.sh perf); otherwise a miss is printed.
(defn timing! [ok? msg]
  (if (= "1" (System/getenv "SEGEL_PERF"))
    (check! ok? msg)
    (when-not ok? (println "over budget, not gated (./check.sh perf gates it):" msg)))
  ok?)

(alter-var-root #'defaults/spawn! (constantly (fn [& _] nil)))

(defn pump! [ms]
  (let [deadline (+ (System/currentTimeMillis) ms)]
    (loop []
      (doseq [ev (core/step! 2)] (vm/handle-event! ev))
      (when (< (System/currentTimeMillis) deadline) (recur)))))

(defn pump-until! [pred timeout-ms]
  (let [deadline (+ (System/currentTimeMillis) timeout-ms)]
    (loop []
      (doseq [ev (core/step! 2)] (vm/handle-event! ev))
      (or (pred)
          (if (< (System/currentTimeMillis) deadline) (recur) false)))))

;; ------------------------------------------------------------------ clients

(def env {"WAYLAND_DISPLAY" (core/socket-name) "SEGEL_SOCKET" (core/ipc-path)})
(def client-n (atom 0))

(defn log-lines [file]
  (vec (keep #(when-let [[_ t l] (re-matches #"(\d+) (.*)" %)] [(parse-long t) l])
             (str/split-lines (slurp file)))))

(defn spawn-client! [resize-ms]
  (let [n (swap! client-n inc)
        file (str out-dir "/client-" n ".log")
        _ (spit file "")
        title (str "tile-" n)
        proc (p/process [client-bin "tiling.test" title "336699"]
                        {:extra-env (assoc env "SCENE_RESIZE_MS" (str resize-ms))
                         :out (java.io.File. file) :err :inherit})]
    {:proc proc :file file :title title :resize-ms resize-ms :id (atom nil)}))

(defn lines [c] (log-lines (:file c)))

(defn window-of [c]
  (or @(:id c)
      (when-let [id (some #(when (= (:title c) (:title %)) (:id %)) (vm/windows))]
        (reset! (:id c) id))))

(defn raw [id] (some #(when (= id (:id %)) %) (core/windows-raw)))

(defn configures-since
  "Configure lines C got at or after T0, as [w h activated fullscreen]."
  [c t0]
  (keep (fn [[t l]] (when (>= t t0) (some->> (re-matches #"configure (\d+) (\d+) (\d) (\d)" l) rest (mapv parse-long))))
        (lines c)))

(defn last-configure-before [c t0]
  (last (keep (fn [[t l]] (when (< t t0) (some->> (re-matches #"configure (\d+) (\d+) (\d) (\d)" l) rest (mapv parse-long))))
              (lines c))))

(defn redundant-configures
  "Configures since T0 that repeat the client's previous one exactly."
  [cs t0]
  (reduce + (for [c cs]
              (let [prev (last-configure-before c t0)
                    xs (cons prev (configures-since c t0))]
                (count (filter (fn [[a b]] (and a (= a b))) (partition 2 1 xs)))))))

;; ------------------------------------------------------------------ screen vs model

(defn model-rects []
  (into {} (for [w (:windows (state/solve-active @vm/wm))] [(:id w) (select-keys w [:x :y :w :h])])))

(defn scene-rects []
  (into {} (for [w (core/scene-windows)] [(:id w) (select-keys w [:x :y :w :h])])))

(defn overlap? [a b]
  (and (< (:x a) (+ (:x b) (:w b))) (< (:x b) (+ (:x a) (:w a)))
       (< (:y a) (+ (:y b) (:h b))) (< (:y b) (+ (:y a) (:h a)))))

(defn screen-problems
  "What is wrong with the screen now, judged against the pure model."
  []
  (let [scene (core/scene-windows)
        tiled (remove #(or (:floating %) (:fullscreen %)) scene)
        [vw vh] (:output @vm/wm)
        ws (:active-ws @vm/wm)
        want (set (for [w (vm/windows) :when (and (= ws (:ws w)) (not (:floating w)))] (:id w)))
        ids (map :id tiled)
        f (vm/focused)]
    (cond-> []
      (not= (scene-rects) (model-rects)) (conj [:scene-differs-from-model (scene-rects) (model-rects)])
      (not= (count ids) (count (set ids))) (conj [:tiled-twice ids])
      (and (not-any? :fullscreen scene) (not= want (set ids))) (conj [:tiled-set want (set ids)])
      (some (fn [[a b]] (overlap? a b)) (for [a tiled b tiled :when (< (:id a) (:id b))] [a b])) (conj [:overlap])
      (some #(or (neg? (:x %)) (neg? (:y %)) (> (+ (:x %) (:w %)) vw) (> (+ (:y %) (:h %)) vh)) tiled) (conj [:outside])
      (and f (not-any? #(= f (:id %)) scene)) (conj [:focus-not-shown f]))))

(defn settled?
  "No layout waits, the screen is the model, and every client drew its tile."
  [cs]
  (and (not (:layout-pending (core/perf)))
       (= (scene-rects) (model-rects))
       (every? (fn [w] (and (= (:w w) (:drawn-w w)) (= (:h w) (:drawn-h w)))) (core/scene-windows))
       (every? window-of cs)))

(defn frame-after [t] (first (filter #(>= % t) (core/frame-times))))

;; ------------------------------------------------------------------ actions

(defn open! [cs resize-ms]
  (let [t0 (core/clock-us)
        to0 (:barrier-timeout (core/perf))
        g0 (:gap-frames (core/perf) 0)
        c (spawn-client! resize-ms)
        all (conj cs c)
        shown? #(when-let [id (window-of c)] (pos? (:shown-us (raw id) 0)))
        ok (pump-until! shown? 3000)
        _ (pump-until! #(settled? all) 2000)
        _ (pump! 30)
        r (raw (window-of c))
        id (window-of c)
        commits (keep (fn [[_ l]] (some->> (re-matches #"commit (\d+) (\d+)" l) rest (mapv parse-long))) (lines c))
        tile (get (model-rects) id)]
    [c {:resize-ms resize-ms
        :neighbours (mapv :resize-ms cs)
        :shown (boolean ok)
        :map-to-tiled-ms (when ok (/ (- (:shown-us r) (:mapped-us r)) 1000.0))
        :first-frame-final (= (first commits) [(:w tile) (:h tile)])
        :timeouts (- (:barrier-timeout (core/perf)) to0)
        :gap-frames (- (:gap-frames (core/perf) 0) g0)
        :redundant-configures (redundant-configures cs t0)
        :problems (screen-problems)}]))

(defn close! [cs c]
  (let [id (window-of c)
        others (vec (remove #{c} cs))
        to0 (:barrier-timeout (core/perf))
        t0 (core/clock-us)
        _ (core/close! id)
        retiled (atom nil)
        ok (pump-until! #(do (when (and (nil? @retiled)
                                        (not (contains? (scene-rects) id))
                                        (not (contains? (:windows @vm/wm) id))
                                        (= (scene-rects) (model-rects)))
                               (reset! retiled (core/clock-us)))
                             @retiled)
                        2000)
        _ (pump-until! #(settled? others) 2000)
        _ (pump! 30)]
    @(:proc c)
    {:neighbours (mapv :resize-ms others)
     :close-to-retiled-ms (when ok (/ (- (or (frame-after @retiled) @retiled) t0) 1000.0))
     :timeouts (- (:barrier-timeout (core/perf)) to0)
     :problems (screen-problems)}))

(defn ctl!
  "Send FORM over segel's IPC socket as `segel ctl` does, pumping segel meanwhile."
  [form]
  (let [proc (p/process [segel-bin "ctl" (pr-str form)] {:extra-env env :out :string :err :string})]
    (pump-until! #(not (.isAlive (:proc proc))) 3000)
    (str/trim (:out @proc))))

(defn summary [xs]
  (let [xs (sort (remove nil? xs)) n (count xs)]
    (when (pos? n) {:p50 (nth xs (quot n 2)) :max (last xs) :n n})))

;; ------------------------------------------------------------------ scenarios

(defn scenario!
  "Open four windows whose clients redraw in RESIZE-MS, then close them."
  [resize-ms]
  (let [opens (loop [cs [] runs [] k 0]
                (if (= k 4)
                  {:cs cs :runs runs}
                  (let [[c r] (open! cs resize-ms)] (recur (conj cs c) (conj runs r) (inc k)))))
        cs (:cs opens)
        closes (loop [cs cs runs []]
                 (if (empty? cs)
                   runs
                   (let [c (first cs)] (recur (vec (rest cs)) (conj runs (close! cs c))))))]
    {:open (:runs opens) :close closes}))

(defn ipc-scenario!
  "Workspace moves and switches over the IPC socket; the screen must follow the model."
  []
  (let [cs (reduce (fn [cs _] (conj cs (first (open! cs 0)))) [] (range 3))
        id (window-of (second cs))
        steps [[:move `(segel.main/move-window-to-workspace! ~id 2)]
               [:switch-2 '(segel.main/switch-workspace! 2)]
               [:switch-1 '(segel.main/switch-workspace! 1)]
               [:float '(segel.main/toggle-float!)]
               [:unfloat '(segel.main/toggle-float!)]
               [:fullscreen '(segel.main/toggle-fullscreen!)]
               [:windowed '(segel.main/toggle-fullscreen!)]]
        res (vec (for [[k form] steps]
                   (let [reply (ctl! form)]
                     (pump-until! #(settled? cs) 1500)
                     (pump! 20)
                     {:step k :reply reply :problems (screen-problems)})))]
    (doseq [c cs] (core/close! (window-of c)))
    (pump-until! #(empty? (vm/windows)) 2000)
    {:steps res :windows-reply (ctl! '(count (segel.main/windows)))}))

(defn gate! [m]
  (doseq [[k {:keys [open close]}] (:scenarios m)
          [i o] (map-indexed vector open)]
    (check! (:shown o) (str k " open " i ": never shown"))
    (check! (some? (:map-to-tiled-ms o)) (str k " open " i ": never tiled"))
    (timing! (<= (or (:map-to-tiled-ms o) 1e9) (:map-to-tiled-ms budget))
            (str k " open " i ": map-to-tiled " (:map-to-tiled-ms o) " ms > " (:map-to-tiled-ms budget)))
    (check! (:first-frame-final o) (str k " open " i ": first frame not at its tile size"))
    (check! (zero? (:redundant-configures o)) (str k " open " i ": " (:redundant-configures o) " redundant configures"))
    (check! (zero? (:gap-frames o)) (str k " open " i ": " (:gap-frames o) " frames showed a gap beside a window"))
    (check! (empty? (:problems o)) (str k " open " i ": " (:problems o))))
  (doseq [[k {:keys [close]}] (:scenarios m)
          [i o] (map-indexed vector close)]
    (check! (some? (:close-to-retiled-ms o)) (str k " close " i ": never retiled"))
    (timing! (<= (or (:close-to-retiled-ms o) 1e9)
                (if (= k :fast) (:close-to-retiled-fast-ms budget) (:close-to-retiled-max-ms budget)))
            (str k " close " i ": close-to-retiled " (:close-to-retiled-ms o) " ms"))
    (check! (empty? (:problems o)) (str k " close " i ": " (:problems o))))
  (doseq [k [:fast :ghostty :chrome]]
    (timing! (zero? (reduce + (map :timeouts (get-in m [:scenarios k :open])))) (str k ": an open waited out the layout timeout")))
  (doseq [s (get-in m [:ipc :steps])]
    (check! (empty? (:problems s)) (str "ipc " (:step s) ": " (:problems s))))
  (check! (= "0" (get-in m [:ipc :windows-reply])) (str "ipc: windows left: " (get-in m [:ipc :windows-reply]))))

(defn run! []
  (let [scenarios (into {} (for [[k ms] [[:fast 0] [:ghostty 25] [:chrome 60] [:stuck 1000]]]
                             [k (scenario! ms)]))
        m {:scenarios scenarios
           :ipc (ipc-scenario!)
           :map-to-tiled-ms (into {} (for [[k v] scenarios] [k (summary (map :map-to-tiled-ms (:open v)))]))
           :close-to-retiled-ms (into {} (for [[k v] scenarios] [k (summary (map :close-to-retiled-ms (:close v)))]))
           :open-timeouts (into {} (for [[k v] scenarios] [k (reduce + (map :timeouts (:open v)))]))
           :redundant-configures (into {} (for [[k v] scenarios] [k (reduce + (map :redundant-configures (:open v)))]))}]
    (spit (str out-dir "/metrics.edn") (pr-str m))
    (println "map-to-tiled ms:" (pr-str (:map-to-tiled-ms m)))
    (println "close-to-retiled ms:" (pr-str (:close-to-retiled-ms m)))
    (println "open timeouts:" (pr-str (:open-timeouts m)) "redundant configures:" (pr-str (:redundant-configures m)))
    (when gate? (gate! m))
    (if (seq @failures)
      (do (doseq [f @failures] (println "FAIL" f)) (when gate? (System/exit 1)))
      (println "tiling e2e: ok"))
    m))

(pump! 100)
(run!)
