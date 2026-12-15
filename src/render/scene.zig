//! Declarative scene state, atomic configure-serial barrier, damage-gated blur
//! tracking, direct-scanout eligibility, and frame-time telemetry.
//!
//! Pure Zig, fixed capacities (limits.zig), zero allocation on the 60 Hz frame path.
const std = @import("std");
const limits = @import("../limits.zig");
const ui = @import("ui.zig");
const ui_motion = @import("ui_motion.zig");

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

pub const FRect = struct { x: f32, y: f32, w: f32, h: f32 };

/// Where a window's buffer goes for its slot PX,PY,PW,PH (physical px).
/// The slot is the window's xdg geometry: a client that draws a shadow or
/// other margin around it (GTK and Chrome with client-side decorations) has a
/// buffer larger than its geometry, offset by geometry.x/y. Pointer input
/// already maps the slot to the geometry (updatePointerFocus), so the picture must
/// too. CLIP when the buffer is not exactly the slot; BACKDROP when the
/// geometry is smaller than the slot (the client has not drawn its new size).
pub const Placement = struct { x: f32, y: f32, w: f32, h: f32, clip: bool, backdrop: bool };

pub fn placeBuffer(sw: i32, sh: i32, gx: i32, gy: i32, gw: i32, gh: i32, slot_w: i32, slot_h: i32, px: f32, py: f32, pw: f32, ph: f32, scale: f32) Placement {
    const none = Placement{ .x = px, .y = py, .w = pw, .h = ph, .clip = false, .backdrop = false };
    if (sw <= 0 or sh <= 0) return none;
    const geo_w = if (gw > 0) gw else sw;
    const geo_h = if (gh > 0) gh else sh;
    const off_x: i32 = if (gw > 0) gx else 0;
    const off_y: i32 = if (gh > 0) gy else 0;
    const exact = @abs(geo_w - slot_w) <= 1 and @abs(geo_h - slot_h) <= 1 and off_x == 0 and off_y == 0 and sw == geo_w and sh == geo_h;
    if (exact) return none;
    return .{
        .x = px - @as(f32, @floatFromInt(toPhysical(@floatFromInt(off_x), scale))),
        .y = py - @as(f32, @floatFromInt(toPhysical(@floatFromInt(off_y), scale))),
        .w = @floatFromInt(toPhysical(@floatFromInt(sw), scale)),
        .h = @floatFromInt(toPhysical(@floatFromInt(sh), scale)),
        .clip = true,
        .backdrop = geo_w < slot_w - 1 or geo_h < slot_h - 1,
    };
}

/// Where a popup surface (a right-click menu, a dropdown) goes, in physical
/// px: SX,SY is its offset from its window's buffer origin and SW x SH its
/// size, both logical, as wlr_xdg_surface_for_each_popup_surface gives them;
/// OX,OY is the buffer origin placeBuffer chose. Popups are never clipped to
/// the window's slot: a menu may hang over its edge, as on Hyprland and sway.
pub fn popupRect(ox: f32, oy: f32, sx: i32, sy: i32, sw: i32, sh: i32, scale: f32) FRect {
    return .{
        .x = ox + @as(f32, @floatFromInt(toPhysical(@floatFromInt(sx), scale))),
        .y = oy + @as(f32, @floatFromInt(toPhysical(@floatFromInt(sy), scale))),
        .w = @floatFromInt(toPhysical(@floatFromInt(@max(sw, 0)), scale)),
        .h = @floatFromInt(toPhysical(@floatFromInt(@max(sh, 0)), scale)),
    };
}

/// The texture coordinates (u0, v0, du, dv) that sample a client's
/// wp_viewport source box SX,SY,SW,SH out of its BW x BH buffer. A client
/// such as Chrome rounds its buffer up (2532 px for a 2531 px window) and
/// names the part to show with set_source; drawing the whole buffer into the
/// window would squeeze it by a pixel and blur it most at the middle.
pub fn sourceUv(sx: f64, sy: f64, sw: f64, sh: f64, bw: i32, bh: i32) [4]f32 {
    if (bw <= 0 or bh <= 0 or sw <= 0 or sh <= 0) return .{ 0, 0, 1, 1 };
    const fw: f64 = @floatFromInt(bw);
    const fh: f64 = @floatFromInt(bh);
    return .{ @floatCast(sx / fw), @floatCast(sy / fh), @floatCast(sw / fw), @floatCast(sh / fh) };
}

