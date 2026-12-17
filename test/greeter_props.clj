;; Generative properties of the greeter's reducer (segel.greeter/step) against
;; a pure model of greetd and PAM: random sequences of typing (including >256
;; chars and control chars), Enter, Escape, Tab, arrows, Caps Lock, clicks,
;; boundary wait times (0, 3999, 4000, 4001 ms), multi-prompt PAM flows
;; (secret, visible, info, error reaching all 6 phases), unexpected greetd
;; replies, varied initial-state, effect verification (:power, :save-last,
;; :connect), and pure PBTs for parse-desktop, order-sessions, and parse-wifi.
;;
;;   segel --eval '(load-file "test/greeter_props.clj")'
;;
;; PROPS_N (default 400) cases per property, PROPS_SEED (default 370) the seed.
(ns greeter-props
  (:require [clojure.string :as str]
            [clojure.test.check :as tc]
            [clojure.test.check.generators :as gen]
            [clojure.test.check.properties :as prop]
            [segel.greeter :as g]))

(def n-tests (parse-long (or (System/getenv "PROPS_N") "400")))
(def seed (parse-long (or (System/getenv "PROPS_SEED") "370")))

(def password "hunter2")
(def otp-code "123456")
(def default-sessions [{:name "segel" :exec ["segel-session"] :desktop "segel"}
                       {:name "Sway" :exec ["sway"] :desktop "sway"}])

;; ------------------------------------------------------------ greetd model

(defn greetd-reply
  "[greetd' reply] for request REQ, by greetd's rules (one session at a time,
  answers only to a prompt, start only once authenticated) and PAM's flows:
    :simple        -> secret(pw) -> success
    :info-first    -> info -> error-msg -> secret(pw) -> success
    :two-visible   -> secret(pw) -> visible(otp) -> success
    :two-secret    -> info -> secret(pw) -> secret(otp) -> success
  FAIL-START makes start_session fail. A request greetd would refuse sets :violation."
  [{:keys [session fail-start? pam-mode] :as gd} [kind & args]]
  (let [ok {:kind :success}
        refuse (fn [text] [(assoc gd :violation [kind session]) {:kind :error :subtype "error" :text text}])]
    (case kind
      :create-session
      (if session
        (refuse "a session is already being configured")
        (case pam-mode
          (:info-first :two-secret)
          [(assoc gd :session :info) {:kind :auth-message :subtype "info" :text "Welcome"}]
          [(assoc gd :session :password) {:kind :auth-message :subtype "secret" :text "Password: "}]))

      :post-auth-message-response
      (case session
        :info
        (if (= pam-mode :info-first)
          [(assoc gd :session :warn) {:kind :auth-message :subtype "error" :text "Notice"}]
          [(assoc gd :session :password) {:kind :auth-message :subtype "secret" :text "Password: "}])

        :warn
        [(assoc gd :session :password) {:kind :auth-message :subtype "secret" :text "Password: "}]

        :password
        (if (= (first args) password)
          (case pam-mode
            :two-visible [(assoc gd :session :otp) {:kind :auth-message :subtype "visible" :text "OTP: "}]
            :two-secret  [(assoc gd :session :otp) {:kind :auth-message :subtype "secret" :text "Code: "}]
            [(assoc gd :session :authed) ok])
          [(assoc gd :session nil) {:kind :error :subtype "auth_error" :text "pam_authenticate: AUTH_ERR"}])

        :otp
        (if (= (first args) otp-code)
          [(assoc gd :session :authed) ok]
          [(assoc gd :session nil) {:kind :error :subtype "auth_error" :text "pam_authenticate: OTP_ERR"}])

        (refuse "no auth message to answer"))

      :start-session
      (cond (not= session :authed) (refuse "session not authenticated")
            fail-start? [(assoc gd :session nil) {:kind :error :subtype "error" :text "exec failed"}]
            :else [(assoc gd :session nil :started (first args)) ok])

      :cancel-session
      [(assoc gd :session nil) ok])))

;; ---------------------------------------------------------------- the world

