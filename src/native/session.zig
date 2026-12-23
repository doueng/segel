//! Session management (direct `seatd` Unix socket client, or elogind /
//! systemd-logind over a pure-Zig D-Bus client with `SCM_RIGHTS`), KMS card
//! auto-detection, and Linux `NETLINK_KOBJECT_UEVENT` hotplug.
//!
//! Replaces `libseat` (+ `libelogind`) and `libudev` with pure Linux syscalls
//! (zero C session or udev libraries).
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys");
const paths = @import("../paths.zig");
const dbus_wire = @import("../bridge/dbus_wire_malm.zig");

// =========================================================================
// Direct seatd binary protocol client (replaces libseat + libelogind)
// =========================================================================

pub const SeatOpcode = enum(u16) {
    client_open_device = 1,
    client_close_device = 2,
    client_disable_seat = 3,
    client_switch_session = 4,
    client_ping = 5,
    server_device_opened = 0x8001,
    server_device_closed = 0x8002,
    server_enable_seat = 0x8003,
    server_disable_seat = 0x8004,
    server_pong = 0x8005,
    server_error = 0x80FF,
};

pub const SeatMsgHdr = extern struct {
    opcode: u16,
    size: u16,
};

pub const OpenedDevice = struct {
    device_id: i32,
    fd: i32,
};

pub const PausedDevice = struct {
    device_id: i32,
    gone: bool,
};

pub const ResumedDevice = struct {
    device_id: i32,
    fd: i32,
};

pub const SeatEvent = union(enum) {
    enable_seat,
    disable_seat,
    pong,
    device_opened: OpenedDevice,
    device_closed,
    device_paused: PausedDevice,
    device_resumed: ResumedDevice,
    err: i32,
};

const CmsgHdr = extern struct {
    len: usize,
    level: i32,
    type: i32,
};

fn cmsgAlign(n: usize) usize {
    return (n + @sizeOf(usize) - 1) & ~@as(usize, @sizeOf(usize) - 1);
}

/// Send raw bytes with an optional `SCM_RIGHTS` file descriptor over a Unix socket.
pub fn sendWithOptionalFd(sock_fd: i32, bytes: []const u8, pass_fd: ?i32) bool {
    var iov = [_]std.posix.iovec_const{.{ .base = bytes.ptr, .len = bytes.len }};
    if (pass_fd) |pfd| {
        const hdr_aligned = cmsgAlign(@sizeOf(CmsgHdr));
        const total = cmsgAlign(hdr_aligned + @sizeOf(i32));
        var ctrl: [64]u8 align(@alignOf(usize)) = @splat(0);
        const chdr: *CmsgHdr = @ptrCast(&ctrl);
        chdr.* = .{ .len = hdr_aligned + @sizeOf(i32), .level = linux.SOL.SOCKET, .type = 1 }; // SCM_RIGHTS = 1
        std.mem.writeInt(i32, ctrl[hdr_aligned..][0..4], pfd, .little);
        const msg: linux.msghdr_const = .{
            .name = null,
            .namelen = 0,
            .iov = &iov,
            .iovlen = 1,
            .control = &ctrl,
            .controllen = total,
            .flags = 0,
        };
        const rc = linux.sendmsg(sock_fd, &msg, linux.MSG.NOSIGNAL);
        return linux.errno(rc) == .SUCCESS and rc == bytes.len;
    } else {
        const rc = linux.sendto(sock_fd, bytes.ptr, bytes.len, linux.MSG.NOSIGNAL, null, 0);
        return linux.errno(rc) == .SUCCESS and rc == bytes.len;
    }
}

pub const SeatdClient = struct {
    fd: i32 = -1,
    active: bool = false,
    pending_events: [8]SeatEvent = undefined,
    pending_head: usize = 0,
    pending_count: usize = 0,

    pub fn initFromFd(fd: i32) SeatdClient {
        return .{ .fd = fd, .active = true };
    }

    pub fn connect(sock_path_opt: ?[]const u8) !SeatdClient {
        var pbuf: [std.posix.PATH_MAX]u8 = undefined;
        const path = sock_path_opt orelse sys.getenv("SEATD_SOCK") orelse try paths.run(&pbuf, "seatd.sock");
        var z: [108]u8 = @splat(0);
        if (path.len >= z.len) return error.NameTooLong;
        @memcpy(z[0..path.len], path);

        const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
        if (@as(isize, @bitCast(rc)) < 0) return error.SocketFailed;
        const fd: i32 = @intCast(rc);
        var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = z };
        if (@as(isize, @bitCast(linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un)))) < 0) {
            _ = linux.close(fd);
            return error.ConnectFailed;
        }
        return .{ .fd = fd, .active = true };
    }

    pub fn close(self: *SeatdClient) void {
        if (self.fd >= 0) _ = linux.close(self.fd);
        self.fd = -1;
        self.active = false;
        self.pending_head = 0;
        self.pending_count = 0;
    }

    fn pushPending(self: *SeatdClient, ev: SeatEvent) void {
        if (self.pending_count >= self.pending_events.len) return;
        const idx = (self.pending_head + self.pending_count) % self.pending_events.len;
        self.pending_events[idx] = ev;
        self.pending_count += 1;
    }

    fn popPending(self: *SeatdClient) ?SeatEvent {
        if (self.pending_count == 0) return null;
        const ev = self.pending_events[self.pending_head];
        self.pending_head = (self.pending_head + 1) % self.pending_events.len;
        self.pending_count -= 1;
        return ev;
    }

    fn recvExact(self: *const SeatdClient, buf: []u8, flags: u32, out_fd: *?i32) enum { ok, would_block, closed_or_err } {
        var got: usize = 0;
        while (got < buf.len) {
            var ctrl: [128]u8 align(@alignOf(usize)) = @splat(0);
            var iov = [_]std.posix.iovec{.{ .base = buf[got..].ptr, .len = buf.len - got }};
            var msg: linux.msghdr = .{
                .name = null,
                .namelen = 0,
                .iov = &iov,
                .iovlen = 1,
                .control = &ctrl,
                .controllen = ctrl.len,
                .flags = 0,
            };
            const cur_flags = if (got == 0) flags else (flags & ~@as(u32, linux.MSG.DONTWAIT));
            const rc = linux.recvmsg(self.fd, &msg, cur_flags | linux.MSG.CMSG_CLOEXEC);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return .closed_or_err;
                    got += rc;
                    var off: usize = 0;
                    const clen: usize = msg.controllen;
                    while (off + @sizeOf(CmsgHdr) <= clen) {
                        const chdr: *const CmsgHdr = @ptrCast(@alignCast(&ctrl[off]));
                        if (chdr.len < @sizeOf(CmsgHdr) or off + chdr.len > clen) break;
                        const data_off = off + cmsgAlign(@sizeOf(CmsgHdr));
                        if (chdr.level == linux.SOL.SOCKET and chdr.type == 1 and data_off + 4 <= off + chdr.len) {
                            const fd = std.mem.readInt(i32, ctrl[data_off..][0..4], .little);
                            if (out_fd.* == null) {
                                out_fd.* = fd;
                            } else {
                                _ = linux.close(fd);
                            }
                        }
                        off += cmsgAlign(chdr.len);
                    }
                },
                .AGAIN => return if (got == 0) .would_block else .closed_or_err,
                .INTR => continue,
                else => return .closed_or_err,
            }
        }
        return .ok;
    }

    fn readOneEvent(self: *SeatdClient, blocking: bool) ?SeatEvent {
        if (self.fd < 0) return null;
        var hdr: SeatMsgHdr = undefined;
        var rx_fd: ?i32 = null;
        const flags: u32 = if (blocking) 0 else linux.MSG.DONTWAIT;
        if (self.recvExact(std.mem.asBytes(&hdr), flags, &rx_fd) != .ok) {
            if (rx_fd) |fd| _ = linux.close(fd);
            return null;
        }
        var payload: [256]u8 = @splat(0);
        const plen: usize = @min(@as(usize, hdr.size), payload.len);
        if (plen > 0) {
            if (self.recvExact(payload[0..plen], 0, &rx_fd) != .ok) {
                if (rx_fd) |fd| _ = linux.close(fd);
                return null;
            }
        }
        // Drain any excess payload beyond 256 bytes safely
        var rem: usize = @as(usize, hdr.size) - plen;
        while (rem > 0) {
            var discard: [64]u8 = undefined;
            const take = @min(rem, discard.len);
            if (self.recvExact(discard[0..take], 0, &rx_fd) != .ok) break;
            rem -= take;
        }

        const op = std.enums.fromInt(SeatOpcode, hdr.opcode) orelse {
            if (rx_fd) |fd| _ = linux.close(fd);
            return null;
        };
        switch (op) {
            .server_enable_seat => {
                if (rx_fd) |fd| _ = linux.close(fd);
                self.active = true;
                return .enable_seat;
            },
            .server_disable_seat => {
                if (rx_fd) |fd| _ = linux.close(fd);
                self.active = false;
                return .disable_seat;
            },
            .server_pong => {
                if (rx_fd) |fd| _ = linux.close(fd);
                return .pong;
            },
            .server_device_opened => {
                const dev_id: i32 = if (plen >= 4) std.mem.readInt(i32, payload[0..4], .little) else -1;
                const fd = rx_fd orelse -1;
                return .{ .device_opened = .{ .device_id = dev_id, .fd = fd } };
            },
            .server_device_closed => {
                if (rx_fd) |fd| _ = linux.close(fd);
                return .device_closed;
            },
            .server_error => {
                if (rx_fd) |fd| _ = linux.close(fd);
                const code: i32 = if (plen >= 4) std.mem.readInt(i32, payload[0..4], .little) else -1;
                return .{ .err = code };
            },
            else => {
                if (rx_fd) |fd| _ = linux.close(fd);
                return null;
            },
        }
    }

    /// Non-blocking poll for seatd VT-switch (`enable_seat`/`disable_seat`) and async events.
    pub fn pollEvent(self: *SeatdClient) ?SeatEvent {
        if (self.popPending()) |ev| return ev;
        return self.readOneEvent(false);
    }

    /// Open a privileged device (`/dev/dri/card*`, `/dev/input/event*`) via seatd
    /// and receive its kernel fd over `SCM_RIGHTS`.
    pub fn openDevice(self: *SeatdClient, path: []const u8) !OpenedDevice {
        if (self.fd < 0 or path.len == 0 or path.len >= 240) return error.InvalidPath;
        var buf: [256]u8 = @splat(0);
        const path_len: u16 = @intCast(path.len + 1);
        const hdr: SeatMsgHdr = .{
            .opcode = @intFromEnum(SeatOpcode.client_open_device),
            .size = path_len,
        };
        @memcpy(buf[0..@sizeOf(SeatMsgHdr)], std.mem.asBytes(&hdr));
        @memcpy(buf[@sizeOf(SeatMsgHdr) .. @sizeOf(SeatMsgHdr) + path.len], path);
        buf[@sizeOf(SeatMsgHdr) + path.len] = 0;
        const total = @sizeOf(SeatMsgHdr) + path_len;
        if (!sendWithOptionalFd(self.fd, buf[0..total], null)) return error.SendFailed;

        var guard: usize = 0;
        while (guard < 16) : (guard += 1) {
            const ev = self.readOneEvent(true) orelse return error.Disconnected;
            switch (ev) {
                .device_opened => |dev| {
                    if (dev.fd < 0) return error.MissingFd;
                    return dev;
                },
                .err => return error.SeatdError,
                else => self.pushPending(ev),
            }
        }
        return error.ProtocolTimeout;
    }

    /// Close a previously opened seatd device by its `device_id`.
    pub fn closeDevice(self: *SeatdClient, device_id: i32) bool {
        if (self.fd < 0 or device_id < 0) return false;
        const Req = extern struct { hdr: SeatMsgHdr, device_id: i32 };
        const req: Req = .{
            .hdr = .{ .opcode = @intFromEnum(SeatOpcode.client_close_device), .size = @sizeOf(i32) },
            .device_id = device_id,
        };
        if (!sendWithOptionalFd(self.fd, std.mem.asBytes(&req), null)) return false;

        var guard: usize = 0;
        while (guard < 16) : (guard += 1) {
            const ev = self.readOneEvent(true) orelse return false;
            switch (ev) {
                .device_closed => return true,
                .err => return false,
                else => self.pushPending(ev),
            }
        }
        return false;
    }

    /// Acknowledge a `server_disable_seat` event so seatd can complete the VT switch.
    pub fn disableSeatAck(self: *const SeatdClient) bool {
        if (self.fd < 0) return false;
        const hdr: SeatMsgHdr = .{
            .opcode = @intFromEnum(SeatOpcode.client_disable_seat),
            .size = 0,
        };
        return sendWithOptionalFd(self.fd, std.mem.asBytes(&hdr), null);
    }

    /// Synchronous health-check round-trip against seatd.
    pub fn ping(self: *SeatdClient) bool {
        if (self.fd < 0) return false;
        const hdr: SeatMsgHdr = .{
            .opcode = @intFromEnum(SeatOpcode.client_ping),
            .size = 0,
        };
        if (!sendWithOptionalFd(self.fd, std.mem.asBytes(&hdr), null)) return false;

        var guard: usize = 0;
        while (guard < 16) : (guard += 1) {
            const ev = self.readOneEvent(true) orelse return false;
            switch (ev) {
                .pong => return true,
                .err => return false,
                else => self.pushPending(ev),
            }
        }
        return false;
    }

    pub fn switchVt(self: *const SeatdClient, vt: i32) bool {
        if (self.fd < 0 or vt <= 0) return false;
        const Req = extern struct { hdr: SeatMsgHdr, session: i32 };
        const req: Req = .{
            .hdr = .{ .opcode = @intFromEnum(SeatOpcode.client_switch_session), .size = @sizeOf(i32) },
            .session = vt,
        };
        return sendWithOptionalFd(self.fd, std.mem.asBytes(&req), null);
    }
};

