"""Network impairment between a client and segel.

A netem profile is what `tc qdisc ... netem` takes: delay, jitter, loss,
reorder, duplication, corruption and rate. Two backends apply it:

* KernelNetem: the client side and segel side are joined by a veth pair
  between two network namespaces, with `tc qdisc netem` on both ends, and the
  Unix stream is relayed over TCP across it. It needs a kernel built with
  CONFIG_NET_SCH_NETEM; only byte streams cross it, so it carries the IPC
  socket ($SEGEL_SOCKET) but not Wayland, whose messages carry fds.

* Shaper: a userspace proxy between two Unix sockets that applies the same
  profile to the byte stream as TCP would present it to the application:
  loss becomes a retransmission stall, reorder and duplication are absorbed
  (TCP reassembles), rate limits throughput, delay and jitter hold each
  chunk, and writes are cut at arbitrary byte boundaries. It passes
  SCM_RIGHTS fds along with the bytes that carry them, which is what a
  Wayland proxy such as waypipe has to do, so Wayland clients can sit behind
  it. On top it can do what no healthy TCP does: partition (black hole, then
  heal), reset, half-close, and truncate.
"""
import array
import os
import random
import select
import socket
import subprocess
import threading
import time
from dataclasses import dataclass, field

from .segel import die_with_parent
from .wire import wait_for


@dataclass
class Profile:
    delay_ms: int = 0
    jitter_ms: int = 0
    loss_pct: float = 0.0
    reorder_pct: float = 0.0
    dup_pct: float = 0.0
    corrupt_pct: float = 0.0
    rate_kbit: int = 0          # 0 = unlimited
    fragment: bool = False      # cut writes at random byte boundaries

    def tc_args(self):
        a = ['netem']
        if self.delay_ms or self.jitter_ms:
            # tc refuses jitter with no base delay, so jitter alone is the delay.
            a += ['delay', f'{self.delay_ms or self.jitter_ms}ms']
            if self.jitter_ms:
                a += [f'{self.jitter_ms}ms', 'distribution', 'normal']
        if self.loss_pct:
            a += ['loss', f'{self.loss_pct:.2f}%']
        if self.reorder_pct and (self.delay_ms or self.jitter_ms):
            a += ['reorder', f'{self.reorder_pct:.2f}%']
        if self.dup_pct:
            a += ['duplicate', f'{self.dup_pct:.2f}%']
        if self.corrupt_pct:
            a += ['corrupt', f'{self.corrupt_pct:.2f}%']
        if self.rate_kbit:
            a += ['rate', f'{self.rate_kbit}kbit']
        return a

    def short(self):
        return ' '.join(self.tc_args()[1:]) or 'clean'


CLEAN = Profile()


def kernel_netem_available():
    """True when this kernel can attach a netem qdisc in a fresh netns."""
    r = subprocess.run(['unshare', '-rn', 'sh', '-c',
                        'ip link set lo up && tc qdisc add dev lo root netem delay 1ms'],
                       capture_output=True, text=True)
    return r.returncode == 0


class _Pipe:
    """One direction of a shaped connection."""

    def __init__(self, shaper, src, dst):
        self.shaper = shaper
        self.src, self.dst = src, dst
        self.queue = []         # (due, bytes, fds)
        self.eof = False
        self.next_free = 0.0    # rate limiter: when the link is free again
        self.bytes = 0


