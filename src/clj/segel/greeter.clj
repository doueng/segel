;; segel --greeter CONFIG: the login screen greetd runs (design B: an ivory
;; calling card over a still from Kind Hearts and Coronets). It speaks greetd's IPC
;; (create_session, post_auth_message_response, start_session,
;; cancel_session) and exits once greetd has the session to start.
;;
;; Every rule lives in one pure reducer, `step`: state x event ->
;; [state effects]. The phase is one field, so a request in flight, a prompt
;; waiting for an answer and a session starting cannot be mixed up:
;;
;;   :typing          no greetd session; Enter sends create_session
;;   :authenticating  a request is in flight; keys only update Caps Lock
;;   :answer          PAM asked something segel cannot answer by itself
;;                    (a second prompt, a new password): Enter answers it
;;   :starting        start_session is in flight
;;   :cancelling      cancel_session is in flight after an error
;;   :done            greetd starts the session once segel exits
;;
;; The password is held only until it is sent, and is cleared on any error,
;; on Escape and when greetd goes away. `run!` performs the effects;
;; `main` is the loop.
(ns segel.greeter
  (:require [babashka.fs :as fs]
            [clojure.edn :as edn]
            [clojure.string :as str]
            [segel.core :as core]
            [segel.keys :as keys]))

(def max-input
  "Longest password or user name accepted, in characters."
  256)

(def fast-exit-ms
  "A session that ended this soon after starting is taken to have failed:
  the next greeter preselects the next session."
  20000)

;; ---------------------------------------------------------------- sessions

