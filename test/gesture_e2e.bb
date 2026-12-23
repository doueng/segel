#!/usr/bin/env snabb
;; Touchpad gestures reach the client under the pointer, as on Hyprland: pinch
;; is how Chrome (Ozone Wayland), Tern and image or PDF viewers zoom, and they
;; take it from zwp_pointer_gestures_v1. Taps click: with the default :lrm map a
;; two-finger tap is a right click, one finger left and three middle. Runs
;; headless segel, so it never touches a live session; libinput's gestures and
;; taps are stood in for by segel.core/gesture! and segel.core/tap!, which emit
;; them on the cursor's signals, the path wlroots' libinput backend feeds (tap!
;; sends the button set-touchpad!'s map gives, as libinput would).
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
(defn subvec*
  ([v from] (vec (drop from v)))
  ([v from to] (vec (take (- to from) (drop from v)))))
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

;; Taps after the gestures: [settings fingers] and the buttons the client must
;; get, down then up. nil settings keeps the current ones.
(def taps
  [[nil 2] [nil 1] [nil 3]
   [{:tap-button-map :lmr} 2] [{:tap-button-map :lmr} 3]
   [{:tap false} 2]
   [{} 2]])

(def want-buttons
  ["button 273 1" "button 273 0"
   "button 272 1" "button 272 0"
   "button 274 1" "button 274 0"
   "button 274 1" "button 274 0"
   "button 273 1" "button 273 0"
   "button 273 1" "button 273 0"])

(def expr
  (str "(load-file " (pr-str (str (fs/absolutize "test/patience.clj"))) ")"
       "(let [step (fn [] (doseq [ev (segel.core/step! 5)] (segel.main/handle-event! ev)))"
       "      pump (fn [ms] (segel.patience/for-ms step ms))"
       "      env {:extra-env {\"WAYLAND_DISPLAY\" (segel.core/socket-name)}}"
       "      logged? (fn [s] (try (clojure.string/includes? (slurp " (pr-str log) ") s)"
       "                       (catch Exception _ false)))"
       "      buttons (fn [] (count (re-seq #\"(?m)^button \" (slurp " (pr-str log) "))))]"
       "  (pump 100)"
       "  (babashka.process/process [" (pr-str client-bin) " " (pr-str log) "] env)"
       "  (segel.patience/until step (fn [] (logged? \"commit\")))"
       "  (pump 200)"
       "  (let [vp (babashka.process/process [" (pr-str vptr-bin) " \"abs\" \"800\" \"500\" \"1600\" \"1000\"] env)]"
       "    (segel.patience/until step (fn [] (logged? \"enter\")))"
       "    (deref vp 2000 nil))"
       "  (if-let [gesture! (some-> (resolve 'segel.core/gesture!) deref)]"
       "    (doseq [g " (pr-str gestures) "]"
       "      (println :gesture g (apply gesture! g))"
       "      (pump 30))"
       "    (println \"this segel has no segel.core/gesture!\"))"
       "  (if-let [tap! (some-> (resolve 'segel.core/tap!) deref)]"
       "    (doseq [[cfg n] " (pr-str taps) "]"
       "      (when cfg (segel.core/set-touchpad! cfg))"
       "      (println :tap cfg n (tap! n))"
       "      (pump 30))"
       "    (println \"this segel has no segel.core/tap!\"))"
       "  (segel.patience/until step (fn [] (>= (buttons) " (count want-buttons) ")))"
       "  (pump 300))"))

(let [home (str dir "/home")]
  (fs/create-dirs home)
  (let [r (p/shell {:out :string :err :string :continue true
                    :extra-env {"HOME" home "WAYLAND_DISPLAY" "" "SEGEL_SOCKET" ""
                                "HYPRLAND_INSTANCE_SIGNATURE" ""
                                "RODER_SOCKET" (str dir "/roder.sock")}}
                   segel-bin "--headless-eval" expr)
        lines (if (fs/exists? log) (str/split-lines (slurp log)) [])
        got (filterv #(re-find #"^(pinch|swipe|hold)_" %) lines)
        buttons (filterv #(str/starts-with? % "button ") lines)]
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
    (gate! (= (subvec want 10) (vec (drop 10 got))) "a hold reaches the client")
    (gate! (= (subvec want-buttons 0 2) (subvec* buttons 0 2))
           "a two-finger tap is a right click (BTN_RIGHT down, up) by default (:lrm)")
    (gate! (= (subvec want-buttons 2 6) (subvec* buttons 2 6))
           "a one-finger tap is a left click, a three-finger tap a middle click")
    (gate! (= (subvec want-buttons 6 10) (subvec* buttons 6 10))
           ":tap-button-map :lmr makes two fingers middle and three right")
    (gate! (= (subvec want-buttons 10) (subvec* buttons 10))
           "(set-touchpad! {:tap false}) sends no click; {} restores the default")))

(if (seq @failures)
  (do (println "gesture e2e FAILED:" (count @failures) "gate(s); log in" dir) (System/exit 1))
  (do (println "gesture e2e passed") (fs/delete-tree dir)))
