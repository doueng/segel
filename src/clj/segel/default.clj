(ns segel.default
  "The default keymap and spawn!, which bindings use to start programs."
  (:require [segel.core :as core]
            [segel.keys :as keys]
            [segel.levels :as levels]))

(defn- report-spawn-failure!
  "A launch that failed is said out loud: in the session log, and as a
  toast when segel.main is loaded, so a missing binary isn't a silent no-op."
  [cmd why]
  (binding [*out* *err*] (println "segel: launch failed:" (pr-str cmd) "-" why))
  (when-let [notify (resolve 'segel.main/notify!)]
    (try (@notify (str "Couldn't launch " (first cmd)) why :timeout-ms 6000)
         (catch Exception _ nil))))

(defn spawn!
  "Start CMD detached from segel. True when it started; on failure (missing
  command, fork failure) reports why and returns false."
  [& cmd]
  (let [cmd (mapv str cmd)
        r (try (core/spawn-detached! cmd)
               (catch Exception e (or (ex-message e) "error")))]
    (if (true? r)
      true
      (do (report-spawn-failure! cmd (if (string? r) r "could not fork"))
          false))))

(defn- terminal
  "The terminal SUPER+RETURN opens: $TERMINAL, else foot."
  []
  (or (not-empty (System/getenv "TERMINAL")) "foot"))

(defn install-defaults!
  "Register the default keybindings: focus, move, workspaces, the Command
  Palette, window hints, clipboard history, a terminal, screenshots, and the
  volume and brightness keys. ~/.config/segel/init.clj runs after this and can
  rebind any chord."
  [reg {:keys [focus-dir! move-dir! switch-ws! move-ws! close-focused!
               toggle-float! toggle-fullscreen! open-palette! open-clipboard!
               open-winhints! show-osd!]}]
  (let [bind (fn [r chord f & {:as opts}]
               (keys/register-bind r chord (merge {:on-press f} opts)))
        r reg
        ;; Directional focus & move (CTRL+ALT+HJKL)
        r (-> r
              (bind "CTRL+ALT+H" #(focus-dir! :left) :label "Focus left")
              (bind "CTRL+ALT+J" #(focus-dir! :down) :label "Focus down")
              (bind "CTRL+ALT+K" #(focus-dir! :up) :label "Focus up")
              (bind "CTRL+ALT+L" #(focus-dir! :right) :label "Focus right")
              (bind "CTRL+ALT+SHIFT+H" #(move-dir! :left) :label "Move left")
              (bind "CTRL+ALT+SHIFT+J" #(move-dir! :down) :label "Move down")
              (bind "CTRL+ALT+SHIFT+K" #(move-dir! :up) :label "Move up")
              (bind "CTRL+ALT+SHIFT+L" #(move-dir! :right) :label "Move right")
              (bind "CTRL+ALT+F" toggle-fullscreen! :label "Fullscreen")
              (bind "CTRL+ALT+V" toggle-float! :label "Toggle floating")
              (bind "ALT+W" close-focused! :label "Close window"))
        ;; Workspaces 1..10 (ALT+N, CTRL+ALT+N, +SHIFT to move)
        r (reduce
           (fn [acc [k ws]]
             (-> acc
                 (bind (str "ALT+" k) #(switch-ws! ws) :label (str "Workspace " ws))
                 (bind (str "CTRL+ALT+" k) #(switch-ws! ws) :label (str "Workspace " ws))
                 (bind (str "ALT+SHIFT+" k) #(move-ws! ws) :label (str "Move to workspace " ws))
                 (bind (str "CTRL+ALT+SHIFT+" k) #(move-ws! ws) :label (str "Move to workspace " ws))))
           r
           [["1" 1] ["2" 2] ["3" 3] ["4" 4] ["5" 5]
            ["6" 6] ["7" 7] ["8" 8] ["9" 9] ["0" 10]])
        r (-> r
              (bind "SUPER+SPACE" open-palette! :label "Command Palette")
              (bind "SUPER+F" open-winhints! :label "Window hints")
              (bind "SUPER+CTRL+V" open-clipboard! :label "Clipboard history")
              (bind "SUPER+RETURN" #(spawn! (terminal)) :label "Terminal")
              ;; Hardware keys (work even when locked)
              (bind "XF86AudioRaiseVolume" #(levels/volume-up! show-osd!)
                    :locked true :repeating true :label "Volume up")
              (bind "XF86AudioLowerVolume" #(levels/volume-down! show-osd!)
                    :locked true :repeating true :label "Volume down")
              (bind "XF86AudioMute" #(levels/mute-toggle! show-osd!)
                    :locked true :label "Mute")
              (bind "XF86MonBrightnessUp" #(levels/brightness-up! show-osd!)
                    :locked true :repeating true :label "Brightness up")
              (bind "XF86MonBrightnessDown" #(levels/brightness-down! show-osd!)
                    :locked true :repeating true :label "Brightness down")
              (bind "PRINT" #(spawn! "sh" "-c" "mkdir -p ~/Pictures; grim ~/Pictures/screenshot-$(date +%Y%m%d-%H%M%S).png")
                    :label "Screenshot")
              (bind "SHIFT+PRINT" #(spawn! "sh" "-c" "region=$(slurp) && grim -g \"$region\" - | wl-copy --type image/png")
                    :label "Region screenshot")
              ;; Alt+Space opens the Command Palette in any app without its own route.
              (keys/register-app-route {:class "" :chord "ALT+SPACE" :fn open-palette! :label "Command Palette"}))]
    r))
