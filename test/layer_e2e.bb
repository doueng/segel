#!/usr/bin/env snabb
;; Layer-shell surfaces (T353): slurp, the region picker grim's region shots
;; and varv's Cmd+Shift+I use, waits for a configure segel never sent while it
;; only advertised zwlr_layer_shell_v1. Runs headless segel with
;; test/layer_e2e.clj and judges: slurp's overlay is drawn over the screen
;; while it is up and gone after, and a drag on the cursor's signals reaches
;; it, so it prints the region dragged.
;;
;; Usage: bb test/layer_e2e.bb  (SEGEL_BIN, default build/segel; SLURP, else
;; slurp on PATH, else the system's; without one it says SKIPPED; LAYER_KEYS=0
;; leaves out the Escape gate, for the wlroots build, whose headless seat has
;; no keyboard for injected keys to go through)
(require '[babashka.fs :as fs]
         '[babashka.process :as p]
         '[clojure.edn :as edn]
         '[clojure.string :as str])

(def segel-bin (str (fs/absolutize (or (System/getenv "SEGEL_BIN") "build/segel"))))
(def slurp-bin (or (System/getenv "SLURP") (some-> (fs/which "slurp") str)
                   (let [s "/run/current-system/profile/bin/slurp"] (when (fs/executable? s) s))))
(def scenario (str (fs/absolutize "test/layer_e2e.clj")))
(def dir (str (fs/create-temp-dir {:prefix "segel-layer-"})))
(def keys? (not= "0" (System/getenv "LAYER_KEYS")))

(when-not slurp-bin
  (println "SKIPPED: no slurp (set SLURP)")
  (System/exit 0))

(def failures (atom []))
(defn gate! [ok? what]
  (println (if ok? "  ok  " "  FAIL") what)
  (when-not ok? (swap! failures conj what)))

(defn read-ppm
  "{:w :h :px bytes :off header-length} of a binary PPM (P6, maxval 255)."
  [path]
  (let [bs (fs/read-all-bytes path)
        [tokens end] (loop [i 0 toks [] cur (StringBuilder.)]
                       (let [ch (char (bit-and 0xff (aget bs i)))]
                         (if (Character/isWhitespace ch)
                           (let [toks (if (pos? (.length cur)) (conj toks (str cur)) toks)]
                             (if (= 4 (count toks))
                               [toks (inc i)]
                               (recur (inc i) toks (StringBuilder.))))
                           (recur (inc i) toks (.append cur ch)))))
        [_ w h _] tokens]
    {:w (parse-long w) :h (parse-long h) :px bs :off end}))

(defn rgb [{:keys [w px off]} x y]
  (let [i (+ off (* 3 (+ x (* y w))))]
    (mapv #(bit-and 0xff (aget px (+ i %))) [0 1 2])))

(let [home (str dir "/home")
      r (do (fs/create-dirs home)
            (p/shell {:out :string :err :string :continue true
                      :extra-env {"HOME" home "WAYLAND_DISPLAY" "" "SEGEL_SOCKET" ""
                                  "HYPRLAND_INSTANCE_SIGNATURE" ""
                                  "RODER_SOCKET" (str dir "/roder.sock")
                                  "LAYER_OUT" dir "SLURP" slurp-bin}}
                     segel-bin "--headless-eval" (str "(load-file " (pr-str scenario) ")")))
      facts-file (str dir "/facts.edn")]
  (gate! (fs/exists? facts-file) "the scenario ran")
  (when-not (fs/exists? facts-file)
    (println (:out r) (:err r))
    (System/exit 1))
  (let [{:keys [before during after exit out err esc-alive esc-exit esc-err again-exit again-out]} (edn/read-string (slurp facts-file))
        [b d a] (map read-ppm [before during after])
        ;; A point seven eighths down and across, away from the drag and
        ;; from the cursor (which segel-native draws into screenshots) at the
        ;; centre; outside the output's top-left 1280x800 logical, so it also
        ;; fails when the overlay is configured at the integer scale's size.
        at (fn [img] (rgb img (quot (* 7 (:w img)) 8) (quot (* 7 (:h img)) 8)))]
    (println "  slurp:" (pr-str out) "exit" exit (str/trim (str err)))
    (println "  pixel before" (at b) "during" (at d) "after" (at a))
    (gate! (not= (at b) (at d)) "slurp's overlay is drawn over the screen")
    (gate! (= (at b) (at a)) "and is gone once slurp exits")
    (gate! (= 0 exit) "slurp got a selection, not a timeout")
    (gate! (some? (re-matches #"100,100 20[01]x11[01]\s*" (str out))) "the drag reaches slurp: it prints the region dragged")
    (when keys?
      (println "  escape: exit" esc-exit (str/trim (str esc-err)))
      (gate! (and (not esc-alive) (= 1 esc-exit)) "slurp holds the keyboard: Escape cancels it"))
    (println "  again:" (pr-str again-out) "exit" again-exit)
    (gate! (and (= 0 again-exit) (some? (re-matches #"400,300 10[01]x5[01]\s*" (str again-out))))
           "a later picker, in an earlier one's client slot and surface id, gets the pointer: it prints its drag"))
  (if (empty? @failures)
    (do (println "layer e2e passed") (fs/delete-tree dir))
    (do (println "layer e2e FAILED; kept" dir) (System/exit 1))))
