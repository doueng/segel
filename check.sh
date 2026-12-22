#!/usr/bin/env bash
# segel verification gates:
#   0. No test waits on a deadline of its own (test/patience.clj) or writes to a fixed
#      /tmp path (test/scratch.clj)
#   1. Zig unit & invariant tests (key router, atomic barrier, direct scanout, flexbox UI,
#      60 real ChromiumOS touchpad logs on the M1 pad, as recorded and mutated: bounded
#      deltas, every button released, scrolls and gestures closed, a clean slide after),
#      then that each checked-in Malm module (src/**/*_malm.zig) is what malm emit-module
#      makes of its .malm, that Z3 finds no counterexample in the verified ones (zig
#      build malm-verify), then the microbenchmarks' allocation check (bench/main.zig),
#      then glslangValidator on every GLSL ES shader the Malm modules emit (zig build glsl-check)
#   2. ReleaseSafe build with appended pre-booted snabb core image, then the Guix recipe
#      itself (guix build -f guix.scm: baseline aarch64-linux-gnu.<glibc>, vendored PCRE2,
#      SQLite and zlib, Mesa its only library, sources as guix.scm selects them, the
#      deps/snabb checkout), so green means make switch can build segel
#   3. Clojure unit & integration tests (layout, Kaj tabs, rules, SQLite FTS5, hyprctl compat)
#   4. Quint formal model check (2,000 traces x 40 steps, all safety invariants)
#   5. Headless real-Wayland E2E (3 real xdg-shell SHM clients, 2560x1600@1.6, screenshots,
#      Command Palette < 2 ms, hold-to-talk, leader trie, segel ctl IPC, perf & RSS)
#   6. Session regressions on a private D-Bus (test/session_repro.sh): Chrome-style early
#      decoration/maximize, late pointer, spawn child exit, late and lost session bus
#   7. Day-in-the-life smoothness (test/smooth_e2e.clj): opening windows, workspace and
#      Kaj tab switches, leader/palette/hints, title churn, hidden animation, fullscreen
#      requests, hotplug; gates on stretched frames, stray keys, focus and layout churn
#   8. Proportions at 2560x1600 @ 1.6 (test/aspect_e2e.bb): the wallpaper covers the panel
#      as Dusk's :fit :cover does under Hyprland, and a fractional-scale client's circle
#      stays a circle, shown 1:1
#   9. Touchpad gestures and taps (test/gesture_e2e.bb): a real client under the pointer
#      gets zwp_pointer_gestures_v1 pinch, swipe and hold, as Chrome takes pinch to zoom,
#      and tap clicks (two fingers right by default, :lrm; :lmr; tap off)
#  10. Layout properties (test/layout_props.clj): xmonad-style generative invariants and
#      laws over the pure model (segel.state, segel.layout), shrunk to minimal command lists;
#      the drop-down terminal (test/dropdown_props.clj): down means focused, top-aligned
#      at :drop-height, over fullscreen, focus back to the window it came down over
#  11. Tiling latency (test/tiling_e2e.clj): map-to-tiled and close-to-retiled budgets with
#      fast, Ghostty-, Chrome-speed and stuck clients, the screen checked against the model,
#      no redundant configures, workspace, float and fullscreen requests over the IPC socket
#  12. OSD levels (test/osd_e2e.bb): the default volume and brightness keys show the level
#      wpctl reports on a private PipeWire with a dummy sink (and a fake backlight),
#      clamped to 0-100%, Off when muted, in one pill
#  13. Colour emoji in notifications (test/emoji_e2e.bb): emoji fall back to the colour
#      emoji face, ZWJ sequences and keycaps shape to one glyph, plain text stays plain
#  13b. Tab titles stay in their pills (test/tabbar_e2e.bb): titles far longer than a
#      pill, with wide CJK and combining characters, end in an ellipsis inside it and
#      draw nothing over the next pill, whose label stays whole
#  13c. The HUD (test/hud_e2e.bb): open-hud! draws at once and starts its feed with
#      --gen N, hud-update! takes the open generation's pushes (a section in place) and
#      answers false to an older one or after a close; Esc, its chord or another
#      overlay closes it, other keys go to :on-key
#  14. segel under netem (test/netem): Hegel properties drive a headless segel through an
#      impaired link to its Wayland and control sockets, 2 cases each, plus every repro.
#      SEGEL_NETEM_CASES=N runs N cases per property instead (a long run)
#  15. Right-click menus from the touchpad (test/popup_e2e.bb): a two-finger tap, a
#      two-finger press (clickfinger) and a scroll then tap open a real client's
#      xdg_popup menu, which segel configures, draws and sends frames; a click on it
#      picks, a click elsewhere or a focus change dismisses it; every press has its
#      release and no popup grab outlives its menu
#  16. Layer-shell surfaces (test/layer_e2e.bb): slurp's full-screen overlay is
#      configured, drawn over the screen and gone after, and a drag reaches it,
#      so it prints the region, and to a later picker that took an earlier one's
#      client slot and surface id (SKIPPED without slurp);
#      Escape reaches slurp, which holds the keyboard
#  17. Unified memory (test/unified_mem_e2e.clj): smart-gaps direct scanout, partial
#      damage tracking, suspended hidden windows and wallpaper CPU buffer cleanup
#  18. Real KMS on vkms (test/vkms_e2e.bb): a fullscreen dma-buf client gets scanout
#      dmabuf feedback in the card's modifiers, is scanned out directly, and its cursor
#      goes on the overlay plane; skipped, saying how to load vkms, without a vkms card.
#      With one it fails for now: the native backend composes every frame, with no
#      direct scanout, scanout feedback tranche or overlay plane yet
#  19. Popup properties (test/popup_props.clj): random xdg_popup trees from
#      test/positioner_client.c on random positioners and parents, grabbing or not, are
#      configured and mapped, placed as the positioner and its constraint adjustments
#      allow (reactive ones again when their window moves), drawn above their parents and
#      other windows, with random subsurfaces drawn above or below their parent, and
#      dismissed by closing, a focus change, a click outside or their window unmapping,
#      leaving no popup or grab; every visible surface's own redraw gets its frame
#      callback and a presented (not discarded) wp_presentation feedback
#  20. Real Chrome menus and bubbles (test/chrome_popup_e2e.bb): the Google Chrome
#      flatpak's three-dot menu, a submenu, right-click menus and a <select> list are
#      configured, mapped, on the output and drawn, and Escape, an outside click or a pick
#      closes them; its bubbles (subsurfaces: bookmark star, site info, profile menu,
#      omnibox dropdown, download bubble) are drawn and Escape closes them; skipped
#      without the flatpak
#  20b. Chrome's fullscreen notice (test/chrome_fullscreen_e2e.bb): a page fullscreened
#      by a click shows 'To exit full screen, press Esc', which segel draws and presents,
#      and Chrome hides it within 7 s while the window stays fullscreen (T396); skipped
#      without the flatpak
#  21. Greeter properties (test/greeter_props.clj): segel.greeter's reducer against a
#      pure model of greetd and PAM over random typing, Enter, Escape, Caps Lock, late
#      replies and greetd restarts: one request in flight, greetd never refuses one, the
#      password is never kept once sent, the right password always logs in, a wrong one never
#  22. Greeter end to end (test/greeter_e2e.bb): segel --greeter --headless against
#      test/fake_greetd.bb, typed into with wtype and seen with grim: wrong then right
#      password, Caps Lock, 256-character cap, UTF-8, a 44-key burst, a session that cannot
#      start, the fallback after segel exits at once, greetd restarting, and keypress-to-frame
#      time; skipped without wtype or grim
#  23. Live reload and restart (test/reload_e2e.bb): segel reload loads a checkout's
#      segel.* namespaces into a headless segel with live clients, which stay, as do
#      windows and workspace; a namespace that fails to compile is named and changes
#      nothing it did not reach; segel restart ends segel with status 75, which
#      segel-session takes as start-again, and the restarted segel takes back its display
#      name (docs/upgrade.html)
#  24. Outputs and idle (T399): test/presence_props.clj drives real clients
#      (test/presence_client.c) through random windows, workspaces, output
#      hotplug and the lid; every surface (and its subsurface) has entered
#      exactly the outputs it overlaps while shown, with no doubled enter or
#      stray leave. test/idle_mbt.clj replays specs/quint/idle.qnt's traces:
#      ext-idle-notify-v1 idled/resumed and segel's idle inhibition (only
#      inhibitors whose window shows count) agree with the model, tick by tick.
#      test/input_props.clj: under random motion a locked pointer stays put and
#      a confined one stays in its region while relative-pointer motion arrives
#      whole; a persistent lock follows its window; a shortcut inhibitor gets
#      Alt+2 instead of a workspace switch; xdg-system-bell marks a window
#      urgent; wlr-output-power off disables an output and surfaces leave it;
#      both foreign-toplevel lists show windows (activated, on an output) and a
#      taskbar's activate and close reach segel; an activation token from a
#      window the pointer is merely over only marks its target urgent.
#      test/activation_mbt.clj replays specs/quint/activation.qnt's traces:
#      focus and urgency after each focus, hover, token and activate agree.
#  25. Liquid Glass and damage-limited redraws (test/glass_e2e.clj, T403), with
#      real Ghostty windows: every frame of random typing, menus, cards, floats,
#      workspace switches and glass toggles equals a full redraw pixel for pixel;
#      the glass rules (catch-all, Chrome opt-out, per-class map, never
#      fullscreen); the wallpaper blur built once and the floating window's blur
#      reused; the GPU budget (GL_EXT_disjoint_timer_query) and no frame when
#      idle; the rim a light catch at the lit corner that fades along the
#      edges, not a white outline; skipped without ghostty or wtype
#  26. Explicit sync (test/syncobj_e2e.clj, T420): a client that commits a dma-buf
#      with a linux-drm-syncobj-v1 acquire point its GPU has not reached yet
#      (test/syncobj_client.c) is not sampled before the point signals: segel
#      holds the commit and keeps the old buffer up, then shows the finished
#      one. Without it, Vulkan clients such as oilfm showed half-drawn AGX
#      tiles (magenta blocks) while they redrew quickly
#  27. Notification history (test/notify_history_e2e.bb, T428): on a private D-Bus,
#      notify-send's items are kept newest first, a replacement takes its old
#      item's place, forget and clear drop them, and a restarted segel still has
#      them (notifications.edn); Tern's SPC n reads it over segel ctl
# Timing budgets do not gate ./check.sh: a machine loaded by other work misses them
# (T436), so gates 5, 7, 11, 22 and 25 print a miss instead of failing. ./check.sh perf,
# by hand on a quiet machine, runs every gate with SEGEL_PERF=1, which makes them fail:
# the microbenchmarks against bench/baseline.json (zig build perf), Command Palette
# open (5 ms median) and 2560x1600 render p99 (3 ms) in gate 5, late frames and
# layouts that waited out the barrier in gate 7, map-to-tiled and close-to-retiled
# budgets and layout timeouts in gate 11, the greeter's keypress-to-frame median
# (two 60 Hz frames) in gate 22, and glass's GPU budget in gate 25.
# ./check.sh build only builds build/segel (gate 2), as test/netem/run.bb does when missing.
# ./check.sh guix only runs gate 2's Guix recipe build.
set -euo pipefail
cd "$(dirname "$0")"
echo '== snabb only (snabb-only: no Python, no bb)'
# snabb-only comes from ~/guix (desktop/bin); elsewhere this step is skipped.
if command -v snabb-only >/dev/null; then snabb-only; else echo 'SKIPPED: no snabb-only on PATH'; fi


