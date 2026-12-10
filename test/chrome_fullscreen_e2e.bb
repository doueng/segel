#!/usr/bin/env snabb
;; Chrome's fullscreen notice under segel (T396): 'To exit full screen, press
;; Esc' showed when a page went fullscreen and never went away. Runs headless
;; segel with test/chrome_fullscreen_e2e.clj, which drives the real Google
;; Chrome flatpak: a click on a page that calls the Fullscreen API, as
;; YouTube's fullscreen button does. Judges Chrome's own Wayland protocol log
;; (WAYLAND_DEBUG) and segel's screenshots:
;;
;;   Chrome asks for fullscreen and segel makes the window fullscreen
;;   Chrome shows its bubble (a wl_subsurface of the window) and segel draws it
;;   segel answers the bubble's wp_presentation feedback with presented: Chrome
;;     starts the bubble's hide timer only once the bubble was presented
;;   Chrome destroys the bubble within 7 s of showing it (about 4.5 s under
;;     sway), and the screen there is the page again
;;   the window is still fullscreen at the end (Chrome's presentation
;;     watchdog did not throw it out)
;;   no frame callback of Chrome's was left waiting more than a second
;;
;; Usage: bb test/chrome_fullscreen_e2e.bb  (SEGEL_BIN, default build/segel;
;; VKBD, default build/vkbd_hold). Exits 77 when the com.google.Chrome flatpak
;; is missing. Chrome runs on its own throwaway profile, never the user's.
(require '[babashka.fs :as fs]
         '[babashka.process :as p]
         '[clojure.edn :as edn]
         '[clojure.string :as str])

(def segel-bin (str (fs/absolutize (or (System/getenv "SEGEL_BIN") "build/segel"))))
(def vkbd (str (fs/absolutize (or (System/getenv "VKBD") "build/vkbd_hold"))))
(def scenario (str (fs/absolutize "test/chrome_fullscreen_e2e.clj")))
(def dir (str (fs/create-temp-dir {:prefix "segel-chrome-fullscreen-"})))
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

(defn block-mean
  "Mean channel value of a screenshot over a 16x16 block at logical point
  [x y] (SCALE screenshot pixels per logical pixel)."
  [img scale [x y]]
  (let [cx (int (* scale x)) cy (int (* scale y))
        v (for [dx (range -8 8) dy (range -8 8)
                :let [X (+ cx dx) Y (+ cy dy)]
                :when (and (< -1 X (:w img)) (< -1 Y (:h img)))
                ch (range 3)]
            (bit-and 0xff (aget (:px img) (+ (:off img) ch (* 3 (+ X (* Y (:w img))))))))]
    (if (seq v) (/ (double (reduce + v)) (count v)) 0.0)))

;; --- Chrome's protocol log ----------------------------------------------
(defn secs
  "Seconds since midnight of a WAYLAND_DEBUG line's [HH:MM:SS.micro] stamp."
  [l]
  (when-let [[_ h m s] (re-find #"^\[(\d\d):(\d\d):(\d\d\.\d+)\]" l)]
    (+ (* 3600 (parse-long h)) (* 60 (parse-long m)) (parse-double s))))

(defn parse-log
  "From a WAYLAND_DEBUG log: the line Chrome asked for fullscreen at, the
  subsurfaces made after it {sub-id {:surface :at :t :destroyed :dt}}, each
  presentation feedback's surface and outcome, and frame callbacks left
  waiting on a still-mapped surface {callback [surface line t]}."
  [lines]
  (let [fs-at (first (keep-indexed #(when (re-find #"-> xdg_toplevel#\d+\.set_fullscreen" %2) %1) lines))
        subs (atom {}) fb (atom {}) cbs (atom {}) last-t (atom nil) unmapped (atom #{})]
    (doseq [[n l] (map-indexed vector lines)]
      (when-let [t (secs l)] (reset! last-t t))
      (when-let [[_ sid w] (re-find #"-> wl_subcompositor#\d+\.get_subsurface\(new id wl_subsurface#(\d+), wl_surface#(\d+)," l)]
        (when (and fs-at (> n fs-at)) (swap! subs assoc sid {:surface w :at n :t (secs l)})))
      (when-let [[_ sid] (re-find #"-> wl_subsurface#(\d+)\.destroy\(\)" l)]
        (when (and (@subs sid) (not (:destroyed (@subs sid))))
          (swap! subs update sid assoc :destroyed n :dt (- (secs l) (:t (@subs sid))))))
      (when-let [[_ w f] (re-find #"-> wp_presentation#\d+\.feedback\(wl_surface#(\d+), new id wp_presentation_feedback#(\d+)\)" l)]
        (swap! fb assoc f {:surface w :at n}))
      (when-let [[_ f what] (re-find #"\] (?:\{[^}]*\} )?wp_presentation_feedback#(\d+)\.(presented|discarded)" l)]
        (when-let [x (@fb f)]
          (swap! fb dissoc f)
          (swap! fb assoc (str f "@" n) (assoc x :outcome (keyword what)))))
      ;; A surface unmaps on a nil buffer or its destruction; a frame callback
      ;; it asked for since need not come (it is not drawn).
      (when-let [[_ w b] (re-find #"-> wl_surface#(\d+)\.attach\((nil|wl_buffer)" l)]
        (swap! unmapped (if (= b "nil") conj disj) w))
      (when-let [[_ w] (re-find #"-> wl_surface#(\d+)\.destroy\(\)" l)]
        (swap! unmapped conj w))
      (when-let [[_ w cb] (re-find #"-> wl_surface#(\d+)\.frame\(new id wl_callback#(\d+)\)" l)]
        (swap! cbs assoc cb [w n (secs l)]))
      (when-let [[_ cb] (re-find #"\] (?:\{[^}]*\} )?wl_callback#(\d+)\.done" l)]
        (swap! cbs dissoc cb)))
    {:fullscreen-at fs-at :subs @subs :feedback (vals @fb) :end-t @last-t
     :waiting (into {} (remove (fn [[_ [w]]] (@unmapped w)) @cbs))}))

;; --- run ----------------------------------------------------------------
(let [r (p/shell {:out :string :err :string :continue true
                  :extra-env {"WAYLAND_DISPLAY" "" "SEGEL_SOCKET" "" "HYPRLAND_INSTANCE_SIGNATURE" ""
                              "RODER_SOCKET" (str dir "/roder.sock")
                              "CHROME_OUT" dir "VKBD" vkbd "CHROME_PROFILE_ROOT" profile-root}}
                 "timeout" "150" segel-bin "--headless-eval" (str "(load-file " (pr-str scenario) ")"))
      facts (let [f (str dir "/facts.edn")] (when (fs/exists? f) (edn/read-string (slurp f))))
      lines (let [f (str dir "/chrome.err")] (if (fs/exists? f) (vec (str/split-lines (slurp f))) []))
      {:keys [fullscreen-at subs feedback waiting end-t]} (parse-log lines)
      steps (:steps facts)
      step (fn [s] (some #(when (= s (:step %)) %) steps))
      [ow _] (:output facts)
      shot (fn [s] (some-> (step s) :shot read-ppm))
      start (shot :start)
      scale (when (and start ow) (/ (double (:w start)) ow))
      ;; The bubble: the largest subsurface Chrome made after asking for fullscreen.
      [bid bubble] (last (sort-by (fn [[_ b]] (:at b)) subs))
      at (fn [n re] (some (fn [l] (when-let [[_ x y] (re-find re l)] [(parse-long x) (parse-long y)]))
                          (drop n lines)))
      pos (when bubble (at (:at bubble) (re-pattern (str "-> wl_subsurface#" bid "\\.set_position\\((-?\\d+), (-?\\d+)\\)"))))
      wl (:surface bubble)
      vp (when wl (some (fn [l] (second (re-find (re-pattern (str "-> wp_viewporter#\\d+\\.get_viewport\\(new id wp_viewport#(\\d+), wl_surface#" wl "\\)")) l))) lines))
      size (when vp (at (:at bubble) (re-pattern (str "-> wp_viewport#" vp "\\.set_destination\\((-?\\d+), (-?\\d+)\\)"))))
      mid (when (and pos size) [(+ (first pos) (quot (first size) 2)) (+ (second pos) (quot (second size) 2))])
      ;; The page's own colour, beside the bubble at the same height.
      page-pt (when mid [(max 20 (- (first pos) 100)) (second mid)])
      ;; The scenario's last step, on the log's clock (local time of day).
      end-t (or (some-> (last steps) :t java.time.Instant/ofEpochMilli
                        (.atZone (java.time.ZoneId/systemDefault)) .toLocalTime .toNanoOfDay (/ 1e9))
                end-t)
      fb-of (fn [w] (filter #(= w (:surface %)) feedback))
      last-win (fn [s] (first (:windows (step s))))]
  (println "Chrome log:" (str dir "/chrome.err") (count lines) "lines")
  (when-not (zero? (:exit r)) (println (:out r) (:err r)))
  (gate! (zero? (:exit r)) "the scenario ran" (:exit r))
  (gate! (some? fullscreen-at) "Chrome asked for fullscreen on the click")
  (gate! (:fullscreen (last-win :t1)) "segel made the window fullscreen" (last-win :t1))
  (gate! (some? bubble) "Chrome showed its bubble (a subsurface)" subs)
  (when (and mid scale)
    (let [t1 (shot :t1)
          diff (Math/abs (- (block-mean t1 scale mid) (block-mean t1 scale page-pt)))]
      (gate! (> diff 6.0) "segel drew the bubble (it differs from the page beside it)" {:mid mid :diff diff})))
  (when wl
    (let [outs (frequencies (map :outcome (fb-of wl)))]
      (gate! (pos? (get outs :presented 0)) "segel presented the bubble (wp_presentation_feedback.presented)" outs)))
  (gate! (and bubble (:destroyed bubble) (< (:dt bubble) 7.0))
         "Chrome hid the bubble within 7 s" (select-keys bubble [:dt :destroyed]))
  (when (and mid scale)
    (let [t10 (shot :t10)
          diff (Math/abs (- (block-mean t10 scale mid) (block-mean t10 scale page-pt)))]
      (gate! (< diff 3.0) "the screen shows the page where the bubble was" {:mid mid :diff diff})))
  (gate! (:fullscreen (last-win :t10)) "the window is still fullscreen at the end" (last-win :t10))
  (let [stuck (into {} (filter (fn [[_ [_ _ t]]] (and t end-t (> (- end-t t) 1.0))) waiting))]
    (gate! (empty? stuck) "no frame callback waited more than a second" stuck))
  (if (seq @failures)
    (do (println "FAIL:" (count @failures) "gate(s); evidence in" dir) (System/exit 1))
    (do (println "chrome fullscreen e2e: all gates pass") (fs/delete-tree dir))))