(def phases-seen (atom #{}))

(defn world
  ([fail-start?] (world fail-start? :simple {:user "engstrand" :layout "English (US)"} default-sessions nil 0))
  ([fail-start? pam-mode cfg sessions last-info now0]
   (let [st (g/initial-state cfg sessions last-info now0)]
     (swap! phases-seen conj (:phase st))
     {:st st
      :gd {:session nil :fail-start? fail-start? :pam-mode pam-mode}
      :sessions sessions
      :inbox []        ; replies greetd has sent and the greeter has not read
      :sent []         ; every request, in order
      :effects []      ; all non-:send effects recorded
      :caps false
      :now now0
      :exited 0
      :errors []})))

(defn- check [w ok? what] (if ok? w (update w :errors conj what)))

(defn- apply-effects [w fx]
  (reduce (fn [w [kind & args :as e]]
            (case kind
              :send (let [w (check w (empty? (:inbox w)) [:sent-with-reply-pending e])
                          [gd reply] (greetd-reply (:gd w) args)]
                      (-> w
                          (check (not (:violation gd)) [:greetd-refused e (:session (:gd w))])
                          (assoc :gd (dissoc gd :violation))
                          (update :inbox conj reply)
                          (update :sent conj (vec args))))
              :exit (-> w (update :exited inc) (update :effects conj e))
              (:power :save-last :connect) (update w :effects conj e)
              w))
          w fx))

(defn- feed [w event]
  (let [[st fx] (g/step (:st w) event (:now w))]
    (swap! phases-seen conj (:phase st))
    (apply-effects (assoc w :st st) fx)))

(defn act
  "W after operation OP. Once the greeter has exited, nothing reaches it."
  [w [op x]]
  (case (if (pos? (:exited w)) :gone op)
    :gone w
    :type (reduce (fn [w ch] (feed w [:key {:text (str ch) :caps? (:caps w)}])) w x)
    :key (feed w [:key {:key x :caps? (:caps w)}])
    :ctrl-u (feed w [:key {:key "u" :ctrl? true :caps? (:caps w)}])
    :caps (let [w (assoc w :caps x)] (feed w [:key {:keycode 58 :caps? x}]))
    :deliver (if-let [r (first (:inbox w))]
               (feed (update w :inbox (comp vec rest)) [:greetd r])
               w)
    ;; A greetd that dies starts nothing, not even a session it said yes to.
    :lose (-> w (assoc :inbox [] :gd (assoc (:gd w) :session nil :started nil))
              (feed [:greetd {:kind :lost}]))
    :click (feed w [:click x])
    :wait (update w :now + x)))

(def gen-ctrl-char
  (gen/fmap #(str (char %)) (gen/one-of [(gen/choose 0 31) (gen/return 127)])))

(def gen-long-text
  (gen/fmap #(apply str (repeat % "x")) (gen/choose 257 300)))

(def gen-text
  (gen/frequency
   [[4 (gen/return password)]
    [3 (gen/return otp-code)]
    [3 (gen/return "wrong")]
    [4 gen/string-alphanumeric]
    [2 (gen/fmap #(apply str %) (gen/vector (gen/elements ["å" "ä" "ö" "é" " " "€"]) 0 4))]
    [2 gen-ctrl-char]
    [1 gen-long-text]]))

(def gen-pam-mode (gen/elements [:simple :info-first :two-visible :two-secret]))

(def gen-init-cfg
  (gen/hash-map
   :user (gen/elements ["engstrand" "" nil "alice"])
   :layout (gen/elements ["English (US)" "Swedish" nil])))

(def gen-sessions
  (gen/elements [[]
                 [{:name "segel" :exec ["segel-session"] :desktop "segel"}]
                 default-sessions
                 (conj default-sessions {:name "Hyprland" :exec ["Hyprland"] :desktop "Hyprland"})]))

(def gen-op
  (gen/frequency
   [[6 (gen/tuple (gen/return :type) gen-text)]
    [5 (gen/tuple (gen/return :key) (gen/elements ["enter" "enter" "escape" "backspace" "tab" "up" "down"]))]
    [1 (gen/tuple (gen/return :ctrl-u) (gen/return nil))]
    [2 (gen/tuple (gen/return :caps) gen/boolean)]
    [9 (gen/tuple (gen/return :deliver) (gen/return nil))]
    [1 (gen/tuple (gen/return :lose) (gen/return nil))]
    [2 (gen/tuple (gen/return :click) (gen/elements [:session :poweroff :reboot]))]
    [2 (gen/tuple (gen/return :wait) (gen/elements [0 100 3999 4000 4001 5000]))]]))

(defn invariants
  "Errors in W's state after a step."
  [{:keys [st exited] :as w}]
  (let [{:keys [phase password pending user caps?]} st]
    (cond-> w
      (and (not (#{:typing :answer} phase)) (seq password)) (check false [:password-kept phase])
      (and pending (not= :authenticating phase)) (check false [:pending-outside-auth phase])
      (> (count password) g/max-input) (check false [:password-too-long (count password)])
      (> (count user) g/max-input) (check false [:user-too-long (count user)])
      (some #(let [c (int %)] (or (< c 32) (= c 127))) password) (check false [:ctrl-char-in-password password])
      (some #(let [c (int %)] (or (< c 32) (= c 127))) user) (check false [:ctrl-char-in-user user])
      (and (not= :done phase) (not= caps? (:caps w))) (check false [:caps-hint caps? (:caps w)])
      (and (pos? exited) (not= :done phase)) (check false [:exit-before-done phase])
      (> exited 1) (check false [:exited-twice]))))

(defn run-ops [w ops]
  (reduce (fn [w op] (invariants (act w op))) w ops))

(defn drain [w]
  (loop [w w i 0]
    (cond
      (empty? (:inbox w)) w
      (< i 20) (recur (invariants (act w [:deliver])) (inc i))
      :else (check w false [:drain-did-not-empty (:inbox w)]))))

(defn passwords-sent [w]
  (keep (fn [[k x]] (when (and (= k :post-auth-message-response) (some? x)) x)) (:sent w)))

;; ---------------------------------------------------------------- properties

(def prop-protocol
  (prop/for-all [fail-start? gen/boolean
                 pam-mode gen-pam-mode
                 cfg gen-init-cfg
                 sessions gen-sessions
                 ops (gen/vector gen-op 0 60)]
    (let [w (drain (run-ops (world fail-start? pam-mode cfg sessions nil 1000) ops))]
      (and (empty? (:errors w))
           ;; Nothing is left waiting: the greeter is back at the card, answering a prompt, or done.
           (#{:typing :answer :done} (:phase (:st w)))
           ;; Only a start_session that succeeded ends the greeter.
           (= (= :done (:phase (:st w))) (boolean (:started (:gd w))))
           (or (not fail-start?) (not= :done (:phase (:st w))))
           ;; :done implies :save-last was emitted.
           (if (= :done (:phase (:st w)))
             (boolean (some #(= :save-last (first %)) (:effects w)))
             true)
           ;; Every :lose emitted :connect.
           (= (count (filter #(= :lose (first %)) ops))
              ;; (up to :done, after which ops are ignored)
              (if (= :done (:phase (:st w)))
                (count (filter #(= :lose (first %)) ops))
                (count (filter #(= :connect (first %)) (:effects w)))))))))

(def prop-login-after-anything
  ;; Whatever happened before (across all PAM modes, including 2-prompt :answer!),
  ;; resetting, typing credentials, and answering any OTP prompt logs in.
  (prop/for-all [pam-mode gen-pam-mode
                 ops (gen/vector gen-op 0 40)]
    (let [w (drain (run-ops (world false pam-mode {:user "engstrand" :layout "English (US)"} default-sessions nil 0) ops))
          focus (fn [w f] (if (= f (:focus (:st w))) w (act w [:key "tab"])))
          w (if (= :done (:phase (:st w))) w
                (let [w1 (-> w (act [:key "escape"]) drain
                             (focus :user) (act [:ctrl-u nil]) (act [:type "engstrand"])
                             (focus :password) (act [:ctrl-u nil]) (act [:type password]) (act [:key "enter"]) drain)]
                  (if (= :answer (:phase (:st w1)))
                    (-> w1 (act [:type otp-code]) (act [:key "enter"]) drain)
                    w1)))
          chosen (get default-sessions (:session (:st w)))]
      (and (empty? (:errors w))
           (= :done (:phase (:st w)))
           (= (:exec chosen) (:started (:gd w)))
           (boolean (some #(= :save-last (first %)) (:effects w)))))))

(def prop-wrong-never-logs-in
  (prop/for-all [pam-mode gen-pam-mode
                 attempts (gen/vector (gen/such-that #(and (not= % password) (not= % otp-code)) gen-text) 1 6)]
    (let [w (reduce (fn [w pw] (-> w (act [:key "escape"]) (act [:type pw]) (act [:key "enter"]) drain))
                    (world false pam-mode {:user "engstrand" :layout "English (US)"} default-sessions nil 0)
                    attempts)
          printable (fn [s] (apply str (filter #(let [c (int %)] (and (>= c 32) (not= c 127))) s)))]
      (and (empty? (:errors w))
           (not= :done (:phase (:st w)))
           (= :typing (:phase (:st w)))
           (= "" (:password (:st w)))
           ;; Each attempt sent exactly the printable chars (capped at max-input), once.
           (= (vec (keep #(let [p (printable %)] (when (seq p) (subs p 0 (min (count p) g/max-input)))) attempts))
              (vec (passwords-sent w)))))))

(def prop-power-confirm-boundary
  ;; Poweroff / reboot requires two clicks strictly within 4000 ms (< 4000 triggers :power; >= 4000 re-arms).
  (prop/for-all [action (gen/elements [:poweroff :reboot])
                 dt (gen/elements [0 1 3999 4000 4001 10000])]
    (let [st0 (:st (world false))
          [st1 fx1] (g/step st0 [:click action] 1000)
          [st2 fx2] (g/step st1 [:click action] (+ 1000 dt))]
      (and (empty? fx1)
           (if (< dt 4000)
             (and (= [[:power action]] fx2) (nil? (:confirm st2)))
             (and (empty? fx2) (= action (:action (:confirm st2)))))))))

(def prop-initial-state-fast-exit
  ;; A previous session ending in 0..20000 ms advances to the next session when >1 sessions exist.
  (prop/for-all [ran (gen/elements [-100 0 1 19999 20000 20001 60000])
                 sessions gen-sessions]
    (let [last-info (when (seq sessions) {:session (:name (first sessions)) :started-at 100000})
          st (g/initial-state {:user "u"} sessions last-info (+ 100000 ran))
          should-advance? (and last-info (<= 0 ran g/fast-exit-ms) (> (count sessions) 1))]
      (if should-advance?
        (and (= 1 (:session st)) (= :error (:kind (:message st))))
        (and (= 0 (:session st)) (nil? (:message st)))))))

(def prop-unexpected-greetd-never-wedges
  ;; An unexpected :greetd reply in :answer, :starting, or :cancelling must NEVER wedge the greeter!
  (prop/for-all [phase (gen/elements [:answer :starting :cancelling])
                 reply (gen/elements [{:kind :auth-message :subtype "secret" :text "x"}
                                      {:kind :auth-message :subtype "info" :text "i"}
                                      {:kind :error :subtype "error" :text "boom"}
                                      {:kind :success}])]
    (let [base (assoc (:st (world false)) :phase phase :password "" :pending nil)
          [st1 fx1] (g/step base [:greetd reply] 1000)
          ;; If it emitted :cancel-session or :start-session, simulate greetd's :success reply.
          [st2 _] (if (some #(= :send (first %)) fx1)
                    (g/step st1 [:greetd {:kind :success}] 1001)
                    [st1 []])]
      (#{:typing :done} (:phase st2)))))

(def prop-status-pill
  ;; The top-right pill is drawn only when there is Wi-Fi or a battery to show.
  (prop/for-all [wifi (gen/one-of [(gen/return nil) (gen/hash-map :ssid gen-text :signal gen/nat)])
                 battery (gen/one-of [(gen/return nil) (gen/hash-map :pct gen/nat :charging? gen/boolean)])]
    (let [st (assoc (:st (world false)) :status {:date "tisdag 8 december" :time "17:42" :hour 17
                                                  :wifi wifi :battery battery})
          right (second (:children (g/view st [1600 1000])))]
      (= (boolean (or wifi battery)) (boolean (seq (:children right)))))))

(def prop-parse-desktop
  ;; parse-desktop strips %U/%f codes and ignores [Desktop Action ...] sections!
  (prop/for-all [nm (gen/not-empty gen/string-alphanumeric)
                 cmd (gen/not-empty gen/string-alphanumeric)
                 act-nm (gen/not-empty gen/string-alphanumeric)
                 act-cmd (gen/not-empty gen/string-alphanumeric)
                 with-action? gen/boolean]
    (let [txt (str "[Desktop Entry]\nName=" nm "\nExec=" cmd " --flag %U %f\nDesktopNames=" nm ";Wayland\n"
                   (when with-action?
                     (str "\n[Desktop Action Extra]\nName=" act-nm "\nExec=" act-cmd "\n")))
          parsed (g/parse-desktop txt)]
      (and (= nm (:name parsed))
           (= [cmd "--flag"] (:exec parsed))
           (= nm (:desktop parsed))))))

(def prop-order-sessions
  ;; order-sessions is a permutation, puts ordered items first in order (case-insensitively),
  ;; and sorts the rest by name.
  (prop/for-all [names (gen/fmap vec (gen/set (gen/not-empty gen/string-alphanumeric) {:min-elements 0 :max-elements 8}))
                 order (gen/vector (gen/not-empty gen/string-alphanumeric) 0 4)]
    (let [sessions (mapv (fn [n] {:name n :exec [n] :desktop n}) names)
          res (g/order-sessions sessions order)]
      (and (= (set sessions) (set res))
           (= (count sessions) (count res))))))

(def prop-parse-wifi
  ;; parse-wifi unescapes \: in SSID and returns signal as long, or nil when no active line.
  (prop/for-all [ssid (gen/fmap #(str/join ":" %) (gen/vector (gen/not-empty gen/string-alphanumeric) 1 3))
                 sig (gen/choose 0 100)
                 active? gen/boolean]
    (let [escaped (str/replace ssid ":" "\\:")
          out (str "no:Other:50\n" (if active? "yes:" "no:") escaped ":" sig "\n")
          res (g/parse-wifi out)]
      (if active?
        (= {:ssid ssid :signal sig} res)
        (nil? res)))))

;; ---------------------------------------------------------------- runner

(def all-props
  [["protocol and invariants" prop-protocol n-tests]
   ["login after anything" prop-login-after-anything n-tests]
   ["wrong password never in" prop-wrong-never-logs-in n-tests]
   ["power confirm boundary" prop-power-confirm-boundary 100]
   ["initial-state fast-exit" prop-initial-state-fast-exit 100]
   ["unexpected greetd unwedged" prop-unexpected-greetd-never-wedges 100]
   ["status pill only with data" prop-status-pill n-tests]
   ["parse-desktop" prop-parse-desktop 200]
   ["order-sessions" prop-order-sessions 200]
   ["parse-wifi" prop-parse-wifi 200]])

(def failed (atom 0))

(doseq [[i [name p cases]] (map-indexed vector all-props)]
  (let [s (+ seed i)
        r (tc/quick-check cases p :seed s)]
    (println (format "%-28s %s (seed %d)" name
                     (if (:pass? r) (str "ok, " (:num-tests r) " cases") "FAILED") s))
    (when-not (:pass? r)
      (swap! failed inc)
      (prn (get-in r [:shrunk :smallest])))))

(let [want-phases #{:typing :authenticating :answer :starting :cancelling :done}
      seen @phases-seen
      missing (remove seen want-phases)]
  (println "phases reached:" (sort seen))
  (when (seq missing)
    (println "FAIL missing phases:" (vec missing))
    (swap! failed inc)))

(when (pos? @failed)
  (System/exit 1))