(defn parse-desktop
  "{:name :exec :desktop} from a wayland-sessions .desktop file's text, or nil
  without Exec. Exec's field codes (%U, %f ...) are dropped."
  [text]
  (let [kv (into {} (keep #(when-let [[_ k v] (re-matches #"([A-Za-z]+)=(.*)" (str/trim %))] [k v]))
                 (str/split-lines text))
        argv (vec (remove #(re-matches #"%." %) (str/split (str/trim (get kv "Exec" "")) #"\s+")))]
    (when (seq (remove str/blank? argv))
      {:name (get kv "Name" (first argv))
       :exec argv
       :desktop (first (str/split (get kv "DesktopNames" (get kv "Name" "")) #";"))})))

(defn order-sessions
  "SESSIONS with the names in ORDER first, in that order, then the rest by name."
  [sessions order]
  (let [rank (zipmap (map str/lower-case order) (range))]
    (vec (sort-by (fn [{:keys [name]}] [(get rank (str/lower-case name) 1000) name]) sessions))))

(defn session-env
  "The environment greetd gives the session, as SDDM's wayland-session did."
  [{:keys [desktop]}]
  ["XDG_SESSION_TYPE=wayland"
   (str "XDG_SESSION_DESKTOP=" desktop)
   (str "XDG_CURRENT_DESKTOP=" desktop)])

;; ------------------------------------------------------------------- model

(defn initial-state
  "The greeter's state for CFG (:user, :layout), SESSIONS and LAST, the
  session the previous greeter started ({:session name :started-at ms}), at NOW."
  [{:keys [user layout]} sessions last now]
  (let [idx (or (first (keep-indexed (fn [i s] (when (= (:name s) (:session last)) i)) sessions)) 0)
        ran (when (:started-at last) (- now (:started-at last)))
        failed? (and ran (<= 0 ran fast-exit-ms) (> (count sessions) 1))]
    {:phase :typing
     :focus (if (str/blank? user) :user :password)
     :user (or user "")
     :password ""
     :pending nil
     :prompt nil
     :caps? false
     :layout layout
     :sessions sessions
     :session (if failed? (mod (inc idx) (count sessions)) idx)
     :message (when failed?
                {:kind :error
                 :text (str (:session last) " ended after " (max 1 (quot ran 1000)) " s, so "
                            (:name (nth sessions (mod (inc idx) (count sessions)))) " is chosen")})
     :confirm nil
     :status {}}))

(defn- typed-char
  "The text a key event types, or nil: xkb's UTF-8 when segel had it, else
  the US-layout character segel.keys knows; never a control character."
  [{:keys [text char ctrl? alt? super?]}]
  (let [t (if (empty? text) char text)]
    (when (and t (not ctrl?) (not alt?) (not super?)
               (= 1 (count t))
               (>= (int (first t)) 32) (not= (int (first t)) 127))
      t)))

(defn- field [st] (if (= :user (:focus st)) :user :password))

(defn- edit-key
  "STATE after a key that edits the focused field."
  [st {:keys [key ctrl?] :as k}]
  (let [f (field st)]
    (cond
      (= key "backspace") (update st f #(if (or ctrl? (empty? %)) "" (subs % 0 (dec (count %)))))
      (and ctrl? (= key "u")) (assoc st f "")
      :else (if-let [ch (typed-char k)]
              (if (< (count (get st f)) max-input) (update st f str ch) st)
              st))))

(defn- cycle-session [st d]
  (let [n (count (:sessions st))]
    (if (pos? n) (update st :session #(mod (+ % d) n)) st)))

(defn- submit
  "Enter while typing: start the greetd conversation (or answer its prompt)."
  [st]
  (cond
    (and (= :typing (:phase st)) (= :user (:focus st)))
    [(assoc st :focus :password) []]

    (and (= :typing (:phase st)) (not (str/blank? (:user st))) (seq (:password st)))
    [(assoc st :phase :authenticating :pending (:password st) :password ""
            :message {:kind :info :text "Checking…"} :confirm nil)
     [[:send :create-session (:user st)]]]

    (= :answer (:phase st))
    [(assoc st :phase :authenticating :password "" :prompt nil :message {:kind :info :text "Checking…"})
     [[:send :post-auth-message-response (:password st)]]]

    :else [st []]))

(defn- on-key [st {:keys [key caps? layout] :as k}]
  (let [st (cond-> (assoc st :caps? (boolean caps?))
             (not (str/blank? layout)) (assoc :layout layout))]
    (if-not (#{:typing :answer} (:phase st))
      [st []]
      (case key
        "enter" (submit st)
        "escape" (if (= :answer (:phase st))
                   [(assoc st :phase :cancelling :password "" :prompt nil :message nil) [[:send :cancel-session]]]
                   [(assoc st :password "" :message nil :confirm nil) []])
        "tab" [(if (= :typing (:phase st)) (update st :focus {:user :password :password :user}) st) []]
        "up" [(cycle-session st -1) []]
        "down" [(cycle-session st 1) []]
        [(edit-key st k) []]))))

(defn- start-session [st now]
  (if-let [s (get (:sessions st) (:session st))]
    [(assoc st :phase :starting :message {:kind :info :text (str "Starting " (:name s) "…")})
     [[:send :start-session (:exec s) (session-env s)]
      [:save-last {:session (:name s) :user (:user st) :started-at now}]]]
    [(assoc st :phase :cancelling :message {:kind :error :text "No session to start"})
     [[:send :cancel-session]]]))

(defn- fail [st text]
  [(assoc st :phase :cancelling :pending nil :prompt nil :password ""
          :message {:kind :error :text text})
   [[:send :cancel-session]]])

(defn- on-greetd [st {:keys [kind subtype text]} now]
  (case (:phase st)
    :authenticating
    (case kind
      :auth-message
      (case subtype
        ("secret" "visible")
        (if-let [pw (:pending st)]
          [(assoc st :pending nil) [[:send :post-auth-message-response pw]]]
          [(assoc st :phase :answer :password "" :focus :password
                  :prompt {:text (str/trim text) :secret? (= subtype "secret")} :message nil)
           []])
        ;; info and error messages need an empty answer to go on.
        [(assoc st :message {:kind (if (= subtype "error") :error :info) :text (str/trim text)})
         [[:send :post-auth-message-response nil]]])
      :success (start-session (assoc st :pending nil) now)
      :error (fail st (if (= subtype "auth_error") "Wrong password. Try again." (str "greetd: " text)))
      [st []])

    :starting
    (case kind
      :success [(assoc st :phase :done) [[:exit]]]
      :error (fail st (str "Could not start the session: " text))
      [st []])

    :cancelling
    (if (#{:success :error} kind)
      [(assoc st :phase :typing :focus :password) []]
      [st []])

    [st []]))

(defn step
  "The greeter's state and effects after EVENT at NOW (ms). Events:
  [:key k] (segel.keys/decode-overlay-key plus :text :caps? :layout),
  [:greetd {:kind :success|:error|:auth-message|:lost :subtype :text}],
  [:click :session|:poweroff|:reboot], [:status m].
  Effects: [:send request & args], [:save-last m], [:exit], [:power action],
  [:connect]."
  [st [kind arg] now]
  (let [[st' fx]
        (case (if (= :done (:phase st)) :done kind)
          :done [st []]
          :key (on-key st arg)
          :greetd (if (= :lost (:kind arg))
                    [(assoc st :phase :typing :pending nil :prompt nil :password ""
                            :message {:kind :error :text "greetd restarted; log in again"})
                     [[:connect]]]
                    (on-greetd st arg now))
          :click (case arg
                   :session [(cycle-session st 1) []]
                   (:poweroff :reboot)
                   (if (and (= arg (:action (:confirm st))) (< now (:until (:confirm st))))
                     [(assoc st :confirm nil) [[:power arg]]]
                     [(assoc st :confirm {:action arg :until (+ now 4000)}) []])
                   [st []])
          :status [(update st :status merge arg) []]
          [st []])]
    [(cond-> st'
       (and (:confirm st') (>= now (:until (:confirm st')))) (assoc :confirm nil))
     fx]))

;; -------------------------------------------------------------------- view
;; Design B, Kind Hearts and Coronets: a frosted ivory calling card, black
;; type in a Garamond, lower left on the lawn of the 1949 still, so the
;; castle and the man who means to inherit it stay in view. Black and white
;; throughout; claret is the one colour, for what needs attention.

;; The greys are the still's own: ink its shadows (#212121), rule its
;; mid-tones (#5e5e5e-#9b9b9b), paper its highlights (#c9c9c9) lifted to a
;; card, a touch warm, as paper is. Claret complements them.
(def ink "#1b1b1a")
(def ink-soft "#474644")
(def rule "#8c8b87")
(def rule-faint "#8c8b8780")
(def paper "#eeede9")
(def paper-glass "#eeede9d9")
(def well "#ffffff80")
(def claret "#7b1d2a")

(def ^:private days ["måndag" "tisdag" "onsdag" "torsdag" "fredag" "lördag" "söndag"])
(def ^:private months ["januari" "februari" "mars" "april" "maj" "juni" "juli"
                       "augusti" "september" "oktober" "november" "december"])

(defn clock
  "{:date \"tisdag 8 december\" :time \"17:42\" :hour 17} for local time T
  (a java.time.LocalDateTime)."
  [t]
  {:date (str (nth days (dec (.getValue (.getDayOfWeek t)))) " " (.getDayOfMonth t) " "
              (nth months (dec (.getMonthValue t))))
   :time (format "%02d:%02d" (.getHour t) (.getMinute t))
   :hour (.getHour t)})

(defn- greeting [hour]
  (cond (< hour 5) "God natt." (< hour 10) "God morgon." (< hour 18) "God dag." :else "God kväll."))

(defn- engraved
  "S in capitals spaced with thin spaces, as a name is engraved on a card."
  [s]
  (str/join "\u2009" (map str (str/upper-case s))))

(defn- pill [children]
  {:kind :row :height 32 :padding [0 14] :gap 14 :align :center :radius 2 :border 1 :blur true
   :bg paper-glass :border-color ink :children children})

(defn- txt [s & {:as o}]
  (merge {:kind :text :text s :font-size 17 :color ink} o))

(defn- chip [s warn?]
  {:kind :row :height 28 :padding [0 12] :align :center :radius 2 :border (if warn? 1 0)
   :bg (if warn? claret well) :border-color claret
   :children [(txt s :font-size 15 :color (if warn? paper ink) :bold warn?)]})

(defn- round-button [label id armed?]
  {:kind :row :width (if armed? 132 44) :height 44 :radius 2 :border 1 :align :center :justify :center
   :blur (not armed?) :bg (if armed? claret paper-glass) :border-color (if armed? claret ink) :click-id id
   :children [(txt label :font-size (if armed? 15 20) :color (if armed? paper ink) :bold armed?)]})

(defn- line-field
  "A field written on the card as on a ruled line: TEXT in a lighter well
  over a 2 px rule, ink when focused, claret on an error, faint
  otherwise; a hairline caret after the text when CARET?, END at the right."
  [text {:keys [focused? error? caret? end]}]
  {:kind :column :width :full
   :children [{:kind :row :width :full :height 44 :padding [0 8 0 14] :gap 3 :align :center
               :bg well
               :children (cond-> [(txt text :font-size 23)]
                           caret? (conj {:kind :box :width 1.25 :height 24 :bg (if error? claret ink)})
                           true (conj {:kind :box :grow true :height 1})
                           end (conj end))}
              {:kind :box :width :full :height 2
               :bg (cond error? claret focused? ink :else rule-faint)}]})

(def card-w
  "The card's width, logical px."
  420)

(defn card-box
  "[left top-limit bottom] of the card on a VW x VH output: it stands on the
  lawn in the lower left corner, its bottom edge BOTTOM, never above TOP-LIMIT."
  [[_vw vh]]
  [26 70 (- vh 22)])

(defn view
  "The UI tree for ST on a VW x VH logical output."
  [st [vw vh]]
  (let [{:keys [phase focus user password caps? layout sessions session message prompt confirm status]} st
        {:keys [date time hour battery wifi]} status
        [card-left card-top card-bottom] (card-box [vw vh])
        editing-user? (and (= :typing phase) (= :user focus))
        busy? (#{:authenticating :starting :cancelling :done} phase)
        error? (= :error (:kind message))
        ;; Spaced with thin spaces, as the engraved name is.
        dots (str/join "\u2009" (repeat (min (count password) 24) "•"))
        secret-text (if (and prompt (not (:secret? prompt))) password dots)
        sess (get sessions session)
        others (remove #(= % sess) sessions)]
    {:kind :box :width vw :height vh
     :children
     [{:kind :row :position :absolute :left 26 :top 14
       :children [(assoc (pill [(txt (str date " ·")) (txt (or time "") :bold true)]) :gap 6)]}
      {:kind :row :position :absolute :left (- vw 26 470) :top 14 :width 470 :justify :end
       ;; No pill at all without Wi-Fi or a battery, rather than an empty one.
       :children (if (or wifi battery)
                   [(pill (cond-> []
                            wifi (conj (txt (str "Wi-Fi " (:ssid wifi))))
                            battery (conj (txt (str (when (:charging? battery) "⚡") (:pct battery) " %")))))]
                   [])}
      ;; The card hangs from its bottom edge, so a message or a chip grows it upwards.
      {:kind :column :position :absolute :left card-left :top card-top :width card-w
       :height (- card-bottom card-top) :justify :end
       :children
       [{:kind :column :width :full :padding 7 :radius 2 :border 1 :shadow 12 :blur true
         :bg paper-glass :border-color ink
         :children
         [{:kind :column :width :full :padding [20 28 18 28] :gap 10 :align :center
           :radius 1 :border 1 :border-color rule
           :children
           (cond-> [(if editing-user?
                      (line-field user {:focused? true :caret? true})
                      (txt (engraved user) :font-size 27 :color ink :click-id 4))
                    (txt (or (:text prompt) (greeting (or hour 12))) :font-size 18 :color ink-soft)
                    (line-field secret-text
                                {:focused? (= :password focus) :error? error?
                                 :caret? (not (or busy? editing-user?))
                                 :end (txt "→" :font-size 22
                                           :color (if (and (seq password) (not busy?)) ink rule))})
                    (when message
                      (txt (:text message) :font-size 16 :bold error? :color (if error? claret ink-soft)))
                    {:kind :row :gap 10 :justify :center
                     :children (cond-> []
                                 caps? (conj (chip "⇪ Caps Lock is on" true))
                                 layout (conj (chip layout false)))}]
             sess (conj {:kind :row :gap 6 :align :center :click-id 1
                         :children [(txt "Session:" :font-size 16 :color ink-soft)
                                    (txt (str (:name sess) " ▾") :font-size 16 :bold true)
                                    (txt (if (seq others) (str "· fallback: " (str/join ", " (map :name others))) "")
                                         :font-size 16 :color ink-soft)]}))}]}]}
      ;; Bottom centre: the card has the lower left corner.
      {:kind :row :position :absolute :left 0 :top (- vh 22 32) :width vw :justify :center
       :children [(pill [(txt "Ctrl+Alt+F2: text login" :font-size 15)])]}
      {:kind :row :position :absolute :left (- vw 26 280) :top (- vh 20 44) :width 280 :gap 10 :justify :end
       :children [(round-button (if (= :reboot (:action confirm)) "Restart?" "↻") 3 (= :reboot (:action confirm)))
                  (round-button (if (= :poweroff (:action confirm)) "Shut down?" "⏻") 2 (= :poweroff (:action confirm)))]}]}))

;; ---------------------------------------------------------------- effects

(defn load-config
  "The greeter config (EDN) at PATH, with defaults for what it leaves out."
  [path]
  (merge {:user nil
          :layout "English (US)"
          :sessions-dir "/run/current-system/profile/share/wayland-sessions"
          :session-order ["segel" "sway"]
          :state-dir nil
          :wallpaper nil
          :battery "/sys/class/power_supply/macsmc-battery"
          :wifi-command nil
          :poweroff ["loginctl" "poweroff"]
          :reboot ["loginctl" "reboot"]}
         (edn/read-string (slurp path))))

(defn read-sessions [{:keys [sessions-dir session-order]}]
  (order-sessions
   (vec (keep #(try (parse-desktop (slurp (str %))) (catch Exception _ nil))
              (when (fs/directory? sessions-dir) (fs/glob sessions-dir "*.desktop"))))
   session-order))

(defn- last-file [cfg] (when-let [d (:state-dir cfg)] (str d "/last.edn")))

(defn read-last [cfg]
  (try (some-> (last-file cfg) slurp edn/read-string) (catch Exception _ nil)))

(defn read-battery [dir]
  (try {:pct (parse-long (str/trim (slurp (str dir "/capacity"))))
        :charging? (= "Charging" (str/trim (slurp (str dir "/status"))))}
       (catch Exception _ nil)))

(defn parse-wifi
  "{:ssid :signal} from `nmcli -t -f ACTIVE,SSID,SIGNAL dev wifi` output, or nil."
  [out]
  (some (fn [line]
          (when-let [[_ ssid sig] (re-matches #"yes:(.*):(\d+)" line)]
            {:ssid (str/replace ssid "\\:" ":") :signal (parse-long sig)}))
        (str/split-lines (or out ""))))

(defn- wifi-file []
  (str (or (System/getenv "XDG_RUNTIME_DIR") "/tmp") "/segel-greeter-wifi"))

(defonce ^:private state (atom nil))
(defonce ^:private cfg (atom nil))

(defn- now [] (System/currentTimeMillis))

(defn render! []
  (core/commit-ui! (view @state (take 2 (core/output-size)))))

(defn- run! [effects]
  (doseq [[kind & args] effects]
    (case kind
      :send (apply core/greetd-send! args)
      :connect (core/greetd-connect!)
      :save-last (when-let [f (last-file @cfg)]
                   (try (spit f (pr-str (first args))) (catch Exception _ nil)))
      :exit (core/quit!)
      :power (core/spawn-detached! (get @cfg (first args)))
      nil)))

(defn dispatch!
  "Apply EVENT, run its effects and redraw if anything shows differently."
  [event]
  (let [before @state
        [st fx] (step before event (now))]
    (reset! state st)
    (run! fx)
    (when (not= (dissoc before :pending) (dissoc st :pending)) (render!))
    st))

(defn- greetd-event [{:keys [a text extra]}]
  [:greetd {:kind (get [:success :error :auth-message :lost] a :lost) :subtype extra :text text}])

(def ^:private keysym->key
  "The keys the greeter acts on, by xkb keysym, so any keyboard's keymap
  (a virtual one's too) names them right."
  {0xff0d "enter" 0xff8d "enter" 0xff08 "backspace" 0xff1b "escape" 0xff09 "tab"
   0xfe20 "tab" 0xff52 "up" 0xff54 "down"})

(defn key-event
  "The greeter's key from an overlay-key event's fields: segel.keys' decoding,
  then xkb's keysym (ID), UTF-8 (TEXT), layout name (EXTRA) and Caps Lock bit."
  [id a b text extra]
  (let [k (keys/decode-overlay-key a b)]
    (cond-> (assoc k :text text :layout extra :caps? (not= 0 (bit-and b 0x10000)))
      (pos? id) (assoc :key (or (keysym->key id) (when (#{0x75 0x55} id) "u"))))))

(defn handle-event!
  "Turn one segel event into a greeter event."
  [{:keys [kind id a b text extra]}]
  (case kind
    :overlay-key (let [k (key-event id a b text extra)]
                   (when (:pressed? k) (dispatch! [:key k])))
    :greetd (dispatch! (greetd-event {:a a :text text :extra extra}))
    :ui-click (when-let [c ({1 :session 2 :poweroff 3 :reboot 4 :user} id)]
                (if (= c :user)
                  (dispatch! [:key {:key "tab"}])
                  (dispatch! [:click c])))
    nil))

(defn status-now
  "Clock and battery now, and Wi-Fi as the last poll left it."
  []
  (merge (clock (java.time.LocalDateTime/now))
         {:battery (read-battery (:battery @cfg))
          :wifi (try (parse-wifi (slurp (wifi-file))) (catch Exception _ nil))}))

(defn- poll-wifi! []
  (when-let [cmd (:wifi-command @cfg)]
    (core/spawn-detached! ["sh" "-c" (str cmd " > " (wifi-file) ".tmp && mv " (wifi-file) ".tmp " (wifi-file))])))

(defn init!
  "Set up the greeter for config map C: wallpaper, keyboard grab, greetd, state."
  [c]
  (reset! cfg c)
  (when-let [wp (:wallpaper c)] (core/load-wallpaper! wp))
  (core/set-overlay-grab! true)
  (core/greetd-connect!)
  (reset! state (assoc (initial-state c (read-sessions c) (read-last c) (now)) :status (status-now)))
  (render!)
  @state)

(defn main
  "Run the greeter with the config at PATH until greetd has a session to
  start (exit 0) or segel is told to quit. Prints `segel-greeter: ready`
  once the first frame is drawn, for the launcher's watchdog."
  [path]
  (init! (load-config path))
  (poll-wifi!)
  (loop [tick 0 ready? false]
    (when (core/running?)
      (doseq [ev (core/step! 250)]
        (handle-event! ev))
      (when-not ready?
        (println "segel-greeter: ready")
        (flush))
      (let [t (now)]
        (when (zero? (mod tick 4))
          (when-not (core/greetd-connected?) (core/greetd-connect!))
          (dispatch! [:status (status-now)]))
        (when (zero? (mod tick 120)) (poll-wifi!))
        (dispatch! [:tick nil]))
      (recur (inc tick) true))))
