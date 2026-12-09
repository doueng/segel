;; T403 Liquid Glass: before/after screenshots from a headless segel
;; (2560x1600 @ 1.6) with real Ghostty windows: tiled windows, the floating
;; varv popup, a right-click menu, segel's launcher, OSD and notification
;; cards, a fullscreen window (never glass), and the Inbox as two panes.
;;   SHOTS_OUT=/tmp/glass SHOTS_WALLPAPER=wall.jpg POPUP_CLIENT=build/popup_client \
;;     ./build/segel --headless-eval '(load-file "docs/glass-shots.clj")'
;; Set XDG_CONFIG_HOME to an empty folder and unset WAYLAND_DISPLAY first, as for
;; docs/shots.clj. SEGEL_GLASS_DEBUG=1 paints the glass edge strips red.
(ns glass-shots
  (:require [babashka.fs :as fs]
            [babashka.process :as p]
            [segel.core :as core]
            [segel.main :as vm]))

(def out (or (System/getenv "SHOTS_OUT") "/tmp/w559-shots"))
(fs/create-dirs out)

(defn pump! [ms]
  (let [deadline (+ (System/currentTimeMillis) ms)]
    (loop []
      (doseq [ev (core/step! 2)] (vm/handle-event! ev))
      (when (< (System/currentTimeMillis) deadline) (recur)))))

(defn shot! [name]
  (pump! 500)
  (core/screenshot! (str out "/" name ".ppm"))
  (core/render-now!)
  (pump! 150)
  (println "shot" name (select-keys (vm/perf) [:glass-bg :glass-live])))

(def env {"WAYLAND_DISPLAY" (core/socket-name) "SEGEL_SOCKET" (core/ipc-path) "PS1" "$ "})
(def terms (atom []))

(defn term!
  "Open a translucent Ghostty window titled TITLE (class CLASS) running SCRIPT."
  ([title script] (term! title script nil))
  ([title script klass]
   (let [n (count (vm/windows))]
     (swap! terms conj
            (p/process (cond-> ["ghostty" "--config-default-files=false"
                                "--gtk-single-instance=false" "--window-decoration=none"
                                "--window-padding-x=14" "--window-padding-y=10" "--resize-overlay=never"
                                "--background-opacity=0.55" "--background=#1e1e2e" "--foreground=#cdd6f4"
                                "--font-size=11" (str "--title=" title)]
                         klass (conj (str "--class=" klass))
                         true (into ["-e" "sh" "-c" (str script "; exec sleep 600")]))
                       {:extra-env env :out :discard :err :discard}))
     (loop [i 0]
       (pump! 100)
       (when (and (< i 100) (<= (count (vm/windows)) n)) (recur (inc i))))
     (pump! 1500)
     (:focused @vm/wm))))

