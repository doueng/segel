#!/usr/bin/env snabb
;; Chrome's menus under segel (T363): the three-dot menu showed nothing. Runs
;; headless segel with test/chrome_popup_e2e.clj, which drives the real Google
;; Chrome flatpak, and judges Chrome's own Wayland protocol log (WAYLAND_DEBUG)
;; and segel's screenshots:
;;
;;   every popup Chrome asks for is configured and mapped (it attaches a buffer)
;;   it lies wholly on the output, flipped or slid as its positioner allows
;;   it shows: the screenshot at its middle differs from before it opened
;;   a submenu nests (a popup whose parent is a popup)
;;   Escape, an outside click and picking an item close it
;;
;; and Chrome's bubbles, which it draws as wl_subsurfaces of its window, not
;; popups: the bookmark star's, site info, the profile menu, the omnibox
;; dropdown and the download bubble each show (screenshot changed at the
;; middle of the subsurface) and Escape closes them. The extensions (puzzle)
;; menu cannot be shown: branded Chrome ignores --load-extension, and a fresh
;; profile has no extension to show it.
;;
;; Usage: bb test/chrome_popup_e2e.bb  (SEGEL_BIN, default build/segel; VKBD,
;; default build/vkbd_hold). Exits 77 when the com.google.Chrome flatpak is
;; missing. Chrome runs on its own throwaway profile, never the user's.
(require '[babashka.fs :as fs]
         '[babashka.process :as p]
         '[clojure.edn :as edn]
         '[clojure.string :as str])

(def segel-bin (str (fs/absolutize (or (System/getenv "SEGEL_BIN") "build/segel"))))
(def vkbd (str (fs/absolutize (or (System/getenv "VKBD") "build/vkbd_hold"))))
(def scenario (str (fs/absolutize "test/chrome_popup_e2e.clj")))
(def dir (str (fs/create-temp-dir {:prefix "segel-chrome-popup-"})))
(def profile-root (str (fs/home) "/.var/app/com.google.Chrome"))

(when-not (and (fs/which "flatpak")
               (zero? (:exit (p/sh "flatpak" "info" "com.google.Chrome"))))
  (println "skip: no com.google.Chrome flatpak")
  (System/exit 77))
(when-not (fs/exists? vkbd)
  (println "no" vkbd "(./check.sh builds it)")
  (System/exit 2))

(def failures (atom []))
(defn gate! [ok? what & [detail]]
  (println (if ok? "  ok  " "  FAIL") what (if (and (not ok?) detail) (pr-str detail) ""))
  (when-not ok? (swap! failures conj what)))

;; --- screenshots --------------------------------------------------------
(defn read-ppm [path]
  (let [bs (fs/read-all-bytes path)
        [tokens end] (loop [i 0 toks [] cur (StringBuilder.)]
                       (let [ch (char (bit-and 0xff (aget bs i)))]
                         (if (Character/isWhitespace ch)
                           (let [toks (if (pos? (.length cur)) (conj toks (str cur)) toks)]
                             (if (= 4 (count toks)) [toks (inc i)] (recur (inc i) toks (StringBuilder.))))
                           (recur (inc i) toks (.append cur ch)))))
        [_ w h _] tokens]
    {:w (parse-long w) :h (parse-long h) :px bs :off end}))

(defn block-diff
  "Mean per-channel difference of two screenshots over a 16x16 block at
  logical point [x y] (SCALE screenshot pixels per logical pixel)."
  [a b scale [x y]]
  (let [cx (int (* scale x)) cy (int (* scale y))
        px (for [dx (range -8 8) dy (range -8 8)
                 :let [X (+ cx dx) Y (+ cy dy)]
                 :when (and (< -1 X (:w a)) (< -1 Y (:h a)))
                 ch (range 3)]
             (let [i (+ ch (* 3 (+ X (* Y (:w a)))))]
               (Math/abs (- (bit-and 0xff (aget (:px a) (+ (:off a) i)))
                            (bit-and 0xff (aget (:px b) (+ (:off b) i)))))))]
    (if (seq px) (/ (double (reduce + px)) (count px)) 0.0)))

;; --- Chrome's protocol log ----------------------------------------------
(defn parse-wl
  "Popups from a WAYLAND_DEBUG log: {popup-id {:surface :parent :at :configure
  [[line x y w h]] :mapped line :destroyed line :done line}} and the toplevel's
  xdg_surface id."
  [lines]
  (let [wl->xdg (atom {}) xdg->wl (atom {}) popups (atom {}) xdg->popup (atom {}) toplevel (atom nil)
        acked (atom {})]
    (doseq [[n l] (map-indexed vector lines)]
      (when-let [[_ s w] (re-find #"-> xdg_wm_base#\d+\.get_xdg_surface\(new id xdg_surface#(\d+), wl_surface#(\d+)\)" l)]
        (swap! wl->xdg assoc w s) (swap! xdg->wl assoc s w))
      (when-let [[_ s] (re-find #"-> xdg_surface#(\d+)\.get_toplevel" l)]
        (reset! toplevel s))
      (when-let [[_ s pid par] (re-find #"-> xdg_surface#(\d+)\.get_popup\(new id xdg_popup#(\d+), xdg_surface#(\d+)" l)]
        (swap! popups assoc pid {:surface s :parent par :at n :configure []})
        (swap! xdg->popup assoc s pid))
      (when-let [[_ pid x y w h] (re-find #"^\[[^\]]*\] xdg_popup#(\d+)\.configure\((-?\d+), (-?\d+), (\d+), (\d+)\)" l)]
        (when (@popups pid)
          (swap! popups update-in [pid :configure] conj (into [n] (map parse-long [x y w h])))))
      (when-let [[_ s] (re-find #"-> xdg_surface#(\d+)\.ack_configure" l)]
        (when-let [pid (@xdg->popup s)] (when (@popups pid) (swap! acked assoc (@xdg->wl s) pid))))
      (when-let [[_ w] (re-find #"-> wl_surface#(\d+)\.attach\(wl_buffer#\d+" l)]
        (when-let [pid (@acked w)]
          (when-not (get-in @popups [pid :mapped]) (swap! popups assoc-in [pid :mapped] n))))
      (when-let [[_ pid] (re-find #"-> xdg_popup#(\d+)\.destroy\(\)" l)]
        (when (@popups pid) (swap! popups assoc-in [pid :destroyed] n) (swap! acked dissoc (@xdg->wl (get-in @popups [pid :surface])))))
      (when-let [[_ pid] (re-find #"^\[[^\]]*\] xdg_popup#(\d+)\.popup_done" l)]
        (when (@popups pid) (swap! popups assoc-in [pid :done] n))))
    {:popups @popups :toplevel @toplevel :xdg->popup @xdg->popup}))

(defn parse-subs
  "Subsurfaces from a WAYLAND_DEBUG log, where Chrome draws its bubbles (the
  bookmark star's, site info, the profile menu, the omnibox dropdown, the
  download bubble): {sub-id {:surface :parent :at :pos [[line x y]] :size
  [[line w h]] :mapped line :destroyed line}}, sizes from the surface's
  wp_viewport destination, and the toplevel's window geometry [[line x y]]."
  [lines]
  (let [subs (atom {}) wl->sub (atom {}) vp->wl (atom {}) geo (atom []) tl-xdg (atom nil)]
    (doseq [[n l] (map-indexed vector lines)]
      (when-let [[_ s] (re-find #"-> xdg_surface#(\d+)\.get_toplevel" l)] (reset! tl-xdg s))
      (when-let [[_ s x y] (re-find #"-> xdg_surface#(\d+)\.set_window_geometry\((-?\d+), (-?\d+)," l)]
        (when (= s @tl-xdg) (swap! geo conj [n (parse-long x) (parse-long y)])))
      (when-let [[_ v w] (re-find #"-> wp_viewporter#\d+\.get_viewport\(new id wp_viewport#(\d+), wl_surface#(\d+)\)" l)]
        (swap! vp->wl assoc v w))
      (when-let [[_ sid w par] (re-find #"-> wl_subcompositor#\d+\.get_subsurface\(new id wl_subsurface#(\d+), wl_surface#(\d+), wl_surface#(\d+)\)" l)]
        (swap! subs assoc sid {:surface w :parent par :at n :pos [] :size []})
        (swap! wl->sub assoc w sid))
      (when-let [[_ sid x y] (re-find #"-> wl_subsurface#(\d+)\.set_position\((-?\d+), (-?\d+)\)" l)]
        (when (@subs sid) (swap! subs update-in [sid :pos] conj [n (parse-long x) (parse-long y)])))
      (when-let [[_ v w h] (re-find #"-> wp_viewport#(\d+)\.set_destination\((-?\d+), (-?\d+)\)" l)]
        (when-let [sid (@wl->sub (@vp->wl v))]
          (when (@subs sid) (swap! subs update-in [sid :size] conj [n (parse-long w) (parse-long h)]))))
      (when-let [[_ w] (re-find #"-> wl_surface#(\d+)\.attach\(wl_buffer#\d+" l)]
        (when-let [sid (@wl->sub w)]
          (when (and (@subs sid) (not (get-in @subs [sid :mapped]))) (swap! subs assoc-in [sid :mapped] n))))
      (when-let [[_ sid] (re-find #"-> wl_subsurface#(\d+)\.destroy\(\)" l)]
        (when (@subs sid)
          (swap! subs assoc-in [sid :destroyed] n)
          (swap! wl->sub dissoc (get-in @subs [sid :surface]))
          (swap! subs (fn [m] (assoc m (str sid "@" n) (m sid))))
          (swap! subs dissoc sid))))
    {:subs @subs :geometry @geo}))

(defn sub-rect
  "Output-logical [x y w h] of subsurface S as of LINE: the window's origin
  less its geometry offset, plus the subsurface position, at its viewport size."
  [{:keys [geometry]} win s line]
  (let [before #(last (filter (fn [[n]] (< n line)) %))
        [_ gx gy] (before geometry)
        [_ x y] (before (:pos s))
        [_ w h] (before (:size s))]
    (when (and gx x w)
      [(+ (:x win) (- gx) x) (+ (:y win) (- gy) y) w h])))

(defn alive-at [popups line]
  (into {} (filter (fn [[_ p]] (and (< (:at p) line) (not (some-> (:destroyed p) (< line)))))) popups))

(defn rect-at
  "Output-logical [x y w h] of popup PID as configured by LINE: its parent's
  window-geometry origin plus its configure."
  [{:keys [popups xdg->popup]} win pid line]
  (let [p (popups pid)
        [_ x y w h] (last (filter #(< (first %) line) (:configure p)))]
    (when x
      (if-let [ppid (xdg->popup (:parent p))]
        (when-let [[px py] (rect-at {:popups popups :xdg->popup xdg->popup} win ppid line)]
          [(+ px x) (+ py y) w h])
        [(+ (:x win) x) (+ (:y win) y) w h]))))

;; --- run ----------------------------------------------------------------
(let [home (str dir "/home")
      _ (fs/create-dirs home)
      r (p/shell {:out :string :err :string :continue true
                  :extra-env {"WAYLAND_DISPLAY" "" "SEGEL_SOCKET" "" "HYPRLAND_INSTANCE_SIGNATURE" ""
                              "RODER_SOCKET" (str dir "/roder.sock")
                              "CHROME_OUT" dir "VKBD" vkbd "CHROME_PROFILE_ROOT" profile-root}}
                 "timeout" "150" segel-bin "--headless-eval" (str "(load-file " (pr-str scenario) ")"))
      facts (let [f (str dir "/facts.edn")] (when (fs/exists? f) (edn/read-string (slurp f))))
      lines (let [f (str dir "/chrome.err")] (if (fs/exists? f) (vec (str/split-lines (slurp f))) []))
      wl (parse-wl lines)
      sw (parse-subs lines)
      win (:window facts)
      [ow oh] (:output facts)
      steps (:steps facts)
      step (fn [s] (some #(when (= s (:step %)) %) steps))
      start-shot (some-> (step :start) :shot read-ppm)
      scale (when (and start-shot ow) (/ (double (:w start-shot)) ow))
      alive (fn [s] (alive-at (:popups wl) (:wl (step s) 0)))
      on-output? (fn [[x y w h]] (and x (>= x 0) (>= y 0) (<= (+ x w) ow) (<= (+ y h) oh)))
      shows? (fn [s rect]
               (let [shot (some-> (step s) :shot read-ppm)
                     [x y w h] rect]
                 (and shot start-shot rect
                      (> (block-diff shot start-shot scale [(+ x (quot w 2)) (+ y (quot h 2))]) 6.0))))
      check-open (fn [s what n & {:keys [nested near]}]
                   (let [al (alive s)
                         line (:wl (step s) 0)
                         rects (into {} (for [[pid _] al] [pid (rect-at wl win pid line)]))
                         newest (last (sort-by (comp :at val) al))
                         nr (some-> newest key rects)]
                     (gate! (= n (count al)) (str what ": Chrome has " n " popup(s) open") (count al))
                     (gate! (and (seq al) (every? some? (vals rects))) (str what ": segel configured each") rects)
                     (gate! (and (seq al) (every? :mapped (vals al))) (str what ": each mapped (a buffer attached after configure)"))
                     (gate! (and (seq rects) (every? on-output? (vals rects))) (str what ": each lies on the output") {:rects rects :output [ow oh]})
                     (gate! (shows? s nr) (str what ": segel draws it (screenshot changed at its middle)") nr)
                     (when nested
                       (gate! (some (fn [[_ p]] ((:xdg->popup wl) (:parent p))) al) (str what ": nests in its parent menu")))
                     (when near
                       (let [[cx cy] near [x y w h] nr]
                         (gate! (and nr (<= (- x 2) cx (+ x w 2)) (<= (- y 2) cy (+ y h 2)))
                                (str what ": opens at the pointer") {:rect nr :pointer near})))
                     (when-let [ps (:popup (step s))]
                       (gate! (= n (:popups ps)) (str what ": segel's popup-state agrees") ps))))
      check-bubble (fn [s what]
                     (let [line (:wl (step s) 0)
                           ;; The bubble is the largest subsurface made since
                           ;; the step before and still up (a tooltip is smaller).
                           prev (:wl (last (take-while #(not= s (:step %)) steps)) 0)
                           made (filter (fn [[_ b]] (< prev (:at b) line)) (:subs sw))
                           up (filter (fn [[_ b]] (not (some-> (:destroyed b) (< line)))) made)
                           area (fn [[_ b]] (let [[_ w h] (last (filter #(< (first %) line) (:size b)))] (* (or w 0) (or h 0))))
                           [_ b] (last (sort-by area up))
                           alive? (some? b)
                           rect (when b (sub-rect sw win b line))]
                       (gate! alive? (str what ": Chrome made a subsurface for it") (count made))
                       (gate! (and b (:mapped b) (< (:mapped b) line)) (str what ": it attached a buffer"))
                       (gate! (on-output? rect) (str what ": it lies on the output") {:rect rect :output [ow oh]})
                       (gate! (shows? s rect) (str what ": segel draws it (screenshot changed at its middle)") rect)
                       (when-let [c (step (keyword (str (name s) "-closed")))]
                         (gate! (and b (:destroyed b) (< (:destroyed b) (:wl c)))
                                (str what ": Escape closes it")))))
      check-closed (fn [s what]
                     (gate! (empty? (alive s)) (str what) (keys (alive s)))
                     (when-let [ps (:popup (step s))]
                       (gate! (= {:popups 0 :grab false} ps) (str what ": segel holds no popup or grab") ps)))]
  (when-not (and (zero? (:exit r)) facts)
    (println (:out r) (:err r)))
  (gate! (and (zero? (:exit r)) facts) "headless segel ran the scenario")
  (gate! (= "ready" (:keyboard facts)) "the seat has a keyboard (vkbd_hold)")
  (gate! (and win (some #(str/includes? % "get_toplevel") lines)) "Chrome's window is up")
  (doseq [s steps] (println " " (:step s) "wl-line" (:wl s) "popup" (:popup s)))
  (when win
    (println "three-dot menu")
    (check-open :menu "three-dot menu" 1)
    (check-open :submenu "submenu (More tools)" 2 :nested true)
    (check-closed :menu-closed "Escape closes the menus")
    (println "right-click menu")
    (check-open :context "page menu" 1 :near (:cursor (step :context)))
    (check-closed :context-closed "Escape closes it")
    (check-open :corner "menu in the corner" 1)
    (check-closed :corner-closed "a click beside it closes it")
    (println "<select>")
    (check-open :select "select list" 1)
    (check-closed :select-closed "picking an item closes it")
    (println "bubbles (subsurfaces)")
    (check-bubble :star "bookmark star bubble")
    (check-bubble :site-info "site info bubble")
    (check-bubble :profile "profile menu")
    (check-bubble :omnibox "omnibox dropdown")
    (check-bubble :download "download bubble")
    (println "invariants")
    (let [ps (:popups wl)]
      (gate! (every? #(seq (:configure %)) (vals ps)) "every popup Chrome made was configured"
             (keep (fn [[k v]] (when (empty? (:configure v)) k)) ps))
      (gate! (every? :destroyed (vals ps)) "every popup was closed by the end"
             (keep (fn [[k v]] (when-not (:destroyed v) k)) ps))))
  (if (seq @failures)
    (do (println (str "chrome popup e2e FAILED: " (count @failures) " gate(s); logs and screenshots in " dir))
        (System/exit 1))
    (do (println "chrome popup e2e passed;" dir)
        (fs/delete-tree dir))))