# Never touch the user's live Wayland session or live roder daemon!
unset WAYLAND_DISPLAY SEGEL_SOCKET HYPRLAND_INSTANCE_SIGNATURE SWAYSOCK
export RODER_SOCKET="/tmp/segel-test-roder-$$.sock"
# Nor your ~/.config/segel/init.clj: the gates run on segel's defaults.
export XDG_CONFIG_HOME="/tmp/segel-check-config-$$"

if [ ! -e deps/snabb ] && [ -d ../snabb ]; then
  mkdir -p deps
  ln -sfn "$PWD/../snabb" deps/snabb
fi

# Zig 0.17.1 comes from snabb's zig.scm, since Guix packages Zig only up to 0.16.
GUIX_PKGS=(glslang wayland wayland-protocols wlr-protocols libxkbcommon mesa freetype fontconfig harfbuzz font-google-noto-emoji libjpeg-turbo libdrm dbus libnotify pkg-config pipewire wireplumber)
run_in_env() {
  if command -v guix >/dev/null; then
    guix shell -e "(load \"$PWD/deps/snabb/zig.scm\")" "${GUIX_PKGS[@]}" -- "$@"
  else
    "$@"
  fi
}

export SEGEL_PERF=
if [ "${1:-}" = perf ]; then export SEGEL_PERF=1
elif [ -n "${1:-}" ] && [ "$1" != build ] && [ "$1" != guix ]; then echo 'usage: ./check.sh [perf|build|guix]'; exit 2; fi

