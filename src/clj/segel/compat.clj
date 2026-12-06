(ns segel.compat
  "Drop-in hyprctl JSON compatibility helpers so existing scripts in ~/guix
  (winhint, mux-tab, varv-popup, palette, stale) keep working during migration."
  (:require [cheshire.core :as json]
            [segel.state :as state]))

(defn hypr-clients [st]
  (let [solved (state/solve-active st)
        rect-by-id (into {} (map (juxt :id identity) (:windows solved)))
        tab-groups (reduce (fn [acc tb]
                             (reduce #(assoc %1 %2 (:members tb)) acc (:members tb)))
                           {} (:tab-bars solved))]
    (mapv (fn [{:keys [id class title ws floating]}]
            (let [r (get rect-by-id id)]
              {:address (format "0x%x" id)
               :mapped true
               :hidden (nil? r)
               :at [(or (:x r) 0) (or (:y r) 0)]
               :size [(or (:w r) 0) (or (:h r) 0)]
               :workspace {:id ws :name (str ws)}
               :floating (boolean floating)
               :fullscreen (if (= id (get-in st [:ws-fullscreen ws])) 1 0)
               :monitor 0
               :focusHistoryID (if (= id (:focused st)) 0 1)
               :class class
               :title title
               :grouped (mapv #(format "0x%x" %) (get tab-groups id []))}))
          (vals (:windows st)))))

(defn hypr-activewindow [st]
  (if-let [w (get-in st [:windows (:focused st)])]
    (let [solved (state/solve-active st)
          r (some #(when (= (:id %) (:id w)) %) (:windows solved))]
      {:address (format "0x%x" (:id w))
       :class (:class w)
       :title (:title w)
       :workspace {:id (:ws w) :name (str (:ws w))}
       :at [(or (:x r) 0) (or (:y r) 0)]
       :size [(or (:w r) 0) (or (:h r) 0)]})
    {}))

(defn hypr-activeworkspace [st]
  (let [ws (:active-ws st)]
    {:id ws :name (str ws) :monitor "eDP-1"
     :windows (count (get-in st [:ws-order ws] []))}))

(defn hypr-monitors
  ([output-info] (hypr-monitors nil output-info))
  ([st [vw vh scale]]
   (let [ws (or (:active-ws st) 1)]
     [{:id 0 :name "eDP-1"
       :x 0 :y 0
       :width (long (Math/round (* vw scale)))
       :height (long (Math/round (* vh scale)))
       :refreshRate 60.0 :scale scale :focused true
       :activeWorkspace {:id ws :name (str ws)}}])))

(defn hyprctl-json
  "Answer `hyprctl -j <cmd>` directly from live segel state."
  [st output-info cmd]
  (json/generate-string
   (case cmd
     "clients"         (hypr-clients st)
     "activewindow"    (hypr-activewindow st)
     "activeworkspace" (hypr-activeworkspace st)
     "monitors"        (hypr-monitors st output-info)
     "layers"          {}
     {})))