// =========================================================================
// elogind / systemd-logind D-Bus session client (replaces libseat's logind
// backend + libelogind): SASL EXTERNAL, NEGOTIATE_UNIX_FD and the
// org.freedesktop.login1 Session calls over the system bus socket.
// =========================================================================

/// The DRM character device major: PauseDevice/ResumeDevice on it is the
/// session going away and coming back (VT switch).
pub const DRM_MAJOR: u32 = 226;
pub const INPUT_MAJOR: u32 = 13;

const login1_dest = "org.freedesktop.login1";
const login1_manager_path = "/org/freedesktop/login1";
const login1_manager_iface = "org.freedesktop.login1.Manager";
const login1_session_iface = "org.freedesktop.login1.Session";
const login1_seat_iface = "org.freedesktop.login1.Seat";
const dbus_flag_no_reply_expected: u8 = 0x1;
const dbus_hdr_unix_fds: u8 = 9;

/// Little-endian D-Bus marshaller: alignment is relative to `buf[0]`, which
/// is the message start (header) or the 8-aligned body start (body).
pub const DbusWriter = struct {
    buf: []u8,
    pos: usize = 0,
    overflow: bool = false,

    pub fn pad(self: *DbusWriter, a: usize) void {
        while (self.pos % a != 0) self.putByte(0);
    }
    pub fn putByte(self: *DbusWriter, v: u8) void {
        if (self.pos >= self.buf.len) {
            self.overflow = true;
            return;
        }
        self.buf[self.pos] = v;
        self.pos += 1;
    }
    pub fn putBytes(self: *DbusWriter, s: []const u8) void {
        for (s) |ch| self.putByte(ch);
    }
    pub fn putU32(self: *DbusWriter, v: u32) void {
        self.pad(4);
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, v, .little);
        self.putBytes(&b);
    }
    pub fn putBool(self: *DbusWriter, v: bool) void {
        self.putU32(@intFromBool(v));
    }
    /// `s` or `o`.
    pub fn putString(self: *DbusWriter, s: []const u8) void {
        self.putU32(@intCast(s.len));
        self.putBytes(s);
        self.putByte(0);
    }
    /// `g`.
    pub fn putSig(self: *DbusWriter, s: []const u8) void {
        self.putByte(@intCast(s.len));
        self.putBytes(s);
        self.putByte(0);
    }
    pub fn written(self: *const DbusWriter) []const u8 {
        return self.buf[0..self.pos];
    }
};

/// Little-endian D-Bus unmarshaller over one message body (or header).
pub const DbusReader = struct {
    buf: []const u8,
    pos: usize = 0,

    fn alignTo(self: *DbusReader, a: usize) bool {
        const p = (self.pos + a - 1) / a * a;
        if (p > self.buf.len) return false;
        self.pos = p;
        return true;
    }
    pub fn byte(self: *DbusReader) ?u8 {
        if (self.pos >= self.buf.len) return null;
        self.pos += 1;
        return self.buf[self.pos - 1];
    }
    pub fn u32_(self: *DbusReader) ?u32 {
        if (!self.alignTo(4) or self.pos + 4 > self.buf.len) return null;
        const v = std.mem.readInt(u32, self.buf[self.pos..][0..4], .little);
        self.pos += 4;
        return v;
    }
    pub fn boolean(self: *DbusReader) ?bool {
        return (self.u32_() orelse return null) != 0;
    }
    /// `s` or `o`.
    pub fn string(self: *DbusReader) ?[]const u8 {
        const n = self.u32_() orelse return null;
        const next = dbus_wire.next_after_string(self.pos, self.buf.len, n);
        if (next == 0) return null;
        const s = self.buf[self.pos .. self.pos + n];
        self.pos = next;
        return s;
    }
    /// `g`.
    pub fn signature(self: *DbusReader) ?[]const u8 {
        const n = self.byte() orelse return null;
        if (self.pos + n + 1 > self.buf.len) return null;
        const s = self.buf[self.pos .. self.pos + n];
        self.pos += n + 1;
        return s;
    }
};

pub const DbusFields = struct {
    path: ?[]const u8 = null,
    iface: ?[]const u8 = null,
    member: ?[]const u8 = null,
    error_name: ?[]const u8 = null,
    reply_serial: ?u32 = null,
    dest: ?[]const u8 = null,
    sender: ?[]const u8 = null,
    sig: []const u8 = "",
    unix_fds: u32 = 0,
};

fn putHdrStr(w: *DbusWriter, code: u8, ty: u8, v: []const u8) void {
    w.pad(8);
    w.putByte(code);
    w.putSig(&.{ty});
    if (ty == 'g') w.putSig(v) else w.putString(v);
}

fn putHdrU32(w: *DbusWriter, code: u8, v: u32) void {
    w.pad(8);
    w.putByte(code);
    w.putSig("u");
    w.putU32(v);
}

/// Encode one complete D-Bus message into `out` (null when it does not fit).
pub fn encodeDbusMessage(out: []u8, msg_type: u8, flags: u8, serial: u32, f: DbusFields, body: []const u8) ?[]const u8 {
    var w: DbusWriter = .{ .buf = out };
    w.putByte(dbus_wire.dbus_endian_le);
    w.putByte(msg_type);
    w.putByte(flags);
    w.putByte(dbus_wire.dbus_proto_ver);
    w.putU32(@intCast(body.len));
    w.putU32(serial);
    w.putU32(0); // header fields array length, patched below
    const fields_start = w.pos;
    if (f.path) |v| putHdrStr(&w, dbus_wire.dbus_hdr_path, 'o', v);
    if (f.iface) |v| putHdrStr(&w, dbus_wire.dbus_hdr_interface, 's', v);
    if (f.member) |v| putHdrStr(&w, dbus_wire.dbus_hdr_member, 's', v);
    if (f.error_name) |v| putHdrStr(&w, dbus_wire.dbus_hdr_error_name, 's', v);
    if (f.reply_serial) |v| putHdrU32(&w, dbus_wire.dbus_hdr_reply_serial, v);
    if (f.dest) |v| putHdrStr(&w, dbus_wire.dbus_hdr_destination, 's', v);
    if (f.sender) |v| putHdrStr(&w, dbus_wire.dbus_hdr_sender, 's', v);
    if (f.sig.len > 0) putHdrStr(&w, dbus_wire.dbus_hdr_signature, 'g', f.sig);
    if (f.unix_fds > 0) putHdrU32(&w, dbus_hdr_unix_fds, f.unix_fds);
    if (w.overflow) return null;
    std.mem.writeInt(u32, out[12..16], @intCast(w.pos - fields_start), .little);
    w.pad(8);
    w.putBytes(body);
    if (w.overflow) return null;
    return out[0..w.pos];
}

pub const DbusMessage = struct {
    msg_type: u8 = 0,
    flags: u8 = 0,
    serial: u32 = 0,
    fields: DbusFields = .{},
    body: []const u8 = &.{},
};

pub const FrameStatus = union(enum) { need_more, invalid, len: usize };

/// How long the message at the start of `buf` is, using Malm's verified bounds.
pub fn dbusFrameStatus(buf: []const u8) FrameStatus {
    if (buf.len < 16) return .need_more;
    const body_len = std.mem.readInt(u32, buf[4..8], .little);
    const fields_len = std.mem.readInt(u32, buf[12..16], .little);
    const fb = dbus_wire.frame_bounds(buf[0], buf[3], fields_len, body_len, buf.len);
    if (!fb.valid) return .invalid;
    if (!fb.complete) return .need_more;
    return .{ .len = fb.total_len };
}

/// Parse one complete frame (see `dbusFrameStatus`); slices point into `frame`.
pub fn parseDbusMessage(frame: []const u8) ?DbusMessage {
    if (frame.len < 16 or frame[0] != dbus_wire.dbus_endian_le) return null;
    const body_len = std.mem.readInt(u32, frame[4..8], .little);
    const fields_len = std.mem.readInt(u32, frame[12..16], .little);
    const fb = dbus_wire.frame_bounds(frame[0], frame[3], fields_len, body_len, frame.len);
    if (!fb.valid or !fb.complete) return null;
    var m: DbusMessage = .{
        .msg_type = frame[1],
        .flags = frame[2],
        .serial = std.mem.readInt(u32, frame[8..12], .little),
        .body = frame[fb.body_start..fb.total_len],
    };
    var r: DbusReader = .{ .buf = frame[0..fb.fields_end], .pos = 16 };
    while (r.pos < fb.fields_end) {
        if (!r.alignTo(8) or r.pos >= fb.fields_end) break;
        const code = r.byte() orelse return null;
        const sig = r.signature() orelse return null;
        if (sig.len != 1) return null;
        switch (sig[0]) {
            's', 'o' => {
                const v = r.string() orelse return null;
                switch (code) {
                    dbus_wire.dbus_hdr_path => m.fields.path = v,
                    dbus_wire.dbus_hdr_interface => m.fields.iface = v,
                    dbus_wire.dbus_hdr_member => m.fields.member = v,
                    dbus_wire.dbus_hdr_error_name => m.fields.error_name = v,
                    dbus_wire.dbus_hdr_destination => m.fields.dest = v,
                    dbus_wire.dbus_hdr_sender => m.fields.sender = v,
                    else => {},
                }
            },
            'g' => {
                const v = r.signature() orelse return null;
                if (code == dbus_wire.dbus_hdr_signature) m.fields.sig = v;
            },
            'u' => {
                const v = r.u32_() orelse return null;
                if (code == dbus_wire.dbus_hdr_reply_serial) m.fields.reply_serial = v;
                if (code == dbus_hdr_unix_fds) m.fields.unix_fds = v;
            },
            else => return null,
        }
    }
    return m;
}

