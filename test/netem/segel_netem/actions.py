"""Client actions against a headless segel, through a shaped (netem) path or
straight. A test case is a netem profile plus a list of actions; `World.run`
plays them and `World.check` asserts the invariants."""
import json
import os
import resource
import random
import socket
import struct
import time

from . import wire
from .shaper import CLEAN, KernelNetem, Profile, Shaper
from .segel import CtlTimeout, Sentinel, Segel, ctl
from .wire import HANG_S, wait_for

RESPONSIVE_S = 1.0      # a clean-path segel ctl must answer within this
FRAME_GAP_S = 1.0       # the shown sentinel must get a frame callback at least this often

# Bring the sentinel on screen the way a user would: focus it (which
# switches to its workspace, its tab, and ends a fullscreen that covers it).
REVEAL_SENTINEL = ('(let [s (some #(when (= "netem.sentinel" (:class %)) %) (segel.main/windows))]'
                   ' (when s (segel.main/focus! (:id s))) :ok)')

FD_SLACK = 6            # fds segel may keep above its baseline after everything heals
# One run's high-water mark; growth across laps is checked by laps(). segel's
# snabb heap grows to 128 MB under a burst of window maps (132 windows: 86 ->
# 287 MB RSS, 225 MB after they close) and keeps it, so this allows that.
RSS_SLACK_KB = 192 * 1024
# RSS growth allowed between lap 2 and the last lap. segel's RSS climbs about
# 130 KB per window opened and closed until it levels off some 135 MB up
# (a past finding), so a tighter bound flags that every time.
LAP_GROWTH_KB = int(os.environ.get('SEGEL_NETEM_LAP_GROWTH_MB', '32')) * 1024


_soft, _hard = resource.getrlimit(resource.RLIMIT_NOFILE)
resource.setrlimit(resource.RLIMIT_NOFILE, (_hard, _hard))


class InvariantBroken(AssertionError):
    pass


class TooSlow(InvariantBroken):
    """segel answered, but later than it promises."""


def unless_starved(play, tries=3):
    """Run play(), a whole case in a fresh World. Another process hogging the
    CPU makes segel late as well as a bug does, but a case's actions and seed
    make a bug late every time: a TooSlow case fails only when it is too slow
    on each of its tries. Every other broken invariant fails at once."""
    for i in range(tries):
        try:
            return play()
        except TooSlow as e:
            if i == tries - 1:
                raise
            print(f'too slow, try {i + 1} of {tries}: {e}', flush=True)


def read_to_eof(s, timeout):
    """Bytes read from s until EOF or timeout seconds in all, and whether
    EOF came."""
    end = time.monotonic() + timeout
    out = b''
    try:
        while True:
            left = end - time.monotonic()
            if left <= 0:
                return out, False
            s.settimeout(left)
            d = s.recv(1 << 20)
            if not d:
                return out, True
            out += d
    except (socket.timeout, OSError):
        return out, False


def malformed_bytes(kind, rng):
    """Bytes to send right after a valid get_registry, by kind."""
    if kind == 'truncated_header':
        return wire.message(1, wire.DISPLAY_SYNC, struct.pack('<I', 900))[:rng.randint(1, 7)]
    if kind == 'short_size':
        return struct.pack('<IHH', 1, 0, rng.choice([0, 4, 7]))
    if kind == 'huge_size':
        return struct.pack('<IHH', 1, 0, 0xfffc) + b'\0' * 64
    if kind == 'bad_object':
        return wire.message(rng.randint(1000, 1 << 30), 0, b'\0' * 8)
    if kind == 'bad_opcode':
        return wire.message(1, rng.randint(2, 0xffff), b'\0' * 4)
    if kind == 'unterminated_string':
        return wire.message(2, wire.REGISTRY_BIND, struct.pack('<II', 1, 8) + b'wl_shmXX' + struct.pack('<II', 1, 50))
    if kind == 'new_id_reuse':
        return wire.message(1, wire.DISPLAY_SYNC, struct.pack('<I', 2))
    if kind == 'random_bytes':
        return bytes(rng.getrandbits(8) for _ in range(rng.randint(1, 512)))
    raise ValueError(kind)


