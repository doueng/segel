"""A small raw Wayland wire-protocol client: enough of wl_*, xdg_* and
data-control to map SHM toplevels, resize, copy and drag, and to send
deliberately malformed bytes. No libwayland, so nothing on the client side
validates what it sends."""
import array
import mmap
import os
import select
import socket
import struct
import time

# Request opcodes, by interface.
DISPLAY_SYNC, DISPLAY_GET_REGISTRY = 0, 1
REGISTRY_BIND = 0
COMPOSITOR_CREATE_SURFACE = 0
SHM_CREATE_POOL = 0
POOL_CREATE_BUFFER, POOL_DESTROY, POOL_RESIZE = 0, 1, 2
BUFFER_DESTROY = 0
SURFACE_DESTROY, SURFACE_ATTACH, SURFACE_DAMAGE, SURFACE_FRAME, SURFACE_COMMIT = 0, 1, 2, 3, 6
WM_BASE_GET_XDG_SURFACE, WM_BASE_PONG = 2, 3
XDG_SURFACE_DESTROY, XDG_SURFACE_GET_TOPLEVEL, XDG_SURFACE_ACK = 0, 1, 4
TOPLEVEL_DESTROY, TOPLEVEL_SET_TITLE, TOPLEVEL_SET_APP_ID = 0, 2, 3
TOPLEVEL_SET_MAX, TOPLEVEL_SET_MIN, TOPLEVEL_SET_MAXIMIZED = 7, 8, 9
TOPLEVEL_SET_FULLSCREEN, TOPLEVEL_UNSET_FULLSCREEN = 11, 12
DDM_CREATE_SOURCE, DDM_GET_DEVICE = 0, 1
SOURCE_OFFER, SOURCE_DESTROY = 0, 1
DEVICE_START_DRAG, DEVICE_SET_SELECTION = 0, 1
DC_CREATE_SOURCE, DC_GET_DEVICE = 0, 1
DC_DEVICE_SET_SELECTION = 0
DC_SOURCE_OFFER = 0
DC_OFFER_RECEIVE = 0

ARGB8888 = 0

# What must happen but has no promised speed waits this long: only a hang does.
HANG_S = 30.0


def wait_for(pred):
    """Poll pred() until it holds, at most HANG_S; what it gave last."""
    end = time.monotonic() + HANG_S
    while not (got := pred()) and time.monotonic() < end:
        time.sleep(0.05)
    return got


class ProtocolError(Exception):
    pass


def _string(s):
    b = s.encode() + b'\0'
    pad = (-len(b)) % 4
    return struct.pack('<I', len(b)) + b + b'\0' * pad


def message(obj, opcode, payload=b''):
    size = 8 + len(payload)
    return struct.pack('<IHH', obj, opcode, size) + payload


