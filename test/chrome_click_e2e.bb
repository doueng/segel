#!/usr/bin/env snabb
;; Real Google Chrome pointer accuracy under headless native_full segel (T615).
;; Windowed Chrome draws a shadow around its window and says where the window
;; is in its surface (xdg_surface.set_window_geometry(10, 10, ...)); segel-native
;; once stretched the whole buffer into the tile and sent pointer coordinates
;; from the buffer's corner, so each click landed up to 10 px up and left of
;; the pixel drawn under the pointer. Fullscreen (no shadow) was exact.
;;
;; test/chrome_click_e2e.clj finds a red target in segel's screenshot, points
;; at its middle and clicks; Chrome's page reports the click's clientX/Y. Gates:
;;   every target is found and clicked, windowed and fullscreen
;;   each click lands within 1.5 px of the drawn target's middle
;;   reach: Chrome's window geometry had an inset (the case that broke)
;;
;; Usage: snabb test/chrome_click_e2e.bb [SEED]  (SEGEL_BIN, default build-nf/segel).
;; Targets are random from SEED (printed). Exits 77 without the Chrome flatpak.
(require '[babashka.fs :as fs]
         '[babashka.process :as p]
         '[clojure.edn :as edn]
         '[clojure.string :as str])

(def segel-bin (str (fs/absolutize (or (System/getenv "SEGEL_BIN") "build-nf/segel"))))
(def scenario (str (fs/absolutize "test/chrome_click_e2e.clj")))
(def dir (str (fs/create-temp-dir {:prefix "segel-chrome-click-"})))
(def run-dir (str dir "/rt")) ; own XDG_RUNTIME_DIR: segel must not claim wayland-N in the person's
(fs/create-dir run-dir)
(fs/set-posix-file-permissions run-dir "rwx------")
(def profile-root (str (fs/home) "/.var/app/com.google.Chrome"))
(def seed (or (some-> (first *command-line-args*) parse-long) (rand-int 1000000)))

(when-not (and (fs/which "flatpak")
               (zero? (:exit (p/sh "flatpak" "info" "com.google.Chrome"))))
  (println "skip: no com.google.Chrome flatpak")
  (System/exit 77))

(defn shuffle-with [^java.util.Random r xs]
  (let [l (java.util.ArrayList. ^java.util.Collection xs)]
    (java.util.Collections/shuffle l r)
    (vec l)))

(defn targets
  "Client points for SEED: the corners and edges of the page (where a
  stretch or an inset shows most) and random points between."
  [seed]
  (let [r (java.util.Random. seed)
        edge [[16 16] [1560 16] [16 870] [1560 870] [790 16] [16 450]]]
    (vec (concat (take 3 (shuffle-with r edge))
                 (repeatedly 4 #(vector (+ 16 (.nextInt r 1540)) (+ 16 (.nextInt r 850))))))))

(def failures (atom []))
(defn gate! [ok? what & [detail]]
  (println (if ok? "  ok  " "  FAIL") what (if (and (not ok?) detail) (pr-str detail) ""))
  (when-not ok? (swap! failures conj what)))

(defn landed
  "[dx dy] from the drawn target's middle to where Chrome saw the click."
  [{:keys [title]}]
  (when-let [[_ cx cy _ tx ty] (re-find #"CLK:\d+:(-?\d+),(-?\d+),(\d+),(-?\d+),(-?\d+):" (str title))]
    [(- (parse-long cx) (parse-long tx)) (- (parse-long cy) (parse-long ty))]))

(let [ts (into [[800 450]] (targets seed)) ; the first, a warm-up, is not judged
      _ (println "seed" seed "targets" ts)
      r (p/shell {:out :string :err :string :continue true
                  :extra-env {"WAYLAND_DISPLAY" "" "SEGEL_SOCKET" "" "HYPRLAND_INSTANCE_SIGNATURE" ""
                              "XDG_RUNTIME_DIR" run-dir "XDG_CONFIG_HOME" (str dir "/cfg")
                              "XDG_STATE_HOME" (str dir "/state")
                              "RODER_SOCKET" (str dir "/roder.sock")
                              "CLICK_TARGETS" (pr-str ts)
                              "CHROME_OUT" dir "CHROME_PROFILE_ROOT" profile-root
                              "CHROME_XDG_RUNTIME_DIR" (or (System/getenv "XDG_RUNTIME_DIR") "")}}
                 "timeout" "900" segel-bin "--headless-eval" (str "(load-file " (pr-str scenario) ")"))
      facts (let [f (str dir "/facts.edn")] (when (fs/exists? f) (edn/read-string (slurp f))))
      wl (let [f (str dir "/chrome.err")] (if (fs/exists? f) (slurp f) ""))
      insets (->> (re-seq #"set_window_geometry\((-?\d+), (-?\d+)," wl) (map (fn [[_ x y]] [(parse-long x) (parse-long y)])))]
  (when-not (zero? (:exit r)) (println (:out r) (:err r)))
  (gate! (zero? (:exit r)) "headless Chrome click scenario exited 0" (:exit r))
  (gate! (some (fn [[x y]] (or (pos? x) (pos? y))) insets) "reach: windowed Chrome set a window geometry with a shadow inset" insets)
  (doseq [mode [:windowed :fullscreen]]
    ;; Chrome settles its first frame after a mode change for a while (seen:
    ;; its own drawing and hit test both 2 px off CSS); the warm-up absorbs it.
    (let [steps (rest (filter #(= mode (:mode %)) (:steps facts)))
          ds (keep landed steps)]
      (gate! (= (dec (count ts)) (count steps) (count ds)) (str (name mode) ": every target found on screen and clicked")
             {:steps (count steps) :clicks (count ds)})
      (println " " (name mode) "click minus target (px):" (vec ds))
      (gate! (every? (fn [[dx dy]] (and (<= (abs dx) 1.5) (<= (abs dy) 1.5))) ds)
             (str (name mode) ": each click lands within 1.5 px of the drawn target") (vec ds)))))

(if (seq @failures)
  (do (println "chrome click e2e FAILED:" (count @failures) "gate(s); seed" seed "artifacts in" dir) (System/exit 1))
  (do (println "chrome click e2e passed (seed" (str seed ")")) (fs/delete-tree dir)))
