(load-file "test/fixtures.clj")

(ns clj-tests
  "Unit and property tests for segel's pure Clojure policy, layout solver,
  declarative Kaj tab groups, key chord parser, Dusk UI ranking, SQLite FTS5
  clipboard/keylog, and hyprctl JSON compatibility."
  (:require [babashka.fs :as fs]
            [cheshire.core :as json]
            [clojure.string :as str]
            [clojure.test :refer [deftest is testing run-tests]]
            [clojure.test.check :as tc]
            [clojure.test.check.generators :as gen]
            [clojure.test.check.properties :as prop]
            [segel.clipboard :as clip]
            [segel.compat :as compat]
            [segel.keys :as keys]
            [segel.layout :as layout]
            [segel.levels :as levels]
            [segel.state :as state]
            [segel.test-fixtures :as fx]
            [segel.ui :as ui]))

(deftest layout-dwindle-and-gaps-test
  (testing "Single window respects M1 9px outer gap on 1600x1000 logical output"
    (let [{:keys [windows tab-bars]} (layout/solve-workspace [:dwindle [1]] [] nil [1600 1000] {})]
      (is (= 1 (count windows)))
      (is (empty? tab-bars))
      (is (= {:x 9 :y 9 :w 1582 :h 982 :radius 11}
             (select-keys (first windows) [:x :y :w :h :radius])))))
  (testing "Two windows split horizontally with exact 5px inner gap"
    (let [{:keys [windows]} (layout/solve-workspace [:dwindle [1 2]] [] nil [1600 1000] {})
          [a b] windows]
      (is (= 2 (count windows)))
      (is (= 5 (- (:x b) (+ (:x a) (:w a)))))
      (is (= 1582 (+ (:w a) 5 (:w b))))))
  (testing "Fullscreen covers 1600x1000 with radius 0 (direct scanout eligible)"
    (let [{:keys [windows]} (layout/solve-workspace [:dwindle [1 2]] [] 2 [1600 1000] {})]
      (is (= 1 (count windows)))
      (is (= {:id 2 :x 0 :y 0 :w 1600 :h 1000 :radius 0 :fullscreen true}
             (select-keys (first windows) [:id :x :y :w :h :radius :fullscreen]))))))

