//! Direct non-blocking client for keyway (/run/keyway.sock).
//! Replaces the hyprkan daemon completely: on every window focus change, segel
//! pushes `focus <class>\n` directly from Zig in < 10 us.
const std = @import("std");
const sys = @import("../sys.zig");
const posix = std.posix;

pub const KeywayClient = struct {
    sock_path_buf: [128]u8 = @splat(0),
    sock_path_len: usize = 0,
    last_class: [64]u8 = @splat(0),
    last_class_len: usize = 0,
    pushes_ok: u64 = 0,
    pushes_err: u64 = 0,

    pub fn init(path: []const u8) KeywayClient {
        var k = KeywayClient{};
        const n = @min(path.len, k.sock_path_buf.len);
        @memcpy(k.sock_path_buf[0..n], path[0..n]);
        k.sock_path_len = n;
        return k;
    }

    pub fn pathSlice(self: *const KeywayClient) []const u8 {
        return self.sock_path_buf[0..self.sock_path_len];
    }

    /// Notify keyway of the newly focused window class. Deduplicates identical
    /// consecutive classes and never blocks the compositor main loop.
    pub fn pushFocus(self: *KeywayClient, class_name: []const u8) void {
        if (self.sock_path_len == 0) return;
        const cls = if (class_name.len == 0) "none" else class_name;
        const clen = @min(cls.len, self.last_class.len);
        if (clen == self.last_class_len and std.mem.eql(u8, self.last_class[0..clen], cls[0..clen])) {
            return;
        }
        @memcpy(self.last_class[0..clen], cls[0..clen]);
        self.last_class_len = clen;

        const fd = sys.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC, 0) catch {
            self.pushes_err += 1;
            return;
        };
        defer sys.close(fd);

        var addr: posix.sockaddr.un = .{ .family = posix.AF.UNIX, .path = @splat(0) };
        const p = self.pathSlice();
        if (p.len >= addr.path.len) return;
        @memcpy(addr.path[0..p.len], p);

        sys.connect(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.un)) catch {
            self.pushes_err += 1;
            return;
        };

        var msg: [96]u8 = undefined;
        const line = std.fmt.bufPrint(&msg, "focus {s}\n", .{cls[0..clen]}) catch return;
        _ = sys.write(fd, line) catch {
            self.pushes_err += 1;
            return;
        };
        self.pushes_ok += 1;
    }
};
