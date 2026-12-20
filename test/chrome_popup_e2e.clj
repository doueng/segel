;; Real Chrome menus (xdg_popup) under headless segel (T363).
;;
;; Runs inside `segel --headless-eval`; test/chrome_popup_e2e.bb drives it and
;; judges the result. Starts the Google Chrome flatpak on segel's socket with
;; its own throwaway profile and WAYLAND_DEBUG=1, gives the seat a keyboard
;; (build/vkbd_hold), then opens Chrome's popups the way a person does: the
;; three-dot menu and a submenu from it, the page's right-click menu in the
;; middle and in the bottom-right corner, a <select> dropdown, then its
;; bubbles (subsurfaces): the bookmark star's, site info, the profile menu,
;; the omnibox dropdown and the download bubble. After each
;; step it records how far Chrome's protocol log has got, segel's popup state
;; and, where a popup should show, a screenshot. Writes CHROME_OUT/facts.edn.
;;
;; Chrome is killed by the pids that carry this run's profile dir (bwrap
;; reparents it, so its process tree is not enough), never by name.
(ns chrome-popup-e2e
  (:require [babashka.fs :as fs]
            [babashka.process :as p]
            [clojure.string :as str]
            [segel.core :as core]
            [segel.default :as defaults]
            [segel.main :as vm]))

(def out (or (System/getenv "CHROME_OUT") "/tmp/segel-chrome-popup"))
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
;; Inside the flatpak's own home, so the sandbox can write it.
(def profile (str (System/getenv "CHROME_PROFILE_ROOT") "/segel-popup-e2e-" (System/currentTimeMillis)))
(fs/create-dirs (str profile "/Default"))
;; Downloads land in the throwaway profile, without a save dialog.
(spit (str profile "/Default/Preferences")
      (str "{\"download\":{\"default_directory\":\"" profile "\",\"prompt_for_download\":false}}"))

(def page
  (str "data:text/html,<body style='margin:0'>"
       "<a style='position:absolute;left:20px;top:20px;font-size:40px' href='data:text/plain,hi' download='x.txt'>download</a>"
       "<select style='position:absolute;left:200px;top:200px;width:300px;height:80px;font-size:30px'>"
       "<option>alpha</option><option>beta</option><option>gamma</option></select></body>"))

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
(defn popup-state [] (some-> (ns-resolve 'segel.core 'popup-state) deref (apply [])))

(def facts (atom {:steps [] :keyboard (deref kb-ready 10 :timeout)}))
(defn record! [what shot?]
  (pump! 400)
  (let [shot (when shot?
               (let [path (str out "/" (name what) ".ppm")]
                 (core/screenshot! path) (core/render-now!) (pump! 200) path))]
    (swap! facts update :steps conj
           {:step what :wl (wl-lines) :popup (popup-state) :shot shot :cursor (core/cursor-pos)})))

(defn move! [x y] (core/inject-pointer! (double x) (double y)) (pump! 80))
(defn click! [btn] (core/inject-button! btn true) (pump! 60) (core/inject-button! btn false) (pump! 150))
(defn key! [code] (core/inject-key! 0 code true) (pump! 40) (core/inject-key! 0 code false) (pump! 120))
(def esc 1) (def enter 28) (def up 103) (def down 108) (def right 106)

;; Chrome's first window takes a few seconds in a fresh profile.
(let [d (+ (System/currentTimeMillis) 20000)]
  (loop []
    (pump! 200)
    (when (and (empty? (core/scene-windows)) (< (System/currentTimeMillis) d)) (recur))))
(pump! 4000)
(def win (first (core/scene-windows)))
(swap! facts assoc :window win :output (core/output-size))
(record! :start true)

(when win
  (let [{:keys [x y w]} win]
    ;; The three-dot menu: right end of the toolbar.
    ;; Under segel-native Chrome draws its own caption row above the toolbar.
    (move! (+ x w -24) (+ y 72))
    (click! 272)
    (pump! 1000)
    (record! :menu true)
    ;; Up from the top wraps to the end: Exit, Settings, Help, More tools.
    (doseq [k [up up up up right]] (key! k))
    (pump! 1000)
    (record! :submenu true)
    (key! esc) (key! esc)
    (record! :menu-closed false)
    ;; The page's right-click menu, then Escape.
    (move! (+ x 800) (+ y 500))
    (click! 273)
    (pump! 1000)
    (record! :context true)
    (key! esc)
    (record! :context-closed false)
    ;; In the bottom-right corner it must flip to stay on the output; a click
    ;; beside it dismisses it.
    (move! (+ x w -8) (+ y (:h win) -8))
    (click! 273)
    (pump! 1000)
    (record! :corner true)
    (move! (+ x 100) (+ y 600))
    (click! 272)
    (record! :corner-closed false)
    ;; A <select>: its list opens on a click, keys pick, Enter closes it.
    (move! (+ x 350) (+ y 330))
    (click! 272)
    (pump! 1000)
    (record! :select true)
    (key! down) (key! enter)
    (record! :select-closed false)
    ;; Bubbles (T363): Chrome draws these Views bubbles as wl_subsurfaces of
    ;; its window, not xdg_popups. Each opens from a toolbar click and Escape
    ;; closes it. Positions are from the right edge (star, profile) or the
    ;; left (site info, omnibox) of a fresh profile's toolbar.
    (let [bar (+ y 63)
          bubble! (fn [step bx]
                    (move! bx bar) (click! 272) (pump! 1500)
                    (record! step true)
                    (key! esc) (pump! 600)
                    (record! (keyword (str (name step) "-closed")) false))]
      (bubble! :star (+ x w -260))
      (bubble! :site-info (+ x 138))
      (bubble! :profile (+ x w -60))
      ;; The omnibox dropdown: typing in the address bar.
      (move! (+ x 600) bar) (click! 272) (pump! 300)
      (key! 20) (key! 18) (pump! 1500)
      (record! :omnibox true)
      (key! esc) (key! esc) (pump! 600)
      (record! :omnibox-closed false)
      ;; The download bubble opens by itself when a download finishes.
      (move! (+ x 60) (+ y 140)) (click! 272) (pump! 2500)
      (record! :download true)
      (key! esc) (pump! 600)
      (record! :download-closed false))))

(spit (str out "/facts.edn") (pr-str @facts))
(p/destroy-tree chrome)
(pump! 300)
(doseq [pid (str/split-lines (:out (p/sh "pgrep" "-f" profile)))]
  (when (seq pid) (p/sh "kill" pid)))
(p/destroy kb)
(pump! 300)
(fs/delete-tree profile)
(println "chrome popup scenario done:" out)