fn optEql(a: ?[]const u8, b: []const u8) bool {
    return if (a) |v| std.mem.eql(u8, v, b) else false;
}

pub const PauseKind = enum { pause, force, gone, unknown };

pub const LogindSignal = union(enum) {
    pause_device: struct { major: u32, minor: u32, kind: PauseKind },
    /// `fd` is the device's new fd, owned by whoever pops the signal.
    resume_device: struct { major: u32, minor: u32, fd: i32 },
};

pub const TakenDevice = struct {
    major: u32,
    minor: u32,
    fd: i32,
    inactive: bool,
};

/// Major and minor of a character device node (statx, no libc).
pub fn deviceNumber(path: []const u8) !struct { major: u32, minor: u32 } {
    var z: [256]u8 = @splat(0);
    if (path.len == 0 or path.len >= z.len) return error.InvalidPath;
    @memcpy(z[0..path.len], path);
    var st: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, @ptrCast(&z), 0, .{ .TYPE = true }, &st);
    if (linux.errno(rc) != .SUCCESS) return error.StatFailed;
    if (st.mode & linux.S.IFMT != linux.S.IFCHR) return error.NotCharDevice;
    return .{ .major = st.rdev_major, .minor = st.rdev_minor };
}

pub const ElogindClient = struct {
    fd: i32 = -1,
    serial: u32 = 0,
    active: bool = true,
    session_path_buf: [128]u8 = @splat(0),
    session_path_len: usize = 0,
    rx: [8192]u8 = undefined,
    rx_len: usize = 0,
    rx_fds: [32]i32 = @splat(-1),
    rx_fd_count: usize = 0,
    signals: [32]LogindSignal = undefined,
    sig_head: usize = 0,
    sig_count: usize = 0,
    /// A DRM PauseDevice("pause") waits for `ackPause` (PauseDeviceComplete)
    /// until the compositor has stopped touching the card.
    drm_pause_pending: ?[2]u32 = null,
    /// Devices we released whose PauseDevice("gone") has not come yet. logind
    /// names devices by major:minor, which a recreated node reuses (a restarted
    /// roder's uinput keyboard is 13:68 again), so that late "gone" would
    /// otherwise detach the device opened in its place.
    released: [16]u32 = @splat(0),
    released_count: usize = 0,

    pub const Reply = struct {
        is_error: bool = false,
        body_buf: [512]u8 = undefined,
        body_len: usize = 0,
        sig_buf: [16]u8 = undefined,
        sig_len: usize = 0,
        fds: [4]i32 = @splat(-1),
        fd_count: usize = 0,

        pub fn body(self: *const Reply) []const u8 {
            return self.body_buf[0..self.body_len];
        }
        pub fn sig(self: *const Reply) []const u8 {
            return self.sig_buf[0..self.sig_len];
        }
        /// Take ownership of fd `idx` (an `h` value); the rest are closed by `deinit`.
        pub fn takeFd(self: *Reply, idx: u32) ?i32 {
            if (idx >= self.fd_count) return null;
            const fd = self.fds[idx];
            self.fds[idx] = -1;
            return if (fd >= 0) fd else null;
        }
        pub fn deinit(self: *Reply) void {
            for (self.fds[0..self.fd_count]) |fd| if (fd >= 0) {
                _ = linux.close(fd);
            };
            self.fd_count = 0;
        }
    };

    /// Calls block at most `call_timeout_s` waiting for the bus (SO_RCVTIMEO).
    pub const call_timeout_s = 5;

    pub fn initFromFd(fd: i32) ElogindClient {
        const tv: linux.timeval = .{ .sec = call_timeout_s, .usec = 0 };
        _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.RCVTIMEO, std.mem.asBytes(&tv), @sizeOf(linux.timeval));
        return .{ .fd = fd };
    }

    /// Connect to the system bus (`/run/dbus/system_bus_socket` unless
    /// `DBUS_SYSTEM_BUS_ADDRESS`-style override `sock_path_opt`), authenticate
    /// and say Hello.
    pub fn connect(sock_path_opt: ?[]const u8) !ElogindClient {
        var pbuf: [std.posix.PATH_MAX]u8 = undefined;
        const path = sock_path_opt orelse try paths.run(&pbuf, "dbus/system_bus_socket");
        var z: [108]u8 = @splat(0);
        if (path.len >= z.len) return error.NameTooLong;
        @memcpy(z[0..path.len], path);
        const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
        if (@as(isize, @bitCast(rc)) < 0) return error.SocketFailed;
        const fd: i32 = @intCast(rc);
        var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = z };
        if (@as(isize, @bitCast(linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un)))) < 0) {
            _ = linux.close(fd);
            return error.ConnectFailed;
        }
        var c = initFromFd(fd);
        errdefer c.close();
        try c.handshake();
        return c;
    }

    pub fn close(self: *ElogindClient) void {
        if (self.fd >= 0) _ = linux.close(self.fd);
        for (self.rx_fds[0..self.rx_fd_count]) |fd| if (fd >= 0) {
            _ = linux.close(fd);
        };
        while (self.popSignal()) |s| switch (s) {
            .resume_device => |r| _ = linux.close(r.fd),
            else => {},
        };
        self.fd = -1;
        self.rx_len = 0;
        self.rx_fd_count = 0;
        self.active = false;
    }

    pub fn sessionPath(self: *const ElogindClient) []const u8 {
        return self.session_path_buf[0..self.session_path_len];
    }

    fn setSessionPath(self: *ElogindClient, p: []const u8) !void {
        if (p.len == 0 or p.len > self.session_path_buf.len) return error.BadSessionPath;
        @memcpy(self.session_path_buf[0..p.len], p);
        self.session_path_len = p.len;
    }

    fn sendAll(self: *const ElogindClient, bytes: []const u8) bool {
        return sendWithOptionalFd(self.fd, bytes, null);
    }

    fn readLine(self: *const ElogindClient, out: []u8) ![]const u8 {
        var n: usize = 0;
        while (n < out.len) {
            var ch: [1]u8 = undefined;
            const rc = linux.read(self.fd, &ch, 1);
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                else => return error.AuthReadFailed,
            }
            if (rc == 0) return error.Disconnected;
            out[n] = ch[0];
            n += 1;
            if (n >= 2 and out[n - 2] == '\r' and out[n - 1] == '\n') return out[0 .. n - 2];
        }
        return error.AuthLineTooLong;
    }

    /// SASL EXTERNAL with our uid, NEGOTIATE_UNIX_FD, BEGIN.
    pub fn authenticate(self: *ElogindClient) !void {
        var uid_buf: [16]u8 = undefined;
        const uid_txt = std.fmt.bufPrint(&uid_buf, "{d}", .{linux.getuid()}) catch unreachable;
        var line: [96]u8 = undefined;
        var w: DbusWriter = .{ .buf = &line };
        w.putByte(0);
        w.putBytes("AUTH EXTERNAL ");
        const hex = "0123456789abcdef";
        for (uid_txt) |ch| {
            w.putByte(hex[ch >> 4]);
            w.putByte(hex[ch & 0xf]);
        }
        w.putBytes("\r\n");
        if (!self.sendAll(w.written())) return error.SendFailed;
        var rbuf: [256]u8 = undefined;
        const ok = try self.readLine(&rbuf);
        if (!std.mem.startsWith(u8, ok, "OK ")) return error.AuthRejected;
        if (!self.sendAll("NEGOTIATE_UNIX_FD\r\n")) return error.SendFailed;
        const agree = try self.readLine(&rbuf);
        if (!std.mem.eql(u8, agree, "AGREE_UNIX_FD")) return error.NoUnixFdPassing;
        if (!self.sendAll("BEGIN\r\n")) return error.SendFailed;
    }

    /// authenticate + org.freedesktop.DBus.Hello.
    pub fn handshake(self: *ElogindClient) !void {
        try self.authenticate();
        var r = try self.call("/org/freedesktop/DBus", "org.freedesktop.DBus", "Hello", "org.freedesktop.DBus", "", &.{});
        defer r.deinit();
        if (r.is_error) return error.HelloFailed;
    }

    fn nextSerial(self: *ElogindClient) u32 {
        self.serial +%= 1;
        if (self.serial == 0) self.serial = 1;
        return self.serial;
    }

    fn send(self: *ElogindClient, flags: u8, path: []const u8, iface: []const u8, member: []const u8, dest: []const u8, sig: []const u8, body: []const u8) !u32 {
        var buf: [1024]u8 = undefined;
        const ser = self.nextSerial();
        const bytes = encodeDbusMessage(&buf, dbus_wire.dbus_msg_method_call, flags, ser, .{
            .path = path,
            .iface = iface,
            .member = member,
            .dest = dest,
            .sig = sig,
        }, body) orelse return error.MessageTooLarge;
        if (!self.sendAll(bytes)) return error.SendFailed;
        return ser;
    }

    /// One blocking method call; signals that arrive meanwhile are queued.
    pub fn call(self: *ElogindClient, path: []const u8, iface: []const u8, member: []const u8, dest: []const u8, sig: []const u8, body: []const u8) !Reply {
        const ser = try self.send(0, path, iface, member, dest, sig, body);
        var guard: usize = 0;
        while (guard < 256) : (guard += 1) {
            if (self.processOne(ser)) |reply| return reply;
            switch (self.fillRx(true)) {
                .ok => {},
                .would_block => return error.Timeout,
                .closed => return error.Disconnected,
            }
        }
        return error.ProtocolTimeout;
    }

    fn fillRx(self: *ElogindClient, blocking: bool) enum { ok, would_block, closed } {
        if (self.fd < 0) return .closed;
        if (self.rx_len >= self.rx.len) return .closed; // a frame larger than rx: give up
        var ctrl: [256]u8 align(@alignOf(usize)) = @splat(0);
        var iov = [_]std.posix.iovec{.{ .base = self.rx[self.rx_len..].ptr, .len = self.rx.len - self.rx_len }};
        var msg: linux.msghdr = .{
            .name = null,
            .namelen = 0,
            .iov = &iov,
            .iovlen = 1,
            .control = &ctrl,
            .controllen = ctrl.len,
            .flags = 0,
        };
        const flags: u32 = linux.MSG.CMSG_CLOEXEC | (if (blocking) @as(u32, 0) else linux.MSG.DONTWAIT);
        while (true) {
            const rc = linux.recvmsg(self.fd, &msg, flags);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return .closed;
                    self.rx_len += rc;
                    var off: usize = 0;
                    const clen: usize = msg.controllen;
                    while (off + @sizeOf(CmsgHdr) <= clen) {
                        const chdr: *const CmsgHdr = @ptrCast(@alignCast(&ctrl[off]));
                        if (chdr.len < @sizeOf(CmsgHdr) or off + chdr.len > clen) break;
                        if (chdr.level == linux.SOL.SOCKET and chdr.type == 1) {
                            var p = off + cmsgAlign(@sizeOf(CmsgHdr));
                            while (p + 4 <= off + chdr.len) : (p += 4) {
                                const rfd = std.mem.readInt(i32, ctrl[p..][0..4], .little);
                                if (self.rx_fd_count < self.rx_fds.len) {
                                    self.rx_fds[self.rx_fd_count] = rfd;
                                    self.rx_fd_count += 1;
                                } else _ = linux.close(rfd);
                            }
                        }
                        off += cmsgAlign(chdr.len);
                    }
                    return .ok;
                },
                .INTR => continue,
                .AGAIN => return .would_block,
                else => return .closed,
            }
        }
    }

    fn takeRxFd(self: *ElogindClient) i32 {
        if (self.rx_fd_count == 0) return -1;
        const fd = self.rx_fds[0];
        std.mem.copyForwards(i32, self.rx_fds[0 .. self.rx_fd_count - 1], self.rx_fds[1..self.rx_fd_count]);
        self.rx_fd_count -= 1;
        return fd;
    }

    fn pushSignal(self: *ElogindClient, s: LogindSignal) void {
        if (self.sig_count >= self.signals.len) {
            if (s == .resume_device) _ = linux.close(s.resume_device.fd);
            return;
        }
        self.signals[(self.sig_head + self.sig_count) % self.signals.len] = s;
        self.sig_count += 1;
    }

    fn popSignal(self: *ElogindClient) ?LogindSignal {
        if (self.sig_count == 0) return null;
        const s = self.signals[self.sig_head];
        self.sig_head = (self.sig_head + 1) % self.signals.len;
        self.sig_count -= 1;
        return s;
    }

    /// Consume one buffered frame: the reply to `want_serial` is returned,
    /// login1 Session signals are queued, everything else is dropped.
    fn processOne(self: *ElogindClient, want_serial: ?u32) ?Reply {
        while (true) {
            const st = dbusFrameStatus(self.rx[0..self.rx_len]);
            const len = switch (st) {
                .need_more => return null,
                .invalid => {
                    self.rx_len = 0; // resync impossible: drop the buffer
                    return null;
                },
                .len => |l| l,
            };
            var fds: [4]i32 = @splat(-1);
            var fd_count: usize = 0;
            var reply: ?Reply = null;
            if (parseDbusMessage(self.rx[0..len])) |m| {
                var i: u32 = 0;
                while (i < m.fields.unix_fds) : (i += 1) {
                    const fd = self.takeRxFd();
                    if (fd_count < fds.len) {
                        fds[fd_count] = fd;
                        fd_count += 1;
                    } else if (fd >= 0) _ = linux.close(fd);
                }
                const is_reply = m.msg_type == dbus_wire.dbus_msg_method_return or m.msg_type == dbus_wire.dbus_msg_error;
                if (is_reply and want_serial != null and m.fields.reply_serial == want_serial.?) {
                    var r: Reply = .{ .is_error = m.msg_type == dbus_wire.dbus_msg_error };
                    r.body_len = @min(m.body.len, r.body_buf.len);
                    @memcpy(r.body_buf[0..r.body_len], m.body[0..r.body_len]);
                    r.sig_len = @min(m.fields.sig.len, r.sig_buf.len);
                    @memcpy(r.sig_buf[0..r.sig_len], m.fields.sig[0..r.sig_len]);
                    r.fds = fds;
                    r.fd_count = fd_count;
                    fd_count = 0;
                    reply = r;
                } else if (m.msg_type == dbus_wire.dbus_msg_signal) {
                    self.handleSignal(&m, &fds, fd_count);
                }
            }
            for (fds[0..fd_count]) |fd| if (fd >= 0) {
                _ = linux.close(fd);
            };
            const rem = self.rx_len - len;
            if (rem > 0) std.mem.copyForwards(u8, self.rx[0..rem], self.rx[len..self.rx_len]);
            self.rx_len = rem;
            if (reply) |r| return r;
            if (want_serial == null and self.sig_count > 0) return null;
        }
    }

    fn handleSignal(self: *ElogindClient, m: *const DbusMessage, fds: *[4]i32, fd_count: usize) void {
        if (!optEql(m.fields.iface, login1_session_iface)) return;
        if (self.session_path_len > 0 and !optEql(m.fields.path, self.sessionPath())) return;
        var r: DbusReader = .{ .buf = m.body };
        if (optEql(m.fields.member, "PauseDevice") and std.mem.eql(u8, m.fields.sig, "uus")) {
            const major = r.u32_() orelse return;
            const minor = r.u32_() orelse return;
            const ty = r.string() orelse return;
            const kind: PauseKind = if (std.mem.eql(u8, ty, "pause")) .pause else if (std.mem.eql(u8, ty, "force")) .force else if (std.mem.eql(u8, ty, "gone")) .gone else .unknown;
            if (kind == .pause) {
                // Input devices need no draining: acknowledge at once. The card
                // waits for ackPause, after the compositor stopped flipping.
                if (major == DRM_MAJOR) self.drm_pause_pending = .{ major, minor } else self.pauseDeviceComplete(major, minor);
            }
            if (major == DRM_MAJOR) self.active = false;
            self.pushSignal(.{ .pause_device = .{ .major = major, .minor = minor, .kind = kind } });
        } else if (optEql(m.fields.member, "ResumeDevice") and std.mem.eql(u8, m.fields.sig, "uuh")) {
            const major = r.u32_() orelse return;
            const minor = r.u32_() orelse return;
            const idx = r.u32_() orelse return;
            if (idx >= fd_count or fds[idx] < 0) return;
            const fd = fds[idx];
            fds[idx] = -1;
            if (major == DRM_MAJOR) self.active = true;
            self.pushSignal(.{ .resume_device = .{ .major = major, .minor = minor, .fd = fd } });
        }
    }

    /// Non-blocking: the next queued PauseDevice/ResumeDevice.
    pub fn pollSignal(self: *ElogindClient) ?LogindSignal {
        if (self.popSignal()) |s| return s;
        var guard: usize = 0;
        while (guard < 16) : (guard += 1) {
            _ = self.processOne(null);
            if (self.popSignal()) |s| return s;
            if (self.fillRx(false) != .ok) break;
        }
        _ = self.processOne(null);
        return self.popSignal();
    }

    /// Our session's object path: GetSessionByPID(getpid()), else what
    /// GetSession("auto") names. Never the literal `session/auto` path:
    /// logind takes it as a call target but signals from the real path, so
    /// the AddMatch rule and signal filter must name the real one.
    pub fn resolveSession(self: *ElogindClient) !void {
        var body: [16]u8 = undefined;
        var w: DbusWriter = .{ .buf = &body };
        w.putU32(@intCast(linux.getpid()));
        if (try self.sessionFrom("GetSessionByPID", "u", w.written())) return;
        var aw: DbusWriter = .{ .buf = &body };
        aw.putString("auto");
        if (try self.sessionFrom("GetSession", "s", aw.written())) return;
        return error.NoSession;
    }

    fn sessionFrom(self: *ElogindClient, member: []const u8, sig: []const u8, body: []const u8) !bool {
        var r = try self.call(login1_manager_path, login1_manager_iface, member, login1_dest, sig, body);
        defer r.deinit();
        if (r.is_error or !std.mem.eql(u8, r.sig(), "o")) return false;
        var rd: DbusReader = .{ .buf = r.body() };
        const p = rd.string() orelse return false;
        try self.setSessionPath(p);
        return true;
    }

    /// TakeControl(false) on the session, then subscribe to its signals.
    pub fn takeControl(self: *ElogindClient) !void {
        if (self.session_path_len == 0) try self.resolveSession();
        var body: [8]u8 = undefined;
        var w: DbusWriter = .{ .buf = &body };
        w.putBool(false);
        var r = try self.call(self.sessionPath(), login1_session_iface, "TakeControl", login1_dest, "b", w.written());
        defer r.deinit();
        if (r.is_error) return error.TakeControlFailed;

        var rule_buf: [320]u8 = undefined;
        const rule = std.fmt.bufPrint(&rule_buf, "type='signal',sender='{s}',interface='{s}',path='{s}'", .{ login1_dest, login1_session_iface, self.sessionPath() }) catch return error.NameTooLong;
        var mb: [400]u8 = undefined;
        var mw: DbusWriter = .{ .buf = &mb };
        mw.putString(rule);
        var mr = try self.call("/org/freedesktop/DBus", "org.freedesktop.DBus", "AddMatch", "org.freedesktop.DBus", "s", mw.written());
        defer mr.deinit();
        if (mr.is_error) return error.AddMatchFailed;
    }

    /// Fire-and-forget (no reply expected), so shutdown never waits on the bus.
    pub fn releaseControl(self: *ElogindClient) bool {
        if (self.fd < 0 or self.session_path_len == 0) return false;
        _ = self.send(dbus_flag_no_reply_expected, self.sessionPath(), login1_session_iface, "ReleaseControl", login1_dest, "", &.{}) catch return false;
        return true;
    }

    /// TakeDevice(major, minor): logind opens the node and passes its fd.
    pub fn takeDevice(self: *ElogindClient, major: u32, minor: u32) !TakenDevice {
        var body: [8]u8 = undefined;
        var w: DbusWriter = .{ .buf = &body };
        w.putU32(major);
        w.putU32(minor);
        var r = try self.call(self.sessionPath(), login1_session_iface, "TakeDevice", login1_dest, "uu", w.written());
        defer r.deinit();
        if (r.is_error) return error.TakeDeviceFailed;
        if (!std.mem.eql(u8, r.sig(), "hb")) return error.BadReply;
        var rd: DbusReader = .{ .buf = r.body() };
        const idx = rd.u32_() orelse return error.BadReply;
        const inactive = rd.boolean() orelse return error.BadReply;
        const fd = r.takeFd(idx) orelse return error.MissingFd;
        return .{ .major = major, .minor = minor, .fd = fd, .inactive = inactive };
    }

    pub fn takeDevicePath(self: *ElogindClient, path: []const u8) !TakenDevice {
        const dev = try deviceNumber(path);
        return self.takeDevice(dev.major, dev.minor);
    }

    pub fn releaseDevice(self: *ElogindClient, major: u32, minor: u32) bool {
        var body: [8]u8 = undefined;
        var w: DbusWriter = .{ .buf = &body };
        w.putU32(major);
        w.putU32(minor);
        // Fire-and-forget, as releaseControl.
        _ = self.send(dbus_flag_no_reply_expected, self.sessionPath(), login1_session_iface, "ReleaseDevice", login1_dest, "uu", w.written()) catch return false;
        if (self.released_count == self.released.len) {
            std.mem.copyForwards(u32, self.released[0 .. self.released.len - 1], self.released[1..]);
            self.released_count -= 1;
        }
        self.released[self.released_count] = devKey(major, minor);
        self.released_count += 1;
        return true;
    }

    fn devKey(major: u32, minor: u32) u32 {
        return (major << 20) | (minor & 0xfffff);
    }

    /// True (and forgotten) when a "gone" for major:minor answers our own ReleaseDevice.
    pub fn consumeReleased(self: *ElogindClient, major: u32, minor: u32) bool {
        const key = devKey(major, minor);
        for (self.released[0..self.released_count], 0..) |k, i| {
            if (k != key) continue;
            std.mem.copyForwards(u32, self.released[i .. self.released_count - 1], self.released[i + 1 .. self.released_count]);
            self.released_count -= 1;
            return true;
        }
        return false;
    }

    /// Tell logind we stopped using a paused device (no reply expected).
    pub fn pauseDeviceComplete(self: *ElogindClient, major: u32, minor: u32) void {
        var body: [8]u8 = undefined;
        var w: DbusWriter = .{ .buf = &body };
        w.putU32(major);
        w.putU32(minor);
        _ = self.send(dbus_flag_no_reply_expected, self.sessionPath(), login1_session_iface, "PauseDeviceComplete", login1_dest, "uu", w.written()) catch {};
    }

    /// Acknowledge a pending DRM pause; true when one was pending.
    pub fn ackPause(self: *ElogindClient) bool {
        const p = self.drm_pause_pending orelse return false;
        self.drm_pause_pending = null;
        self.pauseDeviceComplete(p[0], p[1]);
        return true;
    }

    pub fn switchVt(self: *ElogindClient, vt: u32) bool {
        var body: [8]u8 = undefined;
        var w: DbusWriter = .{ .buf = &body };
        w.putU32(vt);
        _ = self.send(dbus_flag_no_reply_expected, "/org/freedesktop/login1/seat/seat0", login1_seat_iface, "SwitchTo", login1_dest, "u", w.written()) catch return false;
        return true;
    }
};

