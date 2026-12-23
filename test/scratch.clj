;; Where a test leaves its screenshots and logs. Two checks run at once here
;; (other checkouts, other agents), and with a fixed /tmp path one reads or
;; deletes the other's files. check.sh's gate 0 keeps such paths out.
(ns segel.scratch
  (:require [babashka.fs :as fs]))

(defn dir
  "The directory the environment variable names, made if missing, else a fresh one."
  [env-var]
  (if-let [d (System/getenv env-var)]
    (do (fs/create-dirs d) d)
    (let [d (str (fs/create-temp-dir {:prefix "segel-test-"}))]
      (println "files in" d)
      d)))
