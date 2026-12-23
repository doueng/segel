;; Day-in-the-life smoothness scenarios for segel.
;;
;; Runs inside `segel --headless-eval` with real Wayland clients (test/scene_client.c)
;; that take as long to redraw at a new size as Ghostty (25 ms) and Chrome (60 ms).
;; Each scenario drives segel through its real key router or its IPC entry points,
;; the way the person does on the laptop, and measures what they would feel:
;;
;;   - input-to-frame: key press to the first frame that shows the result
;;   - settle: key press until every visible window shows a buffer of its new size
;;   - mismatch frames: frames that showed a window stretched or cropped to a rect
;;     it had not drawn yet (reads as flicker or wobble)
;;   - configures: xdg configures sent to clients per action; one a window did not
;;     need makes it redraw for nothing, and a size it then loses again is a flap
;;   - intermediate layouts: layouts committed between the start and the end state
;;     of one action (each can show for a frame: the flicker through tab 1)
;;   - focus: segel's focus, the Zig seat's and the client's keyboard focus agree
;;   - frame pacing while a client animates, and hidden clients' frame callbacks
;;
;; SMOOTH_OUT (default: a fresh directory) gets metrics.edn and screenshots.
;; SMOOTH_GATE=1 also asserts the regression gates at the end; the timed ones
;; (late frames, layouts that waited out the barrier) only with SEGEL_PERF=1
;; (./check.sh perf), else a miss is printed.
(load-file "test/fixtures.clj")
(load-file "test/patience.clj")
(load-file "test/scratch.clj")

(ns smooth-e2e
  (:require [babashka.fs :as fs]
            [babashka.process :as p]
            [clojure.string :as str]
            [segel.core :as core]
            [segel.default :as defaults]
            [segel.main :as vm]
            [segel.patience :as patience]
            [segel.scratch :as scratch]
            [segel.state :as state]
            [segel.test-fixtures :as fx]))

(def out-dir (scratch/dir "SMOOTH_OUT"))
(def gate? (= "1" (System/getenv "SMOOTH_GATE")))
(def client-bin (or (System/getenv "SEGEL_SCENE_CLIENT") "build/scene_client"))

