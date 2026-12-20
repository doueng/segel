#!/usr/bin/env snabb
;; The HUD (T462): a glass panel whose rows a feed pushes while it shows.
;; Boots headless segel (2560x1600 @ 1.6) on its defaults and drives
;; segel.main as the config and the feed would: open-hud! draws at once and
;; starts the feed with --gen N; hud-update! shows data for the open
;; generation and answers false to an older one and after a close, which is
;; the feed's cue to exit; Esc, the HUD's own chord and another overlay close
;; it; any other key goes to :on-key; reopening draws the last data before the
;; feed's first push. Saves the frame as $HUD_OUT/hud.ppm when HUD_OUT is set.
;;
;; Usage: SEGEL_BIN=build/segel bb test/hud_e2e.bb
(require '[babashka.fs :as fs]
         '[babashka.process :as p]
         '[clojure.edn :as edn]
         '[clojure.string :as str])

(def segel-bin (str (fs/absolutize (or (System/getenv "SEGEL_BIN") "build/segel"))))
(def dir (str (fs/create-temp-dir {:prefix "segel-hud-"})))
(def out-dir (or (System/getenv "HUD_OUT") dir))
(fs/create-dirs out-dir)
(def shot (str out-dir "/hud.ppm"))
(def fed (str dir "/fed"))
(def result (str dir "/result.edn"))

(def data
  {:title "System" :note "obs 12 s ago"
   :sections [{:id :power :title "Power"
               :rows [{:label "Draw" :value "11.9 W" :meter 0.4 :tone :warn :note "discharging"}
                      {:label "Battery" :value "52 %" :meter 0.52 :tone :ok}]}
              {:id :disk :title "Disk"
               :rows [{:label "/" :value "4 GiB free" :meter 0.97 :tone :danger :note "of 108 GiB"}]}]
   :keys [["C" "Cap at 80 %"] ["Esc" "Close"]]})

;; Overlay keys as the router sends them: keycode, then mods << 1 | pressed.
(def esc [1 1])
(def super-d [32 (bit-or (bit-shift-left 8 1) 1)])
(def key-c [46 1])

(defn segel-expr []
  (str
   "(let [m 'segel.main
          f (fn [s] @(ns-resolve 'segel.main s))
          ui (fn [] @@(ns-resolve 'segel.main 'ui-state))
          key! (fn [[a b]] ((f 'handle-event!) {:kind :overlay-key :a a :b b}))
          keys-seen (atom [])
          opts {:title \"System\" :chord \"SUPER+D\"
                :feed [\"sh\" \"-c\" \"echo \\\"$@\\\" >> " fed "\" \"feed\"]
                :on-key #(swap! keys-seen conj %)}
          r (atom {})]
      (swap! @(ns-resolve 'segel.main 'wm) assoc :output [1600 1000])
      (segel.core/set-visuals! {:blur true :glass true})
      (let [g ((f 'open-hud!) opts)]
        (swap! r assoc :first-open (:hud (ui)) :gen g)
        (swap! r assoc :update ((f 'hud-update!) g " (pr-str data) "))
        (swap! r assoc :shown (:hud (ui)))
        (swap! r assoc :merge ((f 'hud-update!) g {:sections [{:id :power :title \"Power\" :rows [{:label \"Draw\" :value \"3.0 W\"}]}]}))
        (swap! r assoc :merged (mapv (juxt :id (comp :value first :rows)) (:sections (:hud (ui)))))
        (swap! r assoc :stale-gen ((f 'hud-update!) (dec g) {:title \"old\"}))
        (segel.core/commit-ui! (segel.ui/build-ui-tree {:hud (:hud (ui))} [1600 1000]))
        (segel.core/screenshot! " (pr-str shot) ")
        (segel.core/render-now!)
        (key! " (pr-str key-c) ")
        (swap! r assoc :c-open ((f 'hud-open?)) :keys @keys-seen)
        (key! " (pr-str esc) ")
        (swap! r assoc :esc-open ((f 'hud-open?)) :esc-hud (:hud (ui)) :after-esc ((f 'hud-update!) g {:title \"late\"})))
      (let [g2 ((f 'open-hud!) opts)]
        (swap! r assoc :reopen (mapv :id (:sections (:hud (ui)))) :gen2 g2)
        (key! " (pr-str super-d) ")
        (swap! r assoc :chord-open ((f 'hud-open?))))
      (let [g3 ((f 'open-hud!) opts)]
        ((f 'open-palette!))
        (swap! r assoc :palette-open ((f 'hud-open?)) :after-palette ((f 'hud-update!) g3 {:title \"x\"}) :gen3 g3))
      ((f 'close-overlays!))
      (Thread/sleep 300)
      (spit " (pr-str result) " (pr-str @r))
      :done)"))

(def failures (atom []))
(defn gate! [ok? what]
  (println (if ok? "  ok  " "  FAIL") what)
  (when-not ok? (swap! failures conj what)))

(def env
  (-> (into {} (System/getenv))
      (merge {"XDG_CONFIG_HOME" (str dir "/config") "XDG_STATE_HOME" (str dir "/state")
              "HOME" (str dir "/home")
              "DBUS_SESSION_BUS_ADDRESS" (str "unix:path=" dir "/no-bus")
              "WAYLAND_DISPLAY" "" "SEGEL_SOCKET" "" "HYPRLAND_INSTANCE_SIGNATURE" ""
              "SEGEL_NO_AUTOSTART" "1" "SEGEL_MODE" "test"
              "RODER_SOCKET" (str dir "/roder.sock")})))

(try
  (fs/create-dirs (str dir "/home"))
  (fs/create-dirs (str dir "/config/segel"))
  (let [res (p/shell {:out :string :err :string :continue true :env env} segel-bin "--headless-eval" (segel-expr))
        r (try (edn/read-string (slurp result)) (catch Exception _ nil))]
    (when-not r (println (:out res) (:err res)))
    (gate! (and (zero? (:exit res)) (map? r)) "headless segel ran the HUD script")
    (when r
      (gate! (= "System" (:title (:first-open r))) "opening draws the panel at once, before any push")
      (gate! (true? (:update r)) "a push for the open generation is taken (true)")
      (gate! (= [:power :disk] (mapv :id (:sections (:shown r)))) "its sections show")
      (gate! (= [[:power "3.0 W"] [:disk "4 GiB free"]] (:merged r)) "a later push replaces its section in place, the others stay")
      (gate! (false? (:stale-gen r)) "a push from an older opening answers false")
      (gate! (and (true? (:c-open r)) (= ["c"] (:keys r))) "another key goes to :on-key and the HUD stays")
      (gate! (and (false? (:esc-open r)) (nil? (:esc-hud r))) "Esc closes it")
      (gate! (false? (:after-esc r)) "after the close a push answers false, so the feed exits")
      (gate! (= [:power :disk] (:reopen r)) "reopening draws the last data at once")
      (gate! (= (inc (:gen r)) (:gen2 r)) "each opening is a new generation")
      (gate! (false? (:chord-open r)) "the HUD's own chord closes it")
      (gate! (and (false? (:palette-open r)) (false? (:after-palette r))) "another overlay opening closes it and stops its feed")
      ;; Each opening starts its own feed; they run at once, so each
      ;; appends its line and their order is free.
      (let [lines (when (fs/exists? fed) (str/split-lines (str/trim (slurp fed))))
            want (map #(str "--gen " (% r)) [:gen :gen2 :gen3])]
        (gate! (= (sort want) (sort lines)) (str "each opening started its feed with its --gen N (" (pr-str lines) ")")))
      (gate! (fs/exists? shot) "the frame was saved")))
  (catch Exception e (gate! false (str "hud: " (ex-message e)))))

(when-not (System/getenv "HUD_OUT") (fs/delete-tree dir))
(if (seq @failures)
  (do (println "hud_e2e:" (count @failures) "failed") (System/exit 1))
  (println "hud_e2e: all passed"))
