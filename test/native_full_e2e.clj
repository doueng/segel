(load-file "test/fixtures.clj")

(ns native-full-e2e
  "End-to-end check of the C-lib-free segel (-Dbackend=native_full), run inside
  `segel --headless-eval`: segel.main/init-runtime! has run on NativeCompositor.
  A real Wayland client maps an xdg_toplevel with an xdg_toplevel_tag; map,
  layout, focus and close go through segel.core/step!; `segel ctl` answers over
  IPC; a frame renders to a screenshot. Prints NATIVE-FULL-E2E OK on success."
  (:require [babashka.process :as p]
            [babashka.fs :as fs]
            [clojure.string :as str]
            [segel.core :as core]
            [segel.main :as vm]
            [segel.state :as state]))

(defn assert! [ok msg]
  (when-not ok (throw (ex-info (str "NATIVE-FULL-E2E FAILED: " msg) {})))
  (println "  ok:" msg))

(defn pump-until! [pred timeout-ms]
  (let [deadline (+ (System/currentTimeMillis) timeout-ms)]
    (loop []
      (doseq [ev (core/step! 5)] (vm/handle-event! ev))
      (or (pred) (if (< (System/currentTimeMillis) deadline) (recur) false)))))

(def client-bin (or (System/getenv "SEGEL_SCENE_CLIENT") "build/scene_client"))
(def segel-bin (or (System/getenv "SEGEL_BIN") "build/segel"))
(def shot (or (System/getenv "NATIVE_FULL_SHOT") "/tmp/segel-native-full.ppm"))
(def env {"WAYLAND_DISPLAY" (core/socket-name) "SEGEL_SOCKET" (core/ipc-path)})

(defn spawn! [app-id title color tag]
  (p/process [client-bin app-id title color]
             {:extra-env (cond-> env tag (assoc "SCENE_TAG" tag)) :in :pipe :out :discard :err :inherit}))

