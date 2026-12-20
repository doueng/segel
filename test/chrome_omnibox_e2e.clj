;; Chrome's omnibox dropdown under headless native_full segel.
;;
;; Runs inside `segel --headless-eval`; test/chrome_omnibox_e2e.bb drives it
;; and judges the result. Starts the Google Chrome flatpak on segel's socket
;; with a throwaway profile and WAYLAND_DEBUG=1, clicks the address bar and
;; types, a letter at a time, so the suggestions dropdown opens, grows and
;; shrinks, recording a screenshot and segel's draw of every surface after
;; each key. Writes CHROME_OUT/facts.edn.
;;
;; Chrome is killed by the pids that carry this run's profile dir, never by name.
(ns chrome-omnibox-e2e
  (:require [babashka.fs :as fs]
            [babashka.process :as p]
            [clojure.string :as str]
            [segel.core :as core]
            [segel.default :as defaults]
            [segel.main :as vm]))

(def out (or (System/getenv "CHROME_OUT") "/tmp/segel-chrome-omnibox"))
(fs/create-dirs out)
(alter-var-root #'defaults/spawn! (constantly (fn [& _] nil)))

(defn pump! [ms]
  (let [d (+ (System/currentTimeMillis) ms)]
    (loop []
      (doseq [ev (core/step! 2)] (vm/handle-event! ev))
      (when (< (System/currentTimeMillis) d) (recur)))))

(defn pump-until! [pred timeout-ms]
  (let [d (+ (System/currentTimeMillis) timeout-ms)]
    (loop []
      (doseq [ev (core/step! 2)] (vm/handle-event! ev))
      (or (pred) (if (< (System/currentTimeMillis) d) (recur) false)))))

(def env {"WAYLAND_DISPLAY" (core/socket-name) "SEGEL_SOCKET" (core/ipc-path) "DISPLAY" ""})
(def wl-log (str out "/chrome.err"))
(def profile (str (System/getenv "CHROME_PROFILE_ROOT") "/segel-omnibox-e2e-" (System/currentTimeMillis)))
(fs/create-dirs (str profile "/Default"))

(def chrome
  (p/process ["flatpak" "run" "--env=WAYLAND_DEBUG=1" "com.google.Chrome"
              "--ozone-platform=wayland" (str "--user-data-dir=" profile)
              "--no-first-run" "--no-default-browser-check" "--disable-features=Translate"
              "data:text/html,<body style='background:white'></body>"]
             {:extra-env env :out (str out "/chrome.out") :err wl-log}))

(defn wl-lines [] (if (fs/exists? wl-log) (count (str/split-lines (slurp wl-log))) 0))
(defn optional [sym] (some-> (ns-resolve 'segel.core sym) deref))

(def facts (atom {:steps []}))
(defn record! [what]
  (pump! 500)
  ;; Chrome's protocol log before the frame and after the screenshot: the
  ;; .bb judges a step only when its dropdown did not change between them.
  (let [path (str out "/" (name what) ".ppm")
        wl0 (wl-lines)]
    (core/render-now!)
    (pump! 100)
    (core/screenshot! path)
    (pump! 100)
    (swap! facts update :steps conj
           {:step what :wl0 wl0 :wl (wl-lines) :shot path
            :popup (some-> (optional 'popup-state) (apply []))
            :windows (core/scene-windows)})))

(defn move! [x y] (core/inject-pointer! (double x) (double y)) (pump! 80))
(defn click! [btn] (core/inject-button! btn true) (pump! 60) (core/inject-button! btn false) (pump! 150))
(defn key! [code] (core/inject-key! 0 code true) (pump! 40) (core/inject-key! 0 code false) (pump! 200))

(pump-until! #(seq (core/scene-windows)) 45000)
(pump! 4000)
(def win (first (core/scene-windows)))
(swap! facts assoc :window win :output (core/output-size))
(record! :start)

(when win
  (let [{:keys [x y]} win
        ;; t h e   s e g e l   w a y l a n d   then backspaces (the list shrinks)
        typed [20 35 18 57 31 18 34 18 38 57 17 30 21 38 30 49 32]]
    (move! (+ x 600) (+ y 72)) (click! 272) (pump! 800)
    (record! :focus)
    (doseq [[i k] (map-indexed vector typed)]
      (key! k)
      (record! (keyword (str "type-" i))))
    (dotimes [i 8]
      (key! 14)
      (record! (keyword (str "back-" i))))
    (key! 1) (key! 1)
    (record! :closed)))

(spit (str out "/facts.edn") (pr-str @facts))
(p/destroy-tree chrome)
(pump! 300)
(doseq [pid (str/split-lines (:out (p/sh "pgrep" "-f" profile)))]
  (when (seq pid) (p/sh "kill" pid)))
(pump! 300)
(fs/delete-tree profile)
(println "chrome omnibox scenario done:" out)
