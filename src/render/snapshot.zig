//! Compositor-side GPU Snapshot Latching for zero-flicker transitions.
//!
//! Holds a fixed pool of offscreen GLES2 RGBA8 FBO textures (zero heap
//! allocation on the 60 Hz frame path) to retain immutable copies of:
//!   1. Dying windows (`close_ghost`): prevents naked wallpaper holes during
//!      unmap/destroy and smoothly scales/fades out underneath expanding neighbors.
//!   2. Resizing windows (`resize_morph`): enables 1:1 dual-texture crossfade
//!      morphing during resize glides — zero text stretching, zero lag_backdrop
//!      gaps, and zero mid-glide pops even when a slow client misses the barrier.
//!   3. Disjoint workspace / tab switches (`ws_snap`): freezes the outgoing
//!      framebuffer so cold workspace returns crossfade cleanly with zero flash.
const std = @import("std");
const c = @import("../c.zig").c;
const scene_mod = @import("scene.zig");

pub const max_snaps: usize = 16;

pub const Kind = enum(u8) {
    none,
    resize_morph,
    close_ghost,
    fade_ghost,
};

pub const WindowSnap = struct {
    active: bool = false,
    kind: Kind = .none,
    win_id: u64 = 0,
    tex: c.GLuint = 0,
    fb: c.GLuint = 0,
    tex_w: i32 = 0,
    tex_h: i32 = 0,
    cap_w: i32 = 0,
    cap_h: i32 = 0,
    has_alpha: bool = false,
    /// Logical rect of the window when captured (for close_ghost scale/fade).
    rect: scene_mod.FRect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    radius: f32 = 11.0,
    opacity: f32 = 1.0,
    glass: bool = false,
    glass_over: scene_mod.GlassOverride = .{},
    start_ms: i64 = 0,
    dur_ms: u32 = 0,
    /// Progress in [0, 1].
    t: f32 = 0.0,
    /// True once the resize_morph window has committed its new-sized buffer
    /// (prevents crossfading into a stale pre-resize buffer on barrier timeout).
    new_ready: bool = false,
    /// True when the close_ghost should persist until a pending layout barrier
    /// resolves even if dur_ms == 0 (reduced motion).
    hold_until_flip: bool = false,
};

pub const WsSnap = struct {
    active: bool = false,
    /// Set by commitLayout when a disjoint layout swap is staged; captured
    /// from the outgoing framebuffer right before the new layout draws.
    pending_capture: bool = false,
    tex: c.GLuint = 0,
    fb: c.GLuint = 0,
    tex_w: i32 = 0,
    tex_h: i32 = 0,
    cap_w: i32 = 0,
    cap_h: i32 = 0,
    start_ms: i64 = 0,
    dur_ms: u32 = 0,
    t: f32 = 0.0,
};

