(ns segel.keys
  "Key chord parser, binding registry, hold-to-talk press/release state,
  Doom-style leader prefix trie compiler, and app-scoped route tables."
  (:require [clojure.string :as str]
            [segel.core :as core]))

(def mod-bits
  {"SHIFT" 1
   "CTRL"  2
   "CONTROL" 2
   "ALT"   4
   "MOD1"  4
   "SUPER" 8
   "CMD"   8
   "META"  8
   "LOGO"  8})

;; Linux evdev keycodes (linux/input-event-codes.h)
(def keycodes
  {"ESCAPE" 1 "ESC" 1
   "1" 2 "2" 3 "3" 4 "4" 5 "5" 6 "6" 7 "7" 8 "8" 9 "9" 10 "0" 11
   "MINUS" 12 "EQUAL" 13 "BACKSPACE" 14 "TAB" 15
   "Q" 16 "W" 17 "E" 18 "R" 19 "T" 20 "Y" 21 "U" 22 "I" 23 "O" 24 "P" 25
   "LEFTBRACE" 26 "RIGHTBRACE" 27 "RETURN" 28 "ENTER" 28
   "A" 30 "S" 31 "D" 32 "F" 33 "G" 34 "H" 35 "J" 36 "K" 37 "L" 38
   "SEMICOLON" 39 "APOSTROPHE" 40 "GRAVE" 41 "`" 41 "BACKSLASH" 43
   "Z" 44 "X" 45 "C" 46 "V" 47 "B" 48 "N" 49 "M" 50
   "COMMA" 51 "," 51 "PERIOD" 52 "." 52 "SLASH" 53 "/" 53 "?" 53
   "SPACE" 57
   "F1" 59 "F2" 60 "F3" 61 "F4" 62 "F5" 63 "F6" 64
   "F7" 65 "F8" 66 "F9" 67 "F10" 68 "F11" 87 "F12" 88
   "PRINT" 99 "HOME" 102 "UP" 103 "PAGE_UP" 104 "LEFT" 105 "RIGHT" 106
   "END" 107 "DOWN" 108 "PAGE_DOWN" 109 "DELETE" 111
   "XF86AUDIOMUTE" 113 "XF86AUDIOLOWERVOLUME" 114 "XF86AUDIORAISEVOLUME" 115
   "XF86AUDIOMICMUTE" 248 "F20" 190 "XF86LAUNCHA" 120
   "XF86MONBRIGHTNESSDOWN" 224 "XF86MONBRIGHTNESSUP" 225})

(def keycode->char
  {2 "1" 3 "2" 4 "3" 5 "4" 6 "5" 7 "6" 8 "7" 9 "8" 10 "9" 11 "0"
   12 "-" 13 "="
   16 "q" 17 "w" 18 "e" 19 "r" 20 "t" 21 "y" 22 "u" 23 "i" 24 "o" 25 "p"
   30 "a" 31 "s" 32 "d" 33 "f" 34 "g" 35 "h" 36 "j" 37 "k" 38 "l"
   39 ";" 40 "'" 41 "`"
   44 "z" 45 "x" 46 "c" 47 "v" 48 "b" 49 "n" 50 "m"
   51 "," 52 "." 53 "/" 57 " "})

(def keycode->name
  {1 "escape" 14 "backspace" 15 "tab" 28 "enter" 57 "space"
   103 "up" 105 "left" 106 "right" 108 "down"})

(def shifted-char
  {"1" "!" "2" "@" "3" "#" "4" "$" "5" "%" "6" "^" "7" "&" "8" "*" "9" "(" "0" ")"
   "-" "_" "=" "+" "[" "{" "]" "}" ";" ":" "'" "\"" "`" "~" "\\" "|" "," "<" "." ">" "/" "?"})

(defn decode-overlay-key
  "Decode Zig overlay-key event fields into {:key :char :ctrl? :shift? :alt? :super? :pressed?}."
  [keycode packed-b]
  (let [pressed? (not= 0 (bit-and packed-b 1))
        mods (bit-shift-right packed-b 1)
        shift? (not= 0 (bit-and mods 1))
        ctrl?  (not= 0 (bit-and mods 2))
        alt?   (not= 0 (bit-and mods 4))
        super? (not= 0 (bit-and mods 8))
        raw (get keycode->char keycode)
        ch (if (and raw shift?)
             (or (get shifted-char raw) (str/upper-case raw))
             raw)
        kname (or (get keycode->name keycode) (when raw (str/lower-case raw)))]
    {:key kname
     :char ch
     :keycode keycode
     :ctrl? ctrl?
     :shift? shift?
     :alt? alt?
     :super? super?
     :pressed? pressed?}))

