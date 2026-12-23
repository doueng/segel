"""A headless segel in a scratch directory, with its own runtime dir, IPC
socket, roder socket and state, and no session bus or autostart. Never the
user's session: it refuses to start if it would share a socket path with
one, and it runs in whatever network namespace the caller is in."""
import ctypes
import os
import shutil
import signal
import socket
import subprocess
import tempfile
import threading
import time

from . import wire
from .wire import HANG_S


def die_with_parent():
    # PR_SET_PDEATHSIG: a killed harness takes its segel and relays with it.
    ctypes.CDLL(None, use_errno=True).prctl(1, signal.SIGKILL)


def segel_binary():
    for c in (os.environ.get('SEGEL_BIN'), shutil.which('segel'),
              '/run/current-system/profile/bin/segel'):
        if c and os.access(c, os.X_OK):
            return c
    raise RuntimeError('no segel binary: set SEGEL_BIN')


class CtlTimeout(Exception):
    pass


def ctl(path, expr, timeout=HANG_S):
    """segel ctl, done in Python so a hang is a timeout and not a stuck
    subprocess. Returns the reply text without its trailing newline."""
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(timeout)
    try:
        s.connect(path)
        s.sendall(expr.encode() + b'\n')
        s.shutdown(socket.SHUT_WR)
        out = b''
        end = time.monotonic() + timeout
        while True:
            s.settimeout(max(0.01, end - time.monotonic()))
            try:
                d = s.recv(65536)
            except socket.timeout:
                raise CtlTimeout(f'no reply to {expr!r} in {timeout}s (got {out[:200]!r})')
            if not d:
                break
            out += d
        return out.decode(errors='replace').rstrip('\n')
    finally:
        s.close()


class Sentinel:
    """A well-behaved client on a clean path that redraws on every frame
    callback, so `gaps` shows whether segel keeps producing frames."""

    def __init__(self, wl_path):
        self.c = wire.Client(wl_path).setup()
        self.win = self.c.toplevel('netem.sentinel', 'sentinel')
        self.c.map(self.win)
        self.stamps = []
        self.stop_flag = False
        self.t = threading.Thread(target=self._run, daemon=True)
        self.t.start()

    def _run(self):
        cb = self.c.attach(self.win, 200, 150)
        color = 0
        while not self.stop_flag and not self.c.closed:
            self.c.pump(0.005)
            if cb in self.c.done_callbacks:
                self.stamps.append(time.monotonic())
                self.c.done_callbacks.discard(cb)
                color = (color + 1) & 0xff
                cb = self.c.attach(self.win, 200, 150)

    def max_gap(self, since):
        s = [t for t in self.stamps if t >= since]
        if not s:
            return float('inf')
        pts = [since] + s + [time.monotonic()]
        return max(b - a for a, b in zip(pts, pts[1:]))

    def close(self):
        self.stop_flag = True
        self.t.join(2)
        self.c.close()


