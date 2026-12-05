(ns vela.default
  "Default M1 MacBook Air configuration matching desktop/configs/hypr/*.lua
  and desktop/configs/dusk/config.clj."
  (:require [vela.core :as core]
            [vela.keys :as keys]))

(defn- report-spawn-failure!
  "A launch that failed is said out loud (T324): in the session log, and as a
  toast when vela.main is loaded, so a missing binary isn't a silent no-op."
  [cmd why]
  (binding [*out* *err*] (println "vela: launch failed:" (pr-str cmd) "-" why))
  (when-let [notify (resolve 'vela.main/notify!)]
    (try (@notify (str "Couldn't launch " (first cmd)) why :timeout-ms 6000)
         (catch Exception _ nil))))

(defn spawn!
  "Start CMD detached from vela. True when it started; on failure (missing
  command, fork failure) reports why and returns false."
  [& cmd]
  (let [cmd (mapv str cmd)
        r (try (core/spawn-detached! cmd)
               (catch Exception e (or (ex-message e) "error")))]
    (if (true? r)
      true
      (do (report-spawn-failure! cmd (if (string? r) r "could not fork"))
          false))))

(defn install-defaults!
  "Register all default M1 keybindings, hold-to-talk dictation, Doom-style
  leader trees, and Chrome/Rex app routes."
  [reg {:keys [focus-dir! move-dir! switch-ws! move-ws! close-focused!
               toggle-float! toggle-fullscreen! open-palette! open-clipboard!
               open-winhints! show-osd!]}]
  (let [take-counter (atom 0)
        bind (fn [r chord f & {:as opts}]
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
        ;; Core launcher, hints, clipboard, Rex tabs, apps
        r (-> r
              (bind "SUPER+SPACE" open-palette! :label "Command Palette")
              (bind "SUPER+F" open-winhints! :label "Window hints")
              (bind "SUPER+CTRL+V" open-clipboard! :label "Clipboard history")
              (bind "SUPER+RETURN" #(spawn! "sh" "-c" "~/.local/bin/mux-tab 1") :label "Rex tab 1")
              (bind "SUPER+U" #(switch-ws! 2) :label "Workspace 2 (Chrome)")
              (bind "SUPER+SHIFT+U" #(switch-ws! 3) :label "Workspace 3")
              (bind "SUPER+E" #(spawn! "sh" "-c" "~/.local/bin/mux-tab 2") :label "Rex tab 2")
              (bind "SUPER+G" #(spawn! "sh" "-c" "~/.local/bin/mux-tab 3") :label "Rex tab 3")
              (bind "SUPER+B" #(spawn! "sh" "-c" "GHOSTTY_REX_FOCUS=1 ~/.local/bin/mux-terminal") :label "Mux terminal")
              (bind "SUPER+I" #(spawn! "sh" "-c" "~/.local/bin/bbh-popup") :label "bbh popup")
              (bind "SUPER+Y" #(spawn! "rex" "-C" "ghostty-rex" "do" "mx.hints.open") :label "Copy visible text by hint")
              (bind "SUPER+COMMA" #(spawn! "sh" "-c" "ghostty -e tern ~/.config/vela/init.clj") :label "Edit vela config")
              (bind "SUPER+SLASH" #(spawn! "sh" "-c" "~/.local/bin/keyguide") :label "Key guide")
              ;; Clean native hold-to-talk (release fires ONCE on key or modifier up!)
              (keys/register-bind "SUPER+SHIFT+M"
                                  {:label "Agent dictation (hold)"
                                   :on-press (fn []
                                               (let [tid (str (quot (System/currentTimeMillis) 1000) "-" (swap! take-counter inc))]
                                                 (spawn! "sh" "-c" (str "~/.local/bin/bbh say start " tid))
                                                 tid))
                                   :on-release (fn [tid]
                                                 (when tid
                                                   (spawn! "sh" "-c" (str "~/.local/bin/bbh say stop " tid))))})
              (keys/register-bind "SUPER+M"
                                  {:label "Hex dictation (hold)"
                                   :on-press #(do (spawn! "hex" "dictation" "start") :hex)
                                   :on-release (fn [_] (spawn! "hex" "dictation" "stop"))})
              ;; Hardware keys (work even when locked!)
              (bind "XF86AudioRaiseVolume" #(do (spawn! "wpctl" "set-volume" "-l" "1.0" "@DEFAULT_AUDIO_SINK@" "5%+")
                                                (show-osd! "Vol" 50 false))
                    :locked true :repeating true :label "Volume up")
              (bind "XF86AudioLowerVolume" #(do (spawn! "wpctl" "set-volume" "@DEFAULT_AUDIO_SINK@" "5%-")
                                                (show-osd! "Vol" 45 false))
                    :locked true :repeating true :label "Volume down")
              (bind "XF86AudioMute" #(do (spawn! "wpctl" "set-mute" "@DEFAULT_AUDIO_SINK@" "toggle")
                                         (show-osd! "Vol" 0 true))
                    :locked true :label "Mute")
              (bind "XF86AudioMicMute" #(spawn! "sh" "-c" "~/.local/bin/system-info") :label "System info")
              (bind "F20" #(spawn! "sh" "-c" "~/.local/bin/system-info") :label "System info (F20)")
              (bind "XF86LaunchA" #(spawn! "sh" "-c" "~/.local/bin/connect-airpods") :label "Connect AirPods")
              (bind "XF86MonBrightnessUp" #(do (spawn! "brightnessctl" "set" "+5%")
                                               (show-osd! "Bri" 60 false))
                    :locked true :repeating true :label "Brightness up")
              (bind "XF86MonBrightnessDown" #(do (spawn! "brightnessctl" "set" "5%-")
                                                 (show-osd! "Bri" 55 false))
                    :locked true :repeating true :label "Brightness down")
              (bind "PRINT" #(spawn! "sh" "-c" "mkdir -p ~/Pictures; grim ~/Pictures/screenshot-$(date +%Y%m%d-%H%M%S).png")
                    :label "Screenshot")
              (bind "SHIFT+PRINT" #(spawn! "sh" "-c" "region=$(slurp) && grim -g \"$region\" - | wl-copy --type image/png")
                    :label "Region screenshot"))
        ;; Doom-style leader trees (local-rex & local-chrome)
        rex-do (fn [action] #(spawn! "rex" "-C" "ghostty-rex" "do" action))
        r (keys/register-leader-tree
           r :local-rex
           {:title "Rex"
            :keys [["SPC" {:label "Command Palette (M-x)" :fn (rex-do "mx.leader.palette")}]
                   [","   {:label "Switch buffer/tab" :fn (rex-do "mx.leader.comma")}]
                   ["."   {:label "Switch workspace" :fn (rex-do "mx.leader.period")}]
                   ["d"   {:label "Close pane" :fn (rex-do "mx.leader.d")}]
                   ["a"   {:label "Agents" :fn (rex-do "mx.leader.a")}]
                   ["e"   {:label "Edit scrollback" :fn (rex-do "mx.leader.e")}]
                   ["u"   {:label "Next blocked agent" :fn (rex-do "mx.leader.u")}]
                   ["U"   {:label "Next agent wanting attention" :fn (rex-do "mx.leader.shift_u")}]
                   ["i"   {:label "bbh inbox" :fn (rex-do "mx.leader.i")}]
                   ["?"   {:label "Describe command" :fn (rex-do "mx.leader.question")}]
                   ["w"   {:title "Window"
                           :keys [["h" {:label "Focus left" :fn #(focus-dir! :left)}]
                                  ["j" {:label "Focus down" :fn #(focus-dir! :down)}]
                                  ["k" {:label "Focus up" :fn #(focus-dir! :up)}]
                                  ["l" {:label "Focus right" :fn #(focus-dir! :right)}]
                                  ["s" {:label "Split below" :fn (rex-do "mx.leader.w_s")}]
                                  ["v" {:label "Split right" :fn (rex-do "mx.leader.w_v")}]
                                  ["d" {:label "Close pane" :fn (rex-do "mx.leader.w_d")}]
                                  ["m" {:label "Zoom" :fn (rex-do "mx.leader.w_m")}]
                                  ["w" {:label "Next pane" :fn (rex-do "mx.leader.w_w")}]]}]
                   ["b"   {:title "Buffer"
                           :keys [["b" {:label "Choose tab" :fn (rex-do "mx.leader.b_b")}]
                                  ["n" {:label "Next tab" :fn (rex-do "mx.leader.b_n")}]
                                  ["p" {:label "Prev tab" :fn (rex-do "mx.leader.b_p")}]
                                  ["d" {:label "Close tab" :fn (rex-do "mx.leader.b_d")}]]}]
                   ["s"   {:title "Search"
                           :keys [["b" {:label "Search buffer" :fn (rex-do "mx.leader.s_b")}]
                                  ["l" {:label "Copy by hint" :fn (rex-do "mx.leader.s_l")}]]}]
                   ["o"   {:title "Open"
                           :keys [["g" {:label "jjui layer" :fn (rex-do "mx.leader.o_g")}]
                                  ["c" {:label "Chrome pane" :fn (rex-do "mx.leader.o_c")}]]}]
                   ["p"   {:title "Project"
                           :keys [["p" {:label "Switch project" :fn (rex-do "mx.leader.p_p")}]]}]
                   ["TAB" {:title "Workspace"
                           :keys [["." {:label "Switch workspace" :fn (rex-do "mx.leader.tab_period")}]
                                  ["`" {:label "Last workspace" :fn (rex-do "mx.leader.tab_grave")}]
                                  ["r" {:label "Rename workspace" :fn (rex-do "mx.leader.tab_r")}]]}]
                   ["t"   {:title "Tab"
                           :keys [["n" {:label "New tab" :fn (rex-do "mx.leader.t_n")}]
                                  ["l" {:label "Next tab" :fn (rex-do "mx.leader.t_l")}]
                                  ["h" {:label "Prev tab" :fn (rex-do "mx.leader.t_h")}]
                                  ["d" {:label "Close tab" :fn (rex-do "mx.leader.t_d")}]
                                  ["r" {:label "Rename tab" :fn (rex-do "mx.leader.t_r")}]
                                  ["H" {:label "Move tab left" :fn (rex-do "mx.leader.t_shift_h")}]
                                  ["L" {:label "Move tab right" :fn (rex-do "mx.leader.t_shift_l")}]
                                  ["1" {:label "Tab 1" :fn (rex-do "mx.leader.t_1")}]
                                  ["2" {:label "Tab 2" :fn (rex-do "mx.leader.t_2")}]
                                  ["3" {:label "Tab 3" :fn (rex-do "mx.leader.t_3")}]
                                  ["4" {:label "Tab 4" :fn (rex-do "mx.leader.t_4")}]
                                  ["5" {:label "Tab 5" :fn (rex-do "mx.leader.t_5")}]
                                  ["6" {:label "Tab 6" :fn (rex-do "mx.leader.t_6")}]
                                  ["7" {:label "Tab 7" :fn (rex-do "mx.leader.t_7")}]
                                  ["8" {:label "Tab 8" :fn (rex-do "mx.leader.t_8")}]
                                  ["9" {:label "Last tab" :fn (rex-do "mx.leader.t_9")}]]}]]})
        r (keys/register-leader-tree
           r :local-chrome
           {:title "Chrome"
            :keys [["SPC" {:label "Command Palette" :fn open-palette!}]
                   ["t"   {:title "Tab"
                           :keys [["n" {:label "New tab" :fn #(vela.core/send-key! 3 21)}]
                                  ["l" {:label "Next tab" :fn #(vela.core/send-key! 2 109)}]
                                  ["h" {:label "Prev tab" :fn #(vela.core/send-key! 2 104)}]
                                  ["d" {:label "Close tab" :fn #(vela.core/send-key! 2 17)}]]}]]})
        ;; App-scoped routes (Chrome Vimium remaps + Alt+Space routing)
        r (-> r
              (keys/register-app-route {:class "google-chrome" :chord "ALT+E" :remap "CTRL+SHIFT+E"})
              (keys/register-app-route {:class "google-chrome" :chord "CTRL+T" :remap "CTRL+SHIFT+Y"})
              (keys/register-app-route {:class "google-chrome" :chord "CTRL+L" :remap "CTRL+SHIFT+H"})
              (keys/register-app-route {:class "dev.engstrand.Rex" :chord "ALT+SPACE" :pass true})
              (keys/register-app-route {:class "com.mitchellh.ghostty" :chord "ALT+SPACE" :pass true})
              (keys/register-app-route {:class "dev.engstrand.RexPane" :chord "ALT+SPACE" :leader :local-rex})
              (keys/register-app-route {:class "google-chrome" :chord "ALT+SPACE" :leader :local-chrome})
              (keys/register-app-route {:class "" :chord "ALT+SPACE" :fn open-palette! :label "Command Palette"}))]
    r))
