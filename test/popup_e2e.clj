;; Right-click menus (xdg_popup with a grab) from a touchpad, headless.
;;
;; Runs inside `segel --headless-eval` (test/popup_e2e.bb drives it and judges
;; the result). Two test/popup_client.c windows, A and B, tile side by side;
;; each opens a red 200x120 menu with a popup grab on a right-button press over
;; it, as Chrome and GTK apps do. libinput's output is stood in for on the
;; cursor's signals, the path wlroots' libinput backend feeds:
;;
;;   :tap      a two-finger tap (segel.core/tap! 2: BTN_RIGHT down and up)
;;   :press    a two-finger physical press with clickfinger (BTN_RIGHT down,
;;             held, then up), dismissed by clicking the other window
;;   :scroll   a two-finger scroll, a two-finger tap, a scroll beside the menu,
;;             then focus moves to B (as segel's keys or a click do)
;;
;; After each step it records the client logs' lengths, the cursor, segel's
;; popup and grab state and, while a menu should show, a screenshot. Writes
;; POPUP_OUT/facts.edn.
(ns popup-e2e
  (:require [babashka.fs :as fs]
            [babashka.process :as p]
            [clojure.string :as str]
            [segel.core :as core]
            [segel.default :as defaults]
            [segel.main :as vm]))

(def out-dir (or (System/getenv "POPUP_OUT") "/tmp/segel-popup"))
(def client-bin (or (System/getenv "POPUP_CLIENT") "build/popup_client"))
(fs/create-dirs out-dir)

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

(def env {"WAYLAND_DISPLAY" (core/socket-name) "SEGEL_SOCKET" (core/ipc-path)})

(defn log-of [k] (str out-dir "/" (name k) ".log"))
(defn lines [k] (let [f (log-of k)] (if (fs/exists? f) (str/split-lines (slurp f)) [])))
(defn logged? [k s] (some #(str/starts-with? % s) (lines k)))

(defn spawn! [k]
  (spit (log-of k) "")
  (p/process [client-bin (log-of k) (str "popup-" (name k))] {:extra-env env :err :inherit}))

(defn optional
  "segel.core/SYM when this segel has it, else nil."
  [sym]
  (some-> (ns-resolve 'segel.core sym) deref))

(defn win-rect [k]
  (let [id (some #(when (= (str "popup-" (name k)) (:title %)) (:id %)) (vm/windows))]
    (some #(when (= id (:id %)) (assoc % :id id)) (core/scene-windows))))

(defn centre [r] [(+ (:x r) (quot (:w r) 2)) (+ (:y r) (quot (:h r) 2))])

(def facts (atom {:steps []}))
(def shot-n (atom 0))

(defn popup-state []
  (when-let [f (optional 'popup-state)] (f)))

(defn record!
  "Note where the logs stand after step WHAT, with the cursor, segel's popup
  state and, when SHOT?, a screenshot."
  [what shot?]
  (pump! 150)
  (let [shot (when shot?
               (let [path (str out-dir "/" (name what) "-" (swap! shot-n inc) ".ppm")]
                 (core/screenshot! path)
                 (core/render-now!)
                 (pump! 150)
                 path))]
    (swap! facts update :steps conj
           {:step what
            :a (count (lines :a)) :b (count (lines :b))
            :cursor (core/cursor-pos)
            :popup (popup-state)
            :shot shot})))

(defn move! [[x y]] (core/inject-pointer! (double x) (double y)) (pump! 50))
(defn click! [btn] (core/inject-button! btn true) (pump! 40) (core/inject-button! btn false) (pump! 60))

(defn scroll! [dy]
  (if-let [f (optional 'scroll!)]
    (do (f (double dy)) (pump! 30))
    (swap! facts update :missing (fnil conj #{}) 'scroll!)))

(pump! 200)
(def proc-a (spawn! :a))
(pump-until! #(logged? :a "commit") 5000)
(def proc-b (spawn! :b))
(pump-until! #(logged? :b "commit") 5000)
(pump! 500)
(def ra (win-rect :a))
(def rb (win-rect :b))
(swap! facts assoc :a ra :b rb :output (core/output-size))
(record! :setup false)

;; :tap - a two-finger tap opens the menu; a left click on it picks an item.
(move! (centre ra))
(core/tap! 2)
(record! :tap-open true)
(let [[x y] (core/cursor-pos)] (move! [(+ x 40) (+ y 30)]))
(click! 272)
(record! :tap-picked false)

;; :press - a two-finger physical press (clickfinger) held, then released; a
;; click on window B dismisses the menu.
(move! (centre ra))
(core/inject-button! 273 true)
(pump! 120)
(record! :press-held true)
(core/inject-button! 273 false)
(record! :press-released true)
(move! (centre rb))
(click! 272)
(record! :press-dismissed false)

;; :scroll - scroll, tap, scroll beside the menu, then focus moves to B and
;; the menu goes, as on sway; scrolling A after needs no Escape.
(move! (centre ra))
(doseq [dy [-3 -3 -3 0]] (scroll! dy))
(core/tap! 2)
(record! :scroll-tap-open true)
(move! [(+ (:x ra) 20) (+ (:y ra) 20)])
(scroll! -2)
(scroll! 0)
(record! :scroll-beside true)
(vm/focus! (:id rb))
(record! :scroll-focus-away false)
(move! (centre ra))
(scroll! -2)
(scroll! 0)
(record! :scroll-after false)

(spit (str out-dir "/facts.edn") (pr-str @facts))
(p/destroy proc-a)
(p/destroy proc-b)
(pump! 100)
(println "popup e2e scenario done:" out-dir)
