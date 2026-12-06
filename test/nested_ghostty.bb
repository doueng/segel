;; Real-client check: run a segel build nested inside a throwaway test display,
;; open N real Ghostty windows and report each one's map-to-tiled latency, the
;; scene (tile vs the window geometry Ghostty drew) and a screenshot. Never
;; touches the live session: run it only inside test-display, with a private bus:
;;
;;   test-display --size 1600x1000 -- dbus-run-session -- bb test/nested_ghostty.bb build/segel after 3
;;
;; Output: one EDN map on stdout; /tmp/segel-nested-TAG/screen.png.

(require '[babashka.process :as p] '[clojure.string :as str] '[babashka.fs :as fs])
(def bin (first *command-line-args*)) (def tag (second *command-line-args*)) (def n (parse-long (nth *command-line-args* 2 "3")))
(def dir (str "/tmp/segel-nested-" tag))
(fs/delete-tree dir) (fs/create-dirs (str dir "/cfg"))
(def sock (str dir "/segel.sock"))
(def base (-> (into {} (System/getenv)) (dissoc "SEGEL_SOCKET")
              (assoc "XDG_CONFIG_HOME" (str dir "/cfg") "XDG_STATE_HOME" (str dir "/state")
                     "KEYWAY_SOCKET" (str dir "/keyway.sock") "SEGEL_LISTEN_SOCKET" sock)))
(def segel (p/process [bin "--nested"] {:env base :out (str dir "/segel.out") :err (str dir "/segel.err")}))
(defn ready [] (some->> (slurp (str dir "/segel.err")) (re-find #"WAYLAND_DISPLAY=(\S+)") second))
(loop [i 0] (when (and (< i 100) (not (ready))) (Thread/sleep 100) (recur (inc i))))
(def wd (ready))
(println tag "nested segel on" wd)
(defn ctl [form] (str/trim (:out (p/shell {:env (assoc base "SEGEL_SOCKET" sock) :out :string :err :string :continue true} bin "ctl" (pr-str form)))))
(def apps (atom []))
(def results
  (vec (for [i (range n)]
         (let [before (set (map :id (read-string (ctl '(segel.core/windows-raw)))))
               app (p/process ["ghostty" "--gtk-single-instance=false" (str "--title=verify-" i)]
                              {:env (assoc base "WAYLAND_DISPLAY" wd "XDG_CONFIG_HOME" (str dir "/cfg")) :out :discard :err :discard})
               _ (swap! apps conj app)
               w (loop [k 0]
                   (let [ws (read-string (ctl '(segel.core/windows-raw)))
                         w (some #(when (and (not (before (:id %))) (pos? (:shown-us %))) %) ws)]
                     (if (or w (> k 150)) w (do (Thread/sleep 50) (recur (inc k))))))]
           (Thread/sleep 1500)
           {:i i :map-to-tiled-ms (when w (/ (- (:shown-us w) (:mapped-us w)) 1000.0))}))))
(def perf (read-string (ctl '(segel.core/perf))))
(def scene (read-string (ctl '(segel.core/scene-windows))))
(p/shell {:continue true} "grim" (str dir "/screen.png"))
(prn {:tag tag :opens results :barrier-timeouts (:barrier-timeout perf) :opened-now (:opened-now perf)
      :mismatch-frames (:mismatch-frames perf) :gap-frames (:gap-frames perf)
      :scene (mapv #(select-keys % [:id :x :y :w :h :drawn-w :drawn-h]) scene)})
(doseq [a @apps] (p/destroy-tree a))
(p/destroy-tree segel)
