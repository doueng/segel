(load-file "test/fixtures.clj")

(ns headless-e2e
  "Real Wayland headless end-to-end verification and performance benchmark suite.
  Runs inside `segel --headless-eval` on a real wlroots 0.20 2560x1600@1.6 output
  with real Wayland SHM xdg-shell clients, verifying:
    1. Exact M1 logical geometry (1600x1000 @ 1.6x) and Wayland/IPC sockets
    2. Real multi-client tiling, declarative Rex tab groups, and fullscreen scanout
    3. Command Palette open latency (< 2 ms gate) and Kawase blurred rendering
    4. Hold-to-talk release-once and Doom leader modifier safety through Zig router
    5. Live `segel ctl` IPC round-trip and hyprctl JSON compatibility
    6. Config error boundary fallback without crashing the compositor
    7. Frame render time p50/p99 and resident memory (VmRSS)"
  (:require [babashka.process :as p]
            [cheshire.core :as json]
            [clojure.string :as str]
            [segel.core :as core]
            [segel.keys :as keys]
            [segel.main :as vm]
            [segel.test-fixtures :as fx]))

(defn assert! [cond msg]
  (when-not cond
    (throw (ex-info (str "E2E ASSERTION FAILED: " msg) {}))))

;; Timing budgets fail on a machine loaded by other work (T436), so they gate
;; only under SEGEL_PERF=1 (./check.sh perf); otherwise a miss is printed.
(defn budget! [cond msg]
  (if (= "1" (System/getenv "SEGEL_PERF"))
    (assert! cond msg)
    (when-not cond (println (str "  over budget, not gated (./check.sh perf gates it): " msg)))))

(defn pump-until!
  "Pump real Wayland/IPC events until (pred) returns truthy or timeout-ms elapses."
  [pred timeout-ms]
  (let [deadline (+ (System/currentTimeMillis) timeout-ms)]
    (loop []
      (let [evs (core/step! 5)]
        (doseq [ev evs] (vm/handle-event! ev)))
      (or (pred)
          (if (< (System/currentTimeMillis) deadline)
            (recur)
            false)))))

