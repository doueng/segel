(ns segel.facts-test
  (:require [clojure.test :refer [deftest is testing]]
            [segel.state :as state]
            [segel.facts :as sfacts]))

(deftest checkpoint-and-declarative-scrub-diff-roundtrip
  (testing "checkpoint captures stable slot keys and apply-checkpoint-diff moves live windows without restarts"
    (let [st0 (-> (state/initial-state)
                  (state/map-window {:id 10 :class "kaj" :title "skal" :tag "pane-1" :at 1})
                  (state/map-window {:id 20 :class "google-chrome" :title "Docs" :tag "" :at 2})
                  (state/move-to-workspace 20 2)
                  (assoc :active-ws 2 :focus 20))
          ckpt (sfacts/checkpoint-of st0)]
      (is (= 2 (:active-ws ckpt)))
      (is (= 2 (count (:windows ckpt))))
      (is (= "slot:pane-1" (:slot (first (:windows ckpt)))))

      ;; Mutate live state: move both windows to ws 3 and switch active-ws to 3.
      (let [st1 (-> st0
                    (state/move-to-workspace 10 3)
                    (state/move-to-workspace 20 3)
                    (assoc :active-ws 3))
            ;; Scrub back to historical checkpoint via pure declarative diff!
            st2 (sfacts/apply-checkpoint-diff st1 ckpt)]
        (is (= 2 (:active-ws st2)))
        (is (= 1 (get-in st2 [:windows 10 :ws])))
        (is (= 2 (get-in st2 [:windows 20 :ws])))))))