/// Where an IW x IH image goes to cover an OW x OH output without changing its
/// shape, as Dusk's `:fit :cover` draws the wallpaper under Hyprland: one
/// scale factor, the larger of the two that fill each side, centred, with the
/// overflow off-screen.
pub fn coverRect(iw: i32, ih: i32, ow: f32, oh: f32) FRect {
    if (iw <= 0 or ih <= 0) return .{ .x = 0, .y = 0, .w = ow, .h = oh };
    const fw: f32 = @floatFromInt(iw);
    const fh: f32 = @floatFromInt(ih);
    const k = @max(ow / fw, oh / fh);
    const w = fw * k;
    const h = fh * k;
    return .{ .x = (ow - w) / 2.0, .y = (oh - h) / 2.0, .w = w, .h = h };
}

/// The Liquid Glass look (set-visuals! :glass-*), used by render/glass.zig.
/// Compositor.init sets these (Scene.resetVisuals): segel's compositor lives in
/// zeroed static bytes, where field defaults never apply.
pub const GlassParams = struct {
    /// Largest shift of the backdrop at the very edge, logical px. The shader
    /// caps it at 0.45 x bezel: more would fold the band into a mirror image.
    refraction: f32 = 11.0,
    /// Width of the lens band inside the edge, logical px.
    bezel: f32 = 24.0,
    /// How much of the unblurred backdrop shows through the lens band (0..1).
    sharp: f32 = 0.6,
    /// Rim and specular strength (0 turns them off).
    highlight: f32 = 1.0,
    /// Tint mixed over the blur: rgb and amount.
    tint: [4]f32 = .{ 0.10, 0.10, 0.16, 0.12 },
    /// Direction the light comes from (screen space, y down): top left.
    light: [2]f32 = .{ 0.6, 0.8 },
    /// Dual-Kawase levels below the 1/4-scale copy (1..3): more is blurrier.
    levels: u8 = 2,
};

/// One window's glass rule parameters (a :glass map in a window rule): each
/// field left NaN takes the global value from set-visuals!.
pub const GlassOverride = struct {
    refraction: f32 = std.math.nan(f32),
    bezel: f32 = std.math.nan(f32),
    sharp: f32 = std.math.nan(f32),
    highlight: f32 = std.math.nan(f32),
    tint_r: f32 = std.math.nan(f32),
    tint_g: f32 = std.math.nan(f32),
    tint_b: f32 = std.math.nan(f32),
    tint_a: f32 = std.math.nan(f32),

    pub fn apply(self: GlassOverride, base: GlassParams) GlassParams {
        var p = base;
        if (!std.math.isNan(self.refraction)) p.refraction = self.refraction;
        if (!std.math.isNan(self.bezel)) p.bezel = self.bezel;
        if (!std.math.isNan(self.sharp)) p.sharp = self.sharp;
        if (!std.math.isNan(self.highlight)) p.highlight = self.highlight;
        if (!std.math.isNan(self.tint_r)) p.tint = .{ self.tint_r, self.tint_g, self.tint_b, p.tint[3] };
        if (!std.math.isNan(self.tint_a)) p.tint[3] = self.tint_a;
        return p;
    }
};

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
    /// Liquid Glass under this window (a :glass window rule), and the rule's
    /// own parameters. Its popups get glass too.
    glass: bool = false,
    glass_over: GlassOverride = .{},
    /// Where the window is drawn this frame, logical and fractional: its
    /// slot, or on the way there from FROM while a resize animates
    /// (Scene.tickMotion). Input, configures and scanout use the slot.
    draw: FRect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    from: FRect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },

    pub fn slot(self: PlacedWindow) FRect {
        return .{ .x = @floatFromInt(self.x), .y = @floatFromInt(self.y), .w = @floatFromInt(self.w), .h = @floatFromInt(self.h) };
    }
};