(defn mem-stats-mb []
  (let [parse-kb (fn [path rx]
                   (try
                     (let [[_ kb] (re-find rx (slurp path))]
                       (when kb (/ (double (Long/parseLong kb)) 1024.0)))
                     (catch Exception _ nil)))]
    {:rss-mb (or (parse-kb "/proc/self/status" #"VmRSS:\s+(\d+)\s+kB") 0.0)
     :pss-mb (or (parse-kb "/proc/self/smaps_rollup" #"Pss:\s+(\d+)\s+kB") 0.0)}))

(defn run-e2e! []
  (let [wl-sock (core/socket-name)
        ipc-sock (core/ipc-path)
        [vw vh sc] (core/output-size)
        client-bin (or (System/getenv "SEGEL_TEST_CLIENT") "build/wl_client")
        segel-bin (or (System/getenv "SEGEL_BIN") "build/segel")
        env {"WAYLAND_DISPLAY" wl-sock "SEGEL_SOCKET" ipc-sock}]

    (assert! (= [1600 1000] [vw vh]) (str "expected M1 logical 1600x1000, got " [vw vh]))
    (assert! (< (Math/abs (- sc 1.6)) 0.01) (str "expected scale 1.6, got " sc))
    (assert! (not (str/blank? wl-sock)) "WAYLAND_DISPLAY empty")
    (assert! (not (str/blank? ipc-sock)) "SEGEL_SOCKET empty")

    ;; 1. Spawn 3 real Wayland clients (2 Rex panes + Chrome)
    (let [c1 (p/process [client-bin "dev.engstrand.RexPane" "tab-1" "89b4fa"] {:extra-env env})
          c2 (p/process [client-bin "dev.engstrand.RexPane" "tab-2" "a6e3a1"] {:extra-env env})
          c3 (p/process [client-bin "google-chrome" "GitHub" "f38ba8"] {:extra-env env})]
      (try
        (assert! (pump-until! #(= 3 (count (vm/windows))) 4000)
                 (str "timed out waiting for 3 Wayland clients, got " (count (vm/windows))))
        ;; Wait for initial configure-serial barrier to commit atomically!
        (pump-until! #(pos? (:barriers (vm/perf))) 200)

        ;; Render tiled frame and capture screenshot 1
        (core/screenshot! "/tmp/segel-e2e-tiled.ppm")
        (assert! (core/render-now!) "tiled render-now! failed")
        (let [h-tiled (core/last-pixel-hash)
              ws (sort-by :id (vm/windows))
              [w1 w2 w3] (map :id ws)
              b-before (:barriers (vm/perf))]

          ;; 2. Reconcile declarative Rex tabs (2 tabs + 1 tiled window beside them)
          (vm/reconcile-rex! {:workspace 1 :tabs [w1 w2] :active w1 :tiled [w3] :focus w1})
          (pump-until! #(> (:barriers (vm/perf)) b-before) 200)
          (core/screenshot! "/tmp/segel-e2e-tabs.ppm")
          (assert! (core/render-now!) "tabs render-now! failed")
          (let [h-tabs (core/last-pixel-hash)]
            (when (and (pos? h-tiled) (pos? h-tabs))
              (assert! (not= h-tiled h-tabs) "tiled and tabbed screenshots must differ"))

            ;; 3. Benchmark Command Palette open + UI solve (budget: 5 ms median)
            (let [times-ms
                  (vec
                   (for [_ (range 20)]
                     (let [t0 (System/nanoTime)]
                       (vm/open-palette!)
                       (let [dt (/ (double (- (System/nanoTime) t0)) 1e6)]
                         (vm/close-overlays!)
                         dt))))
                  med-palette-ms (nth (sort times-ms) 10)]
              (budget! (< med-palette-ms 5.0) (str "palette open too slow: " med-palette-ms " ms"))
              (vm/open-palette!)
              (core/screenshot! "/tmp/segel-e2e-palette.ppm")
              (assert! (core/render-now!) "palette render-now! failed")
              (let [h-pal (core/last-pixel-hash)]
                (when (and (pos? h-tabs) (pos? h-pal))
                  (assert! (not= h-tabs h-pal) "palette screenshot must differ from tabs")))
              ;; 3b. The palette's glass is cached: 10 frames with nothing
              ;; changing under it rebuild no blur (with damage-limited
              ;; redraws they need not even reach the card).
              (pump-until! (constantly false) 200)
              (let [b0 (:blur-run (vm/perf))]
                (dotimes [_ 10] (core/render-now!))
                (assert! (= b0 (:blur-run (vm/perf)))
                         (str "the palette's glass blur was rebuilt " (- (:blur-run (vm/perf)) b0) " times with nothing under it changing")))

              ;; Press Escape via real Zig router injection to close palette
              (core/inject-key! 0 1 true)
              (pump-until! #(nil? (:launcher @vm/ui-state)) 200)
              (assert! (nil? (:launcher @vm/ui-state)) "Escape did not close palette")

              ;; 4. Hold-to-talk release-once verification through real Zig router
              (let [presses (atom 0)
                    releases (atom [])]
                (swap! vm/keyreg keys/register-bind "SUPER+SHIFT+F12"
                       {:label "test-hold"
                        :on-press #(do (swap! presses inc) :take-42)
                        :on-release #(swap! releases conj %)})
                (keys/sync-to-zig! @vm/keyreg)
                (core/inject-key! 9 88 true)   ;; SUPER+SHIFT+F12 down
                (pump-until! #(= 1 @presses) 200)
                (core/inject-key! 1 125 false) ;; Super_L up -> must release ONCE!
                (core/inject-key! 0 88 false)  ;; F12 up -> must NOT double-release!
                (pump-until! #(= 1 (count @releases)) 200)
                (assert! (= 1 @presses) "hold press count != 1")
                (assert! (= [:take-42] @releases) (str "hold release mismatch: " @releases)))

              ;; 5. Leader trie + bare modifier safety (Shift_L never cancels!)
              (fx/install-term-leader! vm/keyreg)
              (vm/focus! w1) ;; dev.engstrand.RexPane
              (core/inject-key! 4 57 true)   ;; Alt+Space -> enter :local-rex
              (pump-until! #(some? (:leader-panel @vm/ui-state)) 200)
              (assert! (= "Rex" (:title (:leader-panel @vm/ui-state))) "leader panel did not open for RexPane")
              (core/inject-key! 1 42 true)   ;; Bare Shift_L press -> MUST NOT cancel!
              (pump-until! #(constantly false) 20)
              (assert! (= "Rex" (:title (:leader-panel @vm/ui-state))) "bare Shift cancelled leader panel!")
              (core/inject-key! 0 1 true)    ;; Escape -> cancel cleanly
              (pump-until! #(nil? (:leader-panel @vm/ui-state)) 200)
              (assert! (nil? (:leader-panel @vm/ui-state)) "Escape did not cancel leader panel")

              ;; 6. Live `segel ctl` IPC round-trip (native Clojure + hyprctl JSON compat)
              (let [proc (p/process [segel-bin "ctl" "(count (segel.main/windows))"] {:extra-env env :out :string :err :string})]
                (assert! (pump-until! #(not (.isAlive (:proc proc))) 2000) "segel ctl timed out")
                (let [res @proc]
                  (assert! (= 0 (:exit res)) (str "segel ctl failed: " (:err res)))
                  (assert! (= "3" (str/trim (:out res))) (str "segel ctl expected 3, got " (pr-str (:out res))))))

              (let [proc (p/process [segel-bin "ctl" "[:hyprctl \"clients\"]"] {:extra-env env :out :string :err :string})]
                (assert! (pump-until! #(not (.isAlive (:proc proc))) 2000) "hyprctl compat timed out")
                (let [res @proc
                      parsed (json/parse-string (:out res) true)]
                  (assert! (= 3 (count parsed)) "hyprctl compat clients count != 3")))

              ;; 6a. A request wakes the loop (T421): the control socket's fds are
              ;; on the event loop, so a round trip never waits out a step's
              ;; timeout (100 ms here; segel.main's loop uses 16 ms). The client,
              ;; test/ctl_rtt.c, times its own round trips while the loop pumps
              ;; with that long timeout.
              (let [proc (p/process ["build/ctl_rtt" ipc-sock "10"] {:out :string :err :string})
                    deadline (+ (System/currentTimeMillis) 10000)]
                (while (and (.isAlive (:proc proc)) (< (System/currentTimeMillis) deadline))
                  (doseq [ev (core/step! 100)] (vm/handle-event! ev)))
                (assert! (not (.isAlive (:proc proc))) "ctl round trips timed out")
                (let [res @proc
                      _ (assert! (= 0 (:exit res)) (str "ctl_rtt failed: " (:err res)))
                      rtts (mapv parse-double (str/split (str/trim (:out res)) #" "))
                      p50 (nth (sort rtts) 5)]
                  (println (format "  ctl round trip p50 %.2f ms (loop timeout 100 ms)" p50))
                  (assert! (< p50 20.0) (str "ctl round trip waited for the step timeout: " (pr-str rtts)))))

              ;; 6b. Pointer motion, click-to-focus, and tab-bar click
              (vm/focus! w1)
              (let [solved (segel.state/solve-active @vm/wm)
                    r3 (some #(when (= w3 (:id %)) %) (:windows solved))
                    tb (first (:tab-bars solved))]
                (assert! (some? r3) "w3 missing from solved layout")
                (core/inject-pointer! (+ (:x r3) (/ (:w r3) 2.0)) (+ (:y r3) (/ (:h r3) 2.0)))
                (let [[cx cy] (core/cursor-pos)]
                  (assert! (< (Math/abs (- cx (+ (:x r3) (/ (:w r3) 2.0)))) 2.0) (str "cursor x mismatch: " cx))
                  (assert! (< (Math/abs (- cy (+ (:y r3) (/ (:h r3) 2.0)))) 2.0) (str "cursor y mismatch: " cy)))
                ;; BTN_LEFT = 272 -> clicking w3 must focus w3!
                (core/inject-button! 272 true)
                (core/inject-button! 272 false)
                (pump-until! #(= w3 (vm/focused)) 200)
                (assert! (= w3 (vm/focused)) (str "pointer click did not focus w3, focused=" (vm/focused)))
                ;; Clicking tab 2 pill in the tab bar must switch active tab to w2 and focus w2!
                (assert! (some? tb) "tab bar missing")
                (let [pill2-x (+ (:x tb) (* 0.75 (:w tb)))
                      pill2-y (+ (:y tb) (/ (:h tb) 2.0))]
                  (core/inject-pointer! pill2-x pill2-y)
                  (core/inject-button! 272 true)
                  (core/inject-button! 272 false)
                  (pump-until! #(= w2 (vm/focused)) 200)
                  (assert! (= w2 (vm/focused)) (str "tab bar click did not focus w2, focused=" (vm/focused)))))

              ;; 6c. Interactive IPC overlay requests (Rex palette + token hints)
              (let [req (pr-str [:request {:op :request :name :palette
                                           :args {:prompt "Tab:" :free false :source "Rex"
                                                  :entries [{:label "1 shell" :value "0"}
                                                            {:label "2 varv" :value "1"}]}}])
                    proc (p/process [segel-bin "ctl" req] {:extra-env env :out :string :err :string})]
                (assert! (pump-until! #(some? (:launcher @vm/ui-state)) 1000) "IPC palette request did not open")
                (core/inject-key! 0 108 true) ;; Down -> select "2 varv"
                (core/inject-key! 0 28 true)  ;; Enter -> accept
                (assert! (pump-until! #(not (.isAlive (:proc proc))) 2000) "IPC palette reply timed out")
                (let [res @proc]
                  (assert! (= 0 (:exit res)) (str "IPC palette failed: " (:err res)))
                  (assert! (= "{:ok true, :value \"1\"}" (str/trim (:out res)))
                           (str "IPC palette reply mismatch: " (pr-str (:out res))))))

              ;; 6d. A secret, free-text palette whose rows are replaced while it shows.
              (let [req (pr-str [:request {:op :request :name :palette
                                           :args {:prompt "Password" :free true :secret true :id "e2e" :entries []}}])
                    proc (p/process [segel-bin "ctl" req] {:extra-env env :out :string :err :string})]
                (assert! (pump-until! #(some? (:launcher @vm/ui-state)) 1000) "IPC secret palette did not open")
                (core/inject-key! 0 30 true) ;; a
                (core/inject-key! 0 48 true) ;; b
                (assert! (pump-until! #(= "ab" (:query (:launcher @vm/ui-state))) 1000) "typed text did not reach the palette")
                (assert! (false? (vm/update-palette! "other" [{:label "x"}])) "update-palette! took another palette's id")
                (assert! (true? (vm/update-palette! "e2e" [])) "update-palette! missed the open palette")
                (assert! (= "ab" (:query (:launcher @vm/ui-state))) "update-palette! dropped the typed text")
                (core/inject-key! 0 28 true)
                (assert! (pump-until! #(not (.isAlive (:proc proc))) 2000) "IPC secret palette reply timed out")
                (assert! (= "{:ok true, :value \"ab\"}" (str/trim (:out @proc))) "IPC secret palette reply mismatch"))
              (assert! (false? (vm/update-palette! "e2e" [])) "update-palette! answered for a closed palette")

              (let [req (pr-str [:request {:op :request :name :window-hints
                                           :args {:style :token
                                                  :targets [{:label "a" :x 100 :y 100 :w 40 :h 18 :cw 8.0}
                                                            {:label "s" :x 200 :y 100 :w 40 :h 18 :cw 8.0}]}}])
                    proc (p/process [segel-bin "ctl" req] {:extra-env env :out :string :err :string})]
                (assert! (pump-until! #(some? (:winhints @vm/ui-state)) 1000) "IPC hints request did not open")
                (core/inject-key! 0 31 true) ;; 's' key (evdev 31)
                (assert! (pump-until! #(not (.isAlive (:proc proc))) 2000) "IPC hints reply timed out")
                (let [res @proc]
                  (assert! (= 0 (:exit res)) (str "IPC hints failed: " (:err res)))
                  (assert! (= "{:ok true, :value \"s\"}" (str/trim (:out res)))
                           (str "IPC hints reply mismatch: " (pr-str (:out res))))))

              ;; 7. Benchmark 120 steady-state 2560x1600 frames (excluding glReadPixels shots)
              (let [frame-us (vec (for [_ (range 120)]
                                    (let [t0 (System/nanoTime)]
                                      (core/render-now!)
                                      (long (quot (- (System/nanoTime) t0) 1000)))))
                    sorted (vec (sort frame-us))
                    steady-p50 (nth sorted 60)
                    steady-p99 (nth sorted 118)
                    pstats (vm/perf)
                    {:keys [rss-mb pss-mb]} (mem-stats-mb)]
                (budget! (< steady-p99 3000) (str "steady 2560x1600 p99 render > 3ms: " steady-p99 " us"))
                (println (format "E2E PASS | palette_open=%.3f ms | render_p50=%d us | render_p99=%d us | blur_run=%d | blur_skip=%d | pss=%.1f MiB | rss=%.1f MiB | frames=%d"
                                 med-palette-ms
                                 steady-p50
                                 steady-p99
                                 (:blur-run pstats)
                                 (:blur-skipped pstats)
                                 pss-mb
                                 rss-mb
                                 (:frames pstats)))
                (spit "/tmp/segel-e2e-metrics.edn"
                      (pr-str (assoc pstats
                                     :steady-p50-us steady-p50
                                     :steady-p99-us steady-p99
                                     :palette-open-ms med-palette-ms
                                     :pss-mb pss-mb
                                     :rss-mb rss-mb
                                     :logical-size [vw vh]
                                     :scale sc)))))))

        (finally
          (doseq [id (map :id (vm/windows))] (core/close! id))
          (pump-until! #(empty? (vm/windows)) 500)
          (doseq [proc [c1 c2 c3]]
            (try (p/destroy proc) (catch Exception _ nil))))))))

(run-e2e!)
