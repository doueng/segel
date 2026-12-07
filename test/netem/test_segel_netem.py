"""Hegel properties: segel under random client actions and random netem.

Each test case boots a fresh headless segel, puts a shaper (or kernel netem)
in front of its Wayland and IPC sockets, plays a drawn netem profile and a
drawn list of actions, then heals the network and checks that segel

  * never exits (probed after every action),
  * answers a clean-path segel ctl within RESPONSIVE_S,
  * keeps sending a well-behaved client it shows frame callbacks (FRAME_GAP_S),
  * converges once healed: a new client maps, shaped ctl answers, the window
    list is the sentinel alone, no dropped events,
  * keeps its fd count and RSS near the baseline.

A failing case is shrunk by Hegel and the shrunk one is written to
$SEGEL_NETEM_OUT/<test>.json, which repro.py replays.
"""
import os
import socket
import time

import hegel
import pytest
from hegel import generators as gs

from segel_netem import wire
from segel_netem.actions import IPC_GARBAGE, MALFORMED, SEGEL_OPS, World, dump_case, load_case
from segel_netem.segel import ctl
from segel_netem.shaper import Profile

OUT = os.environ.get('SEGEL_NETEM_OUT', '/tmp/segel-netem-out')
BACKEND = os.environ.get('SEGEL_NETEM_BACKEND', 'shaper')
CASES = int(os.environ.get('SEGEL_NETEM_CASES', '30'))
os.makedirs(OUT, exist_ok=True)
# Every case boots a segel, so generation is slow by Hegel's measure.
SLOW = [hegel.HealthCheck.too_slow]

profiles = gs.builds(
    Profile,
    delay_ms=gs.sampled_from([0, 5, 40, 150, 400]),
    jitter_ms=gs.sampled_from([0, 0, 10, 80]),
    loss_pct=gs.sampled_from([0.0, 0.0, 1.0, 10.0, 30.0]),
    reorder_pct=gs.sampled_from([0.0, 25.0]),
    dup_pct=gs.sampled_from([0.0, 5.0]),
    corrupt_pct=gs.sampled_from([0.0, 0.0, 1.0]),
    rate_kbit=gs.sampled_from([0, 0, 64, 512, 4000]),
    fragment=gs.booleans(),
)

ci = gs.integers(0, 7)
size = gs.tuples(gs.integers(1, 2600), gs.integers(1, 1700))

wayland_actions = gs.one_of(
    gs.tuples(gs.just('connect'), gs.booleans(), gs.integers(0, 6)),
    gs.tuples(gs.just('connect'), gs.just(True), gs.integers(10, 40)),
    gs.tuples(gs.just('resize_storm'), ci, gs.lists(size, min_size=1, max_size=40)),
    gs.tuples(gs.just('hints'), ci, gs.integers(0, 3000), gs.integers(0, 3000),
              gs.integers(0, 3000), gs.integers(0, 3000)),
    gs.tuples(gs.just('fullscreen'), ci, gs.booleans()),
    gs.tuples(gs.just('title_storm'), ci, gs.integers(1, 400)),
    gs.tuples(gs.just('freeze'), ci),
    gs.tuples(gs.just('deaf'), ci),
    gs.tuples(gs.just('thaw_all')),
    gs.tuples(gs.just('disconnect_midframe'), ci),
    gs.tuples(gs.just('vanish'), ci),
    gs.tuples(gs.just('close'), ci),
    gs.tuples(gs.just('copy'), ci, gs.booleans()),
    gs.tuples(gs.just('paste'), ci),
    gs.tuples(gs.just('drag'), ci, gs.integers(0, 5)),
    gs.tuples(gs.just('malformed'), gs.sampled_from(MALFORMED), gs.booleans(), gs.integers(0, 1 << 16)),
    gs.tuples(gs.just('mass_vanish'), gs.integers(1, 16), gs.integers(1, 12)),
)

network_actions = gs.one_of(
    gs.tuples(gs.just('profile'), profiles),
    gs.tuples(gs.just('partition'), gs.sampled_from([100, 500, 1500])),
    gs.tuples(gs.just('sleep'), gs.sampled_from([20, 200, 800])),
)

