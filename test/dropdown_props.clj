;; Generative properties of the drop-down terminal in segel's pure window model:
;; random command sequences (map and unmap of ordinary and drop-down
;; windows, focus, workspace switches, fullscreen, Cmd+P toggles, hides,
;; the end of the slide up) on random outputs and gaps, each followed by
;; settle-dropdown as segel.main/sync-scene! does, checked after every step:
;;   - down means focused: the drop-down shows only while it has the focus,
;;     and a drop-down window never has it otherwise;
;;   - geometry: top-aligned (y 0), :drop-height of the output's height, the
;;     tiled area's width, drawn last (over a fullscreen window too), :drop 1
;;     coming down and 2 going up, and in no layout once it is up;
;;   - focus restore: sent up (Cmd+P, hide-dropdown), the focus goes back to the
;;     window it came down over when that still shows, else to a window;
;;   - a drop-down window is on no workspace, and out of sight it is sized
;;     ahead at its drop-down size (hidden-placements);
;; plus the law that two toggles with nothing between leave focus as it was.
;;
;;   segel --eval '(load-file "test/dropdown_props.clj")'
;;
;; PROPS_N (default 300) cases per property, PROPS_SEED (default 641) the seed.
(ns dropdown-props
  (:require [clojure.test.check :as tc]
            [clojure.test.check.generators :as gen]
            [clojure.test.check.properties :as prop]
            [segel.layout :as layout]
            [segel.state :as state]))

(def n-tests (parse-long (or (System/getenv "PROPS_N") "300")))
(def seed (parse-long (or (System/getenv "PROPS_SEED") "641")))

(def drop-class "dev.engstrand.Kaj.drop")
(def classes ["com.mitchellh.ghostty" "google-chrome" "dev.engstrand.KajPane" drop-class drop-class])

(def gen-id (gen/choose 1 8))

(def gen-cmd
  (gen/frequency
   [[5 (gen/tuple (gen/return :map) gen-id (gen/elements classes))]
    [2 (gen/tuple (gen/return :unmap) gen-id)]
    [2 (gen/tuple (gen/return :focus) gen-id)]
    [1 (gen/tuple (gen/return :switch) (gen/choose 1 3))]
    [1 (gen/tuple (gen/return :fullscreen) gen-id)]
    [5 (gen/return [:toggle])]
    [2 (gen/return [:hide])]
    [2 (gen/return [:release])]]))

(def gen-setup
  (gen/tuple (gen/elements [[1600 1000] [2560 1600] [1280 800] [1000 1600] [320 240]])
             (gen/elements [0 4 9 16])
             (gen/elements [nil 0.5 0.4 0.75])))

