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

const SeatMsgHdr = extern struct {
    opcode: u16,
    size: u16,
};

pub const SeatdClient = struct {
    fd: i32 = -1,
    active: bool = false,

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
    }

    pub fn switchVt(self: *const SeatdClient, vt: i32) bool {
        if (self.fd < 0 or vt <= 0) return false;
        const Req = extern struct { hdr: SeatMsgHdr, session: i32 };
        const req: Req = .{
            .hdr = .{ .opcode = @intFromEnum(SeatOpcode.client_switch_session), .size = @sizeOf(i32) },
            .session = vt,
        };
        const raw = std.mem.asBytes(&req);
        const rc = linux.sendto(self.fd, raw.ptr, raw.len, linux.MSG.NOSIGNAL, null, 0);
        return linux.errno(rc) == .SUCCESS;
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
