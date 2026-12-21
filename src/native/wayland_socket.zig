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
/// Test segels (headless, sim) claim from here up: Kaj and every
/// program a session segel started keep its name after it goes and attach to
/// whatever claims that name next, so a test segel on a session's old name
/// would take the person's live Kaj panes.
pub const first_test: u32 = 33;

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
    return claimPreferring(dir, null);
}

/// As claim, but `preferred` (a "wayland-N" name) first while it is free. A restarted
/// segel passes its predecessor's name: Kaj and every program started before the
/// restart carry that WAYLAND_DISPLAY and can only reconnect to it.
pub fn claimPreferring(dir: []const u8, preferred: ?[]const u8) !Claim {
    return claimFrom(dir, preferred, first);
}

/// As claimPreferring, trying names from wayland-`from` up.
pub fn claimFrom(dir: []const u8, preferred: ?[]const u8, from: u32) !Claim {
    if (preferred) |name| if (parseName(name)) |n| if (n >= from) {
        if (try tryAt(dir, n)) |c| return c;
    };
    var n: u32 = from;
    while (n < limit) : (n += 1) {
        if (try tryAt(dir, n)) |c| return c;
    }
    return error.NoFreeSocket;
}

fn parseName(name: []const u8) ?u32 {
    if (!std.mem.startsWith(u8, name, "wayland-")) return null;
    const n = std.fmt.parseInt(u32, name["wayland-".len..], 10) catch return null;
    return if (n < limit) n else null;
}

fn tryAt(dir: []const u8, n: u32) !?Claim {
    var c: Claim = .{ .n = n };
    const p = std.fmt.bufPrint(c.path_buf[0 .. c.path_buf.len - 1], "{s}/wayland-{d}", .{ dir, n }) catch return error.NameTooLong;
    c.path_len = p.len;
    c.name_off = p.len - std.fmt.count("wayland-{d}", .{n});
    _ = std.fmt.bufPrint(c.lock_buf[0 .. c.lock_buf.len - 1], "{s}.lock", .{p}) catch return error.NameTooLong;
    const rc = linux.open(@ptrCast(&c.lock_buf), .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, 0o660);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: i32 = @intCast(rc);
    if (linux.errno(linux.flock(fd, LOCK_EX | LOCK_NB)) != .SUCCESS or accepting(&c.path_buf)) {
        _ = linux.close(fd);
        return null;
    }
    _ = linux.unlink(@ptrCast(&c.path_buf));
    c.lock_fd = fd;
    return c;
}

/// `<dir>/segel-<kind>.display` names the display the last segel of this kind listened
/// on. Kinds keep a headless or nested test segel from overwriting the session's.
fn recordPath(dir: []const u8, kind: []const u8, buf: *[300]u8) ?[*:0]const u8 {
    const s = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{s}/segel-{s}.display", .{ dir, kind }) catch return null;
    buf[s.len] = 0;
    return @ptrCast(buf);
}

/// The name the last segel of `kind` recorded, if it is a bare socket name.
pub fn recorded(dir: []const u8, kind: []const u8, out: *[64]u8) ?[:0]const u8 {
    var path_buf: [300]u8 = undefined;
    const path = recordPath(dir, kind, &path_buf) orelse return null;
    const rc = linux.open(path, .{ .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    const n_rc = linux.read(fd, out, out.len - 1);
    if (linux.errno(n_rc) != .SUCCESS or n_rc == 0) return null;
    const name = std.mem.trimEnd(u8, out[0..n_rc], "\n");
    // Only a bare name: the record lives in a directory other processes can write.
    if (name.len == 0) return null;
    for (name) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.')) return null;
    out[name.len] = 0;
    return out[0..name.len :0];
}

pub fn record(dir: []const u8, kind: []const u8, name: []const u8) void {
    var path_buf: [300]u8 = undefined;
    const path = recordPath(dir, kind, &path_buf) orelse return;
    const rc = linux.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o600);
    if (linux.errno(rc) != .SUCCESS) return;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    _ = linux.write(fd, name.ptr, name.len);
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
