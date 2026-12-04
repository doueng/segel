# vela

A bespoke Wayland compositor for the Apple MacBook Air (M1, J313, Asahi Linux),
written in **Zig 0.15** on **wlroots 0.20** with **[fastbb](../fastbb)** embedded
in-process.

One binary replaces Hyprland, Dusk (GPUI + `dusk-bb`), `hyprkan`, `keyleader`,
`palette`, `cliphist`, and `rexg.hypr`'s Lua hacks — sharing one heap, one
single-threaded `epoll` loop, and one Apple AGX TBDR OpenGL ES render pass.

## Install

Requires Zig 0.15.2, [fastbb](../fastbb), and `wlroots 0.20` (plus Wayland,
libinput, xkbcommon, pixman, Mesa GLES2/EGL, FreeType 2, libjpeg-turbo, libdrm,
and D-Bus).

    guix shell zig@0.15 wlroots wayland wayland-protocols libinput libxkbcommon \
      pixman mesa freetype libjpeg-turbo libdrm dbus pkg-config \
      -- zig build -p build --release

Or build the Guix package directly:

    guix build -f guix.scm

## Use

    vela                  # bare-metal DRM/KMS (card1 AGX + card2 DCP)
    vela --nested         # nested Wayland window (safe live dogfooding)
    vela --headless       # 2560x1600 @ 1.6x headless session
    vela ctl '(vela.main/windows)'
    vela ctl '(vela.main/perf)'

Your config lives at `~/.config/vela/init.clj` and hot-reloads on save inside
an error boundary (a broken config keeps the previous working keymap and flashes
an error banner). See [docs/init.example.clj](docs/init.example.clj) and
[docs/index.html](docs/index.html).

## Architecture

- **Zero-Lisp-per-frame hot path (Zig):** `wl_event_loop`, Apple SPI Trackpad &
  lid switch, key routing, `/run/keyway.sock` focus push (< 10 us), atomic
  configure-serial barrier, direct scanout gate, single-pass SDF rounded corners
  (11 px), damage-gated 2-pass Dual-Kawase blur, and FreeType 2 glyph atlas.
- **Declarative Clojure brain (`fastbb`):** Workspace layout trees (`:hsplit`,
  `:vsplit`, `:tabs`, `:dwindle`), first-class Rex tab-group reconciliation,
  Doom-style leader trees, press/release hold-to-talk, built-in Dusk UI
  (tab bars, D-Bus notifications, OSD, Command Palette, Which-Key, Window Hints),
  in-process SQLite 3.53 FTS5 clipboard history & keylog, and `hyprctl` JSON
  compatibility.

## Verify

    ./check.sh

Runs all 5 gates: Zig unit & invariant tests, ReleaseSafe build + pre-booted
core image, Clojure unit/FTS5/compat tests, Quint formal model check
(`specs/quint/vela.qnt`), and headless real-Wayland E2E with 3 real `xdg-shell`
SHM clients at `2560x1600 @ 1.6x`.

## License

MIT, see [LICENSE](LICENSE).
