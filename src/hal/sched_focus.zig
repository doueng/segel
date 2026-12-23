//! BPF_F_MMAPABLE focus_map writer for j313_sched.
//!
//! Writes segel's compositor PID, focused Wayland client PID, and vblank
//! deadline into j313-schedd's focus_map via 3 atomic stores (~15 ns) on the
//! 60/120 Hz render thread, plus one poll(0) on the daemon's map socket.
//! Degrades to a no-op if j313-schedd is not running and attaches when it
//! starts. j313_handoff.zig is a byte-identical copy of the guix repo's
//! desktop/build/j313-sched/src/handoff.zig (its checks.edn compares them).
const std = @import("std");
const linux = std.os.linux;

pub const page_size: usize = 16384;
pub const focus_flag_animating: u32 = 1 << 0;

/// Matches desktop/build/j313-sched/src/j313_abi.h struct j313_focus byte-for-byte.
pub const FocusMap = extern struct {
    seq: u32 = 0,
    compositor_tgid: u32 = 0,
    focused_tgid: u32 = 0,
    focused_aux_tgid: u32 = 0,
    frame_start_ns: u64 = 0,
    next_vblank_ns: u64 = 0,
    refresh_mhz: u32 = 60000,
    flags: u32 = 0,
    reserved: [6]u32 = @splat(0),

    pub fn publish(self: *volatile FocusMap, next: FocusMap) void {
        std.debug.assert(next.next_vblank_ns >= next.frame_start_ns);
        std.debug.assert(next.refresh_mhz > 0);
        const s = @atomicLoad(u32, @as(*const u32, @ptrCast(@volatileCast(&self.seq))), .monotonic);
        const odd = s +% 1;
        @atomicStore(u32, @as(*u32, @ptrCast(@volatileCast(&self.seq))), odd, .release);
        self.compositor_tgid = next.compositor_tgid;
        self.focused_tgid = next.focused_tgid;
        self.focused_aux_tgid = next.focused_aux_tgid;
        self.frame_start_ns = next.frame_start_ns;
        self.next_vblank_ns = next.next_vblank_ns;
        self.refresh_mhz = next.refresh_mhz;
        self.flags = next.flags;
        const even = s +% 2;
        std.debug.assert(((odd ^ even) & 1) == 1);
        @atomicStore(u32, @as(*u32, @ptrCast(@volatileCast(&self.seq))), even, .release);
    }
};

comptime {
    if (@sizeOf(FocusMap) != 64) @compileError("FocusMap ABI mismatch: expected 64 bytes");
    if (@offsetOf(FocusMap, "frame_start_ns") != 16) @compileError("FocusMap.frame_start_ns offset mismatch");
    if (@offsetOf(FocusMap, "next_vblank_ns") != 24) @compileError("FocusMap.next_vblank_ns offset mismatch");
}

const handoff = @import("j313_handoff.zig");
const paths = @import("../paths.zig");

fn monoNs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

