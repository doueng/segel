//! Zero-syscall BPF_F_MMAPABLE focus_map writer for j313_sched.
//!
//! Writes segel's compositor PID, focused Wayland client PID, and vblank
//! deadline into /sys/fs/bpf/j313_sched/focus_map via 3 atomic stores (~15 ns)
//! on the 60/120 Hz render thread. Degrades to a no-op if j313-schedd is not
//! running and automatically attaches if j313-schedd starts later.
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

const BPF_OBJ_GET: u32 = 7;
pub const focus_map_path: [*:0]const u8 = "/sys/fs/bpf/j313_sched/focus_map";

const BpfObjAttr = extern struct {
    pathname: u64 = 0,
    bpf_fd: u32 = 0,
    file_flags: u32 = 0,
    path_fd: i32 = 0,
    _pad: u32 = 0,
};

/// Opens the pinned map at `path` and returns its fd, or null when it is absent.
pub const OpenFn = *const fn (path: [*:0]const u8) ?i32;

fn bpfObjGet(path: [*:0]const u8) ?i32 {
    var attr = BpfObjAttr{ .pathname = @intFromPtr(path) };
    const rc = linux.syscall3(.bpf, BPF_OBJ_GET, @intFromPtr(&attr), @sizeOf(BpfObjAttr));
    if (linux.errno(rc) != .SUCCESS) return null;
    return @intCast(rc);
}

fn monoNs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

