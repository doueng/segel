//! Declarative scene state, atomic configure-serial barrier, damage-gated blur
//! tracking, direct-scanout eligibility, and frame-time telemetry.
//!
//! Pure Zig, fixed capacities (limits.zig), zero allocation on the 60 Hz frame path.
const std = @import("std");
const limits = @import("../limits.zig");
const ui = @import("ui.zig");

pub const Rect = struct {
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,

    pub fn intersects(a: Rect, b: Rect) bool {
        if (a.w <= 0 or a.h <= 0 or b.w <= 0 or b.h <= 0) return false;
        return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h;
    }

    pub fn covers(a: Rect, b: Rect) bool {
        return a.x <= b.x and a.y <= b.y and a.x + a.w >= b.x + b.w and a.y + a.h >= b.y + b.h;
    }

    pub fn unionWith(a: Rect, b: Rect) Rect {
        if (a.w <= 0 or a.h <= 0) return b;
        if (b.w <= 0 or b.h <= 0) return a;
        const x1 = @min(a.x, b.x);
        const y1 = @min(a.y, b.y);
        const x2 = @max(a.x + a.w, b.x + b.w);
        const y2 = @max(a.y + a.h, b.y + b.h);
        return .{ .x = x1, .y = y1, .w = x2 - x1, .h = y2 - y1 };
    }
};

/// Snap a logical coordinate to exact physical pixels for M1's 1.6x (8/5) scale.
pub fn toPhysical(logical: f32, scale: f32) i32 {
    return @intFromFloat(@round(logical * scale));
}

pub const PlacedWindow = struct {
    win_id: u64 = 0,
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,
    radius: f32 = 11.0,
    border_w: f32 = 0.0,
    border_col: ui.Color = .{},
    opacity: f32 = 1.0,
    floating: bool = false,
    fullscreen: bool = false,
    opaque_surface: bool = true,
};

pub const BarrierEntry = struct {
    win_id: u64 = 0,
    serial: u32 = 0,
    acked: bool = false,
};

pub const BlurSlot = struct {
    active: bool = false,
    phys_rect: Rect = .{},
    dirty: bool = true,
    fbo_tex: u32 = 0,
};

pub const PerfStats = struct {
    frame_us: [limits.perf_ring_max]u32 = [_]u32{0} ** limits.perf_ring_max,
    ring_idx: usize = 0,
    ring_count: usize = 0,
    frames_total: u64 = 0,
    direct_scanout_frames: u64 = 0,
    blur_passes_run: u64 = 0,
    blur_passes_skipped: u64 = 0,
    barriers_committed: u64 = 0,
    barriers_timed_out: u64 = 0,
    last_render_us: u32 = 0,

    pub fn recordFrame(self: *PerfStats, us: u32, direct_scanout: bool) void {
        self.frame_us[self.ring_idx] = us;
        self.ring_idx = (self.ring_idx + 1) % limits.perf_ring_max;
        if (self.ring_count < limits.perf_ring_max) self.ring_count += 1;
        self.frames_total += 1;
        self.last_render_us = us;
        if (direct_scanout) self.direct_scanout_frames += 1;
    }

    pub fn percentileUs(self: *const PerfStats, pct: usize) u32 {
        if (self.ring_count == 0) return 0;
        var tmp: [limits.perf_ring_max]u32 = undefined;
        @memcpy(tmp[0..self.ring_count], self.frame_us[0..self.ring_count]);
        std.mem.sort(u32, tmp[0..self.ring_count], {}, std.sort.asc(u32));
        const idx = @min(self.ring_count - 1, (self.ring_count * pct) / 100);
        return tmp[idx];
    }
};

