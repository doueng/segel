#!/usr/bin/env snabb
;; segel on vkms, a virtual DRM/KMS card: dmabuf feedback, direct scanout and
;; overlay-plane frames on real atomic KMS, without touching the panel.
;;
;; For now it fails when a vkms card exists: the native session takes the first
;; card with a connector and reads none of the WLR_* variables below, so the run
;; would take the panel. What follows the failure is the test to bring back once
;; the session can be given a card.
;;
;; Finds the vkms card (/sys/class/drm/cardN under /sys/devices/faux/vkms),
;; reads its planes with drm_info when it is on PATH, and runs
;; segel --drm-eval test/vkms_e2e.clj on it with
;;   WLR_BACKENDS=drm WLR_DRM_DEVICES=/dev/dri/cardN  only that card, no input
;;   WLR_RENDER_DRM_DEVICE=<GPU render node>         render on the GPU, scan out on vkms
;;   LIBSEAT_BACKEND=noop                             open() the card; no logind, no VT
;; The first process to open a card with no DRM master becomes its master, so
;; this needs read and write access to the card (group video) and nothing else
;; holding it. Keep the card off seat0 (a udev rule setting ID_SEAT), or the
;; logged-in compositor opens it on hotplug and holds it.
;;
;; Without a vkms card it prints SKIPPED and how to load one, and exits 0.
;; Load it with: sudo modprobe vkms enable_overlay=1 enable_cursor=0 enable_writeback=0
;; (a primary plane, eight overlay planes and no cursor plane, as the Apple DCP has a
;; primary, one overlay and no cursor plane).
;;
;; Env: SEGEL_BIN (build/segel), DMABUF_CLIENT (build/dmabuf_client),
;;      SEGEL_RENDER_NODE (the first render node), VKMS_REQUIRED=1 fails instead of skipping.
(require '[babashka.fs :as fs]
         '[babashka.process :as p]
         '[cheshire.core :as json]
         '[clojure.string :as str])

(def load-hint
  "sudo modprobe vkms enable_overlay=1 enable_cursor=0 enable_writeback=0")

(def outer-session-vars
  "What would tie the test segel to the session it runs in."
  ["WAYLAND_DISPLAY" "DISPLAY" "SEGEL_SOCKET" "HYPRLAND_INSTANCE_SIGNATURE" "SWAYSOCK"])

(defn skip! [why]
  (if (= "1" (System/getenv "VKMS_REQUIRED"))
    (do (println "FAILED:" why) (System/exit 1))
    (do (println "SKIPPED:" why) (System/exit 0))))

(defn vkms-card []
  (->> (fs/glob "/sys/class/drm" "card[0-9]*")
       (filter #(re-matches #"card\d+" (str (fs/file-name %))))
       (filter #(str/includes? (str (fs/real-path %)) "/faux/vkms/"))
       (map #(str "/dev/dri/" (fs/file-name %)))
       sort first))

(defn param [k]
  (let [f (str "/sys/module/vkms/parameters/" k)]
    (when (fs/exists? f) (str/trim (slurp f)))))

(defn render-node []
  (or (System/getenv "SEGEL_RENDER_NODE")
      (->> (fs/glob "/dev/dri" "renderD*") (map str) sort first)))

(defn planes
  "The card's planes from drm_info -j as [{:type :formats :modifiers}], or nil
  without drm_info."
  [card]
  (when (fs/which "drm_info")
    (let [{:keys [exit out err]} (p/shell {:out :string :err :string :continue true} "drm_info" "-j" card)]
      (if-not (zero? exit)
        (do (println "INFO drm_info failed:" (str/trim err)) nil)
        (for [pl (:planes (get (json/parse-string out true) (keyword card)))
              :let [{t :type in :IN_FORMATS} (:properties pl)]]
          {:type (some #(when (= (:value t) (:value %)) (:name %)) (:spec t))
           :formats (:formats pl)
           :modifiers (map :modifier (:data in))})))))

(defn video-cmd
  "A shell command that plays a looping H.264 clip with mpv --vo=dmabuf-wayland
  --hwdec=vaapi (NV12 dma-bufs in a subsurface), or nil without mpv, ffmpeg or
  a V4L2 decoder. Unscaled, since vkms planes cannot scale (the DCP's can).
  VKMS_VIDEO_CMD overrides it."
  [tmp]
  (or (System/getenv "VKMS_VIDEO_CMD")
      (when (and (fs/exists? "/dev/video0") (fs/which "guix"))
        (let [clip (str tmp "/clip.mp4")
              ff (p/shell {:out :string :err :string :continue true}
                          "guix" "shell" "ffmpeg" "--" "ffmpeg" "-y" "-loglevel" "error" "-f" "lavfi"
                          "-i" "testsrc2=size=640x352:rate=30:duration=4" "-c:v" "libx264" "-pix_fmt" "yuv420p" clip)]
          (when (zero? (:exit ff))
            (str "exec guix shell mpv -- mpv --no-config --really-quiet --vo=dmabuf-wayland --hwdec=vaapi --video-unscaled=yes --loop=inf " clip))))))

(let [card (vkms-card)]
  (when-not card
    (skip! (str "no vkms card. It needs a kernel with CONFIG_DRM_VKMS=m; then load it with: " load-hint)))
  (when-not (and (fs/readable? card) (fs/writable? card))
    (skip! (str "cannot open " card " read-write; join the video group")))
  (let [node (render-node)
        overlay? (= "Y" (param "enable_overlay"))
        cursor? (= "Y" (param "enable_cursor"))
        segel (or (System/getenv "SEGEL_BIN") "build/segel")
        client (or (System/getenv "DMABUF_CLIENT") "build/dmabuf_client")
        tmp (str (fs/create-temp-dir {:prefix "segel-vkms-"}))
        pls (planes card)
        primary-mods (seq (:modifiers (first (filter #(= "Primary" (:type %)) pls))))]
    (when-not node (skip! "no GPU render node under /dev/dri"))
    (println "FAILED: segel cannot be pointed at one DRM card yet, so" card "goes untested")
    (System/exit 1)
    (println "INFO vkms card" card "render node" node
             "enable_overlay" (param "enable_overlay") "enable_cursor" (param "enable_cursor"))
    (when-let [pls (seq pls)]
      (println "INFO planes:" (str/join ", " (map #(str (:type %) " " (count (:formats %)) " formats, modifiers " (pr-str (vec (:modifiers %)))) pls)))
      (let [types (frequencies (map :type pls))]
        (when-not (= 1 (get types "Primary"))
          (println "FAILED: vkms should have one primary plane, drm_info shows" types)
          (System/exit 1))
        (when (and overlay? (not (get types "Overlay")))
          (println "FAILED: enable_overlay=Y but drm_info shows no overlay plane:" types)
          (System/exit 1))))
    (let [env {"WLR_BACKENDS" "drm"
               "WLR_DRM_DEVICES" card
               "WLR_RENDER_DRM_DEVICE" node
               "LIBSEAT_BACKEND" "noop"
               "XDG_CONFIG_HOME" (str tmp "/config")
               "XDG_STATE_HOME" (str tmp "/state")
               "DBUS_SESSION_BUS_ADDRESS" (str "unix:path=" tmp "/no-bus")
               "SEGEL_DMABUF_CLIENT" client
               "VKMS_OVERLAY" (if (and overlay? (not cursor?)) "1" "0")
               "VKMS_PRIMARY_MODIFIERS" (some->> primary-mods (map #(format "0x%x" %)) (str/join ","))
               "VKMS_VIDEO_CMD" (video-cmd tmp)}
          res @(p/process [segel "--drm-eval" "(load-file \"test/vkms_e2e.clj\")"]
                          {:out :inherit :err :inherit
                           :env (merge (apply dissoc (into {} (System/getenv)) outer-session-vars)
                                       (into {} (remove (comp nil? val) env)))})]
      (fs/delete-tree tmp)
      (System/exit (:exit res)))))
