//! Claims $XDG_RUNTIME_DIR/wayland-N as libwayland's wl_display_add_socket_auto
//! does: a name is ours while we hold flock on wayland-N.lock, and a socket
//! left by a compositor that died (the kernel dropped its lock) is unlinked and
//! reused. A name is skipped only while its lock is held or something still
//! accepts on its socket (a server that takes no lock, such as an older segel),
//! so dead sockets from killed test segels can never use up the names.
const std = @import("std");
const linux = std.os.linux;

/// segel starts at wayland-1, leaving wayland-0 to the first compositor of a
/// bare session; libwayland gives up at the same bound.
pub const first: u32 = 1;
pub const limit: u32 = 64;

/// flock(2) operations; std.os.linux has no LOCK constants.
pub const LOCK_EX: i32 = 2;
pub const LOCK_NB: i32 = 4;

pub const Claim = struct {
    lock_fd: i32 = -1,
    n: u32 = 0,
    path_buf: [108]u8 = @splat(0),
    path_len: usize = 0,
    lock_buf: [114]u8 = @splat(0),
    name_off: usize = 0,

    pub fn held(self: *const Claim) bool {
        return self.lock_fd >= 0;
    }

    /// The socket's full path, for bind.
    pub fn path(self: *const Claim) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    /// "wayland-N", for WAYLAND_DISPLAY.
    pub fn name(self: *const Claim) []const u8 {
        return self.path_buf[self.name_off..self.path_len];
    }

    /// Unlinks the socket and its lock, then drops the lock (libwayland's order).
    pub fn release(self: *Claim) void {
        if (self.lock_fd < 0) return;
        _ = linux.unlink(@ptrCast(&self.path_buf));
        _ = linux.unlink(@ptrCast(&self.lock_buf));
        _ = linux.close(self.lock_fd);
        self.lock_fd = -1;
    }
};

/// The first wayland-N in dir that is free or holds only a dead socket. The
/// returned Claim holds the lock and its socket path no longer exists.
pub fn claim(dir: []const u8) !Claim {
    var n: u32 = first;
    while (n < limit) : (n += 1) {
        var c: Claim = .{ .n = n };
        const p = std.fmt.bufPrint(c.path_buf[0 .. c.path_buf.len - 1], "{s}/wayland-{d}", .{ dir, n }) catch return error.NameTooLong;
        c.path_len = p.len;
        c.name_off = p.len - std.fmt.count("wayland-{d}", .{n});
        _ = std.fmt.bufPrint(c.lock_buf[0 .. c.lock_buf.len - 1], "{s}.lock", .{p}) catch return error.NameTooLong;
        const rc = linux.open(@ptrCast(&c.lock_buf), .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, 0o660);
        if (linux.errno(rc) != .SUCCESS) continue;
        const fd: i32 = @intCast(rc);
        if (linux.errno(linux.flock(fd, LOCK_EX | LOCK_NB)) != .SUCCESS or accepting(&c.path_buf)) {
            _ = linux.close(fd);
            continue;
        }
        _ = linux.unlink(@ptrCast(&c.path_buf));
        c.lock_fd = fd;
        return c;
    }
    return error.NoFreeSocket;
}

/// Whether a server is listening on the socket at path. A dead socket refuses
/// (ECONNREFUSED) and a missing one is ENOENT; a full backlog (EAGAIN) is live.
fn accepting(path_z: *const [108]u8) bool {
    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(rc) != .SUCCESS) return true;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = path_z.* };
    return switch (linux.errno(linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un)))) {
        .SUCCESS, .AGAIN, .INPROGRESS => true,
        else => false,
    };
}
