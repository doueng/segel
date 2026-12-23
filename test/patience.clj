;; How long a test waits for something segel, a client or a helper must do.
;; A wait checks (pred) before stepping and returns as soon as it holds; on
;; timeout it throws instead of returning nil so callers can never mask hangs.
;; Override the 10 s default via SEGEL_PATIENCE_MS. check.sh's gate 0 keeps
;; ad-hoc deadlines out of other test files.
(ns segel.patience)

(def hang-ms
  (or (some-> (System/getenv "SEGEL_PATIENCE_MS") parse-long)
      10000))

(defn deadline
  "When a wait gives up, on System/currentTimeMillis, for a script's own loop."
  []
  (+ (System/currentTimeMillis) hang-ms))

(defn until
  "Check (pred) before stepping, then call step! (pump segel) until (pred) is
  truthy and return what it gave. Throws ex-info once hang-ms passes."
  [step! pred]
  (let [end (+ (System/nanoTime) (* (long hang-ms) 1000000))]
    (loop []
      (if-let [v (pred)]
        v
        (if (< (System/nanoTime) end)
          (do (step!) (recur))
          (throw (ex-info (str "patience/until timed out after " hang-ms " ms")
                          {:hang-ms hang-ms})))))))

(defn for-ms
  "Call step! until ms have passed, for what must stay as it is meanwhile."
  [step! ms]
  (let [end (+ (System/nanoTime) (long (* ms 1000000)))]
    (loop [] (step!) (when (< (System/nanoTime) end) (recur)))))
