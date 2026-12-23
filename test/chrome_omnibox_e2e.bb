#!/usr/bin/env snabb
;; Chrome's omnibox dropdown is drawn at the size Chrome asks for.
;; Chrome draws the address bar's suggestions dropdown, which covers the bar
;; itself, as a wl_subsurface of its window with a wp_viewport. While the list
;; grows and shrinks it keeps a taller buffer and shows only a box of it
;; (set_source(0, 0, 2030, 797) of a 2031x1280 buffer, set_destination(1269,
;; 498)): only that box may fill the destination, or the bar and the list are
;; squeezed to 797/1280 of their height.
;;
;; test/chrome_omnibox_e2e.clj types into the address bar of the real Google
;; Chrome flatpak under headless native_full segel, a key at a time, and keeps
;; a screenshot and Chrome's protocol log (WAYLAND_DEBUG) per step. This replays
;; the log into each surface's committed state (buffer size, viewport source
;; and destination, subsurface position, window geometry) and judges every step
;; whose dropdown did not change while the frame was taken:
;;
;;   the dropdown's drawn bottom edge (last non-white pixel under it, on a white
;;   page) is at most 32 logical px above where Chrome's destination box ends
;;   (its own shadow margin is about 22 px; a squeezed one ends 58 px or more
;;   short)
;;   the drawn bottom edge is at most 8 px below where the box ends
;;   reach: a judged step showed a box of a buffer at least 10% taller
;;   reach: at least 8 steps were judged
;;
;; Usage: snabb test/chrome_omnibox_e2e.bb  (SEGEL_BIN, default build-nf/segel).
;; Exits 77 without the com.google.Chrome flatpak. Chrome runs on a throwaway
;; profile, never the user's.
(require '[babashka.fs :as fs]
         '[babashka.process :as p]
         '[clojure.edn :as edn]
         '[clojure.string :as str])

(def segel-bin (str (fs/absolutize (or (System/getenv "SEGEL_BIN") "build-nf/segel"))))
(def scenario (str (fs/absolutize "test/chrome_omnibox_e2e.clj")))
(def dir (or (System/getenv "CHROME_OUT") (str (fs/create-temp-dir {:prefix "segel-chrome-omnibox-"}))))
(def profile-root (str (fs/home) "/.var/app/com.google.Chrome"))

(when-not (and (fs/which "flatpak")
               (zero? (:exit (p/sh "flatpak" "info" "com.google.Chrome"))))
  (println "skip: no com.google.Chrome flatpak")
  (System/exit 77))

(def failures (atom []))
(defn gate! [ok? what & [detail]]
  (println (if ok? "  ok  " "  FAIL") what (if (and (not ok?) detail) (pr-str detail) ""))
  (when-not ok? (swap! failures conj what)))

(defn replay-wl
  "Chrome's requests in a WAYLAND_DEBUG log LINES, replayed: a vector whose
  Nth entry is the state before line N, {:cur {surface {:buf [w h] :src [x y w
  h] :dst [w h]}} :subs {id {:surface :parent :pos}} :toplevel surface :geom
  [x y w h]}. Ids are strings; a new id rebinds one Chrome reused."
  [lines]
  (let [re-dmabuf #"-> zwp_linux_buffer_params_v1#\d+\.create_immed\(new id wl_buffer#(\d+), (\d+), (\d+),"
        re-shm #"-> wl_shm_pool#\d+\.create_buffer\(new id wl_buffer#(\d+), -?\d+, (\d+), (\d+),"
        re-sub #"-> wl_subcompositor#\d+\.get_subsurface\(new id wl_subsurface#(\d+), wl_surface#(\d+), wl_surface#(\d+)\)"
        re-pos #"-> wl_subsurface#(\d+)\.set_position\((-?\d+), (-?\d+)\)"
        re-vp #"-> wp_viewporter#\d+\.get_viewport\(new id wp_viewport#(\d+), wl_surface#(\d+)\)"
        re-src #"-> wp_viewport#(\d+)\.set_source\((-?[\d.]+), (-?[\d.]+), (-?[\d.]+), (-?[\d.]+)\)"
        re-dst #"-> wp_viewport#(\d+)\.set_destination\((-?\d+), (-?\d+)\)"
        re-attach #"-> wl_surface#(\d+)\.attach\((?:wl_buffer#(\d+)|nil)"
        re-commit #"-> wl_surface#(\d+)\.commit\(\)"
        re-xdgs #"-> xdg_wm_base#\d+\.get_xdg_surface\(new id xdg_surface#(\d+), wl_surface#(\d+)\)"
        re-tl #"-> xdg_surface#(\d+)\.get_toplevel\("
        re-geom #"-> xdg_surface#(\d+)\.set_window_geometry\((-?\d+), (-?\d+), (\d+), (\d+)\)"
        n parse-long]
    (loop [ls (seq lines) st {} acc (transient [])]
      (if-not ls
        (persistent! (conj! acc st))
        (let [l (first ls)
              st' (if-not (str/includes? l "->")
                    st
                    (condp re-find l
                      re-dmabuf :>> (fn [[_ b w h]] (assoc-in st [:bufs b] [(n w) (n h)]))
                      re-shm :>> (fn [[_ b w h]] (assoc-in st [:bufs b] [(n w) (n h)]))
                      re-sub :>> (fn [[_ ss s p]] (assoc-in st [:subs ss] {:surface s :parent p :pos [0 0]}))
                      re-pos :>> (fn [[_ ss x y]] (if (get-in st [:subs ss]) (assoc-in st [:subs ss :pos] [(n x) (n y)]) st))
                      re-vp :>> (fn [[_ v s]] (assoc-in st [:vps v] s))
                      re-src :>> (fn [[_ v x y w h]] (if-let [s (get-in st [:vps v])] (assoc-in st [:pending s :src] (mapv parse-double [x y w h])) st))
                      re-dst :>> (fn [[_ v w h]] (if-let [s (get-in st [:vps v])] (assoc-in st [:pending s :dst] [(n w) (n h)]) st))
                      re-attach :>> (fn [[_ s b]] (assoc-in st [:pending s :buf] (when b (get-in st [:bufs b]))))
                      re-commit :>> (fn [[_ s]]
                                      (cond-> (update-in st [:cur s] merge (get-in st [:pending s]))
                                        (and (= s (:toplevel st)) (:geom-pending st)) (assoc :geom (:geom-pending st))))
                      re-xdgs :>> (fn [[_ x s]] (assoc-in st [:xdg x] s))
                      re-tl :>> (fn [[_ x]] (assoc st :toplevel (get-in st [:xdg x])))
                      re-geom :>> (fn [[_ x gx gy gw gh]]
                                    (if (= (get-in st [:xdg x]) (:toplevel st))
                                      (assoc st :geom-pending [(n gx) (n gy) (n gw) (n gh)])
                                      st))
                      st))]
          (recur (next ls) st' (conj! acc st)))))))

(defn read-ppm [path]
  (let [bs (fs/read-all-bytes path)
        [hdr w h] (re-find #"^P6\s+(\d+)\s+(\d+)\s+255\s" (String. bs 0 32 "ISO-8859-1"))]
    {:w (parse-long w) :h (parse-long h) :px bs :off (count hdr)}))

(defn inked?
  "Pixel X, Y is not the page's white."
  [{:keys [w px off]} x y]
  (let [i (+ off (* 3 (+ x (* y w))))]
    (some #(< (bit-and 0xff (aget px (+ i %))) 200) [0 1 2])))

(defn judge-step
  "Each of the toplevel's subsurfaces Chrome left alone across STEP's frame:
  where Chrome's destination box ends and where the drawn dropdown does
  (logical px, the last inked pixel in three columns under it)."
  [scale states step]
  (let [last-i (dec (count states))
        s0 (states (min (:wl0 step) last-i))
        s1 (states (min (:wl step) last-i))
        win (first (:windows step))]
    (for [{:keys [surface parent pos]} (vals (:subs s1))
          :let [c0 (get-in s0 [:cur surface]) c1 (get-in s1 [:cur surface])]
          :when (and win (= parent (:toplevel s1)) (= c0 c1) (:buf c1) (:dst c1))]
      (let [[gx gy gw gh] (or (:geom s1) [0 0 (:w win) (:h win)])
            kx (/ (:w win) gw)
            ky (/ (:h win) gh)
            lx (+ (:x win) (* kx (- (pos 0) gx)))
            ly (+ (:y win) (* ky (- (pos 1) gy)))
            [dw dh] (:dst c1)
            img (read-ppm (:shot step))
            top (long (* scale (+ ly 4)))
            lim (min (dec (:h img)) (long (* scale (+ ly (* ky dh) 60))))
            bottoms (for [f [0.3 0.5 0.7]
                          :let [x (long (* scale (+ lx (* f dw kx))))]]
                      (some #(when (inked? img x %) %) (range lim top -1)))
            b (some->> (remove nil? bottoms) seq (apply max))
            [bw bh] (:buf c1)
            [_ _ _ sh] (:src c1)]
        {:step (:step step) :buf (:buf c1) :src (:src c1) :dst (:dst c1)
         :cropped (and sh (pos? sh) (>= bh (* 1.1 sh)))
         :expected (double (+ ly (* ky dh)))
         :drawn (some-> b inc (/ scale) double)}))))

(let [r (p/shell {:out :string :err :string :continue true
                  :extra-env {"WAYLAND_DISPLAY" "" "SEGEL_SOCKET" "" "HYPRLAND_INSTANCE_SIGNATURE" ""
                              "XDG_CONFIG_HOME" (str dir "/cfg")
                              "XDG_STATE_HOME" (str dir "/state")
                              "RODER_SOCKET" (str dir "/roder.sock")
                              "CHROME_OUT" dir "CHROME_PROFILE_ROOT" profile-root}}
                 "timeout" "900" segel-bin "--headless-eval" (str "(load-file " (pr-str scenario) ")"))
      facts (let [f (str dir "/facts.edn")] (when (fs/exists? f) (edn/read-string (slurp f))))
      wl (let [f (str dir "/chrome.err")] (if (fs/exists? f) (str/split-lines (slurp f)) []))
      states (replay-wl wl)
      scale (double (nth (:output facts) 2 1))
      judged (vec (mapcat #(judge-step scale states %) (:steps facts)))]
  (when-not (zero? (:exit r)) (println (:out r) (:err r)))
  (gate! (zero? (:exit r)) "headless Chrome omnibox scenario exited 0" (:exit r))
  (doseq [j judged]
    (println "   " (name (:step j)) "buffer" (:buf j) "source" (:src j) "dest" (:dst j)
             "ends" (:expected j) "drawn to" (:drawn j)))
  (gate! (>= (count judged) 8) "reach: at least 8 steps with a settled dropdown were judged" (count judged))
  (gate! (some :cropped judged) "reach: Chrome showed a box of a taller buffer (the case that squeezed)")
  (let [bad (remove #(and (:drawn %) (<= (- (:expected %) (:drawn %)) 32)) judged)
        over (filter #(and (:drawn %) (> (:drawn %) (+ (:expected %) 8))) judged)]
    (gate! (empty? over) "the dropdown is not drawn past where Chrome's box ends"
           (mapv (juxt :step :buf :src :expected :drawn) over))
    (gate! (empty? bad) "the dropdown is drawn at the size Chrome asked for (bottom within 32 px)"
           (mapv (juxt :step :buf :src :expected :drawn) bad)))
  (println "evidence:" dir)
  (System/exit (if (empty? @failures) 0 1)))