ipc_actions = gs.one_of(
    gs.tuples(gs.just('segel_storm'), gs.lists(gs.integers(0, len(SEGEL_OPS) - 1), min_size=1, max_size=20)),
    gs.tuples(gs.just('ipc_garbage'), gs.sampled_from(IPC_GARBAGE), gs.integers(0, 40)),
    gs.tuples(gs.just('ipc_burst'), gs.integers(1, 12), gs.integers(1, 64)),
    gs.tuples(gs.just('ipc_reply'), gs.integers(1, 400000), gs.sampled_from([0, 300])),
    gs.tuples(gs.just('subscriber_overflow'), gs.integers(1, 30000), gs.sampled_from([0, 500])),
)


def play(tc, name, actions_gen, max_actions):
    profile = tc.draw(profiles, name='profile')
    actions = tc.draw(gs.lists(actions_gen, max_size=max_actions), name='actions')
    seed = tc.draw(gs.integers(0, 1 << 16), name='seed')
    w = World(backend=BACKEND, seed=seed)
    try:
        w.run(profile, actions)
        w.heal_and_check()
    except AssertionError as e:
        dump_case(os.path.join(OUT, name + '.json'), profile, w.log, e)
        raise
    finally:
        tc.note(f'worst clean ctl {w.worst_ctl * 1000:.0f} ms; segel log tail:\n{w.segel.tail(15)}')
        w.close()


# Small, quick actions: the smoke property.
smoke_actions = gs.one_of(
    gs.tuples(gs.just('connect'), gs.booleans(), gs.integers(0, 4)),
    gs.tuples(gs.just('resize_storm'), ci, gs.lists(size, min_size=1, max_size=10)),
    gs.tuples(gs.just('title_storm'), ci, gs.integers(1, 50)),
    gs.tuples(gs.just('freeze'), ci),
    gs.tuples(gs.just('thaw_all')),
    gs.tuples(gs.just('vanish'), ci),
    gs.tuples(gs.just('close'), ci),
    gs.tuples(gs.just('malformed'), gs.sampled_from(MALFORMED), gs.booleans(), gs.integers(0, 1 << 16)),
    gs.tuples(gs.just('segel_storm'), gs.lists(gs.integers(0, len(SEGEL_OPS) - 1), min_size=1, max_size=5)),
    network_actions,
)


@hegel.test(test_cases=CASES, suppress_health_check=SLOW)
def test_smoke(tc):
    play(tc, 'smoke', smoke_actions, 6)


@hegel.test(test_cases=CASES, suppress_health_check=SLOW)
def test_wayland_clients_under_netem(tc):
    play(tc, 'wayland', gs.one_of(wayland_actions, network_actions), 14)


@hegel.test(test_cases=CASES, suppress_health_check=SLOW)
def test_ipc_under_netem(tc):
    play(tc, 'ipc', gs.one_of(ipc_actions, network_actions), 14)


# -- focused IPC properties: one knob each, so Hegel shrinks to a threshold ----

def read_all(s, timeout):
    s.settimeout(timeout)
    out = b''
    try:
        while True:
            d = s.recv(65536)
            if not d:
                return out, True
            out += d
    except (socket.timeout, OSError):
        return out, False


@hegel.test(test_cases=CASES, suppress_health_check=SLOW)
def test_ipc_replies_arrive_whole(tc):
    """A ctl reply of n characters arrives whole, newline-terminated, to a
    reader behind the drawn link."""
    profile = tc.draw(profiles, name='profile')
    n = tc.draw(gs.integers(1, 1 << 20), name='reply_chars')
    w = World(backend=BACKEND)
    try:
        w.ipc_shaper.set_profile(profile)
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.connect(w.ipc_shaped)
        s.sendall(f'(apply str (repeat {n} "y"))\n'.encode())
        s.shutdown(socket.SHUT_WR)
        out, eof = read_all(s, 20)
        s.close()
        tc.note(f'got {len(out)} of {n + 3} bytes, eof {eof}')
        assert out == b'"' + b'y' * n + b'"\n', f'reply of {n} chars arrived as {len(out)} bytes'
        w.probe('reply')
    finally:
        w.close()


@hegel.test(test_cases=CASES, suppress_health_check=SLOW)
def test_ipc_serves_with_idle_peers(tc):
    """k connections that never send (a stalled hub, remote panes behind a
    dead link) must not lock other IPC clients out."""
    profile = tc.draw(profiles, name='profile')
    k = tc.draw(gs.integers(0, 64), name='idle_peers')
    w = World(backend=BACKEND)
    try:
        w.ipc_shaper.set_profile(profile)
        w.do_ipc_garbage('idle_hold', k)
        time.sleep(0.5)
        w.probe(f'{k} idle IPC peers')
    finally:
        w.close()


