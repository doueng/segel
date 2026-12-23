;; How long a test waits for something segel, a client or a helper must do: as
;; long as it takes. A deadline of a second or two passes on a quiet machine and
;; fails on a loaded one with no bug present, so no test picks its own. A wait
;; returns as soon as its condition holds, and hang-ms only ends the ones that
;; never will. check.sh's gate 0 keeps deadlines out of the other test files.
(ns segel.patience)

(def hang-ms 60000)

(defn deadline
  "When a wait gives up, on System/currentTimeMillis, for a script's own loop."
  []
  (+ (System/currentTimeMillis) hang-ms))

(defn until
  "Call step! (pump segel) until (pred) is truthy, and return what it gave, or
  nil once hang-ms passed. Giving up is printed, as a caller may ignore it."
  [step! pred]
  (let [end (+ (System/nanoTime) (* hang-ms 1000000))]
    (loop []
      (step!)
      (or (pred)
          (if (< (System/nanoTime) end)
            (recur)
            (println "  gave up waiting after" hang-ms "ms"))))))

(defn for-ms
  "Call step! until ms have passed, for what must stay as it is meanwhile."
  [step! ms]
  (let [end (+ (System/nanoTime) (long (* ms 1000000)))]
    (loop [] (step!) (when (< (System/nanoTime) end) (recur)))))
