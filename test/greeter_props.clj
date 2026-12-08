;; Generative properties of the greeter's reducer (segel.greeter/step) against
;; a pure model of greetd and PAM: random sequences of typing, Enter, Escape,
;; Tab, arrows, Caps Lock, clicks, the passage of time, greetd replies arriving
;; late, and greetd restarting. test.check shrinks a failure to a minimal list.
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
(def sessions [{:name "segel" :exec ["segel-session"] :desktop "segel"}
               {:name "Sway" :exec ["sway"] :desktop "sway"}])

;; ------------------------------------------------------------ greetd model

(defn greetd-reply
  "[greetd' reply] for request REQ, by greetd's rules (one session at a time,
  answers only to a prompt, start only once authenticated) and PAM's (one
  secret prompt; FAIL-START makes start_session fail). A request greetd
  would refuse sets :violation."
  [{:keys [session fail-start?] :as gd} [kind & args]]
  (let [ok {:kind :success}
        refuse (fn [text] [(assoc gd :violation [kind session]) {:kind :error :subtype "error" :text text}])]
    (case kind
      :create-session (if session
                        (refuse "a session is already being configured")
                        [(assoc gd :session :password) {:kind :auth-message :subtype "secret" :text "Password: "}])
      :post-auth-message-response
      (if (= session :password)
        (if (= (first args) password)
          [(assoc gd :session :authed) ok]
          [(assoc gd :session nil) {:kind :error :subtype "auth_error" :text "pam_authenticate: AUTH_ERR"}])
        (refuse "no auth message to answer"))
      :start-session (cond (not= session :authed) (refuse "session not authenticated")
                           fail-start? [(assoc gd :session nil) {:kind :error :subtype "error" :text "exec failed"}]
                           :else [(assoc gd :session nil :started (first args)) ok])
      :cancel-session [(assoc gd :session nil) ok])))

;; ---------------------------------------------------------------- the world

(defn world [fail-start?]
  {:st (g/initial-state {:user "engstrand" :layout "English (US)"} sessions nil 0)
   :gd {:session nil :fail-start? fail-start?}
   :inbox []        ; replies greetd has sent and the greeter has not read
   :sent []         ; every request, in order
   :caps false
   :now 0
   :exited 0
   :errors []})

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
              :exit (update w :exited inc)
              w))
          w fx))

