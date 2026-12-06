#!/usr/bin/env bb
;; Touchpad gestures reach the client under the pointer, as on Hyprland: pinch
;; is how Chrome (Ozone Wayland), Tern and image or PDF viewers zoom, and they
;; take it from zwp_pointer_gestures_v1. Runs headless segel, so it never touches
;; a live session; libinput's gestures are stood in for by segel.core/gesture!,
;; which emits them on the cursor's signals, the path wlroots' libinput backend
;; feeds.
;;
;; A real client (test/gesture_client.c) binds zwp_pointer_gestures_v1, opens a
;; window, and logs every swipe, pinch and hold event it is sent; the virtual
;; pointer puts the cursor over it first.
;;
;; Usage: bb test/gesture_e2e.bb  (SEGEL_BIN, default build/segel; GESTURE_CLIENT,
;; default build/gesture_client; VPTR_CLIENT, default build/vptr_client)
(require '[babashka.fs :as fs]
         '[babashka.process :as p]
         '[clojure.string :as str])

(def segel-bin (str (fs/absolutize (or (System/getenv "SEGEL_BIN") "build/segel"))))
(def client-bin (str (fs/absolutize (or (System/getenv "GESTURE_CLIENT") "build/gesture_client"))))
(def vptr-bin (str (fs/absolutize (or (System/getenv "VPTR_CLIENT") "build/vptr_client"))))
(def dir (str (fs/create-temp-dir {:prefix "segel-gesture-"})))
(def log (str dir "/gesture.log"))

(def failures (atom []))
(defn gate! [ok? what]
  (println (if ok? "  ok  " "  FAIL") what)
  (when-not ok? (swap! failures conj what)))

;; The gestures, as libinput sends them for: a two-finger pinch out to 1.5x
;; with a little rotation; a pinch that is cancelled; a three-finger swipe; and
;; a two-finger hold (fingers resting, as before a kinetic scroll stops).
(def gestures
  [[:pinch :begin 2 0 0 1 0]
   [:pinch :update 2 1 -1 1.25 2]
   [:pinch :update 2 0.5 0 1.5 1]
   [:pinch :end 2 0 0 1 0]
   [:pinch :begin 2 0 0 1 0]
   [:pinch :update 2 0 0 0.75 0]
   [:pinch :cancel 2 0 0 1 0]
   [:swipe :begin 3 0 0 1 0]
   [:swipe :update 3 12 -3 1 0]
   [:swipe :end 3 0 0 1 0]
   [:hold :begin 2 0 0 1 0]
   [:hold :end 2 0 0 1 0]])

(def want
  ["pinch_begin 2"
   "pinch_update 1.00 -1.00 1.25 2.00"
   "pinch_update 0.50 0.00 1.50 1.00"
   "pinch_end 0"
   "pinch_begin 2"
   "pinch_update 0.00 0.00 0.75 0.00"
   "pinch_end 1"
   "swipe_begin 3"
   "swipe_update 12.00 -3.00"
   "swipe_end 0"
   "hold_begin 2"
   "hold_end 0"])

(def expr
  (str "(let [pump (fn [ms] (let [end (+ (System/currentTimeMillis) ms)]"
       "                      (while (< (System/currentTimeMillis) end)"
       "                        (doseq [ev (segel.core/step! 5)] (segel.main/handle-event! ev)))))"
       "      env {:extra-env {\"WAYLAND_DISPLAY\" (segel.core/socket-name)}}"
       "      logged? (fn [s] (try (clojure.string/includes? (slurp " (pr-str log) ") s)"
       "                       (catch Exception _ false)))]"
       "  (pump 100)"
       "  (babashka.process/process [" (pr-str client-bin) " " (pr-str log) "] env)"
       "  (loop [i 0] (when (and (< i 60) (not (logged? \"commit\"))) (pump 50) (recur (inc i))))"
       "  (pump 200)"
       "  (let [vp (babashka.process/process [" (pr-str vptr-bin) " \"abs\" \"800\" \"500\" \"1600\" \"1000\"] env)]"
       "    (loop [i 0] (when (and (< i 60) (not (logged? \"enter\"))) (pump 50) (recur (inc i))))"
       "    (deref vp 2000 nil))"
       "  (if-let [gesture! (some-> (resolve 'segel.core/gesture!) deref)]"
       "    (doseq [g " (pr-str gestures) "]"
       "      (println :gesture g (apply gesture! g))"
       "      (pump 30))"
       "    (println \"this segel has no segel.core/gesture!\"))"
       "  (pump 300))"))

(let [home (str dir "/home")]
  (fs/create-dirs home)
  (let [r (p/shell {:out :string :err :string :continue true
                    :extra-env {"HOME" home "WAYLAND_DISPLAY" "" "SEGEL_SOCKET" ""
                                "HYPRLAND_INSTANCE_SIGNATURE" ""
                                "KEYWAY_SOCKET" (str dir "/keyway.sock")}}
                   segel-bin "--headless-eval" expr)
        lines (if (fs/exists? log) (str/split-lines (slurp log)) [])
        got (filterv #(re-find #"^(pinch|swipe|hold)_" %) lines)]
    (when-not (zero? (:exit r))
      (println (:out r) (:err r)))
    (println "client log:" (str/join " | " lines))
    (gate! (zero? (:exit r)) "headless segel ran the scenario")
    (gate! (some #(re-matches #"globals gestures [1-9]" %) lines)
           "segel offers zwp_pointer_gestures_v1 (Chrome, Tern and viewers bind it)")
    (gate! (some #{"enter"} lines) "the pointer is over the client's window")
    (gate! (= (take 4 want) (take 4 got)) "a pinch reaches the client: begin, scale 1.25 then 1.5, end")
    (gate! (= (subvec want 4 7) (vec (take 3 (drop 4 got)))) "a cancelled pinch ends cancelled")
    (gate! (= (subvec want 7 10) (vec (take 3 (drop 7 got)))) "a three-finger swipe reaches the client")
    (gate! (= (subvec want 10) (vec (drop 10 got))) "a hold reaches the client")))

(if (seq @failures)
  (do (println "gesture e2e FAILED:" (count @failures) "gate(s); log in" dir) (System/exit 1))
  (do (println "gesture e2e passed") (fs/delete-tree dir)))
