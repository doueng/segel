#!/usr/bin/env snabb
;; Right-click menus from the touchpad (T343). A two-finger tap and a
;; two-finger press (clickfinger) are BTN_RIGHT; Chrome and GTK apps answer with
;; an xdg_popup menu and a popup grab. segel must draw that menu, send it frame
;; callbacks, and end the grab with the menu, so scrolling never sticks and
;; Escape is never needed. Runs headless segel with test/popup_e2e.clj and
;; judges what the two test/popup_client.c windows logged and what the
;; screenshots show.
;;
;; Invariants over the whole run: every press a client gets has its release
;; (and no release comes without a press), every menu that drew got a frame
;; callback, every menu opened is closed by the end, and segel never holds a
;; popup grab without a menu on screen.
;;
;; Usage: bb test/popup_e2e.bb  (SEGEL_BIN, default build/segel; POPUP_CLIENT,
;; default build/popup_client)
(require '[babashka.fs :as fs]
         '[babashka.process :as p]
         '[clojure.edn :as edn]
         '[clojure.string :as str])

(def segel-bin (str (fs/absolutize (or (System/getenv "SEGEL_BIN") "build/segel"))))
(def client-bin (str (fs/absolutize (or (System/getenv "POPUP_CLIENT") "build/popup_client"))))
(def scenario (str (fs/absolutize "test/popup_e2e.clj")))
(def dir (str (fs/create-temp-dir {:prefix "segel-popup-"})))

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

(defn red? [[r g b]] (and (> r 200) (< g 60) (< b 60)))

(let [home (str dir "/home")
      r (do (fs/create-dirs home)
            (p/shell {:out :string :err :string :continue true
                      :extra-env {"HOME" home "WAYLAND_DISPLAY" "" "SEGEL_SOCKET" ""
                                  "HYPRLAND_INSTANCE_SIGNATURE" ""
                                  "RODER_SOCKET" (str dir "/roder.sock")
                                  "POPUP_OUT" dir "POPUP_CLIENT" client-bin}}
                     segel-bin "--headless-eval" (str "(load-file " (pr-str scenario) ")")))
      facts (let [f (str dir "/facts.edn")] (when (fs/exists? f) (edn/read-string (slurp f))))
      log (fn [k] (let [f (str dir "/" (name k) ".log")] (if (fs/exists? f) (str/split-lines (slurp f)) [])))
      la (log :a)
      lb (log :b)
      steps (:steps facts)
      step (fn [s] (some #(when (= s (:step %)) %) steps))
      ;; What client K logged during step S.
      during (fn [k s]
               (let [i (.indexOf (mapv :step steps) s)
                     from (if (pos? i) (get-in steps [(dec i) k]) 0)
                     to (get-in steps [i k])
                     ls (if (= k :a) la lb)]
                 (if (and to (<= from to (count ls))) (subvec ls from to) [])))
      has? (fn [ls s] (boolean (some #(str/starts-with? % s) ls)))
      ;; The menu's middle, in screenshot pixels, from where segel placed it
      ;; (popup_configure is relative to the window's top-left).
      menu-px (fn [s]
                (let [ls (during :a s)
                      cfg (some #(re-matches #"popup_configure (-?\d+) (-?\d+) (\d+) (\d+)" %) (reverse (subvec la 0 (get-in (step s) [:a] 0))))
                      [x y w h] (map parse-long (rest cfg))
                      ra (:a facts)
                      shot (some-> (:shot (step s)) read-ppm)
                      scale (when shot (/ (double (:w shot)) (first (:output facts))))]
                  (when (and cfg shot ra)
                    {:shot shot
                     :at [(int (* scale (+ (:x ra) x (quot w 2)))) (int (* scale (+ (:y ra) y (quot h 2))))]})))
      shows-menu? (fn [s] (when-let [{:keys [shot at]} (menu-px s)] (red? (apply rgb shot at))))]
  (when-not (and (zero? (:exit r)) facts)
    (println (:out r) (:err r)))
  (println "client A:" (str/join " | " la))
  (println "client B:" (str/join " | " lb))
  (doseq [s steps] (println " " (:step s) "popup" (:popup s) "cursor" (:cursor s) (when (:shot s) (str "shot " (:shot s)))))
  (gate! (and (zero? (:exit r)) facts) "headless segel ran the scenario")
  (gate! (and (:a facts) (:b facts) (has? la "commit") (has? lb "commit")) "windows A and B are up")

  (println "two-finger tap")
  (let [ls (during :a :tap-open)]
    (gate! (and (has? ls "button 273 1 toplevel") (has? ls "button 273 0")) "the tap is a right click on A, down and up")
    (gate! (and (has? ls "popup_open") (has? ls "popup_commit")) "A opened its menu")
    (gate! (shows-menu? :tap-open) "segel draws the menu (red at its middle)")
    (gate! (has? ls "popup_frame") "the menu gets frame callbacks")
    (gate! (= {:popups 1 :grab true} (:popup (step :tap-open))) "segel holds one popup and its grab"))
  (let [ls (during :a :tap-picked)]
    (gate! (and (has? ls "enter popup") (has? ls "button 272 1 popup") (has? ls "menu_activate"))
           "the pointer enters the menu and a left click picks an item")
    (gate! (= {:popups 0 :grab false} (:popup (step :tap-picked))) "the grab ended with the menu"))

  (println "two-finger press (clickfinger)")
  (let [held (during :a :press-held) rel (during :a :press-released)]
    (gate! (and (has? held "button 273 1 toplevel") (has? held "popup_commit")) "the press is a right click and opens the menu")
    (gate! (shows-menu? :press-held) "the menu shows while the fingers are down")
    (gate! (has? rel "button 273 0") "the release reaches A")
    (gate! (shows-menu? :press-released) "the menu stays up after the release, as under Hyprland"))
  (let [la* (during :a :press-dismissed) lb* (during :b :press-dismissed)]
    (gate! (has? la* "popup_done") "a click on B dismisses A's menu")
    (gate! (and (has? lb* "button 272 1") (has? lb* "button 272 0")) "and the click reaches B, down and up")
    (gate! (= {:popups 0 :grab false} (:popup (step :press-dismissed))) "no grab is left"))

  (println "two-finger scroll, then tap")
  (let [ls (during :a :scroll-tap-open)]
    (gate! (has? ls "axis toplevel") "the scroll reaches A")
    (gate! (and (has? ls "button 273 1 toplevel") (has? ls "button 273 0") (has? ls "popup_commit")) "the tap after it right-clicks and opens the menu")
    (gate! (shows-menu? :scroll-tap-open) "segel draws the menu"))
  (gate! (has? (during :a :scroll-beside) "axis toplevel") "a scroll beside the menu reaches A's window")
  (gate! (has? (during :a :scroll-focus-away) "popup_done") "moving focus to B dismisses A's menu")
  (gate! (= {:popups 0 :grab false} (:popup (step :scroll-focus-away))) "no grab is left")
  (gate! (has? (during :a :scroll-after) "axis toplevel") "scrolling A works again, no Escape")

  (println "invariants")
  (doseq [[k ls] [[:a la] [:b lb]]]
    ;; Per surface: the release goes where the press went. A menu the client
    ;; destroys while a button is down on it takes that press with it.
    (let [bad (reduce (fn [{:keys [down] :as acc} l]
                        (if-let [[_ b st s] (re-matches #"button (\d+) (\d) (\S+)" l)]
                          (let [k [b s]]
                            (cond
                              (= st "1") (if (down k) (update acc :errs conj [:press-twice k]) (update acc :down conj k))
                              (down k) (update acc :down disj k)
                              :else (update acc :errs conj [:release-without-press k])))
                          (if (= l "popup_closed")
                            (update acc :down #(set (remove (fn [[_ s]] (= s "popup")) %)))
                            acc)))
                      {:down #{} :errs []} ls)]
      (gate! (and (empty? (:errs bad)) (empty? (:down bad)))
             (str "client " (name k) ": every press has its release on the same surface, no release without a press " (pr-str bad)))))
  (gate! (= (count (filter #(str/starts-with? % "popup_commit") la))
            (count (filter #{"popup_frame"} la)))
         "every menu that drew got a frame callback")
  (gate! (= (count (filter #(str/starts-with? % "popup_open") la))
            (count (filter #{"popup_closed"} la)))
         "every menu A opened was closed")
  (gate! (every? (fn [s] (let [{:keys [popups grab]} (:popup s)] (and (some? popups) (or (not grab) (pos? popups))))) steps)
         "segel never holds a popup grab without a popup"))

(if (seq @failures)
  (do (println "popup e2e FAILED:" (count @failures) "gate(s); logs and screenshots in" dir) (System/exit 1))
  (do (println "popup e2e passed") (fs/delete-tree dir)))