pub const SchedFocus = struct {
    /// focus_map's fd, handed over by j313-schedd's map socket. The daemon's
    /// connection closing is how a respawn shows, so no pin path or inode is
    /// compared (a re-pinned map can reuse the old inode number).
    /// Non-blocking (`wait_ms = 0`): never stall the 120 Hz render thread.
    /// The empty path names no daemon; live() sets the real one into `path_buf`.
    path_buf: [std.posix.PATH_MAX]u8 = @splat(0),
    has_path_buf: bool = false,
    maps: handoff.Client = .{ .path = "", .want = handoff.Slot.focus_map.bit(), .wait_ms = 0 },
    ptr: ?*volatile FocusMap = null,
    compositor_tgid: u32 = 0,
    focused_tgid: u32 = 0,
    focused_aux_tgid: u32 = 0,
    last_refresh_mhz: u32 = 60000,
    last_flags: u32 = 0,
    /// Headless, sim and SEGEL_DRM_CARD segels (tests) leave the live scheduler's focus_map alone.
    disabled: bool = false,

    /// segel's writer for the running j313-schedd, disabled when its socket's
    /// path cannot be resolved.
    pub fn live() SchedFocus {
        var self: SchedFocus = .{};
        if (paths.run(&self.path_buf, handoff.socket_run_path)) |_| {
            self.has_path_buf = true;
        } else |_| {
            self.disabled = true;
        }
        return self;
    }

    /// Drive a pending non-blocking handshake or disconnect wakeup from epoll,
    /// republishing the current focus if a new generation just attached.
    pub fn poll(self: *SchedFocus) void {
        if (self.disabled) return;
        const had_ptr = self.ptr != null;
        const now = monoNs();
        self.ensureMapped(now);
        if (!had_ptr and self.ptr != null) self.publishCurrent(now);
    }

    /// One poll(0) a frame while attached; a non-blocking connect at most every
    /// probe interval while j313-schedd is down.
    fn ensureMapped(self: *SchedFocus, now_ns: u64) void {
        if (self.disabled) return;
        if (self.has_path_buf) self.maps.path = @ptrCast(&self.path_buf);
        if (self.compositor_tgid == 0) {
            const p = linux.getpid();
            if (p > 0) self.compositor_tgid = @intCast(p);
        }
        switch (self.maps.refresh(now_ns)) {
            .none => {},
            .lost => self.unmap(),
            // A run's fds replace whatever was mapped. Callers publish right after
            // this, which republishes the whole focus state (compositor, focused
            // and aux tgids) into the new run's zeroed map.
            .attached, .new_generation => {
                self.unmap();
                const prot: u32 = 0x1 | 0x2; // PROT_READ | PROT_WRITE
                const mrc = linux.mmap(null, page_size, @bitCast(prot), .{ .TYPE = .SHARED }, self.maps.fd(.focus_map), 0);
                // Not mappable: drop the fds and try again after a probe interval.
                if (linux.errno(mrc) != .SUCCESS) return self.maps.reset();
                self.ptr = @ptrFromInt(mrc);
            },
        }
    }

    fn publishCurrent(self: *SchedFocus, now: u64) void {
        const ptr = self.ptr orelse return;
        const eff_refresh = @max(self.last_refresh_mhz, 60000);
        const period_ns: u64 = 1_000_000_000_000 / @as(u64, eff_refresh);
        ptr.publish(.{
            .compositor_tgid = self.compositor_tgid,
            .focused_tgid = self.focused_tgid,
            .focused_aux_tgid = self.focused_aux_tgid,
            .frame_start_ns = now,
            .next_vblank_ns = now + period_ns,
            .refresh_mhz = eff_refresh,
            .flags = self.last_flags,
        });
    }

    pub fn setFocus(self: *SchedFocus, tgid: u32, aux_tgid: u32) void {
        self.setFocusAt(tgid, aux_tgid, monoNs());
    }

    fn setFocusAt(self: *SchedFocus, tgid: u32, aux_tgid: u32, now: u64) void {
        self.focused_tgid = tgid;
        self.focused_aux_tgid = aux_tgid;
        self.ensureMapped(now);
        const ptr = self.ptr orelse return;
        const period_ns: u64 = 1_000_000_000_000 / @as(u64, @max(self.last_refresh_mhz, 60000));
        ptr.publish(.{
            .compositor_tgid = self.compositor_tgid,
            .focused_tgid = tgid,
            .focused_aux_tgid = aux_tgid,
            .frame_start_ns = now,
            .next_vblank_ns = now + period_ns,
            .refresh_mhz = self.last_refresh_mhz,
            .flags = self.last_flags,
        });
    }

    pub fn publishFrame(self: *SchedFocus, refresh_mhz: u32, animating: bool) void {
        self.publishFrameAt(refresh_mhz, animating, monoNs());
    }

    fn publishFrameAt(self: *SchedFocus, refresh_mhz: u32, animating: bool, now: u64) void {
        const eff_refresh = if (refresh_mhz >= 30000) refresh_mhz else 60000;
        const flags: u32 = if (animating) focus_flag_animating else 0;
        self.last_refresh_mhz = eff_refresh;
        self.last_flags = flags;
        self.ensureMapped(now);
        const ptr = self.ptr orelse return;
        const period_ns: u64 = 1_000_000_000_000 / @as(u64, eff_refresh);
        ptr.publish(.{
            .compositor_tgid = self.compositor_tgid,
            .focused_tgid = self.focused_tgid,
            .focused_aux_tgid = self.focused_aux_tgid,
            .frame_start_ns = now,
            .next_vblank_ns = now + period_ns,
            .refresh_mhz = eff_refresh,
            .flags = flags,
        });
    }

    pub fn deinit(self: *SchedFocus) void {
        self.unmap();
        self.maps.reset();
    }

    fn unmap(self: *SchedFocus) void {
        if (self.ptr) |p| {
            _ = linux.munmap(@ptrCast(@volatileCast(p)), page_size);
            self.ptr = null;
        }
    }
};

test "FocusMap ABI layout and seqlock publish" {
    const t = std.testing;
    var page: FocusMap = .{};
    const vpage: *volatile FocusMap = &page;
    vpage.publish(.{
        .compositor_tgid = 42,
        .focused_tgid = 999,
        .focused_aux_tgid = 0,
        .frame_start_ns = 10_000_000,
        .next_vblank_ns = 26_666_666,
        .refresh_mhz = 60000,
        .flags = focus_flag_animating,
    });
    try t.expectEqual(@as(u32, 2), page.seq);
    try t.expectEqual(@as(u32, 42), page.compositor_tgid);
    try t.expectEqual(@as(u32, 999), page.focused_tgid);
    try t.expectEqual(@as(u64, 26_666_666), page.next_vblank_ns);
    try t.expectEqual(focus_flag_animating, page.flags);

    // SchedFocus must never stall the render thread with a blocking wait_ms.
    const sf_default: SchedFocus = .{};
    try t.expectEqual(@as(i32, 0), sf_default.maps.wait_ms);
}

