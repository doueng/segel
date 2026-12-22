#!/bin/sh
# Prints wl_event_since.zig, made from the XML of every protocol segel speaks:
#   src/native/wl_event_since.sh > /tmp/since.zig && mv /tmp/since.zig src/native/wl_event_since.zig
# Needs zig, pkg-config and the protocol packages (check.sh's environment, whose
# gate 1a fails when the checked-in copy is stale).
set -e
cd "$(dirname "$0")/../.."
wl=$(pkg-config --variable=pkgdatadir wayland-scanner)
wp=$(pkg-config --variable=pkgdatadir wayland-protocols)
wlr=$(pkg-config --variable=pkgdatadir wlr-protocols)
xml=$(mktemp)
trap 'rm -f "$xml"' EXIT
cat "$wl/wayland.xml" \
  "$wp/stable/linux-dmabuf/linux-dmabuf-v1.xml" \
  "$wp/stable/presentation-time/presentation-time.xml" \
  "$wp/stable/viewporter/viewporter.xml" \
  "$wp/stable/xdg-shell/xdg-shell.xml" \
  "$wp/staging/cursor-shape/cursor-shape-v1.xml" \
  "$wp/staging/ext-data-control/ext-data-control-v1.xml" \
  "$wp/staging/ext-foreign-toplevel-list/ext-foreign-toplevel-list-v1.xml" \
  "$wp/staging/ext-idle-notify/ext-idle-notify-v1.xml" \
  "$wp/staging/ext-session-lock/ext-session-lock-v1.xml" \
  "$wp/staging/fractional-scale/fractional-scale-v1.xml" \
  "$wp/staging/linux-drm-syncobj/linux-drm-syncobj-v1.xml" \
  "$wp/staging/xdg-activation/xdg-activation-v1.xml" \
  "$wp/staging/xdg-system-bell/xdg-system-bell-v1.xml" \
  "$wp/staging/xdg-toplevel-tag/xdg-toplevel-tag-v1.xml" \
  "$wp/unstable/idle-inhibit/idle-inhibit-unstable-v1.xml" \
  "$wp/unstable/keyboard-shortcuts-inhibit/keyboard-shortcuts-inhibit-unstable-v1.xml" \
  "$wp/unstable/pointer-constraints/pointer-constraints-unstable-v1.xml" \
  "$wp/unstable/pointer-gestures/pointer-gestures-unstable-v1.xml" \
  "$wp/unstable/primary-selection/primary-selection-unstable-v1.xml" \
  "$wp/unstable/relative-pointer/relative-pointer-unstable-v1.xml" \
  "$wp/unstable/xdg-decoration/xdg-decoration-unstable-v1.xml" \
  "$wp/unstable/xdg-output/xdg-output-unstable-v1.xml" \
  "$wlr/unstable/wlr-data-control-unstable-v1.xml" \
  "$wlr/unstable/wlr-foreign-toplevel-management-unstable-v1.xml" \
  "$wlr/unstable/wlr-screencopy-unstable-v1.xml" \
  "$wlr/unstable/wlr-virtual-pointer-unstable-v1.xml" \
  protocols/*.xml > "$xml"
zig run src/native/wl_event_since_gen.zig < "$xml"