// =========================================================================
// Session: seatd when its socket answers, else elogind over the system bus
// =========================================================================

pub const SessionKind = enum { none, seatd, elogind };

pub const SessionOptions = struct {
    seatd_sock_path: ?[]const u8 = null,
    dbus_sock_path: ?[]const u8 = null,
};

pub fn encodeLogindDevId(major: u32, minor: u32) i32 {
    return @intCast(((major & 0x7ff) << 20) | (minor & 0xfffff));
}

pub const Session = union(SessionKind) {
    none,
    seatd: SeatdClient,
    elogind: ElogindClient,

    /// seatd when `SEATD_SOCK` / `/run/seatd.sock` is reachable, else take
    /// control of our logind session on `/run/dbus/system_bus_socket`.
    pub fn open(opts: SessionOptions) !Session {
        if (SeatdClient.connect(opts.seatd_sock_path)) |s| {
            return .{ .seatd = s };
        } else |_| {}
        var lc = try ElogindClient.connect(opts.dbus_sock_path);
        errdefer lc.close();
        try lc.resolveSession();
        try lc.takeControl();
        return .{ .elogind = lc };
    }

    pub fn kind(self: *const Session) SessionKind {
        return self.*;
    }

    pub fn fd(self: *const Session) i32 {
        return switch (self.*) {
            .none => -1,
            .seatd => |*s| s.fd,
            .elogind => |*e| e.fd,
        };
    }

    pub fn isActive(self: *const Session) bool {
        return switch (self.*) {
            .none => true,
            .seatd => |*s| s.active,
            .elogind => |*e| e.active,
        };
    }

    pub fn openDevice(self: *Session, path: []const u8) !OpenedDevice {
        switch (self.*) {
            .none => return error.NoSession,
            .seatd => |*s| return s.openDevice(path),
            .elogind => |*e| {
                const d = try e.takeDevicePath(path);
                return .{ .device_id = encodeLogindDevId(d.major, d.minor), .fd = d.fd };
            },
        }
    }

    pub fn closeDevice(self: *Session, device_id: i32) bool {
        if (device_id < 0) return false;
        return switch (self.*) {
            .none => false,
            .seatd => |*s| s.closeDevice(device_id),
            .elogind => |*e| blk: {
                const id: u32 = @intCast(device_id);
                break :blk e.releaseDevice(id >> 20, id & 0xfffff);
            },
        };
    }

    /// seatd's events as they are; logind's DRM PauseDevice/ResumeDevice as
    /// disable_seat/enable_seat, and non-DRM (evdev) PauseDevice/ResumeDevice
    /// as device_paused/device_resumed (passing ownership of the new fd on resume).
    pub fn pollEvent(self: *Session) ?SeatEvent {
        switch (self.*) {
            .none => return null,
            .seatd => |*s| return s.pollEvent(),
            .elogind => |*e| {
                while (e.pollSignal()) |sig| switch (sig) {
                    .pause_device => |p| {
                        if (p.major == DRM_MAJOR) return .disable_seat;
                        if (p.kind == .gone and e.consumeReleased(p.major, p.minor)) continue;
                        return .{ .device_paused = .{
                            .device_id = encodeLogindDevId(p.major, p.minor),
                            .gone = p.kind == .gone,
                        } };
                    },
                    .resume_device => |r| {
                        if (r.major == DRM_MAJOR) {
                            // logind gave master back on the fd we hold; the new one is a dup.
                            _ = linux.close(r.fd);
                            return .enable_seat;
                        }
                        // Non-DRM devices (evdev): logind revoked the old fd on pause and
                        // sends a brand-new live fd here; caller takes ownership.
                        return .{ .device_resumed = .{
                            .device_id = encodeLogindDevId(r.major, r.minor),
                            .fd = r.fd,
                        } };
                    },
                };
                return null;
            },
        }
    }

    /// The compositor stopped scanning out: let the VT switch proceed.
    pub fn disableSeatAck(self: *Session) bool {
        return switch (self.*) {
            .none => false,
            .seatd => |*s| s.disableSeatAck(),
            .elogind => |*e| e.ackPause(),
        };
    }

    pub fn switchVt(self: *Session, vt: i32) bool {
        return switch (self.*) {
            .none => false,
            .seatd => |*s| s.switchVt(vt),
            .elogind => |*e| vt > 0 and e.switchVt(@intCast(vt)),
        };
    }

    pub fn close(self: *Session) void {
        switch (self.*) {
            .none => {},
            .seatd => |*s| s.close(),
            .elogind => |*e| {
                _ = e.releaseControl();
                e.close();
            },
        }
        self.* = .none;
    }
};

