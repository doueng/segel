//! j313-schedd's map handoff: a SOCK_SEQPACKET Unix socket that passes the
//! daemon's own BPF map fds over SCM_RIGHTS, stamped with a generation.
//!
//! Holders used to BPF_OBJ_GET the bpffs pins and compare (st_dev, st_ino)
//! to spot a respawned daemon.  Inode numbers are recycled (bpffs frees a
//! pin's inode on unlink while the map lives on, and ext4 does the same to
//! the tests' file stand-ins), so identity checks could miss a respawn.  Here the
//! daemon owns the truth: each run has a fresh generation, and a holder keeps
//! its connection open, so the kernel closes it (POLLHUP) the moment the
//! daemon exits.  No path or inode is ever compared.
//!
//! This file imports only std, so obs-sampler and root-helper build it as an
//! anonymous import without the rest of j313-sched.
const std = @import("std");
const linux = std.os.linux;

/// The daemon's socket, relative to /run: each program prepends its own idea of
/// /run, so a sandboxed one cannot reach the live daemon by default.
pub const socket_run_path = "j313-sched/maps.sock";
pub const magic: u32 = 0x3133_334a; // "J313" little-endian
pub const version: u32 = 1;

pub const Slot = enum(u5) {
    focus_map = 0,
    policy_map = 1,
    class_map = 2,
    cgroup_map = 3,
    stats_map = 4,

    pub fn bit(self: Slot) u32 {
        return @as(u32, 1) << @intFromEnum(self);
    }
};
pub const slot_count = 5;
pub const all_slots: u32 = (1 << slot_count) - 1;
/// The user's processes (segel, obs-sampler) may write focus and policy, as
/// the 0660 user-owned pins allow; class/cgroup tagging stays root's.
pub const user_slots: u32 = Slot.focus_map.bit() | Slot.policy_map.bit();

/// The one message the daemon sends per connection; fds for the set bits
/// of `slots` follow in slot order as one SCM_RIGHTS control message.
pub const Hello = extern struct {
    magic: u32 = magic,
    version: u32 = version,
    generation: u64,
    slots: u32,
    reserved: u32 = 0,
};

comptime {
    if (@sizeOf(Hello) != 24) @compileError("Hello must be 24 bytes");
}

const cmsg_hdr_len = @sizeOf(linux.cmsghdr);
const fds_bytes = slot_count * @sizeOf(i32);
const cmsg_space = cmsg_hdr_len + std.mem.alignForward(usize, fds_bytes, @sizeOf(usize));

fn ok(rc: usize) bool {
    return linux.errno(rc) == .SUCCESS;
}

fn closeFd(fd: i32) void {
    if (fd >= 0) _ = linux.close(fd);
}

fn sockAddr(path: [*:0]const u8) ?linux.sockaddr.un {
    const p = std.mem.span(path);
    var addr = linux.sockaddr.un{ .path = @splat(0) };
    if (p.len >= addr.path.len) return null;
    @memcpy(addr.path[0..p.len], p);
    return addr;
}

/// Ready for reading or closed: a holder never expects bytes after Hello,
/// so either means the peer went away.
fn readable(fd: i32, wait_ms: i32) bool {
    var pfd = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    const rc = linux.poll(&pfd, 1, wait_ms);
    return ok(rc) and rc > 0 and pfd[0].revents != 0;
}

/// A strictly increasing id per daemon run within a boot: boot-time ns at
/// start.  It needs no state file, and a respawn cannot repeat it.
pub fn bootGeneration() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.BOOTTIME, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec)) + 1;
}

pub const max_conns = 8;

