;; Example ~/.config/segel/init.clj — hot-reloaded automatically on save!
;; Connect via `segel ctl '(segel.main/windows)'` or edit and save live.
(ns user.config
  (:require [segel.core :as core]
            [segel.keys :as keys]
            [segel.main :as vm]))

;; Visual tuning for Apple M1 Air (2560x1600 @ 1.6x). :blur puts segel's own
;; cards (tab pills, launcher, OSD, notifications) on glass; :glass false turns
;; all glass off at once, whatever the rules say. A UI node's :blur may be a
;; map like a rule's :glass (the tab pills: {:bezel 6 :refraction 2 :sharp 0}).
(core/set-visuals! {:blur true
                    :radius 11.0
                    :glass true
                    :glass-layers true})

;; Liquid Glass: glass under every window, Chrome left opaque (later rules
;; win), and per-class maps such as {:glass {:bezel 28 :tint-alpha 0.2}}. The
;; :glass-* keys tune the look; these are the defaults.
;; (core/set-visuals! {:glass-blur 2 :glass-bezel 24 :glass-refraction 11
;;                     :glass-sharp 0.6 :glass-highlight 1.0
;;                     :glass-tint "#1a1a29" :glass-tint-alpha 0.12})
;; (vm/set-rule! {:name "glass-all" :glass true})
;; (vm/set-rule! {:name "chrome-opaque" :class "^google-chrome" :glass false})

;; Touchpad. Clicking is clickfinger, as under Hyprland: a press with two
;; fingers is a right click, three a middle click. Tap to click with libinput's
;; :lrm map: one finger left, two right, three middle (:lmr swaps right and
;; middle). Keys left out take these defaults; :drag-lock is :off, :timeout or
;; :sticky. docs/touchpad.html compares this with Hyprland's settings.
(core/set-touchpad! {:tap true
                     :tap-button-map :lrm
                     :tap-drag true
                     :drag-lock :off
                     :dwt true})

;; Optional custom wallpaper (JPEG decoded once into GPU texture)
;; (core/load-wallpaper! (str (System/getenv "HOME") "/.config/segel/wallpaper.jpg"))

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
