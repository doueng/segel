;; Real Google Chrome pointer accuracy under headless native_full segel (T615).
;;
;; Runs inside `segel --headless-eval`; test/chrome_click_e2e.bb drives it and
;; judges the facts it writes. The page paints one red target at a time, at
;; client positions the .bb passes in the URL hash, and reports in its title
;; where each click landed (clientX/Y) and where the target was. The scenario
;; finds the target in segel's own screenshot (what the person sees), moves
;; the pointer onto its middle, clicks, and records the screenshot point, the
;; cursor segel drew and what Chrome reported, windowed and then fullscreen.
;;
;; Chrome runs on its own throwaway profile and is killed only by pids
;; carrying that profile dir, never by name.
(load-file "test/patience.clj")
(load-file "test/scratch.clj")

(ns chrome-click-e2e
  (:require [babashka.fs :as fs]
            [babashka.process :as p]
            [clojure.edn :as edn]
            [clojure.string :as str]
            [segel.core :as core]
            [segel.default :as defaults]
            [segel.main :as vm]
            [segel.patience :as patience]
            [segel.scratch :as scratch]))

(def out (scratch/dir "CHROME_OUT"))
(alter-var-root #'defaults/spawn! (constantly (fn [& _] nil)))
(def targets (edn/read-string (or (System/getenv "CLICK_TARGETS") "[[40 40] [300 200] [700 420]]")))

(defn step! [] (doseq [ev (core/step! 2)] (vm/handle-event! ev)))

(defn pump! [ms] (patience/for-ms step! ms))

(defn pump-until! [pred] (patience/until step! pred))

;; segel runs in a scratch XDG_RUNTIME_DIR (the .bb's), but flatpak must see
;; the session's: it records the sandbox in $XDG_RUNTIME_DIR/.flatpak, where
;; the session's flatpak-portal looks it up when Chrome's preload zygote calls
;; Spawn. Under the scratch dir the portal cannot find the requesting pid and
;; Chrome never maps a window. So Chrome gets the session dir and segel's
;; socket as an absolute WAYLAND_DISPLAY.
(def env {"WAYLAND_DISPLAY" (str (System/getenv "XDG_RUNTIME_DIR") "/" (core/socket-name))
          "XDG_RUNTIME_DIR" (System/getenv "CHROME_XDG_RUNTIME_DIR")
          "SEGEL_SOCKET" (core/ipc-path) "DISPLAY" ""})
(def profile (str (System/getenv "CHROME_PROFILE_ROOT") "/segel-click-e2e-" (System/currentTimeMillis)))
(fs/create-dirs (str profile "/Default"))

;; One 24x24 red target at a time on white; each mousedown reports its
;; client point and button, then the next target shows.
(def html
  (str "<!doctype html><html><head><title>READY</title></head>"
       "<body style='margin:0;background:#fff;overflow:hidden;height:100vh'>"
       "<div id='t' style='position:fixed;width:24px;height:24px;background:#f00'></div>"
       "<script>"
       "const P=JSON.parse(decodeURIComponent(location.hash.slice(1)));let i=0;const t=document.getElementById('t');"
       "function show(){const [x,y]=P[i%P.length];t.style.left=(x-12)+'px';t.style.top=(y-12)+'px';}"
       "let last='none';function report(){document.title='CLK:'+i+':'+last+':'+innerWidth+','+innerHeight;}"
       "window.addEventListener('contextmenu',e=>e.preventDefault());"
       "window.addEventListener('mousedown',e=>{const [x,y]=P[i%P.length];last=[e.clientX,e.clientY,e.button,x,y].join(',');i++;show();report();});"
       "show();report();"
       "</script></body></html>"))

(def page
  (str "data:text/html;base64,"
       (.encodeToString (java.util.Base64/getEncoder) (.getBytes html "UTF-8"))
       "#" (java.net.URLEncoder/encode (str "[" (str/join "," (map (fn [[x y]] (str "[" x "," y "]")) targets)) "]") "UTF-8")))

(def chrome
  (p/process ["flatpak" "run" "--env=WAYLAND_DEBUG=1" "com.google.Chrome"
              "--ozone-platform=wayland"
              (str "--user-data-dir=" profile)
              "--no-first-run" "--no-default-browser-check" "--disable-features=Translate" page]
             {:extra-env env :out (str out "/chrome.out") :err (str out "/chrome.err")}))

(defn win-title [] (some-> (first (vm/windows)) :title))
(defn clicks [] (some-> (win-title) (->> (re-find #"^CLK:(\d+):")) second parse-long))

(defn read-ppm [path]
  (let [bs (fs/read-all-bytes path)
        [hdr w h] (re-find #"^P6\s+(\d+)\s+(\d+)\s+255\s" (String. bs 0 32 "ISO-8859-1"))]
    {:w (parse-long w) :h (parse-long h) :px bs :off (count hdr)}))

(defn red-box
  "Bounding box [x0 y0 x1 y1] (physical px) of pure-red pixels inside the
  physical rect R of the PPM at PATH, or nil."
  [path [rx ry rw rh]]
  (let [{:keys [w h px off]} (read-ppm path)
        at (fn [x y c] (bit-and 0xff (aget px (+ off c (* 3 (+ x (* y w)))))))
        hits (fn [x0 y0 x1 y1 step]
               (for [y (range (max 0 ry y0) (min h (+ ry rh) y1) step)
                     x (range (max 0 rx x0) (min w (+ rx rw) x1) step)
                     :when (and (> (at x y 0) 220) (< (at x y 1) 40) (< (at x y 2) 40))]
                 [x y]))
        box (fn [ps] (when (seq ps)
                       [(apply min (map first ps)) (apply min (map second ps))
                        (apply max (map first ps)) (apply max (map second ps))]))]
    ;; Every pixel of the output takes the interpreter seconds. The 24 px target
    ;; cannot slip through an 8 px grid; then only its surroundings are read whole.
    (when-let [[x0 y0 x1 y1] (box (hits 0 0 w h 8))]
      (box (hits (- x0 8) (- y0 8) (+ x1 9) (+ y1 9) 1)))))

(def facts (atom {:steps []}))

(defn shoot! [what]
  (let [path (str out "/" what ".ppm")]
    (core/render-now!)
    (pump! 60)
    (core/screenshot! path)
    (pump! 60)
    path))

(defn click-round!
  "Click each target once in MODE: find it on screen, point at its middle, click."
  [mode]
  (let [scale (double (nth (core/output-size) 2))]
    (doseq [k (range (count targets))]
      (let [n0 (or (clicks) 0)
            win (first (core/scene-windows))
            {:keys [x y w h]} win
            area [(long (* x scale)) (long (* y scale)) (long (* w scale)) (long (* h scale))]
            ;; Settled: two screenshots 150 ms apart show the target alike
            ;; (Chrome redraws for a while after going fullscreen).
            box (loop [i 0 prev nil]
                  (let [b (red-box (shoot! (str (name mode) "-" k)) area)]
                    (if (or (and b (= b prev)) (>= i 20)) b (do (pump! 150) (recur (inc i) b)))))
            ;; middle of the drawn target, logical
            [lx ly] (when box [(/ (+ (box 0) (box 2) 1) 2.0 scale) (/ (+ (box 1) (box 3) 1) 2.0 scale)])]
        (when lx
          (core/inject-pointer! lx ly)
          (pump! 120)
          (let [cur (core/cursor-info)]
            (core/inject-button! 272 true) (pump! 40) (core/inject-button! 272 false)
            (pump-until! #(not= n0 (clicks)))
            (swap! facts update :steps conj
                   {:mode mode :k k :window win :scale scale :box box :point [lx ly]
                    :cursor cur :title (win-title)})))))))

(pump-until! #(and (seq (core/scene-windows)) (some? (clicks))))
(pump! 1500)
(swap! facts assoc :output (core/output-size))
(defn drawn-at-size?
  "Chrome has drawn its window at its slot's size (the configure landed)."
  []
  (let [{:keys [w h drawn-w drawn-h]} (first (core/scene-windows))]
    (and w (<= (abs (- w drawn-w)) 1) (<= (abs (- h drawn-h)) 1))))

(pump-until! drawn-at-size?)
(click-round! :windowed)
(vm/toggle-fullscreen!)
(pump! 300)
(pump-until! #(and (:fullscreen (first (core/scene-windows))) (drawn-at-size?)))
(pump! 1000)
(click-round! :fullscreen)

(spit (str out "/facts.edn") (pr-str @facts))
(p/destroy-tree chrome)
(pump! 300)
(doseq [pid (str/split-lines (:out (p/sh "pgrep" "-f" profile)))]
  (when (seq pid) (p/sh "kill" pid)))
(pump! 300)
(fs/delete-tree profile)
(println "chrome click scenario done:" out)