pub const Scene = struct {
    /// Currently visible layout (swapped atomically when configure barrier finishes).
    active_wins: [limits.layout_rects_max]PlacedWindow = [_]PlacedWindow{.{}} ** limits.layout_rects_max,
    active_len: usize = 0,

    /// Pending layout waiting for clients to ack their xdg_toplevel_configure serials.
    pending_wins: [limits.layout_rects_max]PlacedWindow = [_]PlacedWindow{.{}} ** limits.layout_rects_max,
    pending_len: usize = 0,
    has_pending: bool = false,

    barrier: [limits.barrier_slots_max]BarrierEntry = [_]BarrierEntry{.{}} ** limits.barrier_slots_max,
    barrier_len: usize = 0,
    barrier_deadline_ms: i64 = 0,

    /// Cumulative damage rect in physical pixels since last frame commit.
    damage: Rect = .{},
    full_damage: bool = true,

    /// Damage-gated Kawase blur slots (re-blurred only when damage overlaps).
    blur_slots: [limits.blur_slots_max]BlurSlot = [_]BlurSlot{.{}} ** limits.blur_slots_max,

    /// Built-in UI tree (wallpaper overlays, tabs, notifications, OSD, launcher, hints).
    ui_tree: ui.UiTree = .{},

    /// Global visual preferences (updated from Clojure config).
    blur_enabled: bool = true,
    blur_passes: u8 = 2,
    blur_offset: f32 = 2.0,
    corner_radius: f32 = 11.0,
    wallpaper_loaded: bool = false,

    perf: PerfStats = .{},

    pub fn markFullDamage(self: *Scene) void {
        self.full_damage = true;
        for (&self.blur_slots) |*s| {
            if (s.active) s.dirty = true;
        }
    }

    pub fn addDamage(self: *Scene, phys_rect: Rect) void {
        self.damage = self.damage.unionWith(phys_rect);
        for (&self.blur_slots) |*s| {
            if (s.active and s.phys_rect.intersects(phys_rect)) {
                s.dirty = true;
            }
        }
    }

    pub fn clearDamage(self: *Scene) void {
        self.damage = .{};
        self.full_damage = false;
    }

    /// Stage a new declarative layout. If no windows require configure-serial sync,
    /// commits immediately; otherwise arms the atomic barrier up to barrier_timeout_ms.
    pub fn stageLayout(
        self: *Scene,
        wins: []const PlacedWindow,
        barriers: []const BarrierEntry,
        now_ms: i64,
    ) void {
        const n = @min(wins.len, limits.layout_rects_max);
        if (barriers.len == 0) {
            @memcpy(self.active_wins[0..n], wins[0..n]);
            self.active_len = n;
            self.has_pending = false;
            self.barrier_len = 0;
            self.markFullDamage();
            return;
        }
        @memcpy(self.pending_wins[0..n], wins[0..n]);
        self.pending_len = n;
        self.has_pending = true;
        const bn = @min(barriers.len, limits.barrier_slots_max);
        @memcpy(self.barrier[0..bn], barriers[0..bn]);
        self.barrier_len = bn;
        self.barrier_deadline_ms = now_ms + limits.barrier_timeout_ms;
    }

    /// Record a client commit acknowledging a configure serial; flips atomically
    /// as soon as the final waiting client acks.
    pub fn onClientCommit(self: *Scene, win_id: u64, acked_serial: u32) bool {
        if (!self.has_pending) return false;
        var all_done = true;
        for (self.barrier[0..self.barrier_len]) |*e| {
            if (e.win_id == win_id and acked_serial >= e.serial) {
                e.acked = true;
            }
            if (!e.acked) all_done = false;
        }
        if (all_done) {
            self.commitPending(false);
            return true;
        }
        return false;
    }

    /// Flush pending atomic layout if the 12 ms deadline expired.
    pub fn checkBarrierTimeout(self: *Scene, now_ms: i64) bool {
        if (!self.has_pending) return false;
        if (now_ms >= self.barrier_deadline_ms) {
            self.commitPending(true);
            return true;
        }
        return false;
    }

    fn commitPending(self: *Scene, timed_out: bool) void {
        @memcpy(self.active_wins[0..self.pending_len], self.pending_wins[0..self.pending_len]);
        self.active_len = self.pending_len;
        self.has_pending = false;
        self.barrier_len = 0;
        self.perf.barriers_committed += 1;
        if (timed_out) self.perf.barriers_timed_out += 1;
        self.markFullDamage();
    }

    /// Direct scanout gate: true when a single opaque fullscreen window covers the
    /// entire physical output with no UI quads or text runs on top.
    pub fn directScanoutCandidate(self: *const Scene, logical_w: i32, logical_h: i32) ?u64 {
        if (self.ui_tree.quads_len > 0 or self.ui_tree.runs_len > 0) return null;
        if (self.active_len == 0) return null;
        const top = self.active_wins[self.active_len - 1];
        if (!top.opaque_surface or top.opacity < 0.999) return null;
        if (!top.fullscreen and top.radius > 0.5) return null;
        const screen = Rect{ .x = 0, .y = 0, .w = logical_w, .h = logical_h };
        const win_rect = Rect{ .x = top.x, .y = top.y, .w = top.w, .h = top.h };
        if (win_rect.covers(screen)) return top.win_id;
        return null;
    }

    /// Front-to-back occlusion test: returns true if background/wallpaper can be skipped.
    pub fn isBackgroundOccluded(self: *const Scene, logical_w: i32, logical_h: i32) bool {
        const screen = Rect{ .x = 0, .y = 0, .w = logical_w, .h = logical_h };
        for (self.active_wins[0..self.active_len]) |w| {
            if (w.opaque_surface and w.opacity >= 0.999 and w.radius <= 0.5) {
                if ((Rect{ .x = w.x, .y = w.y, .w = w.w, .h = w.h }).covers(screen)) return true;
            }
        }
        return false;
    }

    /// Hit-test placed windows top-to-bottom at logical (lx, ly).
    pub fn windowAt(self: *const Scene, lx: f32, ly: f32) ?PlacedWindow {
        var i: usize = self.active_len;
        while (i > 0) {
            i -= 1;
            const w = self.active_wins[i];
            const fx: f32 = @floatFromInt(w.x);
            const fy: f32 = @floatFromInt(w.y);
            const fw: f32 = @floatFromInt(w.w);
            const fh: f32 = @floatFromInt(w.h);
            if (lx >= fx and lx < fx + fw and ly >= fy and ly < fy + fh) return w;
        }
        return null;
    }
};
