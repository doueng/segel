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
const focus_map_path: [*:0]const u8 = "/sys/fs/bpf/j313_sched/focus_map";

const BpfObjAttr = extern struct {
    pathname: u64 = 0,
    bpf_fd: u32 = 0,
    file_flags: u32 = 0,
    path_fd: i32 = 0,
    _pad: u32 = 0,
};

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

    fn ensureMapped(self: *SchedFocus, now_ns: u64) void {
        if (self.ptr != null or self.disabled) return;
        if (self.last_probe_ns != 0 and now_ns >= self.last_probe_ns and
            (now_ns - self.last_probe_ns) < 5_000_000_000) return;
        self.last_probe_ns = now_ns;

        if (self.compositor_tgid == 0) {
            const p = linux.getpid();
            if (p > 0) self.compositor_tgid = @intCast(p);
        }

        var attr = BpfObjAttr{ .pathname = @intFromPtr(focus_map_path) };
        const rc = linux.syscall3(.bpf, BPF_OBJ_GET, @intFromPtr(&attr), @sizeOf(BpfObjAttr));
        if (linux.errno(rc) != .SUCCESS) return;
        const fd: i32 = @intCast(rc);

        const prot: u32 = 0x1 | 0x2; // PROT_READ | PROT_WRITE
        const mrc = linux.mmap(null, page_size, @bitCast(prot), .{ .TYPE = .SHARED }, fd, 0);
        if (linux.errno(mrc) != .SUCCESS) {
            _ = linux.close(fd);
            return;
        }
        self.fd = fd;
        self.ptr = @ptrFromInt(mrc);
    }

    pub fn setFocus(self: *SchedFocus, tgid: u32, aux_tgid: u32) void {
        self.focused_tgid = tgid;
        self.focused_aux_tgid = aux_tgid;
        const now = monoNs();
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
        const eff_refresh = if (refresh_mhz >= 30000) refresh_mhz else 60000;
        const flags: u32 = if (animating) focus_flag_animating else 0;
        self.last_refresh_mhz = eff_refresh;
        self.last_flags = flags;
        const now = monoNs();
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
    var sf = SchedFocus{};
    defer sf.deinit();
    sf.setFocus(1234, 0);
    sf.publishFrame(120000, true);
    try std.testing.expectEqual(@as(u32, 1234), sf.focused_tgid);
    try std.testing.expectEqual(@as(u32, 120000), sf.last_refresh_mhz);
}