class Segel:
    def __init__(self, keep=False):
        self.dir = tempfile.mkdtemp(prefix='segel-netem.')
        self.keep = keep
        try:
            self._start()
        except BaseException:
            if not keep:
                shutil.rmtree(self.dir, ignore_errors=True)
            raise

    def _start(self):
        self.run_dir = os.path.join(self.dir, 'run')
        os.makedirs(self.run_dir, mode=0o700)
        os.makedirs(os.path.join(self.dir, 'home'))
        self.ipc_path = os.path.join(self.dir, 'segel.sock')
        self.log_path = os.path.join(self.dir, 'segel.log')
        env = {k: v for k, v in os.environ.items()
               if k not in ('WAYLAND_DISPLAY', 'DBUS_SESSION_BUS_ADDRESS',
                            'DISPLAY', 'SEGEL_SOCKET')}
        env.update(RODER_SOCKET=os.path.join(self.dir, 'roder.sock'),
                   SEGEL_LISTEN_SOCKET=self.ipc_path, SEGEL_SOCKET=self.ipc_path,
                   SEGEL_NO_AUTOSTART='1', XDG_RUNTIME_DIR=self.run_dir,
                   XDG_STATE_HOME=os.path.join(self.dir, 'state'),
                   XDG_CONFIG_HOME=os.path.join(self.dir, 'config'),
                   HOME=os.path.join(self.dir, 'home'),
                   DBUS_SESSION_BUS_ADDRESS='unix:path=' + os.path.join(self.dir, 'no-bus'))
        self.env = env
        self.log = open(self.log_path, 'wb')
        self.proc = subprocess.Popen([segel_binary(), '--headless'], env=env, stdout=self.log,
                                     stderr=subprocess.STDOUT, start_new_session=True,
                                     preexec_fn=die_with_parent)
        self.wl_path = None
        end = time.monotonic() + HANG_S
        while time.monotonic() < end:
            if self.proc.poll() is not None:
                raise RuntimeError(f'segel exited at start: {self.tail()}')
            txt = open(self.log_path, errors='replace').read()
            if 'segel ready:' in txt and os.path.exists(self.ipc_path):
                disp = txt.split('WAYLAND_DISPLAY=')[1].split()[0]
                self.wl_path = os.path.join(self.run_dir, disp)
                break
            time.sleep(0.05)
        if not self.wl_path:
            self.stop()
            raise RuntimeError(f'segel did not come up: {self.tail()}')
        self.pid = self.proc.pid

    # -- probes -------------------------------------------------------------
    def alive(self):
        return self.proc.poll() is None

    def exit_status(self):
        rc = self.proc.poll()
        if rc is None:
            return None
        if rc < 0:
            return f'killed by {signal.Signals(-rc).name}'
        return f'exit {rc}'

    def ctl(self, expr, timeout=HANG_S):
        return ctl(self.ipc_path, expr, timeout)

    def fds(self, samples=4):
        """segel's open fds: the least of a few samples 50 ms apart, so a
        ctl connection segel has not reaped yet does not count."""
        best = None
        for i in range(samples):
            try:
                n = len(os.listdir(f'/proc/{self.pid}/fd'))
            except FileNotFoundError:
                return -1
            best = n if best is None else min(best, n)
            if i + 1 < samples:
                time.sleep(0.05)
        return best

    def fd_kinds(self):
        kinds = {}
        try:
            for f in os.listdir(f'/proc/{self.pid}/fd'):
                try:
                    t = os.readlink(f'/proc/{self.pid}/fd/{f}')
                except OSError:
                    continue
                k = t.split(':')[0] if ':' in t else ('memfd' if 'memfd' in t else t.rsplit('/', 1)[0])
                kinds[k] = kinds.get(k, 0) + 1
        except FileNotFoundError:
            pass
        return kinds

    def rss_kb(self):
        try:
            for line in open(f'/proc/{self.pid}/status'):
                if line.startswith('VmRSS:'):
                    return int(line.split()[1])
        except FileNotFoundError:
            return -1
        return -1

    def heap_rss_kb(self):
        """RSS of snabb's heap: the anonymous mapping reserved after segel's
        core image at 0x1000_0000_0000. It grows to a high-water mark (about
        128 MB under bursts of window maps) and keeps it, so leak checks
        subtract it."""
        kb, cur = 0, False
        try:
            for line in open(f'/proc/{self.pid}/smaps'):
                f = line.split()
                if '-' in f[0] and len(f) >= 5 and ':' in f[3]:
                    cur = f[0].startswith('1000') and len(f) == 5
                elif cur and f[0] == 'Rss:':
                    kb += int(f[1])
        except FileNotFoundError:
            return 0
        return kb

    def windows(self):
        return self.ctl('(mapv (juxt :id :class) (segel.main/windows))')

    def window_count(self):
        return int(self.ctl('(count (segel.main/windows))'))

    def perf(self):
        return self.ctl('(segel.main/perf)')

    def tail(self, n=40):
        try:
            lines = open(self.log_path, errors='replace').read().splitlines()
        except FileNotFoundError:
            return ''
        return '\n'.join(lines[-n:])

    def stop(self):
        if self.proc.poll() is None:
            self.proc.send_signal(signal.SIGTERM)
            try:
                self.proc.wait(3)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait()
        self.log.close()
        if not self.keep:
            shutil.rmtree(self.dir, ignore_errors=True)
