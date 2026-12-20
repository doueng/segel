;; Real Google Chrome scroll + cursor-visibility E2E under headless native_full segel.
;;
;; Runs inside `segel --headless-eval`; test/chrome_scroll_e2e.bb drives it and
;; judges Chrome's DOM scroll telemetry (reported via document.title -> xdg_toplevel.title),
;; Chrome's WAYLAND_DEBUG protocol log, and segel's cursor-info + screenshots.
;;
;; Chrome runs on its own throwaway profile dir and is killed only by pids carrying
;; that profile dir, never by name.
(ns chrome-scroll-e2e
  (:require [babashka.fs :as fs]
            [babashka.process :as p]
            [clojure.string :as str]
            [segel.core :as core]
            [segel.default :as defaults]
            [segel.main :as vm]))

(def out (or (System/getenv "CHROME_OUT") "/tmp/segel-chrome-scroll"))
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

;; Linux evdev constants
(def EV_SYN 0)
(def EV_KEY 1)
(def EV_ABS 3)
(def SYN_REPORT 0)
(def ABS_MT_SLOT 0x2F)
(def ABS_MT_TOUCH_MAJOR 0x30)
(def ABS_MT_TOUCH_MINOR 0x31)
(def ABS_MT_POSITION_X 0x35)
(def ABS_MT_POSITION_Y 0x36)
(def ABS_MT_TRACKING_ID 0x39)
(def BTN_TOOL_FINGER 0x145)
(def BTN_TOUCH 0x14a)
(def BTN_TOOL_DOUBLETAP 0x14d)
(def KEY_A 30)

