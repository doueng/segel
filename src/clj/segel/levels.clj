;; Volume and brightness levels as the system reports them, for the OSD.
;; The hardware keys change a level, then read the result back and show it,
;; so the pill always says what `wpctl get-volume @DEFAULT_AUDIO_SINK@` or
;; the backlight says, clamped to 0-100%. Both calls run synchronously,
;; about 10 ms each, so the reading is never older than the change.
(ns segel.levels
  (:require [babashka.fs :as fs]
            [babashka.process :as p]
            [clojure.string :as str]))

(def volume-step "5%")
(def brightness-step "5%")

(defn clamp-percent [n]
  (when n (long (min 100 (max 0 n)))))

(defn- run
  "Output of CMD, or nil when it fails or can't start."
  [& cmd]
  (let [r (try (apply p/shell {:out :string :err :string :continue true} (map str cmd))
               (catch Exception _ nil))]
    (when (and r (zero? (:exit r)))
      (:out r))))

(defn parse-wpctl-volume
  "{:percent :muted?} from `wpctl get-volume` output such as
  \"Volume: 0.55 [MUTED]\", the percent clamped to 0-100, or nil."
  [text]
  (when-let [[_ level] (and text (re-find #"Volume:\s+([0-9.]+)" text))]
    (when-let [v (parse-double level)]
      {:percent (clamp-percent (Math/round (* 100.0 v)))
       :muted? (str/includes? text "[MUTED]")})))

(defn parse-brightnessctl
  "Percent from `brightnessctl -m` output (device,class,value,percent%,max)."
  [text]
  (when-let [[_ pct] (and text (re-find #"(?m)^[^,]*,backlight,[^,]*,([0-9]+)%" text))]
    (clamp-percent (parse-long pct))))

(defn backlight-percent
  "Percent of the first backlight under DIR (default /sys/class/backlight,
  or $SEGEL_BACKLIGHT_DIR), from brightness / max_brightness, or nil."
  ([] (backlight-percent (or (System/getenv "SEGEL_BACKLIGHT_DIR") "/sys/class/backlight")))
  ([dir]
   (some (fn [d]
           (let [read-n #(try (parse-long (str/trim (slurp (str d "/" %)))) (catch Exception _ nil))
                 cur (read-n "brightness")
                 mx (read-n "max_brightness")]
             (when (and cur mx (pos? mx))
               (clamp-percent (Math/round (/ (* 100.0 cur) mx))))))
         (try (sort (map str (fs/list-dir dir))) (catch Exception _ nil)))))

(defn volume-icon
  "The OSD's volume icon for PERCENT, which segel.ui draws: :volume-muted when
  muted or at 0, then :volume-low up to a third, :volume-medium up to two
  thirds and :volume-high above."
  [percent muted?]
  (let [pct (or (clamp-percent percent) 0)]
    (cond (or muted? (zero? pct)) :volume-muted
          (<= pct 33) :volume-low
          (<= pct 66) :volume-medium
          :else :volume-high)))

(defn brightness-icon
  "The OSD's brightness icon for PERCENT, which segel.ui draws:
  :brightness-low up to half, :brightness-high above."
  [percent]
  (if (<= (or (clamp-percent percent) 0) 50) :brightness-low :brightness-high))

(defn sink-volume []
  (parse-wpctl-volume (run "wpctl" "get-volume" "@DEFAULT_AUDIO_SINK@")))

(defn volume!
  "Run `wpctl ARGS`, then pass the sink's level as it now is to SHOW
  (show-osd!'s label percent muted?). Returns the level, or nil when wpctl
  can't report one, and then shows nothing."
  [show & args]
  (apply run "wpctl" args)
  (when-let [{:keys [percent muted?] :as level} (sink-volume)]
    (show (volume-icon percent muted?) percent muted?)
    level))

(defn volume-up! [show]
  (volume! show "set-volume" "-l" "1.0" "@DEFAULT_AUDIO_SINK@" (str volume-step "+")))

(defn volume-down! [show]
  (volume! show "set-volume" "@DEFAULT_AUDIO_SINK@" (str volume-step "-")))

(defn mute-toggle! [show]
  (volume! show "set-mute" "@DEFAULT_AUDIO_SINK@" "toggle"))

(defn brightness!
  "Run `brightnessctl -m set STEP` and pass the level it reports to SHOW,
  or, when it reports none, the backlight's own. Returns the percent."
  [show step]
  (when-let [pct (or (parse-brightnessctl (run "brightnessctl" "-m" "set" step))
                     (backlight-percent))]
    (show (brightness-icon pct) pct false)
    pct))

(defn brightness-up! [show] (brightness! show (str "+" brightness-step)))
(defn brightness-down! [show] (brightness! show (str brightness-step "-")))