class Shaper:
    """Userspace netem between clients and one Unix socket of segel's.

    listen_path is what clients connect to; target_path is segel's socket.
    profile may be swapped at any time (set_profile), as can a partition.
    """

    def __init__(self, listen_path, target_path, profile=CLEAN, seed=0):
        self.listen_path = listen_path
        self.target_path = target_path
        self.profile = profile
        self.rng = random.Random(seed)
        self.partitioned_until = 0.0
        self.pipes = []
        self.conns = []         # (client_sock, segel_sock)
        self.lock = threading.Lock()
        self.stop_flag = False
        self.truncate_next = 0  # bytes after which to cut the next client->segel chunk
        try:
            os.unlink(listen_path)
        except FileNotFoundError:
            pass
        self.lsock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.lsock.bind(listen_path)
        self.lsock.listen(256)
        self.lsock.setblocking(False)
        self.thread = threading.Thread(target=self._run, daemon=True)
        self.thread.start()

    def set_profile(self, p):
        with self.lock:
            self.profile = p

    def partition(self, ms):
        """Black-hole every connection for ms, then deliver what was held."""
        with self.lock:
            self.partitioned_until = time.monotonic() + ms / 1000.0

    def heal(self):
        """Back to a clean link: what is still queued goes out now, as a
        backlog drains at full speed once the bottleneck is gone."""
        with self.lock:
            self.profile = CLEAN
            self.partitioned_until = 0.0
            now = time.monotonic()
            for p in self.pipes:
                p.queue = [(now, d, f) for _, d, f in p.queue]
                p.next_free = now

    def reset_all(self):
        """Drop every proxied connection with RST on both sides."""
        with self.lock:
            for a, b in self.conns:
                for s in (a, b):
                    try:
                        s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, b'\x01\0\0\0\0\0\0\0')
                        s.close()
                    except OSError:
                        pass
            self.conns.clear()
            self.pipes.clear()

    def idle(self):
        with self.lock:
            return all(not p.queue for p in self.pipes)

    def close(self):
        self.stop_flag = True
        self.thread.join(2)
        self.reset_all()
        self.lsock.close()
        try:
            os.unlink(self.listen_path)
        except FileNotFoundError:
            pass

    # -- the loop ---------------------------------------------------------
    def _delay(self, p):
        d = p.delay_ms + (self.rng.gauss(0, p.jitter_ms) if p.jitter_ms else 0)
        # A lost segment costs TCP one retransmission timeout (200 ms minimum);
        # each further loss of the retransmission doubles it.
        rto = 0.0
        while p.loss_pct and self.rng.random() * 100 < p.loss_pct and rto < 3.2:
            rto = 0.2 if rto == 0 else rto * 2
        return max(0.0, d / 1000.0) + rto

    def _accept(self):
        while True:
            try:
                c, _ = self.lsock.accept()
            except BlockingIOError:
                return
            v = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            try:
                v.connect(self.target_path)
            except OSError:
                c.close()
                v.close()
                continue
            c.setblocking(False)
            v.setblocking(False)
            self.conns.append((c, v))
            self.pipes.append(_Pipe(self, c, v))
            self.pipes.append(_Pipe(self, v, c))

    def _read(self, pipe, now):
        try:
            data, anc, _, _ = pipe.src.recvmsg(65536, socket.CMSG_SPACE(28 * 4))
        except (BlockingIOError, InterruptedError):
            return
        except OSError:
            data, anc = b'', []
        fds = []
        for level, typ, cdata in anc:
            if level == socket.SOL_SOCKET and typ == socket.SCM_RIGHTS:
                a = array.array('i')
                a.frombytes(cdata[:len(cdata) - (len(cdata) % a.itemsize)])
                fds.extend(a)
        if not data:
            pipe.eof = True
            pipe.queue.append((now + self._delay(self.profile), None, fds))
            return
        p = self.profile
        if self.truncate_next and pipe.src is self._client_of(pipe):
            data = data[:self.truncate_next]
            self.truncate_next = 0
        chunks = [data]
        if p.fragment and len(data) > 1:
            cuts = sorted(self.rng.sample(range(1, len(data)), min(len(data) - 1, self.rng.randint(1, 4))))
            chunks = [data[i:j] for i, j in zip([0] + cuts, cuts + [len(data)])]
        due = now
        for i, ch in enumerate(chunks):
            d = self._delay(p)
            if p.rate_kbit:
                tx = len(ch) * 8 / (p.rate_kbit * 1000.0)
                start = max(now, pipe.next_free)
                pipe.next_free = start + tx
                d += pipe.next_free - now
            # TCP preserves order: a chunk never overtakes the one before it.
            due = max(due, now + d)
            pipe.queue.append((due, ch, fds if i == 0 else []))
        pipe.bytes += len(data)

    def _client_of(self, pipe):
        for c, v in self.conns:
            if pipe.src is c or pipe.dst is c:
                return c
        return None

    def _write(self, pipe, now):
        while pipe.queue and pipe.queue[0][0] <= now and now >= self.partitioned_until:
            due, data, fds = pipe.queue[0]
            if data is None:
                try:
                    pipe.dst.shutdown(socket.SHUT_WR)
                except OSError:
                    pass
                pipe.queue.pop(0)
                for fd in fds:
                    os.close(fd)
                continue
            try:
                if fds:
                    n = pipe.dst.sendmsg([data], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array('i', fds))])
                else:
                    n = pipe.dst.send(data)
            except (BlockingIOError, InterruptedError):
                return
            except OSError:
                pipe.queue.clear()
                pipe.eof = True
                return
            for fd in fds:
                os.close(fd)
            if n < len(data):
                pipe.queue[0] = (due, data[n:], [])
                return
            pipe.queue.pop(0)

    def _run(self):
        while not self.stop_flag:
            with self.lock:
                now = time.monotonic()
                self._accept()
                rs = [self.lsock] + [p.src for p in self.pipes if not p.eof and p.src.fileno() >= 0]
                waits = [q[0][0] for q in (p.queue for p in self.pipes) if q]
                for p in self.pipes:
                    if p.src.fileno() >= 0 and p.dst.fileno() >= 0:
                        self._write(p, now)
                dead = [(c, v) for c, v in self.conns
                        if all(p.eof and not p.queue for p in self.pipes if p.src in (c, v))]
                for c, v in dead:
                    self.pipes = [p for p in self.pipes if p.src not in (c, v)]
                    self.conns.remove((c, v))
                    c.close()
                    v.close()
            timeout = 0.05
            if waits:
                timeout = max(0.0, min(timeout, min(waits) - time.monotonic()))
            try:
                r, _, _ = select.select([s for s in rs if s.fileno() >= 0], [], [], timeout)
            except (OSError, ValueError):
                continue
            with self.lock:
                now = time.monotonic()
                for p in list(self.pipes):
                    if p.src in r:
                        self._read(p, now)
                if self.lsock in r:
                    self._accept()