;; Natives older segel builds lack (resolved late so they can still be measured).
(def set-lid! (some-> (resolve 'segel.core/set-lid!) deref))
(def outputs-of (some-> (resolve 'segel.core/outputs) deref))

(def metrics (atom {}))
(def failures (atom []))
(defn record! [k v] (swap! metrics assoc k v) v)
(defn check! [ok? msg] (when-not ok? (swap! failures conj msg)) ok?)
;; Timing budgets fail on a machine loaded by other work (T436), so they gate
;; only under SEGEL_PERF=1 (./check.sh perf); otherwise a miss is printed.
(defn timing! [ok? msg]
  (if (= "1" (System/getenv "SEGEL_PERF"))
    (check! ok? msg)
    (when-not ok? (println "over budget, not gated (./check.sh perf gates it):" msg)))
  ok?)

;; Every spawn! a binding makes is recorded instead of run: no real mux-tab,
;; kaj, wpctl or Chrome may start from a test (they would reach the live session).
(def spawned (atom []))
(alter-var-root #'defaults/spawn! (constantly (fn [& cmd] (swap! spawned conj (vec cmd)) nil)))

;; Every layout segel commits, with the ids it shows, for intermediate-layout counts.
(def layouts (atom []))
(let [orig core/commit-layout!]
  (alter-var-root #'core/commit-layout!
                  (constantly (fn [wins]
                                (swap! layouts conj {:t (core/clock-us) :ids (mapv :id wins)})
                                (orig wins)))))

(defn step! [] (doseq [ev (core/step! 2)] (vm/handle-event! ev)))

(defn pump! [ms] (patience/for-ms step! ms))

(defn pump-until! [pred] (patience/until step! pred))

;; ------------------------------------------------------------------ clients

(def env {"WAYLAND_DISPLAY" (core/socket-name) "SEGEL_SOCKET" (core/ipc-path)})

(defn- read-log
  "The client's stdout file as [[time-us line] ...]: read on demand, since a
  reader thread would only run when segel's loop lets it."
  [file]
  (let [cache (atom [0 []])]
    (reify clojure.lang.IDeref
      (deref [_]
        (let [size (fs/size file)]
          (if (= size (first @cache))
            (second @cache)
            (let [lines (vec (keep #(when-let [[_ t l] (re-matches #"(\d+) (.*)" %)] [(parse-long t) l])
                                   (str/split-lines (slurp file))))]
              (reset! cache [size lines])
              lines)))))))

(def client-n (atom 0))
(def said-n (atom 0))

(defn spawn-client!
  "Start a scene client; (:log c) derefs to its lines as [time-us line]."
  [app-id title color resize-ms]
  (let [file (str out-dir "/client-" (swap! client-n inc) ".log")
        _ (spit file "")
        proc (p/process [client-bin app-id title color]
                        {:extra-env (assoc env "SCENE_RESIZE_MS" (str resize-ms))
                         :out (java.io.File. file) :err :inherit})]
    {:proc proc :log (read-log file) :app-id app-id :title title :in (:in proc) :id (atom nil)}))

(defn send! [c line]
  (let [w (:in c)]
    (.write w (.getBytes (str line "\n") "UTF-8"))
    (.flush w)))

(defn lines-since [c t0 prefix]
  (keep (fn [[t l]] (when (and (>= t t0) (str/starts-with? l prefix)) [t l])) @(:log c)))

(defn wait-line!
  "Pump until client C printed a line that starts with PREFIX since T0 (us); the line."
  [c t0 prefix]
  (pump-until! #(second (last (lines-since c t0 prefix)))))

(defn window-of
  "C's window id: found by class and title once, then kept (titles change)."
  [c]
  (let [id @(:id c)]
    (if (and id (get-in @vm/wm [:windows id]))
      id
      (when-not id
        (when-let [found (some #(when (and (= (:app-id c) (:class %)) (= (:title c) (:title %))) (:id %)) (vm/windows))]
          (reset! (:id c) found))))))

;; ------------------------------------------------------------------ probes

(defn visible-rects []
  (into {} (for [w (:windows (state/solve-active @vm/wm))] [(:id w) w])))

(defn drawn-size
  "The last buffer size client C committed, or nil."
  [c]
  (some->> @(:log c) (keep (fn [[_ l]] (re-matches #"commit (\d+) (\d+)" l))) last rest (mapv parse-long)))

(defn last-commit-time [c]
  (some->> @(:log c) (filter (fn [[_ l]] (str/starts-with? l "commit"))) last first))

(defn settled?
  "No layout waits on a client and every visible client drew its rect's size.
  The model must have the output's size first: until its change is handled, the
  layout for the old output still looks settled."
  [clients]
  (let [rects (visible-rects)]
    (and (= (:output @vm/wm) (vec (take 2 (core/output-size))))
         (not (:layout-pending (core/perf)))
         (every? (fn [c]
                   (let [id (window-of c) r (get rects id)]
                     (or (nil? r) (nil? id)
                         (= [(long (:w r)) (long (:h r))] (drawn-size c)))))
                 clients))))

(defn frame-after
  "Start time of the first frame at or after T (us), or nil."
  [t]
  (first (filter #(>= % t) (core/frame-times))))

(defn said!
  "Send LINE to client C and pump until segel acted on it: C sends the title
  after it on the same connection, so segel hears of that last."
  [c line]
  (let [mark (str "after " line " " (swap! said-n inc))]
    (send! c line)
    (send! c (str "title " mark))
    (check! (pump-until! #(= mark (get-in @vm/wm [:windows (window-of c) :title])))
            (str "segel never heard from a client after " line))))

(defn- focus-now [clients]
  (let [f (vm/focused)
        zig (let [z (:seat-focus (core/perf))] (when (pos? z) z))
        holder (some (fn [c]
                       (let [kb (keep (fn [[_ l]] (#{"kbd enter" "kbd leave"} l)) @(:log c))]
                         (when (= "kbd enter" (last kb)) (window-of c))))
                     clients)]
    {:segel f :zig zig :client holder :ok (boolean (and f (= f holder zig)))}))

(defn focus-agrees?
  "segel's focus, the Zig seat focus and the client keyboard focus agree, once
  the clients heard of it; the last state seen when they never do."
  [clients]
  (pump-until! #(:ok (focus-now clients)))
  (focus-now clients))

(defn configures-since [clients t0]
  (reduce + (map #(count (lines-since % t0 "configure")) clients)))

(defn press!
  "Press and release MODS+KEY through segel's real key router."
  [mods key]
  (core/inject-key! mods key true)
  (core/inject-key! mods key false))

(defn measure!
  "Run ACTION (a fn), then pump until settled. Returns timings and counts."
  [clients action]
  (let [m0 (:mismatch-frames (core/perf))
        l0 (count @layouts)
        t0 (core/clock-us)]
    (action)
    (let [ok (pump-until! #(settled? clients))
          _ (pump! 40)
          t-settle (max t0
                        (+ (:staged-at-us (core/perf) 0) (:flip-wait-us (core/perf) 0))
                        (reduce max 0 (keep #(let [t (last-commit-time %)] (when (and t (>= t t0)) t)) clients)))
          first-frame (or (frame-after t0) t-settle)
          settle-frame (or (frame-after t-settle) t-settle)]
      {:settled ok
       :input-to-frame-ms (/ (- first-frame t0) 1000.0)
       :settle-ms (/ (- settle-frame t0) 1000.0)
       :mismatch-frames (- (:mismatch-frames (core/perf)) m0)
       :configures (configures-since clients t0)
       :layouts (- (count @layouts) l0)
       :layout-ids (mapv :ids (subvec @layouts l0))})))

(defn summary [runs k]
  (let [xs (sort (map k runs)) n (count xs)]
    (when (pos? n)
      {:p50 (nth xs (quot n 2)) :max (last xs) :sum (reduce + xs) :n n})))

(defn shot! [name]
  (core/screenshot! (str out-dir "/" name ".ppm"))
  (core/render-now!))

;; ------------------------------------------------------------------ scenarios

(defn open-window!
  "Open a client the way Super+Enter or the launcher does; time map and settle."
  [all app-id title color resize-ms]
  (let [t0 (core/clock-us)
        m0 (:mismatch-frames (core/perf))
        g0 (:gap-frames (core/perf) 0)
        c (spawn-client! app-id title color resize-ms)
        clients (conj all c)]
    (pump-until! #(window-of c))
    (let [t-map (core/clock-us)
          ok (pump-until! #(settled? clients))
          _ (pump! 40)
          t-set (max (+ (:staged-at-us (core/perf) 0) (:flip-wait-us (core/perf) 0))
                     (reduce max 0 (keep last-commit-time clients)))]
      [c {:mapped-ms (/ (- (or (some->> (lines-since c 0 "commit") first first) t-map) t0) 1000.0)
          :settle-ms (/ (- (or (frame-after t-set) t-set) t0) 1000.0)
          :settled ok
          :mismatch-frames (- (:mismatch-frames (core/perf)) m0)
          :gap-frames (- (:gap-frames (core/perf) 0) g0)
          :first-sizes (mapv second (take 3 (lines-since c 0 "commit")))
          :focus (focus-agrees? clients)}])))

(defn attach-keyboard!
  "A virtual keyboard, so clients get keyboard focus as on the laptop."
  []
  (let [kb (p/process [(str (fs/parent client-bin) "/vkbd_hold")] {:extra-env env :err :inherit})
        rdr (java.io.BufferedReader. (java.io.InputStreamReader. (:out kb)))
        ready (future (.readLine rdr))]
    (pump-until! #(realized? ready))
    (check! (= "ready" (deref ready 10 nil)) "virtual keyboard did not attach")
    kb))

(defn gate!
  "Smoothness regressions as gates. Each names what the person
  would see if it came back."
  [m]
  (let [ok? #(get-in % [:focus :ok])]
    (doseq [[i o] (map-indexed vector (:open m))]
      ;; A new window shows at once and its neighbours, clipped to their new
      ;; tiles, catch up (:mismatch-frames); nothing may show a gap.
      (check! (zero? (:gap-frames o)) (str "open " i ": frames with a gap beside a window while opening: " (:gap-frames o)))
      (check! (apply = (map #(re-find #"\d+ \d+" %) (take 2 (:first-sizes o))))
              (str "open " i ": first frame not at its final size: " (:first-sizes o)))
      (check! (ok? o) (str "open " i ": new window not focused: " (:focus o))))
    (let [ws (:ws-switch m)]
      (check! (zero? (get-in ws [:mismatch-frames :sum])) "workspace switch showed stretched windows")
      (check! (zero? (:stray-key-events ws)) (str "Alt+N leaked key releases into windows: " (:stray-key-events ws)))
      (check! (zero? (:size-flaps ws)) "a window's size flapped on workspace switches")
      (check! (<= (get-in ws [:layouts :max]) 1) "a workspace switch committed more than one layout")
      (check! (ok? ws) (str "focus disagrees after switching: " (:focus ws))))
    (let [rt (:kaj-tab-switch m) se (:super-enter m)]
      (check! (zero? (get-in rt [:mismatch-frames :sum])) "Kaj tab switch showed a stretched tab")
      (check! (<= (get-in rt [:layouts :max]) 1) "a Kaj tab switch committed more than one layout")
      (check! (<= (get-in se [:layouts :max]) 1) "Super+Enter's focus then reconcile showed an intermediate layout")
      (check! (zero? (:flicker-through-other-tab se)) "Super+Enter flickered through another tab")
      (check! (ok? rt) (str "focus disagrees after tab switches: " (:focus rt))))
    (let [ov (:overlays m)]
      (check! (and (:leader-open ov) (:palette-open ov) (:hints-open ov)) "an overlay did not open")
      (doseq [k [:leader :palette :hints]]
        (check! (zero? (get-in ov [k :configures])) (str (name k) " sent configures to windows"))
        (check! (zero? (get-in ov [k :layouts])) (str (name k) " re-committed the window layout")))
      (check! (zero? (+ (:palette-typing-configures ov) (:close-configures ov))) "typing in or closing an overlay touched windows")
      (check! (ok? ov) (str "focus disagrees after overlays: " (:focus ov))))
    (check! (zero? (get-in m [:title-churn :layouts])) "title changes re-committed the layout (each redraws the screen)")
    (check! (<= (get-in m [:hidden-anim :frame-callbacks-per-s]) 2) "a hidden window still gets frame callbacks (runs at 60 fps unseen)")
    (check! (get-in m [:fullscreen-requests :fullscreen-after-two-requests]) "asking for fullscreen twice toggled it off")
    (check! (get-in m [:fullscreen-requests :windowed-after-leave]) "a client could not leave fullscreen")
    (check! (get-in m [:hotplug :running]) "segel died on output hotplug")
    (let [hp (:hotplug m)]
      (check! (= [1600 1000] (get-in hp [:mirror :output])) "plugging a monitor changed the panel's layout")
      (check! (get-in hp [:mirror :monitor-on]) "a plugged monitor stayed dark")
      (check! (get-in hp [:docked :monitor-on]) "closing the lid turned the monitor off")
      (check! (get-in hp [:docked :panel-off]) "closing the lid left the panel on")
      (check! (= [2560 1440] (get-in hp [:docked :output])) (str "lid closed: layout not sized for the monitor: " (get-in hp [:docked :output])))
      (check! (get-in hp [:docked :fits]) "lid closed: windows hang off the monitor")
      (check! (get-in hp [:docked :frames]) "lid closed: no frames on the monitor")
      (check! (ok? (:docked hp)) (str "lid closed: focus lost: " (get-in hp [:docked :focus])))
      (check! (and (get-in hp [:undocked :panel-on]) (= [1600 1000] (get-in hp [:undocked :output])) (get-in hp [:undocked :fits]))
              "opening the lid did not bring the panel's layout back")
      (check! (get-in hp [:lid-alone :running]) "closing the lid with no monitor stopped segel")
      (check! (and (get-in hp [:reopened :panel-on]) (get-in hp [:reopened :frames])) "the panel stayed dark after reopening the lid"))
    (check! (ok? (:hotplug m)) (str "focus lost on hotplug: " (get-in m [:hotplug :focus])))
    (check! (ok? (:close m)) (str "focus after closing a window: " (get-in m [:close :focus])))
    (let [ac (:activation m)]
      (check! (:token ac) "no xdg-activation token for a key press")
      (check! (not (get-in ac [:bare :focused-chrome])) "a window took focus without the person's input")
      (check! (get-in ac [:bare :urgent]) "an activation request without input was dropped, not marked urgent")
      (check! (some-> (get-in ac [:bare :palette-first]) (str/starts-with? "● ")) "a window that wants attention is not first in the palette")
      (check! (get-in ac [:linked :focused-chrome]) "a link clicked in a terminal did not bring Chrome forward")
      (check! (ok? (:linked ac)) (str "focus after activation: " (get-in ac [:linked :focus])))
      (check! (zero? (get-in ac [:linked :mismatch-frames] 0)) "activation showed a stretched window"))
    (timing! (<= (get-in m [:pacing :late-frames] 0) 2) (str "frames late while a client animates: " (:pacing m)))
    (timing! (<= (get-in m [:perf :barrier-timeout]) 1) (str "layouts gave up waiting for clients: " (get-in m [:perf :barrier-timeout])))
    (when (seq @failures)
      (throw (ex-info (str "SMOOTHNESS GATES FAILED:\n  " (str/join "\n  " @failures)) {})))
    (println "smooth: all gates pass")))

(defn run! []
  (println "smooth: segel" (core/output-size))
  (def kbd (attach-keyboard!))
  ;; 1. Morning: a terminal, Chrome, a second terminal (open time, first frame size).
  (let [[t1 o1] (open-window! [] "dev.engstrand.KajPane" "tab-1" "89b4fa" 25)
        [ch o2] (open-window! [t1] "google-chrome" "Inbox - Chrome" "f38ba8" 60)
        [t2 o3] (open-window! [t1 ch] "dev.engstrand.KajPane" "tab-2" "a6e3a1" 25)
        all [t1 ch t2]]
    (record! :open [o1 o2 o3])
    (shot! "01-three-windows")

    ;; 2. Move Chrome to workspace 2 (Alt+Shift+2), then hop between 1 and 2 with
    ;;    Alt+1 / Alt+2 twenty times (windows used to flap on a switch).
    (vm/focus! (window-of ch))
    (pump! 30)
    (record! :move-chrome (measure! all #(press! 5 3)))
    (let [t-phase (core/clock-us)
          runs (vec (for [i (range 20)]
                      (measure! all #(press! 4 (if (even? i) 3 2)))))
          ;; A flap: a configure whose size differs from the one before it.
          sizes (fn [c] (let [ss (keep (fn [[_ l]] (second (re-matches #"configure (\d+ \d+) .*" l)))
                                       (lines-since c t-phase "configure"))]
                          (count (filter (fn [[a b]] (not= a b)) (partition 2 1 ss)))))
          strays (fn [c] (count (lines-since c t-phase "key ")))]
      (record! :ws-switch {:input-to-frame-ms (summary runs :input-to-frame-ms)
                           :settle-ms (summary runs :settle-ms)
                           :mismatch-frames (summary runs :mismatch-frames)
                           :configures (summary runs :configures)
                           :layouts (summary runs :layouts)
                           :size-flaps (+ (sizes t1) (sizes ch) (sizes t2))
                           :stray-key-events (+ (strays t1) (strays ch) (strays t2))
                           :focus (focus-agrees? all)}))
    (press! 4 2) (pump! 50)

    ;; 3. Kaj tabs: put both terminals in one tab group, then switch tabs the way
    ;;    brygga does (one reconcile per switch), and with Super+Enter's
    ;;    focus-then-reconcile.
    (let [a (window-of t1) b (window-of t2)]
      (vm/reconcile-kaj! {:workspace 1 :tabs [a b] :active a :tiled [] :focus a})
      (pump-until! #(settled? all))
      (shot! "02-kaj-tabs")
      (let [runs (vec (for [i (range 10)]
                        (let [to (if (even? i) b a)]
                          (measure! all #(vm/reconcile-kaj! {:workspace 1 :tabs [a b] :active to :tiled [] :focus to})))))
            via-focus (vec (for [i (range 6)]
                             (let [to (if (even? i) b a)]
                               (measure! all #(do (vm/focus! to)
                                                  (vm/reconcile-kaj! {:workspace 1 :tabs [a b] :active to :tiled [] :focus to}))))))]
        (record! :kaj-tab-switch {:input-to-frame-ms (summary runs :input-to-frame-ms)
                                  :settle-ms (summary runs :settle-ms)
                                  :configures (summary runs :configures)
                                  :mismatch-frames (summary runs :mismatch-frames)
                                  :layouts (summary runs :layouts)
                                  :focus (focus-agrees? all)})
        (record! :super-enter {:layouts (summary via-focus :layouts)
                               :configures (summary via-focus :configures)
                               :mismatch-frames (summary via-focus :mismatch-frames)
                               :flicker-through-other-tab
                               (count (filter (fn [r] (some #(and (= 1 (count %)) (not= % (last (:layout-ids r)))) (butlast (:layout-ids r))))
                                              via-focus))})))

    ;; 4. Leader, palette and hints: overlays must not touch windows.
    (fx/install-term-leader! vm/keyreg)
    (vm/focus! (window-of t1))
    (pump! 30)
    (let [leader (measure! all #(core/inject-key! 4 57 true))
          _ (core/inject-key! 4 57 false)
          leader-open (some? (:leader-panel @vm/ui-state))
          _ (shot! "03-leader")
          esc (measure! all #(press! 0 1))
          pal (measure! all #(press! 8 57))
          pal-open (some? (:launcher @vm/ui-state))
          _ (shot! "04-palette")
          typing (vec (for [k [46 35 18]] (measure! all #(press! 0 k))))
          esc2 (measure! all #(press! 0 1))
          hints (measure! all #(press! 8 33))
          hints-open (some? (:winhints @vm/ui-state))
          _ (shot! "05-hints")
          esc3 (measure! all #(press! 0 1))]
      (record! :overlays {:leader (select-keys leader [:input-to-frame-ms :configures :layouts])
                          :leader-open leader-open
                          :palette (select-keys pal [:input-to-frame-ms :configures :layouts])
                          :palette-open pal-open
                          :palette-typing-ms (summary typing :input-to-frame-ms)
                          :palette-typing-configures (reduce + (map :configures typing))
                          :hints (select-keys hints [:input-to-frame-ms :configures :layouts])
                          :hints-open hints-open
                          :close-configures (+ (:configures esc) (:configures esc2) (:configures esc3))
                          :focus (focus-agrees? all)}))

    ;; 5. Title churn: a busy terminal retitles itself 100 times (prompt, progress).
    (let [t0 (core/clock-us) l0 (count @layouts) f0 (count (core/frame-times))]
      (dotimes [i 100] (send! t1 (str "title build " i "%")))
      (pump! 600)
      (record! :title-churn {:configures (configures-since all t0)
                             :layouts (- (count @layouts) l0)}))

    ;; 6. Hidden work: Chrome animates on workspace 2 while the person is on 1.
    (send! ch "anim")
    (pump! 100)
    (let [count-of (fn []
                     (let [n (count (lines-since ch 0 "frames"))]
                       (send! ch "count")
                       (pump-until! #(> (count (lines-since ch 0 "frames")) n))
                       (some->> (lines-since ch 0 "frames") last second (re-find #"\d+") parse-long)))
          n0 (count-of)]
      (pump! 1000)
      (record! :hidden-anim {:frame-callbacks-per-s (- (count-of) n0)}))

    ;; 7. Frame pacing while a visible client animates (Chrome on screen, video).
    (press! 4 3)
    (pump! 300)
    (let [t0 (core/clock-us)]
      (pump! 1500)
      (let [ts (filter #(>= % t0) (core/frame-times))
            gaps (map #(/ (- %2 %1) 1000.0) ts (rest ts))
            sorted (vec (sort gaps))
            n (count sorted)]
        (record! :pacing (when (pos? n)
                           {:frames (inc n)
                            :fps (/ (inc n) 1.5)
                            :gap-p50-ms (nth sorted (quot n 2))
                            :gap-p99-ms (nth sorted (min (dec n) (quot (* 99 n) 100)))
                            :gap-max-ms (peek sorted)
                            :late-frames (count (filter #(> % 25.0) gaps))
                            :render-p50-us (:p50-us (core/perf))
                            :render-p99-us (:p99-us (core/perf))}))))
    (shot! "06-chrome-ws2")
    (press! 4 2)
    (pump! 100)

    ;; 8. A client asks for fullscreen twice (a video player does) and once to leave.
    (let [a (window-of t1)]
      (vm/focus! a)
      (pump! 30)
      (said! t1 "fs")
      (said! t1 "fs")
      (let [fs-after-two (= a (get-in @vm/wm [:ws-fullscreen 1]))]
        (said! t1 "unfs")
        (record! :fullscreen-requests {:fullscreen-after-two-requests fs-after-two
                                       :windowed-after-leave (nil? (get-in @vm/wm [:ws-fullscreen 1]))})))

    ;; 9. A monitor (USB-C, 27\" 1440p) comes, the lid closes and opens on it,
    ;;    it goes, and the lid closes with no monitor.
    (if-not (and set-lid! outputs-of)
      (record! :hotplug {:skipped "this segel has no set-lid! or outputs"})
     (let [fits? (fn [[w h]] (every? (fn [r] (and (<= (+ (:x r) (:w r)) w) (<= (+ (:y r) (:h r)) h)))
                                     (vals (visible-rects))))
           on? (fn [pred] (boolean (some #(and (pred %) (:enabled %)) (outputs-of))))
           ;; Something must change to draw: segel repaints only damage, so a
           ;; key that changes nothing draws no frame.
           frames-run? (fn [] (let [f0 (:frames (core/perf))]
                                (vm/open-palette!)
                                (let [drew (pump-until! #(> (:frames (core/perf)) f0))]
                                  (vm/close-overlays!) (pump! 120)
                                  drew)))
           before (visible-rects)
           added (core/add-headless-output! 2560 1440)
           _ (pump! 200)
           mirror {:output (vec (take 2 (core/output-size)))
                   :monitor-on (on? (complement :internal))
                   :layout-kept (= (set (keys before)) (set (keys (visible-rects))))
                   :outputs (outputs-of)}
           _ (set-lid! true)
           _ (pump-until! #(settled? all))
           docked {:output (vec (take 2 (core/output-size)))
                   :panel-off (not (on? :internal))
                   :monitor-on (on? (complement :internal))
                   :fits (fits? (take 2 (core/output-size)))
                   :frames (frames-run?)
                   :focus (focus-agrees? all)}
           _ (shot! "07-docked-lid-closed")
           _ (set-lid! false)
           _ (pump-until! #(settled? all))
           undocked {:output (vec (take 2 (core/output-size)))
                     :panel-on (on? :internal)
                     :fits (fits? (take 2 (core/output-size)))}
           removed (core/remove-output! -1)
           _ (pump! 200)
           _ (set-lid! true)
           _ (pump! 200)
           lid-alone {:running (core/running?) :panel-off (not (on? :internal))}
           _ (set-lid! false)
           _ (pump! 200)
           reopened {:panel-on (on? :internal) :frames (frames-run?) :output (vec (take 2 (core/output-size)))}]
       (record! :hotplug {:added added :removed removed
                          :mirror (dissoc mirror :outputs) :mirror-outputs (:outputs mirror)
                          :docked docked :undocked undocked
                          :lid-alone lid-alone :reopened reopened
                          :running (core/running?)
                          :focus (focus-agrees? all)})))

    ;; 10. Close windows: focus goes to the previous one, no window is left blank.
    (vm/focus! (window-of t2))
    (pump! 30)
    (let [runs (vec (for [c [t2]]
                      (let [r (measure! all #(vm/close-focused!))]
                        (pump-until! #(nil? (window-of c)))
                        (pump! 50)
                        r)))]
      (record! :close {:settle-ms (summary runs :settle-ms)
                       :focus (focus-agrees? [t1 ch])}))

    ;; 12. Activation: a link clicked in a terminal brings Chrome (on another
    ;; workspace) forward; a request without the person's input only marks it.
    (let [token-of (fn [c t0]
                     (some-> (wait-line! c t0 "token ") (subs 6)))
          home-ws (:active-ws @vm/wm)
          _ (vm/focus! (window-of t1))
          _ (pump! 30)
          t0 (core/clock-us)
          _ (send! t1 "token-bare")
          bare (token-of t1 t0)
          _ (when bare (said! ch (str "activate " bare)))
          bare-r {:focused-chrome (= (vm/focused) (window-of ch))
                  :urgent (boolean (get-in @vm/wm [:windows (window-of ch) :urgent]))
                  :ws-kept (= home-ws (:active-ws @vm/wm))
                  :palette-first (some #(when (= "win" (:source %)) (:label %)) (vm/default-palette-entries))}
          t1-0 (core/clock-us)
          _ (press! 0 30)
          ;; The token carries the key press's serial, so the client must have it.
          _ (wait-line! t1 t1-0 "key 30 0")
          _ (send! t1 "token")
          tok (token-of t1 t1-0)
          r (measure! all #(when tok (said! ch (str "activate " tok))))]
      (record! :activation {:token (boolean tok)
                            :bare bare-r
                            :linked {:focused-chrome (= (vm/focused) (window-of ch))
                                     :ws (:active-ws @vm/wm)
                                     :urgent (boolean (get-in @vm/wm [:windows (window-of ch) :urgent]))
                                     :input-to-frame-ms (:input-to-frame-ms r)
                                     :mismatch-frames (:mismatch-frames r)
                                     :focus (focus-agrees? [t1 ch])}}))

    ;; 11. Launching: how long segel's loop stops per launch (it forks itself).
    (let [ts (vec (for [_ (range 20)]
                    (let [t0 (core/clock-us)]
                      (core/spawn-detached! ["true"])
                      (/ (- (core/clock-us) t0) 1000.0))))
          sorted (vec (sort ts))]
      (pump! 100)
      (record! :spawn {:block-p50-ms (nth sorted 10) :block-max-ms (peek sorted)}))

    (record! :perf (core/perf))
    (spit (str out-dir "/layouts.log") (str/join "\n" (map pr-str @layouts)))
    (record! :spawned (count @spawned))
    (doseq [c all] (try (send! c "quit") (catch Exception _ nil)))
    (pump! 200)
    (doseq [c all] (p/destroy (:proc c)))
    (p/destroy kbd))

  (spit (str out-dir "/metrics.edn") (with-out-str (clojure.pprint/pprint @metrics)))
  (when gate? (gate! @metrics))
  (println "smooth: metrics in" (str out-dir "/metrics.edn"))
  (doseq [[k v] (sort-by key @metrics) :when (not= k :perf)]
    (println " " k (pr-str v)))
  @metrics)

(defn film!
  "Save each of the N frames shown after ACTION as NAME-00.ppm ... (one
  readback per frame, so it runs slower than life but shows every frame)."
  [name n action]
  (action)
  (dotimes [i n]
    (let [t0 (or (last (core/frame-times)) 0)]
      (core/screenshot! (format "%s/%s-%02d.ppm" out-dir name i))
      (pump-until! #(> (or (last (core/frame-times)) 0) t0)))))

(defn run-film!
  "Frame-by-frame films of opening a split and switching workspaces, for the
  before/after doc (SMOOTH_MODE=film). Each frame's readback is slow, so clients
  here take 400 ms to redraw: slow motion, with the same frames in between."
  []
  (let [kb (attach-keyboard!)
        [t1] (open-window! [] "com.mitchellh.ghostty" "tab-1" "3060a0" 400)
        _ (pump! 200)
        t2 (atom nil)
        _ (film! "open-split" 14 #(reset! t2 (spawn-client! "com.mitchellh.ghostty" "tab-2" "40a060" 400)))
        _ (pump-until! #(settled? [t1 @t2]))
        [ch] (open-window! [t1 @t2] "google-chrome" "Inbox - Chrome" "c05030" 400)
        all [t1 @t2 ch]]
    (pump-until! #(settled? all))
    (vm/focus! (window-of ch))
    (press! 5 3)
    (pump-until! #(settled? all))
    (press! 4 3)
    (pump-until! #(settled? all))
    (press! 4 2)
    (pump-until! #(settled? all))
    (film! "ws-switch" 12 #(press! 4 3))
    (doseq [c all] (try (send! c "quit") (catch Exception _ nil)))
    (pump! 200)
    (doseq [c all] (p/destroy (:proc c)))
    (p/destroy kb)
    (println "smooth: film in" out-dir)))

(case (System/getenv "SMOOTH_MODE")
  "film" (run-film!)
  (run!))