// =========================================================================
// KMS card auto-detection (/sys/class/drm/cardN-<connector>)
// =========================================================================

/// The first `cardN` among sysfs DRM entry names that has a connector
/// (`cardN-eDP-1`): a display controller, not a render-only GPU.
pub fn pickKmsCard(names: []const []const u8) ?u32 {
    var best: ?u32 = null;
    for (names) |n| {
        if (!std.mem.startsWith(u8, n, "card")) continue;
        const dash = std.mem.indexOfScalar(u8, n, '-') orelse continue;
        if (dash + 1 >= n.len) continue;
        const num = std.fmt.parseInt(u32, n[4..dash], 10) catch continue;
        if (best == null or num < best.?) best = num;
    }
    return best;
}

/// The one card SEGEL_DRM_CARD (`/dev/dri/cardN`) names, opened here rather
/// than through seatd or logind: a test on a vkms card runs beside the live
/// session, which holds the seat. The first to open a card with no DRM master
/// becomes its master. Nonblocking, as seatd opens it: the page-flip events are
/// read until EAGAIN. Null when the variable is unset.
pub fn openNamedCard() !?i32 {
    const path = sys.getenv("SEGEL_DRM_CARD") orelse return null;
    const rc = linux.open(&(try std.posix.toPosixPath(path)), .{ .ACCMODE = .RDWR, .CLOEXEC = true, .NONBLOCK = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return error.OpenDeviceFailed;
    return @intCast(rc);
}

/// `/dev/dri/cardN` of the first KMS card with a connector, else `/dev/dri/card0`.
pub fn detectKmsCard(out: *[32]u8) []const u8 {
    const fallback = "/dev/dri/card0";
    const rc = linux.open("/sys/class/drm", .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return fallback;
    const dfd: i32 = @intCast(rc);
    defer _ = linux.close(dfd);
    var names_store: [64][48]u8 = undefined;
    var names: [64][]const u8 = undefined;
    var count: usize = 0;
    var buf: [4096]u8 align(8) = undefined;
    while (true) {
        const n = linux.getdents64(dfd, &buf, buf.len);
        if (linux.errno(n) != .SUCCESS or n == 0) break;
        var off: usize = 0;
        while (off < n) {
            const d: *const linux.dirent64 = @ptrCast(@alignCast(&buf[off]));
            const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&buf[off + @offsetOf(linux.dirent64, "name")])), 0);
            if (count < names.len and name.len <= names_store[0].len) {
                @memcpy(names_store[count][0..name.len], name);
                names[count] = names_store[count][0..name.len];
                count += 1;
            }
            off += d.reclen;
        }
    }
    const num = pickKmsCard(names[0..count]) orelse return fallback;
    return std.fmt.bufPrint(out, "/dev/dri/card{d}", .{num}) catch fallback;
}

/// True iff `name` is an evdev event node basename (`event0`, `event12`, ...).
pub fn isEventNodeName(name: []const u8) bool {
    if (!std.mem.startsWith(u8, name, "event") or name.len <= "event".len) return false;
    for (name["event".len..]) |ch| {
        if (ch < '0' or ch > '9') return false;
    }
    return true;
}

/// Scan `dir_path` (e.g., `/dev/input`) for `eventN` device nodes and write
/// their numbers sorted ascending into `out_nums`.
pub fn listInputEventNodes(dir_path: [*:0]const u8, out_nums: []u32) usize {
    if (out_nums.len == 0) return 0;
    const rc = linux.open(dir_path, .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return 0;
    const dfd: i32 = @intCast(rc);
    defer _ = linux.close(dfd);

    var count: usize = 0;
    var buf: [4096]u8 align(8) = undefined;
    while (count < out_nums.len) {
        const n = linux.getdents64(dfd, &buf, buf.len);
        if (linux.errno(n) != .SUCCESS or n == 0) break;
        var off: usize = 0;
        while (off < n and count < out_nums.len) {
            const d: *const linux.dirent64 = @ptrCast(@alignCast(&buf[off]));
            const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&buf[off + @offsetOf(linux.dirent64, "name")])), 0);
            if (isEventNodeName(name)) {
                if (std.fmt.parseInt(u32, name["event".len..], 10)) |num| {
                    out_nums[count] = num;
                    count += 1;
                } else |_| {}
            }
            off += d.reclen;
        }
    }
    std.mem.sort(u32, out_nums[0..count], {}, std.sort.asc(u32));
    return count;
}

// =========================================================================
// Direct Linux NETLINK_KOBJECT_UEVENT hotplug monitor (replaces libudev)
// =========================================================================

pub const UeventAction = enum(u8) { unknown, add, remove, change };

pub const Uevent = struct {
    action: UeventAction = .unknown,
    subsystem_buf: [32]u8 = @splat(0),
    subsystem_len: usize = 0,
    devname_buf: [128]u8 = @splat(0),
    devname_len: usize = 0,

    pub fn subsystem(self: *const Uevent) []const u8 {
        return self.subsystem_buf[0..self.subsystem_len];
    }
    pub fn devname(self: *const Uevent) []const u8 {
        return self.devname_buf[0..self.devname_len];
    }
};

/// udevd's monitor datagrams: "libudev\0", magic 0xfeedcafe (big-endian), then
/// header_size, properties_off and properties_len (host order) before the
/// NUL-separated properties.
const udev_monitor_magic: u32 = 0xfeedcafe;

/// The NUL-separated `KEY=value` part of a uevent datagram: a kernel one
/// (`add@/devpath\0ACTION=...`) as it is, a udevd one from its properties offset;
/// empty for a udevd datagram whose header does not check out.
fn ueventProperties(pkt: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, pkt, "libudev\x00")) return pkt;
    if (pkt.len < 24) return pkt[0..0];
    if (std.mem.readInt(u32, pkt[8..12], .big) != udev_monitor_magic) return pkt[0..0];
    const off = std.mem.readInt(u32, pkt[16..20], .native);
    const len = std.mem.readInt(u32, pkt[20..24], .native);
    if (off < 24 or off > pkt.len or len > pkt.len - off) return pkt[0..0];
    return pkt[off .. off + len];
}

