#!/usr/bin/env bash
# Session-level regressions that the headless E2E cannot see on its own.
#   early    A client creating an xdg-decoration or asking for maximize before its
#            first commit (Chrome does the first) must not abort vela
#            (wlr_xdg_surface_schedule_configure on an uninitialized surface).
#   pointer  A pointer added after start (a virtual pointer) must give the seat
#            the pointer capability, so motion and clicks reach the client.
#   spawn    spawn-detached! must not run the compositor's atexit handlers in the
#            forked child (Mesa teardown segfaulted there).
#   notify   Notifications work when the session bus appears after vela starts.
#   bus      vela survives its session bus going away.
#   log      VELA_LOG=1 (and a login session) writes stderr to $XDG_STATE_HOME/vela/vela.log.
# usage: test/session_repro.sh [--only early|pointer|spawn|notify|bus|log]...
# Runs on a private D-Bus and a headless vela; never touches the user's session.
set -uo pipefail
cd "$(dirname "$0")/.."
VELA=${VELA_BIN:-build/vela}
only=()
while [ $# -gt 0 ]; do
  case $1 in
    --only) only+=("$2"); shift 2 ;;
    *) echo "usage: $0 [--only early|pointer|spawn|notify|bus|log]..." >&2; exit 2 ;;
  esac
