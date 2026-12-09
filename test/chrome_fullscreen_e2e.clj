;; Chrome's fullscreen notice under headless segel (T396).
;;
;; Runs inside `segel --headless-eval`; test/chrome_fullscreen_e2e.bb drives it
;; and judges the result. Starts the Google Chrome flatpak on segel's socket
;; with its own throwaway profile and WAYLAND_DEBUG=1, clicks a page that calls
;; the Fullscreen API on the click, as YouTube's fullscreen button does, then
;; screenshots the screen every second for ten seconds. Chrome shows its
;; 'To exit full screen, press Esc' bubble at the top of the screen and should
;; fade it out after a few seconds. Writes CHROME_OUT/facts.edn.
;;
;; Chrome is killed by the pids that carry this run's profile dir, never by name.
(ns chrome-fullscreen-e2e
  (:require [babashka.fs :as fs]
            [babashka.process :as p]
            [clojure.string :as str]
            [segel.core :as core]
            [segel.default :as defaults]
            [segel.main :as vm]))

(def out (or (System/getenv "CHROME_OUT") "/tmp/segel-chrome-fullscreen"))
(def vkbd (or (System/getenv "VKBD") "build/vkbd_hold"))
(fs/create-dirs out)
(alter-var-root #'defaults/spawn! (constantly (fn [& _] nil)))

(defn pump! [ms]
  (let [d (+ (System/currentTimeMillis) ms)]
    (loop []
      (doseq [ev (core/step! 2)] (vm/handle-event! ev))
      (when (< (System/currentTimeMillis) d) (recur)))))

(def env {"WAYLAND_DISPLAY" (core/socket-name) "SEGEL_SOCKET" (core/ipc-path) "DISPLAY" ""})
(def wl-log (str out "/chrome.err"))
(def profile (str (System/getenv "CHROME_PROFILE_ROOT") "/segel-fullscreen-e2e-" (System/currentTimeMillis)))
(fs/create-dirs (str profile "/Default"))

;; A dark page: a click anywhere fullscreens it, as YouTube's button does.
(def page
  (str "data:text/html,<body style='margin:0;background:%23202020;height:100vh' "
       "onclick='document.documentElement.requestFullscreen()'></body>"))

(def kb (p/process [vkbd] {:extra-env env :err :inherit}))
(def kb-ready (future (.readLine (java.io.BufferedReader. (java.io.InputStreamReader. (:out kb))))))
(let [d (+ (System/currentTimeMillis) 5000)]
  (loop []
    (doseq [ev (core/step! 2)] (vm/handle-event! ev))
    (when (and (not (realized? kb-ready)) (< (System/currentTimeMillis) d)) (recur))))

(def chrome
  (p/process ["flatpak" "run" "--env=WAYLAND_DEBUG=1" "com.google.Chrome"
              "--ozone-platform=wayland" (str "--user-data-dir=" profile)
              "--no-first-run" "--no-default-browser-check" "--disable-features=Translate" page]
             {:extra-env env :out (str out "/chrome.out") :err wl-log}))

(defn wl-lines [] (if (fs/exists? wl-log) (count (str/split-lines (slurp wl-log))) 0))

(def facts (atom {:steps [] :keyboard (deref kb-ready 10 :timeout)}))
(defn record! [what]
  (let [path (str out "/" (name what) ".ppm")]
    (core/screenshot! path) (core/render-now!) (pump! 200)
    (swap! facts update :steps conj
           {:step what :t (System/currentTimeMillis) :wl (wl-lines) :shot path
            :windows (core/scene-windows)})))

(defn move! [x y] (core/inject-pointer! (double x) (double y)) (pump! 80))
(defn click! [btn] (core/inject-button! btn true) (pump! 60) (core/inject-button! btn false) (pump! 150))

(let [d (+ (System/currentTimeMillis) 20000)]
  (loop []
    (pump! 200)
    (when (and (empty? (core/scene-windows)) (< (System/currentTimeMillis) d)) (recur))))
(pump! 4000)
(def win (first (core/scene-windows)))
(swap! facts assoc :window win :output (core/output-size))
(record! :start)

(when win
  (let [{:keys [x y w h]} win]
    ;; Click the page, low in the middle, as on a video's fullscreen button.
    (move! (+ x (quot w 2)) (+ y h -100))
    (click! 272)
    (swap! facts assoc :clicked (System/currentTimeMillis))
    (doseq [i (range 1 11)]
      (pump! 800)
      (record! (keyword (str "t" i))))))

(spit (str out "/facts.edn") (pr-str @facts))
(p/destroy-tree chrome)
(pump! 300)
(doseq [pid (str/split-lines (:out (p/sh "pgrep" "-f" profile)))]
  (when (seq pid) (p/sh "kill" pid)))
(p/destroy kb)
(pump! 300)
(fs/delete-tree profile)
(println "chrome fullscreen scenario done:" out)