/// Cubic ease-out: fast at first, settling gently.
pub fn easeOut(t: f32) f32 {
    const u = 1.0 - std.math.clamp(t, 0.0, 1.0);
    return 1.0 - u * u * u;
}

pub fn lerpRect(a: FRect, b: FRect, k: f32) FRect {
    return .{ .x = a.x + (b.x - a.x) * k, .y = a.y + (b.y - a.y) * k, .w = a.w + (b.w - a.w) * k, .h = a.h + (b.h - a.h) * k };
}

fn sameRect(a: FRect, b: FRect) bool {
    return @abs(a.x - b.x) < 0.01 and @abs(a.y - b.y) < 0.01 and @abs(a.w - b.w) < 0.01 and @abs(a.h - b.h) < 0.01;
}

pub const BarrierEntry = struct {
    win_id: u64 = 0,
    serial: u32 = 0,
    acked: bool = false,
};

pub const PerfStats = struct {
    frame_us: [limits.perf_ring_max]u32 = @splat(0),
    ring_idx: usize = 0,
    ring_count: usize = 0,
    frames_total: u64 = 0,
    direct_scanout_frames: u64 = 0,
    dmabuf_feedback_sent: u64 = 0,
    /// GPU waits for a client's explicit-sync acquire point before sampling its buffer (T420).
    acquire_waits: u64 = 0,
    overlay_frames: u64 = 0,
    /// Frames that showed a video on the overlay plane (T477, render/plane.zig),
    /// and plane configurations a test-only commit refused.
    video_plane_frames: u64 = 0,
    video_plane_rejected: u64 = 0,
    partial_damage_frames: u64 = 0,
    full_damage_frames: u64 = 0,
    /// Glass under segel's own cards (launcher, OSD, notifications): live
    /// blurs built, and frames that reused one (perf :blur-run, :blur-skipped).
    blur_passes_run: u64 = 0,
    blur_passes_skipped: u64 = 0,
    glass_bg_builds: u64 = 0,
    glass_live_builds: u64 = 0,
    glass_live_reused: u64 = 0,
    /// Client commits that damaged something: what an idle frame may answer.
    client_commits: u64 = 0,
    /// Physical pixels each composed frame repainted (its scissor), summed.
    repaint_px: u64 = 0,
    /// GPU time of composed frames (GL_EXT_disjoint_timer_query), us; a ring
    /// like frame_us. gpu_frames counts frames timed.
    gpu_us: [limits.perf_ring_max]u32 = @splat(0),
    gpu_idx: usize = 0,
    gpu_count: usize = 0,
    gpu_frames: u64 = 0,
    /// The damage check (set-damage-check!): frames compared against a full
    /// redraw, frames that differed, and the most pixels that did.
    damage_checked: u64 = 0,
    damage_mismatch_frames: u64 = 0,
    damage_mismatch_px_max: u64 = 0,
    barriers_committed: u64 = 0,
    barriers_timed_out: u64 = 0,
    last_render_us: u32 = 0,
    /// Frames that showed a window whose buffer did not match its layout rect
    /// (stretched, squashed or cropped while the client caught up): visible jank.
    mismatch_frames: u64 = 0,
    /// Of those, frames where a buffer was smaller than its slot, so the backdrop
    /// showed beside it (a gap). A larger buffer is only clipped at its slot's edge.
    gap_frames: u64 = 0,
    /// Layouts that showed at once, without the wait they would have had,
    /// because they opened a window.
    layouts_opened_now: u64 = 0,
    /// Monotonic start time (us) of each recent frame, for pacing.
    frame_start_us: [limits.perf_ring_max]i64 = @splat(0),
    frame_ts_idx: usize = 0,
    /// How long the last staged layout waited for its clients before it showed (us).
    last_flip_wait_us: i64 = 0,
    staged_at_us: i64 = 0,

    pub fn recordFrameStart(self: *PerfStats, now_us: i64) void {
        self.frame_start_us[self.frame_ts_idx] = now_us;
        self.frame_ts_idx = (self.frame_ts_idx + 1) % limits.perf_ring_max;
    }

    pub fn recordFrame(self: *PerfStats, us: u32, direct_scanout: bool) void {
        self.frame_us[self.ring_idx] = us;
        self.ring_idx = (self.ring_idx + 1) % limits.perf_ring_max;
        if (self.ring_count < limits.perf_ring_max) self.ring_count += 1;
        self.frames_total += 1;
        self.last_render_us = us;
        if (direct_scanout) self.direct_scanout_frames += 1;
    }

    pub fn recordGpu(self: *PerfStats, us: u32) void {
        self.gpu_us[self.gpu_idx] = us;
        self.gpu_idx = (self.gpu_idx + 1) % limits.perf_ring_max;
        if (self.gpu_count < limits.perf_ring_max) self.gpu_count += 1;
        self.gpu_frames += 1;
    }

    pub fn gpuPercentileUs(self: *const PerfStats, pct: usize) u32 {
        return percentileOf(self.gpu_us[0..self.gpu_count], pct);
    }

    pub fn recordDamageKind(self: *PerfStats, partial: bool) void {
        if (partial) {
            self.partial_damage_frames += 1;
        } else {
            self.full_damage_frames += 1;
        }
    }

    pub fn percentileUs(self: *const PerfStats, pct: usize) u32 {
        return percentileOf(self.frame_us[0..self.ring_count], pct);
    }

    fn percentileOf(xs: []const u32, pct: usize) u32 {
        if (xs.len == 0) return 0;
        var tmp: [limits.perf_ring_max]u32 = undefined;
        @memcpy(tmp[0..xs.len], xs);
        std.mem.sort(u32, tmp[0..xs.len], {}, std.sort.asc(u32));
        const idx = @min(xs.len - 1, (xs.len * pct) / 100);
        return tmp[idx];
    }
};