@hegel.test(test_cases=CASES, suppress_health_check=SLOW)
def test_ipc_burst_is_served(tc):
    """c clients each pipelining r requests, delivered together as after a
    stall, all get r replies; afterwards segel holds no extra fds and still
    takes long (>512 byte) requests."""
    profile = tc.draw(profiles, name='profile')
    c = tc.draw(gs.integers(1, 12), name='clients')
    r = tc.draw(gs.integers(1, 120), name='requests_each')
    long_frac = tc.draw(gs.sampled_from([0, 0, 8]), name='long_requests_each')
    w = World(backend=BACKEND)
    try:
        w.ipc_shaper.set_profile(profile)
        w.ipc_shaper.partition(300)
        socks = []
        for _ in range(c):
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.connect(w.ipc_shaped)
            s.sendall(b'(segel.main/focused)\n' * r + (b'(count "' + b'z' * 700 + b'")\n') * long_frac)
            s.shutdown(socket.SHUT_WR)
            socks.append(s)
        got = [read_all(s, 4)[0].count(b'\n') for s in socks]
        for s in socks:
            s.close()
        w.ipc_shaper.heal()
        time.sleep(0.5)
        tc.note(f'replies per client {got} of {r + long_frac}; segel fds {w.base_fds} -> {w.segel.fds()}')
        assert all(g == r + long_frac for g in got), f'replies lost: {got} of {r + long_frac} each'
        assert w.segel.fds() <= w.base_fds + 1, f'fds {w.base_fds} -> {w.segel.fds()} after clients left'
        big = ctl(w.ipc_shaped, '(count "' + 'q' * 700 + '")', 3)
        assert big == '700', f'a 700-byte request afterwards got {big!r}'
        w.probe('burst')
    finally:
        w.close()


@hegel.test(test_cases=max(1, CASES // 2), suppress_health_check=SLOW)
def test_mass_disconnect_converges(tc):
    """n clients with m windows each vanish together, as when a relay such
    as waypipe loses its link; segel's window list must drop all of them."""
    n = tc.draw(gs.integers(1, 24), name='clients')
    m = tc.draw(gs.integers(1, 12), name='windows_each')
    w = World(backend=BACKEND)
    try:
        cs = []
        for i in range(n):
            c = wire.Client(w.segel.wl_path).setup()
            c.wins = [c.toplevel(f'relay.app{i}', 'r') for _ in range(m)]
            for x in c.wins:
                c.map(x, timeout=0.5)
            c.roundtrip()
            cs.append(c)
        for c in cs:
            c.reset()
        time.sleep(1.0)
        left = w.segel.window_count() - 1
        tc.note(f'{n * m} windows vanished; {left} ghosts; dropped {w._dropped() - w.dropped0} events')
        assert left == 0, f'{left} ghost windows after {n} clients with {m} windows each vanished'
        w.probe('mass disconnect')
    finally:
        w.close()


@hegel.test(test_cases=max(1, CASES // 3), suppress_health_check=SLOW)
def test_no_growth_over_laps(tc):
    """The same actions six times over: RSS and fds must level off."""
    profile = tc.draw(profiles, name='profile')
    actions = tc.draw(gs.lists(gs.one_of(wayland_actions, ipc_actions), min_size=1, max_size=6), name='actions')
    w = World(backend=BACKEND)
    try:
        w.laps(profile, actions)
    except AssertionError as e:
        dump_case(os.path.join(OUT, 'laps.json'), profile, actions, e)
        raise
    finally:
        tc.note(f'lap RSS {getattr(w, "lap_rss", None)} fds {getattr(w, "lap_fds", None)}')
        w.close()


# -- regressions: every past finding (repros/), replayed ----------------

REPROS = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'repros')


@pytest.mark.parametrize('case', sorted(os.listdir(REPROS)))
def test_repro(case):
    """Each minimal case in repros/ once broke an invariant; it must pass now."""
    profile, actions, _ = load_case(os.path.join(REPROS, case))
    w = World(backend=BACKEND)
    try:
        w.run(profile, actions)
        w.heal_and_check()
    finally:
        w.close()


@hegel.test(test_cases=CASES, suppress_health_check=SLOW)
def test_everything_under_netem(tc):
    play(tc, 'everything', gs.one_of(wayland_actions, ipc_actions, network_actions), 20)
