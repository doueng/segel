//! Direct `seatd` Unix Socket Client + Linux `NETLINK_KOBJECT_UEVENT` Hotplug.
//!
//! Replaces `libseat` (+ `libelogind`) and `libudev` with ~180 lines of pure
//! Linux syscalls (zero C session or udev libraries).
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys");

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

pub const SeatEvent = union(enum) {
    enable_seat,
    disable_seat,
    pong,
    device_opened: OpenedDevice,
    device_closed,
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
        const path = sock_path_opt orelse sys.getenv("SEATD_SOCK") orelse "/run/seatd.sock";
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

/// Parse a NUL-separated Linux kobject uevent datagram (`ACTION=...\0SUBSYSTEM=...\0DEVNAME=...\0`).
pub fn parseUevent(pkt: []const u8) Uevent {
    var ev: Uevent = .{};
    var it = std.mem.splitScalar(u8, pkt, 0);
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
            const v = kv["DEVNAME=".len..];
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
            .pad = 0,
            .pid = 0,
            .groups = 1, // kernel uevents multicast group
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
