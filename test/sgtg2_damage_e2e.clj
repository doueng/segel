(load-file "test/patience.clj")

(ns sgtg2-damage-e2e
  "SGTG v2 wakes damage only what they change, run inside
  `segel --headless-eval`. A real SGTG v2 producer
  (test/sgtg2_mock_inbox.zig) draws into a real Wayland window beside a second
  one; the oracle is segel's own damage-check, which repaints every frame in full
  and counts pixels the partial repaint got wrong. While the producer publishes,
  no frame is full-damage and each repaints at most its window; idle, nothing
  repaints; its hang-up repaints the window's own buffer; on a hidden workspace
  its frames repaint nothing. Prints SGTG2-DAMAGE-E2E OK on success."
  (:require [babashka.process :as p]
            [babashka.fs :as fs]
            [clojure.string :as str]
            [segel.core :as core]
            [segel.main :as vm]
            [segel.patience :as patience]
            [segel.state :as state]))

(defn assert! [ok msg]
  (when-not ok (throw (ex-info (str "SGTG2-DAMAGE-E2E FAILED: " msg) {})))
  (println "  ok:" msg))

(defn step! [] (doseq [ev (core/step! 5)] (vm/handle-event! ev)))

(defn pump! [ms] (patience/for-ms step! ms))

(defn pump-until! [pred] (patience/until step! pred))

(defn pump-ms! [ms] (pump! ms))