pub const SchedFocus = struct {
    fd: i32 = -1,
    ptr: ?*volatile FocusMap = null,
    last_probe_ns: u64 = 0,
    compositor_tgid: u32 = 0,
    focused_tgid: u32 = 0,
    focused_aux_tgid: u32 = 0,
    last_refresh_mhz: u32 = 60000,
    last_flags: u32 = 0,
    /// Headless and sim segels (tests) leave the live scheduler's focus_map alone.
    disabled: bool = false,
    /// The pinned map; tests point these at a plain file in a temp directory.
    map_path: [*:0]const u8 = focus_map_path,
    open_fn: OpenFn = bpfObjGet,
    /// The pin's identity when it was mapped. A restarted j313-schedd pins a new
    /// map (a new bpffs inode) at the same path, and the old mapping stays
    /// writable but unread, so this is the only way to see the switch.
    pin_dev: u64 = 0,
    pin_ino: u64 = 0,
    last_check_ns: u64 = 0,

    /// One statx a second, not one per frame at 60/120 Hz.
    const recheck_ns: u64 = 1_000_000_000;
    const probe_ns: u64 = 5_000_000_000;

    const PinId = struct { dev: u64, ino: u64 };

    fn pinId(path: [*:0]const u8) ?PinId {
        var stx: linux.Statx = undefined;
        const rc = linux.statx(linux.AT.FDCWD, path, 0, .{ .INO = true }, &stx);
        if (linux.errno(rc) != .SUCCESS) return null;
        return .{ .dev = (@as(u64, stx.dev_major) << 32) | stx.dev_minor, .ino = stx.ino };
    }

    fn recent(now_ns: u64, since_ns: u64, window_ns: u64) bool {
        return since_ns != 0 and now_ns >= since_ns and (now_ns - since_ns) < window_ns;
    }

    fn ensureMapped(self: *SchedFocus, now_ns: u64) void {
        if (self.disabled) return;
        if (self.ptr != null) {
            if (recent(now_ns, self.last_check_ns, recheck_ns)) return;
            self.last_check_ns = now_ns;
            if (pinId(self.map_path)) |id| {
                if (id.dev == self.pin_dev and id.ino == self.pin_ino) return;
            }
            self.unmap();
            // The pin moved under us, so look for its replacement now rather than in 5 s.
            self.last_probe_ns = 0;
        }
        if (recent(now_ns, self.last_probe_ns, probe_ns)) return;
        self.last_probe_ns = now_ns;

        if (self.compositor_tgid == 0) {
            const p = linux.getpid();
            if (p > 0) self.compositor_tgid = @intCast(p);
        }

        // Stat before opening: a re-pin in between leaves an old id beside the new
        // map, which the next recheck remaps once, instead of a new id on the old map.
        const id = pinId(self.map_path) orelse return;
        const fd = self.open_fn(self.map_path) orelse return;

        const prot: u32 = 0x1 | 0x2; // PROT_READ | PROT_WRITE
        const mrc = linux.mmap(null, page_size, @bitCast(prot), .{ .TYPE = .SHARED }, fd, 0);
        if (linux.errno(mrc) != .SUCCESS) {
            _ = linux.close(fd);
            return;
        }
        self.fd = fd;
        self.ptr = @ptrFromInt(mrc);
        self.pin_dev = id.dev;
        self.pin_ino = id.ino;
        self.last_check_ns = now_ns;
        // Callers publish right after this, which republishes the whole focus state
        // (compositor, focused and aux tgids) into a freshly pinned, zeroed map.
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
    }

    fn unmap(self: *SchedFocus) void {
        if (self.ptr) |p| {
            _ = linux.munmap(@ptrCast(@volatileCast(p)), page_size);
            self.ptr = null;
        }
        if (self.fd >= 0) {
            _ = linux.close(self.fd);
            self.fd = -1;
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
}

test "SchedFocus degrades cleanly when focus_map is absent" {
    // Never the live /sys/fs/bpf/j313_sched/focus_map: a path that cannot exist.
    var sf = SchedFocus{ .map_path = "/nonexistent/segel-sched-focus/focus_map" };
    defer sf.deinit();
    sf.setFocus(1234, 0);
    sf.publishFrame(120000, true);
    try std.testing.expectEqual(@as(u32, 1234), sf.focused_tgid);
    try std.testing.expectEqual(@as(u32, 120000), sf.last_refresh_mhz);
}

fn testOpenPlain(path: [*:0]const u8) ?i32 {
    const rc = linux.open(path, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    return @intCast(rc);
}

/// A fresh page-sized file at `path`: a new inode, as a re-pinned map is.
fn testPin(path: [*:0]const u8) !void {
    const rc = linux.open(path, .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .CLOEXEC = true }, 0o600);
    if (linux.errno(rc) != .SUCCESS) return error.PinFailed;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    if (linux.errno(linux.ftruncate(fd, page_size)) != .SUCCESS) return error.PinFailed;
}

fn testRead(path: [*:0]const u8) !FocusMap {
    const fd = testOpenPlain(path) orelse return error.ReadFailed;
    defer _ = linux.close(fd);
    var bytes: [@sizeOf(FocusMap)]u8 = undefined;
    if (linux.pread(fd, &bytes, bytes.len, 0) != bytes.len) return error.ReadFailed;
    return std.mem.bytesToValue(FocusMap, &bytes);
}

test "SchedFocus remaps a re-pinned or removed focus_map and republishes the focus" {
    const t = std.testing;
    var dir_buf: [96]u8 = undefined;
    var map_buf: [128]u8 = undefined;
    var next_buf: [128]u8 = undefined;
    const pid: u32 = @intCast(linux.getpid());
    const dir_s = try std.fmt.bufPrint(&dir_buf, "/tmp/segel-sched-focus-{d}-{d}\x00", .{ pid, monoNs() });
    const dir: [*:0]const u8 = @ptrCast(dir_s.ptr);
    const map: [*:0]const u8 = @ptrCast((try std.fmt.bufPrint(&map_buf, "{s}/focus_map\x00", .{dir_s[0 .. dir_s.len - 1]})).ptr);
    const next: [*:0]const u8 = @ptrCast((try std.fmt.bufPrint(&next_buf, "{s}/focus_map.next\x00", .{dir_s[0 .. dir_s.len - 1]})).ptr);
    if (linux.errno(linux.mkdir(dir, 0o700)) != .SUCCESS) return error.MkdirFailed;
    defer {
        _ = linux.unlink(map);
        _ = linux.unlink(next);
        _ = linux.rmdir(dir);
    }

    try testPin(map);
    var sf = SchedFocus{ .map_path = map, .open_fn = testOpenPlain };
    defer sf.deinit();
    var now: u64 = 1_000_000_000;
    sf.setFocusAt(4242, 77, now);
    try t.expect(sf.ptr != null);
    const first = try testRead(map);
    try t.expectEqual(@as(u32, 4242), first.focused_tgid);
    try t.expectEqual(@as(u32, 77), first.focused_aux_tgid);
    try t.expectEqual(pid, first.compositor_tgid);

    // j313-schedd restarts: a new map is pinned over the old path.
    try testPin(next);
    if (linux.errno(linux.rename(next, map)) != .SUCCESS) return error.RenameFailed;

    // Inside the recheck interval the frame path skips the statx, so the switch waits.
    now += 100_000_000;
    sf.publishFrameAt(120000, false, now);
    try t.expectEqual(@as(u32, 0), (try testRead(map)).seq);

    // Past it, segel drops the orphaned map and publishes the focus into the new one.
    now += 5_000_000_000;
    sf.publishFrameAt(120000, true, now);
    const second = try testRead(map);
    try t.expect(second.seq != 0 and second.seq % 2 == 0);
    try t.expectEqual(pid, second.compositor_tgid);
    try t.expectEqual(@as(u32, 4242), second.focused_tgid);
    try t.expectEqual(@as(u32, 77), second.focused_aux_tgid);
    try t.expectEqual(@as(u32, 120000), second.refresh_mhz);
    try t.expectEqual(focus_flag_animating, second.flags);

    // j313-schedd stops: the pin is gone, so segel unmaps and closes it.
    _ = linux.unlink(map);
    now += 5_000_000_000;
    sf.publishFrameAt(120000, false, now);
    try t.expect(sf.ptr == null);
    try t.expectEqual(@as(i32, -1), sf.fd);

    // And attaches again once a map is pinned once more.
    try testPin(map);
    now += 6_000_000_000;
    sf.setFocusAt(5151, 0, now);
    const third = try testRead(map);
    try t.expectEqual(pid, third.compositor_tgid);
    try t.expectEqual(@as(u32, 5151), third.focused_tgid);
}
