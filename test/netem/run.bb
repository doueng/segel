#!/usr/bin/env bb
;; segel under netem, driven by Hegel properties. See README.md.
;;   bb run.bb [--cases N] [-k EXPR] [--backend shaper|kernel|auto] [--out DIR]
;;   bb run.bb repro CASE.json [--times N] [--keep]
;;   bb run.bb self-test        every property, 2 cases each, and every repro in repros/
;; Everything runs in a fresh user and network namespace (unshare -rn), with a
;; headless segel in a scratch directory; nothing reaches the session.
;; segel is the repo's build/segel (built with ../../check.sh build when
;; missing) unless SEGEL_BIN names another one.
(require '[babashka.fs :as fs]
         '[babashka.process :as p]
         '[clojure.string :as str])

(def here (str (fs/parent (fs/absolutize *file*))))
(def repo (str (fs/parent (fs/parent here))))
(def cache (str (fs/path (or (System/getenv "XDG_CACHE_HOME") (fs/expand-home "~/.cache")) "segel-netem")))
(def venv (str cache "/venv"))
(def py (str venv "/bin/python"))

(defn ensure-venv! []
  (when-not (fs/exists? py)
    (fs/create-dirs (fs/parent venv))
    (p/shell "uv" "venv" "-q" "--python" (str (fs/which "python3")) venv)
    (p/shell {:extra-env {"VIRTUAL_ENV" venv}} "uv" "pip" "install" "-q" "hegeltest" "pytest")))

(defn segel-bin []
  (if-let [b (System/getenv "SEGEL_BIN")]
    (str (fs/absolutize b))
      (let [bin (str repo "/build/segel")]
        (when-not (fs/executable? bin)
          (binding [*out* *err*] (println "segel-netem: building" bin))
          (p/shell {:dir repo} "./check.sh" "build"))
        bin)))

(defn kernel-netem? []
  (zero? (:exit (p/sh "unshare" "-rn" "sh" "-c"
                      "ip link set lo up && tc qdisc add dev lo root netem delay 1ms"))))

(defn opt [args k default]
  (or (second (drop-while #(not= k %) args)) default))

(defn in-netns! [env & cmd]
  (let [r @(p/process (into ["unshare" "-rn" "env"
                              (str "PYTHONPATH=" here) (str "PYTHON=" py)]
                            (concat (map (fn [[k v]] (str k "=" v)) env) cmd))
                      {:dir here :inherit true})]
    (System/exit (:exit r))))

(let [args *command-line-args*
      backend (let [b (opt args "--backend" "auto")]
                (if (= b "auto") (if (kernel-netem?) "kernel" "shaper") b))
      env {"SEGEL_BIN" (segel-bin)
           "SEGEL_NETEM_BACKEND" backend
           "SEGEL_NETEM_OUT" (opt args "--out" "/tmp/segel-netem-out")
           "SEGEL_NETEM_CASES" (opt args "--cases" "30")
           "PYTHONDONTWRITEBYTECODE" "1"
           ;; Hegel keeps failing examples for replay; keep them out of the repo.
           "HEGEL_DATABASE" (str cache "/hegel-db")}]
  (ensure-venv!)
  (binding [*out* *err*] (println "segel-netem: backend" backend))
  (case (first args)
    "repro" (apply in-netns! env py "-m" "segel_netem.repro" (rest args))
    "self-test" (in-netns! (assoc env "SEGEL_NETEM_CASES" (opt args "--cases" "2") "HEGEL_DATABASE" "disabled")
                           py "-m" "pytest" "-q" "-p" "no:cacheprovider" "test_segel_netem.py")
    (apply in-netns! env py "-m" "pytest" "-q" "-p" "no:cacheprovider" "test_segel_netem.py"
           (if-let [k (opt args "-k" nil)] ["-k" k] []))))
