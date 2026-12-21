;; Layer-shell surfaces (T353): slurp's region picker over headless segel.
;;
;; Runs inside `segel --headless-eval` (test/layer_e2e.bb drives it and judges
;; the result). slurp maps a full-screen overlay layer surface; segel must
;; configure it, draw it over the screen, and give it the pointer, so a drag
;; on the cursor's signals selects a region and slurp prints it. Writes
;; LAYER_OUT/facts.edn and two screenshots, before and during.
(ns layer-e2e
  (:require [babashka.fs :as fs]
            [babashka.process :as p]
            [segel.core :as core]
            [segel.default :as defaults]
            [segel.main :as vm]))

(def out-dir (or (System/getenv "LAYER_OUT") "/tmp/segel-layer"))
(def slurp-bin (or (System/getenv "SLURP") "slurp"))
(fs/create-dirs out-dir)

(alter-var-root #'defaults/spawn! (constantly (fn [& _] nil)))

(defn pump! [ms]
  (let [deadline (+ (System/currentTimeMillis) ms)]
    (loop []
      (doseq [ev (core/step! 2)] (vm/handle-event! ev))
      (when (< (System/currentTimeMillis) deadline) (recur)))))

(defn shot! [what]
  (let [path (str out-dir "/" what ".ppm")]
    (core/screenshot! path)
    (core/render-now!)
    (pump! 150)
    path))

(pump! 200)
(def before (shot! "before"))
;; slurp reads boxes from stdin first: give it none.
(def proc (p/process [slurp-bin] {:in "" :out :string :err :string
                                  :extra-env {"WAYLAND_DISPLAY" (core/socket-name)}}))
(pump! 800)
(def during (shot! "during"))
(core/inject-pointer! 100.0 100.0)
(pump! 50)
(core/inject-button! 272 true)
(pump! 40)
(doseq [i (range 1 11)]
  (core/inject-pointer! (+ 100.0 (* i 20.0)) (+ 100.0 (* i 11.0)))
  (pump! 30))
(core/inject-button! 272 false)
(let [deadline (+ (System/currentTimeMillis) 5000)]
  (while (and (p/alive? proc) (< (System/currentTimeMillis) deadline)) (pump! 50)))
(when (p/alive? proc) (p/destroy proc))
(def r (deref proc 2000 nil))
(pump! 300)
(def after (shot! "after"))
;; slurp asks for the keyboard exclusively: Escape, sent with no click, must
;; reach it and cancel the selection.
(def esc-proc (p/process [slurp-bin] {:in "" :out :string :err :string
                                      :extra-env {"WAYLAND_DISPLAY" (core/socket-name)}}))
(pump! 800)
(core/inject-key! 0 1 true)
(pump! 40)
(core/inject-key! 0 1 false)
(let [deadline (+ (System/currentTimeMillis) 3000)]
  (while (and (p/alive? esc-proc) (< (System/currentTimeMillis) deadline)) (pump! 50)))
(def esc-alive (p/alive? esc-proc))
(when esc-alive (p/destroy esc-proc))
(def esc (deref esc-proc 2000 nil))
(pump! 200)
;; A picker after others exit takes their client slot and wl_surface id:
;; it must still get wl_pointer.enter before motion, or slurp crashes on
;; the output it records on enter.
(def again-proc (p/process [slurp-bin] {:in "" :out :string :err :string
                                        :extra-env {"WAYLAND_DISPLAY" (core/socket-name)}}))
(pump! 800)
(core/inject-pointer! 400.0 300.0)
(pump! 50)
(core/inject-button! 272 true)
(pump! 40)
(doseq [i (range 1 6)]
  (core/inject-pointer! (+ 400.0 (* i 20.0)) (+ 300.0 (* i 10.0)))
  (pump! 30))
(core/inject-button! 272 false)
(let [deadline (+ (System/currentTimeMillis) 5000)]
  (while (and (p/alive? again-proc) (< (System/currentTimeMillis) deadline)) (pump! 50)))
(when (p/alive? again-proc) (p/destroy again-proc))
(def again (deref again-proc 2000 nil))
(pump! 200)
(spit (str out-dir "/facts.edn")
      (pr-str {:before before :during during :after after :exit (:exit r) :out (:out r) :err (:err r)
               :esc-alive esc-alive :esc-exit (:exit esc) :esc-err (:err esc)
               :again-exit (:exit again) :again-out (:out again)
               :output (core/output-size)}))