/// Parse a kernel or udevd uevent datagram (`ACTION=...\0SUBSYSTEM=...\0DEVNAME=...\0`).
/// DEVNAME comes out relative to /dev (`input/event4`) for both: udevd sends it absolute.
pub fn parseUevent(pkt: []const u8) Uevent {
    var ev: Uevent = .{};
    var it = std.mem.splitScalar(u8, ueventProperties(pkt), 0);
    while (it.next()) |kv| {
        if (std.mem.startsWith(u8, kv, "ACTION=")) {
            const v = kv["ACTION=".len..];
            if (std.mem.eql(u8, v, "add")) ev.action = .add
            else if (std.mem.eql(u8, v, "remove")) ev.action = .remove
            else if (std.mem.eql(u8, v, "change")) ev.action = .change;
        } else if (std.mem.startsWith(u8, kv, "SUBSYSTEM=")) {
            const v = kv["SUBSYSTEM=".len..];
            const n = @min(v.len, ev.subsystem_buf.len);
            @memcpy(ev.subsystem_buf[0..n], v[0..n]);
            ev.subsystem_len = n;
        } else if (std.mem.startsWith(u8, kv, "DEVNAME=")) {
            const raw = kv["DEVNAME=".len..];
            const v = if (std.mem.startsWith(u8, raw, "/dev/")) raw["/dev/".len..] else raw;
            const n = @min(v.len, ev.devname_buf.len);
            @memcpy(ev.devname_buf[0..n], v[0..n]);
            ev.devname_len = n;
        }
    }
    return ev;
}

pub const HotplugMonitor = struct {
    fd: i32 = -1,

    pub fn open() !HotplugMonitor {
        const NETLINK_KOBJECT_UEVENT: u32 = 15;
        const rc = linux.socket(linux.AF.NETLINK, linux.SOCK.DGRAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, NETLINK_KOBJECT_UEVENT);
        if (@as(isize, @bitCast(rc)) < 0) return error.SocketFailed;
        const fd: i32 = @intCast(rc);
        var addr: linux.sockaddr.nl = .{
            .family = linux.AF.NETLINK,
            .pid = 0,
            // udevd's group, not the kernel's (1): the kernel announces a node before
            // udevd has tagged it for the seat, and logind's TakeDevice refuses an
            // untagged device, so an open on the kernel event can fail for good.
            .groups = 2,
        };
        if (@as(isize, @bitCast(linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.nl)))) < 0) {
            _ = linux.close(fd);
            return error.BindFailed;
        }
        return .{ .fd = fd };
    }

    pub fn close(self: *HotplugMonitor) void {
        if (self.fd >= 0) _ = linux.close(self.fd);
        self.fd = -1;
    }

    pub fn pollEvent(self: *const HotplugMonitor) ?Uevent {
        if (self.fd < 0) return null;
        var buf: [4096]u8 = undefined;
        const rc = linux.recvfrom(self.fd, &buf, buf.len, linux.MSG.DONTWAIT, null, null);
        if (linux.errno(rc) != .SUCCESS or rc == 0) return null;
        return parseUevent(buf[0..rc]);
    }
};

// =========================================================================
// Unit test: mock Unix socketpair seatd server
// =========================================================================

test "seatd client: openDevice SCM_RIGHTS, closeDevice, ping, and VT-switch enable/disable" {
    var sv: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sv));
    defer _ = linux.close(sv[1]);

    var client = SeatdClient.initFromFd(sv[0]);
    defer client.close();

    // 1. Async VT switch events: server sends disable_seat, then enable_seat
    const dis_hdr: SeatMsgHdr = .{ .opcode = @intFromEnum(SeatOpcode.server_disable_seat), .size = 0 };
    try std.testing.expect(sendWithOptionalFd(sv[1], std.mem.asBytes(&dis_hdr), null));
    try std.testing.expectEqual(SeatEvent.disable_seat, client.pollEvent().?);
    try std.testing.expect(!client.active);
    try std.testing.expect(client.disableSeatAck());
    var ack_hdr: SeatMsgHdr = undefined;
    try std.testing.expectEqual(@as(usize, @sizeOf(SeatMsgHdr)), linux.read(sv[1], std.mem.asBytes(&ack_hdr).ptr, @sizeOf(SeatMsgHdr)));
    try std.testing.expectEqual(@intFromEnum(SeatOpcode.client_disable_seat), ack_hdr.opcode);

    const en_hdr: SeatMsgHdr = .{ .opcode = @intFromEnum(SeatOpcode.server_enable_seat), .size = 0 };
    try std.testing.expect(sendWithOptionalFd(sv[1], std.mem.asBytes(&en_hdr), null));
    try std.testing.expectEqual(SeatEvent.enable_seat, client.pollEvent().?);
    try std.testing.expect(client.active);

    // 2. openDevice: pre-queue server reply with SCM_RIGHTS pipe fd, then verify client request + received fd
    var pfd: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.pipe2(&pfd, .{ .CLOEXEC = true }));
    defer _ = linux.close(pfd[0]);
    defer _ = linux.close(pfd[1]);
    const OpenedReply = extern struct { hdr: SeatMsgHdr, device_id: i32 };
    const rep: OpenedReply = .{
        .hdr = .{ .opcode = @intFromEnum(SeatOpcode.server_device_opened), .size = 4 },
        .device_id = 77,
    };
    try std.testing.expect(sendWithOptionalFd(sv[1], std.mem.asBytes(&rep), pfd[0]));
    const opened = try client.openDevice("/dev/dri/card0");
    defer _ = linux.close(opened.fd);
    try std.testing.expectEqual(@as(i32, 77), opened.device_id);
    try std.testing.expect(opened.fd >= 0);

    // Verify writing to pfd[1] is readable from the transferred opened.fd!
    const marker = "dcp-ok";
    _ = linux.write(pfd[1], marker.ptr, marker.len);
    var rbuf: [16]u8 = @splat(0);
    const rn = linux.read(opened.fd, &rbuf, marker.len);
    try std.testing.expectEqualStrings(marker, rbuf[0..rn]);

    // Drain the client_open_device request sent to mock server
    var req_hdr: SeatMsgHdr = undefined;
    try std.testing.expectEqual(@as(usize, @sizeOf(SeatMsgHdr)), linux.read(sv[1], std.mem.asBytes(&req_hdr).ptr, @sizeOf(SeatMsgHdr)));
    try std.testing.expectEqual(@intFromEnum(SeatOpcode.client_open_device), req_hdr.opcode);
    var req_path: [64]u8 = @splat(0);
    _ = linux.read(sv[1], &req_path, req_hdr.size);
    try std.testing.expectEqualStrings("/dev/dri/card0", std.mem.sliceTo(req_path[0..req_hdr.size], 0));

    // 3. closeDevice round-trip
    const closed_hdr: SeatMsgHdr = .{ .opcode = @intFromEnum(SeatOpcode.server_device_closed), .size = 0 };
    try std.testing.expect(sendWithOptionalFd(sv[1], std.mem.asBytes(&closed_hdr), null));
    try std.testing.expect(client.closeDevice(77));
    var creq: extern struct { hdr: SeatMsgHdr, dev_id: i32 } = undefined;
    try std.testing.expectEqual(@as(usize, @sizeOf(@TypeOf(creq))), linux.read(sv[1], std.mem.asBytes(&creq).ptr, @sizeOf(@TypeOf(creq))));
    try std.testing.expectEqual(@intFromEnum(SeatOpcode.client_close_device), creq.hdr.opcode);
    try std.testing.expectEqual(@as(i32, 77), creq.dev_id);

    // 4. ping / pong round-trip (with interleaved async disable_seat queued cleanly!)
    try std.testing.expect(sendWithOptionalFd(sv[1], std.mem.asBytes(&dis_hdr), null));
    const pong_hdr: SeatMsgHdr = .{ .opcode = @intFromEnum(SeatOpcode.server_pong), .size = 0 };
    try std.testing.expect(sendWithOptionalFd(sv[1], std.mem.asBytes(&pong_hdr), null));
    try std.testing.expect(client.ping());
    // Interleaved disable_seat must be preserved in pending queue for next pollEvent()!
    try std.testing.expectEqual(SeatEvent.disable_seat, client.pollEvent().?);
}

// =========================================================================
// Unit test: mock Unix socketpair D-Bus (org.freedesktop.login1) server
// =========================================================================

const MockBus = struct {
    fd: i32,
    serial: u32 = 1000,

    fn readExact(self: *const MockBus, out: []u8) !void {
        var got: usize = 0;
        while (got < out.len) {
            const rc = linux.read(self.fd, out[got..].ptr, out.len - got);
            if (linux.errno(rc) != .SUCCESS or rc == 0) return error.MockReadFailed;
            got += rc;
        }
    }

    /// Read one request frame into `buf` and parse it.
    fn request(self: *const MockBus, buf: []u8) !DbusMessage {
        try self.readExact(buf[0..16]);
        var have: usize = 16;
        while (true) switch (dbusFrameStatus(buf[0..have])) {
            .invalid => return error.MockBadFrame,
            .len => |l| return parseDbusMessage(buf[0..l]) orelse error.MockBadFrame,
            .need_more => {
                const body_len = std.mem.readInt(u32, buf[4..8], .little);
                const fields_len = std.mem.readInt(u32, buf[12..16], .little);
                const total = dbus_wire.align8(16 + fields_len) + body_len;
                try self.readExact(buf[have..total]);
                have = total;
            },
        };
    }

    fn reply(self: *MockBus, reply_serial: u32, sig: []const u8, body: []const u8, pass_fd: ?i32) !void {
        var buf: [512]u8 = undefined;
        self.serial += 1;
        const bytes = encodeDbusMessage(&buf, dbus_wire.dbus_msg_method_return, 0, self.serial, .{
            .reply_serial = reply_serial,
            .sender = login1_dest,
            .sig = sig,
            .unix_fds = if (pass_fd != null) 1 else 0,
        }, body) orelse return error.MockEncode;
        if (!sendWithOptionalFd(self.fd, bytes, pass_fd)) return error.MockSend;
    }

    fn signal(self: *MockBus, path: []const u8, member: []const u8, sig: []const u8, body: []const u8, pass_fd: ?i32) !void {
        var buf: [512]u8 = undefined;
        self.serial += 1;
        const bytes = encodeDbusMessage(&buf, dbus_wire.dbus_msg_signal, 0, self.serial, .{
            .path = path,
            .iface = login1_session_iface,
            .member = member,
            .sender = login1_dest,
            .sig = sig,
            .unix_fds = if (pass_fd != null) 1 else 0,
        }, body) orelse return error.MockEncode;
        if (!sendWithOptionalFd(self.fd, bytes, pass_fd)) return error.MockSend;
    }
};

fn expectCall(m: DbusMessage, serial: u32, member: []const u8, sig: []const u8) !void {
    try std.testing.expectEqual(dbus_wire.dbus_msg_method_call, m.msg_type);
    try std.testing.expectEqual(serial, m.serial);
    try std.testing.expectEqualStrings(member, m.fields.member.?);
    try std.testing.expectEqualStrings(sig, m.fields.sig);
}