(defn settle!
  "Pump until a 300 ms stretch composes no frame: with the damage check
  doubling every frame, the last ones land well after they woke."
  []
  (let [quiet? (atom false)]
    (patience/until #(let [f (:frames (vm/perf))]
                       (pump-ms! 300)
                       (reset! quiet? (= f (:frames (vm/perf)))))
                    #(deref quiet?))))

(def client-bin (or (System/getenv "SEGEL_SCENE_CLIENT") "build/scene_client"))
(def mock-bin (or (System/getenv "SEGEL_SGTG2_MOCK") "build/sgtg2_mock_inbox"))
(def tmp-dir (str (fs/create-temp-dir {:prefix "sgtg2-damage-"})))
(def shot (str tmp-dir "/frame.ppm"))
(def env {"WAYLAND_DISPLAY" (core/socket-name) "SEGEL_SOCKET" (core/ipc-path)})
(def sgtg2-socket (str (System/getenv "XDG_RUNTIME_DIR") "/segel-sgtg2-" (core/socket-name) ".sock"))
(def inbox-bg [0x14 0x18 0x20])
(def inbox-wl [0x89 0xb4 0xfa])

(defn by-title [t] (some #(when (= t (:title %)) %) (vm/windows)))

(defn rgb-at [path x y]
  (let [bs (fs/read-all-bytes path)
        [hdr w] (re-find #"^P6\s+(\d+)\s+\d+\s+255\s" (String. bs 0 32 "ISO-8859-1"))
        i (+ (count hdr) (* 3 (+ x (* y (parse-long w)))))]
    (mapv #(bit-and (aget bs (+ i %)) 0xff) [0 1 2])))

(defn near? [a b] (every? #(<= (Math/abs (long %)) 24) (map - a b)))

(defn centre-rgb
  "The frame's pixel at the centre of window ID, rendered now."
  [id]
  (let [{:keys [x y w h]} (some #(when (= id (:id %)) %) (:windows (state/solve-active @vm/wm)))
        [_ _ s] (core/output-size)]
    (core/screenshot! shot)
    (core/render-now!)
    (pump-ms! 30)
    (rgb-at shot (Math/round (* s (+ x (quot w 2)))) (Math/round (* s (+ y 40))))))

(defn mock!
  "Start the producer, tagged with the inbox window's title. It draws one
  frame, then on go! the rest of FRAMES 25 ms apart, and stays attached until
  its stdin closes."
  [frames]
  (let [log (str tmp-dir "/mock-" (System/nanoTime) ".log")]
    {:log log
     :proc (p/process [mock-bin]
                      {:extra-env (assoc env "SGTG2_SOCKET" sgtg2-socket "SGTG2_TAG" "sgtg2-inbox"
                                         "SGTG2_FRAMES" (str frames) "SGTG2_INTERVAL_MS" "25" "SGTG2_HOLD" "1")
                       :in :pipe :out :discard :err log})}))

(defn go!
  "Let the producer publish the rest of its frames."
  [{:keys [proc]}]
  (doto ^java.io.OutputStream (:in proc) (.write (.getBytes "go\n")) (.flush)))

(defn published? [{:keys [log]}] (and (fs/exists? log) (str/includes? (slurp log) "published")))

(defn hang-up! [{:keys [proc]}]
  (.close (:in proc))
  (pump-until! #(not (.isAlive (:proc proc)))))

(defn delta [p0 p1] (into {} (for [k [:frames :full-damage :partial-damage :repaint-px :damage-checked :damage-mismatch]] [k (- (k p1 0) (k p0 0))])))

(println "sgtg2 damage e2e: WAYLAND_DISPLAY" (core/socket-name) "SGTG2" sgtg2-socket)
(assert! (fs/exists? sgtg2-socket) "the SGTG v2 socket is listening")
(core/set-damage-check! true)

(let [a (p/process [client-bin "dev.engstrand.Inbox" "sgtg2-inbox" "89b4fa"] {:extra-env env :in :pipe :out :discard :err :inherit})
      b (p/process [client-bin "google-chrome" "other" "f38ba8"] {:extra-env env :in :pipe :out :discard :err :inherit})
      mocks (atom [])]
  (try
    (assert! (pump-until! #(and (by-title "sgtg2-inbox") (by-title "other"))) "both windows map")
    (pump-until! #(pos? (:barriers (vm/perf))))
    (pump-ms! 300)
    (let [wa (:id (by-title "sgtg2-inbox"))
          {:keys [w h]} (some #(when (= wa (:id %)) %) (:windows (state/solve-active @vm/wm)))
          [ow oh s] (core/output-size)
          win-px (* w h s s)
          m (mock! 80)]
      (swap! mocks conj m)
      (assert! (pump-until! #(near? inbox-bg (centre-rgb wa))) "the producer's frames draw in its window")
      ;; The attach repaints the whole output once (bindSgtg2): let that frame land.
      (settle!)
      (let [p0 (vm/perf)
            _ (go! m)
            _ (assert! (pump-until! #(published? m)) "the producer publishes its burst")
            _ (settle!)
            d (delta p0 (vm/perf))]
        (println "  burst:" (pr-str d) "window px" (long win-px) "output px" (long (* ow oh)))
        (assert! (pos? (:partial-damage d)) "the burst repaints")
        (assert! (zero? (:full-damage d)) "no burst frame is full-damage")
        (assert! (<= (:repaint-px d) (* 1.05 win-px (:frames d))) "each burst frame repaints at most the producer's window")
        (assert! (zero? (:damage-mismatch d)) "the partial repaints match full repaints, pixel for pixel"))
      (let [p0 (vm/perf) _ (pump-ms! 600) d (delta p0 (vm/perf))]
        (println "  idle:" (pr-str d))
        (assert! (zero? (:frames d)) "an idle attached producer repaints nothing"))
      (hang-up! m)
      (assert! (pump-until! #(near? inbox-wl (centre-rgb wa))) "its hang-up repaints the window's own buffer")
      (assert! (zero? (:damage-mismatch (vm/perf))) "no damage-check mismatch so far")
      (vm/focus! wa)
      (pump-ms! 100)
      (vm/move-to-workspace! 2)
      (pump-ms! 500)
      (assert! (not (some #(= wa (:id %)) (:windows (state/solve-active @vm/wm)))) "the inbox window is on a hidden workspace")
      (let [f0 (:frames (vm/perf))
            m2 (mock! 80)]
        (swap! mocks conj m2)
        ;; Its attach and images repaint the output (bindSgtg2) before the burst counts.
        (assert! (pump-until! #(> (:frames (vm/perf)) f0)) "the hidden producer attaches")
        (settle!)
        (let [p0 (vm/perf)
              _ (go! m2)
              _ (assert! (pump-until! #(published? m2)) "the hidden producer publishes its burst")
              _ (settle!)
              d (delta p0 (vm/perf))]
          (println "  hidden:" (pr-str d))
          (assert! (zero? (:frames d)) "a hidden producer's frames repaint nothing"))))
    (finally
      (doseq [{:keys [proc]} @mocks] (p/destroy-tree proc))
      (p/destroy-tree a)
      (p/destroy-tree b)
      (fs/delete-tree tmp-dir))))

(println "SGTG2-DAMAGE-E2E OK")