(deftest declarative-kaj-tabs-test
  (testing "Kaj tab group renders 18px tab bar and shows only active tab + tiled panes beside it"
    (let [st (-> (fx/rules-state)
                 (state/map-window {:id 1 :class "dev.engstrand.KajPane" :title "tab-1"})
                 (state/map-window {:id 2 :class "dev.engstrand.KajPane" :title "tab-2"})
                 (state/map-window {:id 3 :class "dev.engstrand.KajPane" :title "tab-3"})
                 (state/map-window {:id 4 :class "dev.engstrand.KajPane" :title "side-pane"})
                 (state/reconcile-kaj-tabs {:workspace 1 :tabs [1 2 3] :active 2 :tiled [4] :focus 2}))
          {:keys [windows tab-bars]} (state/solve-active st)]
      (is (= 2 (count windows)))
      (is (= #{2 4} (set (map :id windows))))
      (is (= 1 (count tab-bars)))
      (is (= [1 2 3] (:members (first tab-bars))))
      (is (= 2 (:active (first tab-bars))))
      (is (= 18 (:h (first tab-bars))))
      ;; Focusing tab 3 switches active tab automatically!
      (let [st2 (state/focus-window st 3)
            solved2 (state/solve-active st2)]
        (is (= #{3 4} (set (map :id (:windows solved2)))))
        (is (= 3 (:active (first (:tab-bars solved2))))))
      ;; A non-Kaj window mapped onto the same workspace tiles beside Kaj, while hidden panes stay hidden!
      (let [st3 (-> st
                    (state/map-window {:id 5 :class "dev.engstrand.KajPane" :title "hidden-pane"})
                    (state/reconcile-kaj-tabs {:workspace 1 :tabs [1 2 3] :active 2 :tiled [4] :hidden [5] :focus 2})
                    (state/map-window {:id 6 :class "com.mitchellh.ghostty" :title "Ghostty"}))
            vis3 (set (map :id (:windows (state/solve-active st3))))]
        (is (= #{2 4 6} vis3))
        (is (not (contains? vis3 5)))))))

(deftest kaj-pair-below-test
  (testing "T415: a Tern pair's bottom pane stacks under the Kaj tab group at its height, with the gap between"
    (let [st (-> (fx/rules-state)
                 (state/map-window {:id 1 :class "dev.engstrand.KajPane" :title "shell"})
                 (state/map-window {:id 2 :class "dev.engstrand.KajPane" :title "varv"})
                 (state/map-window {:id 3 :class "dev.engstrand.KajPane" :title "varv list"})
                 (state/reconcile-kaj-tabs {:workspace 1 :tabs [1 2] :active 2 :tiled [3] :below {:window 3 :px 200} :focus 2}))
          {:keys [windows tab-bars]} (state/solve-active st)
          by-id (into {} (map (juxt :id identity)) windows)
          top (by-id 2) bottom (by-id 3)]
      (is (= #{2 3} (set (keys by-id))))
      (is (= 1 (count tab-bars)))
      (is (= (:x top) (:x bottom)) "one column")
      (is (= (:w top) (:w bottom)))
      (is (< (:y top) (:y bottom)) "the pair's pane is under")
      (is (= 5 (- (:y bottom) (+ (:y top) (:h top)))) "the inner gap between them")
      (is (= 200 (:h bottom)))
      (testing "another tab: the pair's pane hides with its tab"
        (let [st2 (state/reconcile-kaj-tabs st {:workspace 1 :tabs [1 2] :active 1 :hidden [3] :focus 1})]
          (is (= #{1} (set (map :id (:windows (state/solve-active st2))))))))
      (testing "without :below the pane tiles beside the group, as before"
        (let [st3 (state/reconcile-kaj-tabs st {:workspace 1 :tabs [1 2] :active 2 :tiled [3] :focus 2})
              ws (into {} (map (juxt :id identity)) (:windows (state/solve-active st3)))]
          (is (< (:x (ws 2)) (:x (ws 3))))))
      (testing "a tiny window never squeezes the top below a third"
        (let [st4 (state/reconcile-kaj-tabs st {:workspace 1 :tabs [1 2] :active 2 :tiled [3] :below {:window 3 :px 5000} :focus 2})
              ws (into {} (map (juxt :id identity)) (:windows (state/solve-active st4)))]
          (is (>= (:h (ws 2)) 300)))))))

(deftest kaj-tab-open-and-close-are-one-step-test
  (testing "T440: a pane window the hub has not placed waits hidden, then shows as its tab at once"
    (let [base (-> (fx/rules-state)
                   (state/set-rule {:name "kaj-await" :class #"^dev\.engstrand\.KajPane$" :title #"^kaj-slot " :await-place true})
                   (state/map-window {:id 1 :class "dev.engstrand.KajPane" :title "1 a"})
                   (state/map-window {:id 2 :class "dev.engstrand.KajPane" :title "2 b"})
                   (state/reconcile-kaj-tabs {:workspace 1 :tabs [1 2] :active 1 :focus 1
                                              :tab-layouts {1 {:tiled []} 2 {:tiled []}}
                                              :labels {1 "1 a" 2 "2 b"}}))
          st (state/map-window base {:id 3 :class "dev.engstrand.KajPane" :title "kaj-slot 77" :at 1000})]
      (is (= [1] (mapv :id (:windows (state/solve-active st)))) "not tiled beside the tabs")
      (is (= 1 (:focused st)) "nor focused")
      (is (= (select-keys (first (:windows (state/solve-active base))) [:x :y :w :h])
             (select-keys (state/predict-window base {:id 3 :class "dev.engstrand.KajPane" :title "kaj-slot 77"}) [:x :y :w :h]))
          "it draws its first frame at the tab group's size")
      ;; A reconcile made before the hub knew it keeps it waiting.
      (let [st' (state/reconcile-kaj-tabs st {:workspace 1 :tabs [1 2] :active 2 :focus 2 :tab-layouts {1 {:tiled []} 2 {:tiled []}}})]
        (is (= [2] (mapv :id (:windows (state/solve-active st'))))))
      (let [st' (state/reconcile-kaj-tabs st {:workspace 1 :tabs [1 2 3] :active 3 :focus 3
                                              :tab-layouts {1 {:tiled []} 2 {:tiled []} 3 {:tiled []}}
                                              :labels {1 "1 a" 2 "2 b" 3 "3 ~"}})]
        (is (= [3] (mapv :id (:windows (state/solve-active st')))))
        (is (= [1 2 3] (:members (first (:tab-bars (state/solve-active st'))))))
        (is (empty? (:awaiting st'))))
      ;; No hub: it shows after the wait.
      (is (= [1 3] (mapv :id (:windows (state/solve-active (state/release-awaiting st 2600 1500))))))
      (is (= [1] (mapv :id (:windows (state/solve-active (state/release-awaiting st 2000 1500))))))))
  (testing "T440: a spec without an active tab (sent as the active one closed) shows its right neighbour"
    (let [st (-> (fx/rules-state)
                 (state/map-window {:id 1 :class "dev.engstrand.KajPane" :title "1 a"})
                 (state/map-window {:id 2 :class "dev.engstrand.KajPane" :title "2 b"})
                 (state/map-window {:id 3 :class "dev.engstrand.KajPane" :title "3 c"})
                 (state/reconcile-kaj-tabs {:workspace 1 :tabs [1 2 3] :active 2 :focus 2
                                            :tab-layouts {1 {:tiled []} 2 {:tiled []} 3 {:tiled []}}}))
          st' (state/reconcile-kaj-tabs st {:workspace 1 :tabs [1 3] :hidden [2] :active nil :focus nil
                                            :tab-layouts {1 {:tiled []} 3 {:tiled []}}
                                            :labels {1 "1 a" 3 "2 c"}})]
      (is (= [3] (mapv :id (:windows (state/solve-active st')))))
      (is (= 3 (:focused st')))
      (is (= {1 "1 a" 3 "2 c"} (get-in st' [:ws-tab-labels 1])) "the bar's numbers change with it")
      ;; Its window going later changes nothing that shows.
      (is (= [3] (mapv :id (:windows (state/solve-active (state/unmap-window st' 2))))))))
  (testing "T440: heir is the right neighbour, else the left"
    (is (= 3 (state/heir [1 2 3] 2 [1 3])))
    (is (= 2 (state/heir [1 2 3] 3 [1 2])))
    (is (= 1 (state/heir [1 2 3] 1 [1 3])))
    (is (= 4 (state/heir [1 2 3] 9 [4])))))

(deftest kaj-per-tab-layouts-atomic-switch-test
  (testing "Per-tab :tab-layouts preconfigure each tab at its own rect and switch atomically on focus-window"
    (let [st (-> (fx/rules-state)
                 (state/map-window {:id 1 :class "dev.engstrand.KajPane" :title "1 shell"})
                 (state/map-window {:id 2 :class "dev.engstrand.KajPane" :title "2 varv"})
                 (state/map-window {:id 3 :class "dev.engstrand.KajPane" :title "varv list"})
                 (state/map-window {:id 4 :class "dev.engstrand.KajPane" :title "3 split-l"})
                 (state/map-window {:id 5 :class "dev.engstrand.KajPane" :title "split-r"})
                 (state/reconcile-kaj-tabs
                  {:workspace 1 :tabs [1 2 4] :active 2 :tiled [3] :hidden [5]
                   :below {:window 3 :px 200} :focus 2
                   :tab-layouts {1 {:tiled []}
                                 2 {:tiled [3] :below {:window 3 :px 200}}
                                 4 {:tiled [5]}}}))
          vis2 (into {} (map (juxt :id identity)) (:windows (state/solve-active st)))
          hid2 (into {} (map (juxt :id identity)) (state/hidden-placements st))]
      ;; Tab 2 is active with its Tern pair (2 over 3); hidden Tab 1 keeps FULL height,
      ;; and hidden Tab 4 keeps its split widths!
      (is (= #{2 3} (set (keys vis2))))
      (is (= #{1 4 5} (set (keys hid2))))
      (is (> (:h (hid2 1)) (:h (vis2 2))) "single tab 1 stays full height while pair tab 2 is active")
      (is (< (:w (hid2 4)) (:w (hid2 1))) "split tab 4 left pane keeps split width")
      (is (= (:h (hid2 4)) (:h (hid2 1))) "split tab 4 left keeps full tab height")
      (is (> (:h (hid2 5)) (:h (hid2 4))) "split tab 4 right pane fills workspace height beside the tab bar")
      ;; Switching to Tab 1 via focus-window alone hides Tab 2's bottom pane atomically,
      ;; with ZERO height change for Tab 1 (matches its hidden-placement!).
      (let [st1 (state/focus-window st 1)
            vis1 (into {} (map (juxt :id identity)) (:windows (state/solve-active st1)))
            hid1 (into {} (map (juxt :id identity)) (state/hidden-placements st1))]
        (is (= #{1} (set (keys vis1))) "Tab 2's pair bottom pane disappears atomically")
        (is (= (select-keys (hid2 1) [:w :h]) (select-keys (vis1 1) [:w :h])) "Tab 1 needs zero resize")
        (is (= (select-keys (vis2 2) [:w :h]) (select-keys (hid1 2) [:w :h])) "Tab 2 stays at pair height while hidden")
        (is (= (select-keys (vis2 3) [:w :h]) (select-keys (hid1 3) [:w :h])) "Tab 2's bottom pane stays preconfigured"))
      ;; Focusing a hidden split pane (5) activates Tab 4 atomically and focuses 5!
      (let [st4 (state/focus-window st 5)
            vis4 (into {} (map (juxt :id identity)) (:windows (state/solve-active st4)))]
        (is (= 5 (:focused st4)) "hidden secondary pane of another tab can take focus directly")
        (is (= #{4 5} (set (keys vis4))) "Tab 4's full split layout activates atomically")
        (is (= (select-keys (hid2 4) [:w :h]) (select-keys (vis4 4) [:w :h])) "Tab 4 left needs zero resize")
        (is (= (select-keys (hid2 5) [:w :h]) (select-keys (vis4 5) [:w :h])) "Tab 4 right needs zero resize"))
      ;; Unmapping a pair bottom pane cleans :ws-kaj-tabs cleanly.
      (let [st-u (state/unmap-window st 3)
            st-u2 (state/focus-window (state/focus-window st-u 1) 2)]
        (is (= #{2} (set (map :id (:windows (state/solve-active st-u2))))))))))

(deftest window-rules-and-focus-invariants-test
  (testing "IntelliJ goes to workspace 4, varv-popup floats centered with 1px #4c4f69 border"
    (let [st (-> (fx/rules-state)
                 (state/map-window {:id 10 :class "jetbrains-idea" :title "IDEA"})
                 (state/map-window {:id 11 :class "dev.engstrand.VarvPopup" :title "Router"}))
          solved (state/solve-active st)
          popup (first (:windows solved))]
      (is (= 4 (get-in st [:windows 10 :ws])))
      (is (= 1 (get-in st [:windows 11 :ws])))
      (is (= {:id 11 :w 760 :h 300 :x 420 :y 350 :border-w 1 :border-color "#4c4f69" :floating true}
             (select-keys popup [:id :w :h :x :y :border-w :border-color :floating])))))
  (testing "Unmapping focused window restores focus to remaining window on active workspace"
    (let [st (-> (fx/rules-state)
                 (state/map-window {:id 1 :class "a" :title "A"})
                 (state/map-window {:id 2 :class "b" :title "B"})
                 (state/unmap-window 2))]
      (is (= 1 (:focused st)))
      (is (nil? (:focused (state/unmap-window st 1))))))
  (testing "Closing a popup returns focus and the active tab to the window it opened over, not the last one mapped"
    (let [st (-> (fx/rules-state)
                 (state/map-window {:id 1 :class "com.mitchellh.ghostty" :title "A"})
                 (state/map-window {:id 2 :class "com.mitchellh.ghostty" :title "B"})
                 (state/map-window {:id 3 :class "com.mitchellh.ghostty" :title "C"})
                 (state/reconcile-kaj-tabs {:workspace 1 :tabs [1 2 3] :active 1 :focus 1}))
          tree (get-in st [:ws-trees 1])
          closed (-> st
                     (state/map-window {:id 9 :class "dev.engstrand.VarvPopup" :title "varv"})
                     (state/unmap-window 9))]
      (is (= 1 (:focused closed)))
      (is (= tree (get-in closed [:ws-trees 1])))
      (testing "and when that window closed meanwhile, the one focused before it"
        (let [st (-> st (state/focus-window 2) (state/focus-window 1)
                     (state/map-window {:id 9 :class "dev.engstrand.VarvPopup" :title "varv"})
                     (state/unmap-window 1)
                     (state/unmap-window 9))]
          (is (= 2 (:focused st)))))))
  (testing "set-rule with :no-focus maps windows without stealing focus, and reconcile-kaj-tabs respects :ours? and :hidden"
    (let [st (-> (fx/rules-state)
                 (state/map-window {:id 1 :class "google-chrome" :title "Chrome"})
                 (state/set-rule {:name "kaj-home" :class #"^dev\.engstrand\.KajPane$" :workspace 1 :no-focus true})
                 (state/map-window {:id 2 :class "dev.engstrand.KajPane" :title "tab-1"})
                 (state/map-window {:id 3 :class "dev.engstrand.KajPane" :title "hidden-pane"}))]
      (is (= 1 (:focused st)))
      (let [st2 (state/reconcile-kaj-tabs st {:workspace 1 :tabs [2] :active 2 :hidden [3] :focus 2 :ours? false})]
        (is (= 1 (:focused st2)))
        ;; Chrome (1) stays visible beside Kaj tab (2), while hidden Kaj pane (3) stays hidden.
        (is (= #{1 2} (set (map :id (:windows (state/solve-active st2)))))))
      (let [st3 (state/reconcile-kaj-tabs st {:workspace 1 :tabs [2] :active 2 :hidden [3] :focus 2 :ours? false :raise? true})]
        (is (= 2 (:focused st3)))))))

(deftest chord-parser-and-leader-trie-test
  (is (= {:mods 10 :keycode 50} (keys/parse-chord "SUPER+CTRL+M")))
  (is (= {:mods 9 :keycode 50} (keys/parse-chord "SUPER+SHIFT+M")))
  (is (= {:mods 6 :keycode 35} (keys/parse-chord "CTRL+ALT+H")))
  (is (= {:mods 0 :keycode 248} (keys/parse-chord "XF86AudioMicMute")))
  (is (= {:mods 0 :keycode 190} (keys/parse-chord "F20")))
  (is (= {:mods 0 :keycode 120} (keys/parse-chord "XF86LaunchA")))
  (let [reg (keys/register-leader-tree
             (keys/make-registry) :local-kaj
             {:title "Kaj"
              :keys [["w" {:title "Window" :keys [["h" {:label "Left" :fn identity}]]}]
                     ["," {:label "Buffer" :fn identity}]]})]
    (is (= 1 (get-in reg [:leader-roots :local-kaj])))
    (is (= 4 (count (:leader-nodes reg)))))
  (testing "init.clj can rebind a default: a chord bound again replaces the first"
    (let [reg (-> (keys/make-registry)
                  (keys/register-bind "SUPER+RETURN" {:label "Terminal" :on-press identity})
                  (keys/register-bind "SUPER+RETURN" {:label "Mine" :on-press identity}))]
      (is (= ["Mine"] (map :label (:bindings reg))))))
  (testing "An app's own Alt+Space route wins over the catch-all, whatever order they came in"
    (let [reg (-> (keys/make-registry)
                  (keys/register-app-route {:class "" :chord "ALT+SPACE" :fn identity})
                  (keys/register-app-route {:class "org.example.Term" :chord "ALT+SPACE" :pass true})
                  (keys/register-app-route {:class "org.example.Term" :chord "ALT+SPACE" :remap "CTRL+SPACE"}))]
      (is (= [["org.example.Term" :remap] ["" :action]]
             (map (juxt :class :kind) (keys/routes-in-order reg)))))))

(deftest palette-ranking-and-ui-tree-test
  (let [items [{:label "Switch workspace" :keys "ALT+1" :shortcut "ws"}
               {:label "Workspace 2 (Chrome)" :keys "SUPER+U"}
               {:label "Close window" :keys "ALT+W"}]
        r1 (ui/rank-entries items "ws")
        r2 (ui/rank-entries items "alt+w")]
    (is (= "Switch workspace" (:label (first r1))))
    (is (= "Close window" (:label (first r2)))))
  (testing "Empty UI returns nil so direct scanout can activate"
    (is (nil? (ui/build-ui-tree {:tab-bars [] :windows {} :notifications [] :osd nil
                                 :launcher nil :leader-panel nil :winhints nil :error-msg nil}
                                [1600 1000]))))
  (testing "Multiline system-info notification splits into separate text lines"
    (let [tree (ui/build-ui-tree
                {:tab-bars [] :windows {} :osd nil :launcher nil :leader-panel nil :winhints nil :error-msg nil
                 :notifications [{:id 7 :summary "Line 1\nLine 2\nLine 3\nLine 4\nLine 5" :body "" :urgency 1}]}
                [1600 1000])
          notif-card (-> tree :children first :children first)]
      (is (= 5 (count (:children notif-card))))
      (is (= "Line 5" (:text (last (:children notif-card))))))))

(deftest palette-secret-and-refresh-properties-test
  (let [seed (or (some-> (System/getenv "SEGEL_PROPS_SEED") parse-long) (System/currentTimeMillis))
        reached (atom #{})
        reach! (fn [k v] (when v (swap! reached conj k)) true)
        gen-char* (gen/frequency [[8 (gen/elements (seq "abAB 19:\\'\""))] [1 (gen/elements [\å \é \● \_])]])
        gen-text (gen/let [n (gen/frequency [[3 (gen/elements [0 1 23 24 25 63])] [2 (gen/choose 2 12)]])]
                   (gen/fmap #(apply str %) (gen/vector gen-char* n)))
        ;; Few labels and values, so lists before and after a refresh overlap.
        gen-items (gen/let [n (gen/elements [0 1 2 7 8 9 30])
                            vs (gen/vector (gen/one-of [(gen/choose 0 12) (gen/return nil)]) n)]
                    (gen/return (vec (for [v (distinct vs)] {:label (str "net" v) :value v}))))
        texts (fn texts [node] (concat (when (:text node) [(:text node)]) (mapcat texts (:children node))))
        drawn (fn [launcher] (texts (ui/build-ui-tree {:launcher launcher} [1600 1000])))
        ;; Same-length secrets draw the same, so nothing drawn tells them apart.
        p-secret (prop/for-all [a gen-text pad gen-char* prompt (gen/elements [nil "Password"])]
                   (let [b (apply str (repeat (count a) pad))
                         launcher (fn [q secret] {:query q :matches [] :selected 0 :prompt prompt :free true :secret secret})
                         blank-alike? (= (str/blank? a) (str/blank? b))]
                     (reach! :long-secret (> (count a) 24))
                     (reach! :differs (and blank-alike? (not= a b)))
                     (and (or (not blank-alike?) (= (drawn (launcher a true)) (drawn (launcher b true))))
                          (or (str/blank? a) (= [(str a "_")] (drawn (launcher a false)))))))
        p-refresh (prop/for-all [old gen-items new gen-items
                                 query (gen/elements ["" "net" "net1" "1" "zz"])
                                 pick gen/nat]
                    (let [matches (ui/rank-entries old query)
                          selected (if (seq matches) (mod pick (count matches)) 0)
                          before {:items old :matches matches :query query :selected selected :prompt "p" :id "x"}
                          after (ui/refresh-launcher before new)
                          value (:value (get matches selected))
                          still? (and (some? value) (some #(= value (:value %)) (:matches after)))]
                      (reach! :selection-moved (and still? (not= selected (:selected after))))
                      (reach! :selection-gone (and (some? value) (not still?) (seq (:matches after))))
                      (reach! :emptied (and (seq matches) (empty? (:matches after))))
                      (and (= (dissoc before :items :matches :selected) (dissoc after :items :matches :selected))
                           (= (set (map :label (:matches after)))
                              (set (map :label (filter #(ui/score-entry % query) new))))
                           (if (seq (:matches after))
                             (some? (get (:matches after) (:selected after)))
                             (zero? (:selected after)))
                           (or (not still?) (= value (:value (get (:matches after) (:selected after))))))))]
    (testing (str "seed " seed)
      (doseq [[nm p] {:secret p-secret :refresh p-refresh}
              :let [r (tc/quick-check 300 p :seed seed)]]
        (is (:pass? r) (str nm " " (pr-str (select-keys r [:seed :fail :shrunk])))))
      (is (= #{:long-secret :differs :selection-moved :selection-gone :emptied} @reached)))))

(deftest overlays-do-not-overlap-test
  ;; T447: the OSD sat on the first notification (both at the top right).
  ;; It goes to the bottom centre, clear of the notifications and the tab
  ;; bars along the top, and to the top centre while the palette is there.
  (let [notif [{:id 1 :summary "Build finished" :body "make lint: 0 problems" :urgency 1}]
        osd {:label "Vol" :percent 62 :muted? false}
        launcher {:query "" :matches [{:label "a"} {:label "b"}] :selected 0}
        span (fn [n] [(:left n) (+ (:left n) (:width n))])
        apart? (fn [[a0 a1] [b0 b1]] (or (<= a1 b0) (<= b1 a0)))
        pill-of (fn [tree] (some #(when (some #{"Vol"} (map :text (:children %))) %) (:children tree)))
        vh 1000]
    (doseq [vw [600 800 1000 1280 1600 2560] err [nil "bad form"] pal [nil launcher]]
      (let [tree (ui/build-ui-tree {:notifications notif :osd osd :error-msg err :launcher pal} [vw vh])
            notes (first (:children tree))
            pill (pill-of tree)
            top? (< (:top pill) (/ vh 2))]
        (testing (str vw " wide, banner " (boolean err) ", palette " (boolean pal))
          (if top?
            (do (is pal "only the palette sends the OSD to the top")
                (is (apart? (span notes) (span pill)) "at the top, beside the notifications")
                (when err (is (>= (:top pill) (+ 12 ui/banner-height)) "under the banner")))
            (do (is (<= (+ (:top pill) (:height pill)) vh) "on the screen")
                (when (and pal (>= vw 1280))
                  (is false "with the palette open on a wide output the OSD goes to the top")))))))))

(deftest top-overlays-clear-the-tab-bars-test
  (let [bar {:x 9 :y 9 :w 1582 :h 18 :members [1 2] :active 1}
        tree (ui/build-ui-tree {:tab-bars [bar] :windows {}
                                :notifications [{:id 1 :summary "Hi" :body "there" :urgency 1}]}
                               [1600 1000])
        notes (last (:children tree))]
    (is (>= (:top notes) (+ 9 18)) "the notifications start under the tab bar"))
  (let [tree (ui/build-ui-tree {:tab-bars [] :windows {}
                                :notifications [{:id 1 :summary "Hi" :body "there" :urgency 1}]}
                               [1600 1000])]
    (is (= 12 (:top (first (:children tree)))) "with no tab bar there, at the overlay edge")))

(deftest tokens-set-the-look-test
  (try
    (ui/set-tokens! {:color {:accent "#ff0000"} :radius {:lg 3}})
    (let [tree (ui/build-ui-tree {:osd {:label "Vol" :percent 5 :muted? false}} [1600 1000])
          pill (first (:children tree))]
      (is (= 3 (:radius pill)) "the card radius is the :lg token")
      (is (= "#ff0000" (:color (first (:children pill)))) "the label is the accent")
      (is (= "#cdd6f4" (:color (last (:children pill)))) "tokens left out keep their defaults"))
    (finally (ui/set-tokens! nil))))

(deftest hud-panel-test
  ;; T462: the HUD is one glass panel in the middle, its rows in fixed
  ;; columns (a missing meter or note keeps its slot) and coloured by tone.
  (let [hud {:title "System" :note "now"
             :sections [{:id :a :title "Power"
                         :rows [{:label "Draw" :value "12 W" :meter 0.4 :tone :warn :note "discharging"}
                                {:label "Cap" :value "off"}]}]
             :keys [["C" "Cap"] ["Esc" "Close"]]}
        tree (ui/build-ui-tree {:hud hud} [1600 1000])
        panel (first (:children tree))
        [_ section keys-row] (:children panel)
        [_ full bare] (:children section)
        widths #(mapv :width (:children %))
        tokens (ui/tokens)]
    (is (= 1 (count (:children tree))) "one panel")
    (is (= 800 (+ (:left panel) (/ (:width panel) 2))) "centred across")
    (is (< 0 (:top panel) 500) "in the upper middle")
    (is (:blur panel) "on glass")
    (is (= (widths full) (widths bare)) "a row without meter or note keeps their columns")
    (is (= (get-in tokens [:color :warn]) (:color (second (:children full)))) "a :warn value in the warn colour")
    (is (= (get-in tokens [:color :text]) (:color (second (:children bare)))) "no tone, the text colour")
    (is (= [60000 60001] (mapv :click-id (:children keys-row))) "each key chip clicks as its key"))
  (is (nil? (ui/build-ui-tree {:hud nil} [1600 1000])) "no HUD, no tree"))

(deftest token-hints-sit-on-their-cells-test
  ;; T272: tiny fingers label a token in place, in the terminal's size.
  (let [tree (ui/build-ui-tree
              {:tab-bars [] :windows {} :notifications [] :osd nil :launcher nil :leader-panel nil :error-msg nil
               :winhints {:style :token :typed ""
                          :targets [{:label "as" :x 56 :y 178 :w 120 :h 16 :cw 7.5}
                                    {:label "df" :x 86 :y 389 :w 52 :h 16 :cw 7.5}]}}
              [1600 1000])
        [wash chip] (:children tree)]
    (is (= 4 (count (:children tree))) "a wash and a chip per token")
    (is (= [56 178 120 16] ((juxt :left :top :width :height) wash)) "the wash covers the token")
    (is (= [56 178 15 16] ((juxt :left :top :width :height) chip)) "the chip covers as many cells as letters")
    (is (= [12.5] (map :font-size (:children chip))) "the label is in the terminal's size"))
  (testing "typed letters dim and hints that no longer match go"
    (let [tree (ui/build-ui-tree
                {:tab-bars [] :windows {} :notifications [] :osd nil :launcher nil :leader-panel nil :error-msg nil
                 :winhints {:style :token :typed "a"
                            :targets [{:label "as" :x 56 :y 178 :w 120 :h 16 :cw 7.5}
                                      {:label "df" :x 86 :y 389 :w 52 :h 16 :cw 7.5}]}}
                [1600 1000])]
      (is (= 2 (count (:children tree))))
      (is (= ["a" "s"] (map :text (:children (second (:children tree)))))))))

(deftest sqlite-fts5-clipboard-and-keylog-test
  (let [dir (fs/create-temp-dir {:prefix "segel-test-db-"})
        tmp-db (str dir "/clip.db")]
    (try
      (clip/init! tmp-db)
      (clip/record! "guix home reconfigure desktop/home.scm")
      (clip/record! "zig build -p build --release")
      (clip/record! "clojure snabb wayland compositor")
      (is (= 3 (count (clip/search ""))))
      (let [hits (clip/search "wayland")]
        (is (= 1 (count hits)))
        (is (= "clojure snabb wayland compositor" (:value (first hits)))))
      (clip/log-key! :action "SUPER+SPACE" "Command Palette")
      (let [rows (segel.core/db-query "SELECT kind, keys, effect FROM keylog")]
        (is (= [["action" "SUPER+SPACE" "Command Palette"]] rows)))
      (finally
        (fs/delete-tree dir)))))

(deftest hyprctl-compat-json-test
  (let [st (-> (fx/rules-state)
               (state/map-window {:id 5 :class "google-chrome" :title "GitHub"}))
        clients (json/parse-string (compat/hyprctl-json st [1600 1000 1.6] "clients") true)
        active (json/parse-string (compat/hyprctl-json st [1600 1000 1.6] "activewindow") true)]
    (is (= 1 (count clients)))
    (is (= "0x5" (:address (first clients))))
    (is (= "google-chrome" (:class active)))))

;; Found by the Bombadil harness (see docs/index.html, Testing).
(deftest bombadil-regressions-test
  (testing "A fullscreen window moved away no longer covers its old workspace"
    (let [st (-> (fx/rules-state)
                 (state/map-window {:id 1 :class "a"})
                 (state/map-window {:id 2 :class "b"})
                 (state/toggle-fullscreen 2)
                 (state/move-to-workspace 2 3))]
      (is (= #{1} (set (map :id (:windows (state/solve-active st))))))
      (is (nil? (get-in st [:ws-fullscreen 1])))))
  (testing "A layout tree naming a missing or nil window gives it no rect"
    (let [st (-> (fx/rules-state)
                 (state/map-window {:id 1 :class "a"})
                 (assoc-in [:ws-trees 1] [:vsplit {:ratio 0.3} [:win 1] [:win 999]]))
          st2 (assoc-in st [:ws-trees 1] [:hsplit {:ratio 0.7} [:win nil] [:dwindle [1]]])]
      (is (= [1] (map :id (:windows (state/solve-active st)))))
      (is (= [1] (map :id (:windows (state/solve-active st2)))))))
  (testing "A Kaj tab made to float shows once, floating"
    (let [st (-> (fx/rules-state)
                 (state/map-window {:id 1 :class "a"})
                 (state/map-window {:id 2 :class "b"})
                 (state/reconcile-kaj-tabs {:workspace 1 :tabs [1 2] :active 2 :tiled [] :focus 2})
                 (state/toggle-float 2))
          ids (map :id (:windows (state/solve-active st)))]
      (is (= ids (distinct ids)))
      (is (= 1 (count (filter #{2} ids)))))))

(deftest smoothness-regressions-test
  ;; Found by test/smooth_e2e.clj (day-in-the-life scenarios).
  (let [st (-> (fx/rules-state)
               (state/map-window {:id 1 :class "dev.engstrand.KajPane" :title "tab-1"})
               (state/map-window {:id 2 :class "google-chrome" :title "Inbox"}))]
    (testing "A client's fullscreen request sets the state it names; asking twice does not toggle"
      (let [on (-> st (state/set-fullscreen 1 true) (state/set-fullscreen 1 true))]
        (is (= 1 (get-in on [:ws-fullscreen 1])))
        (is (nil? (get-in (state/set-fullscreen on 1 false) [:ws-fullscreen 1])))
        (is (= 1 (get-in (state/set-fullscreen on 2 false) [:ws-fullscreen 1]))
            "another window leaving fullscreen does not end this one's")))
    (testing "A new window's initial size is the rect it maps at, so it opens without a resize"
      (let [r (state/predict-window st {:id 3 :class "dev.engstrand.KajPane" :title "tab-2"})
            mapped (state/map-window st {:id 3 :class "dev.engstrand.KajPane" :title "tab-2"})
            actual (some #(when (= 3 (:id %)) %) (:windows (state/solve-active mapped)))]
        (is (= (select-keys actual [:w :h]) (select-keys r [:w :h])))
        (is (pos? (:w r)))))
    (testing "A rule's workspace and float size carry into the prediction"
      (let [r (state/predict-window st {:id 4 :class "dev.engstrand.VarvPopup" :title "varv"})]
        (is (= [760 300] [(:w r) (:h r)]))
        (is (:floating r)))
      (let [r (state/predict-window st {:id 5 :class "jetbrains-idea" :title "IDE"})]
        (is (= [1582 982] [(:w r) (:h r)]) "alone on workspace 4")))
    (testing "Windows that do not show are sized for where they will show"
      (let [st2 (-> st
                    (state/map-window {:id 3 :class "dev.engstrand.KajPane" :title "tab-2"})
                    (state/move-to-workspace 2 2)
                    (state/reconcile-kaj-tabs {:workspace 1 :tabs [1 3] :active 1 :focus 1}))
            hidden (into {} (map (juxt :id identity)) (state/hidden-placements st2))
            shown (into {} (map (juxt :id identity)) (:windows (state/solve-active st2)))]
        (is (= #{2 3} (set (keys hidden))) "Chrome on workspace 2 and the inactive tab")
        (is (= [1582 982] [(:w (hidden 2)) (:h (hidden 2))]))
        (is (= [(:w (shown 1)) (:h (shown 1))] [(:w (hidden 3)) (:h (hidden 3))])
            "an inactive tab gets its group's size")))
    (testing "layout-key ignores titles (a busy terminal retitles itself constantly)"
      (is (= (state/layout-key st) (state/layout-key (state/update-title st 1 "build 42%"))))
      (is (not= (state/layout-key st) (state/layout-key (state/move-to-workspace st 2 3)))))
    (testing "Focusing a window under another's fullscreen ends that fullscreen (segel-netem)"
      (let [fs (state/set-fullscreen st 2 true)
            f1 (state/focus-window fs 1)
            f2 (state/focus-window fs 2)]
        (is (nil? (get-in f1 [:ws-fullscreen 1])))
        (is (some #(= 1 (:id %)) (:windows (state/solve-active f1))) "the focused window shows")
        (is (= 2 (get-in f2 [:ws-fullscreen 1])) "focusing the fullscreen window keeps it")))))

(deftest focus-and-stacking-regressions-test
  ;; Minimal cases test/layout_props.clj shrinks these bugs to.
  (let [st (-> (fx/rules-state)
               (state/map-window {:id 1 :class "com.mitchellh.ghostty"})
               (state/map-window {:id 2 :class "com.mitchellh.ghostty"}))
        shows? (fn [st id] (some #(= id (:id %)) (:windows (state/solve-active st))))]
    (testing "Closing a window returns the focus to the one focused before it"
      (let [st (-> st (state/focus-window 1) (state/map-window {:id 3 :class "foot"}) (state/unmap-window 3))]
        (is (= 1 (:focused st)))))
    (testing "A window opened over a fullscreen one shows, and has the focus"
      (let [st (-> st (state/set-fullscreen 1 true) (state/map-window {:id 3 :class "foot"}))]
        (is (= 3 (:focused st)))
        (is (shows? st 3))))
    (testing "A float opened over a fullscreen one shows above it with the focus, and the fullscreen stays (T588)"
      (let [fs (-> st
                   (state/set-rule {:name "pop" :class #"^pop$" :float true :w 760 :h 300 :center true})
                   (state/set-fullscreen 1 true))
            st (state/map-window fs {:id 3 :class "pop"})
            [under over] (:windows (state/solve-active st))]
        (is (= 1 (get-in st [:ws-fullscreen 1])))
        (is (= 3 (:focused st)))
        (is (= [1 true] [(:id under) (:fullscreen under)]) "the fullscreen window is below")
        (is (= [3 true] [(:id over) (:floating over)]) "the float is drawn on top")
        (is (= 1 (get-in (state/focus-window st 3) [:ws-fullscreen 1])) "focusing the shown float keeps it")
        (let [closed (state/unmap-window st 3)]
          (is (= 1 (get-in closed [:ws-fullscreen 1])) "closing the float leaves the fullscreen")
          (is (= 1 (:focused closed)) "and gives the focus back to it"))))
    (testing "A window that goes fullscreen takes the focus"
      (let [st (state/toggle-fullscreen st 1)]
        (is (= 1 (:focused st)))))
    (testing "A :fullscreen rule's window covers its workspace's output from its first frame"
      (let [st (state/set-rule st {:name "yt" :class #"^yt$" :workspace 5 :fullscreen true})
            st (state/map-window st {:id 7 :class "yt"})
            r (state/predict-window st {:id 8 :class "yt"})
            [shown] (:windows (state/solve-ws st 5))]
        (is (= 7 (get-in st [:ws-fullscreen 5])))
        (is (= {:id 7 :x 0 :y 0 :w 1600 :h 1000 :border-w 0 :fullscreen true}
               (select-keys shown [:id :x :y :w :h :border-w :fullscreen])))
        (is (not (:glass shown)) "no glass, gaps or border around it")
        (is (= [1600 1000 true] [(:w r) (:h r) (:fullscreen r)]) "its initial configure is fullscreen")
        (is (= 1 (:active-ws st)) "mapping it on another workspace does not switch to it")
        (is (= [1 2] (mapv :id (:windows (state/solve-active st)))) "the shown workspace keeps its tiling")))
    (testing "A :fullscreen rule does not make a floating window fullscreen"
      (let [st (-> st
                   (state/set-rule {:name "f" :class #"^f$" :float true :fullscreen true})
                   (state/map-window {:id 9 :class "f"}))]
        (is (nil? (get-in st [:ws-fullscreen 1])))))
    (testing "A window moved onto the shown workspace with nothing focused takes the focus"
      (let [st (-> (fx/rules-state)
                   (state/map-window {:id 6 :class "foot"})
                   (state/reconcile-kaj-tabs {:workspace 2 :tabs [6] :active 6 :focus 6 :ours? false})
                   (state/move-to-workspace 6 1))]
        (is (= 6 (:focused st)))))
    (testing "Focus never stays on an inactive tab or a hidden pane"
      (let [tabbed (state/reconcile-kaj-tabs st {:workspace 1 :tabs [1 2] :active 1 :focus 1 :ours? false})
            hidden (state/reconcile-kaj-tabs st {:workspace 1 :tiled [1] :hidden [2] :ours? false})]
        (is (= 1 (:focused tabbed)))
        (is (= 1 (:focused hidden)))
        (is (= 1 (:focused (state/focus-window hidden 2))) "a hidden pane does not take the focus")))
    (testing "A window named both a tab and tiled gets one place"
      (let [st (state/reconcile-kaj-tabs st {:workspace 1 :tabs [1] :tiled [1 2] :active 1 :focus 1})]
        (is (= [1 2] (sort (map :id (:windows (state/solve-active st))))))))
    (testing "Floating windows stack in open order, focused on top, whatever opens elsewhere"
      (let [st (reduce #(state/map-window %1 {:id %2 :class "dev.engstrand.VarvPopup"}) st (range 10 18))
            order #(mapv :id (filter :floating (:windows (state/solve-active %))))]
        (is (= (vec (range 10 18)) (order st)))
        (is (= (order st) (order (state/map-window st {:id 30 :class "jetbrains-idea"}))))
        (is (= 12 (peek (order (state/focus-window st 12)))))))))

(deftest osd-levels-test
  (testing "wpctl get-volume parses to a clamped percent and a mute flag"
    (is (= {:percent 55 :muted? false} (levels/parse-wpctl-volume "Volume: 0.55\n")))
    (is (= {:percent 40 :muted? true} (levels/parse-wpctl-volume "Volume: 0.40 [MUTED]\n")))
    (is (= {:percent 100 :muted? false} (levels/parse-wpctl-volume "Volume: 1.50\n")))
    (is (nil? (levels/parse-wpctl-volume "")))
    (is (nil? (levels/parse-wpctl-volume nil))))
  (testing "brightnessctl -m names the backlight's percent"
    (is (= 13 (levels/parse-brightnessctl "apple-panel-bl,backlight,56,13%,420\n")))
    (is (nil? (levels/parse-brightnessctl "kbd_backlight,leds,1,50%,2\n")))
    (is (nil? (levels/parse-brightnessctl nil))))
  (testing "the backlight's sysfs level, when brightnessctl reports none"
    (let [d (str (babashka.fs/create-temp-dir))]
      (babashka.fs/create-dirs (str d "/bl"))
      (spit (str d "/bl/brightness") "105\n")
      (spit (str d "/bl/max_brightness") "420\n")
      (is (= 25 (levels/backlight-percent d)))
      (is (nil? (levels/backlight-percent (str d "/missing"))))
      (babashka.fs/delete-tree d)))
  (testing "the label is an icon for the level: muted or 0, up to a third, two thirds, above"
    (is (= [:volume-muted :volume-muted :volume-low :volume-low :volume-medium :volume-medium :volume-high :volume-high :volume-high]
           (map (fn [[p m]] (levels/volume-icon p m))
                [[55 true] [0 false] [1 false] [33 false] [34 false] [66 false] [67 false] [100 false] [150 false]])))
    (is (= [:brightness-low :brightness-low :brightness-high :brightness-high] (map levels/brightness-icon [0 50 51 100]))))
  (testing "each icon is drawn, not text, its own picture, and the louder the more bars light"
    (let [icons [:volume-muted :volume-low :volume-medium :volume-high :brightness-low :brightness-high]
          drawn (map ui/osd-icon icons)
          lit (fn [icon] (count (filter #(= (get-in (ui/tokens) [:color :accent]) (:bg %))
                                        (:children (ui/osd-icon icon)))))]
      (is (every? #(and (= :box (:kind %)) (seq (:children %))) drawn))
      (is (= (count icons) (count (set drawn))))
      (is (zero? (lit :volume-muted)))
      (is (apply < (map lit [:volume-muted :volume-low :volume-medium :volume-high])))
      (is (< (lit :brightness-low) (lit :brightness-high)))
      (is (= {:kind :text :text "Vol"} (select-keys (ui/osd-icon "Vol") [:kind :text])))))
  (testing "the OSD pill shows the level, Off when muted, bar clamped"
    (let [texts #(vec (keep (fn [n] (when (= :text (:kind n)) (:text n)))
                            (tree-seq map? :children (ui/build-ui-tree {:osd %} [1600 1000]))))
          bar #(some (fn [n] (when (= :progress (:kind n)) (:value n)))
                     (tree-seq map? :children (ui/build-ui-tree {:osd %} [1600 1000])))]
      (is (= ["55%"] (texts {:label :volume-medium :percent 55 :muted? false})))
      (is (= ["Off"] (texts {:label :volume-muted :percent 55 :muted? true})))
      (is (= ["Vol" "55%"] (texts {:label "Vol" :percent 55 :muted? false})))
      (is (= 0.0 (bar {:label "Vol" :percent 55 :muted? true})))
      (is (= 1.0 (bar {:label "Vol" :percent 150 :muted? false}))))))

(deftest smart-gaps-direct-scanout-test
  (testing "smart-gaps removes gaps and corner radius only for a solo tiled window with no tab bar or floats"
    (let [solo (layout/solve-workspace [:win 1] [] nil [1600 1000] {:smart-gaps true})
          split (layout/solve-workspace [:dwindle [1 2]] [] nil [1600 1000] {:smart-gaps true})
          tabbed (layout/solve-workspace [:tabs {:id :kaj :active 1} [1]] [] nil [1600 1000] {:smart-gaps true})
          with-float (layout/solve-workspace [:win 1] [{:id 2 :w 400 :h 300}] nil [1600 1000] {:smart-gaps true})]
      (is (= [{:id 1 :x 0 :y 0 :w 1600 :h 1000 :radius 0 :border-w 0 :opacity 1.0 :floating false :fullscreen false}]
             (:windows solo)))
      (is (= 2 (count (:windows split))))
      (is (= 9 (:x (first (:windows split)))))
      (is (= 11 (:radius (first (:windows split)))))
      (is (= 1 (count (:tab-bars tabbed))))
      (is (= 9 (:x (first (:windows tabbed)))))
      (is (= 2 (count (:windows with-float))))
      (is (= 9 (:x (first (:windows with-float))))))))

(deftest notification-history-test
  (let [remember @(resolve 'segel.main/remember)
        forget @(resolve 'segel.main/forget)
        item (fn [id session at] {:id id :summary (str "n" id) :body "" :urgency 1 :at at :session session})
        h (reduce #(remember %1 %2 3) [] [(item 1 :a 10) (item 2 :a 20) (item 3 :a 30)])]
    (testing "newest first, at most the limit"
      (is (= [3 2 1] (map :id h)))
      (is (= [4 3 2] (map :id (remember h (item 4 :a 40) 3)))))
    (testing "a replacement in the same session moves up in place of the old"
      (is (= [[2 25] [3 30] [1 10]] (map (juxt :id :at) (remember h (item 2 :a 25) 3)))))
    (testing "the same id after a restart is a new item"
      (is (= [[2 :b] [3 :a] [2 :a]] (map (juxt :id :session) (remember h (item 2 :b 50) 3)))))
    (testing "forget drops the one shown at that time, or every one of the id"
      (let [h2 (remember h (item 2 :b 50) 4)]
        (is (= [[2 50] [3 30] [1 10]] (map (juxt :id :at) (forget h2 2 20))))
        (is (= [3 1] (map :id (forget h2 2 nil))))))))

(deftest glass-rules-test
  (testing "a catch-all :glass rule glasses every window but the Chrome opt-out after it, and never a fullscreen one"
    (let [st (-> (fx/rules-state)
                 (state/set-rule {:name "glass-all" :glass true})
                 (state/set-rule {:name "chrome-opaque" :class #"^google-chrome" :glass false})
                 (state/map-window {:id 1 :class "com.mitchellh.ghostty" :title "kaj"})
                 (state/map-window {:id 2 :class "google-chrome" :title "Chrome"}))
          glass-of (fn [st] (into {} (map (juxt :id :glass)) (:windows (state/solve-active st))))]
      (is (= {1 true 2 nil} (glass-of st)))
      (is (= {1 nil} (glass-of (assoc-in st [:ws-fullscreen 1] 1)))))))

(deftest restore-after-restart-test
  (let [before (-> (state/initial-state)
                   (state/map-window {:id 1 :class "google-chrome" :title "Mail"})
                   (state/map-window {:id 2 :class "google-chrome" :title "Docs"})
                   (state/map-window {:id 3 :class "ghostty" :title "sh"})
                   (state/move-to-workspace 2 4)
                   (state/move-to-workspace 3 6)
                   (state/switch-workspace 4))
        snap (state/snapshot before)
        ws-of (fn [st] (into {} (map (fn [[id w]] [id (:ws w)])) (:windows st)))]
    (testing "a snapshot names each window's class, title, workspace and the active workspace"
      (is (= 4 (:active-ws snap)))
      (is (= #{["google-chrome" "Mail" 1] ["google-chrome" "Docs" 4] ["ghostty" "sh" 6]}
             (set (map (juxt :class :title :ws) (:windows snap))))))
    (testing "windows mapping again go back by class and title, whatever order they come in"
      (let [st (-> (state/initial-state)
                   (assoc :restore (:windows snap))
                   (state/map-window {:id 10 :class "ghostty" :title "sh"})
                   (state/map-window {:id 11 :class "google-chrome" :title "Docs"})
                   (state/map-window {:id 12 :class "google-chrome" :title "Mail"}))]
        (is (= {10 6 11 4 12 1} (ws-of st)))
        (is (empty? (:restore st)))))
    (testing "a title that changed still finds its class's slot; a class with none left opens as usual"
      (let [st (-> (state/initial-state)
                   (assoc :restore (:windows snap))
                   (state/map-window {:id 10 :class "google-chrome" :title "New Tab"})
                   (state/map-window {:id 11 :class "google-chrome" :title "New Tab"})
                   (state/map-window {:id 12 :class "google-chrome" :title "New Tab"})
                   (state/map-window {:id 13 :class "foot" :title "x"}))]
        (is (= {10 1 11 4 12 1 13 1} (ws-of st)))
        (is (= ["ghostty"] (map :class (:restore st))))))
    (testing "a restored slot wins over a rule's workspace"
      (let [st (-> (state/initial-state)
                   (state/set-rule {:name "g" :class #"ghostty" :workspace 2})
                   (assoc :restore (:windows snap))
                   (state/map-window {:id 10 :class "ghostty" :title "sh"})
                   (state/map-window {:id 11 :class "ghostty" :title "sh"}))]
        (is (= {10 6 11 2} (ws-of st)))))))

(deftest pre-map-toplevel-tag-and-await-place-test
  (testing "update-tag before map-window persists via :pending-tags and triggers :tag await-place rule"
    (let [st (-> (fx/rules-state)
                 (state/set-rule {:name "kaj-await-tag"
                                  :class #"^dev\.engstrand\.KajPane$"
                                  :tag #"^kaj-slot "
                                  :await-place true})
                 (state/update-tag 42 "kaj-slot s-7")
                 (state/map-window {:id 42 :class "dev.engstrand.KajPane" :title "zsh"}))]
      (is (= "kaj-slot s-7" (get-in st [:windows 42 :tag])))
      (is (nil? (get-in st [:pending-tags 42])))
      (is (contains? (:awaiting st) 42))
      (is (empty? (:windows (state/solve-active st))))
      ;; Reconciling places the window and clears :awaiting.
      (let [st2 (state/reconcile-kaj-tabs st {:workspace 1 :tabs [42] :active 42 :tiled [] :hidden [] :focus 42 :ours? true})]
        (is (not (contains? (:awaiting st2) 42)))
        (is (= [42] (mapv :id (:windows (state/solve-active st2)))))))))

(deftest pure-sibling-pbts-test
  (let [seed (parse-long (or (System/getenv "PROPS_SEED") "420"))]
    (testing "keys/parse-chord accept and reject properties"
      (let [mod-names (vec (clojure.core/keys keys/mod-bits))
            key-names (vec (clojure.core/keys keys/keycodes))
            p-accept (prop/for-all [ms (gen/vector (gen/elements mod-names) 0 4)
                                    k (gen/elements key-names)
                                    lower? gen/boolean]
                       (let [s (str/join "+" (conj ms k))
                             s (if lower? (str/lower-case s) s)
                             want-mods (reduce bit-or 0 (map keys/mod-bits ms))
                             want-code (keys/keycodes k)]
                         (= {:mods want-mods :keycode want-code} (keys/parse-chord s))))
            p-reject (prop/for-all [bad (gen/one-of
                                         [(gen/fmap (fn [[a b]] (str a "+" b))
                                                    (gen/tuple (gen/elements key-names) (gen/elements key-names)))
                                          (gen/fmap (fn [k] (str "+" k "+")) (gen/elements key-names))
                                          (gen/fmap (fn [k] (str "SUPER++" k)) (gen/elements key-names))
                                          (gen/elements ["" " " "+" "SUPER" "CTRL+SHIFT" "SUPER+NO_SUCH_KEY" "A+" "+A"])])]
                       (try
                         (keys/parse-chord bad)
                         false
                         (catch Exception _ true)))]
        (is (:pass? (tc/quick-check 200 p-accept :seed seed)))
        (is (:pass? (tc/quick-check 200 p-reject :seed (+ seed 1))))))

    (testing "ui/hex-alpha produces valid 9-char #RRGGBBAA on both #RRGGBB and #RRGGBBAA inputs"
      (let [gen-hex-byte (gen/fmap #(format "%02x" %) (gen/choose 0 255))
            gen-rgb (gen/fmap #(apply str %) (gen/vector gen-hex-byte 3))
            p-hex (prop/for-all [rgb gen-rgb
                                 existing-a (gen/one-of [(gen/return "") gen-hex-byte])
                                 hash? gen/boolean
                                 a (gen/elements [-0.5 0.0 0.25 0.5 0.85 1.0 1.5])]
                    (let [in (str (when hash? "#") rgb existing-a)
                          out (ui/hex-alpha in a)
                          want-a (format "%02x" (max 0 (min 255 (long (Math/round (* 255.0 (double a)))))))]
                      (and (= 9 (count out))
                           (boolean (re-matches #"#[0-9a-fA-F]{8}" out))
                           (= (str "#" rgb want-a) out))))]
        (is (:pass? (tc/quick-check 200 p-hex :seed (+ seed 2))))))

    (testing "levels/parse-wpctl-volume never throws on hostile strings and parses valid volumes"
      (let [p-fuzz (prop/for-all [s (gen/one-of
                                     [(gen/elements ["Volume: ..." "Volume: ." "Volume: 1.2.3"
                                                     "Volume: .. [MUTED]" "Volume: 0.0.0" "" nil])
                                      (gen/fmap #(str "Volume: " %) gen/string-ascii)
                                      gen/string-ascii])]
                     (let [r (levels/parse-wpctl-volume s)]
                       (or (nil? r)
                           (and (<= 0 (:percent r) 100) (boolean? (:muted? r))))))
            p-valid (prop/for-all [v (gen/choose 0 200)
                                   muted? gen/boolean]
                      (let [s (format "Volume: %.2f%s\n" (/ (double v) 100.0) (if muted? " [MUTED]" ""))
                            r (levels/parse-wpctl-volume s)]
                        (= {:percent (min 100 v) :muted? muted?} r)))]
        (is (:pass? (tc/quick-check 200 p-fuzz :seed (+ seed 3))))
        (is (:pass? (tc/quick-check 200 p-valid :seed (+ seed 4))))))

    (testing "segel.main/notify! auto-generated IDs stay within click-id band 20000..29999"
      (require 'segel.main)
      (let [notify-fn @(resolve 'segel.main/notify!)
            sync-var (resolve 'segel.main/sync-scene!)
            save-var (resolve 'segel.main/save-history!)]
        (with-redefs-fn {sync-var (constantly nil)
                         save-var identity}
          (fn []
            (let [ids (repeatedly 60 #(notify-fn "test" "body"))]
              (is (every? #(and (integer? %) (<= 1 % 9999) (< (+ 20000 %) 30000)) ids)
                  (str "click-id collision: " (take 5 ids))))))))))

(let [{:keys [fail error]} (run-tests)]
  (when (pos? (+ fail error))
    (System/exit 1)))