class KernelNetem:
    """tc netem on a veth pair between this netns and a child netns.

    The caller runs inside `unshare -rn` (or as root in a scratch netns).
    A relay in the child netns accepts on listen_path and forwards over TCP to
    10.77.0.1:port, where a relay in this netns forwards to target_path.
    Changing the profile is `tc qdisc change` on both ends."""

    def __init__(self, listen_path, target_path, profile=CLEAN, port=7701):
        self.listen_path, self.target_path, self.port = listen_path, target_path, port
        sh = lambda *a: subprocess.run(a, check=True, capture_output=True)
        # A child netns, held open by a sleeping process we can nsenter.
        self.holder = subprocess.Popen(['unshare', '-n', 'sleep', 'infinity'], preexec_fn=die_with_parent)
        self.client = self.server = self._timer = self.profile = None
        self._closed = False
        self._lock = threading.Lock()
        try:
            self._link(sh, profile)
        except BaseException:
            self.close()
            raise

    def _link(self, sh, profile):
        listen_path, port = self.listen_path, self.port
        # Before unshare has run, the holder's netns is still this one, and
        # moving vn1 there leaves both ends on this side.
        here_ns = os.stat('/proc/self/ns/net').st_ino
        wait_for(lambda: os.stat(f'/proc/{self.holder.pid}/ns/net').st_ino != here_ns)
        self.ns = ['nsenter', '-t', str(self.holder.pid), '-n']
        sh('ip', 'link', 'add', 'vn0', 'type', 'veth', 'peer', 'name', 'vn1')
        sh('ip', 'link', 'set', 'vn1', 'netns', str(self.holder.pid))
        sh('ip', 'addr', 'add', '10.77.0.1/24', 'dev', 'vn0')
        sh('ip', 'link', 'set', 'vn0', 'up')
        sh(*self.ns, 'ip', 'addr', 'add', '10.77.0.2/24', 'dev', 'vn1')
        sh(*self.ns, 'ip', 'link', 'set', 'vn1', 'up')
        sh(*self.ns, 'ip', 'link', 'set', 'lo', 'up')
        # Linux backs a lost segment's retransmission off up to 120 s, so a
        # reply crawling through 30% loss at 64 kbit stayed stuck for 30 s
        # after heal(). Capped at 1 s (kernels from 6.15), a healed link
        # resumes within a second, as the reply properties expect.
        for pre in ([], self.ns):
            subprocess.run(pre + ['sh', '-c', 'echo 1000 > /proc/sys/net/ipv4/tcp_rto_max_ms'],
                           capture_output=True)
        self.set_profile(profile)
        here = os.path.dirname(os.path.abspath(__file__))
        relay = [os.environ.get('PYTHON', 'python3'), '-I', os.path.join(here, 'relay.py')]
        self.server = subprocess.Popen(relay + ['tcp2unix', f'10.77.0.1:{port}', self.target_path],
                                       stdout=subprocess.PIPE, preexec_fn=die_with_parent)
        self.client = subprocess.Popen(self.ns + relay + ['unix2tcp', listen_path, f'10.77.0.1:{port}'],
                                       stdout=subprocess.PIPE, preexec_fn=die_with_parent)
        for p in (self.server, self.client):
            if p.stdout.readline() != b'listening\n':
                raise RuntimeError('a netem relay died before it listened')

    def _cancel_timer(self):
        if self._timer is not None:
            self._timer.cancel()
            self._timer = None

    def set_profile(self, p):
        with self._lock:
            self._cancel_timer()
            if self._closed:
                return
            self._apply_profile(p)

    def _apply_profile(self, p):
        verb = 'add' if self.profile is None else 'change'
        for pre, dev in (([], 'vn0'), (self.ns, 'vn1')):
            subprocess.run(pre + ['tc', 'qdisc', verb, 'dev', dev, 'root'] + p.tc_args(),
                           check=True, capture_output=True)
        self.profile = p

    def partition(self, ms):
        with self._lock:
            self._cancel_timer()
            if self._closed:
                return
            self._apply_profile(Profile(loss_pct=100))

            def _heal_after():
                with self._lock:
                    if not self._closed:
                        self._timer = None
                        self._apply_profile(CLEAN)

            self._timer = threading.Timer(ms / 1000.0, _heal_after)
            self._timer.daemon = True
            self._timer.start()

    def heal(self):
        self.set_profile(CLEAN)

    def idle(self):
        return True

    def close(self):
        with self._lock:
            self._closed = True
            self._cancel_timer()
        for p in filter(None, (self.client, self.server, self.holder)):
            p.kill()
            p.wait()
            if p.stdout:
                p.stdout.close()
        subprocess.run(['ip', 'link', 'del', 'vn0'], capture_output=True)