test "D-Bus message encode/parse roundtrip keeps every header field and the body" {
    var buf: [256]u8 = undefined;
    var bb: [16]u8 = undefined;
    var bw: DbusWriter = .{ .buf = &bb };
    bw.putU32(226);
    bw.putU32(2);
    const bytes = encodeDbusMessage(&buf, dbus_wire.dbus_msg_method_call, 1, 7, .{
        .path = "/org/freedesktop/login1/session/c2",
        .iface = login1_session_iface,
        .member = "TakeDevice",
        .dest = login1_dest,
        .sig = "uu",
        .unix_fds = 2,
    }, bw.written()).?;
    try std.testing.expectEqual(FrameStatus{ .len = bytes.len }, dbusFrameStatus(bytes));
    try std.testing.expectEqual(FrameStatus.need_more, dbusFrameStatus(bytes[0 .. bytes.len - 1]));
    const m = parseDbusMessage(bytes).?;
    try std.testing.expectEqual(@as(u32, 7), m.serial);
    try std.testing.expectEqual(@as(u8, 1), m.flags);
    try std.testing.expectEqualStrings("/org/freedesktop/login1/session/c2", m.fields.path.?);
    try std.testing.expectEqualStrings("TakeDevice", m.fields.member.?);
    try std.testing.expectEqualStrings(login1_dest, m.fields.dest.?);
    try std.testing.expectEqual(@as(u32, 2), m.fields.unix_fds);
    var r: DbusReader = .{ .buf = m.body };
    try std.testing.expectEqual(@as(u32, 226), r.u32_().?);
    try std.testing.expectEqual(@as(u32, 2), r.u32_().?);
    try std.testing.expectEqual(@as(?u32, null), r.u32_());
    // A wrong endianness byte is invalid, not incomplete.
    var bad = buf;
    bad[0] = 'B';
    try std.testing.expectEqual(FrameStatus.invalid, dbusFrameStatus(bad[0..bytes.len]));
}

test "elogind client: EXTERNAL auth, session lookup, TakeControl, TakeDevice SCM_RIGHTS, PauseDevice/ResumeDevice" {
    var sv: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sv));
    defer _ = linux.close(sv[1]);
    var bus: MockBus = .{ .fd = sv[1] };
    var rq: [1024]u8 = undefined;
    const session_path = "/org/freedesktop/login1/session/c2";

    var sess: Session = .{ .elogind = ElogindClient.initFromFd(sv[0]) };
    defer sess.close();
    const lc = &sess.elogind;

    // 1. SASL: the server's lines are queued first; the client must send
    //    \0AUTH EXTERNAL <hex(uid)>, NEGOTIATE_UNIX_FD and BEGIN, in order.
    const sasl = "OK 1234deadbeef1234deadbeef123456\r\nAGREE_UNIX_FD\r\n";
    try std.testing.expect(sendWithOptionalFd(sv[1], sasl, null));
    var hello_body: [32]u8 = undefined;
    var hw: DbusWriter = .{ .buf = &hello_body };
    hw.putString(":1.42");
    try bus.reply(1, "s", hw.written(), null);
    try lc.handshake();
    var uid_txt: [16]u8 = undefined;
    const uid_s = try std.fmt.bufPrint(&uid_txt, "{d}", .{linux.getuid()});
    var want: [96]u8 = undefined;
    var ww: DbusWriter = .{ .buf = &want };
    ww.putByte(0);
    ww.putBytes("AUTH EXTERNAL ");
    for (uid_s) |ch| {
        var hx: [2]u8 = undefined;
        _ = try std.fmt.bufPrint(&hx, "{x:0>2}", .{ch});
        ww.putBytes(&hx);
    }
    ww.putBytes("\r\nNEGOTIATE_UNIX_FD\r\nBEGIN\r\n");
    var got: [96]u8 = undefined;
    try bus.readExact(got[0..ww.pos]);
    try std.testing.expectEqualStrings(ww.written(), got[0..ww.pos]);
    try expectCall(try bus.request(&rq), 1, "Hello", "");

    // 2. GetSessionByPID(getpid()) -> our session path.
    var sp_body: [64]u8 = undefined;
    var spw: DbusWriter = .{ .buf = &sp_body };
    spw.putString(session_path);
    try bus.reply(2, "o", spw.written(), null);
    try lc.resolveSession();
    try std.testing.expectEqualStrings(session_path, lc.sessionPath());
    {
        const m = try bus.request(&rq);
        try expectCall(m, 2, "GetSessionByPID", "u");
        try std.testing.expectEqualStrings(login1_manager_path, m.fields.path.?);
        var r: DbusReader = .{ .buf = m.body };
        try std.testing.expectEqual(@as(u32, @intCast(linux.getpid())), r.u32_().?);
    }

    // 3. TakeControl(false) on the session, then AddMatch for its signals.
    try bus.reply(3, "", &.{}, null);
    try bus.reply(4, "", &.{}, null);
    try lc.takeControl();
    {
        const m = try bus.request(&rq);
        try expectCall(m, 3, "TakeControl", "b");
        try std.testing.expectEqualStrings(session_path, m.fields.path.?);
        var r: DbusReader = .{ .buf = m.body };
        try std.testing.expectEqual(false, r.boolean().?);
        const am = try bus.request(&rq);
        try expectCall(am, 4, "AddMatch", "s");
        var ar: DbusReader = .{ .buf = am.body };
        try std.testing.expect(std.mem.indexOf(u8, ar.string().?, session_path) != null);
    }

    // 4. TakeDevice(226, 2): an input PauseDevice arrives before the reply;
    //    it is acknowledged at once, and the card's fd comes over SCM_RIGHTS.
    var pause_body: [32]u8 = undefined;
    var pw: DbusWriter = .{ .buf = &pause_body };
    pw.putU32(13);
    pw.putU32(64);
    pw.putString("pause");
    try bus.signal(session_path, "PauseDevice", "uus", pw.written(), null);
    var pfd: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.pipe2(&pfd, .{ .CLOEXEC = true }));
    defer _ = linux.close(pfd[1]);
    var tb: [16]u8 = undefined;
    var tw: DbusWriter = .{ .buf = &tb };
    tw.putU32(0); // h: fd index 0
    tw.putBool(false); // inactive
    try bus.reply(5, "hb", tw.written(), pfd[0]);
    _ = linux.close(pfd[0]);
    const dev = try lc.takeDevice(DRM_MAJOR, 2);
    defer _ = linux.close(dev.fd);
    try std.testing.expect(!dev.inactive);
    const marker = "logind-fd";
    _ = linux.write(pfd[1], marker.ptr, marker.len);
    var rbuf: [16]u8 = undefined;
    const rn = linux.read(dev.fd, &rbuf, rbuf.len);
    try std.testing.expectEqualStrings(marker, rbuf[0..rn]);
    {
        const m = try bus.request(&rq);
        try expectCall(m, 5, "TakeDevice", "uu");
        var r: DbusReader = .{ .buf = m.body };
        try std.testing.expectEqual(DRM_MAJOR, r.u32_().?);
        try std.testing.expectEqual(@as(u32, 2), r.u32_().?);
        const ack = try bus.request(&rq);
        try expectCall(ack, 6, "PauseDeviceComplete", "uu");
        try std.testing.expect(ack.flags & dbus_flag_no_reply_expected != 0);
        var ar: DbusReader = .{ .buf = ack.body };
        try std.testing.expectEqual(@as(u32, 13), ar.u32_().?);
        try std.testing.expectEqual(@as(u32, 64), ar.u32_().?);
    }
    // The input pause was queued and surfaces as a device_paused event (not a seat disable).
    try std.testing.expectEqual(
        SeatEvent{ .device_paused = .{ .device_id = encodeLogindDevId(INPUT_MAJOR, 64), .gone = false } },
        sess.pollEvent().?,
    );
    try std.testing.expectEqual(@as(?SeatEvent, null), sess.pollEvent());
    try std.testing.expect(sess.isActive());

    // 5. The card pauses (VT switch away): disable_seat, and only the
    //    compositor's ack sends PauseDeviceComplete(226, 2).
    pw = .{ .buf = &pause_body };
    pw.putU32(DRM_MAJOR);
    pw.putU32(2);
    pw.putString("pause");
    try bus.signal(session_path, "PauseDevice", "uus", pw.written(), null);
    // A signal for another session is ignored.
    try bus.signal("/org/freedesktop/login1/session/c9", "PauseDevice", "uus", pw.written(), null);
    try std.testing.expectEqual(SeatEvent.disable_seat, sess.pollEvent().?);
    try std.testing.expectEqual(@as(?SeatEvent, null), sess.pollEvent());
    try std.testing.expect(!sess.isActive());
    try std.testing.expect(sess.disableSeatAck());
    try std.testing.expect(!sess.disableSeatAck()); // acked once
    {
        const ack = try bus.request(&rq);
        try expectCall(ack, 7, "PauseDeviceComplete", "uu");
        var ar: DbusReader = .{ .buf = ack.body };
        try std.testing.expectEqual(DRM_MAJOR, ar.u32_().?);
        try std.testing.expectEqual(@as(u32, 2), ar.u32_().?);
    }

    // 6. ResumeDevice(226, 2, fd): enable_seat, the dup fd is not leaked.
    var rfd: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.pipe2(&rfd, .{ .CLOEXEC = true }));
    defer _ = linux.close(rfd[0]);
    var resb: [16]u8 = undefined;
    var resw: DbusWriter = .{ .buf = &resb };
    resw.putU32(DRM_MAJOR);
    resw.putU32(2);
    resw.putU32(0);
    try bus.signal(session_path, "ResumeDevice", "uuh", resw.written(), rfd[1]);
    _ = linux.close(rfd[1]);
    try std.testing.expectEqual(SeatEvent.enable_seat, sess.pollEvent().?);
    try std.testing.expect(sess.isActive());
    // Every write end is closed now, so the read end sees EOF.
    var eof: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.read(rfd[0], &eof, 1));

    // 7. ReleaseDevice through the Session's device id, then ReleaseControl.
    try std.testing.expect(sess.closeDevice(encodeLogindDevId(DRM_MAJOR, 2)));
    {
        const m = try bus.request(&rq);
        try expectCall(m, 8, "ReleaseDevice", "uu");
        try std.testing.expect(m.flags & dbus_flag_no_reply_expected != 0);
        var r: DbusReader = .{ .buf = m.body };
        try std.testing.expectEqual(DRM_MAJOR, r.u32_().?);
        try std.testing.expectEqual(@as(u32, 2), r.u32_().?);
    }
    try std.testing.expect(lc.releaseControl());
    try expectCall(try bus.request(&rq), 9, "ReleaseControl", "");
    // A call the bus never answers times out instead of hanging (100 ms here).
    const short: linux.timeval = .{ .sec = 0, .usec = 100_000 };
    _ = linux.setsockopt(sv[0], linux.SOL.SOCKET, linux.SO.RCVTIMEO, std.mem.asBytes(&short), @sizeOf(linux.timeval));
    try std.testing.expectError(error.Timeout, lc.call(session_path, login1_session_iface, "Activate", login1_dest, "", &.{}));
}