(defn mt-frame [t contacts]
  (let [n-down (count (remove #(neg? (:id %)) contacts))
        evs (mapcat (fn [{:keys [slot id x y major minor]
                          :or {major 900 minor 800}}]
                      (if (neg? id)
                        [[t EV_ABS ABS_MT_SLOT slot]
                         [t EV_ABS ABS_MT_TRACKING_ID -1]]
                        [[t EV_ABS ABS_MT_SLOT slot]
                         [t EV_ABS ABS_MT_TRACKING_ID id]
                         [t EV_ABS ABS_MT_POSITION_X x]
                         [t EV_ABS ABS_MT_POSITION_Y y]
                         [t EV_ABS ABS_MT_TOUCH_MAJOR major]
                         [t EV_ABS ABS_MT_TOUCH_MINOR minor]]))
                    contacts)
        tool-evs [[t EV_KEY BTN_TOUCH (if (pos? n-down) 1 0)]
                  [t EV_KEY BTN_TOOL_FINGER (if (= n-down 1) 1 0)]
                  [t EV_KEY BTN_TOOL_DOUBLETAP (if (= n-down 2) 1 0)]]]
    (conj (vec (concat evs tool-evs)) [t EV_SYN SYN_REPORT 0])))

(defn inject-tp-paced! [frames step-ms]
  (doseq [f frames]
    (core/inject-evdev! :touchpad f)
    (pump! step-ms)))

(core/set-touchpad! {:tap true :tap-button-map :lrm :tap-drag false :drag-lock :off
                     :three-finger-drag true :natural-scroll true :pointer-speed 0.55
                     :scroll-speed 1.0 :scroll-axis-lock true :dwt true :dwt-ms 180})
(core/set-cursor! {:size 20.0 :hide-on-type true :hide-idle-ms 0})

(def env {"WAYLAND_DISPLAY" (core/socket-name) "SEGEL_SOCKET" (core/ipc-path) "DISPLAY" ""})
(def wl-log (str out "/chrome.err"))
(def profile (str (System/getenv "CHROME_PROFILE_ROOT") "/segel-scroll-e2e-" (System/currentTimeMillis)))
(fs/create-dirs (str profile "/Default"))

;; Scrollable page with high-contrast color bands, a big link and textarea for cursor shapes,
;; and live DOM wheel/scroll/scrollend telemetry pushed via document.title.
(def html
  (str "<!doctype html><html><head><title>READY</title></head>"
       "<body style='margin:0;width:4000px;height:8000px;"
       "background:repeating-linear-gradient(180deg,#1e3a8a 0 180px,#f59e0b 180px 360px);'>"
       "<div style='position:fixed;top:16px;left:16px;display:flex;gap:24px'>"
       "<a id='lnk' href='#x' style='display:block;width:240px;height:120px;background:#10b981'>LINK</a>"
       "<textarea id='txt' style='width:240px;height:120px'></textarea>"
       "</div>"
       "<script>"
       "let wv=0,sumDx=0,sumDy=0,firstDy=null,se=0;"
       "function report(){"
       "  document.title='TELEM:'+[Math.round(scrollY),Math.round(scrollX),wv,Math.round(sumDx),Math.round(sumDy),firstDy===null?0:Math.round(firstDy),se].join(',');"
       "}"
       "window.addEventListener('wheel',e=>{wv++;sumDx+=e.deltaX;sumDy+=e.deltaY;if(firstDy===null)firstDy=e.deltaY;report();},{passive:true});"
       "window.addEventListener('scroll',report,{passive:true});"
       "window.addEventListener('scrollend',()=>{se++;report();},{passive:true});"
       "report();"
       "</script></body></html>"))

(def page
  (str "data:text/html;base64,"
       (.encodeToString (java.util.Base64/getEncoder) (.getBytes html "UTF-8"))))

(def chrome
  (p/process ["flatpak" "run" "--env=WAYLAND_DEBUG=1" "com.google.Chrome"
              "--ozone-platform=wayland"
              "--enable-features=TouchpadOverscrollHistoryNavigation"
              (str "--user-data-dir=" profile)
              "--no-first-run" "--no-default-browser-check" "--disable-features=Translate" page]
             {:extra-env env :out (str out "/chrome.out") :err wl-log}))

(defn win-title [] (some-> (first (vm/windows)) :title))

(def facts (atom {:steps []}))
(defn record! [what]
  (let [path (str out "/" (name what) ".ppm")]
    (core/screenshot! path)
    (core/render-now!)
    (pump! 120)
    (swap! facts update :steps conj
           {:step what :t (System/currentTimeMillis) :shot path
            :title (win-title) :cursor (core/cursor-info)})))

(pump-until! #(and (seq (core/scene-windows))
                   (some-> (win-title) (str/includes? "TELEM:")))
             45000)
(pump! 1000)

(def win (first (core/scene-windows)))
(swap! facts assoc :window win :output (core/output-size))
(record! :start)

(when win
  (let [{:keys [x y w h]} win
        cx (+ x (quot w 2))
        cy (+ y (quot h 2))]
    ;; 1. Move cursor into page center & focus Chrome
    (core/inject-pointer! (double cx) (double cy))
    (pump! 150)
    (core/inject-button! 272 true) (pump! 40) (core/inject-button! 272 false) (pump! 200)
    (record! :focused)

    ;; 2. Slow gradual 2-finger natural scroll DOWN page (fingers slide UP: -Y) with lateral tremor
    ;;    On natural scroll, fingers moving UP (-Y) scrolls page DOWN (positive scrollY / positive wheel deltaY).
    (let [base-t 1000
          frames (concat
                  [(mt-frame base-t [{:slot 0 :id 10 :x -800 :y -2000}
                                     {:slot 1 :id 11 :x 800 :y -2000}])]
                  (for [i (range 1 36)
                        :let [t (+ base-t (* i 8))
                              wobble (if (even? i) 30 -30)
                              yy (- -2000 (* i 25))]]
                    (mt-frame t [{:slot 0 :id 10 :x (+ -800 wobble) :y yy}
                                 {:slot 1 :id 11 :x (+ 800 wobble) :y yy}]))
                  [(mt-frame (+ base-t 300) [{:slot 0 :id -1} {:slot 1 :id -1}])])]
      (inject-tp-paced! frames 8))
    (pump! 800)
    (record! :after-vscroll)

    ;; 3. Cursor visibility over real Chrome: type KEY_A -> hides; glide 1f -> reveals
    (core/inject-evdev! :keyboard [[3000 EV_KEY KEY_A 1] [3020 EV_KEY KEY_A 0]])
    (pump! 150)
    (record! :after-type)

    (inject-tp-paced!
     [(mt-frame 3300 [{:slot 0 :id 20 :x 0 :y -3600}])
      (mt-frame 3316 [{:slot 0 :id 20 :x 350 :y -3600}])
      (mt-frame 3332 [{:slot 0 :id 20 :x 700 :y -3600}])
      (mt-frame 3348 [{:slot 0 :id -1}])]
     16)
    (pump! 150)
    (record! :after-reveal)

    ;; 4. Hover the link (top-left of page, below Chrome's ~90px tab/toolbar chrome)
    (core/inject-pointer! (double (+ x 120)) (double (+ y 150)))
    (pump! 250)
    (record! :hover-link)))

(spit (str out "/facts.edn") (pr-str @facts))
(p/destroy-tree chrome)
(pump! 300)
(doseq [pid (str/split-lines (:out (p/sh "pgrep" "-f" profile)))]
  (when (seq pid) (p/sh "kill" pid)))
(pump! 300)
(fs/delete-tree profile)
(println "chrome scroll scenario done:" out)
