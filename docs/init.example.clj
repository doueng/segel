;; Example ~/.config/vela/init.clj — hot-reloaded automatically on save!
;; Connect via `vela ctl '(vela.main/windows)'` or edit and save live.
(ns user.config
  (:require [vela.core :as core]
            [vela.keys :as keys]
            [vela.main :as vm]))

;; Visual tuning for Apple M1 Air (2560x1600 @ 1.6x)
(core/set-visuals! {:blur true
                    :blur-passes 2
                    :blur-offset 2.0
                    :radius 11.0})

;; Optional custom wallpaper (JPEG decoded once into GPU texture)
;; (core/load-wallpaper! (str (System/getenv "HOME") "/.config/dusk/wallpaper.jpg"))

;; Example: add a custom keybinding
(swap! vm/keyreg keys/register-bind "SUPER+SHIFT+P"
       {:label "Show vela performance toast"
        :on-press (fn []
                    (let [p (vm/perf)]
                      (vm/notify! "vela perf"
                                  (format "p50=%dus p99=%dus direct=%d blur=%d/%d"
                                          (:p50-us p) (:p99-us p)
                                          (:direct-scanout p)
                                          (:blur-run p) (:blur-skipped p)))))})