test "elogind client: no session for our PID resolves GetSession(auto) to the real path, whose signals arrive" {
    var sv: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sv));
    defer _ = linux.close(sv[1]);
    var bus: MockBus = .{ .fd = sv[1] };
    var rq: [1024]u8 = undefined;
    var lc = ElogindClient.initFromFd(sv[0]);
    defer lc.close();
    const real = "/org/freedesktop/login1/session/c2";
    var buf: [256]u8 = undefined;
    var eb: [64]u8 = undefined;
    var ew: DbusWriter = .{ .buf = &eb };
    ew.putString("no session");
    const e1 = encodeDbusMessage(&buf, dbus_wire.dbus_msg_error, 0, 50, .{ .reply_serial = 1, .error_name = "org.freedesktop.login1.NoSessionForPID", .sig = "s" }, ew.written()).?;
    try std.testing.expect(sendWithOptionalFd(sv[1], e1, null));
    var pb: [64]u8 = undefined;
    var pw: DbusWriter = .{ .buf = &pb };
    pw.putString(real);
    try bus.reply(2, "o", pw.written(), null);
    try lc.resolveSession();
    try std.testing.expectEqualStrings(real, lc.sessionPath());
    _ = try bus.request(&rq); // GetSessionByPID
    {
        const m = try bus.request(&rq);
        try expectCall(m, 2, "GetSession", "s");
        var r: DbusReader = .{ .buf = m.body };
        try std.testing.expectEqualStrings("auto", r.string().?);
    }

    // TakeControl and AddMatch name the real path, and its PauseDevice reaches us.
    try bus.reply(3, "", &.{}, null);
    try bus.reply(4, "", &.{}, null);
    try lc.takeControl();
    try std.testing.expectEqualStrings(real, (try bus.request(&rq)).fields.path.?);
    {
        const am = try bus.request(&rq);
        var ar: DbusReader = .{ .buf = am.body };
        try std.testing.expect(std.mem.indexOf(u8, ar.string().?, real) != null);
    }
    var sb: [32]u8 = undefined;
    var sw: DbusWriter = .{ .buf = &sb };
    sw.putU32(DRM_MAJOR);
    sw.putU32(0);
    sw.putString("pause");
    try bus.signal(real, "PauseDevice", "uus", sw.written(), null);
    const sig = lc.pollSignal() orelse return error.NoPauseSignal;
    try std.testing.expectEqual(PauseKind.pause, sig.pause_device.kind);
    try std.testing.expect(!lc.active);
}

test "elogind client: no session by PID nor auto fails cleanly; TakeControl refusal fails" {
    var sv: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sv));
    defer _ = linux.close(sv[1]);
    var lc = ElogindClient.initFromFd(sv[0]);
    defer lc.close();
    var buf: [256]u8 = undefined;
    var eb: [64]u8 = undefined;
    var ew: DbusWriter = .{ .buf = &eb };
    ew.putString("no session");
    for ([_]u32{ 1, 2 }) |rs| {
        const e = encodeDbusMessage(&buf, dbus_wire.dbus_msg_error, 0, 50 + rs, .{ .reply_serial = rs, .error_name = "org.freedesktop.login1.NoSuchSession", .sig = "s" }, ew.written()).?;
        try std.testing.expect(sendWithOptionalFd(sv[1], e, null));
    }
    try std.testing.expectError(error.NoSession, lc.resolveSession());
    try lc.setSessionPath("/org/freedesktop/login1/session/c2");
    const e3 = encodeDbusMessage(&buf, dbus_wire.dbus_msg_error, 0, 53, .{ .reply_serial = 3, .error_name = "org.freedesktop.login1.SessionBusy", .sig = "s" }, ew.written()).?;
    try std.testing.expect(sendWithOptionalFd(sv[1], e3, null));
    try std.testing.expectError(error.TakeControlFailed, lc.takeControl());
}

test "KMS card pick: the lowest card with a connector, never a render-only GPU" {
    try std.testing.expectEqual(@as(?u32, 2), pickKmsCard(&.{ "card1", "card2", "card2-eDP-1", "renderD128", "version" }));
    try std.testing.expectEqual(@as(?u32, 0), pickKmsCard(&.{ "card0-HDMI-A-1", "card1-DP-2", "card1" }));
    try std.testing.expectEqual(@as(?u32, null), pickKmsCard(&.{ "card1", "renderD128", "card-" }));
    var out: [32]u8 = undefined;
    const p = detectKmsCard(&out);
    try std.testing.expect(std.mem.startsWith(u8, p, "/dev/dri/card"));
}

test "Session.open falls back to elogind when no seatd socket answers, and fails cleanly with no bus" {
    const r = Session.open(.{ .seatd_sock_path = "/nonexistent/seatd.sock", .dbus_sock_path = "/nonexistent/bus" });
    try std.testing.expectError(error.ConnectFailed, r);
}

test "elogind ResumeDevice for input hands live fd to caller without closing it" {
    var sv: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sv));
    defer _ = linux.close(sv[1]);
    var bus: MockBus = .{ .fd = sv[1] };
    const session_path = "/org/freedesktop/login1/session/c2";

    var sess: Session = .{ .elogind = ElogindClient.initFromFd(sv[0]) };
    defer sess.close();
    try sess.elogind.setSessionPath(session_path);

    var pfd: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.pipe2(&pfd, .{ .CLOEXEC = true }));
    defer _ = linux.close(pfd[1]);
    var resb: [16]u8 = undefined;
    var resw: DbusWriter = .{ .buf = &resb };
    resw.putU32(INPUT_MAJOR);
    resw.putU32(65);
    resw.putU32(0);
    try bus.signal(session_path, "ResumeDevice", "uuh", resw.written(), pfd[0]);
    _ = linux.close(pfd[0]);

    const ev = sess.pollEvent() orelse return error.MissingResumeEvent;
    switch (ev) {
        .device_resumed => |r| {
            defer _ = linux.close(r.fd);
            try std.testing.expectEqual(encodeLogindDevId(INPUT_MAJOR, 65), r.device_id);
            try std.testing.expect(r.fd >= 0);
            const msg = "kbd-ok";
            _ = linux.write(pfd[1], msg.ptr, msg.len);
            var out: [16]u8 = undefined;
            const n = linux.read(r.fd, &out, out.len);
            try std.testing.expectEqualStrings(msg, out[0..n]);
        },
        else => return error.UnexpectedSeatEvent,
    }
}

test "elogind: the gone answering our ReleaseDevice spares the device reopened under the same major:minor" {
    var sv: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sv));
    defer _ = linux.close(sv[1]);
    var bus: MockBus = .{ .fd = sv[1] };
    const session_path = "/org/freedesktop/login1/session/c2";
    var sess: Session = .{ .elogind = ElogindClient.initFromFd(sv[0]) };
    defer sess.close();
    try sess.elogind.setSessionPath(session_path);

    // roder restarts: its keyboard 13:68 goes, and its successor is 13:68 again.
    // segel releases the old one and takes the new one in the same step; logind
    // answers ReleaseDevice with PauseDevice("gone") before the TakeDevice reply.
    try std.testing.expect(sess.closeDevice(encodeLogindDevId(INPUT_MAJOR, 68)));
    var gb: [32]u8 = undefined;
    var gw: DbusWriter = .{ .buf = &gb };
    gw.putU32(INPUT_MAJOR);
    gw.putU32(68);
    gw.putString("gone");
    try bus.signal(session_path, "PauseDevice", "uus", gw.written(), null);
    var pfd: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.pipe2(&pfd, .{ .CLOEXEC = true }));
    defer _ = linux.close(pfd[1]);
    var tb: [16]u8 = undefined;
    var tw: DbusWriter = .{ .buf = &tb };
    tw.putU32(0);
    tw.putBool(false);
    try bus.reply(2, "hb", tw.written(), pfd[0]);
    _ = linux.close(pfd[0]);
    const dev = try sess.elogind.takeDevice(INPUT_MAJOR, 68);
    defer _ = linux.close(dev.fd);
    try std.testing.expectEqual(@as(?SeatEvent, null), sess.pollEvent());

    // A gone logind sends unasked (the held device was unplugged) still reaches the compositor.
    try bus.signal(session_path, "PauseDevice", "uus", gw.written(), null);
    try std.testing.expectEqual(
        SeatEvent{ .device_paused = .{ .device_id = encodeLogindDevId(INPUT_MAJOR, 68), .gone = true } },
        sess.pollEvent().?,
    );
    var rq: [512]u8 = undefined;
    try expectCall(try bus.request(&rq), 1, "ReleaseDevice", "uu");
    try expectCall(try bus.request(&rq), 2, "TakeDevice", "uu");
}

test "parseUevent reads udevd monitor datagrams like kernel ones, DEVNAME relative to /dev" {
    const props = "ACTION=add\x00DEVPATH=/devices/virtual/input/input103/event4\x00SUBSYSTEM=input\x00DEVNAME=/dev/input/event4\x00SEQNUM=7\x00";
    var pkt: [40 + props.len]u8 = @splat(0);
    @memcpy(pkt[0..8], "libudev\x00");
    std.mem.writeInt(u32, pkt[8..12], 0xfeedcafe, .big);
    std.mem.writeInt(u32, pkt[12..16], 40, .native);
    std.mem.writeInt(u32, pkt[16..20], 40, .native);
    std.mem.writeInt(u32, pkt[20..24], props.len, .native);
    @memcpy(pkt[40..], props);
    const kernel = parseUevent("add@/devices/virtual/input/input103/event4\x00ACTION=add\x00SUBSYSTEM=input\x00DEVNAME=input/event4\x00");
    const udev = parseUevent(&pkt);
    try std.testing.expectEqual(UeventAction.add, udev.action);
    try std.testing.expectEqualStrings("input", udev.subsystem());
    try std.testing.expectEqualStrings("input/event4", udev.devname());
    try std.testing.expectEqual(kernel.action, udev.action);
    try std.testing.expectEqualStrings(kernel.subsystem(), udev.subsystem());
    try std.testing.expectEqualStrings(kernel.devname(), udev.devname());
    // A wrong magic or a properties range past the datagram is no event, not a misparse.
    var bad = pkt;
    std.mem.writeInt(u32, bad[8..12], 0xcafefeed, .big);
    try std.testing.expectEqual(UeventAction.unknown, parseUevent(&bad).action);
    bad = pkt;
    std.mem.writeInt(u32, bad[20..24], props.len + 1, .native);
    try std.testing.expectEqual(UeventAction.unknown, parseUevent(&bad).action);
    try std.testing.expectEqual(UeventAction.unknown, parseUevent(pkt[0..20]).action);
}

test "listInputEventNodes filters eventN names and sorts ascending" {
    try std.testing.expect(isEventNodeName("event0"));
    try std.testing.expect(isEventNodeName("event12"));
    try std.testing.expect(!isEventNodeName("event"));
    try std.testing.expect(!isEventNodeName("event-a"));
    try std.testing.expect(!isEventNodeName("mice"));
    try std.testing.expect(!isEventNodeName("mouse0"));

    var dir_buf: [128]u8 = @splat(0);
    const dir_slice = try std.fmt.bufPrint(dir_buf[0 .. dir_buf.len - 1], "/tmp/segel-evdev-scan-{d}", .{linux.getpid()});
    const dir_s: [*:0]const u8 = @ptrCast(dir_buf[0..dir_slice.len :0].ptr);
    _ = linux.mkdir(dir_s, 0o700);
    defer {
        for ([_][]const u8{ "event10", "event2", "event0", "mice", "mouse0", "event-bad" }) |name| {
            var pb: [160]u8 = @splat(0);
            if (std.fmt.bufPrint(pb[0 .. pb.len - 1], "{s}/{s}", .{ dir_slice, name })) |p| {
                _ = linux.unlink(@ptrCast(pb[0..p.len :0].ptr));
            } else |_| {}
        }
        _ = linux.rmdir(dir_s);
    }
    for ([_][]const u8{ "event10", "event2", "event0", "mice", "mouse0", "event-bad" }) |name| {
        var pb: [160]u8 = @splat(0);
        const p = try std.fmt.bufPrint(pb[0 .. pb.len - 1], "{s}/{s}", .{ dir_slice, name });
        const fd = linux.open(@ptrCast(pb[0..p.len :0].ptr), .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true }, 0o600);
        if (@as(isize, @bitCast(fd)) >= 0) _ = linux.close(@intCast(fd));
    }
    var nums: [16]u32 = undefined;
    const n = listInputEventNodes(dir_s, &nums);
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqualSlices(u32, &.{ 0, 2, 10 }, nums[0..n]);
}
