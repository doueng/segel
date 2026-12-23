;; Animations drawn on a clock the test moves (core/advance-clock!). By the
;; machine's clock a loaded machine draws a 150 ms glide in two frames, and a
;; test that looks for the sizes in between fails with no bug present. Here a
;; frame is a refresh apart however long it took to draw, and what waits for a
;; client (a layout barrier) waits until the client answers.
(ns segel.held-clock
  (:require [segel.core :as core]
            [segel.patience :as patience]))

(def refresh-ms 8)

(defn hold! [] (core/advance-clock! 0))

(defn tick!
  "One refresh later: move the clock, then step! (pump segel once)."
  [step!]
  (core/advance-clock! refresh-ms)
  (step!))

(defn for-ms
  "Tick until ms have passed on the held clock."
  [step! ms]
  (dotimes [_ (quot ms refresh-ms)] (tick! step!)))

(defn flipped
  "step! with the clock still until the layout on its way shows; nil if it never does."
  [step!]
  (patience/until step! #(not (:layout-pending (core/perf)))))

(defn shot!
  "Screenshot the frame at this moment of the clock to path f; nil if none came."
  [step! f]
  (java.nio.file.Files/deleteIfExists (.toPath (java.io.File. (str f))))
  (core/screenshot! f)
  (patience/until step! #(.exists (java.io.File. (str f)))))