(defn start [[out gaps share]]
  (-> (state/initial-state out)
      (update :opts merge (cond-> {:gaps-out gaps} share (assoc :drop-height share)))
      (state/set-rule {:name "dropdown" :class #"^dev\.engstrand\.Kaj\.drop$" :dropdown true})))

(defn step
  "One command, then settle-dropdown, as segel.main does."
  [st [op a b]]
  (state/settle-dropdown
   (case op
     :map (state/map-window st {:id a :class b :title (str "w" a)})
     :unmap (state/unmap-window st a)
     :focus (state/focus-window st a)
     :switch (state/switch-workspace st a)
     :fullscreen (state/toggle-fullscreen st a)
     :toggle (state/toggle-dropdown st)
     :hide (state/hide-dropdown st)
     :release (state/release-dropdown st))))

;; ------------------------------------------------------------------ reach

(def reach (atom {:down 0 :over-fullscreen 0 :restored 0 :return-gone 0 :stolen 0
                  :map-while-wanted 0 :next-comes-down 0 :released 0 :portrait 0}))

(defn note! [k] (swap! reach update k inc))

(defn note-reach! [prev [op] st]
  (let [{:keys [shown leaving]} (:dropdown st)
        p (:dropdown prev)]
    (when shown (note! :down))
    (when (and shown (get-in st [:ws-fullscreen (:active-ws st)])) (note! :over-fullscreen))
    (when (and (:shown p) (#{:toggle :hide} op) (:return p) (= (:focused st) (:return p))) (note! :restored))
    (when (and (:shown p) (#{:toggle :hide} op) (:return p) (not= (:focused st) (:return p))) (note! :return-gone))
    (when (and (:shown p) (not (#{:toggle :hide :unmap} op)) (not shown)) (note! :stolen))
    (when (and (:want p) (= op :map) shown) (note! :map-while-wanted))
    (when (and (:shown p) (= op :unmap) shown) (note! :next-comes-down))
    (when (and (:leaving p) (= op :release) (not leaving)) (note! :released))
    (when (and shown (let [[w h] (:output st)] (> h w))) (note! :portrait))))

;; ------------------------------------------------------------------ checks

(defn problems
  "What is wrong with ST after CMD from PREV (both settled)."
  [prev cmd st]
  (let [{:keys [ids shown leaving]} (:dropdown st)
        cur (state/dropdown-current st)
        [vw vh] (:output st)
        opts (merge layout/default-opts (:opts st))
        want-w (- vw (* 2 (:gaps-out opts)))
        want-h (Math/round (* vh (double (:drop-height opts))))
        placed (:windows (state/solve-active st))
        top (peek placed)
        drops (filter :drop placed)
        f (:focused st)
        [op] cmd
        p-shown (get-in prev [:dropdown :shown])
        p-ret (get-in prev [:dropdown :return])
        ahead (into {} (map (juxt :id identity)) (state/hidden-placements st))]
    (cond-> []
      (some #(contains? (:windows st) %) ids)
      (conj :drop-window-on-a-workspace)

      (and shown (not= f cur))
      (conj :down-without-focus)

      (and (not shown) f (state/dropdown? st f))
      (conj :focused-while-up)

      (and (or shown leaving) cur
           (not (and (= cur (:id top)) (= 0 (:y top))
                     (= (:gaps-out opts) (:x top))
                     (= want-w (:w top))
                     (= want-h (long (:h top)))
                     (= (if shown 1 2) (:drop top))
                     (= 1 (count drops)))))
      (conj [:geometry top])

      (and (not shown) (not leaving) (seq drops))
      (conj :in-the-layout-while-up)

      ;; Sent up (Cmd+P, hide-dropdown): the focus goes back to the window it came
      ;; down over when that still shows.
      (and p-shown (#{:toggle :hide} op) p-ret
           (contains? (:windows st) p-ret)
           (= (:active-ws st) (get-in st [:windows p-ret :ws]))
           (contains? (state/visible-ids st) p-ret)
           (not= f p-ret))
      (conj [:focus-not-restored p-ret f])

      (and p-shown (#{:toggle :hide} op) (not shown) f (not (contains? (:windows st) f)))
      (conj [:focus-on-nothing f])

      ;; Out of sight, a drop-down window is sized ahead at its drop-down size.
      (not-every? (fn [id]
                    (or (and (or shown leaving) (= id cur))
                        (let [a (ahead id)] (and a (= want-w (:w a)) (= want-h (long (:h a)))))))
                  ids)
      (conj :not-sized-ahead))))

(def invariants
  (prop/for-all [setup gen-setup
                 cmds (gen/vector gen-cmd 1 40)]
    (loop [st (start setup) [c & more] cmds]
      (if-not c
        true
        (let [st' (step st c)
              bad (problems st c st')]
          (note-reach! st c st')
          (if (seq bad)
            (do (println "   " (pr-str c) bad) false)
            (recur st' more)))))))

;; Cmd+P twice with nothing between: the focus is where it was, and the
;; drop-down is up again (or down again) as before.
(def round-trip
  (prop/for-all [setup gen-setup
                 cmds (gen/vector gen-cmd 0 30)]
    (let [st (reduce step (start setup) cmds)
          st2 (-> st (step [:toggle]) (step [:toggle]))]
      (or (nil? (state/dropdown-current st))
          (and (= (:focused st) (:focused st2))
               (= (get-in st [:dropdown :shown]) (get-in st2 [:dropdown :shown])))))))

(defn check [idx k p]
  (let [s (+ seed idx)
        r (tc/quick-check n-tests p :seed s :max-size 40)]
    (if (:pass? r)
      (println "  ok  " k (str "(" (:num-tests r) " cases, seed " s ")"))
      (println "  FAIL" k (str "(seed " s ")") "smallest:" (pr-str (get-in r [:shrunk :smallest]))))
    r))

(let [_ (println "drop-down properties: base seed" seed "cases" n-tests)
      results [(check 0 :invariants invariants) (check 1 :round-trip round-trip)]
      r @reach
      missed (keep (fn [[k v]] (when (zero? v) k)) r)]
  (println "  reach:" r)
  (when (seq missed) (println "  FAIL reach: never" missed))
  (if (or (some (complement :pass?) results) (seq missed))
    (do (println "drop-down properties: failed") (System/exit 1))
    (println "drop-down properties: all passed")))
