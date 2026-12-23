(ns segel.test-fixtures
  "Config the tests share: the window rules and the leader menu a user's
  init.clj might add, which segel's defaults no longer carry."
  (:require [segel.keys :as keys]
            [segel.state :as state]))

(def example-rules
  [{:name "ide-workspace" :class #"^jetbrains-idea$" :workspace 4}
   {:name "popup" :class #"^dev\.engstrand\.VarvPopup$"
    :float true :w 760 :h 300 :center true
    :border-w 1 :border-color "#4c4f69"}])

(defn rules-state
  "segel.state/initial-state with example-rules added."
  ([] (rules-state [1600 1000]))
  ([size] (reduce state/set-rule (state/initial-state size) example-rules)))

(def term-leader
  {:title "Kaj"
   :keys [["SPC" {:label "Palette" :fn (constantly nil)}]
          ["w" {:title "Window"
                :keys [["h" {:label "Focus left" :fn (constantly nil)}]
                       ["l" {:label "Focus right" :fn (constantly nil)}]]}]
          ["t" {:title "Tab"
                :keys [["n" {:label "New tab" :fn (constantly nil)}]]}]]})

(defn install-term-leader!
  "Alt+Space in a dev.engstrand.KajPane window opens term-leader, as a user's
  init.clj sets it up. Takes segel.main's keyreg atom."
  [keyreg]
  (swap! keyreg #(-> %
                     (keys/register-leader-tree :local-kaj term-leader)
                     (keys/register-app-route {:class "dev.engstrand.KajPane" :chord "ALT+SPACE" :leader :local-kaj})))
  (keys/sync-to-zig! @keyreg))