class Client:
    """One Wayland connection. `sock` may be a socket to segel or to a shaper
    proxy in front of it. Events are parsed generically by their size field,
    and the few that matter (globals, pings, configures, callbacks, errors,
    data-source sends) are acted on unless the client is frozen."""

    def __init__(self, path, *, auto=True):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(5)
        self.sock.connect(path)
        self.sock.setblocking(False)
        self.next_id = 2
        self.objects = {1: 'wl_display'}
        self.globals = {}
        self.bound = {}
        self.inbuf = b''
        self.infds = []
        self.outq = []          # (bytes, fds)
        self.auto = auto        # answer pings and configures
        self.frozen = False     # stop reading entirely
        self.closed = False
        self.error = None
        self.configures = {}    # xdg_surface id -> last serial
        self.wins_by_xdg = {}   # xdg_surface id -> the window toplevel() made
        self.toplevel_size = {} # toplevel id -> (w, h)
        self.done_callbacks = set()
        self.sends = 0
        self.pings = 0
        self.offers = []

    # -- plumbing ---------------------------------------------------------
    def new_id(self, iface):
        i = self.next_id
        self.next_id += 1
        self.objects[i] = iface
        return i

    def send(self, data, fds=(), own=False):
        """Queue a message; with own=True the fds are closed once sent."""
        self.outq.append((data, list(fds), own))
        self.flush()

    def flush(self):
        while self.outq and not self.closed:
            data, fds, own = self.outq[0]
            try:
                if fds:
                    n = self.sock.sendmsg([data], [(socket.SOL_SOCKET, socket.SCM_RIGHTS,
                                                    array.array('i', fds))])
                else:
                    n = self.sock.send(data)
            except BlockingIOError:
                return False
            except OSError as e:
                self.closed = True
                self.error = self.error or f'send: {e}'
                return False
            if own:
                for fd in fds:
                    os.close(fd)
            if n < len(data):
                self.outq[0] = (data[n:], [], False)
            else:
                self.outq.pop(0)
        return True

    def pump(self, seconds=0.0):
        """Read and handle events for up to `seconds`."""
        end = time.monotonic() + seconds
        while not self.closed:
            self.flush()
            if self.frozen:
                if time.monotonic() >= end:
                    return
                time.sleep(min(0.005, max(0, end - time.monotonic())))
                continue
            left = max(0.0, end - time.monotonic())
            r, _, _ = select.select([self.sock], [], [], left)
            if not r:
                return
            try:
                data, anc, _, _ = self.sock.recvmsg(65536, socket.CMSG_SPACE(28 * 4))
            except BlockingIOError:
                continue
            except OSError as e:
                self.closed = True
                self.error = self.error or f'recv: {e}'
                return
            for level, typ, cdata in anc:
                if level == socket.SOL_SOCKET and typ == socket.SCM_RIGHTS:
                    fds = array.array('i')
                    fds.frombytes(cdata[:len(cdata) - (len(cdata) % fds.itemsize)])
                    self.infds.extend(fds)
            if not data:
                self.closed = True
                self.error = self.error or 'eof'
                return
            self.inbuf += data
            self._parse()
            if time.monotonic() >= end:
                return

    def _parse(self):
        while len(self.inbuf) >= 8:
            obj, op, size = struct.unpack_from('<IHH', self.inbuf)
            if size < 8 or len(self.inbuf) < size:
                return
            body = self.inbuf[8:size]
            self.inbuf = self.inbuf[size:]
            self._event(obj, op, body)

    def _event(self, obj, op, body):
        iface = self.objects.get(obj)
        if iface == 'wl_display' and op == 0:
            oid, code = struct.unpack_from('<II', body)
            n = struct.unpack_from('<I', body, 8)[0]
            msg = body[12:12 + n - 1].decode(errors='replace')
            self.error = f'protocol error obj {oid} code {code}: {msg}'
        elif iface == 'wl_registry' and op == 0:
            name = struct.unpack_from('<I', body)[0]
            n = struct.unpack_from('<I', body, 4)[0]
            iname = body[8:8 + n - 1].decode()
            ver = struct.unpack_from('<I', body, 8 + n + ((-n) % 4))[0]
            self.globals[iname] = (name, ver)
        elif iface == 'wl_callback' and op == 0:
            self.done_callbacks.add(obj)
        elif iface == 'xdg_wm_base' and op == 0:
            self.pings += 1
            if self.auto:
                self.send(message(obj, WM_BASE_PONG, body[:4]))
        elif iface == 'xdg_surface' and op == 0:
            serial = struct.unpack_from('<I', body)[0]
            self.configures[obj] = serial
            if self.auto:
                self.send(message(obj, XDG_SURFACE_ACK, struct.pack('<I', serial)))
                # A real client commits right after acking (an ack applies on
                # the next commit), so segel's configure barrier can complete.
                win = self.wins_by_xdg.get(obj)
                if win and win.get('bufs'):
                    self.send(message(win['surface'], SURFACE_COMMIT))
        elif iface == 'xdg_toplevel' and op == 0:
            w, h = struct.unpack_from('<ii', body)
            self.toplevel_size[obj] = (w, h)
        elif iface in ('wl_data_source', 'zwlr_data_control_source_v1') and op == (1 if iface == 'wl_data_source' else 0):
            # send(mime, fd): the fd is ours to write and close
            if self.infds:
                fd = self.infds.pop(0)
                self.sends += 1
                if self.auto:
                    try:
                        os.set_blocking(fd, False)
                        os.write(fd, b'segel-netem clipboard payload')
                    except OSError:
                        pass
                    os.close(fd)
                else:
                    self.held_fds = getattr(self, 'held_fds', []) + [fd]
        elif iface == 'zwlr_data_control_device_v1' and op == 0:
            oid = struct.unpack_from('<I', body)[0]
            self.objects[oid] = 'zwlr_data_control_offer_v1'
            self.offers.append(oid)
        elif iface == 'wl_data_device' and op == 0:
            oid = struct.unpack_from('<I', body)[0]
            self.objects[oid] = 'wl_data_offer'
        elif iface == 'wl_display' and op == 1:
            self.objects.pop(struct.unpack_from('<I', body)[0], None)

    def roundtrip(self, timeout=2.0):
        cb = self.new_id('wl_callback')
        self.send(message(1, DISPLAY_SYNC, struct.pack('<I', cb)))
        end = time.monotonic() + timeout
        while cb not in self.done_callbacks and not self.closed and time.monotonic() < end:
            self.pump(0.02)
        return cb in self.done_callbacks

    def close(self):
        if not self.closed:
            self.closed = True
            try:
                self.sock.close()
            except OSError:
                pass
        for _, fds, own in self.outq:
            if own:
                self.infds.extend(fds)
        self.outq = []
        for fd in self.infds + getattr(self, 'held_fds', []):
            try:
                os.close(fd)
            except OSError:
                pass
        self.infds = []

    def reset(self):
        """Abort the connection with RST instead of FIN where possible."""
        try:
            self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack('ii', 1, 0))
        except OSError:
            pass
        self.close()

    # -- setup ------------------------------------------------------------
    def setup(self, timeout=HANG_S):
        reg = self.new_id('wl_registry')
        self.send(message(1, DISPLAY_GET_REGISTRY, struct.pack('<I', reg)))
        if not self.roundtrip(timeout):
            raise ProtocolError(f'no registry roundtrip ({self.error})')
        self.registry = reg
        for iface, ver in [('wl_compositor', 4), ('wl_shm', 1), ('xdg_wm_base', 2),
                           ('wl_seat', 5), ('wl_data_device_manager', 3),
                           ('zwlr_data_control_manager_v1', 2)]:
            if iface in self.globals:
                name, gver = self.globals[iface]
                self.bound[iface] = self.bind(name, iface, min(ver, gver))
        return self

    def bind(self, name, iface, ver):
        oid = self.new_id(iface)
        self.send(message(self.registry, REGISTRY_BIND,
                          struct.pack('<I', name) + _string(iface) + struct.pack('<II', ver, oid)))
        return oid

    # -- surfaces ---------------------------------------------------------
    def shm_buffer(self, w, h, color=0xff336699):
        stride = w * 4
        size = max(stride * h, 4)
        fd = os.memfd_create('segel-netem', os.MFD_CLOEXEC)
        os.ftruncate(fd, size)
        with mmap.mmap(fd, size) as m:
            m.write(struct.pack('<I', color) * (size // 4))
        pool = self.new_id('wl_shm_pool')
        self.send(message(self.bound['wl_shm'], SHM_CREATE_POOL, struct.pack('<Ii', pool, size)), [fd], own=True)
        buf = self.new_id('wl_buffer')
        self.send(message(pool, POOL_CREATE_BUFFER, struct.pack('<Iiiiii', buf, 0, w, h, stride, ARGB8888)))
        self.send(message(pool, POOL_DESTROY))
        return buf

    def toplevel(self, app_id='netem.client', title='netem'):
        surf = self.new_id('wl_surface')
        self.send(message(self.bound['wl_compositor'], COMPOSITOR_CREATE_SURFACE, struct.pack('<I', surf)))
        xs = self.new_id('xdg_surface')
        self.send(message(self.bound['xdg_wm_base'], WM_BASE_GET_XDG_SURFACE, struct.pack('<II', xs, surf)))
        tl = self.new_id('xdg_toplevel')
        self.send(message(xs, XDG_SURFACE_GET_TOPLEVEL, struct.pack('<I', tl)))
        self.send(message(tl, TOPLEVEL_SET_APP_ID, _string(app_id)))
        self.send(message(tl, TOPLEVEL_SET_TITLE, _string(title)))
        self.send(message(surf, SURFACE_COMMIT))
        win = {'surface': surf, 'xdg': xs, 'toplevel': tl, 'fds': []}
        self.wins_by_xdg[xs] = win
        return win

    def map(self, win, w=400, h=300, timeout=2.0):
        end = time.monotonic() + timeout
        while win['xdg'] not in self.configures and not self.closed and time.monotonic() < end:
            self.pump(0.02)
        if win['xdg'] not in self.configures:
            return False
        sw, sh = self.toplevel_size.get(win['toplevel'], (0, 0))
        self.attach(win, sw or w, sh or h)
        return True

    def attach(self, win, w, h, frame=True):
        w, h = max(1, w), max(1, h)
        buf = self.shm_buffer(w, h)
        win.setdefault('bufs', []).append(buf)
        self.send(message(win['surface'], SURFACE_ATTACH, struct.pack('<Iii', buf, 0, 0)))
        self.send(message(win['surface'], SURFACE_DAMAGE, struct.pack('<iiii', 0, 0, w, h)))
        cb = None
        if frame:
            cb = self.new_id('wl_callback')
            self.send(message(win['surface'], SURFACE_FRAME, struct.pack('<I', cb)))
        self.send(message(win['surface'], SURFACE_COMMIT))
        while len(win['bufs']) > 3:
            # Older buffers are released by now; destroying them lets segel
            # drop its mapping, as a real client does.
            self.send(message(win['bufs'].pop(0), BUFFER_DESTROY))
        return cb

    def set_title(self, win, title):
        self.send(message(win['toplevel'], TOPLEVEL_SET_TITLE, _string(title)))
        self.send(message(win['surface'], SURFACE_COMMIT))

    def set_fullscreen(self, win, on):
        if on:
            self.send(message(win['toplevel'], TOPLEVEL_SET_FULLSCREEN, struct.pack('<I', 0)))
        else:
            self.send(message(win['toplevel'], TOPLEVEL_UNSET_FULLSCREEN))

    def set_maximized(self, win):
        self.send(message(win['toplevel'], TOPLEVEL_SET_MAXIMIZED))

    def set_size_hints(self, win, minw, minh, maxw, maxh):
        self.send(message(win['toplevel'], TOPLEVEL_SET_MIN, struct.pack('<ii', minw, minh)))
        self.send(message(win['toplevel'], TOPLEVEL_SET_MAX, struct.pack('<ii', maxw, maxh)))
        self.send(message(win['surface'], SURFACE_COMMIT))

    def destroy(self, win):
        self.send(message(win['toplevel'], TOPLEVEL_DESTROY))
        self.send(message(win['xdg'], XDG_SURFACE_DESTROY))
        self.send(message(win['surface'], SURFACE_DESTROY))

    # -- clipboard and drag -------------------------------------------------
    def seat(self):
        return self.bound.get('wl_seat')

    def copy_data_control(self, mimes=('text/plain',)):
        mgr = self.bound.get('zwlr_data_control_manager_v1')
        if not mgr:
            return None
        dev = getattr(self, 'dc_device', None)
        if dev is None:
            dev = self.new_id('zwlr_data_control_device_v1')
            self.send(message(mgr, DC_GET_DEVICE, struct.pack('<II', dev, self.seat())))
            self.dc_device = dev
        src = self.new_id('zwlr_data_control_source_v1')
        self.send(message(mgr, DC_CREATE_SOURCE, struct.pack('<I', src)))
        for m in mimes:
            self.send(message(src, DC_SOURCE_OFFER, _string(m)))
        self.send(message(dev, DC_DEVICE_SET_SELECTION, struct.pack('<I', src)))
        return src

    def paste_data_control(self, mime='text/plain'):
        """Ask for the current selection; return the read end of the pipe."""
        if not self.offers:
            return None
        offer = self.offers[-1]
        r, w = os.pipe()
        self.send(message(offer, DC_OFFER_RECEIVE, _string(mime)), [w], own=True)
        return r

    def start_drag(self, win, serial=1):
        ddm = self.bound.get('wl_data_device_manager')
        if not ddm:
            return None
        dev = getattr(self, 'dd_device', None)
        if dev is None:
            dev = self.new_id('wl_data_device')
            self.send(message(ddm, DDM_GET_DEVICE, struct.pack('<II', dev, self.seat())))
            self.dd_device = dev
        src = self.new_id('wl_data_source')
        self.send(message(ddm, DDM_CREATE_SOURCE, struct.pack('<I', src)))
        self.send(message(src, SOURCE_OFFER, _string('text/plain')))
        self.send(message(dev, DEVICE_START_DRAG, struct.pack('<IIII', src, win['surface'], 0, serial)))
        return src