(defn- feed [w event]
  (let [[st fx] (g/step (:st w) event (:now w))]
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

(def gen-text (gen/one-of [(gen/return password) (gen/return "wrong") gen/string-alphanumeric
                          (gen/fmap #(apply str %) (gen/vector (gen/elements ["å" "ä" "ö" "é" " " "€"]) 0 4))]))

(def gen-op
  (gen/frequency
   [[6 (gen/tuple (gen/return :type) gen-text)]
    [5 (gen/tuple (gen/return :key) (gen/elements ["enter" "enter" "escape" "backspace" "tab" "up" "down"]))]
    [1 (gen/tuple (gen/return :ctrl-u) (gen/return nil))]
    [2 (gen/tuple (gen/return :caps) gen/boolean)]
    [8 (gen/tuple (gen/return :deliver) (gen/return nil))]
    [1 (gen/tuple (gen/return :lose) (gen/return nil))]
    [1 (gen/tuple (gen/return :click) (gen/elements [:session :poweroff :reboot]))]
    [1 (gen/tuple (gen/return :wait) (gen/elements [100 3000 5000]))]]))

(defn invariants
  "Errors in W's state after a step."
  [{:keys [st exited] :as w}]
  (let [{:keys [phase password pending user caps?]} st]
    (cond-> w
      (and (not (#{:typing :answer} phase)) (seq password)) (check false [:password-kept phase])
      (and pending (not= :authenticating phase)) (check false [:pending-outside-auth phase])
      (> (count password) g/max-input) (check false [:password-too-long (count password)])
      (> (count user) g/max-input) (check false [:user-too-long (count user)])
      (and (not= :done phase) (not= caps? (:caps w))) (check false [:caps-hint caps? (:caps w)])
      (and (pos? exited) (not= :done phase)) (check false [:exit-before-done phase])
      (> exited 1) (check false [:exited-twice]))))

(defn run-ops [w ops]
  (reduce (fn [w op] (invariants (act w op))) w ops))

(defn drain [w]
  (loop [w w i 0]
    (if (and (seq (:inbox w)) (< i 20)) (recur (invariants (act w [:deliver])) (inc i)) w)))

(defn passwords-sent [w]
  (keep (fn [[k x]] (when (= k :post-auth-message-response) x)) (:sent w)))

;; ---------------------------------------------------------------- properties

(def prop-protocol
  (prop/for-all [fail-start? gen/boolean ops (gen/vector gen-op 0 60)]
    (let [w (drain (run-ops (world fail-start?) ops))]
      (and (empty? (:errors w))
           ;; Nothing is left waiting: the greeter is back at the card or done.
           (#{:typing :answer :done} (:phase (:st w)))
           ;; Only a start_session that succeeded ends the greeter.
           (= (= :done (:phase (:st w))) (boolean (:started (:gd w))))
           (or (not fail-start?) (not= :done (:phase (:st w))))))))

(def prop-login-after-anything
  ;; Whatever happened before, clearing the field, typing the right password
  ;; and pressing Enter logs in and starts the chosen session.
  (prop/for-all [ops (gen/vector gen-op 0 40)]
    (let [w (drain (run-ops (world false) ops))
          focus (fn [w f] (if (= f (:focus (:st w))) w (act w [:key "tab"])))
          w (if (= :done (:phase (:st w))) w
                (-> w (act [:key "escape"]) drain
                    (focus :user) (act [:ctrl-u nil]) (act [:type "engstrand"])
                    (focus :password) (act [:ctrl-u nil]) (act [:type password]) (act [:key "enter"]) drain))
          chosen (get sessions (:session (:st w)))]
      (and (empty? (:errors w))
           (= :done (:phase (:st w)))
           (= (:exec chosen) (:started (:gd w)))))))

(def prop-wrong-never-logs-in
  (prop/for-all [attempts (gen/vector (gen/such-that #(not= % password) gen-text) 1 6)]
    (let [w (reduce (fn [w pw] (-> w (act [:key "escape"]) (act [:type pw]) (act [:key "enter"]) drain))
                    (world false) attempts)]
      (and (empty? (:errors w))
           (not= :done (:phase (:st w)))
           (= :typing (:phase (:st w)))
           (= "" (:password (:st w)))
           ;; Each attempt sent exactly what was typed (capped), once.
           (= (vec (keep #(when (seq %) (subs % 0 (min (count %) g/max-input))) attempts))
              (vec (passwords-sent w)))))))

(def prop-status-pill
  ;; The top-right pill is drawn only when there is Wi-Fi or a battery to show.
  (prop/for-all [wifi (gen/one-of [(gen/return nil) (gen/hash-map :ssid gen-text :signal gen/nat)])
                 battery (gen/one-of [(gen/return nil) (gen/hash-map :pct gen/nat :charging? gen/boolean)])]
    (let [st (assoc (:st (world false)) :status {:date "tisdag 8 december" :time "17:42" :hour 17
                                                  :wifi wifi :battery battery})
          right (second (:children (g/view st [1600 1000])))]
      (= (boolean (or wifi battery)) (boolean (seq (:children right)))))))

(defn- report [name r]
  (println (format "%-28s %s" name (if (:pass? r) (str "ok, " (:num-tests r) " cases") "FAILED")))
  (when-not (:pass? r)
    (prn (get-in r [:shrunk :smallest]))
    (System/exit 1)))

(report "protocol and invariants" (tc/quick-check n-tests prop-protocol :seed seed))
(report "login after anything" (tc/quick-check n-tests prop-login-after-anything :seed seed))
(report "wrong password never in" (tc/quick-check n-tests prop-wrong-never-logs-in :seed seed))
(report "status pill only with data" (tc/quick-check n-tests prop-status-pill :seed seed))