if [ "${1:-}" = build ]; then
  run_in_env zig build -p build --release -Dstrip=true
  exit
fi

# The package make switch installs, built as Guix builds it (offloaded when the
# daemon offloads). Unchanged sources hit the store, so a rerun costs seconds.
guix_recipe_build() {
  if command -v guix >/dev/null; then
    guix build -f guix.scm
  else
    echo "SKIPPED: guix not on PATH"
  fi
}

if [ "${1:-}" = guix ]; then
  guix_recipe_build
  exit
fi

# A deadline a test picks for itself passes on a quiet machine and fails on a
# loaded one with no bug present, and the first failure hides every later gate.
echo "== 0. Tests wait through test/patience.clj, not on deadlines of their own"
if grep -nE '\(\+ \((System/(currentTimeMillis|nanoTime)|now|now-ms)\)' test/*.clj test/*.bb | grep -v '^test/patience\.clj:'; then
  echo 'FAIL: wait with segel.patience/until, or pump a fixed time with segel.patience/for-ms'
  exit 1
fi

if grep -nE '"/tmp' test/*.clj test/*_e2e.bb test/fake_greetd.bb; then
  echo 'FAIL: a fixed /tmp path is shared with every other check: use segel.scratch/dir or fs/create-temp-dir'
  exit 1
fi

# Screenshots and logs of the gates; kept when one fails.
OUT=$(mktemp -d /tmp/segel-check-XXXXXX)
trap '[ $? -ne 0 ] || rm -rf "$OUT"' EXIT
export HEADLESS_OUT="$OUT/headless" TABMOTION_OUT="$OUT/tabmotion" GLASS_OUT="$OUT/glass"

echo "== 1. Zig unit & invariant tests"
# The touchpad corpus PBT replays real ChromiumOS touchpad logs (test/corpus)
# rescaled to the M1 pad; test/touch_corpus.bb builds them into .evtrace files.
SEGEL_TOUCH_CORPUS=$(mktemp -d /tmp/segel-touch-corpus-XXXXXX)
export SEGEL_TOUCH_CORPUS
snabb test/touch_corpus.bb build "$SEGEL_TOUCH_CORPUS"
run_in_env zig build test
# test/sim_mutate.sh (about 10 min, by hand) reverts these landed fixes to prove
# the DST catches them; a fix that no longer reverts cleanly would prove nothing.
for m in test/sim_mutants/T*.diff; do
  patch -s -R -p1 --dry-run < "$m" > /dev/null || { echo "$m no longer reverts cleanly: refresh it from the fix"; exit 1; }
done
rm -rf "$SEGEL_TOUCH_CORPUS"

# The version gate's table (wl_server.eventSince) against the protocol XML of
# the packages this environment brings.
echo "== 1a. Event versions match the protocol XML (src/native/wl_event_since.sh)"
run_in_env src/native/wl_event_since.sh | diff -u src/native/wl_event_since.zig - ||
  { echo "FAIL: src/native/wl_event_since.zig is stale; src/native/wl_event_since.sh says how to make it"; exit 1; }

# build.zig's malm_modules: each generated module against a fresh malm
# emit-module of its source (T503). malm is $MALM, else on PATH, else
# ../malm (projects/malm beside segel); without one the gate is skipped.
echo "== 1a. Malm modules match their sources (malm emit-module)"
malm_cmd=${MALM:-$(command -v malm || true)}
[ -z "$malm_cmd" ] && [ -x ../malm/bin/malm ] && malm_cmd=$PWD/../malm/bin/malm
[ -z "$malm_cmd" ] && [ -x "$HOME/projects/malm/bin/malm" ] && malm_cmd=$HOME/projects/malm/bin/malm
if [ -n "$malm_cmd" ]; then
  sed -n 's/^ *\.{ "\(src\/[^"]*\.malm\)", "\(src\/[^"]*\.zig\)" },$/\1 \2/p' build.zig |
    while read -r src gen; do
      fresh=$(mktemp)
      "$malm_cmd" emit-module "$src" -o "$fresh" --rt malm_rt
      if ! diff -u "$gen" "$fresh"; then
        rm -f "$fresh"
        echo "FAIL: $gen is stale; run zig build malm -Dmalm=$malm_cmd"
        exit 1
      fi
      rm -f "$fresh"
      echo "$gen matches $src"
    done
  # build.zig's verified_malm_modules: malm verify fails on a counterexample
  # (an :ensures Z3 refutes, or a cast or overflow trap it can reach).
  echo "== 1b. Malm proofs hold (zig build malm-verify)"
  run_in_env zig build malm-verify -Dmalm="$malm_cmd"
  # Who has the keyboard and where a key goes: their machines' invariants by
  # induction in Z3, and quint and property runs over the same actions.
  echo "== 1b. Seat and router machines hold (malm quint)"
  for m in src/input/seat.malm src/input/router.malm; do
    out=$("$malm_cmd" quint "$m" -I src) || { echo "$out"; exit 1; }
    echo "$out" | tail -n 3
    case $out in *quint:OK*smt-inductive:PROVED*pbt:PASS*) ;; *) echo "FAIL: $m: want quint:OK smt-inductive:PROVED pbt:PASS"; exit 1 ;; esac
  done
else
  echo "SKIPPED: no malm (set MALM, or put projects/malm beside segel)"
fi

# bench/main.zig: the scene's frame path and the key router allocate
# nothing (counts, not times). With perf, on a P-core, no case regresses
# against bench/baseline.json (~1 s). A deliberate change: zig build bench --
# --save-baseline.
echo "== 1b. Microbenchmarks allocate nothing (zig build check-allocations)"
run_in_env zig build check-allocations
if [ -n "$SEGEL_PERF" ]; then
  echo "== 1c. Microbenchmarks against bench/baseline.json (zig build perf)"
  run_in_env zig build perf
fi

# The GLES driver compiles segel's shaders only at its first frame, so a GLSL
# error in a Malm module would pass every gate above; glslangValidator catches
# it here, with no GPU.
echo "== 1d. GLSL ES shaders compile offline (zig build glsl-check)"
run_in_env zig build glsl-check

echo "== 2. ReleaseSafe build + pre-booted core image"
run_in_env zig build -p build --release -Dstrip=true
echo "== 2b. Guix recipe build (guix build -f guix.scm)"
guix_recipe_build

echo "== 2c. C-lib-free segel: gate 2's GPU build and a soft one link no wlroots,"
echo "   wayland-server, libinput, xkbcommon, pixman or libdrm; a tagged client maps, tiles, focuses,"
echo "   answers segel ctl, renders its pixels and the pointer, and closes (test/native_full_e2e.clj);"
echo "   raw evdev scroll/DWT/cursor-visibility/trace-replay + damage-check pass (test/scroll_cursor_e2e.clj);"
echo "   an SGTG v2 producer repaints only its window, nothing idle or hidden (test/sgtg2_damage_e2e.clj);"
echo "   segel-native's render smoke draws Liquid Glass alike on SoftRaster and GLES"
NF_DIR=$(mktemp -d /tmp/segel-native-full-XXXXXX)
run_in_env sh -c '
  set -e
  mkdir -p build
  WP=$(pkg-config --variable=pkgdatadir wayland-protocols)
  gen() { wayland-scanner client-header "$1" "build/$2-client-protocol.h" && wayland-scanner private-code "$1" "build/$2-client-protocol.c"; }
  gen "$WP/stable/xdg-shell/xdg-shell.xml" xdg-shell
  gen $WP/staging/xdg-activation/xdg-activation-v1.xml xdg-activation-v1
  gen $WP/staging/xdg-toplevel-tag/xdg-toplevel-tag-v1.xml xdg-toplevel-tag-v1
  gen "$WP/unstable/pointer-gestures/pointer-gestures-unstable-v1.xml" pointer-gestures-unstable-v1
  gen "$WP/staging/cursor-shape/cursor-shape-v1.xml" cursor-shape-v1
  gen "$WP/unstable/tablet/tablet-unstable-v2.xml" tablet-unstable-v2
  zig cc -O2 -Ibuild test/scene_client.c build/xdg-shell-client-protocol.c build/xdg-activation-v1-client-protocol.c build/xdg-toplevel-tag-v1-client-protocol.c $(pkg-config --cflags --libs wayland-client) -o build/scene_client
  zig build-exe -O ReleaseSafe --dep sgtg2 --dep sys -Mroot=test/sgtg2_mock_inbox.zig -Msgtg2=deps/virke/src/sgtg2.zig -Msys=deps/virke/src/sys.zig -femit-bin=build/sgtg2_mock_inbox
  zig cc -O2 -Ibuild test/pointer_probe.c build/xdg-shell-client-protocol.c build/pointer-gestures-unstable-v1-client-protocol.c build/cursor-shape-v1-client-protocol.c build/tablet-unstable-v2-client-protocol.c $(pkg-config --cflags --libs wayland-client) -o build/pointer_probe
  zig build -p "$1/soft" -Dnative_gpu=false --release=safe
  for gpu in false true; do
    if [ $gpu = true ]; then out=$PWD/build; else out=$1/soft; fi
    if readelf -d "$out/segel" | grep NEEDED | grep -E "wlroots|wayland-server|libinput|xkbcommon|pixman|libdrm"; then
      echo "FAIL: segel (gpu=$gpu) links a library it must not"; exit 1
    fi
    mkdir -p -m 700 "$1/rt-$gpu"
    env -u WAYLAND_DISPLAY XDG_RUNTIME_DIR="$1/rt-$gpu" XDG_STATE_HOME="$1/state-$gpu" SEGEL_SCENE_CLIENT=build/scene_client \
      SEGEL_BIN="$out/segel" NATIVE_FULL_SHOT="$1/frame-$gpu.ppm" \
      "$out/segel" --headless-eval "(load-file \"test/native_full_e2e.clj\")"
    env -u WAYLAND_DISPLAY XDG_RUNTIME_DIR="$1/rt-$gpu" XDG_STATE_HOME="$1/state-$gpu" SEGEL_POINTER_PROBE=build/pointer_probe \
      SEGEL_BIN="$out/segel" \
      "$out/segel" --headless-eval "(load-file \"test/scroll_cursor_e2e.clj\")"
    env -u WAYLAND_DISPLAY XDG_RUNTIME_DIR="$1/rt-$gpu" XDG_STATE_HOME="$1/state-$gpu" SEGEL_SCENE_CLIENT=build/scene_client \
      SEGEL_SGTG2_MOCK=build/sgtg2_mock_inbox \
      "$out/segel" --headless-eval "(load-file \"test/sgtg2_damage_e2e.clj\")"
  done
  # Render smoke with Liquid Glass: the Kawase blur flattens stripes under the pane,
  # the rim lights its top-left, and the GLES pixels match SoftRaster drawing the same list.
  zig build build-native -p "$1/native" -Dnative_gpu=true
  "$1/native/segel-native" --headless-soft
  "$1/native/segel-native" --headless-egl
' sh "$NF_DIR"

echo "== 2d. Real Chrome scroll + cursor-visibility E2E (evdev injection, Google Chrome flatpak)"
set +e
run_in_env env SEGEL_BIN=build/segel snabb test/chrome_scroll_e2e.bb
chrome_scroll_rc=$?
set -e
if [ "$chrome_scroll_rc" -eq 77 ]; then echo "SKIPPED: no com.google.Chrome flatpak"; elif [ "$chrome_scroll_rc" -ne 0 ]; then exit "$chrome_scroll_rc"; fi

echo "== 2e. Real Chrome click accuracy, windowed and fullscreen (T615: a click lands on the pixel drawn under the pointer)"
set +e
run_in_env env SEGEL_BIN=build/segel snabb test/chrome_click_e2e.bb
chrome_click_rc=$?
set -e
if [ "$chrome_click_rc" -eq 77 ]; then echo "SKIPPED: no com.google.Chrome flatpak"; elif [ "$chrome_click_rc" -ne 0 ]; then exit "$chrome_click_rc"; fi

echo "== 2f. Real Chrome omnibox dropdown (a subsurface showing a box of a taller buffer) is drawn at the size Chrome asks for"
set +e
run_in_env env SEGEL_BIN=build/segel snabb test/chrome_omnibox_e2e.bb
chrome_omnibox_rc=$?
set -e
if [ "$chrome_omnibox_rc" -eq 77 ]; then echo "SKIPPED: no com.google.Chrome flatpak"; elif [ "$chrome_omnibox_rc" -ne 0 ]; then exit "$chrome_omnibox_rc"; fi

echo "== 3. Clojure unit, layout, FTS5 & compat tests"
run_in_env ./build/segel --eval '(load-file "test/clj_tests.clj")'

echo "== 4. Quint formal verification (2,000 traces x 40 steps)"
if command -v quint >/dev/null; then
  quint run --max-samples=2000 --max-steps=40 --invariant=allInvariants specs/quint/segel.qnt | tail -n 6
  # Idle notification with inhibitors (T399); test/idle_mbt.clj replays its traces (gate 24).
  quint test --main=idle specs/quint/idle.qnt | tail -n 3
  quint run --max-samples=2000 --max-steps=40 --invariant=allInvariants specs/quint/idle.qnt | tail -n 3
  # xdg-activation focus rules (T399); test/activation_mbt.clj replays its traces (gate 24).
  quint test --main=activation specs/quint/activation.qnt | tail -n 3
  quint run --max-samples=2000 --max-steps=30 --invariant=allInvariants specs/quint/activation.qnt | tail -n 3
  # SGTG v2 wait-free triple-buffered seqlock protocol (virke/src/sgtg2.zig, src/render/sgtg2_core.zig).
  quint run --max-samples=2000 --max-steps=40 --invariant=allInvariants specs/quint/sgtg2_triple.qnt | tail -n 6
else
  echo "SKIPPED: quint not on PATH"
fi

echo "== 5. Headless real-Wayland E2E & performance gates (2560x1600 @ 1.6x)"
run_in_env sh -c '
  WP=$(pkg-config --variable=pkgdatadir wayland-protocols)
  WLR=$(pkg-config --variable=pkgdatadir wlr-protocols)
  gen() { wayland-scanner client-header "$1" "build/$2-client-protocol.h" && wayland-scanner private-code "$1" "build/$2-client-protocol.c"; }
  gen "$WP/stable/xdg-shell/xdg-shell.xml" xdg-shell
  gen "$WP/unstable/xdg-decoration/xdg-decoration-unstable-v1.xml" xdg-decoration-unstable-v1
  gen "$WLR/unstable/wlr-virtual-pointer-unstable-v1.xml" wlr-virtual-pointer-unstable-v1
  WL=$(pkg-config --cflags --libs wayland-client)
  zig cc -O2 -Ibuild test/wl_client.c build/xdg-shell-client-protocol.c build/xdg-decoration-unstable-v1-client-protocol.c $WL -o build/wl_client
  zig cc -O2 -Ibuild test/vptr_client.c build/wlr-virtual-pointer-unstable-v1-client-protocol.c $WL -o build/vptr_client
  zig cc -O2 test/ctl_rtt.c -o build/ctl_rtt
  HL_RT=$(mktemp -d /tmp/segel-headless-rt-XXXXXX) # own XDG_RUNTIME_DIR (0700): no wayland-N claimed in the session dir
  XDG_RUNTIME_DIR=$HL_RT SEGEL_TEST_CLIENT=build/wl_client SEGEL_BIN=build/segel ./build/segel --headless-eval "(load-file \"test/headless_e2e.clj\")"
  rm -rf "$HL_RT"
'

echo "== 5b. Resize glides (test/glide_e2e.clj): with :resize-ms a resized window is drawn on the way"
echo "   to its new slot, easing out, while the slot is the new one at once; :resize-ms 0 shows it at once"
run_in_env sh -c 'SEGEL_TEST_CLIENT=build/wl_client ./build/segel --headless-eval "(load-file \"test/glide_e2e.clj\")"'

echo "== 5c. Tab pills spring (test/tabmotion_e2e.clj, T440): with :tab-ms a tab bar's pills go from where"
echo "   they were to their new rects, a little past and back, then stop drawing; :tab-ms 0 at once"
run_in_env sh -c './build/segel --headless-eval "(load-file \"test/tabmotion_e2e.clj\")"'

echo "== 5c'. Live hot-swap (test/hotswap_e2e.clj, T693): malm swap builds .so files of ui_motion.malm with"
echo "   a changed :move ease; loaded into the running segel, the pills move by it; one that faults rolls back"
if [ -n "$malm_cmd" ]; then
  hs=$(mktemp -d -t segel-hotswap.XXXXXX)
  for kind in jump fault; do mkdir -p "$hs/$kind" && cp -r src "$hs/$kind/src"; done
  sed -i 's/^    :move (spring t)$/    :move 1.0f32/' "$hs/jump/src/render/ui_motion.malm"
  sed -i -e 's/^(defn ^:total ^f32 ease /(defn ^f32 ease /' \
    -e 's/^    :move (spring t)$/    :move (zig-expr f32 "@as(*const volatile f32, @ptrFromInt(0x10)).*")/' "$hs/fault/src/render/ui_motion.malm"
  grep -q ':move 1.0f32' "$hs/jump/src/render/ui_motion.malm" && grep -q 'ptrFromInt(0x10)' "$hs/fault/src/render/ui_motion.malm" ||
    { echo 'FAIL: the ease to change is no longer ":move (spring t)" in ui_motion.malm'; exit 1; }
  run_in_env "$malm_cmd" swap "$hs/jump/src/render/ui_motion.malm" -o "$hs/jump.so"
  # The faulting ease reads a bad address on purpose: no proof would pass it.
  run_in_env "$malm_cmd" swap "$hs/fault/src/render/ui_motion.malm" -o "$hs/fault.so" --skip-verify
  run_in_env env HOTSWAP_JUMP_SO="$hs/jump.so" HOTSWAP_FAULT_SO="$hs/fault.so" ./build/segel --headless-eval '(load-file "test/hotswap_e2e.clj")'
  rm -rf "$hs"
else
  echo 'SKIPPED: no malm (set MALM, or put projects/malm beside segel)'
fi

echo "== 5d. Drop-down terminal (test/dropdown_e2e.clj): the toggle launches its program once, it"
echo "   springs down top-aligned at half height over a fullscreen window, focused, and back up out of sight"
run_in_env sh -c 'SEGEL_TEST_CLIENT=build/wl_client ./build/segel --headless-eval "(load-file \"test/dropdown_e2e.clj\")"'

echo "== 6. Session regressions (private D-Bus, headless)"
run_in_env test/session_repro.sh

echo "== 7. Day-in-the-life smoothness scenarios"
SMOOTH_DIR=$(mktemp -d /tmp/segel-smooth-XXXXXX)
run_in_env sh -c '
  WP=$(pkg-config --variable=pkgdatadir wayland-protocols)
  gen() { wayland-scanner client-header "$1" "build/$2-client-protocol.h" && wayland-scanner private-code "$1" "build/$2-client-protocol.c"; }
  gen "$WP/stable/xdg-shell/xdg-shell.xml" xdg-shell
  gen protocols/virtual-keyboard-unstable-v1.xml virtual-keyboard-unstable-v1
  gen $WP/staging/xdg-activation/xdg-activation-v1.xml xdg-activation-v1
  gen $WP/staging/xdg-toplevel-tag/xdg-toplevel-tag-v1.xml xdg-toplevel-tag-v1
  WL=$(pkg-config --cflags --libs wayland-client)
  zig cc -O2 -Ibuild test/scene_client.c build/xdg-shell-client-protocol.c build/xdg-activation-v1-client-protocol.c build/xdg-toplevel-tag-v1-client-protocol.c $WL -o build/scene_client
  zig cc -O2 -Ibuild test/vkbd_hold.c build/virtual-keyboard-unstable-v1-client-protocol.c $WL $(pkg-config --cflags --libs xkbcommon) -o build/vkbd_hold
  set -o pipefail  # a failed gate must fail the check, not tail
  XDG_STATE_HOME="$1/state" SMOOTH_OUT="$1" SMOOTH_GATE=1 SEGEL_SCENE_CLIENT=build/scene_client ./build/segel --headless-eval "(load-file \"test/smooth_e2e.clj\")" | tail -n 20
' sh "$SMOOTH_DIR"

echo "== 8. Proportions at the panel's scale (wallpaper covers, circles stay circles)"
run_in_env sh -c '
  WP=$(pkg-config --variable=pkgdatadir wayland-protocols)
  gen() { wayland-scanner client-header "$1" "build/$2-client-protocol.h" && wayland-scanner private-code "$1" "build/$2-client-protocol.c"; }
  gen "$WP/stable/xdg-shell/xdg-shell.xml" xdg-shell
  gen "$WP/stable/viewporter/viewporter.xml" viewporter
  gen "$WP/staging/fractional-scale/fractional-scale-v1.xml" fractional-scale-v1
  zig cc -O2 -Ibuild test/pattern_client.c build/xdg-shell-client-protocol.c build/viewporter-client-protocol.c build/fractional-scale-v1-client-protocol.c $(pkg-config --cflags --libs wayland-client) -o build/pattern_client
  SEGEL_BIN=build/segel PATTERN_CLIENT=build/pattern_client snabb test/aspect_e2e.bb
'

echo "== 9. Touchpad gestures and taps reach the client (pinch to zoom, swipe, hold, two-finger tap right click)"
run_in_env sh -c '
  WP=$(pkg-config --variable=pkgdatadir wayland-protocols)
  WLR=$(pkg-config --variable=pkgdatadir wlr-protocols)
  gen() { wayland-scanner client-header "$1" "build/$2-client-protocol.h" && wayland-scanner private-code "$1" "build/$2-client-protocol.c"; }
  gen "$WP/stable/xdg-shell/xdg-shell.xml" xdg-shell
  gen "$WP/unstable/pointer-gestures/pointer-gestures-unstable-v1.xml" pointer-gestures-unstable-v1
  gen "$WLR/unstable/wlr-virtual-pointer-unstable-v1.xml" wlr-virtual-pointer-unstable-v1
  WL=$(pkg-config --cflags --libs wayland-client)
  zig cc -O2 -Ibuild test/gesture_client.c build/xdg-shell-client-protocol.c build/pointer-gestures-unstable-v1-client-protocol.c $WL -o build/gesture_client
  zig cc -O2 -Ibuild test/vptr_client.c build/wlr-virtual-pointer-unstable-v1-client-protocol.c $WL -o build/vptr_client
  SEGEL_BIN=build/segel GESTURE_CLIENT=build/gesture_client VPTR_CLIENT=build/vptr_client snabb test/gesture_e2e.bb
'

echo "== 10. Layout properties (generative, in segel's runtime)"
run_in_env ./build/segel --eval '(load-file "test/layout_props.clj")'
run_in_env ./build/segel --eval '(load-file "test/dropdown_props.clj")'

echo "== 11. Tiling latency and screen-vs-model (headless, real clients, IPC)"
TILING_DIR=$(mktemp -d /tmp/segel-tiling-XXXXXX)
mkdir -p "$TILING_DIR/config"
run_in_env sh -c '
  XDG_CONFIG_HOME="$1/config" XDG_STATE_HOME="$1/state" TILING_OUT="$1" TILING_GATE=1 SEGEL_SCENE_CLIENT=build/scene_client SEGEL_BIN=build/segel ./build/segel --headless-eval "(load-file \"test/tiling_e2e.clj\")"
' sh "$TILING_DIR"

echo "== 12. OSD shows the real volume and brightness (private PipeWire, dummy sink)"
run_in_env env SEGEL_BIN=build/segel snabb test/osd_e2e.bb

echo "== 13. Colour emoji, ZWJ sequences and keycaps in notifications (headless)"
run_in_env env SEGEL_BIN=build/segel snabb test/emoji_e2e.bb

echo "== 13b. Tab titles stay inside their pills, ending in an ellipsis (headless)"
run_in_env env SEGEL_BIN=build/segel snabb test/tabbar_e2e.bb

echo "== 13c. The HUD: pushes per opening, closes on Esc, its chord or another overlay (headless)"
run_in_env env SEGEL_BIN=build/segel snabb test/hud_e2e.bb

echo "== 14. segel under netem (Hegel properties, every repro; SEGEL_NETEM_CASES=N for a long run)"
if ! command -v uv >/dev/null || ! command -v python3 >/dev/null; then
  echo "SKIPPED: test/netem needs uv and python3"
elif ! unshare -rn true 2>/dev/null; then
  echo "SKIPPED: test/netem needs unprivileged user namespaces (unshare -rn)"
elif [ -n "${SEGEL_NETEM_CASES:-}" ]; then
  SEGEL_BIN=build/segel snabb test/netem/run.bb --cases "$SEGEL_NETEM_CASES"
else
  SEGEL_BIN=build/segel snabb test/netem/run.bb self-test
fi

echo "== 15. Right-click menus from the touchpad (xdg_popup, grabs, press and release)"
run_in_env sh -c '
  WP=$(pkg-config --variable=pkgdatadir wayland-protocols)
  gen() { wayland-scanner client-header "$1" "build/$2-client-protocol.h" && wayland-scanner private-code "$1" "build/$2-client-protocol.c"; }
  gen "$WP/stable/xdg-shell/xdg-shell.xml" xdg-shell
  zig cc -O2 -Ibuild test/popup_client.c build/xdg-shell-client-protocol.c $(pkg-config --cflags --libs wayland-client) -o build/popup_client
  SEGEL_BIN=build/segel POPUP_CLIENT=build/popup_client snabb test/popup_e2e.bb
'

echo "== 16. Layer-shell surfaces: slurp's region picker (test/layer_e2e.bb)"
SEGEL_BIN=build/segel snabb test/layer_e2e.bb

echo "== 17. Unified memory: smart-gaps scanout, partial damage, suspend & wallpaper cleanup"
run_in_env env SEGEL_TEST_CLIENT=build/wl_client SEGEL_BIN=build/segel ./build/segel --headless-eval '(load-file "test/unified_mem_e2e.clj")'

echo "== 18. Real KMS on vkms: dmabuf feedback, direct scanout, overlay plane"
run_in_env sh -c '
  WP=$(pkg-config --variable=pkgdatadir wayland-protocols)
  gen() { wayland-scanner client-header "$1" "build/$2-client-protocol.h" && wayland-scanner private-code "$1" "build/$2-client-protocol.c"; }
  gen "$WP/stable/xdg-shell/xdg-shell.xml" xdg-shell
  gen "$WP/stable/linux-dmabuf/linux-dmabuf-v1.xml" linux-dmabuf-v1
  zig cc -O2 -Ibuild test/dmabuf_client.c build/xdg-shell-client-protocol.c build/linux-dmabuf-v1-client-protocol.c $(pkg-config --cflags --libs wayland-client gbm libdrm) -o build/dmabuf_client
  SEGEL_BIN=build/segel DMABUF_CLIENT=build/dmabuf_client snabb test/vkms_e2e.bb
'

echo "== 19. Popup properties (random positioners and parents, headless)"
run_in_env sh -c '
  WP=$(pkg-config --variable=pkgdatadir wayland-protocols)
  gen() { wayland-scanner client-header "$1" "build/$2-client-protocol.h" && wayland-scanner private-code "$1" "build/$2-client-protocol.c"; }
  gen "$WP/stable/xdg-shell/xdg-shell.xml" xdg-shell
  gen "$WP/stable/presentation-time/presentation-time.xml" presentation-time
  zig cc -O2 -Ibuild test/positioner_client.c build/xdg-shell-client-protocol.c build/presentation-time-client-protocol.c $(pkg-config --cflags --libs wayland-client) -o build/positioner_client
  POSITIONER_CLIENT=build/positioner_client ./build/segel --headless-eval "(load-file \"test/popup_props.clj\")"
'

echo "== 20. Real Chrome menus and bubbles under headless segel (Google Chrome flatpak)"
set +e
run_in_env env SEGEL_BIN=build/segel VKBD=build/vkbd_hold snabb test/chrome_popup_e2e.bb
chrome_rc=$?
set -e
if [ "$chrome_rc" -eq 77 ]; then echo "SKIPPED: no com.google.Chrome flatpak"; elif [ "$chrome_rc" -ne 0 ]; then exit "$chrome_rc"; fi

echo "== 20b. Chrome's fullscreen notice hides (presentation feedback, Google Chrome flatpak)"
set +e
run_in_env env SEGEL_BIN=build/segel VKBD=build/vkbd_hold snabb test/chrome_fullscreen_e2e.bb
chrome_rc=$?
set -e
if [ "$chrome_rc" -eq 77 ]; then echo "SKIPPED: no com.google.Chrome flatpak"; elif [ "$chrome_rc" -ne 0 ]; then exit "$chrome_rc"; fi

echo "== 21. Greeter properties (reducer vs a greetd and PAM model)"
run_in_env ./build/segel --eval '(load-file "test/greeter_props.clj")'

echo "== 22. Greeter end to end (headless segel --greeter, fake greetd, wtype, grim)"
set +e
SEGEL_BIN=build/segel snabb test/greeter_e2e.bb build/segel
greeter_rc=$?
set -e
if [ "$greeter_rc" -eq 77 ]; then echo "SKIPPED: no wtype or grim"; elif [ "$greeter_rc" -ne 0 ]; then exit "$greeter_rc"; fi

echo "== 23. Live reload of segel's namespaces, and restart (headless, real clients)"
run_in_env env SEGEL_BIN=build/segel SEGEL_TEST_CLIENT=build/wl_client snabb test/reload_e2e.bb

echo "== 24. Outputs, idle and input protocols (T399): enter/leave, idle-notify and xdg-activation vs their Quint models, pointer locks, shortcut inhibitors, bell, DPMS, foreign toplevels"
run_in_env sh -c '
  WP=$(pkg-config --variable=pkgdatadir wayland-protocols)
  WLR=$(pkg-config --variable=pkgdatadir wlr-protocols)
  gen() { wayland-scanner client-header "$1" "build/$2-client-protocol.h" && wayland-scanner private-code "$1" "build/$2-client-protocol.c"; }
  gen "$WP/stable/xdg-shell/xdg-shell.xml" xdg-shell
  gen "$WP/staging/ext-idle-notify/ext-idle-notify-v1.xml" ext-idle-notify-v1
  gen "$WP/unstable/idle-inhibit/idle-inhibit-unstable-v1.xml" idle-inhibit-unstable-v1
  gen "$WLR/unstable/wlr-virtual-pointer-unstable-v1.xml" wlr-virtual-pointer-unstable-v1
  gen "$WP/unstable/relative-pointer/relative-pointer-unstable-v1.xml" relative-pointer-unstable-v1
  gen "$WP/unstable/pointer-constraints/pointer-constraints-unstable-v1.xml" pointer-constraints-unstable-v1
  gen "$WP/unstable/keyboard-shortcuts-inhibit/keyboard-shortcuts-inhibit-unstable-v1.xml" keyboard-shortcuts-inhibit-unstable-v1
  gen "$WP/staging/xdg-system-bell/xdg-system-bell-v1.xml" xdg-system-bell-v1
  gen protocols/wlr-output-power-management-unstable-v1.xml wlr-output-power-management-unstable-v1
  gen protocols/virtual-keyboard-unstable-v1.xml virtual-keyboard-unstable-v1
  gen "$WLR/unstable/wlr-foreign-toplevel-management-unstable-v1.xml" wlr-foreign-toplevel-management-unstable-v1
  gen "$WP/staging/ext-foreign-toplevel-list/ext-foreign-toplevel-list-v1.xml" ext-foreign-toplevel-list-v1
  gen "$WP/staging/xdg-activation/xdg-activation-v1.xml" xdg-activation-v1
  zig cc -O2 -Ibuild test/presence_client.c build/xdg-shell-client-protocol.c build/ext-idle-notify-v1-client-protocol.c build/idle-inhibit-unstable-v1-client-protocol.c build/wlr-virtual-pointer-unstable-v1-client-protocol.c build/relative-pointer-unstable-v1-client-protocol.c build/pointer-constraints-unstable-v1-client-protocol.c build/keyboard-shortcuts-inhibit-unstable-v1-client-protocol.c build/xdg-system-bell-v1-client-protocol.c build/wlr-output-power-management-unstable-v1-client-protocol.c build/wlr-foreign-toplevel-management-unstable-v1-client-protocol.c build/ext-foreign-toplevel-list-v1-client-protocol.c build/xdg-activation-v1-client-protocol.c $(pkg-config --cflags --libs wayland-client) -lm -o build/presence_client
  zig cc -O2 -Ibuild test/vkbd_hold.c build/virtual-keyboard-unstable-v1-client-protocol.c $(pkg-config --cflags --libs wayland-client xkbcommon) -o build/vkbd_hold
  PRESENCE_CLIENT=build/presence_client ./build/segel --headless-eval "(load-file \"test/presence_props.clj\")"
  PRESENCE_CLIENT=build/presence_client VKBD=build/vkbd_hold ./build/segel --headless-eval "(load-file \"test/input_props.clj\")"
'
if command -v quint >/dev/null; then
  rm -rf build/idle-itf && mkdir -p build/idle-itf
  quint run --mbt --seed="${SEGEL_IDLE_SEED:-399}" --n-traces=10 --max-samples=10 --max-steps=30 --invariant=allInvariants \
    --out-itf='build/idle-itf/idle_{seq}.itf.json' specs/quint/idle.qnt > /dev/null
  run_in_env env PRESENCE_CLIENT=build/presence_client IDLE_ITF_DIR=build/idle-itf ./build/segel --headless-eval '(load-file "test/idle_mbt.clj")'
  rm -rf build/activation-itf && mkdir -p build/activation-itf
  quint run --mbt --seed="${SEGEL_ACTIVATION_SEED:-399}" --n-traces=20 --max-samples=20 --max-steps=25 --invariant=allInvariants \
    --out-itf='build/activation-itf/act_{seq}.itf.json' specs/quint/activation.qnt > /dev/null
  run_in_env env PRESENCE_CLIENT=build/presence_client VKBD=build/vkbd_hold ACTIVATION_ITF_DIR=build/activation-itf ./build/segel --headless-eval '(load-file "test/activation_mbt.clj")'
else
  echo "SKIPPED: idle and activation model-based tests need quint"
fi

echo "== 25. Liquid Glass and damage-limited redraws (real Ghostty, GPU budget)"
run_in_env env SEGEL_BIN=build/segel POPUP_CLIENT=build/popup_client ./build/segel --headless-eval '(load-file "test/glass_e2e.clj")'

echo "== 26. Explicit sync: no client buffer shown before its acquire point signals (T420)"
run_in_env sh -c '
  WP=$(pkg-config --variable=pkgdatadir wayland-protocols)
  gen() { wayland-scanner client-header "$1" "build/$2-client-protocol.h" && wayland-scanner private-code "$1" "build/$2-client-protocol.c"; }
  gen "$WP/stable/xdg-shell/xdg-shell.xml" xdg-shell
  gen "$WP/stable/linux-dmabuf/linux-dmabuf-v1.xml" linux-dmabuf-v1
  gen "$WP/staging/linux-drm-syncobj/linux-drm-syncobj-v1.xml" linux-drm-syncobj-v1
  zig cc -O2 -Ibuild test/syncobj_client.c build/xdg-shell-client-protocol.c build/linux-dmabuf-v1-client-protocol.c build/linux-drm-syncobj-v1-client-protocol.c $(pkg-config --cflags --libs wayland-client gbm libdrm egl glesv2) -o build/syncobj_client
  SYNCOBJ_CLIENT=build/syncobj_client ./build/segel --headless-eval "(load-file \"test/syncobj_e2e.clj\")"
'

echo "== 27. Notification history (private D-Bus, notify-send, restart)"
run_in_env env SEGEL_BIN=build/segel snabb test/notify_history_e2e.bb

echo "== all segel checks pass"
