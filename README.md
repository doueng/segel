# segel

A tiling Wayland compositor you configure and script in Clojure.

![Three terminals tiled by segel](docs/segel.webp)

segel is one program: the compositor, its tab bars, notifications, launcher,
window hints and clipboard history. It is written in Zig on wlroots, with
[snabb](https://github.com/doueng/snabb), a small Clojure runtime, running
inside it. Window layouts are Clojure data, your config is a Clojure file
that reloads when you save it, and a socket takes Clojure forms, so you can
ask the running compositor anything:

    $ segel ctl '(mapv :title (segel.main/windows))'
    ["notes.txt" "Docs" "shell"]

What makes it different:

- **Layouts are data.** A workspace is a tree such as
  `[:hsplit {:ratio 0.55} [:tabs {:active 1} [1 2]] [:dwindle [3 4]]]`, and
  tabs are a node in it, not a mode.
- **Clojure in the loop, not in the frame.** Zig draws every frame without
  allocating; Clojure runs only on events such as a key, a new window or a
  socket request. Both share one thread, so there are no locks.
- **Fast overlays.** The Command Palette opens in about 0.1 ms, because the
  window list, keymap and clipboard history are already in memory.
- **Tested against real clients.** `./check.sh` runs 22 gates: unit tests, a
  Quint model, property tests of the window model, headless sessions with
  real Wayland clients checked frame by frame, and Hegel properties over a
  deliberately bad network (test/netem).

segel is young and built for one laptop: an Apple M1 MacBook Air under
[Asahi Linux](https://asahilinux.org). It needs Linux on 64-bit ARM, as
snabb does. It runs nested inside another Wayland session or headless, but
its bare-metal mode has only been used on that one machine.

## Install

You need [Zig 0.17.1](https://ziglang.org/download/), snabb's source and
wlroots 0.20 with its usual companions (Wayland, libinput, xkbcommon,
pixman, Mesa, FreeType, fontconfig, HarfBuzz, libjpeg-turbo, libdrm,
D-Bus).

    git clone https://github.com/doueng/snabb
    (cd snabb && ./deps.sh)      # PCRE2, SQLite and zlib sources, checksummed
    git clone https://github.com/doueng/segel && cd segel
    mkdir -p deps && ln -s ../../snabb deps/snabb
    zig build -p build --release

On Guix, `guix build -f guix.scm` builds the package, and `./check.sh` sets
up its own build shell.

## Use

    build/segel --nested       # in a window inside your current session
    build/segel --headless     # off screen, for tests and scripts
    build/segel                # on a TTY, as your session

Super+Return opens a terminal (`$TERMINAL`, else foot), Super+Space the
Command Palette, Ctrl+Alt+H/J/K/L moves the focus and Alt+1 to Alt+0 switch
workspaces.

## Configure

segel reads `~/.config/segel/init.clj` at start and again whenever you save
it. A file that throws keeps the last working config and shows the error.

```clojure
(ns user.config
  (:require [segel.core :as core]
            [segel.default :as defaults]
            [segel.keys :as keys]
            [segel.main :as vm]))

(core/set-visuals! {:blur true :radius 11.0})

(swap! vm/keyreg keys/register-bind "SUPER+B"
       {:label "Browser" :on-press #(defaults/spawn! "firefox")})

(vm/set-rule! {:name "calc" :class "^org.gnome.Calculator$" :float true})
```

A dialog (a window with a parent, or one that fixes its size) floats centred at
the size it draws; a rule with `:float false` tiles it.

[docs/init.example.clj](docs/init.example.clj) has more.

`segel reload` loads a new build's Clojure into the running segel, and
`segel restart` starts a new build in the same login, so a change to segel
never needs a re-login: [docs/upgrade.html](docs/upgrade.html).

## Learn more

The guide, with how it works and how it is tested: https://doueng.github.io/segel/

`./check.sh` runs every test. Its timing budgets (the microbenchmarks against
bench/baseline.json, palette, render, tiling, frame pacing, greeter latency and
glass GPU time) only print a miss there, since a machine loaded by other work
misses them; `./check.sh perf` runs every gate with them failing, by hand on a
quiet machine.

## Licence

MIT, see [LICENSE](LICENSE).