MALFORMED = ['truncated_header', 'short_size', 'huge_size', 'bad_object', 'bad_opcode',
             'unterminated_string', 'new_id_reuse', 'random_bytes', 'missing_fd',
             'pool_shrink', 'pool_oversize', 'buffer_past_pool']

IPC_GARBAGE = ['half_line_reset', 'long_line', 'idle_hold', 'pipelined', 'unbalanced',
               'deaf_subscriber', 'binary', 'half_close_no_newline', 'slow_reader_big_reply',
               'burst_with_long']

SEGEL_OPS = ['(segel.main/toggle-fullscreen!)', '(segel.main/toggle-float!)',
            '(segel.main/focus-dir! :left)', '(segel.main/focus-dir! :right)',
            '(segel.main/move-dir! :left)', '(segel.main/switch-workspace! 2)',
            '(segel.main/switch-workspace! 1)', '(segel.main/open-palette!)',
            '(segel.main/close-overlays!)', '(segel.main/set-layout! {:type :tabs})',
            '(segel.main/set-layout! {:type :dwindle})', '(segel.main/close-focused!)']


class World:
    def __init__(self, backend='shaper', seed=0, keep=False):
        self.rng = random.Random(seed)
        self.clients = []
        self.raw = []           # raw sockets we hold open on purpose
        self.sentinel = self.wl_shaper = self.ipc_shaper = None
        self.segel = Segel(keep=keep)
        try:
            self._set_up(backend, seed)
        except BaseException:
            # Hegel retries a failed case, and each try would leave a segel behind.
            self.close()
            raise

    def _set_up(self, backend, seed):
        d = self.segel.dir
        self.sentinel = Sentinel(self.segel.wl_path)
        self.wl_shaped = os.path.join(d, 'wl-shaped')
        self.ipc_shaped = os.path.join(d, 'ipc-shaped')
        self.wl_shaper = Shaper(self.wl_shaped, self.segel.wl_path, seed=seed)
        if backend == 'kernel':
            self.ipc_shaper = KernelNetem(self.ipc_shaped, self.segel.ipc_path)
        else:
            self.ipc_shaper = Shaper(self.ipc_shaped, self.segel.ipc_path, seed=seed + 1)
        self.log = []
        time.sleep(0.3)
        self.base_fds = self.segel.fds()
        self.base_rss = self.segel.rss_kb()
        self.t0 = time.monotonic()
        self.worst_ctl = 0.0
        self.dropped0 = self._dropped()

    def _dropped(self):
        try:
            p = self.segel.perf()
            return int(p.split(':dropped-events ')[1].split(',')[0].rstrip('}'))
        except Exception as e:
            raise InvariantBroken(f'failed to read :dropped-events from segel perf: {e}') from e

    # -- invariants checked after every action ------------------------------
    def probe(self, where):
        if not self.segel.alive():
            raise InvariantBroken(f'segel died after {where}: {self.segel.exit_status()}\n{self.segel.tail()}')
        t = time.monotonic()
        try:
            self.segel.ctl('(+ 1 2)', timeout=HANG_S)
        except (CtlTimeout, OSError) as e:
            if not self.segel.alive():
                raise InvariantBroken(f'segel died after {where}: {self.segel.exit_status()}\n{self.segel.tail()}')
            raise InvariantBroken(f'segel ctl on the clean path failed after {where}: {e}')
        dt = time.monotonic() - t
        self.worst_ctl = max(self.worst_ctl, dt)
        if dt > RESPONSIVE_S:
            raise TooSlow(f'segel took {dt:.2f}s to answer a clean-path ctl after {where}')

    def pump(self, seconds):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            for c in self.clients:
                if c and not c.closed:
                    c.pump(0)
            time.sleep(0.005)

    def client(self, i):
        live = [c for c in self.clients if c and not c.closed]
        return live[i % len(live)] if live else None

    # -- actions --------------------------------------------------------------
    def run(self, profile, actions):
        self.wl_shaper.set_profile(profile)
        self.ipc_shaper.set_profile(profile)
        if not any(c and not c.closed for c in self.clients):
            # The cast: one client with two windows behind the shaped path,
            # so actions that name a client have one to act on.
            self.do_connect(True, 2)
        for a in actions:
            self.log.append(a)
            getattr(self, 'do_' + a[0])(*a[1:])
            self.pump(0.02)
            self.probe(a)

    def do_profile(self, p):
        self.wl_shaper.set_profile(p)
        self.ipc_shaper.set_profile(p)

    def do_partition(self, ms):
        self.wl_shaper.partition(ms)
        self.ipc_shaper.partition(ms)

    def do_sleep(self, ms):
        self.pump(ms / 1000.0)

    def do_connect(self, shaped, windows):
        path = self.wl_shaped if shaped else self.segel.wl_path
        try:
            c = wire.Client(path)
            c.setup(timeout=3.0)
        except (OSError, wire.ProtocolError):
            return
        self.clients.append(c)
        c.wins = []
        for k in range(windows):
            w = c.toplevel(f'netem.c{len(self.clients)}', f'w{k}')
            c.wins.append(w)
        end = time.monotonic() + 1.5
        for w in c.wins:
            c.map(w, timeout=max(0.05, end - time.monotonic()))

    def do_resize_storm(self, ci, sizes):
        c = self.client(ci)
        if not c or not getattr(c, 'wins', None):
            return
        for k, (w, h) in enumerate(sizes):
            c.attach(c.wins[k % len(c.wins)], w, h, frame=False)
            c.pump(0)

    def do_hints(self, ci, minw, minh, maxw, maxh):
        c = self.client(ci)
        if c and getattr(c, 'wins', None):
            c.set_size_hints(c.wins[0], minw, minh, maxw, maxh)

    def do_fullscreen(self, ci, on):
        c = self.client(ci)
        if c and getattr(c, 'wins', None):
            c.set_fullscreen(c.wins[-1], on)
            c.send(wire.message(c.wins[-1]['surface'], wire.SURFACE_COMMIT))

    def do_title_storm(self, ci, n):
        c = self.client(ci)
        if c and getattr(c, 'wins', None):
            for k in range(n):
                c.set_title(c.wins[k % len(c.wins)], f'title {k} ' + 'x' * (k % 300))

    def do_segel_storm(self, ops):
        """Layout changes asked for over the shaped IPC path, each from its
        own connection, the way segel ctl does."""
        for op in ops:
            try:
                ctl(self.ipc_shaped, SEGEL_OPS[op % len(SEGEL_OPS)], timeout=0.5)
            except (CtlTimeout, OSError):
                pass

    def do_freeze(self, ci):
        c = self.client(ci)
        if c:
            c.frozen = True

    def do_thaw_all(self):
        for c in self.clients:
            if c:
                c.frozen = False

    def do_deaf(self, ci):
        """Keep the connection but stop answering pings and configures."""
        c = self.client(ci)
        if c:
            c.auto = False

    def do_disconnect_midframe(self, ci):
        c = self.client(ci)
        if c and getattr(c, 'wins', None):
            c.attach(c.wins[0], 640, 480)
            c.flush()
            c.reset()

    def do_vanish(self, ci):
        c = self.client(ci)
        if c:
            c.reset()

    def do_close(self, ci):
        c = self.client(ci)
        if c:
            for w in getattr(c, 'wins', []):
                c.destroy(w)
            c.flush()
            c.close()

    def do_copy(self, ci, slow):
        c = self.client(ci)
        if c:
            if slow:
                c.auto = False
            c.copy_data_control()

    def do_paste(self, ci):
        c = self.client(ci)
        if c:
            c.pump(0.05)
            r = c.paste_data_control()
            if r is not None:
                os.set_blocking(r, False)
                self.pump(0.1)
                got = b''
                try:
                    while True:
                        chunk = os.read(r, 4096)
                        if not chunk:
                            break
                        got += chunk
                except BlockingIOError:
                    pass
                except OSError:
                    pass
                expected = b'segel-netem clipboard payload'
                if got and not expected.startswith(got):
                    raise InvariantBroken(f'clipboard paste payload corrupted: got {got!r}')
                self.raw.append(r)

    def do_drag(self, ci, serial):
        c = self.client(ci)
        if c and getattr(c, 'wins', None):
            c.start_drag(c.wins[0], serial)

    def do_malformed(self, kind, shaped, seed):
        rng = random.Random(seed)
        path = self.wl_shaped if shaped else self.segel.wl_path
        try:
            c = wire.Client(path)
            c.setup(timeout=2.0)
        except (OSError, wire.ProtocolError):
            return
        try:
            if kind == 'missing_fd':
                c.send(wire.message(c.bound['wl_shm'], wire.SHM_CREATE_POOL, struct.pack('<Ii', c.new_id('p'), 4096)))
            elif kind in ('pool_shrink', 'pool_oversize', 'buffer_past_pool'):
                self._bad_pool(c, kind)
            else:
                c.send(malformed_bytes(kind, rng))
            c.pump(0.1)
        finally:
            if rng.random() < 0.5:
                c.reset()
            else:
                c.close()

    def _bad_pool(self, c, kind):
        fd = os.memfd_create('netem-bad', os.MFD_CLOEXEC)
        os.ftruncate(fd, 4 * 64 * 64)
        size = 4 * 64 * 64 if kind != 'pool_oversize' else 1 << 30
        pool = c.new_id('wl_shm_pool')
        c.send(wire.message(c.bound['wl_shm'], wire.SHM_CREATE_POOL, struct.pack('<Ii', pool, size)), [os.dup(fd)], own=True)
        h = 64 if kind != 'buffer_past_pool' else 4096
        buf = c.new_id('wl_buffer')
        c.send(wire.message(pool, wire.POOL_CREATE_BUFFER, struct.pack('<Iiiiii', buf, 0, 64, h, 256, 0)))
        w = c.toplevel('netem.badpool', kind)
        c.map(w, timeout=0.5)
        c.send(wire.message(w['surface'], wire.SURFACE_ATTACH, struct.pack('<Iii', buf, 0, 0)))
        c.send(wire.message(w['surface'], wire.SURFACE_DAMAGE, struct.pack('<iiii', 0, 0, 64, 64)))
        c.send(wire.message(w['surface'], wire.SURFACE_COMMIT))
        c.flush()
        if kind == 'pool_shrink':
            c.pump(0.05)
            os.ftruncate(fd, 0)   # the compositor's mapping now faults (SIGBUS) past 0
            c.send(wire.message(w['surface'], wire.SURFACE_DAMAGE, struct.pack('<iiii', 0, 0, 64, 64)))
            c.send(wire.message(w['surface'], wire.SURFACE_COMMIT))
            c.flush()
        c.pump(0.2)
        os.close(fd)

    def do_ipc_garbage(self, kind, n):
        p = self.ipc_shaped
        try:
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.settimeout(1.0)
            s.connect(p)
        except OSError:
            return
        keep = False
        try:
            if kind == 'half_line_reset':
                s.sendall(b'(segel.main/windows')
                s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack('ii', 1, 0))
            elif kind == 'long_line':
                # Probe exact 65536 (Client.buf.len) boundary (65534..65538) and >64KB rejection.
                line_len = 65534 + (n % 5) if n < 20 else 70000 + n
                inner_len = line_len - len('(count "")')
                s.sendall(b'(count "' + b'x' * inner_len + b'")\n')
                s.shutdown(socket.SHUT_WR)
                out = self.read_reply(s, 5)
                if line_len >= 65536:
                    if b'longer than 64 KB' not in out:
                        raise InvariantBroken(f'long IPC line ({line_len}B) was not rejected: {out[:200]!r}')
                else:
                    if out != f'{inner_len}\n'.encode():
                        raise InvariantBroken(f'boundary IPC line ({line_len}B) replied {out[:200]!r}, expected {inner_len}')
            elif kind == 'idle_hold':
                # n connections that never send: a stalled hub or remote pane
                for _ in range(n):
                    t = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                    try:
                        t.connect(p)
                    except OSError:
                        t.close()
                        break
                    self.raw.append(t)
                keep = True
            elif kind == 'pipelined':
                s.sendall(b'(+ 1 1)\n' * (n * 50))
                s.shutdown(socket.SHUT_WR)
                keep = True
            elif kind == 'unbalanced':
                s.sendall(b'(((((((\n)]}\n"\n')
                s.shutdown(socket.SHUT_WR)
                out = self.read_reply(s, 5)
                if b':error' not in out:
                    raise InvariantBroken(f'malformed EDN was not rejected with :error: {out[:200]!r}')
            elif kind == 'deaf_subscriber':
                s.sendall(b':subscribe\n')
                s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1024)
                keep = True
            elif kind == 'binary':
                s.sendall(bytes(random.Random(n).getrandbits(8) for _ in range(256)) + b'\n')
                s.shutdown(socket.SHUT_WR)
            elif kind == 'half_close_no_newline':
                s.sendall(b'(segel.main/perf)')
                s.shutdown(socket.SHUT_WR)
                keep = True
            elif kind == 'burst_with_long':
                # more short requests than the event queue holds, then long ones
                s.sendall(b'(+ 1 1)\n' * 260 + (b'(count "' + b'z' * 700 + b'")\n') * 8)
                s.shutdown(socket.SHUT_WR)
                keep = True
            elif kind == 'slow_reader_big_reply':
                s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1024)
                s.sendall(b'(apply str (repeat 300000 "y"))\n')
                s.shutdown(socket.SHUT_WR)
                keep = True
        except OSError:
            pass
        if keep:
            self.raw.append(s)
        else:
            s.close()

    def do_ipc_burst(self, conns, lines):
        """conns clients each send `lines` requests and half-close, as queued
        requests arrive together when a stalled link recovers."""
        socks = []
        for _ in range(conns):
            try:
                s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                s.connect(self.ipc_shaped)
                socks.append(s)
            except OSError:
                break
        for s in socks:
            try:
                s.sendall(b'(segel.main/focused)\n' * lines)
                s.shutdown(socket.SHUT_WR)
            except OSError:
                pass
        self.raw.extend(socks)

    def do_ipc_reply(self, n, read_delay_ms):
        """Ask over the shaped IPC path for a reply of n characters, read it
        after read_delay_ms, and require it whole and newline-terminated."""
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.connect(self.ipc_shaped)
        s.sendall(f'(apply str (repeat {n} "y"))\n'.encode())
        s.shutdown(socket.SHUT_WR)
        time.sleep(read_delay_ms / 1000.0)
        out = self.read_reply(s, 10)
        s.close()
        if out != b'"' + b'y' * n + b'"\n':
            raise InvariantBroken(f'a {n}-char ctl reply arrived as {len(out)} of {n + 3} bytes'
                                  f'{"" if out.endswith(b"\n") else ", no final newline"}')

    def read_reply(self, s, timeout):
        """Read s to EOF. Real TCP at 30% loss backs off its retransmissions
        past any fixed deadline (a 402-char reply took 14.7 s in 1 of 25
        tries), so a reply still incomplete after timeout gets the link healed
        and 30 s more, then the profile back: a reply segel cut short never
        completes, one the link only slowed always does."""
        out, eof = read_to_eof(s, timeout)
        if not eof:
            profile = self.ipc_shaper.profile
            self.ipc_shaper.heal()
            more, eof = read_to_eof(s, HANG_S)
            out += more
            self.ipc_shaper.set_profile(profile)
        return out

    def do_subscriber_overflow(self, n, read_delay_ms):
        """A subscriber with a 1 KB receive buffer sleeps through n events.
        Every event must arrive in order or be counted in an overflow notice
        ({:event :overflow :dropped k}), so it knows to re-sync."""
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1024)
        # Straight to segel: a relay would read for it and hide the backlog.
        s.connect(self.segel.ipc_path)
        s.sendall(b':subscribe\n')
        s.settimeout(HANG_S)
        got = b''
        while b':subscribed\n' not in got:
            d = s.recv(4096)
            if not d:
                raise InvariantBroken('subscriber closed before :subscribed')
            got += d
        got = got.split(b':subscribed\n', 1)[1]
        ctl(self.segel.ipc_path, f'(dotimes [i {n}] (core/ipc-broadcast! (str "{{:event :netem :i " i "}}\\n")))',
            timeout=HANG_S)
        time.sleep(read_delay_ms / 1000.0)
        seen, dropped, last, end = 0, 0, -1, time.monotonic() + HANG_S
        s.settimeout(0.2)
        while seen + dropped < n and time.monotonic() < end:
            try:
                d = s.recv(65536)
            except socket.timeout:
                continue
            if not d:
                break
            got += d
            *lines, got = got.split(b'\n')
            for ln in lines:
                if ln.startswith(b'{:event :netem :i '):
                    i = int(ln[len(b'{:event :netem :i '):-1])
                    if i <= last:
                        raise InvariantBroken(f'subscriber got event {i} after {last}')
                    last = i
                    seen += 1
                elif ln.startswith(b'{:event :overflow :dropped '):
                    dropped += int(ln[len(b'{:event :overflow :dropped '):-1])
        s.close()
        # The notices also count other events dropped meanwhile (window map
        # and focus), so they may cover more than the missing netem events.
        if seen + dropped < n:
            raise InvariantBroken(f'a slow subscriber got {seen} of {n} events and was told of '
                                  f'{dropped} dropped: {n - seen - dropped} vanished unannounced')

    def do_mass_vanish(self, n, m):
        """n direct clients map m windows each, then all vanish at once."""
        cs = []
        for i in range(n):
            try:
                c = wire.Client(self.segel.wl_path).setup()
            except (OSError, wire.ProtocolError):
                break
            c.wins = [c.toplevel(f'netem.mass{i}', 'm') for _ in range(m)]
            for x in c.wins:
                c.map(x, timeout=0.5)
            c.roundtrip()
            cs.append(c)
        for c in cs:
            c.reset()
        self.pump(0.5)

    # -- heal and converge ----------------------------------------------------
    def heal_and_check(self):
        self.wl_shaper.heal()
        self.ipc_shaper.heal()
        for c in self.clients:
            if c:
                c.frozen = False
                c.auto = True
        self.pump(0.5)
        problems, slow = [], None
        # segel sends no frame callbacks to a window it does not show (a
        # workspace away, a background tab, under a fullscreen window), as
        # other compositors do. So show the sentinel, then its frames must
        # flow again.
        try:
            r = self.segel.ctl(REVEAL_SENTINEL, timeout=HANG_S)
            if r != ':ok':
                problems.append(f'could not show the sentinel: {r[:200]}')
        except (CtlTimeout, OSError) as e:
            problems.append(f'could not show the sentinel: {e}')
        shown = time.monotonic()
        self.pump(FRAME_GAP_S + 0.2)
        gap = self.sentinel.max_gap(shown)
        if gap > FRAME_GAP_S:
            try:
                st = self.segel.ctl('[(segel.main/active-workspace) (segel.main/focused) (:ws-fullscreen @segel.main/wm) (mapv :id (:windows (segel.state/solve-active @segel.main/wm)))]', timeout=HANG_S)
            except (CtlTimeout, OSError) as e:
                st = f'<ctl failed: {e}>'
            slow = (f'frames stalled: the shown sentinel waited {gap:.2f}s for a frame callback; segel [workspace focused fullscreen shown]: {st[:300]}')
        # A fresh client through the healed shaped path must map a window,
        # and a fresh shaped ctl must answer.
        try:
            fresh = wire.Client(self.wl_shaped).setup(timeout=HANG_S)
            w = fresh.toplevel('netem.fresh', 'fresh')
            if not fresh.map(w, timeout=HANG_S):
                problems.append(f'after healing, a new client got no configure ({fresh.error})')
            fresh.close()
        except (OSError, wire.ProtocolError) as e:
            problems.append(f'after healing, a new Wayland client could not connect: {e}')
        try:
            r = ctl(self.ipc_shaped, '(+ 40 2)', timeout=HANG_S)
            if r != '42':
                problems.append(f'after healing, shaped ctl (+ 40 2) answered {r[:120]!r}')
            r = ctl(self.ipc_shaped, '(count "' + 'q' * 700 + '")', timeout=HANG_S)
            if r != '700':
                problems.append(f'after healing, a 700-byte ctl request answered {r[:120]!r}')
        except (CtlTimeout, OSError) as e:
            problems.append(f'after healing, shaped ctl failed: {e}')
        # Everyone leaves; state must converge back to the sentinel alone.
        for c in self.clients:
            if c:
                c.close()
        for r in self.raw:
            try:
                r.close() if hasattr(r, 'close') else os.close(r)
            except OSError:
                pass
        self.raw = []
        self.pump(0.2)
        deadline = time.monotonic() + HANG_S
        wins = None
        while time.monotonic() < deadline:
            if not self.segel.alive():
                break
            try:
                wins = self.segel.windows()
            except (CtlTimeout, OSError) as e:
                wins = f'<ctl failed: {e}>'
            if wins == '[[1 "netem.sentinel"]]':
                break
            time.sleep(0.1)
        if not self.segel.alive():
            raise InvariantBroken(f'segel died while healing: {self.segel.exit_status()}\n{self.segel.tail()}')
        if wins != '[[1 "netem.sentinel"]]':
            problems.append(f'windows did not converge to the sentinel alone: {wins}')
        fds = self.segel.fds()
        if fds > self.base_fds + FD_SLACK:
            problems.append(f'fd leak: {self.base_fds} -> {fds} ({self.segel.fd_kinds()})')
        rss = self.segel.rss_kb()
        if rss - self.base_rss > RSS_SLACK_KB:
            problems.append(f'memory grew {(rss - self.base_rss) // 1024} MB')
        dropped = self._dropped()
        if dropped > self.dropped0:
            problems.append(f'segel dropped {dropped - self.dropped0} events (event queue full)')
        if problems:
            raise InvariantBroken('; '.join(problems + ([slow] if slow else [])))
        if slow:
            raise TooSlow(slow)

    def reset_clients(self):
        for c in self.clients:
            if c:
                c.close()
        for r in self.raw:
            try:
                r.close() if hasattr(r, 'close') else os.close(r)
            except OSError:
                pass
        self.clients, self.raw = [], []

    def laps(self, profile, actions, n=6):
        """Play the same actions n times, healing in between. A leak shows as
        RSS or fds that keep growing after the first laps' high-water mark."""
        rss, fds = [], []
        for lap in range(n):
            self.run(profile, actions)
            self.wl_shaper.heal()
            self.ipc_shaper.heal()
            self.reset_clients()
            self.pump(0.3)
            end = time.monotonic() + HANG_S
            while time.monotonic() < end and self.segel.windows() != '[[1 "netem.sentinel"]]':
                time.sleep(0.1)
            time.sleep(0.5)
            # Outside snabb's heap, which grows to a high-water mark and keeps it.
            rss.append(self.segel.rss_kb() - self.segel.heap_rss_kb())
            fds.append(self.segel.fds())
            self.probe(f'lap {lap}')
        self.lap_rss, self.lap_fds = rss, fds
        if rss[-1] - rss[1] > LAP_GROWTH_KB:
            raise InvariantBroken(f'RSS outside the snabb heap keeps growing over laps: {[r // 1024 for r in rss]} MB')
        if fds[-1] > fds[1] + 1 and fds[-2] > fds[1]:
            raise InvariantBroken(f'fds keep growing over laps: {fds} ({self.segel.fd_kinds()})')

    def close(self):
        for c in self.clients:
            if c:
                c.close()
        for r in self.raw:
            try:
                r.close() if hasattr(r, 'close') else os.close(r)
            except OSError:
                pass
        for s in (self.wl_shaper, self.ipc_shaper):
            try:
                s.close()
            except Exception:
                pass
        try:
            if self.sentinel:
                self.sentinel.close()
        finally:
            self.segel.stop()


def dump_case(path, profile, actions, error, seed=0):
    """Write a test case as JSON so repro.py can replay it."""
    def enc(x):
        if isinstance(x, Profile):
            return {'profile': x.__dict__}
        if isinstance(x, (list, tuple)):
            return [enc(y) for y in x]
        return x
    with open(path, 'w') as f:
        json.dump({'profile': profile.__dict__, 'actions': enc(actions), 'seed': seed, 'error': str(error)}, f, indent=1)


def load_case(path):
    d = json.load(open(path))

    def dec(x):
        if isinstance(x, dict) and 'profile' in x:
            return Profile(**x['profile'])
        if isinstance(x, list):
            return tuple(dec(y) for y in x)
        return x
    return Profile(**d['profile']), [dec(a) for a in d['actions']], d.get('error'), d.get('seed', 0)