done
want() { [ ${#only[@]} -eq 0 ] && return 0; local x; for x in "${only[@]}"; do [ "$x" = "$1" ] && return 0; done; return 1; }

T=$(mktemp -d /tmp/vela-session-repro.XXXXXX)
fails=()
fail() { fails+=("$1"); echo "FAIL: $1"; }
pass() { echo "ok:   $1"; }

export KEYWAY_SOCKET=$T/keyway.sock VELA_LISTEN_SOCKET=$T/vela.sock VELA_SOCKET=$T/vela.sock
export DBUS_SESSION_BUS_ADDRESS=unix:path=$T/bus VELA_DBUS=1 VELA_NO_AUTOSTART=1
export XDG_RUNTIME_DIR=$T/run XDG_STATE_HOME=$T/state
mkdir -p "$XDG_RUNTIME_DIR"; chmod 700 "$XDG_RUNTIME_DIR"
unset WAYLAND_DISPLAY

pids=()
cleanup() { for p in "${pids[@]}"; do kill "$p" 2>/dev/null; done; wait 2>/dev/null; }
trap cleanup EXIT

ctl() { "$VELA" ctl "$1" 2>&1; }
alive() { kill -0 "$VP" 2>/dev/null; }
start_vela() {
  rm -f "$T/vela.sock"
  "$VELA" --headless >> "$T/vela.log" 2>&1 &
  VP=$!; pids+=("$VP")
  for _ in $(seq 50); do [ -S "$T/vela.sock" ] && break; sleep 0.1; done
  WL=$(grep -o 'WAYLAND_DISPLAY=[^ ]*' "$T/vela.log" | tail -1 | cut -d= -f2)
  export WAYLAND_DISPLAY=$WL
}
start_bus() {
  rm -f "$T/bus"
  dbus-daemon --session --nofork --address="$DBUS_SESSION_BUS_ADDRESS" >> "$T/bus.log" 2>&1 &
  BP=$!; pids+=("$BP")
  for _ in $(seq 50); do [ -S "$T/bus" ] && break; sleep 0.1; done
}
client() { # client OUT ENV... -- ARGS: start a test client, remember it
  local out=$1; shift
  env "$@" > "$out" 2>&1 &
  pids+=($!)
}

# vela starts before the session bus exists.
start_vela
start_bus

if want notify; then
  sleep 2.5
  timeout 5 notify-send -t 30000 'late bus' 'body' > /dev/null 2>&1
  sleep 0.5
  if ctl '(mapv :summary (:notifications @vela.main/ui-state))' | grep -q 'late bus'; then
    pass "notification after the bus starts late"
  else
    fail "notification after the bus starts late"
  fi
fi

if want early; then
  client "$T/deco.out" VELA_TEST_DECORATION_EARLY=1 build/wl_client early.deco Deco cba6f7
  sleep 1
  if alive; then pass "early decoration request"; else fail "early decoration request: $(grep -a -m1 -E 'Assertion|panic' "$T/vela.log")"; start_vela; fi
  client "$T/early.out" VELA_TEST_MAXIMIZE_EARLY=1 build/wl_client early.max Early f38ba8
  sleep 1
  if alive; then pass "early maximize request"; else fail "early maximize request: $(grep -a -m1 -E 'Assertion|panic' "$T/vela.log" | tail -1)"; start_vela; fi
  if alive && ctl '(mapv :class (vela.main/windows))' | grep -q 'early.deco'; then
    pass "early-decoration window still maps"
  else
    fail "early-decoration window still maps (windows: $(ctl '(mapv :class (vela.main/windows))'))"
  fi
  # zxdg_toplevel_decoration_v1 mode 2 is server_side.
  if grep -q '^decoration mode 2' "$T/deco.out"; then pass "early decoration gets server-side mode"; else fail "early decoration gets server-side mode (client saw: $(tr '\n' ';' < "$T/deco.out"))"; fi
fi

if want pointer; then
  client "$T/ptr.out" X=1 build/wl_client ptr.test Ptr 89b4fa
  sleep 1
  build/vptr_client abs 1590 990 1600 1000 > /dev/null 2>&1
  r=$(ctl '(let [id (:id (first (filter #(= "ptr.test" (:class %)) (vela.main/windows)))) w (first (filter #(= id (:id %)) (:windows (vela.state/solve-active @vela.main/wm))))] [(+ (:x w) (quot (:w w) 2)) (+ (:y w) (quot (:h w) 2))])')
  x=$(echo "$r" | tr -d '[]' | cut -d' ' -f1); y=$(echo "$r" | tr -d '[]' | cut -d' ' -f2)
  build/vptr_client abs "${x:-800}" "${y:-500}" 1600 1000 move 3 3 click 272 > /dev/null 2>&1
  sleep 0.5
  if grep -q '^pointer enter' "$T/ptr.out" && grep -q '^pointer button 272 1' "$T/ptr.out"; then
    pass "virtual pointer reaches the client"
  else
    fail "virtual pointer reaches the client (client saw: $(tr '\n' ';' < "$T/ptr.out"))"
  fi
fi

if want spawn; then
  before=$(grep -c 'Segmentation fault' "$T/vela.log")
  r=$(ctl '(vela.core/spawn-detached! ["true"])')
  sleep 0.5
  after=$(grep -c 'Segmentation fault' "$T/vela.log")
  if [ "$r" = "true" ] && [ "$before" = "$after" ]; then pass "spawn child exits cleanly"; else fail "spawn child exits cleanly (returned $r, segfaults $before -> $after)"; fi
  # A missing command is reported, not swallowed (T324).
  r=$(ctl '(vela.core/spawn-detached! ["vela-no-such-command"])')
  if [ "$r" = '"command not found"' ]; then pass "spawn reports a missing command"; else fail "spawn reports a missing command (returned $r)"; fi
  r=$(ctl '(vela.default/spawn! "vela-no-such-command")')
  if [ "$r" = "false" ] && grep -q 'launch failed.*vela-no-such-command' "$T/vela.log"; then pass "spawn! logs a failed launch"; else fail "spawn! logs a failed launch (returned $r)"; fi
fi

if want bus; then
  kill "$BP"; sleep 1.5
  if alive; then pass "vela survives the session bus exiting"; else fail "vela survives the session bus exiting (vela exited)"; fi
fi

if want log; then
  L=$T/logstate
  ( export XDG_STATE_HOME=$L VELA_LOG=1 VELA_LISTEN_SOCKET=$T/log.sock VELA_SOCKET=$T/log.sock
    "$VELA" --headless > /dev/null 2>&1 & p=$!
    for _ in $(seq 50); do [ -S "$T/log.sock" ] && break; sleep 0.1; done
    kill $p; wait $p 2>/dev/null )
  if grep -q '^vela: session start' "$L/vela/vela.log" 2>/dev/null && grep -q '^vela: output:' "$L/vela/vela.log"; then
    pass "session log written"
  else
    fail "session log written"
  fi
fi

echo "${#fails[@]} failure(s); log: $T/vela.log"
[ ${#fails[@]} -eq 0 ]
