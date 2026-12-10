#!/usr/bin/env snabb
;; A stand-in for greetd for the greeter tests (test/greeter_e2e.bb): it
;; serves greetd's IPC (u32 native-endian length + JSON) on FAKE_GREETD_SOCK
;; with greetd's rules for one session at a time, and PAM's for one user:
;;
;;   create_session        -> auth_message secret "Password: " (an error while a
;;                            session is already being set up)
;;   post_auth_message_response
;;                         -> success for FAKE_PASSWORD (default hunter2), else
;;                            error auth_error after FAKE_AUTH_DELAY_MS (300),
;;                            as pam_faildelay holds a wrong password back;
;;                            with FAKE_EXTRA_PROMPT, a right password is asked
;;                            that prompt next and wants FAKE_EXTRA_ANSWER
;;   start_session         -> success, or error when FAKE_FAIL_START=1 or the
;;                            user is not authenticated yet
;;   cancel_session        -> success
;;
;; Every request goes to FAKE_GREETD_LOG as one EDN line {:t ms :req {...}};
;; a request out of order also logs :violation. A response is written whole
;; only after the request is read whole. FAKE_GREETD_PID gets the pid.
(import '[java.net UnixDomainSocketAddress StandardProtocolFamily]
        '[java.nio.channels ServerSocketChannel SocketChannel]
        '[java.nio ByteBuffer ByteOrder])
(require '[babashka.fs :as fs] '[cheshire.core :as json])

(def env #(or (System/getenv %1) %2))
(def sock (env "FAKE_GREETD_SOCK" "/tmp/fake-greetd.sock"))
(def log-file (env "FAKE_GREETD_LOG" "/tmp/fake-greetd.log"))
(def password (env "FAKE_PASSWORD" "hunter2"))
(def delay-ms (parse-long (env "FAKE_AUTH_DELAY_MS" "300")))
(def extra-prompt (System/getenv "FAKE_EXTRA_PROMPT"))
(def extra-answer (env "FAKE_EXTRA_ANSWER" ""))
(def fail-start? (= "1" (System/getenv "FAKE_FAIL_START")))

(defn log! [m] (spit log-file (str (pr-str (assoc m :t (System/currentTimeMillis))) "\n") :append true))

(defn read-full [^SocketChannel ch n]
  (let [buf (.order (ByteBuffer/allocate n) (ByteOrder/nativeOrder))]
    (loop []
      (when (.hasRemaining buf)
        (when (neg? (.read ch buf)) (throw (ex-info "eof" {})))
        (recur)))
    (.flip buf)
    buf))

(defn read-msg [ch]
  (let [n (.getInt (read-full ch 4))
        b (read-full ch n)
        bytes (byte-array n)]
    (.get b bytes)
    (json/parse-string (String. bytes "UTF-8") true)))

(defn write-msg [^SocketChannel ch m]
  (let [bytes (.getBytes (json/generate-string m) "UTF-8")
        buf (.order (ByteBuffer/allocate (+ 4 (count bytes))) (ByteOrder/nativeOrder))]
    (.putInt buf (count bytes))
    (.put buf bytes)
    (.flip buf)
    (while (.hasRemaining buf) (.write ch buf))))

(defn auth-error [] {:type "error" :error_type "auth_error" :description "pam_authenticate: AUTH_ERR"})
(defn err [d] {:type "error" :error_type "error" :description d})
(defn secret [prompt] {:type "auth_message" :auth_message_type "secret" :auth_message prompt})

(defn answer
  "[next-session reply] for REQ in SESSION (nil, :password, :extra or :authed)."
  [session {:keys [type response]}]
  (case type
    "create_session" (if session
                       [session (err "a session is already being configured") :violation]
                       [:password (secret "Password: ")])
    "post_auth_message_response"
    (case session
      :password (if (= response password)
                  (if extra-prompt [:extra (secret extra-prompt)] [:authed {:type "success"}])
                  (do (Thread/sleep delay-ms) [nil (auth-error)]))
      :extra (if (= response extra-answer) [:authed {:type "success"}] [nil (auth-error)])
      [session (err "no auth message to answer") :violation])
    "start_session" (cond (not= session :authed) [session (err "session not authenticated") :violation]
                          fail-start? [nil (err "session command failed: exec: not found")]
                          :else [nil {:type "success"}])
    "cancel_session" [nil {:type "success"}]
    [session (err (str "unknown request " type)) :violation]))

(defn serve [^SocketChannel ch]
  (loop [session nil]
    (let [req (try (read-msg ch) (catch Exception _ nil))]
      (when req
        (let [[session' reply violation] (answer session req)]
          (log! (cond-> {:req (cond-> req (:response req) (assoc :response (:response req)))}
                  violation (assoc :violation true)))
          (write-msg ch reply)
          (recur session'))))))

(fs/delete-if-exists sock)
(when-let [p (System/getenv "FAKE_GREETD_PID")] (spit p (str (.pid (java.lang.ProcessHandle/current)))))
(let [server (ServerSocketChannel/open StandardProtocolFamily/UNIX)]
  (.bind server (UnixDomainSocketAddress/of sock))
  (log! {:listening sock})
  (loop []
    (let [ch (.accept server)]
      (log! {:connected true})
      (serve ch)
      (.close ch)
      (log! {:disconnected true})
      (recur))))