(defn parse-chord
  "Parse \"SUPER+SHIFT+M\" or \"CTRL+ALT+H\" -> {:mods bitmask :keycode int}."
  [chord-str]
  (let [trimmed (str/trim (or chord-str ""))
        raw-parts (if (str/blank? trimmed) [] (str/split trimmed #"\s*\+\s*" -1))]
    (when (or (empty? raw-parts) (some str/blank? raw-parts))
      (throw (ex-info (str "Malformed chord: " chord-str) {:chord chord-str})))
    (loop [xs (map str/upper-case raw-parts) mods 0 code nil]
      (if-let [p (first xs)]
        (if-let [mb (get mod-bits p)]
          (recur (rest xs) (bit-or mods mb) code)
          (if-let [kc (get keycodes p)]
            (if code
              (throw (ex-info (str "Multiple keys in chord: " chord-str) {:chord chord-str}))
              (recur (rest xs) mods kc))
            (throw (ex-info (str "Unknown key in chord: " p " (" chord-str ")") {:chord chord-str}))))
        (if code
          {:mods mods :keycode code}
          (throw (ex-info (str "Chord missing key: " chord-str) {:chord chord-str})))))))

(defn make-registry []
  {:next-id 1
   :next-node-id 1
   :bindings []          ;; [{:id :chord :mods :keycode :kind :locked :repeating :on-press :on-release :label}]
   :actions {}           ;; id -> {:on-press fn :on-release fn :chord str :label str}
   :hold-values {}       ;; id -> return value of :on-press passed to :on-release
   :leader-nodes {}      ;; node-id -> {:id :parent :key-label :title :rows [[k label] ...] :kind :action-id}
   :leader-roots {}      ;; keyword name -> root node-id
   :app-routes []})

(defn- same-chord? [mods keycode x]
  (and (= mods (:mods x)) (= keycode (:keycode x))))

(defn register-bind
  "Bind CHORD to OPTS (:on-press, :on-release for a hold, :label, :locked,
  :repeating). A chord bound earlier is replaced, so init.clj can rebind a
  default."
  [reg chord opts]
  (let [{:keys [mods keycode]} (parse-chord chord)
        id (:next-id reg)
        kind (if (:on-release opts) :hold :press)
        entry {:id id
               :chord chord
               :mods mods
               :keycode keycode
               :kind kind
               :locked (boolean (:locked opts))
               :repeating (boolean (:repeating opts))
               :label (or (:label opts) chord)}]
    (-> reg
        (update :next-id inc)
        (update :bindings #(conj (filterv (complement (partial same-chord? mods keycode)) %) entry))
        (assoc-in [:actions id] {:on-press (:on-press opts)
                                 :on-release (:on-release opts)
                                 :chord chord
                                 :label (:label entry)}))))

(defn register-leader-tree
  "Compile a declarative leader menu tree into flat Zig trie nodes + which-key display rows.
  Spec format:
    {:title \"Rex\"
     :keys [[\"w\" {:title \"Window\" :keys [[\"h\" {:label \"Focus left\" :fn ...}]]}]
            [\",\" {:label \"Switch buffer\" :fn ...}]]}"
  [reg root-key spec]
  (let [root-id (:next-node-id reg)
        reg (-> reg
                (update :next-node-id inc)
                (assoc-in [:leader-roots root-key] root-id)
                (assoc-in [:leader-nodes root-id]
                          {:id root-id :parent 0 :mods 0 :keycode 0 :kind :root
                           :title (:title spec (name root-key))
                           :rows (mapv (fn [[k v]] [k (or (:label v) (str "+" (:title v)))])
                                       (:keys spec))}))]
    (letfn [(add-children [r parent-id items]
              (reduce
               (fn [acc [k entry]]
                 (let [chord-str (if (and (= 1 (count k)) (re-matches #"[A-Z]" k))
                                   (str "SHIFT+" k)
                                   (case k
                                     "?" "SHIFT+SLASH"
                                     "SPC" "SPACE"
                                     "`" "GRAVE"
                                     k))
                       {:keys [mods keycode]} (parse-chord chord-str)
                       nid (:next-node-id acc)]
                   (if (:keys entry)
                     (let [rows (mapv (fn [[ck cv]] [ck (or (:label cv) (str "+" (:title cv)))])
                                      (:keys entry))
                           acc (-> acc
                                   (update :next-node-id inc)
                                   (assoc-in [:leader-nodes nid]
                                             {:id nid :parent parent-id :mods mods :keycode keycode
                                              :kind :prefix :title (:title entry) :rows rows}))]
                       (add-children acc nid (:keys entry)))
                     (let [aid (:next-id acc)
                           acc (-> acc
                                   (update :next-id inc)
                                   (update :next-node-id inc)
                                   (assoc-in [:actions aid]
                                             {:on-press (:fn entry)
                                              :chord (str (name root-key) " " k)
                                              :label (:label entry)})
                                   (assoc-in [:leader-nodes nid]
                                             {:id nid :parent parent-id :mods mods :keycode keycode
                                              :kind :leaf :action-id aid :label (:label entry)}))]
                       acc))))
               r
               items))]
      (add-children reg root-id (:keys spec)))))

(defn register-app-route
  "Register an app-scoped key route:
    {:class \"google-chrome\" :chord \"CTRL+L\" :remap \"CTRL+SHIFT+H\"}
    {:class \"dev.engstrand.RexPane\" :chord \"ALT+SPACE\" :leader :local-rex}
    {:class \"dev.engstrand.Rex\" :chord \"ALT+SPACE\" :pass true}
    {:class \"\" :chord \"ALT+SPACE\" :fn open-palette!}
  A route for the same class and chord registered earlier is replaced, and a
  route for one class wins over a class \"\" route for every class."
  [reg {:keys [class chord remap leader pass fn label]}]
  (let [{:keys [mods keycode]} (parse-chord chord)
        cls (or class "")
        reg (update reg :app-routes
                    (partial filterv #(not (and (= cls (:class %))
                                                (same-chord? mods keycode %)))))]
    (cond
      pass
      (update reg :app-routes conj
              {:class (or class "") :mods mods :keycode keycode :kind :pass
               :out-mods 0 :out-keycode 0 :leader-root 0 :action-id 0})

      remap
      (let [out (parse-chord remap)]
        (update reg :app-routes conj
                {:class (or class "") :mods mods :keycode keycode :kind :remap
                 :out-mods (:mods out) :out-keycode (:keycode out) :leader-root 0 :action-id 0}))

      leader
      (let [rid (or (get-in reg [:leader-roots leader]) 0)]
        (update reg :app-routes conj
                {:class (or class "") :mods mods :keycode keycode :kind :leader
                 :out-mods 0 :out-keycode 0 :leader-root rid :action-id 0}))

      :else
      (let [aid (:next-id reg)]
        (-> reg
            (update :next-id inc)
            (assoc-in [:actions aid] {:on-press fn :chord chord :label (or label chord)})
            (update :app-routes conj
                    {:class (or class "") :mods mods :keycode keycode :kind :action
                     :out-mods 0 :out-keycode 0 :leader-root 0 :action-id aid}))))))

(defn- popcount [n]
  (loop [x (long n) c 0]
    (if (zero? x) c (recur (bit-and x (dec x)) (inc c)))))

(defn routes-in-order
  "REG's app routes in the order the router tries them: routes for one class
  before class \"\" routes, else in registration order."
  [reg]
  (sort-by #(if (= "" (:class %)) 1 0) (:app-routes reg)))

(defn sync-to-zig!
  "Push the compiled binding, leader trie, and app-route tables into Zig."
  [reg]
  (core/clear-bindings!)
  ;; Sort global bindings with more modifier bits first so SUPER+SHIFT+M checks before SUPER+M.
  (doseq [b (sort-by #(- (popcount (:mods %))) (:bindings reg))]
    (core/add-binding! (:id b) (:mods b) (:keycode b) (:kind b) (:locked b) (:repeating b)))
  (doseq [n (sort-by :id (vals (:leader-nodes reg)))]
    (core/add-leader-node! (:id n) (:parent n) (:mods n) (:keycode n) true (:kind n) (:action-id n 0)))
  (doseq [r (routes-in-order reg)]
    (core/add-app-route! (:class r) (:mods r) (:keycode r) (:kind r)
                         (:out-mods r) (:out-keycode r) (:leader-root r) (:action-id r))))