pub const SnapshotPool = struct {
    slots: [max_snaps]WindowSnap = @splat(.{}),
    ws: WsSnap = .{},

    pub fn deinit(self: *SnapshotPool) void {
        for (&self.slots) |*s| {
            if (s.fb != 0) c.glDeleteFramebuffers(1, &s.fb);
            if (s.tex != 0) c.glDeleteTextures(1, &s.tex);
            s.* = .{};
        }
        if (self.ws.fb != 0) c.glDeleteFramebuffers(1, &self.ws.fb);
        if (self.ws.tex != 0) c.glDeleteTextures(1, &self.ws.tex);
        self.ws = .{};
    }

    pub fn hasActive(self: *const SnapshotPool) bool {
        if (self.ws.active) return true;
        for (self.slots) |s| {
            if (s.active) return true;
        }
        return false;
    }

    pub fn findResizeMorph(self: *SnapshotPool, win_id: u64) ?*WindowSnap {
        for (&self.slots) |*s| {
            if (s.active and s.kind == .resize_morph and s.win_id == win_id) return s;
        }
        return null;
    }

    pub fn cancelWindow(self: *SnapshotPool, win_id: u64) void {
        for (&self.slots) |*s| {
            if (s.active and s.win_id == win_id) {
                s.active = false;
                s.kind = .none;
            }
        }
    }

    /// Release any close_ghosts / fade_ghosts that were holding the slot during
    /// a pending barrier (e.g. under :reduce / motion_ms == 0).
    pub fn onBarrierFlipped(self: *SnapshotPool) void {
        for (&self.slots) |*s| {
            if (s.active and (s.kind == .close_ghost or s.kind == .fade_ghost) and s.hold_until_flip) {
                s.hold_until_flip = false;
                if (s.dur_ms == 0) {
                    s.active = false;
                    s.kind = .none;
                } else {
                    s.start_ms = 0;
                }
            }
        }
    }

    /// Pick an existing slot for (win_id, kind), else an inactive slot, else
    /// the oldest active slot.
    pub fn allocSlot(self: *SnapshotPool, win_id: u64, kind: Kind) *WindowSnap {
        std.debug.assert(kind != .none);
        for (&self.slots) |*s| {
            if (s.active and s.win_id == win_id and s.kind == kind) return s;
        }
        for (&self.slots) |*s| {
            if (!s.active) return s;
        }
        // Evict furthest-along slot.
        var best: *WindowSnap = &self.slots[0];
        for (&self.slots) |*s| {
            if (s.t > best.t) best = s;
        }
        return best;
    }

    /// Ensure FBO + RGBA8 texture backing SLOT can hold W x H physical pixels.
    pub fn ensureTarget(tex: *c.GLuint, fb: *c.GLuint, cur_w: *i32, cur_h: *i32, w: i32, h: i32) bool {
        if (w <= 0 or h <= 0) return false;
        if (tex.* != 0 and fb.* != 0 and cur_w.* == w and cur_h.* == h) return true;
        if (tex.* == 0) c.glGenTextures(1, tex);
        if (fb.* == 0) c.glGenFramebuffers(1, fb);
        c.glBindTexture(c.GL_TEXTURE_2D, tex.*);
        c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA, w, h, 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, null);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, fb.*);
        c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, tex.*, 0);
        const st = c.glCheckFramebufferStatus(c.GL_FRAMEBUFFER);
        if (st != c.GL_FRAMEBUFFER_COMPLETE) return false;
        cur_w.* = w;
        cur_h.* = h;
        return true;
    }

    /// Capture the current swapchain FBO (SRC_FBO, PHYS_W x PHYS_H) into ws_snap
    /// via glCopyTexSubImage2D (single fast TBDR copy on M1 AGX).
    pub fn captureWsFromFbo(self: *SnapshotPool, src_fbo: c.GLuint, phys_w: i32, phys_h: i32, dur_ms: u32) bool {
        if (phys_w <= 0 or phys_h <= 0 or dur_ms == 0) return false;
        if (!ensureTarget(&self.ws.tex, &self.ws.fb, &self.ws.tex_w, &self.ws.tex_h, phys_w, phys_h)) return false;
        std.debug.assert(self.ws.tex != 0 and self.ws.fb != 0);
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, src_fbo);
        c.glBindTexture(c.GL_TEXTURE_2D, self.ws.tex);
        c.glCopyTexSubImage2D(c.GL_TEXTURE_2D, 0, 0, 0, 0, 0, phys_w, phys_h);
        self.ws.cap_w = phys_w;
        self.ws.cap_h = phys_h;
        self.ws.start_ms = 0;
        self.ws.dur_ms = dur_ms;
        self.ws.t = 0.0;
        self.ws.active = true;
        self.ws.pending_capture = false;
        return true;
    }

    /// Advance all active snapshot animations to NOW_MS. Returns true while any
    /// transition still needs another frame.
    pub fn tick(self: *SnapshotPool, now_ms: i64, barrier_pending: bool) bool {
        var any = false;
        const t_now = @max(now_ms, 1);
        for (&self.slots) |*s| {
            if (!s.active) continue;
            if ((s.kind == .close_ghost or s.kind == .fade_ghost) and s.hold_until_flip and barrier_pending) {
                // Keep frozen at full opacity until the barrier resolves.
                s.t = 0.0;
                any = true;
                continue;
            }
            if (s.kind == .resize_morph and !s.new_ready) {
                // Slow client still hasn't committed its new-sized buffer:
                // keep the latched clean snapshot visible at t = 0 so no
                // lag_backdrop gap ever flashes.
                s.t = 0.0;
                any = true;
                continue;
            }
            if (s.dur_ms == 0) {
                s.active = false;
                s.kind = .none;
                continue;
            }
            if (s.start_ms == 0) s.start_ms = t_now;
            const dur: f32 = @floatFromInt(s.dur_ms);
            s.t = std.math.clamp(@as(f32, @floatFromInt(t_now - s.start_ms)) / dur, 0.0, 1.0);
            std.debug.assert(s.t >= 0.0 and s.t <= 1.0);
            if (s.t >= 1.0) {
                s.active = false;
                s.kind = .none;
            } else {
                any = true;
            }
        }
        if (self.ws.active) {
            if (self.ws.dur_ms == 0) {
                self.ws.active = false;
            } else {
                if (self.ws.start_ms == 0) self.ws.start_ms = t_now;
                const dur: f32 = @floatFromInt(self.ws.dur_ms);
                self.ws.t = std.math.clamp(@as(f32, @floatFromInt(t_now - self.ws.start_ms)) / dur, 0.0, 1.0);
                std.debug.assert(self.ws.t >= 0.0 and self.ws.t <= 1.0);
                if (self.ws.t >= 1.0) {
                    self.ws.active = false;
                } else {
                    any = true;
                }
            }
        }
        return any;
    }
};
