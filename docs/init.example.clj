;; Example ~/.config/segel/init.clj — hot-reloaded automatically on save!
;; Connect via `segel ctl '(segel.main/windows)'` or edit and save live.
(ns user.config
  (:require [segel.core :as core]
            [segel.keys :as keys]
            [segel.main :as vm]))

;; Visual tuning for Apple M1 Air (2560x1600 @ 1.6x)
(core/set-visuals! {:blur true
                    :blur-passes 2
                    :blur-offset 2.0
                    :radius 11.0})

;; Optional custom wallpaper (JPEG decoded once into GPU texture)
;; (core/load-wallpaper! (str (System/getenv "HOME") "/.config/dusk/wallpaper.jpg"))

;; Example: add a custom keybinding
(swap! vm/keyreg keys/register-bind "SUPER+SHIFT+P"
       {:label "Show segel performance toast"
        :on-press (fn []
                    (let [p (vm/perf)]
                      (vm/notify! "segel perf"
                                  (format "p50=%dus p99=%dus direct=%d blur=%d/%d"
                                          (:p50-us p) (:p99-us p)
                                          (:direct-scanout p)
                                          (:blur-run p) (:blur-skipped p)))))})