(defn ctl! [expr]
  (let [proc (p/process [segel-bin "ctl" expr] {:extra-env env :out :string :err :string})]
    (assert! (pump-until! #(not (.isAlive (:proc proc))) 3000) (str "segel ctl " expr " returns"))
    (let [res @proc]
      (assert! (zero? (:exit res)) (str "segel ctl exit 0 " (:err res)))
      (str/trim (:out res)))))

(defn color-share
  "Share of a 16 px grid of the PPM at PATH within 24 per channel of RGB."
  [path [r g b]]
  (let [bs (fs/read-all-bytes path)
        [_ w h :as hdr] (re-find #"^P6\s+(\d+)\s+(\d+)\s+255\s" (String. bs 0 32 "ISO-8859-1"))
        w (parse-long w) h (parse-long h) off (count (first hdr))
        near (fn [i c] (<= (Math/abs (- (bit-and (aget bs i) 0xff) c)) 24))
        pts (for [y (range 0 h 16) x (range 0 w 16)] (+ off (* 3 (+ x (* y w)))))]
    (/ (double (count (filter #(and (near % r) (near (inc %) g) (near (+ 2 %) b)) pts))) (count pts))))

(defn by-title [t] (some #(when (= t (:title %)) %) (vm/windows)))

(defn rgb-at
  "The [r g b] of physical pixel (X, Y) in the PPM at PATH."
  [path x y]
  (let [bs (fs/read-all-bytes path)
        [hdr w] (re-find #"^P6\s+(\d+)\s+\d+\s+255\s" (String. bs 0 32 "ISO-8859-1"))
        i (+ (count hdr) (* 3 (+ x (* y (parse-long w)))))]
    (mapv #(bit-and (aget bs (+ i %)) 0xff) [0 1 2])))

(defn u32le [bs i]
  (reduce (fn [acc k] (bit-or acc (bit-shift-left (bit-and (aget bs (+ i k)) 0xff) (* 8 k)))) 0 (range 4)))

(defn theme-cursor
  "The XCursor theme's default pointer as segel loads it (T596): XCURSOR_THEME
  (else Adwaita) at XCURSOR_SIZE (else 20) x SCALE physical px, the image of
  the nearest nominal size, as {:w :h :hot [x y] :argb fn}, or nil without one."
  [scale]
  (let [home (System/getenv "HOME")
        dirs (if-let [p (System/getenv "XCURSOR_PATH")]
               (str/split p #":")
               [(str home "/.local/share/icons") (str home "/.icons") "/usr/share/icons" "/usr/share/pixmaps" "/run/current-system/profile/share/icons"])
        themes (distinct [(or (System/getenv "XCURSOR_THEME") "Adwaita") "Adwaita"])
        size (or (some-> (System/getenv "XCURSOR_SIZE") parse-long) 20)
        target (Math/round (* size (double scale)))
        file (first (for [t themes d dirs :let [f (str d "/" t "/cursors/default")] :when (fs/exists? f)] f))]
    (when file
      (let [bs (fs/read-all-bytes file)
            imgs (for [i (range (u32le bs 12)) :let [o (+ 16 (* i 12))] :when (= 0xfffd0002 (u32le bs o))]
                   {:nominal (u32le bs (+ o 4)) :pos (u32le bs (+ o 8))})
            best (apply min-key #(Math/abs (- (:nominal %) target)) imgs)
            {:keys [pos]} (first (filter #(= (:nominal best) (:nominal %)) imgs))
            w (u32le bs (+ pos 16))]
        {:w w :h (u32le bs (+ pos 20)) :hot [(u32le bs (+ pos 24)) (u32le bs (+ pos 28))]
         :argb (fn [x y] (u32le bs (+ pos 36 (* 4 (+ x (* y w))))))}))))

(println "native_full e2e: WAYLAND_DISPLAY" (core/socket-name) "SEGEL_SOCKET" (core/ipc-path))
(assert! (not (str/blank? (core/socket-name))) "Wayland socket is listening")
(assert! (not (str/blank? (core/ipc-path))) "IPC socket is listening")

(let [a (spawn! "dev.engstrand.RexPane" "pane-a" "89b4fa" "kaj-pane-7")
      b (spawn! "google-chrome" "pane-b" "f38ba8" nil)]
  (try
    (assert! (pump-until! #(and (by-title "pane-a") (by-title "pane-b")) 5000)
             "two xdg_toplevels map through step! as :window-map")
    (assert! (pump-until! #(= "kaj-pane-7" (:tag (by-title "pane-a"))) 2000)
             (str "xdg_toplevel_tag reaches the window: " (pr-str (:tag (by-title "pane-a")))))
    (let [wa (:id (by-title "pane-a")) wb (:id (by-title "pane-b"))]
      (pump-until! #(pos? (:barriers (vm/perf))) 1000)
      (let [rects (into {} (for [w (:windows (state/solve-active @vm/wm))] [(:id w) (select-keys w [:x :y :w :h])]))]
        (println "  layout:" (pr-str rects))
        (assert! (and (pos? (:w (get rects wa) 0)) (pos? (:w (get rects wb) 0)) (not= (get rects wa) (get rects wb)))
                 "layout tiles the two windows side by side"))
      (vm/focus! wa)
      (pump-until! (constantly false) 100)
      (assert! (= wa (vm/focused)) "focus! focuses pane-a")
      (vm/focus! wb)
      (pump-until! (constantly false) 100)
      (assert! (= wb (vm/focused)) "focus! focuses pane-b")
      (assert! (= "2" (ctl! "(count (segel.main/windows))")) "segel ctl counts 2 windows")
      (assert! (str/includes? (ctl! "(mapv :tag (segel.main/windows))") "kaj-pane-7") "segel ctl sees the tag")
      (core/screenshot! shot)
      (assert! (core/render-now!) "render-now! renders a frame")
      (pump-until! (constantly false) 100)
      (println "  pixel hash" (core/last-pixel-hash))
      (let [blue (color-share shot [0x89 0xb4 0xfa]) pink (color-share shot [0xf3 0x8b 0xa8])]
        (assert! (and (> blue 0.2) (> pink 0.2))
                 (format "the frame shows both clients' pixels (blue %.2f, pink %.2f of the output)" blue pink)))
      (let [h0 (core/last-pixel-hash)]
        (vm/open-palette!)
        (core/screenshot! (str/replace shot #"\.ppm$" "-palette.ppm"))
        (assert! (core/render-now!) "render-now! renders the launcher overlay")
        (assert! (not= h0 (core/last-pixel-hash)) "the launcher overlay (UI tree) changes the frame")
        (vm/close-overlays!)
        (pump-until! (constantly false) 50))
      ;; T593: segel draws the pointer (no cursor plane, no client cursor),
      ;; gone where it left. T596: it is the XCursor theme's default pointer at
      ;; XCURSOR_SIZE, as wlroots segel showed it, its hotspot at the cursor:
      ;; an opaque dark (fill) and light (outline) pixel of the theme's image.
      (let [{:keys [x y w h]} (get (into {} (for [w (:windows (state/solve-active @vm/wm))] [(:id w) w])) wa)
            [_ _ s] (core/output-size)
            theme (theme-cursor s)
            _ (assert! (some? theme) "the XCursor theme's default pointer is installed")
            px (fn [lx ly] [(Math/round (* lx s)) (Math/round (* ly s))])
            [cx cy] [(+ x (quot w 2)) (+ y (quot h 2))]
            [tx ty] (px cx cy)
            opaque (fn [pred] (first (for [iy (range (:h theme)) ix (range (:w theme))
                                           :let [p ((:argb theme) ix iy)]
                                           :when (and (= 0xff (bit-shift-right p 24)) (pred (bit-and p 0xff)))]
                                       [ix iy])))
            at (fn [[ix iy]] [(+ tx (- ix (first (:hot theme)))) (+ ty (- iy (second (:hot theme))))])
            tip (at (opaque #(< % 0x40)))
            body (at (opaque #(> % 0xc0)))
            ptr-shot (str/replace shot #"\.ppm$" "-pointer.ppm")
            shoot! (fn [] (core/screenshot! ptr-shot) (core/render-now!) (pump-until! (constantly false) 50))]
        (core/inject-pointer! (double cx) (double cy))
        (shoot!)
        (let [ci (first (:cursors (core/cursor-info)))]
          (assert! (:visible ci) "cursor-info: the pointer is visible")
          (assert! (= [(:w theme) (:h theme)] [(:w ci) (:h ci)])
                   (str "the pointer is the theme's " (:w theme) "x" (:h theme) " image at XCURSOR_SIZE (cursor-info " (:w ci) "x" (:h ci) ")")))
        (assert! (every? #(< % 0x40) (apply rgb-at ptr-shot tip)) (str "the pointer's dark fill is drawn where the theme has it: " (apply rgb-at ptr-shot tip)))
        (assert! (every? #(> % 0xc0) (apply rgb-at ptr-shot body)) (str "the pointer's light outline is drawn where the theme has it: " (apply rgb-at ptr-shot body)))
        (core/inject-pointer! (double (+ cx 60)) (double (+ cy 60)))
        (shoot!)
        (let [c (apply rgb-at ptr-shot body)]
          (assert! (every? true? (map #(<= (Math/abs (- %1 %2)) 24) c [0x89 0xb4 0xfa])) (str "the pointer's old place shows pane-a again (partial redraw): " c))))
      (vm/close-focused!)
      (assert! (pump-until! #(nil? (by-title "pane-b")) 3000) "close-focused! closes pane-b; unmap comes back through step!")
      (assert! (= 1 (count (vm/windows))) "one window left"))
    (finally
      (p/destroy-tree a)
      (p/destroy-tree b))))

;; spawn-detached! (pure-syscall execvp): a $PATH name, a script without #!
;; (run by /bin/sh, as execvp does) and a missing command.
(let [dir (str (fs/create-temp-dir)) script (str dir "/noshebang") out (str dir "/out")]
  (spit script (str "echo ran \"$1\" > " out "\n"))
  (fs/set-posix-file-permissions script "rwx------")
  (assert! (true? (core/spawn-detached! ["touch" (str dir "/touched")])) "spawn-detached! finds a command on $PATH")
  (assert! (true? (core/spawn-detached! [script "x"])) "spawn-detached! starts a script without #!")
  (assert! (= "command not found" (core/spawn-detached! ["no-such-command-native-full"])) "spawn-detached! reports a missing command")
  (let [deadline (+ (System/currentTimeMillis) 3000)]
    (while (and (< (System/currentTimeMillis) deadline) (not (and (fs/exists? (str dir "/touched")) (fs/exists? out))))
      (Thread/sleep 20)))
  (assert! (fs/exists? (str dir "/touched")) "the $PATH command ran")
  (assert! (= "ran x" (some-> out (#(when (fs/exists? %) (str/trim (slurp %)))))) "/bin/sh ran the script with its argument"))

(println "NATIVE-FULL-E2E OK")
