# segel

A bespoke Wayland compositor for the Apple MacBook Air (M1, J313, Asahi Linux),
written in **Zig 0.17** on **wlroots 0.20** with **[snabb](../snabb)** embedded
in-process.

One binary replaces Hyprland, Dusk (GPUI + `dusk-bb`), `hyprkan`, `keyleader`,
`palette`, `cliphist`, and `brygga.hypr`'s Lua hacks — sharing one heap, one
single-threaded `epoll` loop, and one Apple AGX TBDR OpenGL ES render pass.

## Install

Requires Zig 0.17.1, [snabb](../snabb), and `wlroots 0.20` (plus Wayland,
libinput, xkbcommon, pixman, Mesa GLES2/EGL, FreeType 2, libjpeg-turbo, libdrm,
and D-Bus).

    guix shell -e '(load "deps/snabb/zig.scm")' wlroots wayland wayland-protocols libinput libxkbcommon \
      pixman mesa freetype libjpeg-turbo libdrm dbus pkg-config \
      -- zig build -p build --release

Or build the Guix package directly:

    guix build -f guix.scm

## Use

    segel                  # bare-metal DRM/KMS (card1 AGX + card2 DCP)
    segel --nested         # nested Wayland window (safe live dogfooding)
    segel --headless       # 2560x1600 @ 1.6x headless session
    segel ctl '(segel.main/windows)'
    segel ctl '(segel.main/perf)'

In a login session segel appends its stderr (wlroots errors, aborts, and one-line
notes on inputs, outputs, the first pointer motion and click, and the D-Bus
notification name) to `~/.local/state/segel/segel.log`; `SEGEL_LOG=1` does the same
for `--nested` and `--headless`. `(segel.core/perf)` reports the notification
bus as `:dbus` (`owner`, `queued`, `down` or `off`).

The control socket (`$SEGEL_SOCKET`) takes newline-terminated forms and answers
each with one line, written whole however slowly the reader reads. A client
that sends `:subscribe` gets `{:event ...}` lines; if it falls more than
256 KB behind, segel drops its events and, once it catches up, sends
`{:event :overflow :dropped N}`, the cue to re-read state such as
`(segel.main/windows)`. With all 32 client slots taken, a new connection
evicts the longest-idle client (no request in flight, not subscribed), or
waits in the listen backlog. Requests beyond what the event queue takes
wait in their client's buffer, unread, rather than being dropped.

Your config lives at `~/.config/segel/init.clj` and hot-reloads on save inside
an error boundary (a broken config keeps the previous working keymap and flashes
an error banner). See [docs/init.example.clj](docs/init.example.clj) and
[docs/index.html](docs/index.html).

## Architecture

- **Zero-Lisp-per-frame hot path (Zig):** `wl_event_loop`, Apple SPI Trackpad &
  lid switch, key routing, `/run/roder.sock` focus push (< 10 us), atomic
  configure-serial barrier, direct scanout gate, single-pass SDF rounded corners
  (11 px), damage-gated 2-pass Dual-Kawase blur, and FreeType 2 glyph atlases
  (text, and colour emoji found through fontconfig and shaped by HarfBuzz).
- **Declarative Clojure brain (`snabb`):** Workspace layout trees (`:hsplit`,
  `:vsplit`, `:tabs`, `:dwindle`), first-class Rex tab-group reconciliation,
  Doom-style leader trees, press/release hold-to-talk, built-in Dusk UI
  (tab bars, D-Bus notifications, OSD, Command Palette, Which-Key, Window Hints),
  in-process SQLite 3.53 FTS5 clipboard history & keylog, and `hyprctl` JSON
  compatibility.

## Verify

    ./check.sh

Runs all 13 gates: Zig unit & invariant tests, ReleaseSafe build + pre-booted
core image, Clojure unit/FTS5/compat tests, Quint formal model check
(`specs/quint/segel.qnt`), and headless real-Wayland E2E with 3 real `xdg-shell`
SHM clients at `2560x1600 @ 1.6x`, and `test/session_repro.sh`, which checks on a
private D-Bus that Chrome-style early decoration and maximize requests, a late
pointer, spawned children, a late or lost session bus, and the session log behave;
`test/smooth_e2e.clj`'s day-in-the-life scenarios; and `test/aspect_e2e.bb`, which
checks that the wallpaper covers the panel without changing shape (as Dusk's
`:fit :cover` under Hyprland) and that a fractional-scale client's circle stays a
circle, shown 1:1; and `test/gesture_e2e.bb`, which checks that a client under the
pointer gets touchpad pinch, swipe and hold through `zwp_pointer_gestures_v1`
(pinch is how Chrome on Ozone Wayland, Tern and viewers zoom), fed through
`(segel.core/gesture! kind phase fingers dx dy scale rotation)`, and that taps click
as `(segel.core/set-touchpad! {...})` maps them (by default a two-finger tap is a right
click), fed through `(segel.core/tap! fingers)`; `test/layout_props.clj`,
xmonad-style generative properties of the pure window model (every window tiled once, no
overlaps or holes, focus always on a window that shows, open-then-close and switch-and-back
change nothing, unrelated events leave the layout alone); and `test/tiling_e2e.clj`, which
holds map-to-tiled and close-to-retiled latency to budgets with fast, Ghostty-, Chrome-speed
and stuck clients and checks the screen (`segel.core/scene-windows`) against the model after
every step, including requests sent over the IPC socket; `test/osd_e2e.bb`, which presses
the volume and brightness keys on a private PipeWire with a dummy sink and a fake backlight
and checks that the OSD pill shows the level `wpctl get-volume` reports, clamped, Off when
muted; and `test/emoji_e2e.bb`, which shows notifications with emoji, ZWJ sequences, keycaps
and λ and checks from the frame that they draw in colour as single glyphs. `test/nested_ghostty.bb` (not a gate;
it needs test-display) checks real Ghostty windows in a nested segel. [docs/testing.html](docs/testing.html)
explains the approach.

## License

MIT, see [LICENSE](LICENSE).
