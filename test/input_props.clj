;; Pointer locks and confinement, relative motion, shortcut inhibitors, the
;; system bell and output power (T399), on a live headless segel with a real
;; client (test/presence_client.c) that drives segel's own virtual-pointer
;; path (zwlr_virtual_pointer_v1, as a trackpad's motion takes).
;;
;; Generative (test.check, random motion sequences including 0, fractional,
;; and ±1000 jumps, and random confinement regions):
;;   lock       while the pointer is locked, relative motion arrives whole and
;;              the cursor does not move
;;   confine    while confined, relative motion arrives whole, the compositor
;;              cursor stays inside the region (matching exact deltas when
;;              interior), pmotion arrives whenever the cursor moves and stays
;;              inside the region, and edge clamping is verified
;; Scenarios:
;;   persistent lock, keyboard shortcuts inhibitor, xdg-system-bell, foreign
;;   toplevels, xdg-activation, wlr-output-power
;;
;;   segel --headless-eval '(load-file "test/input_props.clj")'
;;
;; PRESENCE_CLIENT (default build/presence_client), VKBD (build/vkbd_hold),
;; PROPS_N (default 30), PROPS_SEED (default 399).
(ns input-props
  (:require [babashka.process :as p]
            [clojure.string :as str]
            [clojure.test.check :as tc]
            [clojure.test.check.generators :as gen]
            [clojure.test.check.properties :as prop]
            [segel.core :as core]
            [segel.default :as defaults]
            [segel.main :as vm]))

(def client-bin (or (System/getenv "PRESENCE_CLIENT") "build/presence_client"))
(def vkbd-bin (or (System/getenv "VKBD") "build/vkbd_hold"))
(def n-tests (parse-long (or (System/getenv "PROPS_N") "30")))
(def seed (parse-long (or (System/getenv "PROPS_SEED") "399")))

(alter-var-root #'defaults/spawn! (constantly (fn [& _] nil)))
(def env {"WAYLAND_DISPLAY" (core/socket-name) "SEGEL_SOCKET" (core/ipc-path)})
(def clients (atom []))
(def sync-seq (atom 0))

(defn drain! []
  (doseq [{:keys [rdr lines]} @clients]
    (while (.ready rdr) (swap! lines conj (.readLine rdr)))))
(defn step! [] (doseq [ev (core/step! 2)] (vm/handle-event! ev)) (drain!))
(defn now-ms [] (System/currentTimeMillis))
(defn pump! [ms] (let [d (+ (now-ms) ms)] (loop [] (step!) (when (< (now-ms) d) (recur)))))

(defn spawn! [title]
  (let [proc (p/process [client-bin title] {:extra-env env :err :inherit})
        w (java.io.BufferedWriter. (java.io.OutputStreamWriter. (:in proc)))
        c {:proc proc :title title :lines (atom [])
           :rdr (java.io.BufferedReader. (java.io.InputStreamReader. (:out proc)))
           :send! (fn [s] (try (.write w (str s "\n")) (.flush w) (catch Exception _ nil)))}]
    (swap! clients conj c)
    (let [d (+ (now-ms) 5000)]
      (loop [] (step!)
        (when (and (not (and (some #{"ready"} @(:lines c)) (some #(= title (:title %)) (vm/windows))))
                   (< (now-ms) d))
          (recur))))
    (when-not (and (some #{"ready"} @(:lines c)) (some #(= title (:title %)) (vm/windows)))
      (throw (ex-info (str "client " title " failed to become ready") {:title title :lines @(:lines c)})))
    c))

(defn win-id [c] (some #(when (= (:title c) (:title %)) (:id %)) (vm/windows)))
(defn placed [c] (let [id (win-id c)] (some #(when (= id (:id %)) %) (core/scene-windows))))

(defn sync!
  "Round-trip client C using a deterministic monotonic sequence number."
  [c]
  (let [n (str (swap! sync-seq inc))]
    ((:send! c) (str "sync " n))
    (let [d (+ (now-ms) 2000)]
      (loop [] (step!) (when (and (not (some #{(str "synced " n)} @(:lines c))) (< (now-ms) d)) (recur))))))

(defn since [c from] (vec (drop from @(:lines c))))
(defn ints [line] (mapv parse-long (rest (str/split line #" "))))

(def results (atom []))
(defn check! [ok what & [detail]]
  (swap! results conj (boolean ok))
  (println (if ok "  ok  " "  FAIL") what (if ok "" (pr-str detail))))

;; ------------------------------------------------------------------ setup

(def vkbd (p/process [vkbd-bin] {:extra-env env :err :inherit}))
(pump! 300)
(def a (spawn! "input-a"))
(vm/switch-workspace! 1)
(pump! 300)
(def pa (placed a))
(defn centre! []
  (core/inject-pointer! (+ (:x pa) 200.0) (+ (:y pa) 150.0))
  (pump! 50)
  (sync! a))
(centre!)
(println "input properties: seed" seed "cases" n-tests "window" pa "cursor" (core/cursor-pos))

(defn move! [dx dy] ((:send! a) (str "move " dx " " dy)) (sync! a))

(defn wait-line! [c re from ms]
  (let [d (+ (now-ms) ms)]
    (loop [] (step!)
      (or (some #(re-matches re %) (since c from))
          (when (< (now-ms) d) (recur))))))

;; ------------------------------------------------------------------ properties

(def gen-delta
  (gen/frequency
   [[1 (gen/return 0)]
    [2 (gen/elements [-2.5 -1.5 -0.5 0.5 1.5 2.5])]
    [5 (gen/choose -60 60)]
    [2 (gen/one-of [(gen/choose -1000 -200) (gen/choose 200 1000)])]]))

(def gen-moves
  (gen/vector (gen/frequency [[1 (gen/return [0 0])]
                              [9 (gen/tuple gen-delta gen-delta)]])
              1 15))

(def confine-reach (atom {:pmotions 0 :clamped 0 :interior-exact 0 :zeros 0 :fracs 0 :big-jumps 0}))

(defn approx= [a b eps] (<= (Math/abs (- (double a) (double b))) eps))
(defn c-lround
  "Matches C99 lround (round half away from zero) used by presence_client.c."
  [x]
  (let [d (double x)]
    (if (neg? d) (- (Math/round (- d))) (Math/round d))))

(defn run-lock [moves]
  (centre!)
  (let [from (count @(:lines a))]
    ((:send! a) "lock")
    (if-not (wait-line! a #"locked" from 1000)
      (do ((:send! a) "unconstrain") (sync! a) {:ok false :why "never locked"})
      (let [pos (core/cursor-pos)
            bad (some (fn [[dx dy]]
                        (let [f (count @(:lines a))]
                          (move! dx dy)
                          (let [rels (filter #(str/starts-with? % "rel ") (since a f))
                                want-rel [(c-lround dx) (c-lround dy)]]
                            (cond (not= [want-rel] (map ints rels)) {:move [dx dy] :want want-rel :rel (vec rels)}
                                  (not= pos (core/cursor-pos)) {:move [dx dy] :cursor (core/cursor-pos) :was pos}))))
                      moves)]
        ((:send! a) "unconstrain")
        (sync! a)
        (if bad {:ok false :bad bad} {:ok true})))))

(defn run-confine [[[x y w h] moves]]
  (centre!)
  ;; Put the pointer inside the region first: a confinement starts there.
  (core/inject-pointer! (+ (:x pa) x (quot w 2) 0.0) (+ (:y pa) y (quot h 2) 0.0))
  (pump! 30)
  (let [from (count @(:lines a))]
    ((:send! a) (str "confine " x " " y " " w " " h))
    (if-not (wait-line! a #"confined" from 1000)
      (do ((:send! a) "unconstrain") (sync! a) {:ok false :why "never confined"})
      (let [ox (double (:x pa))
            oy (double (:y pa))
            bad (some (fn [[dx dy]]
                        (let [[cx0 cy0] (core/cursor-pos)
                              sx0 (- cx0 ox)
                              sy0 (- cy0 oy)
                              f (count @(:lines a))]
                          (when (and (zero? dx) (zero? dy)) (swap! confine-reach update :zeros inc))
                          (when (or (not= dx (Math/floor (double dx))) (not= dy (Math/floor (double dy))))
                            (swap! confine-reach update :fracs inc))
                          (when (or (>= (Math/abs (double dx)) 200) (>= (Math/abs (double dy)) 200))
                            (swap! confine-reach update :big-jumps inc))
                          (move! dx dy)
                          (let [lines (since a f)
                                rels (filter #(str/starts-with? % "rel ") lines)
                                pmots (filter #(str/starts-with? % "pmotion ") lines)
                                want-rel [(c-lround dx) (c-lround dy)]
                                [cx1 cy1] (core/cursor-pos)
                                sx1 (- cx1 ox)
                                sy1 (- cy1 oy)
                                tx (+ sx0 (double dx))
                                ty (+ sy0 (double dy))
                                interior? (and (>= tx (+ x 1.0)) (<= tx (+ x w -2.0))
                                               (>= ty (+ y 1.0)) (<= ty (+ y h -2.0)))
                                would-escape? (or (< tx x) (>= tx (+ x w)) (< ty y) (>= ty (+ y h)))
                                moved? (or (> (Math/abs (- cx1 cx0)) 0.01) (> (Math/abs (- cy1 cy0)) 0.01))]
                            (when (seq pmots) (swap! confine-reach update :pmotions + (count pmots)))
                            (when would-escape? (swap! confine-reach update :clamped inc))
                            (when (and interior? moved?) (swap! confine-reach update :interior-exact inc))
                            (cond
                              ;; 1. Relative motion must ALWAYS arrive whole.
                              (not= [want-rel] (map ints rels))
                              {:why :missing-rel :move [dx dy] :want want-rel :rels (vec rels)}
                              ;; 2. Compositor cursor must stay strictly inside [x, x+w] x [y, y+h].
                              (not (and (>= sx1 (- x 0.01)) (<= sx1 (+ x w 0.01))
                                        (>= sy1 (- y 0.01)) (<= sy1 (+ y h 0.01))))
                              {:why :cursor-escaped :rect [x y w h] :move [dx dy] :at [sx1 sy1]}
                              ;; 3. Interior move must land at exact target (no spurious clamping).
                              (and interior? (not (and (approx= sx1 tx 0.05) (approx= sy1 ty 0.05))))
                              {:why :interior-mismatch :rect [x y w h] :move [dx dy] :want [tx ty] :got [sx1 sy1]}
                              ;; 4. When cursor actually moved, client MUST receive pmotion!
                              (and moved? (empty? pmots))
                              {:why :no-pmotion-on-move :rect [x y w h] :from [sx0 sy0] :to [sx1 sy1] :move [dx dy]}
                              ;; 5. Every pmotion reported must stay inside [x, x+w-1] x [y, y+h-1].
                              :else
                              (some (fn [l]
                                      (let [[psx psy] (ints l)]
                                        (when-not (and (<= x psx (dec (+ x w))) (<= y psy (dec (+ y h))))
                                          {:why :pmotion-escaped :rect [x y w h] :move [dx dy] :at [psx psy]})))
                                    pmots)))))
                      moves)]
        ((:send! a) "unconstrain")
        (sync! a)
        (if bad {:ok false :bad bad} {:ok true})))))

(defn quick [idx label n p]
  (let [s (+ seed idx)
        first-bad (atom nil)
        r (tc/quick-check n (prop/for-all [v (:gen p)]
                              (let [r ((:run p) v)]
                                (when (and (not (:ok r)) (nil? @first-bad)) (reset! first-bad r))
                                (:ok r)))
                          :seed s :max-size 20)]
    (check! (:pass? r) (str label " (" (:num-tests r) " cases, seed " s ")")
            {:first @first-bad :smallest (get-in r [:shrunk :smallest])})))

(quick 0 "locked: relative motion arrives whole and the cursor stays" n-tests {:gen gen-moves :run run-lock})
(quick 1 "confined: cursor and pmotion stay clamped, interior exact, rel whole" n-tests
       {:gen (gen/tuple (gen/fmap (fn [[x y w h]]
                                    (let [mw (max 20 (min w (- (:w pa) x)))
                                          mh (max 20 (min h (- (:h pa) y)))]
                                      [x y mw mh]))
                                  (gen/tuple (gen/choose 0 (max 0 (- (:w pa) 40)))
                                             (gen/choose 0 (max 0 (- (:h pa) 40)))
                                             (gen/choose 10 400)
                                             (gen/choose 10 300)))
                        gen-moves)
        :run run-confine})

(let [r @confine-reach]
  (check! (and (pos? (:pmotions r)) (pos? (:clamped r)) (pos? (:interior-exact r))
               (pos? (:zeros r)) (pos? (:fracs r)) (pos? (:big-jumps r)))
          (str "confined reach: pmotions=" (:pmotions r) " clamped=" (:clamped r)
               " interior=" (:interior-exact r) " zeros=" (:zeros r)
               " fracs=" (:fracs r) " jumps=" (:big-jumps r))
          r))

;; Unconstrained relative motion: the same deltas, and the cursor moves.
(centre!)
(let [pos (core/cursor-pos) from (count @(:lines a))]
  (move! 7 -5)
  (check! (and (= [[7 -5]] (map ints (filter #(str/starts-with? % "rel ") (since a from))))
               (not= pos (core/cursor-pos)))
          "unconstrained: relative motion arrives and the cursor moves" {:pos pos :now (core/cursor-pos) :log (since a from)}))

;; A persistent lock follows its window's visibility.
(centre!)
(let [from (count @(:lines a))]
  ((:send! a) "lock")
  (let [locked (wait-line! a #"locked" from 1000)
        _ (vm/switch-workspace! 2)
        _ (pump! 150)
        _ (move! 3 3)
        unlocked (wait-line! a #"unlocked" from 1000)
        f2 (count @(:lines a))
        _ (vm/switch-workspace! 1)
        _ (pump! 150)
        _ (centre!)
        relocked (wait-line! a #"locked" f2 1000)]
    ((:send! a) "unconstrain")
    (sync! a)
    (check! (and locked unlocked relocked) "a persistent lock ends when its window hides and comes back with it"
            {:locked locked :unlocked unlocked :relocked relocked :log (since a from)})))

;; Keyboard shortcuts inhibit.
(core/focus! (win-id a))
(pump! 100)
(let [from (count @(:lines a))]
  ((:send! a) "kbinhibit")
  (let [active (wait-line! a #"kbactive" from 1000)
        f2 (count @(:lines a))]
    (core/inject-key! 4 3 true)   ; Alt+2 (router Mod.alt is 4, KEY_2 is 3)
    (core/inject-key! 4 3 false)
    (pump! 150)
    (sync! a)
    (let [got (some #(= % "key 3 1") (since a f2))
          ws (:active-ws @vm/wm)]
      ((:send! a) "unkbinhibit")
      (sync! a)
      (core/inject-key! 4 3 true)
      (core/inject-key! 4 3 false)
      (pump! 150)
      (let [ws-after (:active-ws @vm/wm)]
        (vm/switch-workspace! 1)
        (pump! 150)
        (check! (and active got (= 1 ws) (= 2 ws-after))
                "a shortcut inhibitor sends Alt+2 to its window; without it Alt+2 switches workspace"
                {:active active :client-got-key got :ws-while-inhibited ws :ws-after ws-after})))))

;; System bell from an unfocused window.
(def b (spawn! "input-b"))
(pump! 200)
(vm/focus! (win-id a))
(pump! 100)
((:send! b) "bell")
(sync! b)
(pump! 100)
(check! (get-in @vm/wm [:windows (win-id b) :urgent]) "xdg-system-bell marks an unfocused window urgent"
        (get-in @vm/wm [:windows (win-id b)]))

;; Foreign toplevels: a taskbar (client b's lists) sees both windows in both
;; lists, on an output when shown, activated when focused; its activate
;; focuses a window, its close closes one.
(defn ftl-state [c title]
  (some #(when-let [[_ t act outs] (re-matches #"ftl (\S+) (\d) (-?\d+)" %)]
           (when (= t title) {:activated (= act "1") :outputs (parse-long outs)}))
        (reverse @(:lines c))))
(core/focus! (win-id a))
(pump! 150)
(sync! b)
(let [ext-a (some #{"ext input-a input-a"} @(:lines b))
      ext-b (some #{"ext input-b input-b"} @(:lines b))
      sa (ftl-state b "input-a")
      sb (ftl-state b "input-b")]
  (check! (and ext-a ext-b (:activated sa) (not (:activated sb)) (pos? (:outputs sa)))
          "foreign toplevels: both lists show the windows, the focused one activated and on an output"
          {:ext [ext-a ext-b] :a sa :b sb}))
((:send! b) "ftlactivate input-b")
(sync! b)
(pump! 200)
(sync! b)
(check! (and (= (win-id b) (:focused @vm/wm)) (:activated (ftl-state b "input-b")))
        "a taskbar's activate focuses the window" {:focused (:focused @vm/wm) :b (ftl-state b "input-b")})
;; xdg-activation
(defn token-of [c]
  (let [from (count @(:lines c))]
    ((:send! c) "token")
    (sync! c)
    (pump! 50)
    (sync! c)
    (some #(second (re-matches #"token (\S+)" %)) (drop from @(:lines c)))))
(vm/focus! (win-id a))
(pump! 150)
(def focused-before (:focused @vm/wm))
(let [pb (placed b) from (count @(:lines b))]
  (core/inject-pointer! (+ (:x pb) 100.0) (+ (:y pb) 100.0))
  (pump! 50)
  (sync! b)
  (def b-hovered (boolean (some #(str/starts-with? % "penter") (drop from @(:lines b))))))
(let [tb (token-of b)]
  (when tb ((:send! b) (str "activate " tb)))
  (sync! b)
  (pump! 150)
  (check! (and tb b-hovered (= (win-id a) (:focused @vm/wm)) (get-in @vm/wm [:windows (win-id b) :urgent]))
          "an activation token from an unfocused window only marks the target urgent"
          {:token tb :hovered b-hovered :before focused-before :a (win-id a) :focused (:focused @vm/wm) :b (get-in @vm/wm [:windows (win-id b)])}))
(let [ta (token-of a)]
  (when ta ((:send! b) (str "activate " ta)))
  (sync! b)
  (pump! 150)
  (check! (and ta (= (win-id b) (:focused @vm/wm)))
          "an activation token from the focused window passes focus on"
          {:token ta :focused (:focused @vm/wm)}))
(def c3 (spawn! "input-c"))
(pump! 150)
(sync! b)
((:send! b) "ftlclose input-c")
(sync! b)
(let [d (+ (now-ms) 2000)]
  (loop [] (step!) (when (and (win-id c3) (< (now-ms) d)) (recur))))
(sync! b)
(check! (and (nil? (win-id c3)) (some #{"ftlclosed input-c"} @(:lines b)) (some #{"extclosed input-c"} @(:lines b)))
        "a taskbar's close closes the window, and both lists drop it" {:still (win-id c3)})

;; Output power: off disables the output, its surfaces leave it; on enables it.
(core/add-headless-output! 1920 1080)
(pump! 300)
(sync! a)
(let [second (:name (last (core/outputs)))
      from (count @(:lines a))]
  ((:send! a) (str "power " second " 0"))
  (sync! a)
  (pump! 200)
  (sync! a)
  (let [off (some #(when (= second (:name %)) %) (core/outputs))
        left (some #{(str "leave main " second)} (since a from))
        f2 (count @(:lines a))]
    ((:send! a) (str "power " second " 1"))
    (sync! a)
    (pump! 200)
    (sync! a)
    (let [on (some #(when (= second (:name %)) %) (core/outputs))
          entered (some #{(str "enter main " second)} (since a f2))]
      (check! (and (false? (:enabled off)) left (:enabled on) entered)
              "output power off disables the output and surfaces leave it; on brings both back"
              {:off off :left left :on on :entered entered :log (since a from)}))))
(core/remove-output! -1)

(doseq [c @clients] ((:send! c) "quit") (p/destroy (:proc c)))
(p/destroy vkbd)
(pump! 100)
(let [ok (every? true? @results)]
  (println (if ok "input properties: all pass" "input properties: FAILED"))
  (when-not ok (System/exit 1)))