// Map-following DST against a real handoff socket and real files.
// Promise: whatever page segel writes is the live j313-schedd run's focus_map
// (never a dead run's, even when the new run's map reuses the old inode); a
// tick after attaching leaves that map holding segel's whole focus state; a
// daemon exit unmaps at the next tick; a live daemon is reattached within one
// probe interval.
test "focus_map writes follow j313-schedd respawns and republish the focus (seeded DST on a real handoff socket)" {
    const t = std.testing;
    const Fake = handoff.testing.FakeDaemon;
    const pid: u32 = @intCast(linux.getpid());
    var reach_respawn_followed: usize = 0;
    var reach_same_identity_followed: usize = 0;
    var reach_exit_unmapped: usize = 0;
    var seed: u64 = 0;
    while (seed < 64) : (seed += 1) {
        var prng = std.Random.DefaultPrng.init(seed);
        errdefer std.debug.print("failing seed {d}\n", .{seed});
        const r = prng.random();
        var d: Fake = .{};
        try d.init("segel-sched-focus", seed);
        defer d.deinit();
        if (r.boolean()) d.startFresh();
        var sf = SchedFocus{};
        sf.maps.path = &d.sock;
        sf.maps.wait_ms = 0;
        defer sf.deinit();
        // Swarm: per-seed weights over {fresh respawn, same-identity respawn, exit, pump, advance,
        // setFocus tick, publishFrame tick}.
        var w: [7]u32 = undefined;
        for (&w) |*x| x.* = r.uintLessThan(u32, 6);
        w[3] += 1;
        w[6] += 1;
        const steps = ([_]u32{ 4, 40, 300 })[r.uintLessThan(usize, 3)];
        var now: u64 = 1_000_000_000;
        var mapped_gen: u64 = 0;
        var restarted_since: enum { no, fresh, same } = .no;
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
                0, 1 => {
                    d.stop(r.boolean());
                    if (op == 1) d.startSameIdentity() else d.startFresh();
                    restarted_since = if (op == 1) .same else .fresh;
                },
                2 => d.stop(r.boolean()),
                3 => d.pump(),
                4 => now += ([_]u64{ 0, 16_666_666, 1_000_000_000, 4_999_999_999, 5_000_000_000, 10_000_000_000 })[r.uintLessThan(usize, 6)],
                else => {
                    const was_mapped = sf.ptr != null;
                    if (op == 5)
                        sf.setFocusAt(r.uintLessThan(u32, 1 << 22), r.uintLessThan(u32, 3), now)
                    else
                        sf.publishFrameAt(([_]u32{ 0, 60000, 120000 })[r.uintLessThan(usize, 3)], r.boolean(), now);
                    if (sf.ptr) |p| {
                        // Safety: the mapped page is the live run's focus_map.
                        try t.expect(d.up());
                        try t.expectEqual(d.generation, sf.maps.generation);
                        const page: [*]const volatile u8 = @ptrCast(p);
                        var g: u64 = 0;
                        for (std.mem.asBytes(&g), 0..) |*b, i| b.* = page[handoff.testing.marker_off + i];
                        try t.expectEqual(d.generation, g);
                        // Republish: the live map holds the whole focus state.
                        var bytes: [@sizeOf(FocusMap)]u8 = undefined;
                        try t.expectEqual(bytes.len, linux.pread(d.liveFd(.focus_map), &bytes, bytes.len, 0));
                        const live = std.mem.bytesToValue(FocusMap, &bytes);
                        try t.expect(live.seq != 0 and live.seq % 2 == 0);
                        try t.expectEqual(pid, live.compositor_tgid);
                        try t.expectEqual(sf.focused_tgid, live.focused_tgid);
                        try t.expectEqual(sf.focused_aux_tgid, live.focused_aux_tgid);
                        try t.expectEqual(sf.last_refresh_mhz, live.refresh_mhz);
                        try t.expectEqual(sf.last_flags, live.flags);
                        if (sf.maps.generation != mapped_gen) {
                            switch (restarted_since) {
                                .fresh => reach_respawn_followed += 1,
                                .same => reach_same_identity_followed += 1,
                                .no => {},
                            }
                            restarted_since = .no;
                            mapped_gen = sf.maps.generation;
                        }
                    } else {
                        for (sf.maps.fds) |f| try t.expectEqual(@as(i32, -1), f);
                        if (was_mapped) reach_exit_unmapped += 1;
                        // Bounded latency: a live daemon is retried within one probe.
                        const c = &sf.maps;
                        if (d.up()) try t.expect(c.pending or (c.last_probe_ns != null and now - c.last_probe_ns.? < c.probe_ns));
                    }
                },
            }
        }
    }
    // Reach: respawns of both kinds were followed, exits unmapped.
    try t.expect(reach_respawn_followed > 0);
    try t.expect(reach_same_identity_followed > 0);
    try t.expect(reach_exit_unmapped > 0);
}