pub const Scene = struct {
    /// Currently visible layout (swapped atomically when configure barrier finishes).
    active_wins: [limits.layout_rects_max]PlacedWindow = @splat(.{}),
    active_len: usize = 0,

    /// Pending layout waiting for clients to ack their xdg_toplevel_configure serials.
    pending_wins: [limits.layout_rects_max]PlacedWindow = @splat(.{}),
    pending_len: usize = 0,
    has_pending: bool = false,

    barrier: [limits.barrier_slots_max]BarrierEntry = @splat(.{}),
    barrier_len: usize = 0,
    barrier_deadline_ms: i64 = 0,
    /// How long a layout may wait for its clients to draw their new sizes.
    /// Only layout changes wait (input, focus and overlays never do), so this
    /// can be long enough for Ghostty and Chrome to redraw.
    barrier_timeout_ms: i64 = limits.barrier_timeout_ms,

    /// What changed on screen since the last frame, physical px: one union
    /// rect, or everything. A frame repaints only this (plus what its buffer
    /// missed since it was last shown, render/gpu.zig), so whatever changes
    /// the picture must report it: addDamage and friends, or markFullDamage.
    damage: Rect = .{},
    full_damage: bool = true,

    /// Built-in UI tree (wallpaper overlays, tabs, notifications, OSD, launcher, hints).
    ui_tree: ui.UiTree = .{},
    /// Tab pills springing to their new rects (set-visuals! :tab-ms, T440).
    ui_motion: ui_motion.UiMotion = .{},

    /// Global visual preferences (updated from Clojure config).
    blur_enabled: bool = true,
    blur_passes: u8 = 2,
    blur_offset: f32 = 2.0,
    corner_radius: f32 = 11.0,
    wallpaper_loaded: bool = false,
    /// Liquid Glass look (set-visuals! :glass-*).
    glass: GlassParams = .{},

    /// Glass on for every :glass window, popup, layer and card (set-visuals!
    /// :glass false turns it all off at once).
    glass_enabled: bool = true,
    /// Glass under top and overlay layer surfaces that do not cover the output
    /// (set-visuals! :glass-layers).
    glass_layers: bool = false,

    /// What changed under segel's glass since the last frame, for the live
    /// blurs under floating glass (render/glass.zig): every damage except the
    /// cursor's (addTopDamage, drawn over everything) and each glass window's
    /// own commits (addOwnDamage), which change the backdrop of everything
    /// but that window. A live blur is reused while none of this meets it.
    backdrop_damage: Rect = .{},
    backdrop_full: bool = true,
    own_damage: [limits.own_damage_max]OwnDamage = @splat(.{}),
    own_len: usize = 0,

    perf: PerfStats = .{},

    /// Window and pane resizes glide from where each window was drawn to its
    /// new slot over this many ms, easing out (set-visuals! :resize-ms); 0
    /// shows a layout at once. Only the drawn rect moves: each client draws
    /// its new size once, before the layout shows (the barrier), and the GPU
    /// scales that buffer into the rect, so nothing re-lays out per frame.
    motion_ms: u32 = 0,
    /// When the running animation started; 0 until its first frame.
    motion_start_ms: i64 = 0,
    moving: bool = false,

    pub const OwnDamage = struct { win_id: u64 = 0, rect: Rect = .{} };

    /// The look's defaults, which zeroed memory lacks (Compositor.init).
    pub fn resetVisuals(self: *Scene) void {
        const d = Scene{};
        self.blur_enabled = d.blur_enabled;
        self.blur_passes = d.blur_passes;
        self.blur_offset = d.blur_offset;
        self.corner_radius = d.corner_radius;
        self.glass = d.glass;
        self.glass_enabled = d.glass_enabled;
        self.glass_layers = d.glass_layers;
        self.motion_ms = d.motion_ms;
        self.full_damage = true;
        self.backdrop_full = true;
    }

    pub fn markFullDamage(self: *Scene) void {
        self.full_damage = true;
        self.backdrop_full = true;
    }

    pub fn addDamage(self: *Scene, phys_rect: Rect) void {
        self.damage = self.damage.unionWith(phys_rect);
        self.backdrop_damage = self.backdrop_damage.unionWith(phys_rect);
    }

    /// Damage from glass window WIN_ID's own commit: the backdrop under that
    /// window stays as it was, so its live blur stays valid.
    pub fn addOwnDamage(self: *Scene, win_id: u64, phys_rect: Rect) void {
        self.damage = self.damage.unionWith(phys_rect);
        for (self.own_damage[0..self.own_len]) |*o| {
            if (o.win_id == win_id) {
                o.rect = o.rect.unionWith(phys_rect);
                return;
            }
        }
        if (self.own_len < self.own_damage.len) {
            self.own_damage[self.own_len] = .{ .win_id = win_id, .rect = phys_rect };
            self.own_len += 1;
        } else {
            self.backdrop_damage = self.backdrop_damage.unionWith(phys_rect);
        }
    }

    /// Damage drawn over everything (the software cursor): no glass blurs it.
    pub fn addTopDamage(self: *Scene, phys_rect: Rect) void {
        self.damage = self.damage.unionWith(phys_rect);
    }

    pub fn clearDamage(self: *Scene) void {
        self.damage = .{};
        self.full_damage = false;
        self.backdrop_damage = .{};
        self.backdrop_full = false;
        self.own_len = 0;
    }

    /// True when the backdrop inside BOX (physical px) of glass element OWNER
    /// (a window id, or 0 for none) may have changed since the last frame.
    pub fn backdropChanged(self: *const Scene, box: Rect, owner: u64) bool {
        if (self.backdrop_full) return true;
        if (self.backdrop_damage.intersects(box)) return true;
        for (self.own_damage[0..self.own_len]) |o| {
            if (o.win_id != owner and o.rect.intersects(box)) return true;
        }
        return false;
    }

    pub fn isPartialDamage(self: *const Scene) bool {
        return !self.full_damage and self.damage.w > 0 and self.damage.h > 0;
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
        // A layout still waiting keeps waiting for its windows that are still
        // placed: a restage for a title, a focus change or an overlay must not
        // flip it early and show windows that have not drawn their size.
        var merged: [limits.barrier_slots_max]BarrierEntry = undefined;
        var m: usize = 0;
        if (self.has_pending) {
            for (self.barrier[0..self.barrier_len]) |e| {
                if (e.acked or !placedIn(wins[0..n], e.win_id)) continue;
                merged[m] = e;
                m += 1;
            }
        }
        const carried = m;
        for (barriers) |e| {
            var replaced = false;
            for (merged[0..m]) |*old| {
                if (old.win_id == e.win_id) {
                    old.* = e;
                    replaced = true;
                }
            }
            if (!replaced and m < limits.barrier_slots_max) {
                merged[m] = e;
                m += 1;
            }
        }
        if (m == 0) {
            self.activate(wins[0..n]);
            self.has_pending = false;
            self.barrier_len = 0;
            return;
        }
        @memcpy(self.pending_wins[0..n], wins[0..n]);
        self.pending_len = n;
        @memcpy(self.barrier[0..m], merged[0..m]);
        self.barrier_len = m;
        // New waits get the full timeout; carried ones keep their deadline.
        if (!self.has_pending or m > carried) self.barrier_deadline_ms = now_ms + self.barrier_timeout_ms;
        self.has_pending = true;
    }

    /// Drop a waiting layout's waits: the next stageLayout shows at once.
    pub fn cancelPending(self: *Scene) void {
        if (!self.has_pending) return;
        self.has_pending = false;
        self.barrier_len = 0;
    }

    fn placedIn(wins: []const PlacedWindow, win_id: u64) bool {
        for (wins) |w| {
            if (w.win_id == win_id) return true;
        }
        return false;
    }

    /// True when WIN_ID shows now or will once the waiting layout flips.
    pub fn isPlaced(self: *const Scene, win_id: u64) bool {
        if (placedIn(self.active_wins[0..self.active_len], win_id)) return true;
        return self.has_pending and placedIn(self.pending_wins[0..self.pending_len], win_id);
    }

    /// True when WIN_ID is in the target layout (pending if waiting, else active).
    pub fn willBePlaced(self: *const Scene, win_id: u64) bool {
        if (self.has_pending) return placedIn(self.pending_wins[0..self.pending_len], win_id);
        return placedIn(self.active_wins[0..self.active_len], win_id);
    }

    /// Milliseconds until the waiting layout must flip, or null.
    pub fn msUntilDeadline(self: *const Scene, now_ms: i64) ?i64 {
        if (!self.has_pending) return null;
        return @max(0, self.barrier_deadline_ms - now_ms);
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

    /// Flush pending atomic layout if its deadline expired.
    pub fn checkBarrierTimeout(self: *Scene, now_ms: i64) bool {
        if (!self.has_pending) return false;
        if (now_ms >= self.barrier_deadline_ms) {
            self.commitPending(true);
            return true;
        }
        return false;
    }

    /// Show WINS now. A window that was already drawn elsewhere glides from
    /// where it was drawn (mid-way through an earlier glide too) to its new
    /// slot; a window that just appeared shows in its slot at once.
    fn activate(self: *Scene, wins: []const PlacedWindow) void {
        var next: [limits.layout_rects_max]PlacedWindow = undefined;
        var any = false;
        for (wins, 0..) |w, i| {
            var nw = w;
            const to = w.slot();
            nw.draw = to;
            nw.from = to;
            if (self.motion_ms > 0 and !w.fullscreen) {
                for (self.active_wins[0..self.active_len]) |old| {
                    if (old.win_id != w.win_id or old.fullscreen) continue;
                    if (!sameRect(old.draw, to) and old.draw.w > 0 and old.draw.h > 0) {
                        nw.from = old.draw;
                        nw.draw = old.draw;
                        any = true;
                    }
                    break;
                }
            }
            next[i] = nw;
        }
        @memcpy(self.active_wins[0..wins.len], next[0..wins.len]);
        self.active_len = wins.len;
        self.moving = any;
        self.motion_start_ms = 0;
        self.markFullDamage();
    }

    /// Advance the tab pills' spring to NOW_MS, damaging only what they
    /// cover (SCALE: physical px per logical). True while they move, so the
    /// output asks for another frame; idle, it costs nothing.
    pub fn tickUi(self: *Scene, now_ms: i64, scale: f32) bool {
        if (!self.ui_motion.active()) return false;
        if (self.ui_motion.apply(&self.ui_tree, @max(now_ms, 1))) |b| {
            const x0: i32 = @intFromFloat(@floor(b.x * scale) - 2);
            const y0: i32 = @intFromFloat(@floor(b.y * scale) - 2);
            const x1: i32 = @intFromFloat(@ceil((b.x + b.w) * scale) + 2);
            const y1: i32 = @intFromFloat(@ceil((b.y + b.h) * scale) + 2);
            self.addDamage(.{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 });
        }
        return self.ui_motion.active();
    }

    /// Advance a running glide to NOW_MS. True while it still runs, so the
    /// output asks for another frame; each of its frames repaints all.
    pub fn tickMotion(self: *Scene, now_ms: i64) bool {
        if (!self.moving) return false;
        if (self.motion_start_ms == 0) self.motion_start_ms = @max(now_ms, 1);
        const dur: f32 = @floatFromInt(@max(self.motion_ms, 1));
        const t = std.math.clamp(@as(f32, @floatFromInt(now_ms - self.motion_start_ms)) / dur, 0.0, 1.0);
        const k = easeOut(t);
        for (self.active_wins[0..self.active_len]) |*w| w.draw = lerpRect(w.from, w.slot(), k);
        if (t >= 1.0) self.moving = false;
        self.markFullDamage();
        return self.moving;
    }

    fn commitPending(self: *Scene, timed_out: bool) void {
        self.activate(self.pending_wins[0..self.pending_len]);
        self.has_pending = false;
        self.barrier_len = 0;
        self.perf.barriers_committed += 1;
        if (timed_out) self.perf.barriers_timed_out += 1;
    }

    /// Direct scanout gate: true when a single opaque fullscreen window covers the
    /// entire physical output with no UI quads or text runs on top.
    pub fn directScanoutCandidate(self: *const Scene, logical_w: i32, logical_h: i32) ?u64 {
        if (self.ui_tree.quads_len > 0 or self.ui_tree.runs_len > 0) return null;
        if (self.active_len == 0 or self.moving) return null;
        const top = self.active_wins[self.active_len - 1];
        // Glass is composed: a glass window never scans out (it never is
        // fullscreen, segel.state; this guards the smart-gaps case).
        if (self.glassy(top)) return null;
        if (!top.opaque_surface or top.opacity < 0.999) return null;
        if (!top.fullscreen and top.radius > 0.5) return null;
        const screen = Rect{ .x = 0, .y = 0, .w = logical_w, .h = logical_h };
        const win_rect = Rect{ .x = top.x, .y = top.y, .w = top.w, .h = top.h };
        if (win_rect.covers(screen)) return top.win_id;
        return null;
    }

    /// Front-to-back occlusion test: returns true if background/wallpaper can be skipped.
    pub fn isBackgroundOccluded(self: *const Scene, logical_w: i32, logical_h: i32) bool {
        return self.backgroundOccluder(logical_w, logical_h) != null;
    }

    /// The window that hides the whole background, if one does. The renderer
    /// still draws the background when that window's buffer has alpha (a
    /// translucent Ghostty), or old frames would show through it.
    pub fn backgroundOccluder(self: *const Scene, logical_w: i32, logical_h: i32) ?u64 {
        const screen = Rect{ .x = 0, .y = 0, .w = logical_w, .h = logical_h };
        for (self.active_wins[0..self.active_len]) |w| {
            if (w.opaque_surface and !self.glassy(w) and w.opacity >= 0.999 and w.radius <= 0.5) {
                if ((Rect{ .x = w.x, .y = w.y, .w = w.w, .h = w.h }).covers(screen)) return w.win_id;
            }
        }
        return null;
    }

    /// True when W gets glass this frame: a :glass rule, glass on, and not
    /// fullscreen (a fullscreen window keeps direct scanout).
    pub fn glassy(self: *const Scene, w: PlacedWindow) bool {
        return w.glass and self.glass_enabled and !w.fullscreen;
    }

    /// Where WIN_ID shows now, or null when it does not.
    pub fn placed(self: *const Scene, win_id: u64) ?PlacedWindow {
        for (self.active_wins[0..self.active_len]) |w| {
            if (w.win_id == win_id) return w;
        }
        return null;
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
