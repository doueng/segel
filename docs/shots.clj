;; Takes the screenshots on docs/index.html from a headless segel with real
;; Ghostty windows. Run from the repo root after a build:
;;
;;   SHOTS_OUT=/tmp/segel-shots ./build/segel --headless-eval '(load-file "docs/shots.clj")'
;;
;; It writes one PPM per scene to SHOTS_OUT; convert them to WebP or PNG for
;; the page. SHOTS_WALLPAPER names an optional JPEG wallpaper. Set
;; XDG_CONFIG_HOME to an empty folder so your own init.clj stays out of it.
(ns shots
  (:require [babashka.fs :as fs]
            [babashka.process :as p]
            [segel.core :as core]
            [segel.keys :as keys]
            [segel.main :as vm]))

(def out (or (System/getenv "SHOTS_OUT") "/tmp/segel-shots"))
(fs/create-dirs out)

(defn pump! [ms]
  (let [deadline (+ (System/currentTimeMillis) ms)]
    (loop []
      (doseq [ev (core/step! 2)] (vm/handle-event! ev))
      (when (< (System/currentTimeMillis) deadline) (recur)))))

(defn shot! [name]
  (pump! 400)
  (core/screenshot! (str out "/" name ".ppm"))
  (core/render-now!)
  (pump! 100)
  (println "shot" name))

(def env {"WAYLAND_DISPLAY" (core/socket-name)
          "SEGEL_SOCKET" (core/ipc-path)
          "PS1" "$ "})

(def terms (atom []))

(defn term!
  "Open a Ghostty window titled TITLE that runs SCRIPT in sh and stays open."
  [title script]
  (let [n (count (vm/windows))]
    (swap! terms conj
           (p/process ["ghostty" "--config-default-files=false"
                       "--gtk-single-instance=false" "--window-decoration=none"
                       "--window-padding-x=14" "--window-padding-y=10" "--resize-overlay=never"
                       "--font-size=11" (str "--title=" title)
                       "-e" "sh" "-c" (str script "; exec sleep 600")]
                      {:extra-env env :out :discard :err :discard}))
    (loop [i 0]
      (pump! 100)
      (when (and (< i 100) (<= (count (vm/windows)) n)) (recur (inc i))))
    (pump! 1500)
    (:focused @vm/wm)))

(core/set-visuals! {:blur false :radius 11.0})
(when-let [wp (System/getenv "SHOTS_WALLPAPER")]
  (core/load-wallpaper! wp))

(def segel-bin (str (fs/absolutize "build/segel")))

;; 1. Three windows, tiled.
(def a (term! "init.clj" "cat docs/init.example.clj"))
(defn ctl-line
  "Shell that shows `segel ctl 'FORM'` and runs it."
  [form]
  (str "printf '%s\\n' \"$ segel ctl '" form "'\"; " segel-bin " ctl '" form "'; echo"))

(def b (term! "segel ctl" (str (ctl-line "(mapv :title (segel.main/windows))") "; "
                                 (ctl-line "(segel.main/active-workspace)") "; "
                                 (ctl-line "(select-keys (segel.main/perf) [:p50-us :p99-us])"))))
(def c (term! "src" "printf '$ wc -l src/*/*.zig src/clj/segel/*.clj | tail -n 1\\n'; wc -l src/*/*.zig src/clj/segel/*.clj | tail -n 1"))
(shot! "tiled")

;; 2. A tab group beside a tiled window.
(def d (term! "notes" "printf 'A second tab in the same group.\\n'"))
(vm/reconcile-rex! {:workspace 1 :tabs [a d] :active a :tiled [b c] :focus a})
(shot! "tabs")

;; 3. The Command Palette.
(vm/open-palette!)
(shot! "palette")
(vm/close-overlays!)

;; 4. A leader menu with its which-key card.
(swap! vm/keyreg
       #(-> %
            (keys/register-leader-tree
             :demo {:title "Terminal"
                    :keys [["t" {:title "Tab"
                                 :keys [["n" {:label "New tab" :fn (constantly nil)}]
                                        ["d" {:label "Close tab" :fn (constantly nil)}]]}]
                           ["w" {:title "Window"
                                 :keys [["h" {:label "Focus left" :fn (constantly nil)}]
                                        ["l" {:label "Focus right" :fn (constantly nil)}]]}]
                           ["s" {:label "Search scrollback" :fn (constantly nil)}]
                           ["SPC" {:label "Command Palette" :fn (constantly nil)}]]})
            (keys/register-app-route {:class "com.mitchellh.ghostty" :chord "ALT+SPACE" :leader :demo})))
(keys/sync-to-zig! @vm/keyreg)
(vm/focus! a)
(pump! 200)
(core/inject-key! 4 57 true)
(core/inject-key! 4 57 false)
(shot! "leader")
(core/inject-key! 0 1 true)
(core/inject-key! 0 1 false)
(pump! 200)

;; 5. A notification.
(vm/notify! "Build finished" "zig build: 0 errors, 2.1 s" :timeout-ms 60000)
(shot! "notify")

;; 6. Window hints.
(vm/open-winhints!)
(shot! "hints")
(vm/close-overlays!)

(doseq [t @terms] (p/destroy-tree t))
(pump! 300)