pub const Server = struct {
    listen_fd: i32 = -1,
    conns: [max_conns]i32 = @splat(-1),
    generation: u64,
    fds: [slot_count]i32,
    user_uid: u32,
    /// Slots the configured user receives; tests widen it to stand in for root.
    user_grant: u32 = user_slots,
    path: [*:0]const u8,

    pub const Error = error{ PathTooLong, Socket, Bind };

    /// Binds `path` (replacing a stale socket a killed daemon left) and
    /// listens.  The socket is the user's, mode 0600: root reaches it anyway,
    /// and the peer's uid still picks which slots it gets.
    pub fn start(self: *Server) Error!void {
        var addr = sockAddr(self.path) orelse return error.PathTooLong;
        const rc = linux.socket(linux.AF.UNIX, linux.SOCK.SEQPACKET | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
        if (!ok(rc)) return error.Socket;
        const s: i32 = @intCast(rc);
        _ = linux.unlink(self.path);
        if (!ok(linux.bind(s, @ptrCast(&addr), @sizeOf(linux.sockaddr.un))) or !ok(linux.listen(s, max_conns))) {
            closeFd(s);
            return error.Bind;
        }
        _ = linux.chown(self.path, self.user_uid, std.math.maxInt(u32));
        _ = linux.chmod(self.path, 0o600);
        self.listen_fd = s;
    }

    pub fn grantFor(self: *const Server, uid: u32) u32 {
        if (uid == 0) return all_slots;
        if (uid == self.user_uid) return self.user_grant;
        return 0;
    }

    /// Accepts every waiting holder and forgets the ones that hung up.
    /// Non-blocking; the daemon calls it whenever its poll loop wakes.
    pub fn pump(self: *Server) void {
        for (&self.conns) |*c| if (c.* >= 0 and readable(c.*, 0)) {
            closeFd(c.*);
            c.* = -1;
        };
        if (self.listen_fd < 0) return;
        var rounds: usize = 0;
        while (rounds < max_conns) : (rounds += 1) {
            const rc = linux.accept4(self.listen_fd, null, null, linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK);
            if (!ok(rc)) return;
            self.serve(@intCast(rc));
        }
    }

    fn serve(self: *Server, c: i32) void {
        var cred: extern struct { pid: i32, uid: u32, gid: u32 } = undefined;
        var len: linux.socklen_t = @sizeOf(@TypeOf(cred));
        if (!ok(linux.getsockopt(c, linux.SOL.SOCKET, linux.SO.PEERCRED, @ptrCast(&cred), &len))) return closeFd(c);
        var slots = self.grantFor(cred.uid);
        var fds: [slot_count]i32 = undefined;
        var n: usize = 0;
        for (0..slot_count) |i| {
            if (slots & (@as(u32, 1) << @intCast(i)) == 0) continue;
            if (self.fds[i] < 0) {
                slots &= ~(@as(u32, 1) << @intCast(i));
                continue;
            }
            fds[n] = self.fds[i];
            n += 1;
        }
        const free = for (&self.conns) |*slot| {
            if (slot.* < 0) break slot;
        } else null;
        if (slots == 0 or free == null) return closeFd(c);
        const hello = Hello{ .generation = self.generation, .slots = slots };
        const iov = [_]std.posix.iovec_const{.{ .base = std.mem.asBytes(&hello).ptr, .len = @sizeOf(Hello) }};
        var cbuf: [cmsg_space]u8 align(@alignOf(linux.cmsghdr)) = @splat(0);
        const hdr: *linux.cmsghdr = @ptrCast(&cbuf);
        hdr.* = .{ .len = cmsg_hdr_len + n * @sizeOf(i32), .level = linux.SOL.SOCKET, .type = linux.SCM.RIGHTS };
        @memcpy(cbuf[cmsg_hdr_len..][0 .. n * @sizeOf(i32)], std.mem.sliceAsBytes(fds[0..n]));
        const msg = linux.msghdr_const{
            .name = null,
            .namelen = 0,
            .iov = &iov,
            .iovlen = 1,
            .control = &cbuf,
            .controllen = cmsg_hdr_len + std.mem.alignForward(usize, n * @sizeOf(i32), @sizeOf(usize)),
            .flags = 0,
        };
        if (!ok(linux.sendmsg(c, &msg, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT))) return closeFd(c);
        // Holding the connection is what tells the holder we are alive: our
        // exit, however abrupt, closes it.
        free.?.* = c;
    }

    pub fn stop(self: *Server) void {
        for (&self.conns) |*c| {
            closeFd(c.*);
            c.* = -1;
        }
        if (self.listen_fd >= 0) {
            closeFd(self.listen_fd);
            self.listen_fd = -1;
            _ = linux.unlink(self.path);
        }
    }
};

pub const Client = struct {
    path: [*:0]const u8,
    /// Slots the holder needs; a Hello missing any of them is refused whole,
    /// so a holder never mixes one generation's maps with another's.
    want: u32,
    /// How long refresh waits for Hello after connecting.  A live daemon
    /// answers within its next wake; tests pump the server themselves and pass 0.
    wait_ms: i32 = 100,
    probe_ns: u64 = 5_000_000_000,
    conn: i32 = -1,
    pending: bool = false,
    fds: [slot_count]i32 = @splat(-1),
    /// Generation of the fds held now, 0 when none are.
    generation: u64 = 0,
    /// Generation of the last Hello accepted, kept across a loss.
    last_generation: u64 = 0,
    last_probe_ns: ?u64 = null,

    pub const Event = enum {
        none,
        /// The daemon went away; every fd was closed.
        lost,
        /// Fresh fds from the generation already seen (the daemon dropped us).
        attached,
        /// Fresh fds from a daemon run not seen before: its maps start empty.
        new_generation,
    };

    pub fn fd(self: *const Client, slot: Slot) i32 {
        return self.fds[@intFromEnum(slot)];
    }

    pub fn held(self: *const Client) bool {
        return self.generation != 0;
    }

    /// Call once per holder tick; never blocks longer than wait_ms.
    pub fn refresh(self: *Client, now_ns: u64) Event {
        var ev: Event = .none;
        if (self.conn >= 0 and !self.pending) {
            if (!readable(self.conn, 0)) return .none;
            self.reset();
            ev = .lost;
            // A respawn may already be listening, so try it now.
            self.last_probe_ns = null;
        }
        if (self.conn >= 0) {
            // A Hello still owed from an earlier tick: never wait for it again,
            // or a holder calling refresh per update would stall on each.
            switch (self.receive(0)) {
                .wait => return ev,
                .ok => return self.accepted(),
                // That daemon refused us or died before answering; a respawn
                // is tried once the probe interval since that connect has passed.
                .fail => self.reset(),
            }
        }
        if (self.last_probe_ns) |t| if (now_ns >= t and now_ns - t < self.probe_ns) return ev;
        self.last_probe_ns = now_ns;
        if (!self.connect()) return ev;
        return switch (self.receive(self.wait_ms)) {
            .wait => ev,
            .fail => blk: {
                self.reset();
                break :blk ev;
            },
            .ok => self.accepted(),
        };
    }

    fn accepted(self: *Client) Event {
        self.pending = false;
        const fresh = self.generation != self.last_generation;
        self.last_generation = self.generation;
        return if (fresh) .new_generation else .attached;
    }

    fn connect(self: *Client) bool {
        const addr = sockAddr(self.path) orelse return false;
        const rc = linux.socket(linux.AF.UNIX, linux.SOCK.SEQPACKET | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
        if (!ok(rc)) return false;
        const s: i32 = @intCast(rc);
        const crc = linux.connect(s, @ptrCast(&addr), @sizeOf(linux.sockaddr.un));
        const err = linux.errno(crc);
        if (err != .SUCCESS and err != .INPROGRESS) {
            closeFd(s);
            return false;
        }
        self.conn = s;
        self.pending = true;
        return true;
    }

    fn receive(self: *Client, wait_ms: i32) enum { wait, fail, ok } {
        if (!readable(self.conn, wait_ms)) return .wait;
        var hello: Hello = undefined;
        var iov = [_]std.posix.iovec{.{ .base = std.mem.asBytes(&hello).ptr, .len = @sizeOf(Hello) }};
        var cbuf: [cmsg_space]u8 align(@alignOf(linux.cmsghdr)) = @splat(0);
        var msg = linux.msghdr{
            .name = null,
            .namelen = 0,
            .iov = &iov,
            .iovlen = 1,
            .control = &cbuf,
            .controllen = cbuf.len,
            .flags = 0,
        };
        const rc = linux.recvmsg(self.conn, &msg, linux.MSG.DONTWAIT | linux.MSG.CMSG_CLOEXEC);
        if (linux.errno(rc) == .AGAIN) return .wait;
        if (!ok(rc) or rc == 0) return .fail;
        var got: [slot_count]i32 = @splat(-1);
        var n: usize = 0;
        if (msg.controllen >= cmsg_hdr_len) {
            const hdr: *const linux.cmsghdr = @ptrCast(&cbuf);
            if (hdr.level == linux.SOL.SOCKET and hdr.type == linux.SCM.RIGHTS and hdr.len >= cmsg_hdr_len) {
                n = @min(slot_count, (hdr.len - cmsg_hdr_len) / @sizeOf(i32));
                @memcpy(std.mem.sliceAsBytes(got[0..n]), cbuf[cmsg_hdr_len..][0 .. n * @sizeOf(i32)]);
            }
        }
        const valid = rc == @sizeOf(Hello) and msg.flags & (linux.MSG.CTRUNC | linux.MSG.TRUNC) == 0 and
            hello.magic == magic and hello.version == version and hello.generation != 0 and
            hello.slots & ~all_slots == 0 and @popCount(hello.slots) == n and
            hello.slots & self.want == self.want;
        // Bytes or a hangup after Hello mean the daemon already exited, its
        // Hello still queued: those fds are a dead run's.
        if (!valid or readable(self.conn, 0)) {
            for (got[0..n]) |f| closeFd(f);
            return .fail;
        }
        var k: usize = 0;
        for (0..slot_count) |i| {
            const b = @as(u32, 1) << @intCast(i);
            if (hello.slots & b == 0) continue;
            if (self.want & b != 0) self.fds[i] = got[k] else closeFd(got[k]);
            k += 1;
        }
        self.generation = hello.generation;
        return .ok;
    }

    /// Closes the connection and every held fd; the next refresh may reconnect.
    pub fn reset(self: *Client) void {
        closeFd(self.conn);
        self.conn = -1;
        self.pending = false;
        for (&self.fds) |*f| {
            closeFd(f.*);
            f.* = -1;
        }
        self.generation = 0;
    }
};
/// Shared by the handoff, obs-sampler and root-helper DSTs.
pub const testing = struct {
    pub const page_size: usize = 16384;
    /// Where each stand-in map records which daemon run it belongs to,
    /// clear of the 64-byte structs holders write at offset 0.
    pub const marker_off: u64 = 8192;

    /// A j313-schedd stand-in: one 16 KiB file per slot in a scratch dir
    /// plays the BPF maps, and a real Server hands their fds out.
    pub const FakeDaemon = struct {
        dir: [96:0]u8 = @splat(0),
        sock: [128:0]u8 = @splat(0),
        paths: [slot_count][128:0]u8 = @splat(@splat(0)),
        fds: [slot_count]i32 = @splat(-1),
        server: ?Server = null,
        /// Bumped on every start; 0 never names a run.
        generation: u64 = 0,
        grant: u32 = all_slots,
        /// Fresh restarts whose new objects got an old object's inode number.
        inode_reused: usize = 0,

        pub fn init(self: *FakeDaemon, tag: []const u8, seed: u64) !void {
            const d = try std.fmt.bufPrintSentinel(&self.dir, "/tmp/{s}-{d}-{d}", .{ tag, linux.getpid(), seed }, 0);
            _ = linux.mkdir(d, 0o700);
            _ = try std.fmt.bufPrintSentinel(&self.sock, "{s}/maps.sock", .{d}, 0);
            for (&self.paths, 0..) |*p, i| _ = try std.fmt.bufPrintSentinel(p, "{s}/map{d}", .{ d, i }, 0);
        }

        pub fn up(self: *const FakeDaemon) bool {
            return self.server != null;
        }

        fn ino(path: [*:0]const u8) ?u64 {
            var st: linux.Statx = undefined;
            if (!ok(linux.statx(linux.AT.FDCWD, path, 0, .{ .INO = true }, &st))) return null;
            return st.ino;
        }

        /// A respawn with new maps at the old paths: the sequence that lets
        /// a filesystem hand the new object a freed inode number.
        pub fn startFresh(self: *FakeDaemon) void {
            for (&self.paths) |*p| {
                const old = ino(p);
                _ = linux.unlink(p);
                const rc = linux.open(p, .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .CLOEXEC = true }, 0o600);
                if (!ok(rc)) @panic("create stand-in map");
                _ = linux.ftruncate(@intCast(rc), page_size);
                closeFd(@intCast(rc));
                if (old != null and old == ino(p)) self.inode_reused += 1;
            }
            self.launch();
        }

        /// A respawn whose maps carry the very same inode as the last run's:
        /// the worst case of reuse, where any identity check sees no change.
        pub fn startSameIdentity(self: *FakeDaemon) void {
            if (ino(&self.paths[0]) == null) return self.startFresh();
            self.launch();
        }

        fn launch(self: *FakeDaemon) void {
            self.generation += 1;
            for (&self.paths, &self.fds) |*p, *f| {
                const rc = linux.open(p, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
                if (!ok(rc)) @panic("open stand-in map");
                f.* = @intCast(rc);
                const g = self.generation;
                _ = linux.pwrite(f.*, std.mem.asBytes(&g), 8, marker_off);
            }
            self.server = .{ .generation = self.generation, .fds = self.fds, .user_uid = linux.getuid(), .user_grant = self.grant, .path = &self.sock };
            self.server.?.start() catch @panic("fake daemon listen");
        }

        /// Exit: `crash` leaves the socket file behind as SIGKILL would.
        pub fn stop(self: *FakeDaemon, crash: bool) void {
            if (self.server) |*s| {
                if (crash) {
                    for (&s.conns) |c| closeFd(c);
                    closeFd(s.listen_fd);
                } else s.stop();
            }
            self.server = null;
            for (&self.fds) |*f| {
                closeFd(f.*);
                f.* = -1;
            }
        }

        pub fn pump(self: *FakeDaemon) void {
            if (self.server) |*s| s.pump();
        }

        /// The run an fd's object belongs to.
        pub fn markerOf(fd_: i32) u64 {
            var g: u64 = 0;
            if (linux.pread(fd_, std.mem.asBytes(&g), 8, marker_off) != 8) return 0;
            return g;
        }

        /// The live object's fd for a slot (what the real daemon's BPF program reads).
        pub fn liveFd(self: *const FakeDaemon, slot: Slot) i32 {
            return self.fds[@intFromEnum(slot)];
        }

        pub fn deinit(self: *FakeDaemon) void {
            self.stop(false);
            for (&self.paths) |*p| _ = linux.unlink(p);
            _ = linux.unlink(&self.sock);
            _ = linux.rmdir(&self.dir);
        }
    };
};

// Handoff DST over a real socket, real SCM_RIGHTS and real files.
// Promise: after every refresh a holder's fds are exactly the live daemon
// run's (never a dead run's, never half of one), a run it has not seen is
// reported once as new_generation even when the new maps reuse the old
// identity, a daemon exit is noticed at the next refresh, and a live daemon
// is reattached within one probe interval.
test "holders follow daemon respawns by generation, not by inode (seeded DST)" {
    const t = std.testing;
    const want = Slot.focus_map.bit() | Slot.policy_map.bit();
    const root = linux.getuid() == 0;
    var reach_respawn_followed: usize = 0;
    var reach_same_identity_followed: usize = 0;
    var reach_exit_noticed: usize = 0;
    var reach_partial_refused: usize = 0;
    var reach_reattached: usize = 0;
    var seed: u64 = 0;
    while (seed < 128) : (seed += 1) {
        var prng = std.Random.DefaultPrng.init(seed);
        errdefer std.debug.print("failing seed {d}\n", .{seed});
        const r = prng.random();
        var d: testing.FakeDaemon = .{};
        try d.init("j313-handoff", seed);
        defer d.deinit();
        if (r.boolean()) d.startFresh();
        var c = Client{ .path = &d.sock, .want = want, .wait_ms = 0 };
        defer c.reset();
        // Swarm: per-seed weights over {fresh respawn, same-identity respawn,
        // crash, clean stop, partial-grant respawn, pump, advance, refresh, holder drop}.
        var w: [9]u32 = undefined;
        for (&w) |*x| x.* = r.uintLessThan(u32, 6);
        w[5] += 1;
        w[7] += 1;
        // A quarter of the seeds keep one daemon run alive throughout, so holder drops reattach to it.
        if (seed % 4 == 0) {
            if (!d.up()) d.startFresh();
            for ([_]usize{ 0, 1, 2, 3, 4 }) |k| w[k] = 0;
        }
        const steps = ([_]u32{ 4, 40, 300 })[r.uintLessThan(usize, 3)];
        var now: u64 = 1_000_000_000;
        var seen_gen: u64 = 0;
        var restarted_since: enum { no, fresh, same } = .no;
        var stopped_while_held = false;
        var step: u32 = 0;
        while (step < steps) : (step += 1) {
            var pick = r.uintLessThan(u32, blk: {
                var s: u32 = 0;
                for (w) |x| s += x;
                break :blk s;
            });
            var op: usize = 0;
            while (pick >= w[op]) : (op += 1) pick -= w[op];
            switch (op) {
                0, 1, 4 => {
                    if (c.held()) stopped_while_held = true;
                    d.stop(r.boolean());
                    d.grant = if (op == 4) want & ~Slot.policy_map.bit() else all_slots;
                    if (op == 1) d.startSameIdentity() else d.startFresh();
                    restarted_since = if (op == 1) .same else .fresh;
                },
                2, 3 => {
                    if (c.held()) stopped_while_held = true;
                    d.stop(op == 2);
                },
                5 => d.pump(),
                // A holder dropping fds it found unusable, as root-helper does, retries at once.
                8 => if (c.held()) {
                    c.reset();
                    c.last_probe_ns = null;
                },
                6 => now += ([_]u64{ 0, 1_000_000_000, 4_999_999_999, 5_000_000_000, 10_000_000_000 })[r.uintLessThan(usize, 5)],
                else => {
                    const ev = c.refresh(now);
                    if (c.held()) {
                        // Safety: only the live run's objects, every wanted slot.
                        try t.expect(d.up());
                        try t.expectEqual(d.generation, c.generation);
                        try t.expect(d.grant & want == want or root);
                        inline for (.{ Slot.focus_map, Slot.policy_map }) |s|
                            try t.expectEqual(d.generation, testing.FakeDaemon.markerOf(c.fd(s)));
                        try t.expectEqual(@as(i32, -1), c.fd(.class_map));
                    } else {
                        for (c.fds) |f| try t.expectEqual(@as(i32, -1), f);
                        // Bounded latency: a live daemon is retried within one probe.
                        if (d.up()) try t.expect(c.pending or (c.last_probe_ns != null and now - c.last_probe_ns.? < c.probe_ns));
                        if (d.up() and !root and d.grant & want != want and !c.pending) reach_partial_refused += 1;
                    }
                    if (ev == .new_generation) {
                        // Each run is announced once, in increasing order.
                        try t.expect(c.generation > seen_gen);
                        seen_gen = c.generation;
                        switch (restarted_since) {
                            .fresh => reach_respawn_followed += 1,
                            .same => reach_same_identity_followed += 1,
                            .no => {},
                        }
                        restarted_since = .no;
                    } else if (ev == .attached) {
                        try t.expectEqual(seen_gen, c.generation);
                        reach_reattached += 1;
                    }
                    if (ev == .lost and stopped_while_held) reach_exit_noticed += 1;
                    if (ev == .lost) stopped_while_held = false;
                },
            }
        }
    }
    // Reach: respawns of both kinds were followed, exits noticed, partial grants refused.
    try t.expect(reach_respawn_followed > 0);
    try t.expect(reach_same_identity_followed > 0);
    try t.expect(reach_exit_noticed > 0);
    try t.expect(reach_reattached > 0);
    if (!root) try t.expect(reach_partial_refused > 0);
}