(defn glass!
  "Turn glass on or off for window ids IDS (what a :glass rule does at map time)."
  [on? ids]
  (swap! vm/wm (fn [st] (reduce #(assoc-in %1 [:windows %2 :glass] on?) st ids)))
  (vm/sync-scene!))

(defn typing-perf
  "Type N characters into the focused window and return frame-time percentiles."
  [n]
  (pump! 300)
  (let [p0 (vm/perf)]
    (dotimes [i n]
      (core/inject-key! 0 30 true)
      (core/inject-key! 0 30 false)
      (pump! 33))
    (pump! 300)
    (let [p1 (vm/perf)]
      (assoc (select-keys p1 [:p50-us :p99-us])
             :frames (- (:frames p1) (:frames p0))
             :glass-bg (- (:glass-bg p1) (:glass-bg p0))
             :glass-live (- (:glass-live p1) (:glass-live p0))))))

(core/set-visuals! {:blur true :radius 11.0 :glass true :glass-layers true})
(when-let [wp (System/getenv "SHOTS_WALLPAPER")] (core/load-wallpaper! wp))
;; Glass for everything, the Chrome opt-out after it (later rules win), and the
;; floating varv popup as in ~/.config/segel/init.clj (matched by title here,
;; since the stand-ins are all Ghostty).
(vm/set-rule! {:name "glass-all" :glass true})
(vm/set-rule! {:name "chrome-opaque" :title "^chrome stand-in" :glass false})
(vm/set-rule! {:name "varv-popup" :title "^varv popup$" :float true :w 760 :h 300 :center true})

;; 1. Three tiled terminals, before and after.
(def a (term! "init.clj" "cat docs/init.example.clj"))
(def b (term! "src" "ls -la src/render src/clj/segel"))
(def c (term! "chrome stand-in (opted out)" "printf 'class google-chrome: the chrome-opaque rule keeps it opaque\\n'" "google-chrome-demo"))
(println "RULE glass" (mapv #(get-in @vm/wm [:windows % :glass]) [a b c]))
(glass! false [a b c])
(shot! "tiled-before")
(def perf-before (typing-perf 60))
(glass! true [a b])
(shot! "tiled-glass")
(vm/focus! a)
(def perf-after (typing-perf 60))
(println "PERF before" perf-before)
(println "PERF glass" perf-after)

;; 2. The varv popup floating over them, glass blurred live.
(def pop (term! "varv popup" "printf 'varv · ask anything\\n> '" "dev.engstrand.VarvPopup"))
(shot! "popup-glass")
(def perf-popup (typing-perf 60))
(println "PERF popup" perf-popup)
(glass! false [pop])
(shot! "popup-before")
(glass! true [pop])

;; 3. A right-click menu on a glass window (test/popup_client.c), then segel's
;;    own cards: the launcher, the OSD and a notification, on glass and not.
(when-let [bin (System/getenv "POPUP_CLIENT")]
  (let [log (str out "/popup.log") n (count (vm/windows))]
    (swap! terms conj (p/process [bin log "glass-menu"] {:extra-env env :err :inherit}))
    (loop [i 0] (pump! 100) (when (and (< i 100) (<= (count (vm/windows)) n)) (recur (inc i))))
    (pump! 500)
    (let [id (:focused @vm/wm)
          r (some #(when (= id (:id %)) %) (core/scene-windows))]
      (core/inject-pointer! (double (+ (:x r) 60)) (double (+ (:y r) 60)))
      (pump! 60)
      (core/inject-button! 273 true) (pump! 60) (core/inject-button! 273 false)
      (shot! "menu-glass")
      (core/inject-key! 0 1 true) (core/inject-key! 0 1 false)
      (pump! 200))))
(vm/open-palette!)
(shot! "launcher-glass")
(vm/close-overlays!)
(vm/show-osd! "Volume" 40 false)
(vm/notify! "Liquid Glass" "segel's cards sit on the glass of what is under them" :id 403 :timeout-ms 0)
(shot! "cards-glass")
(core/set-visuals! {:blur false})
(shot! "cards-before")
(core/set-visuals! {:blur true})
(swap! vm/ui-state assoc :notifications [])
(pump! 1500)

;; 4. Fullscreen: never glass, so a lone fullscreen window can scan out.
(vm/focus! a)
(vm/toggle-fullscreen!)
(shot! "fullscreen")
(println "FULLSCREEN direct-scanout" (:direct-scanout (vm/perf)))
(vm/toggle-fullscreen!)
(pump! 300)

;; 5. The varv Inbox: today one window with a divider, then two glass panes.
(vm/switch-workspace! 2)
(pump! 300)
(def inbox (term! "inbox one window" "printf ' varv inbox · 0 need you\\n •◐ T403 Apple-style Liquid Glass for segel\\n •◐ T402 varv Inbox: render Markdown\\n •✓ T401 segel: alpha-modifier vs transparency\\n •✓ T400 Tern on main fails to link\\n─────────────────────────────── *varv threads* ──\\n T403  1-9 pick  . recommended  i answer\\n * NEW T403 Apple-style Liquid Glass  working · now\\n   * Progress\\n     12-09 22:46 started W559\\n'"))
(glass! false [inbox])
(shot! "inbox-before")
(vm/switch-workspace! 3)
(pump! 300)
(def lst (term! "inbox list" "printf ' varv inbox · 0 need you\\n •◐ T403 Apple-style Liquid Glass for segel\\n •◐ T402 varv Inbox: render Markdown\\n •✓ T401 segel: alpha-modifier vs transparency\\n •✓ T400 Tern on main fails to link\\n'"))
(def det (term! "inbox detail" "printf ' T403  1-9 pick  . recommended  i answer\\n * NEW T403 Apple-style Liquid Glass  working · now\\n   * Progress\\n     12-09 22:46 started W559\\n'"))
(vm/set-layout! [:vsplit {:ratio 0.3} [:win lst] [:win det]])
(glass! true [lst det])
(shot! "inbox-two-panes")

(println "FINAL" (select-keys (vm/perf) [:frames :glass-bg :glass-live :direct-scanout :p50-us :p99-us]))
(doseq [t @terms] (p/destroy-tree t))
(pump! 300)
