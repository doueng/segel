;; Keypress-to-echo inside segel: a key injected at segel's input router
;; (as libinput's would arrive), through segel.greeter and the UI commit, to
;; the next frame drawn. Prints EDN {:samples-us [...] :render-p50-us n}.
;;
;;   GREETER_CONFIG=greeter.edn segel --headless-eval '(load-file "test/greeter_latency.clj")'
(ns greeter-latency
  (:require [segel.core :as core]
            [segel.greeter :as g]))

(g/init! (g/load-config (System/getenv "GREETER_CONFIG")))

(defn- pump-until [pred]
  (loop [i 0]
    (doseq [ev (core/step! 1)] (g/handle-event! ev))
    (when (and (not (pred)) (< i 500)) (recur (inc i)))))

;; Let the first frames (wallpaper upload) pass.
(let [f0 (:frames (core/perf))] (pump-until #(> (:frames (core/perf)) (+ f0 3))))

(def samples
  (vec (for [i (range 60)]
         (let [f0 (:frames (core/perf))
               t0 (core/clock-us)
               code (if (even? i) 30 48)]           ; a, b
           (core/inject-key! 0 code true)
           (core/inject-key! 0 code false)
           (pump-until #(> (:frames (core/perf)) f0))
           (- (core/clock-us) t0)))))

(prn {:samples-us (vec (sort samples)) :render-p50-us (:p50-us (core/perf))})
