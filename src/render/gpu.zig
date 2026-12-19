//! Custom Apple M1 AGX TBDR OpenGL ES renderer over wlroots 0.20's GLES2/EGL
//! context, with a clean Pixman fallback for headless software CI.
//!
//! Pipeline per frame (when direct scanout is not active):
//!   1. Bind wlroots swapchain buffer FBO via wlr_gles2_renderer_get_buffer_fbo.
//!   2. Work out what to repaint: the scene's damage, the cursor, live glass
//!      blurs to rebuild, and what this buffer missed since it was last shown
//!      (wlr_damage_ring). Everything below draws inside that one scissor, so
//!      typing a character repaints a few lines, not the screen.
//!   3. Skip background/wallpaper if front-to-back opaque windows cover the screen.
//!   4. Render visible client surfaces with single-pass SDF rounded corners + 1px AA,
//!      Liquid Glass under the :glass ones (render/glass.zig).
//!   5. Popups and layer surfaces, then UI quads (tabs, cards, toasts, OSD,
//!      launcher, hints): :blur cards on glass, SDF drop shadows and borders.
//!   6. Sync dirty FreeType glyph atlas rows and render all UI text runs.
const std = @import("std");
const sys = @import("sys");
const trace = @import("trace");
const c = @import("../c.zig").c;
const limits = @import("../limits.zig");
const shaders = @import("shaders.zig");
const font = @import("font.zig");
const image = @import("image.zig");
const ui = @import("ui.zig");
const scene_mod = @import("scene.zig");
const glass_mod = @import("glass.zig");
const clip_mod = @import("clip.zig");
const plane = @import("plane.zig");
const snapshot_mod = @import("snapshot.zig");
const termgrid_mod = @import("termgrid.zig");
const sgtg2 = @import("sgtg2");
const sgtg2_core = @import("sgtg2_core.zig");
const sgtg2_pool = @import("sgtg2_pool.zig");
const audit_mod = @import("audit.zig");
const Box = clip_mod.Box;
const Clip = clip_mod.Clip;

/// Catppuccin Mocha crust #11111b, behind the wallpaper.
const clear_rgb = [3]f32{ 0.067, 0.067, 0.106 };

/// Glass element keys for segel's cards: stable by anim_id (never shifted
/// when UiMotion prepends exit ghosts) or unshifted quad index.
const card_key: u64 = 1 << 63;

fn uiCardKey(scene: *const scene_mod.Scene, q: ui.Quad, i: usize) u64 {
    if (q.anim_id != 0) return card_key | (1 << 62) | @as(u64, q.anim_id);
    const stable: u64 = if (i >= scene.ui_motion.shift) @intCast(i - scene.ui_motion.shift) else @intCast(i);
    return card_key | stable;
}

fn toRect(b: Box) scene_mod.Rect {
    return .{ .x = b.x, .y = b.y, .w = b.w, .h = b.h };
}

/// What one composed frame draws with.
const Frame = struct {
    output: *c.wlr_output,
    scene: *scene_mod.Scene,
    lookup: WindowTexLookup,
    target_fbo: c.GLuint,
    phys_w: i32,
    phys_h: i32,
    logical_w: i32,
    logical_h: i32,
    scale: f32,
    /// The video subsurface on the overlay plane: not composed (render/plane.zig).
    skip: ?*c.wlr_surface = null,
};

/// Something drawn on glass this frame (a window, popup, layer or card).
const GlassEl = struct {
    key: u64,
    /// Where the glass goes, physical px.
    rect: Box,
    radius: f32,
    prm: scene_mod.GlassParams,
    opacity: f32,
    /// Blurs the framebuffer under BOX (it may sit over other windows), or
    /// reads the wallpaper blur (tiled windows, cards over the wallpaper).
    live: bool,
    card: bool = false,
    box: Box = .{},
    rebuild: bool = false,
};

/// The frame's glass elements in draw order.
const GlassPlan = struct {
    els: [limits.layout_rects_max + limits.popups_max + limits.layers_max * 4 + 16]GlassEl = undefined,
    len: usize = 0,
    lives: usize = 0,
    needs_bg: bool = false,

    fn find(self: *GlassPlan, key: u64) ?*GlassEl {
        for (self.els[0..self.len]) |*e| {
            if (e.key == key) return e;
        }
        return null;
    }

    fn coversAny(self: *const GlassPlan, r: Box) bool {
        for (self.els[0..self.len]) |e| {
            if (!e.rect.intersect(r).empty()) return true;
        }
        return false;
    }

    /// Add EL, deciding whether its live blur must be rebuilt: when it has
    /// none for its box yet or something under the box changed. A rebuild
    /// repaints the whole box (the blur reads it) and counts as backdrop
    /// damage for whatever is drawn over EL.
    fn add(self: *GlassPlan, r: *GpuRenderer, scene: *scene_mod.Scene, el_in: GlassEl, out_box: Box, scale: f32) void {
        if (self.len == self.els.len) return;
        var el = el_in;
        if (el.rect.intersect(out_box).empty()) return;
        if (el.live) {
            const reach = glass_mod.Glass.reach(el.prm, scale);
            const rx: f32 = @floatFromInt(el.rect.x);
            const ry: f32 = @floatFromInt(el.rect.y);
            const rw: f32 = @floatFromInt(el.rect.w);
            const rh: f32 = @floatFromInt(el.rect.h);
            el.box = Box.around(rx - reach, ry - reach, rw + 2 * reach, rh + 2 * reach).intersect(out_box);
            if (el.box.w < 16 or el.box.h < 16) return;
            el.rebuild = r.glass.liveFor(el.key, el.box) == null or scene.backdropChanged(toRect(el.box), el.key);
            if (el.rebuild) {
                scene.addTopDamage(toRect(el.box));
                scene.addDamage(toRect(el.rect));
            }
            self.lives += 1;
        } else {
            self.needs_bg = true;
        }
        self.els[self.len] = el;
        self.len += 1;
    }

    /// More live elements than cached blurs: rebuild them all, or one could
    /// lose its blur to another's between planning and drawing.
    fn spill(self: *GlassPlan, scene: *scene_mod.Scene) void {
        if (self.lives <= limits.glass_live_max) return;
        for (self.els[0..self.len]) |*e| {
            if (!e.live or e.rebuild) continue;
            e.rebuild = true;
            scene.addTopDamage(toRect(e.box));
            scene.addDamage(toRect(e.rect));
        }
    }
};

/// The software cursor as last drawn, to damage its old place when it moves.
const CursorMark = struct { box: Box = .{}, tex: usize = 0 };
const cursor_slots = 4;

/// GL_EXT_disjoint_timer_query around each composed frame: the GPU time
/// perf reports (:gpu-p50-us, :gpu-p99-us), read a frame or two later so the
/// CPU never waits for the GPU.
const GpuTimer = struct {
    tried: bool = false,
    ok: bool = false,
    gen: c.PFNGLGENQUERIESEXTPROC = null,
    begin_q: c.PFNGLBEGINQUERYEXTPROC = null,
    end_q: c.PFNGLENDQUERYEXTPROC = null,
    get_ui: c.PFNGLGETQUERYOBJECTUIVEXTPROC = null,
    get_u64: c.PFNGLGETQUERYOBJECTUI64VEXTPROC = null,
    q: [4]c.GLuint = @splat(0),
    pending: [4]bool = @splat(false),
    idx: usize = 0,
    running: bool = false,

    fn init(self: *GpuTimer) void {
        if (self.tried) return;
        self.tried = true;
        const ext = c.glGetString(c.GL_EXTENSIONS) orelse return;
        if (std.mem.indexOf(u8, std.mem.span(ext), "GL_EXT_disjoint_timer_query") == null) return;
        self.gen = @ptrCast(c.eglGetProcAddress("glGenQueriesEXT"));
        self.begin_q = @ptrCast(c.eglGetProcAddress("glBeginQueryEXT"));
        self.end_q = @ptrCast(c.eglGetProcAddress("glEndQueryEXT"));
        self.get_ui = @ptrCast(c.eglGetProcAddress("glGetQueryObjectuivEXT"));
        self.get_u64 = @ptrCast(c.eglGetProcAddress("glGetQueryObjectui64vEXT"));
        const gen = self.gen orelse return;
        if (self.begin_q == null or self.end_q == null or self.get_ui == null or self.get_u64 == null) return;
        gen(4, &self.q);
        self.ok = true;
    }

    /// Record the finished queries' times.
    fn poll(self: *GpuTimer, perf: *scene_mod.PerfStats) void {
        self.init();
        if (!self.ok) return;
        var disjoint: c.GLint = 0;
        c.glGetIntegerv(c.GL_GPU_DISJOINT_EXT, &disjoint);
        for (0..self.q.len) |i| {
            if (!self.pending[i]) continue;
            var avail: c.GLuint = 0;
            self.get_ui.?(self.q[i], c.GL_QUERY_RESULT_AVAILABLE_EXT, &avail);
            if (avail == 0) continue;
            var ns: c.GLuint64 = 0;
            self.get_u64.?(self.q[i], c.GL_QUERY_RESULT_EXT, &ns);
            self.pending[i] = false;
            if (disjoint == 0) perf.recordGpu(@intCast(@min(ns / 1000, std.math.maxInt(u32))));
        }
    }

    fn begin(self: *GpuTimer) void {
        if (!self.ok or self.pending[self.idx]) return;
        self.begin_q.?(c.GL_TIME_ELAPSED_EXT, self.q[self.idx]);
        self.running = true;
    }

    fn end(self: *GpuTimer) void {
        if (!self.running) return;
        self.end_q.?(c.GL_TIME_ELAPSED_EXT);
        self.pending[self.idx] = true;
        self.idx = (self.idx + 1) % self.q.len;
        self.running = false;
    }
};

/// The explicit-sync acquire point of SURF's current buffer (linux-drm-syncobj-v1),
/// or null for a surface that synchronises implicitly.
const Acquire = struct { timeline: *c.wlr_drm_syncobj_timeline, point: u64 };

fn acquireOf(surf: *c.wlr_surface) ?Acquire {
    const st = c.wlr_linux_drm_syncobj_v1_get_surface_state(surf) orelse return null;
    const tl = st.*.acquire_timeline orelse return null;
    return .{ .timeline = tl, .point = st.*.acquire_point };
}

/// The video's acquire point the plane waits for: a frame is scheduled when
/// it signals, rather than every refresh until then.
const AcquireWait = struct {
    waiter: c.wlr_drm_syncobj_timeline_waiter = undefined,
    armed: bool = false,
    output: ?*c.wlr_output = null,

    fn arm(self: *AcquireWait, a: Acquire, output: *c.wlr_output) void {
        if (self.armed) return;
        if (c.wlr_drm_syncobj_timeline_waiter_init(&self.waiter, a.timeline, a.point, 0, output.event_loop, ready)) {
            self.armed = true;
            self.output = output;
        } else c.wlr_output_schedule_frame(output);
    }

    fn ready(w: [*c]c.wlr_drm_syncobj_timeline_waiter) callconv(.c) void {
        const self: *AcquireWait = @fieldParentPtr("waiter", @as(*c.wlr_drm_syncobj_timeline_waiter, @ptrCast(w)));
        c.wlr_drm_syncobj_timeline_waiter_finish(&self.waiter);
        self.armed = false;
        if (self.output) |o| c.wlr_output_schedule_frame(o);
        self.output = null;
    }

    /// OUTPUT is going away: no frame for it.
    fn outputGone(self: *AcquireWait, output: *c.wlr_output) void {
        if (!self.armed or self.output != output) return;
        c.wlr_drm_syncobj_timeline_waiter_finish(&self.waiter);
        self.armed = false;
        self.output = null;
    }
};

/// Makes the GL stream wait for a client's acquire point before it samples
/// the client's buffer, as wlroots' render pass does for wait_timeline.
/// segel advertises linux-drm-syncobj-v1, so a Vulkan client (Mesa's WSI:
/// oilfm, Zed) attaches no implicit fence and commits while its GPU may still
/// be drawing; sampling then showed half-drawn AGX tiles as magenta blocks
/// and streaks (T420). The wait is on the GPU, so segel's loop never blocks.
const FenceWait = struct {
    tried: bool = false,
    create: c.PFNEGLCREATESYNCKHRPROC = null,
    wait: c.PFNEGLWAITSYNCKHRPROC = null,
    destroy: c.PFNEGLDESTROYSYNCKHRPROC = null,
    disp: c.EGLDisplay = null,
    /// GPU waits issued since the last take(), for (segel.main/perf).
    waits: u64 = 0,

    fn init(self: *FenceWait, disp: c.EGLDisplay) void {
        self.disp = disp;
        if (self.tried) return;
        self.tried = true;
        self.create = @ptrCast(c.eglGetProcAddress("eglCreateSyncKHR"));
        self.wait = @ptrCast(c.eglGetProcAddress("eglWaitSyncKHR"));
        self.destroy = @ptrCast(c.eglGetProcAddress("eglDestroySyncKHR"));
    }

    /// Before sampling SURF: if its acquire point has not signalled yet, the
    /// GL commands after this wait for it. Without EGL_ANDROID_native_fence_sync
    /// it draws as before, unsynchronised.
    fn before(self: *FenceWait, surf: *c.wlr_surface) void {
        const acq = acquireOf(surf) orelse return;
        var signalled = false;
        if (c.wlr_drm_syncobj_timeline_check(acq.timeline, acq.point, 0, &signalled) and signalled) return;
        const create = self.create orelse return;
        const wait = self.wait orelse return;
        const destroy = self.destroy orelse return;
        const fd = c.wlr_drm_syncobj_timeline_export_sync_file(acq.timeline, acq.point);
        if (fd < 0) return;
        const attribs = [_]c.EGLint{ c.EGL_SYNC_NATIVE_FENCE_FD_ANDROID, fd, c.EGL_NONE };
        const sync = create(self.disp, c.EGL_SYNC_NATIVE_FENCE_ANDROID, &attribs);
        // EGL owns the fd only once the sync exists.
        if (sync == c.EGL_NO_SYNC_KHR) {
            _ = c.close(fd);
            return;
        }
        if (wait(self.disp, sync, 0) == c.EGL_TRUE) self.waits += 1;
        _ = destroy(self.disp, sync);
    }

    fn take(self: *FenceWait) u64 {
        defer self.waits = 0;
        return self.waits;
    }
};

fn writePpm(path: []const u8, rgba: []const u8, w: i32, h: i32) void {
    const uw: usize = @intCast(w);
    const uh: usize = @intCast(h);
    const file = std.Io.Dir.cwd().createFile(sys.io(), path, .{}) catch return;
    defer file.close(sys.io());
    var hdr_buf: [64]u8 = undefined;
    const hdr = std.fmt.bufPrint(&hdr_buf, "P6\n{d} {d}\n255\n", .{ uw, uh }) catch return;
    file.writeStreamingAll(sys.io(), hdr) catch return;
    var row: [8192 * 3]u8 = undefined;
    if (uw > 8192) return;
    for (0..uh) |y| {
        for (0..uw) |x| {
            row[x * 3 + 0] = rgba[(y * uw + x) * 4 + 0];
            row[x * 3 + 1] = rgba[(y * uw + x) * 4 + 1];
            row[x * 3 + 2] = rgba[(y * uw + x) * 4 + 2];
        }
        file.writeStreamingAll(sys.io(), row[0 .. uw * 3]) catch return;
    }
}

/// Where window PW is drawn this frame, physical px: its slot, or where a
/// resize glide has it now (Scene.tickMotion). Only drawing reads this.
fn drawnBox(pw: scene_mod.PlacedWindow, scale: f32) Box {
    const d = if (pw.draw.w > 0 and pw.draw.h > 0) pw.draw else pw.slot();
    // Each field rounded alone, as the slot always was: a window shown 1:1
    // must keep the exact width its client drew (gate 8's 1-px stripes).
    return .{ .x = scene_mod.toPhysical(d.x, scale), .y = scene_mod.toPhysical(d.y, scale), .w = scene_mod.toPhysical(d.w, scale), .h = scene_mod.toPhysical(d.h, scale) };
}

/// Behind a window that has not drawn its new size yet (Catppuccin Mocha base).
const lag_backdrop = ui.Color{ .r = 0.118, .g = 0.118, .b = 0.18, .a = 1.0 };

fn surfacePlacement(surf: *c.wlr_surface, pw: scene_mod.PlacedWindow, px: f32, py: f32, pwidth: f32, pheight: f32, scale: f32) scene_mod.Placement {
    var gx: i32 = 0;
    var gy: i32 = 0;
    var gw: i32 = 0;
    var gh: i32 = 0;
    if (c.wlr_xdg_surface_try_from_wlr_surface(surf)) |xs| {
        gx = xs.*.geometry.x;
        gy = xs.*.geometry.y;
        gw = xs.*.geometry.width;
        gh = xs.*.geometry.height;
    }
    return scene_mod.placeBuffer(surf.*.current.width, surf.*.current.height, gx, gy, gw, gh, pw.w, pw.h, px, py, pwidth, pheight, scale);
}

/// A mapped popup surface (a right-click menu, a dropdown) or layer surface
/// to draw over the windows, at physical RECT, with glass under GLASS (its
/// xdg geometry: a menu's own shadow stays outside) when it gets glass.
const PopupDraw = struct { surf: *c.wlr_surface, rect: scene_mod.FRect, opacity: f32, glass: ?Box = null };

/// Every placed window's mapped popups, in draw order: drawn after all the
/// windows, so a menu that hangs over a neighbour shows on top of it.
const PopupList = struct {
    items: [limits.popups_max + limits.layers_max * 4]PopupDraw = undefined,
    len: usize = 0,
    /// The window being walked: its buffer origin (physical), scale, opacity.
    out_w: i32 = 0,
    out_h: i32 = 0,
    glass_layers: bool = false,
    ox: f32 = 0,
    oy: f32 = 0,
    scale: f32 = 1,
    opacity: f32 = 1,
    /// The window being walked has glass, so its menus do.
    glass: bool = false,
    /// The layer surface being walked gets glass under this surface.
    glass_surf: ?*c.wlr_surface = null,

    fn add(surf: [*c]c.wlr_surface, sx: c_int, sy: c_int, data: ?*anyopaque) callconv(.c) void {
        const self: *PopupList = @ptrCast(@alignCast(data orelse return));
        const s: *c.wlr_surface = surf orelse return;
        if (self.len >= self.items.len) return;
        const rect = scene_mod.popupRect(self.ox, self.oy, sx, sy, s.current.width, s.current.height, self.scale);
        var glass: ?Box = null;
        if (self.glass_surf == s) {
            glass = Box.around(rect.x, rect.y, rect.w, rect.h);
        } else if (self.glass) {
            if (c.wlr_xdg_popup_try_from_wlr_surface(s)) |pop| {
                const g = pop.*.base.*.geometry;
                const geo = scene_mod.popupRect(rect.x, rect.y, g.x, g.y, g.width, g.height, self.scale);
                if (geo.w > 0 and geo.h > 0) glass = Box.around(geo.x, geo.y, geo.w, geo.h);
            }
        }
        self.items[self.len] = .{ .surf = s, .rect = rect, .opacity = self.opacity, .glass = glass };
        self.len += 1;
    }

    fn collect(self: *PopupList, scene: *scene_mod.Scene, scale: f32, lookup: WindowTexLookup, phys_w: i32, phys_h: i32) void {
        self.len = 0;
        self.out_w = phys_w;
        self.out_h = phys_h;
        self.glass_layers = scene.glass_layers and scene.glass_enabled;
        for (scene.active_wins[0..scene.active_len]) |pw| {
            const surf = lookup.get_surface(lookup.ctx, pw.win_id) orelse continue;
            const xs = c.wlr_xdg_surface_try_from_wlr_surface(surf) orelse continue;
            if (c.wl_list_empty(&xs.*.popups) != 0) continue;
            const db = drawnBox(pw, scale);
            const px: f32 = @floatFromInt(db.x);
            const py: f32 = @floatFromInt(db.y);
            const pwidth: f32 = @floatFromInt(db.w);
            const pheight: f32 = @floatFromInt(db.h);
            const pl = surfacePlacement(surf, pw, px, py, pwidth, pheight, scale);
            self.ox = pl.x;
            self.oy = pl.y;
            self.scale = scale;
            self.opacity = pw.opacity;
            self.glass = scene.glassy(pw);
            c.wlr_xdg_surface_for_each_popup_surface(xs, add, self);
        }
        self.glass = false;
        // Layer surfaces (slurp's picker, T353) over the menus, unfaded.
        self.scale = scale;
        if (lookup.each_layer) |each| each(lookup.ctx, addLayer, self);
        self.glass_surf = null;
    }

    fn addLayer(data: ?*anyopaque, ls: *c.wlr_layer_surface_v1, lx: i32, ly: i32) void {
        const self: *PopupList = @ptrCast(@alignCast(data orelse return));
        self.ox = @floatFromInt(scene_mod.toPhysical(@floatFromInt(lx), self.scale));
        self.oy = @floatFromInt(scene_mod.toPhysical(@floatFromInt(ly), self.scale));
        self.opacity = 1;
        // Glass under a bar or a panel, never under a full-screen overlay
        // (slurp's picker dims the screen on purpose).
        const w = scene_mod.toPhysical(@floatFromInt(ls.*.surface.*.current.width), self.scale);
        const h = scene_mod.toPhysical(@floatFromInt(ls.*.surface.*.current.height), self.scale);
        const covers = w >= self.out_w and h >= self.out_h;
        self.glass_surf = if (self.glass_layers and !covers) ls.*.surface else null;
        c.wlr_layer_surface_v1_for_each_surface(ls, add, self);
    }
};

/// Mark every surface this frame draws (the placed windows with their
/// subsurfaces, their popups and the layer surfaces) as textured on OUTPUT,
/// before the commit that shows it, so wlroots answers its wp_presentation
/// feedback with presented rather than discarded. Chrome starts the timer that
/// hides its fullscreen 'press Esc' bubble only once the bubble has been
/// presented, so without this the bubble stays up for good (T396).
fn markTextured(output: *c.wlr_output, scene: *scene_mod.Scene, scale: f32, lookup: WindowTexLookup) void {
    for (scene.active_wins[0..scene.active_len]) |pw| {
        const surf = lookup.get_surface(lookup.ctx, pw.win_id) orelse continue;
        c.wlr_surface_for_each_surface(surf, markTexturedOne, output);
    }
    var popups: PopupList = .{};
    popups.collect(scene, scale, lookup, output.width, output.height);
    for (popups.items[0..popups.len]) |pd| c.wlr_presentation_surface_textured_on_output(pd.surf, output);
}

fn markTexturedOne(surf: [*c]c.wlr_surface, _: c_int, _: c_int, data: ?*anyopaque) callconv(.c) void {
    const output: *c.wlr_output = @ptrCast(@alignCast(data orelse return));
    c.wlr_presentation_surface_textured_on_output(surf orelse return, output);
}

/// True when a layer surface is up, which direct scanout of a window would hide.
fn layerUp(lookup: WindowTexLookup) bool {
    const each = lookup.each_layer orelse return false;
    var up = false;
    each(lookup.ctx, markUp, &up);
    return up;
}

fn markUp(data: ?*anyopaque, _: *c.wlr_layer_surface_v1, _: i32, _: i32) void {
    const up: *bool = @ptrCast(@alignCast(data orelse return));
    up.* = true;
}

/// True when the window surface SURF has a popup up, which direct scanout of
/// its own buffer would hide.
fn hasMappedPopup(surf: *c.wlr_surface) bool {
    const xs = c.wlr_xdg_surface_try_from_wlr_surface(surf) orelse return false;
    return c.wl_list_empty(&xs.*.popups) == 0;
}

/// A window's mapped subsurfaces in draw order (wlr_surface_for_each_surface):
/// those below the window's own surface, then those above it, each at its
/// offset (logical) from that surface. Chrome draws its bubbles (the
/// bookmark star's, site info, the profile menu, the omnibox dropdown) in
/// subsurfaces over its window (T363).
const SurfaceTree = struct {
    const Item = struct { surf: *c.wlr_surface, sx: i32, sy: i32 };
    items: [limits.subsurfaces_draw_max]Item = undefined,
    len: usize = 0,
    /// Items before this index are below the window's own surface.
    below: usize = 0,
    root: ?*c.wlr_surface = null,

    fn add(surf: [*c]c.wlr_surface, sx: c_int, sy: c_int, data: ?*anyopaque) callconv(.c) void {
        const self: *SurfaceTree = @ptrCast(@alignCast(data orelse return));
        const s: *c.wlr_surface = surf orelse return;
        if (s == self.root) {
            self.below = self.len;
            return;
        }
        if (self.len >= self.items.len) return;
        self.items[self.len] = .{ .surf = s, .sx = sx, .sy = sy };
        self.len += 1;
    }

    fn of(root: *c.wlr_surface) SurfaceTree {
        var t: SurfaceTree = .{ .root = root };
        c.wlr_surface_for_each_surface(root, add, &t);
        return t;
    }

    fn underneath(self: *const SurfaceTree) []const Item {
        return self.items[0..self.below];
    }

    fn over(self: *const SurfaceTree) []const Item {
        return self.items[self.below..self.len];
    }
};

/// Physical rect of subsurface IT of a window whose buffer origin is OX,OY.
fn subRect(it: SurfaceTree.Item, ox: f32, oy: f32, scale: f32) scene_mod.FRect {
    return scene_mod.popupRect(ox, oy, it.sx, it.sy, it.surf.*.current.width, it.surf.*.current.height, scale);
}

/// The buffer a surface shows, unwrapped from wlroots' client buffer as
/// wlr_scene does, so DRM/KMS imports the underlying dma-buf directly.
fn sourceBuffer(cb: *c.wlr_client_buffer) *c.wlr_buffer {
    return if (cb.*.source != null and cb.*.source.*.n_locks > 0) cb.*.source.? else &cb.*.base;
}

/// How a composed frame went: committed, failed, the overlay plane's
/// configuration refused by the test-only commit (nothing committed), or
/// committed without the layer on a plane (dropped: that frame lacks it).
const GlesResult = enum { ok, failed, rejected, dropped };

/// wlroots 0.20's DRM backend fills wlr_output_layer_state.accepted only on a
/// real commit (backend/drm/libliftoff.c, connector_update_layers_feedback),
/// never on a test-only one, though wlr_output_layer.h says both. A passing
/// test says only that KMS takes the configuration; whether the layer got a
/// plane is known after the commit. A false here means that frame went out
/// without the layer, so the caller composes it from the next frame on.
fn layerShown(ls: *const c.wlr_output_layer_state) bool {
    return ls.accepted;
}

/// What one output's overlay plane shows, or should (render/plane.zig).
/// Each output has its own overlay layer, and wlroots keeps a layer's buffer
/// until a commit to that output sets the layer again, so this is per output.
const VideoPlane = struct {
    /// The video surface on the plane, null when the plane shows none.
    surf: ?*c.wlr_surface = null,
    dst: Box = .{},
    /// The overlay layer holds a buffer (a video or a cursor), which the next
    /// commit that does not use it must take off the plane.
    layer_busy: bool = false,
    /// plane.configKey of the configuration a test-only commit refused.
    rejected: u64 = 0,
    /// plane.configKey confirmed accepted by KMS on a real commit: before this
    /// matches, the probe commit still draws the video into primary so a refused
    /// layer never drops a frame.
    confirmed_key: u64 = 0,
    /// The video committed a buffer the plane does not show yet.
    dirty: bool = false,
};

/// Outputs with their own plane state (plane.PerOutput).
const max_planes = 4;

/// Where self.video points outside renderOutput: nothing reads it there.
var no_plane: VideoPlane = .{};

/// SEGEL_PLANE_DEBUG=1: say why no video goes on the plane (null).
fn planeWhy(why: []const u8) ?VideoCand {
    if (sys.getenv("SEGEL_PLANE_DEBUG") != null) std.debug.print("segel plane: {s}\n", .{why});
    return null;
}

/// A video subsurface that may go on the overlay plane this frame.
const VideoCand = struct { surf: *c.wlr_surface, buf: *c.wlr_buffer, dst: Box, src: plane.FBox, key: u64 };

/// SURF's buffer when it is a dma-buf in a format the planes convert, with
/// no transform and a colour representation the planes match.
fn videoBuffer(surf: *c.wlr_surface) ?struct { buf: *c.wlr_buffer, attrs: c.wlr_dmabuf_attributes } {
    const cb = surf.buffer orelse return null;
    const buf = sourceBuffer(cb);
    var attrs: c.wlr_dmabuf_attributes = undefined;
    if (!c.wlr_buffer_get_dmabuf(buf, &attrs)) return null;
    if (!plane.isVideoFormat(attrs.format)) return null;
    if (surf.*.current.transform != c.WL_OUTPUT_TRANSFORM_NORMAL) return null;
    if (c.wlr_color_representation_v1_get_surface_state(surf)) |cr| {
        if (!plane.planeColourMatches(cr.*.coefficients, cr.*.range)) return null;
    }
    return .{ .buf = buf, .attrs = attrs };
}

/// Add SURF's texture to PASS at physical RECT (the fallback renderer).
fn addSurfaceTexture(pass: *c.wlr_render_pass, surf: *c.wlr_surface, rect: scene_mod.FRect, opacity: f32) void {
    const tex = c.wlr_surface_get_texture(surf) orelse return;
    const acq = acquireOf(surf);
    var alpha = opacity;
    var src: c.wlr_fbox = undefined;
    c.wlr_surface_get_buffer_source_box(surf, &src);
    if (src.width <= 0 or src.height <= 0) src = .{ .x = 0, .y = 0, .width = @floatFromInt(tex.*.width), .height = @floatFromInt(tex.*.height) };
    c.wlr_render_pass_add_texture(pass, &c.wlr_render_texture_options{
        .texture = tex,
        .src_box = src,
        .dst_box = .{
            .x = @intFromFloat(@round(rect.x)),
            .y = @intFromFloat(@round(rect.y)),
            .width = @intFromFloat(@round(rect.w)),
            .height = @intFromFloat(@round(rect.h)),
        },
        .alpha = &alpha,
        .clip = null,
        .transform = c.WL_OUTPUT_TRANSFORM_NORMAL,
        .filter_mode = c.WLR_SCALE_FILTER_BILINEAR,
        .blend_mode = c.WLR_RENDER_BLEND_MODE_PREMULTIPLIED,
        .transfer_function = c.WLR_COLOR_TRANSFER_FUNCTION_SRGB,
        .primaries = null,
        .color_encoding = c.WLR_COLOR_ENCODING_NONE,
        .color_range = c.WLR_COLOR_RANGE_NONE,
        .luminance_multiplier = null,
        .wait_timeline = if (acq) |a| a.timeline else null,
        .wait_point = if (acq) |a| a.point else 0,
    });
}

const QuadProg = struct {
    prog: c.GLuint = 0,
    a_pos: c.GLint = -1,
    a_uv: c.GLint = -1,
    u_proj: c.GLint = -1,
    u_rect: c.GLint = -1,
    // Window uniforms
    u_uv: c.GLint = -1,
    u_tex: c.GLint = -1,
    u_size: c.GLint = -1,
    u_radius: c.GLint = -1,
    u_border_w: c.GLint = -1,
    u_border_col: c.GLint = -1,
    u_opacity: c.GLint = -1,
    u_has_alpha: c.GLint = -1,
    // Dual-texture resize morph uniforms
    u_old_tex: c.GLint = -1,
    u_old_size: c.GLint = -1,
    u_new_size: c.GLint = -1,
    u_mix: c.GLint = -1,
    // UI SDF uniforms
    u_pad: c.GLint = -1,
    u_fill_col: c.GLint = -1,
    u_shadow_sigma: c.GLint = -1,
    u_shadow_col: c.GLint = -1,
    // Glyph uniforms
    u_atlas: c.GLint = -1,
    u_color: c.GLint = -1,
    // Compositor-direct TermGrid batched shader uniforms
    u_clip_rect: c.GLint = -1,
    u_clip_radius: c.GLint = -1,
    u_is_color: c.GLint = -1,
};

const unit_quad = [_]f32{
    // x, y, u, v
    0.0, 0.0, 0.0, 0.0,
    1.0, 0.0, 1.0, 0.0,
    0.0, 1.0, 0.0, 1.0,
    1.0, 1.0, 1.0, 1.0,
};

/// Called for each layer surface to draw, with its layout position (logical).
pub const LayerVisit = *const fn (data: ?*anyopaque, ls: *c.wlr_layer_surface_v1, lx: i32, ly: i32) void;

pub const WindowTexLookup = struct {
    ctx: *anyopaque,
    get_surface: *const fn (ctx: *anyopaque, win_id: u64) ?*c.wlr_surface,
    /// Visits the layer surfaces drawn over the windows, bottom first.
    each_layer: ?*const fn (ctx: *anyopaque, visit: LayerVisit, data: ?*anyopaque) void = null,
    linux_dmabuf: ?*c.wlr_linux_dmabuf_v1 = null,
    scanout_surf: ?*?*c.wlr_surface = null,
    overlay_layer: ?*c.wlr_output_layer = null,
    cursor_surface: ?*c.wlr_surface = null,
};

pub const GpuRenderer = struct {
    initialized: bool = false,
    gles_ready: bool = false,
    vbo: c.GLuint = 0,

    p_win2d: QuadProg = .{},
    p_winext: QuadProg = .{},
    p_morph2d: QuadProg = .{},
    p_morphext: QuadProg = .{},
    p_blit2d: QuadProg = .{},
    p_blitext: QuadProg = .{},
    p_ui_sdf: QuadProg = .{},
    p_glyph: QuadProg = .{},
    p_glyph_color: QuadProg = .{},
    p_term_bg: QuadProg = .{},
    p_term_glyph: QuadProg = .{},
    /// Compositor-owned GPU snapshot pool for close ghosts, 1:1 resize morphs,
    /// and workspace/tab crossfades.
    snaps: snapshot_mod.SnapshotPool = .{},
    /// Compositor-direct lock-free shared-memory terminal cell-grid pool (SGTG v1).
    termgrid: termgrid_mod.TermGridPool = .{},
    /// Compositor-direct typed GPU scene/grid surface protocol pool (SGTG v2).
    sgtg2: sgtg2_pool.Sgtg2Pool = .{},
    /// Compositor-internal flicker & pixel audit oracle (SEGEL_FRAME_AUDIT=1).
    audit: audit_mod.FrameAudit = .{},


    // Wallpaper texture (decoded once via libjpeg-turbo).
    wp_tex: c.GLuint = 0,
    wp_w: i32 = 0,
    wp_h: i32 = 0,
    wp_rgb: ?[]u8 = null,
    wp_needs_upload: bool = false,

    atlas: font.FontAtlas = .{},

    /// Liquid Glass under :glass windows, their popups, layers and cards.
    glass: glass_mod.Glass = .{},

    /// What each swapchain buffer missed since it was last drawn into.
    ring: c.wlr_damage_ring = undefined,
    ring_ready: bool = false,
    ring_output: ?*c.wlr_output = null,
    ring_w: i32 = 0,
    ring_h: i32 = 0,
    /// A frame went out without drawing into the swapchain (direct scanout,
    /// the fallback renderer): repaint everything next time.
    ring_stale: bool = true,
    /// The Pixman fallback's "no GPU" banner (fallbackBanner), made once.
    fallback_banner: ?*c.wlr_texture = null,
    cursor_marks: [cursor_slots]CursorMark = @splat(.{}),
    cursor_n: usize = 0,
    /// The video on the display's overlay plane (T477).
    /// The overlay plane state per output; video is the output being drawn.
    planes: plane.PerOutput(VideoPlane, max_planes) = .{},
    /// planeFor past max_planes outputs: no video, layer always cleared.
    overflow: VideoPlane = .{},
    video: *VideoPlane = &no_plane,
    /// The cursor buffer a commit could not put on the overlay plane
    /// (layerShown): composed rather than offered again.
    cursor_refused: ?*c.wlr_buffer = null,
    acquire: AcquireWait = .{},
    timer: GpuTimer = .{},
    fence: FenceWait = .{},
    /// set-damage-check!: compare every composed frame with a full redraw.
    damage_check: bool = false,
    /// set-video-plane! false: compose every video (comparisons).
    video_plane_off: bool = false,
    check_buf: []u8 = &.{},

    // Last captured screenshot buffer (RGBA8) when requested by headless E2E or user.
    pending_screenshot_path: [256]u8 = @splat(0),
    pending_screenshot_len: usize = 0,
    /// Commit a frame even with no damage: a screencopy client waits for one.
    force_frame: bool = false,
    last_pixel_hash: u64 = 0,

    fn sgtg2UploadRgba(width: u32, height: u32, pixels: [*]const u8) u32 {
        var tex: c.GLuint = 0;
        c.glGenTextures(1, &tex);
        if (tex == 0) return 0;
        c.glBindTexture(c.GL_TEXTURE_2D, tex);
        c.glPixelStorei(c.GL_UNPACK_ALIGNMENT, 1);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
        c.glTexImage2D(
            c.GL_TEXTURE_2D,
            0,
            c.GL_RGBA,
            @intCast(width),
            @intCast(height),
            0,
            c.GL_RGBA,
            c.GL_UNSIGNED_BYTE,
            pixels,
        );
        return tex;
    }

    fn sgtg2DeleteTex(tex: u32) void {
        var t: c.GLuint = tex;
        c.glDeleteTextures(1, &t);
    }

    pub fn init(self: *GpuRenderer) void {
        self.sgtg2.setTexOps(.{
            .uploadRgba = sgtg2UploadRgba,
            .deleteTex = sgtg2DeleteTex,
        });
        self.atlas.init();
        self.audit.init();
        self.initialized = true;
    }

    pub fn deinit(self: *GpuRenderer) void {
        self.sgtg2.deinit();
        self.termgrid.deinit();
        self.atlas.deinit();
        if (self.fallback_banner) |t| c.wlr_texture_destroy(t);
        self.fallback_banner = null;
        if (self.wp_rgb) |buf| {
            std.heap.page_allocator.free(buf);
            self.wp_rgb = null;
        }
    }

    /// SURF committed: true when it is the video on the overlay plane, whose
    /// new buffer needs only a plane update, not a composed frame.
    pub fn videoCommitted(self: *GpuRenderer, surf: *c.wlr_surface) bool {
        var on_plane = false;
        for (self.planes.each()) |*p| {
            if (p.surf != surf) continue;
            p.dirty = true;
            on_plane = true;
        }
        return on_plane;
    }

    /// OUTPUT's plane state, taking a free slot for a new output.
    /// Past max_planes outputs: no video, and its layer cleared each commit.
    fn planeFor(self: *GpuRenderer, output: *c.wlr_output) *VideoPlane {
        if (self.planes.of(output)) |p| return p;
        self.overflow = .{ .layer_busy = true };
        return &self.overflow;
    }

    /// OUTPUT is being destroyed: its slot is free again.
    pub fn outputGone(self: *GpuRenderer, output: *c.wlr_output) void {
        self.acquire.outputGone(output);
        self.planes.drop(output);
    }

    /// SURF is going away: no plane may name it. Each layer keeps its
    /// buffer locked until that output's next commit takes it off.
    pub fn forgetSurface(self: *GpuRenderer, surf: *c.wlr_surface) void {
        for (self.planes.each()) |*p| if (p.surf == surf) {
            p.surf = null;
        };
    }

    /// The topmost window's video subsurface when nothing composed would show
    /// above it, so it can go on the overlay plane; null to compose as before.
    fn findVideo(self: *const GpuRenderer, fr: Frame) ?VideoCand {
        if (fr.lookup.overlay_layer == null or !c.wlr_output_is_drm(fr.output)) return planeWhy("no layer or not drm");
        const scene = fr.scene;
        const scale = fr.scale;
        const out = Box{ .w = fr.phys_w, .h = fr.phys_h };
        var i: usize = scene.active_len;
        while (i > 0) {
            i -= 1;
            const pw = scene.active_wins[i];
            const surf = fr.lookup.get_surface(fr.lookup.ctx, pw.win_id) orelse continue;
            const tree = SurfaceTree.of(surf);
            var k: usize = tree.len;
            while (k > 0) {
                k -= 1;
                const it = tree.items[k];
                const vb = videoBuffer(it.surf) orelse continue;
                // The topmost video decides: composed or on the plane.
                const db = drawnBox(pw, scale);
                const slot = Box{ .x = scene_mod.toPhysical(@floatFromInt(pw.x), scale), .y = scene_mod.toPhysical(@floatFromInt(pw.y), scale), .w = scene_mod.toPhysical(@floatFromInt(pw.w), scale), .h = scene_mod.toPhysical(@floatFromInt(pw.h), scale) };
                // Fading or gliding (a resize animation): composed until it settles.
                if (pw.opacity < 0.999 or !std.meta.eql(db, slot)) return planeWhy("fading or moving");
                const pl = surfacePlacement(surf, pw, @floatFromInt(db.x), @floatFromInt(db.y), @floatFromInt(db.w), @floatFromInt(db.h), scale);
                const r = subRect(it, pl.x, pl.y, scale);
                const dst = Box.around(r.x, r.y, r.w, r.h);
                if (pl.clip and !std.meta.eql(dst.intersect(slot), dst)) return null;
                var above: plane.Above = .{};
                for (tree.items[k + 1 .. tree.len]) |o| {
                    const orr = subRect(o, pl.x, pl.y, scale);
                    above.add(Box.around(orr.x, orr.y, orr.w, orr.h));
                }
                if (k < tree.below) above.add(Box.around(pl.x, pl.y, pl.w, pl.h));
                above.addCorners(db, pw.radius * scale);
                for (scene.active_wins[i + 1 .. scene.active_len]) |o| above.add(drawnBox(o, scale));
                var popups: PopupList = .{};
                popups.collect(scene, scale, fr.lookup, fr.phys_w, fr.phys_h);
                for (popups.items[0..popups.len]) |pd| above.add(Box.around(pd.rect.x, pd.rect.y, pd.rect.w, pd.rect.h));
                for (scene.ui_tree.quads[0..scene.ui_tree.quads_len]) |q| {
                    const pad = if (q.shadow_sigma > 0.5) q.shadow_sigma * 2.5 else 0.0;
                    above.add(Box.around((q.x - pad) * scale, (q.y - pad) * scale, (q.w + 2 * pad) * scale, (q.h + 2 * pad) * scale));
                }
                for (scene.ui_tree.runs[0..scene.ui_tree.runs_len]) |run| above.add(Box.around(run.x * scale, run.y * scale, run.w * scale, run.h * scale));
                for (self.cursor_marks[0..self.cursor_n]) |m| above.add(m.box);
                var sb: c.wlr_fbox = undefined;
                c.wlr_surface_get_buffer_source_box(it.surf, &sb);
                if (sb.width <= 0 or sb.height <= 0) sb = .{ .x = 0, .y = 0, .width = @floatFromInt(vb.buf.width), .height = @floatFromInt(vb.buf.height) };
                // On screen, and inside a glass window's rim (plane.insideRim).
                const vis = if (scene.glassy(pw)) out.intersect(plane.insideRim(db, scale)) else out;
                const cut = plane.cropToOutput(dst, .{ .x = sb.x, .y = sb.y, .w = sb.width, .h = sb.height }, vis) orelse return null;
                if (above.meets(cut.dst)) return planeWhy("covered");
                return .{
                    .surf = it.surf,
                    .buf = vb.buf,
                    .dst = cut.dst,
                    .src = cut.src,
                    .key = plane.configKey(vb.buf.width, vb.buf.height, vb.attrs.format, vb.attrs.modifier, cut.dst),
                };
            }
        }
        return null;
    }

    /// The overlay layer showing V, or nothing (V null), in LS.
    fn videoLayer(ls: *c.wlr_output_layer_state, layer: *c.wlr_output_layer, v: ?VideoCand) void {
        ls.* = .{
            .layer = layer,
            .buffer = if (v) |x| x.buf else null,
            .src_box = if (v) |x| .{ .x = x.src.x, .y = x.src.y, .width = x.src.w, .height = x.src.h } else .{ .x = 0, .y = 0, .width = 0, .height = 0 },
            .dst_box = if (v) |x| .{ .x = x.dst.x, .y = x.dst.y, .width = x.dst.w, .height = x.dst.h } else .{ .x = 0, .y = 0, .width = 0, .height = 0 },
            .damage = null,
            .accepted = false,
        };
    }

    /// A commit put V on the plane (or, V null, took the plane's buffer off).
    fn noteVideo(self: *GpuRenderer, v: ?VideoCand) void {
        self.video.surf = if (v) |x| x.surf else null;
        self.video.dst = if (v) |x| x.dst else .{};
        self.video.layer_busy = v != null;
        self.video.dirty = false;
    }

    /// A commit went out with V's layer but no plane for it (layerShown):
    /// that frame lacked the video. Compose this configuration from the next
    /// frame on, as a refused test would have, and take the layer off then.
    fn videoDropped(self: *GpuRenderer, v: VideoCand, output: *c.wlr_output, scene: *scene_mod.Scene) void {
        _ = planeWhy("committed but not on a plane");
        self.noteVideo(null);
        self.video.layer_busy = true;
        self.video.rejected = v.key;
        scene.perf.video_plane_rejected += 1;
        scene.markFullDamage();
        c.wlr_output_schedule_frame(output);
    }

    pub fn requestScreenshot(self: *GpuRenderer, path: []const u8) void {
        const n = @min(path.len, self.pending_screenshot_path.len - 1);
        @memcpy(self.pending_screenshot_path[0..n], path[0..n]);
        self.pending_screenshot_path[n] = 0;
        self.pending_screenshot_len = n;
    }

    /// Decode a JPEG or PNG wallpaper on CPU in pure Zig (zero libjpeg); uploaded on next frame.
    pub fn loadWallpaperJpeg(self: *GpuRenderer, path: []const u8) bool {
        const fd = sys.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch return false;
        defer sys.close(fd);
        const st = sys.fstat(fd) catch return false;
        if (st.size <= 0 or st.size > 64 * 1024 * 1024) return false;
        const size: usize = @intCast(st.size);
        const file_bytes = std.heap.page_allocator.alloc(u8, size) catch return false;
        defer std.heap.page_allocator.free(file_bytes);

        var off: usize = 0;
        while (off < size) {
            const n = sys.pread(fd, file_bytes[off..], off) catch return false;
            if (n == 0) break;
            off += n;
        }
        const decoded = image.decodeRgb(std.heap.page_allocator, file_bytes[0..off]) catch return false;
        if (self.wp_rgb) |old| std.heap.page_allocator.free(old);
        self.wp_rgb = decoded.pixels;
        self.wp_w = @intCast(decoded.width);
        self.wp_h = @intCast(decoded.height);
        self.wp_needs_upload = true;
        return true;
    }

    fn compileShader(kind: c.GLenum, src: [:0]const u8) c.GLuint {
        const s = c.glCreateShader(kind);
        var ptr: [*c]const c.GLchar = src.ptr;
        c.glShaderSource(s, 1, &ptr, null);
        c.glCompileShader(s);
        var ok: c.GLint = 0;
        c.glGetShaderiv(s, c.GL_COMPILE_STATUS, &ok);
        if (ok == 0) {
            var log: [512]u8 = undefined;
            var len: c.GLsizei = 0;
            c.glGetShaderInfoLog(s, log.len, &len, &log);
            std.debug.print("segel shader compile error: {s}\n", .{log[0..@intCast(@max(0, len))]});
            c.glDeleteShader(s);
            return 0;
        }
        return s;
    }

    fn linkProgram(vert_src: [:0]const u8, frag_src: [:0]const u8) QuadProg {
        const vs = compileShader(c.GL_VERTEX_SHADER, vert_src);
        const fs = compileShader(c.GL_FRAGMENT_SHADER, frag_src);
        if (vs == 0 or fs == 0) return .{};
        defer c.glDeleteShader(vs);
        defer c.glDeleteShader(fs);

        const p = c.glCreateProgram();
        c.glAttachShader(p, vs);
        c.glAttachShader(p, fs);
        c.glBindAttribLocation(p, 0, "a_pos");
        c.glBindAttribLocation(p, 1, "a_uv");
        c.glBindAttribLocation(p, 2, "a_col");
        c.glLinkProgram(p);

        var ok: c.GLint = 0;
        c.glGetProgramiv(p, c.GL_LINK_STATUS, &ok);
        if (ok == 0) {
            c.glDeleteProgram(p);
            return .{};
        }
        return .{
            .prog = p,
            .a_pos = 0,
            .a_uv = 1,
            .u_proj = c.glGetUniformLocation(p, "u_proj"),
            .u_rect = c.glGetUniformLocation(p, "u_rect"),
            .u_uv = c.glGetUniformLocation(p, "u_uv"),
            .u_tex = c.glGetUniformLocation(p, "u_tex"),
            .u_size = c.glGetUniformLocation(p, "u_size"),
            .u_radius = c.glGetUniformLocation(p, "u_radius"),
            .u_border_w = c.glGetUniformLocation(p, "u_border_w"),
            .u_border_col = c.glGetUniformLocation(p, "u_border_col"),
            .u_opacity = c.glGetUniformLocation(p, "u_opacity"),
            .u_has_alpha = c.glGetUniformLocation(p, "u_has_alpha"),
            .u_old_tex = c.glGetUniformLocation(p, "u_old_tex"),
            .u_old_size = c.glGetUniformLocation(p, "u_old_size"),
            .u_new_size = c.glGetUniformLocation(p, "u_new_size"),
            .u_mix = c.glGetUniformLocation(p, "u_mix"),
            .u_pad = c.glGetUniformLocation(p, "u_pad"),
            .u_fill_col = c.glGetUniformLocation(p, "u_fill_col"),
            .u_shadow_sigma = c.glGetUniformLocation(p, "u_shadow_sigma"),
            .u_shadow_col = c.glGetUniformLocation(p, "u_shadow_col"),
            .u_atlas = c.glGetUniformLocation(p, "u_atlas"),
            .u_color = c.glGetUniformLocation(p, "u_color"),
            .u_clip_rect = c.glGetUniformLocation(p, "u_clip_rect"),
            .u_clip_radius = c.glGetUniformLocation(p, "u_clip_radius"),
            .u_is_color = c.glGetUniformLocation(p, "u_is_color"),
        };
    }

    fn linkTermBgProgram() QuadProg {
        const vs = compileShader(c.GL_VERTEX_SHADER, shaders.term_bg_vert);
        const fs = compileShader(c.GL_FRAGMENT_SHADER, shaders.term_bg_frag);
        if (vs == 0 or fs == 0) return .{};
        defer c.glDeleteShader(vs);
        defer c.glDeleteShader(fs);
        const p = c.glCreateProgram();
        c.glAttachShader(p, vs);
        c.glAttachShader(p, fs);
        c.glBindAttribLocation(p, 0, "a_pos");
        c.glBindAttribLocation(p, 1, "a_col");
        c.glLinkProgram(p);
        var ok: c.GLint = 0;
        c.glGetProgramiv(p, c.GL_LINK_STATUS, &ok);
        if (ok == 0) {
            c.glDeleteProgram(p);
            return .{};
        }
        return .{
            .prog = p,
            .u_proj = c.glGetUniformLocation(p, "u_proj"),
            .u_clip_rect = c.glGetUniformLocation(p, "u_clip_rect"),
            .u_clip_radius = c.glGetUniformLocation(p, "u_clip_radius"),
        };
    }

    fn ensureGlesInit(self: *GpuRenderer) bool {
        if (self.gles_ready) return true;
        c.glGenBuffers(1, &self.vbo);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, self.vbo);
        c.glBufferData(c.GL_ARRAY_BUFFER, @sizeOf(@TypeOf(unit_quad)), &unit_quad, c.GL_STATIC_DRAW);

        self.p_win2d = linkProgram(shaders.window_vert, shaders.window_2d_frag);
        self.p_winext = linkProgram(shaders.window_vert, shaders.window_ext_frag);
        self.p_morph2d = linkProgram(shaders.window_vert, shaders.window_morph_2d_frag);
        self.p_morphext = linkProgram(shaders.window_vert, shaders.window_morph_ext_frag);
        self.p_blit2d = linkProgram(shaders.window_vert, shaders.blit_2d_frag);
        self.p_blitext = linkProgram(shaders.window_vert, shaders.blit_ext_frag);
        self.p_ui_sdf = linkProgram(shaders.quad_vert, shaders.ui_sdf_frag);
        self.p_glyph = linkProgram(shaders.quad_vert, shaders.glyph_frag);
        self.p_glyph_color = linkProgram(shaders.quad_vert, shaders.color_glyph_frag);
        self.p_term_bg = linkTermBgProgram();
        self.p_term_glyph = linkProgram(shaders.term_glyph_vert, shaders.term_glyph_frag);

        self.gles_ready = (self.p_win2d.prog != 0 and self.p_ui_sdf.prog != 0 and self.p_glyph.prog != 0);
        return self.gles_ready;
    }

    /// Latch a window's current GLES texture into a compositor-owned RGBA8 FBO
    /// snapshot (<0.15 ms on Apple M1 AGX). Safe no-op on Pixman/headless without
    /// GLES2 or when the surface currently has no texture.
    pub fn latchWindow(
        self: *GpuRenderer,
        wlr_renderer: *c.wlr_renderer,
        win_id: u64,
        surf: *c.wlr_surface,
        pw: scene_mod.PlacedWindow,
        scale: f32,
        kind: snapshot_mod.Kind,
        dur_ms: u32,
        hold_until_flip: bool,
    ) void {
        if (!c.wlr_renderer_is_gles2(wlr_renderer)) return;
        const db = drawnBox(pw, scale);
        if (db.w <= 1 or db.h <= 1) return;
        const v2_snap = self.sgtg2.snapshotFor(win_id);
        const grid_snap = if (v2_snap == null) self.termgrid.snapshotFor(@intCast(win_id)) else null;
        const tex = if (v2_snap == null and grid_snap == null) (c.wlr_surface_get_texture(surf) orelse return) else null;
        if (v2_snap == null and grid_snap == null) {
            if (!c.wlr_texture_is_gles2(tex.?)) return;
            // Skip capturing a 1x1 suspend placeholder.
            if (surf.*.current.buffer_width <= 1 and surf.*.current.buffer_height <= 1) return;
        }

        const egl = c.wlr_gles2_renderer_get_egl(wlr_renderer) orelse return;
        const egl_disp = c.wlr_egl_get_display(egl);
        const egl_ctx = c.wlr_egl_get_context(egl);
        const prev_disp = c.eglGetCurrentDisplay();
        const prev_draw = c.eglGetCurrentSurface(c.EGL_DRAW);
        const prev_read = c.eglGetCurrentSurface(c.EGL_READ);
        const prev_ctx = c.eglGetCurrentContext();
        if (c.eglMakeCurrent(egl_disp, c.EGL_NO_SURFACE, c.EGL_NO_SURFACE, egl_ctx) == c.EGL_FALSE) return;
        defer {
            if (prev_disp != c.EGL_NO_DISPLAY and prev_ctx != c.EGL_NO_CONTEXT) {
                _ = c.eglMakeCurrent(prev_disp, prev_draw, prev_read, prev_ctx);
            } else {
                _ = c.eglMakeCurrent(egl_disp, c.EGL_NO_SURFACE, c.EGL_NO_SURFACE, c.EGL_NO_CONTEXT);
            }
        }
        if (!self.ensureGlesInit()) return;

        const slot = self.snaps.allocSlot(win_id, kind);
        if (!snapshot_mod.SnapshotPool.ensureTarget(&slot.tex, &slot.fb, &slot.tex_w, &slot.tex_h, db.w, db.h)) return;

        const fw: f32 = @floatFromInt(db.w);
        const fh: f32 = @floatFromInt(db.h);
        const proj = [4]f32{ 2.0 / fw, 2.0 / fh, -1.0, -1.0 };

        var has_alpha = false;
        if (v2_snap) |v2| {
            has_alpha = (v2.res.meta.flags & sgtg2.FLAG_OPAQUE) == 0;
            c.glBindFramebuffer(c.GL_FRAMEBUFFER, slot.fb);
            c.glViewport(0, 0, db.w, db.h);
            c.glDisable(c.GL_SCISSOR_TEST);
            c.glDisable(c.GL_DEPTH_TEST);
            c.glEnable(c.GL_BLEND);
            c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
            c.glClearColor(0.0, 0.0, 0.0, 0.0);
            c.glClear(c.GL_COLOR_BUFFER_BIT);
            self.drawTermGridV2(proj, 0.0, 0.0, fw, fh, 0.0, 0.0, .{}, 1.0, v2);
            c.glFlush();
        } else if (grid_snap) |gsnap| {
            has_alpha = !gsnap.isOpaque();
            c.glBindFramebuffer(c.GL_FRAMEBUFFER, slot.fb);
            c.glViewport(0, 0, db.w, db.h);
            c.glDisable(c.GL_SCISSOR_TEST);
            c.glDisable(c.GL_DEPTH_TEST);
            c.glEnable(c.GL_BLEND);
            c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
            c.glClearColor(0.0, 0.0, 0.0, 0.0);
            c.glClear(c.GL_COLOR_BUFFER_BIT);
            self.drawTermGrid(proj, 0.0, 0.0, fw, fh, 0.0, 0.0, .{}, 1.0, gsnap);
            c.glFlush();
        } else {
            self.fence.init(egl_disp);
            self.fence.before(surf);
            var attribs: c.wlr_gles2_texture_attribs = undefined;
            c.wlr_gles2_texture_get_attribs(tex.?, &attribs);
            const prog = if (attribs.target == c.GL_TEXTURE_EXTERNAL_OES and self.p_blitext.prog != 0)
                &self.p_blitext
            else
                &self.p_blit2d;
            if (prog.prog == 0) return;

            var src: c.wlr_fbox = undefined;
            c.wlr_surface_get_buffer_source_box(surf, &src);
            const uv = scene_mod.sourceUv(src.x, src.y, src.width, src.height, surf.*.current.buffer_width, surf.*.current.buffer_height);

            has_alpha = attribs.has_alpha;
            c.glBindFramebuffer(c.GL_FRAMEBUFFER, slot.fb);
            c.glViewport(0, 0, db.w, db.h);
            c.glDisable(c.GL_SCISSOR_TEST);
            c.glDisable(c.GL_BLEND);
            c.glDisable(c.GL_DEPTH_TEST);
            self.bindQuadVbo();
            c.glUseProgram(prog.prog);
            c.glUniform4fv(prog.u_proj, 1, &proj);
            c.glUniform4f(prog.u_rect, 0.0, 0.0, fw, fh);
            c.glUniform4f(prog.u_uv, uv[0], uv[1], uv[2], uv[3]);
            c.glUniform1f(prog.u_has_alpha, if (attribs.has_alpha) 1.0 else 0.0);
            c.glActiveTexture(c.GL_TEXTURE0);
            c.glBindTexture(attribs.target, attribs.tex);
            c.glTexParameteri(attribs.target, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
            c.glTexParameteri(attribs.target, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
            c.glTexParameteri(attribs.target, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
            c.glTexParameteri(attribs.target, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
            c.glUniform1i(prog.u_tex, 0);
            c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
            c.glFlush();
        }

        slot.active = true;
        slot.kind = kind;
        slot.win_id = win_id;
        slot.cap_w = db.w;
        slot.cap_h = db.h;
        slot.has_alpha = has_alpha;
        slot.rect = if (pw.draw.w > 0 and pw.draw.h > 0) pw.draw else pw.slot();
        slot.radius = if (pw.fullscreen) 0.0 else pw.radius;
        slot.opacity = pw.opacity;
        slot.glass = pw.glass;
        slot.glass_over = pw.glass_over;
        slot.start_ms = 0;
        slot.dur_ms = dur_ms;
        slot.t = 0.0;
        slot.new_ready = false;
        slot.hold_until_flip = hold_until_flip;
    }

    fn bindQuadVbo(self: *GpuRenderer) void {
        c.glBindBuffer(c.GL_ARRAY_BUFFER, self.vbo);
        c.glEnableVertexAttribArray(0);
        c.glEnableVertexAttribArray(1);
        c.glVertexAttribPointer(0, 2, c.GL_FLOAT, c.GL_FALSE, 4 * @sizeOf(f32), null);
        c.glVertexAttribPointer(1, 2, c.GL_FLOAT, c.GL_FALSE, 4 * @sizeOf(f32), @ptrFromInt(2 * @sizeOf(f32)));
    }

    fn uploadWallpaperIfNeeded(self: *GpuRenderer) void {
        if (!self.wp_needs_upload) return;
        const rgb = self.wp_rgb orelse return;
        if (self.wp_tex == 0) {
            c.glGenTextures(1, &self.wp_tex);
        }
        c.glBindTexture(c.GL_TEXTURE_2D, self.wp_tex);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
        c.glPixelStorei(c.GL_UNPACK_ALIGNMENT, 1);
        c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGB, self.wp_w, self.wp_h, 0, c.GL_RGB, c.GL_UNSIGNED_BYTE, rgb.ptr);
        // Free the CPU-side decoded RGB copy now that AGX holds the texture.
        std.heap.page_allocator.free(rgb);
        self.wp_rgb = null;
        self.wp_needs_upload = false;
        self.glass.invalidateBackground();
    }

    pub fn wallpaperCpuBytes(self: *const GpuRenderer) usize {
        return if (self.wp_rgb) |buf| buf.len else 0;
    }

    /// Update per-surface zwp_linux_dmabuf_v1 scanout tranche feedback so
    /// fullscreen clients reallocate in a modifier DCP can scan out (LINEAR).
    fn updateScanoutFeedback(
        wlr_renderer: *c.wlr_renderer,
        output: *c.wlr_output,
        scene: *scene_mod.Scene,
        lookup: WindowTexLookup,
        target: ?*c.wlr_surface,
    ) void {
        const dmabuf = lookup.linux_dmabuf orelse return;
        const slot = lookup.scanout_surf orelse return;
        if (!c.wlr_output_is_drm(output)) return;
        if (slot.* == target) return;
        if (slot.*) |prev| {
            _ = c.wlr_linux_dmabuf_v1_set_surface_feedback(dmabuf, prev, null);
            slot.* = null;
        }
        if (target) |surf| {
            var fb: c.wlr_linux_dmabuf_feedback_v1 = std.mem.zeroes(c.wlr_linux_dmabuf_feedback_v1);
            const opts = c.wlr_linux_dmabuf_feedback_v1_init_options{
                .main_renderer = wlr_renderer,
                .scanout_primary_output = output,
                .output_layer_feedback_event = null,
            };
            if (c.wlr_linux_dmabuf_feedback_v1_init_with_options(&fb, &opts)) {
                defer c.wlr_linux_dmabuf_feedback_v1_finish(&fb);
                if (c.wlr_linux_dmabuf_v1_set_surface_feedback(dmabuf, surf, &fb)) {
                    slot.* = surf;
                    scene.perf.dmabuf_feedback_sent += 1;
                }
            }
        }
    }

    /// Find the active software cursor on OUTPUT, if any (e.g. Apple DCP has no
    /// Cursor-typed DRM plane, only Primary + Overlay Plane 1).
    fn findSoftwareCursor(output: *c.wlr_output) ?*c.wlr_output_cursor {
        var link: ?*c.wl_list = output.cursors.next;
        var guard: usize = 0;
        while (link != null and link.? != &output.cursors and guard < 16) : (guard += 1) {
            const oc: *c.wlr_output_cursor = @fieldParentPtr("link", link.?);
            link = link.?.next;
            if (!oc.enabled or !oc.visible or oc == output.hardware_cursor) continue;
            return oc;
        }
        return null;
    }

    fn applyDamageToOutputState(state: *c.wlr_output_state, scene: *scene_mod.Scene, phys_w: i32, phys_h: i32) void {
        const partial = scene.isPartialDamage();
        scene.perf.recordDamageKind(partial);
        var reg: c.pixman_region32_t = undefined;
        if (partial) {
            const x0 = std.math.clamp(scene.damage.x, 0, phys_w);
            const y0 = std.math.clamp(scene.damage.y, 0, phys_h);
            const x1 = std.math.clamp(scene.damage.x + scene.damage.w, x0, phys_w);
            const y1 = std.math.clamp(scene.damage.y + scene.damage.h, y0, phys_h);
            c.pixman_region32_init_rect(&reg, x0, y0, @intCast(@max(0, x1 - x0)), @intCast(@max(0, y1 - y0)));
        } else {
            c.pixman_region32_init_rect(&reg, 0, 0, @intCast(@max(0, phys_w)), @intCast(@max(0, phys_h)));
        }
        defer c.pixman_region32_fini(&reg);
        c.wlr_output_state_set_damage(state, &reg);
    }

    /// Render the full scene into `output` using custom AGX GLES shaders when
    /// running on wlr_gles2, or clean wlr_render_pass fallback on Pixman.
    pub fn renderOutput(
        self: *GpuRenderer,
        wlr_renderer: *c.wlr_renderer,
        output: *c.wlr_output,
        scene: *scene_mod.Scene,
        scale: f32,
        lookup: WindowTexLookup,
    ) bool {
        const z = trace.zone(@src(), "renderOutput");
        defer z.end();
        defer trace.frame();
        const t0 = sys.nanoTimestamp();
        self.video = self.planeFor(output);
        defer self.video = &no_plane;

        const phys_w: i32 = output.width;
        const phys_h: i32 = output.height;

        // Nothing changed: no frame at all. The backend sends a frame event
        // after every commit, so committing an unchanged frame would keep
        // segel drawing at the refresh rate for ever; idle means no work.
        self.trackCursor(output, scene);
        const forced = self.force_frame;
        self.force_frame = false;
        const logical_w: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(phys_w)) / scale));
        const logical_h: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(phys_h)) / scale));

        // A video subsurface on the overlay plane (render/plane.zig). Never
        // for a screenshot or a screencopy client, which read the composed
        // frame, nor while the damage check compares composed frames or snapshots animate.
        const found: ?VideoCand = if (forced or self.pending_screenshot_len > 0 or self.damage_check or self.video_plane_off or self.video == &self.overflow or self.snaps.hasActive()) null else self.findVideo(.{
            .output = output,
            .scene = scene,
            .lookup = lookup,
            .target_fbo = 0,
            .phys_w = phys_w,
            .phys_h = phys_h,
            .logical_w = logical_w,
            .logical_h = logical_h,
            .scale = scale,
        });
        // A configuration KMS refused is composed like any surface, not
        // offered again; treating it as the plane's video would repaint the
        // whole output every refresh (now_surf never matches video.surf).
        const video: ?VideoCand = if (found) |v| (if (v.key == self.video.rejected) planeWhy("refused before") else v) else null;
        // The plane takes a video, drops it or moves it: the composed frame
        // under it changes (the video is drawn into it or left out).
        const now_surf: ?*c.wlr_surface = if (video) |v| v.surf else null;
        const now_dst: Box = if (video) |v| v.dst else .{};
        if (now_surf != self.video.surf or !std.meta.eql(now_dst, self.video.dst)) {
            if (now_surf != null or self.video.surf != null) scene.markFullDamage();
        }
        const damaged = scene.full_damage or (scene.damage.w > 0 and scene.damage.h > 0);
        const plane_due = (video != null and self.video.dirty) or (video == null and self.video.layer_busy);
        if (!damaged and !plane_due and self.pending_screenshot_len == 0 and !forced) return true;

        var state: c.wlr_output_state = undefined;
        c.wlr_output_state_init(&state);
        defer c.wlr_output_state_finish(&state);

        // 1. Direct scanout fast path (+ hardware Overlay Plane 1 cursor offload
        //    via wlr_output_layer when libliftoff is present on Apple DCP).
        const scanout_surf: ?*c.wlr_surface = blk: {
            if (self.snaps.hasActive()) break :blk null;
            const win_id = scene.directScanoutCandidate(logical_w, logical_h) orelse break :blk null;
            if (self.sgtg2.hasReadySurface(win_id)) break :blk null;
            if (self.termgrid.hasReadyGrid(@intCast(win_id))) break :blk null;
            const surf = lookup.get_surface(lookup.ctx, win_id) orelse break :blk null;
            if (hasMappedPopup(surf)) break :blk null;
            if (SurfaceTree.of(surf).len > 0) break :blk null;
            if (layerUp(lookup)) break :blk null;
            break :blk surf;
        };
        updateScanoutFeedback(wlr_renderer, output, scene, lookup, scanout_surf orelse now_surf);
        var layer_state: c.wlr_output_layer_state = undefined;

        if (scanout_surf) |surf| {
            if (output.attach_render_locks == 0) {
                if (surf.buffer) |client_buf| {
                    // Unwrap client_buffer->source as wlroots' wlr_scene does,
                    // so DRM/KMS imports the underlying dma-buf directly.
                    const base_buf: *c.wlr_buffer = if (client_buf.*.source != null and client_buf.*.source.*.n_locks > 0)
                        client_buf.*.source.?
                    else
                        &client_buf.*.base;

                    c.wlr_output_state_set_buffer(&state, base_buf);
                    var src_box: c.wlr_fbox = undefined;
                    c.wlr_surface_get_buffer_source_box(surf, &src_box);
                    if (src_box.width > 0 and src_box.height > 0 and
                        (@as(i32, @intFromFloat(@round(src_box.width))) != base_buf.width or
                        @as(i32, @intFromFloat(@round(src_box.height))) != base_buf.height))
                    {
                        state.buffer_src_box = src_box;
                    }
                    state.buffer_dst_box = .{ .x = 0, .y = 0, .width = phys_w, .height = phys_h };

                    if (c.wlr_linux_drm_syncobj_v1_get_surface_state(surf)) |sync_st| {
                        if (sync_st.*.acquire_timeline != null) {
                            c.wlr_output_state_set_wait_timeline(&state, sync_st.*.acquire_timeline, sync_st.*.acquire_point);
                        }
                    }

                    const sw_cursor = findSoftwareCursor(output);
                    if (sw_cursor == null and c.wlr_output_is_direct_scanout_allowed(output)) {
                        if (self.video.layer_busy) {
                            if (lookup.overlay_layer) |layer| {
                                videoLayer(&layer_state, layer, null);
                                c.wlr_output_state_set_layers(&state, &layer_state, 1);
                            }
                        }
                        if (c.wlr_output_test_state(output, &state)) {
                            applyDamageToOutputState(&state, scene, phys_w, phys_h);
                            c.wlr_presentation_surface_scanned_out_on_output(surf, output);
                            if (commitConsumed(output, &state, scene)) {
                                self.noteVideo(null);
                                self.ring_stale = true;
                                const dt_us: u32 = @intCast(@max(0, @divTrunc(sys.nanoTimestamp() - t0, 1000)));
                                scene.perf.recordFrame(dt_us, true);
                                return true;
                            }
                        }
                    } else if (sw_cursor) |oc| {
                        // Try offloading the cursor buffer onto DRM Overlay Plane 1
                        // (wlr_output_layer + libliftoff), allowing direct scanout
                        // even while moving the pointer on Apple DCP.
                        if (lookup.overlay_layer) |layer| {
                            if (lookup.cursor_surface) |csurf| {
                                if (csurf.buffer) |cbuf| {
                                    const c_base: *c.wlr_buffer = if (cbuf.*.source != null and cbuf.*.source.*.n_locks > 0)
                                        cbuf.*.source.?
                                    else
                                        &cbuf.*.base;
                                    layer_state = c.wlr_output_layer_state{
                                        .layer = layer,
                                        .buffer = c_base,
                                        .src_box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
                                        .dst_box = .{
                                            .x = @intFromFloat(@round(oc.x - @as(f64, @floatFromInt(oc.hotspot_x)))),
                                            .y = @intFromFloat(@round(oc.y - @as(f64, @floatFromInt(oc.hotspot_y)))),
                                            .width = @intCast(oc.width),
                                            .height = @intCast(oc.height),
                                        },
                                        .damage = null,
                                        .accepted = false,
                                    };
                                    c.wlr_output_state_set_layers(&state, &layer_state, 1);
                                    if (c_base != self.cursor_refused and c.wlr_output_test_state(output, &state)) {
                                        applyDamageToOutputState(&state, scene, phys_w, phys_h);
                                        c.wlr_presentation_surface_scanned_out_on_output(surf, output);
                                        if (commitConsumed(output, &state, scene)) {
                                            self.noteVideo(null);
                                            self.video.layer_busy = true;
                                            self.ring_stale = true;
                                            if (!layerShown(&layer_state)) {
                                                // No plane for it after all: this frame lacked the
                                                // cursor; compose it from the next one.
                                                self.cursor_refused = c_base;
                                                scene.markFullDamage();
                                                c.wlr_output_schedule_frame(output);
                                                return true;
                                            }
                                            const dt_us: u32 = @intCast(@max(0, @divTrunc(sys.nanoTimestamp() - t0, 1000)));
                                            scene.perf.overlay_frames += 1;
                                            scene.perf.recordFrame(dt_us, true);
                                            return true;
                                        }
                                    }
                                }
                            }
                        }
                    }
                    // Direct scanout rejected by DCP/KMS; reset state and compose normally.
                    c.wlr_output_state_finish(&state);
                    c.wlr_output_state_init(&state);
                }
            }
        }

        // 2. The video on the overlay plane, the rest composed on the primary.
        //    A test-only commit decides; a refused configuration is composed
        //    from then on (plane.configKey).
        if (video) |v| plane_path: {
            const layer = lookup.overlay_layer orelse break :plane_path;
            if (sys.getenv("SEGEL_PLANE_DEBUG") != null) std.debug.print("segel plane: candidate {d}x{d} refused={} damaged={}\n", .{ v.dst.w, v.dst.h, v.key == self.video.rejected, damaged });
            if (v.key == self.video.rejected) break :plane_path;
            // Explicit sync: the plane must not show the buffer before the
            // client's GPU has finished it, and layers carry no fence. When
            // nothing else is damaged, wait for the fence; if UI/windows ARE
            // damaged, fall through to GLES composition (which waits on GPU
            // via FenceWait) so the output never stalls on a slow video frame.
            if (acquireOf(v.surf)) |a| {
                var done = false;
                if (!c.wlr_drm_syncobj_timeline_check(a.timeline, a.point, 0, &done) or !done) {
                    self.acquire.arm(a, output);
                    if (!damaged and self.pending_screenshot_len == 0 and !forced) return false;
                    break :plane_path;
                }
            }
            videoLayer(&layer_state, layer, v);
            const confirmed = (v.key != 0 and v.key == self.video.confirmed_key);
            if (confirmed and !damaged and self.pending_screenshot_len == 0 and !forced) {
                // Only the video changed: a plane update, nothing composed.
                c.wlr_output_state_set_layers(&state, &layer_state, 1);
                if (c.wlr_output_test_state(output, &state)) {
                    c.wlr_presentation_surface_scanned_out_on_output(v.surf, output);
                    if (commitConsumed(output, &state, scene)) {
                        if (!layerShown(&layer_state)) {
                            self.video.confirmed_key = 0;
                            self.videoDropped(v, output, scene);
                            return true;
                        }
                        self.noteVideo(v);
                        scene.perf.video_plane_frames += 1;
                        const dt_us: u32 = @intCast(@max(0, @divTrunc(sys.nanoTimestamp() - t0, 1000)));
                        scene.perf.recordFrame(dt_us, true);
                        return true;
                    }
                }
            } else if (c.wlr_renderer_is_gles2(wlr_renderer)) {
                // Probe-before-omit: on the first commit of an unconfirmed config
                // key, still draw the video into the primary FBO (skip = null) so
                // if KMS declines `accepted`, zero frames go out missing video.
                const skip_surf: ?*c.wlr_surface = if (confirmed) v.surf else null;
                switch (self.renderGles(wlr_renderer, output, &state, scene, phys_w, phys_h, logical_w, logical_h, scale, lookup, &layer_state, skip_surf)) {
                    .ok => {
                        self.video.confirmed_key = v.key;
                        self.noteVideo(v);
                        scene.perf.video_plane_frames += 1;
                        const dt_us: u32 = @intCast(@max(0, @divTrunc(sys.nanoTimestamp() - t0, 1000)));
                        scene.perf.recordFrame(dt_us, false);
                        return true;
                    },
                    .failed => {
                        _ = planeWhy("composed frame failed");
                        break :plane_path;
                    },
                    .dropped => {
                        self.video.confirmed_key = 0;
                        self.videoDropped(v, output, scene);
                        return true;
                    },
                    .rejected => {},
                }
            } else break :plane_path;
            // Refused: compose the video as before, this configuration for good.
            self.video.rejected = v.key;
            scene.perf.video_plane_rejected += 1;
            scene.markFullDamage();
            c.wlr_output_state_finish(&state);
            c.wlr_output_state_init(&state);
        }

        // 3. Custom AGX GLES 2/3 path (direct FBO access inside wlroots' EGL context),
        //    taking a video or cursor buffer off the overlay plane when it held one.
        if (c.wlr_renderer_is_gles2(wlr_renderer)) {
            const clear: ?*c.wlr_output_layer_state = if (self.video.layer_busy) blk: {
                const layer = lookup.overlay_layer orelse break :blk null;
                videoLayer(&layer_state, layer, null);
                break :blk &layer_state;
            } else null;
            if (self.renderGles(wlr_renderer, output, &state, scene, phys_w, phys_h, logical_w, logical_h, scale, lookup, clear, null) == .ok) {
                if (clear != null) self.noteVideo(null);
                const dt_us: u32 = @intCast(@max(0, @divTrunc(sys.nanoTimestamp() - t0, 1000)));
                scene.perf.recordFrame(dt_us, false);
                return true;
            }
        }

        // 4. Pixman / software fallback path (guarantees headless tests run everywhere).
        self.ring_stale = true;
        const ok = self.renderFallbackPass(output, &state, scene, phys_w, phys_h, scale, lookup);
        const dt_us: u32 = @intCast(@max(0, @divTrunc(sys.nanoTimestamp() - t0, 1000)));
        scene.perf.recordFrame(dt_us, false);
        return ok;
    }

    fn renderGles(
        self: *GpuRenderer,
        wlr_renderer: *c.wlr_renderer,
        output: *c.wlr_output,
        state: *c.wlr_output_state,
        scene: *scene_mod.Scene,
        phys_w: i32,
        phys_h: i32,
        logical_w: i32,
        logical_h: i32,
        scale: f32,
        lookup: WindowTexLookup,
        /// The overlay layer this commit sets: a video (SKIP, left out of the
        /// composed frame) or an empty layer that takes a buffer off the plane.
        layer: ?*c.wlr_output_layer_state,
        skip: ?*c.wlr_surface,
    ) GlesResult {
        if (!c.wlr_output_configure_primary_swapchain(output, state, &output.swapchain)) return .failed;
        const buf = c.wlr_swapchain_acquire(output.swapchain) orelse return .failed;
        defer c.wlr_buffer_unlock(buf);

        const egl = c.wlr_gles2_renderer_get_egl(wlr_renderer) orelse return .failed;
        const egl_disp = c.wlr_egl_get_display(egl);
        const egl_ctx = c.wlr_egl_get_context(egl);
        const prev_disp = c.eglGetCurrentDisplay();
        const prev_draw = c.eglGetCurrentSurface(c.EGL_DRAW);
        const prev_read = c.eglGetCurrentSurface(c.EGL_READ);
        const prev_ctx = c.eglGetCurrentContext();

        if (c.eglMakeCurrent(egl_disp, c.EGL_NO_SURFACE, c.EGL_NO_SURFACE, egl_ctx) == c.EGL_FALSE) return .failed;
        defer {
            if (prev_disp != c.EGL_NO_DISPLAY and prev_ctx != c.EGL_NO_CONTEXT) {
                _ = c.eglMakeCurrent(prev_disp, prev_draw, prev_read, prev_ctx);
            } else {
                _ = c.eglMakeCurrent(egl_disp, c.EGL_NO_SURFACE, c.EGL_NO_SURFACE, c.EGL_NO_CONTEXT);
            }
        }

        if (!self.ensureGlesInit()) return .failed;
        self.uploadWallpaperIfNeeded();

        const target_fbo = c.wlr_gles2_renderer_get_buffer_fbo(wlr_renderer, buf);
        if (target_fbo == 0) return .failed;

        self.timer.poll(&scene.perf);
        self.fence.init(egl_disp);
        if (!self.glass.warmed) {
            self.bindQuadVbo();
            self.glass.warmUp(target_fbo, phys_w, phys_h, scene.glass);
        }
        const fr = Frame{
            .output = output,
            .scene = scene,
            .lookup = lookup,
            .target_fbo = target_fbo,
            .phys_w = phys_w,
            .phys_h = phys_h,
            .logical_w = logical_w,
            .logical_h = logical_h,
            .scale = scale,
            .skip = skip,
        };

        // What this frame must repaint: the scene's damage, the cursor's old
        // and new places (renderOutput), every live glass blur that must be
        // rebuilt, and what this buffer missed since it was last shown (the
        // damage ring).
        var plan: GlassPlan = .{};
        self.planGlass(&plan, fr);
        const clip = self.repaintClip(output, buf, scene, phys_w, phys_h);
        scene.perf.repaint_px += @intCast(@as(i64, clip.region.intersect(clip.output).w) * clip.region.intersect(clip.output).h);

        self.timer.begin();
        self.drawFrame(fr, &plan, clip);
        self.timer.end();
        scene.perf.acquire_waits += self.fence.take();

        if (self.damage_check) self.checkDamage(fr, clip);

        // Optional pixel hash & screenshot readback (for headless E2E & native Shift+Print).
        if (self.pending_screenshot_len > 0) {
            self.captureGlesPpm(phys_w, phys_h, self.pending_screenshot_path[0..self.pending_screenshot_len]);
            self.pending_screenshot_len = 0;
        }

        c.glDisable(c.GL_SCISSOR_TEST);
        c.glFlush();
        c.wlr_output_state_set_buffer(state, buf);
        applyDamageToOutputState(state, scene, phys_w, phys_h);
        markTextured(output, scene, scale, lookup);
        if (layer) |ls| {
            c.wlr_output_state_set_layers(state, ls, 1);
            if (ls.buffer != null) {
                if (!c.wlr_output_test_state(output, state)) return .rejected;
                if (skip) |s| c.wlr_presentation_surface_scanned_out_on_output(s, output);
                if (!commitConsumed(output, state, scene)) return .failed;
                return if (layerShown(ls)) .ok else .dropped;
            }
        }
        return if (commitConsumed(output, state, scene)) .ok else .failed;
    }

    /// Commit STATE with the scene's damage consumed first. wlroots runs
    /// listeners inside the commit, and damage they add (a layout flip, a
    /// layer or popup commit) belongs to the next frame: cleared after the
    /// commit, it was lost and that frame repainted too little. A failed
    /// commit leaves the next attempt a full redraw.
    fn commitConsumed(output: *c.wlr_output, state: *c.wlr_output_state, scene: *scene_mod.Scene) bool {
        scene.clearDamage();
        if (c.wlr_output_commit_state(output, state)) return true;
        scene.markFullDamage();
        return false;
    }

    /// Rotate the damage ring for BUF and return the region to repaint.
    fn repaintClip(self: *GpuRenderer, output: *c.wlr_output, buf: *c.wlr_buffer, scene: *scene_mod.Scene, phys_w: i32, phys_h: i32) Clip {
        const out_box = Box{ .w = phys_w, .h = phys_h };
        if (!self.ring_ready) {
            c.wlr_damage_ring_init(&self.ring);
            self.ring_ready = true;
        }
        // Another output, a new size or a frame that did not draw into the
        // swapchain (direct scanout): every buffer is stale.
        if (self.ring_output != output or self.ring_w != phys_w or self.ring_h != phys_h or self.ring_stale) {
            self.ring_output = output;
            self.ring_w = phys_w;
            self.ring_h = phys_h;
            self.ring_stale = false;
            scene.markFullDamage();
        }
        if (scene.full_damage) {
            c.wlr_damage_ring_add_whole(&self.ring);
        } else if (scene.damage.w > 0 and scene.damage.h > 0) {
            const d = Box{ .x = scene.damage.x, .y = scene.damage.y, .w = scene.damage.w, .h = scene.damage.h };
            const b = d.intersect(out_box);
            if (!b.empty()) c.wlr_damage_ring_add_box(&self.ring, &c.wlr_box{ .x = b.x, .y = b.y, .width = b.w, .height = b.h });
        }
        var reg: c.pixman_region32_t = undefined;
        c.pixman_region32_init(&reg);
        defer c.pixman_region32_fini(&reg);
        c.wlr_damage_ring_rotate_buffer(&self.ring, buf, &reg);
        // One scissor around it all; add_whole's huge box clamps to the output.
        const ext = c.pixman_region32_extents(&reg);
        const region = if (c.pixman_region32_not_empty(&reg) != 0) clampBox(ext.*, out_box) else Box{};
        return .{ .region = region, .output = out_box };
    }

    fn clampBox(ext: c.pixman_box32_t, out: Box) Box {
        const x0 = std.math.clamp(ext.x1, out.x, out.x + out.w);
        const y0 = std.math.clamp(ext.y1, out.y, out.y + out.h);
        const x1 = std.math.clamp(ext.x2, x0, out.x + out.w);
        const y1 = std.math.clamp(ext.y2, y0, out.y + out.h);
        return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    }

    /// Damage the software cursor's old and new places when it moved or
    /// changed: it draws over everything, so no glass blur cares.
    fn trackCursor(self: *GpuRenderer, output: *c.wlr_output, scene: *scene_mod.Scene) void {
        var now: [cursor_slots]CursorMark = @splat(.{});
        var n: usize = 0;
        var link: ?*c.wl_list = output.cursors.next;
        var guard: usize = 0;
        while (link != null and link.? != &output.cursors and guard < 16) : (guard += 1) {
            const oc: *c.wlr_output_cursor = @fieldParentPtr("link", link.?);
            link = link.?.next;
            if (!oc.enabled or !oc.visible or oc == output.hardware_cursor) continue;
            const tex = oc.texture orelse continue;
            if (oc.width == 0 or oc.height == 0 or n == now.len) continue;
            const cx: f32 = @floatCast(oc.x - @as(f64, @floatFromInt(oc.hotspot_x)));
            const cy: f32 = @floatCast(oc.y - @as(f64, @floatFromInt(oc.hotspot_y)));
            now[n] = .{ .box = Box.around(cx, cy, @floatFromInt(oc.width), @floatFromInt(oc.height)), .tex = @intFromPtr(tex) };
            n += 1;
        }
        var same = n == self.cursor_n;
        if (same) {
            for (now[0..n], self.cursor_marks[0..n]) |a, b| {
                if (!std.meta.eql(a, b)) same = false;
            }
        }
        if (!same) {
            for (self.cursor_marks[0..self.cursor_n]) |m| scene.addTopDamage(toRect(m.box));
            for (now[0..n]) |m| scene.addTopDamage(toRect(m.box));
        }
        self.cursor_marks = now;
        self.cursor_n = n;
    }

    /// Find every glass element of the frame, in draw order, and decide which
    /// live blurs must be rebuilt; their boxes join the frame's damage.
    fn planGlass(self: *GpuRenderer, plan: *GlassPlan, fr: Frame) void {
        const scene = fr.scene;
        plan.len = 0;
        if (!scene.glass_enabled or !self.glass.ensure()) return;
        self.glass.beginFrame();
        const scale = fr.scale;
        const out_box = Box{ .w = fr.phys_w, .h = fr.phys_h };
        const radius = scene.corner_radius * scale;

        for (scene.active_wins[0..scene.active_len]) |pw| {
            if (!scene.glassy(pw)) continue;
            const r = drawnBox(pw, scale);
            // Tiled windows only have the wallpaper behind them.
            plan.add(self, scene, .{ .key = pw.win_id, .rect = r, .radius = pw.radius * scale, .prm = pw.glass_over.apply(scene.glass), .opacity = pw.opacity, .live = pw.floating }, out_box, scale);
        }
        for (self.snaps.slots) |s| {
            if (s.active and s.kind == .close_ghost and s.glass) plan.needs_bg = true;
        }

        var popups: PopupList = .{};
        popups.collect(scene, scale, fr.lookup, fr.phys_w, fr.phys_h);
        for (popups.items[0..popups.len]) |pd| {
            const g = pd.glass orelse continue;
            plan.add(self, scene, .{ .key = @intFromPtr(pd.surf), .rect = g, .radius = radius, .prm = scene.glass, .opacity = pd.opacity, .live = true }, out_box, scale);
        }

        if (scene.blur_enabled) {
            for (scene.ui_tree.quads[0..scene.ui_tree.quads_len], 0..) |q, i| {
                if (!q.blur or q.opacity <= 0.001) continue;
                const r = Box.around(q.x * scale, q.y * scale, q.w * scale, q.h * scale);
                // A card over nothing but the wallpaper (the greeter's) reads
                // the wallpaper blur for free.
                const over = plan.coversAny(r) or windowsMeet(scene, r, scale) or popupsMeet(&popups, r);
                plan.add(self, scene, .{ .key = uiCardKey(scene, q, i), .rect = r, .radius = q.radius * scale, .prm = q.glass.apply(scene.glass), .opacity = q.opacity, .live = over, .card = true }, out_box, scale);
            }
        }
        plan.spill(scene);
    }

    /// Cut out of BARE the opaque interiors of the tiled glass windows this
    /// frame draws: drawBackdrop paints them without blending. Only where no
    /// live blur drawn before them reads the framebuffer there.
    fn cutOpaqueGlass(self: *GpuRenderer, bare: *clip_mod.Boxes, fr: Frame, plan: *const GlassPlan) void {
        for (plan.els[0..plan.len], 0..) |e, i| {
            if (e.live or e.card or e.opacity < 0.999) continue;
            if (!self.windowDrawable(fr, e.key)) continue;
            const b = @min(glass_mod.Glass.bandWidth(e.prm, fr.scale, e.radius), @divTrunc(@min(e.rect.w, e.rect.h), 2));
            const inner = Box{ .x = e.rect.x + b, .y = e.rect.y + b, .w = e.rect.w - 2 * b, .h = e.rect.h - 2 * b };
            var read = false;
            for (plan.els[0..i]) |o| {
                if (o.live and !o.box.intersect(inner).empty()) read = true;
            }
            if (!read) bare.subtract(inner);
        }
    }

    /// True when window ID's buffer may be translucent (an ARGB buffer), so
    /// what lies behind it shows even where it covers everything.
    fn windowHasAlpha(self: *GpuRenderer, fr: Frame, id: u64) bool {
        if (self.sgtg2.snapshotFor(id)) |v2| {
            return (v2.res.meta.flags & sgtg2.FLAG_OPAQUE) == 0;
        }
        if (self.termgrid.snapshotFor(@intCast(id))) |gsnap| {
            return !gsnap.isOpaque();
        }
        const surf = fr.lookup.get_surface(fr.lookup.ctx, id) orelse return true;
        const tex = c.wlr_surface_get_texture(surf) orelse return true;
        if (!c.wlr_texture_is_gles2(tex)) return true;
        var attribs: c.wlr_gles2_texture_attribs = undefined;
        c.wlr_gles2_texture_get_attribs(tex, &attribs);
        return attribs.has_alpha;
    }

    /// True when drawFrame draws window ID (and so its glass).
    fn windowDrawable(self: *GpuRenderer, fr: Frame, id: u64) bool {
        if (self.sgtg2.hasReadySurface(id)) return true;
        if (self.termgrid.hasReadyGrid(@intCast(id))) return true;
        const surf = fr.lookup.get_surface(fr.lookup.ctx, id) orelse return false;
        const tex = c.wlr_surface_get_texture(surf) orelse return false;
        return c.wlr_texture_is_gles2(tex);
    }

    fn windowsMeet(scene: *const scene_mod.Scene, r: Box, scale: f32) bool {
        for (scene.active_wins[0..scene.active_len]) |pw| {
            const wb = drawnBox(pw, scale);
            if (!wb.intersect(r).empty()) return true;
        }
        return false;
    }

    fn popupsMeet(popups: *const PopupList, r: Box) bool {
        for (popups.items[0..popups.len]) |pd| {
            if (!Box.around(pd.rect.x, pd.rect.y, pd.rect.w, pd.rect.h).intersect(r).empty()) return true;
        }
        return false;
    }

    /// Draw the frame inside CLIP: wallpaper, windows, popups and layers,
    /// segel's cards, text and cursor, with glass where PLAN says.
    fn drawFrame(self: *GpuRenderer, fr: Frame, plan: *GlassPlan, clip: Clip) void {
        const scene = fr.scene;
        const scale = fr.scale;
        const phys_w = fr.phys_w;
        const phys_h = fr.phys_h;
        const fw: f32 = @floatFromInt(phys_w);
        const fh: f32 = @floatFromInt(phys_h);
        const wp = scene_mod.coverRect(self.wp_w, self.wp_h, fw, fh);
        const wp_arr = [4]f32{ wp.x, wp.y, wp.w, wp.h };

        // The wallpaper blur first: switching targets mid-pass costs AGX a
        // tile flush.
        if (plan.needs_bg) {
            self.bindQuadVbo();
            if (self.glass.prepareBackground(phys_w, phys_h, self.wp_tex, wp_arr, clear_rgb, scene.glass.levels)) {
                scene.perf.glass_bg_builds += 1;
            }
        }

        c.glBindFramebuffer(c.GL_FRAMEBUFFER, fr.target_fbo);
        c.glViewport(0, 0, phys_w, phys_h);
        c.glDisable(c.GL_DEPTH_TEST);
        c.glDisable(c.GL_CULL_FACE);
        c.glEnable(c.GL_BLEND);
        c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
        clip.apply();
        if (clip.region.intersect(clip.output).empty()) return;

        // wlroots swapchain FBO row 0 is the top scanline (DRM/Wayland top-down),
        // so NDC y = -1 maps to y = 0 (top) and NDC y = +1 maps to y = H (bottom).
        const proj = [4]f32{ 2.0 / fw, 2.0 / fh, -1.0, -1.0 };
        self.bindQuadVbo();

        // Background / wallpaper (skipped when opaque windows occlude 100%),
        // and not under opaque tiled glass, which paints the wallpaper's blur
        // over it: a whole layer of fill saved on every glass frame.
        const occluder = scene.backgroundOccluder(fr.logical_w, fr.logical_h);
        if (occluder == null or self.windowHasAlpha(fr, occluder.?)) {
            var bare = clip_mod.Boxes.of(clip.region.intersect(clip.output));
            self.cutOpaqueGlass(&bare, fr, plan);
            c.glClearColor(clear_rgb[0], clear_rgb[1], clear_rgb[2], 1.0); // Catppuccin Mocha crust #11111b
            for (clip_mod.live(&bare)) |b| {
                if (!clip.narrow(b)) continue;
                c.glClear(c.GL_COLOR_BUFFER_BIT);
                // Under a translucent window covering the screen (fullscreen,
                // never glass) only the plain backdrop: as it looks scanned
                // out (DCP planes ignore alpha), and text stays readable.
                if (self.wp_tex != 0 and occluder == null) {
                    // Covered, not stretched: the image keeps its shape and the
                    // overflow falls outside the viewport.
                    self.drawTexturedQuad(&self.p_win2d, c.GL_TEXTURE_2D, self.wp_tex, proj, wp.x, wp.y, wp.w, wp.h, 0, 0, .{}, 1.0, false);
                }
            }
            clip.apply();
        }

        // Closing window ghosts drawn UNDERNEATH active_wins so expanding
        // neighbors glide cleanly over them (zero wallpaper hole on close).
        for (self.snaps.slots) |s| {
            if (!s.active or s.kind != .close_ghost or s.tex == 0) continue;
            const k = scene_mod.easeOut(s.t);
            const alpha = (1.0 - k) * s.opacity;
            if (alpha <= 0.001) continue;
            const sc: f32 = 1.0 - 0.06 * k;
            const gw = s.rect.w * sc;
            const gh = s.rect.h * sc;
            const gx = s.rect.x + (s.rect.w - gw) * 0.5;
            const gy = s.rect.y + (s.rect.h - gh) * 0.5;
            const gbox = Box{
                .x = scene_mod.toPhysical(gx, scale),
                .y = scene_mod.toPhysical(gy, scale),
                .w = scene_mod.toPhysical(gw, scale),
                .h = scene_mod.toPhysical(gh, scale),
            };
            const pradius = s.radius * scale * sc;
            if (s.glass and scene.glass_enabled and plan.needs_bg) {
                const bg_src = self.glass.bgSource(phys_w, phys_h, self.wp_tex, wp_arr);
                const prm = s.glass_over.apply(scene.glass);
                self.glass.drawBackdrop(bg_src, clip, phys_w, phys_h, gbox, pradius, alpha, prm, scale);
                self.bindQuadVbo();
            }
            self.drawTexturedQuad(&self.p_win2d, c.GL_TEXTURE_2D, s.tex, proj, @floatFromInt(gbox.x), @floatFromInt(gbox.y), @floatFromInt(gbox.w), @floatFromInt(gbox.h), pradius, 0, .{}, alpha, s.has_alpha);
            if (s.glass and scene.glass_enabled and plan.needs_bg) {
                const bg_src = self.glass.bgSource(phys_w, phys_h, self.wp_tex, wp_arr);
                const prm = s.glass_over.apply(scene.glass);
                self.glass.drawRim(bg_src, clip, phys_w, phys_h, gbox, pradius, alpha, prm, scale);
                self.bindQuadVbo();
            }
        }

        // Upload any newly attached SGTG v2 GPU image textures once per frame.
        self.sgtg2.uploadPendingImages();

        // Visible Wayland windows with analytical SDF rounded corners + 1px borders.
        for (scene.active_wins[0..scene.active_len]) |pw| {
            const db = drawnBox(pw, scale);
            const px: f32 = @floatFromInt(db.x);
            const py: f32 = @floatFromInt(db.y);
            const pwidth: f32 = @floatFromInt(db.w);
            const pheight: f32 = @floatFromInt(db.h);
            const pradius: f32 = if (pw.fullscreen) 0.0 else pw.radius * scale;
            const pborder: f32 = pw.border_w * scale;

            // SGTG v2 typed shared-memory scene/grid surface path (kaj, tern, skal).
            if (self.sgtg2.snapshotFor(pw.win_id)) |v2| {
                if (self.snaps.findResizeMorph(pw.win_id)) |msnap| {
                    msnap.new_ready = true;
                    msnap.active = false;
                    msnap.kind = .none;
                }
                self.audit.grid_frames += 1;
                self.audit.sgtg2_frames += 1;
                const glass_src = self.glassSource(fr, plan, pw.win_id, clip);
                if (glass_src) |gs| self.glass.drawBackdrop(gs.src, clip, phys_w, phys_h, gs.el.rect, gs.el.radius, gs.el.opacity, gs.el.prm, scale);
                if (glass_src != null) self.bindQuadVbo();
                self.drawTermGridV2(proj, px, py, pwidth, pheight, pradius, pborder, pw.border_col, pw.opacity, v2);
                if (glass_src) |gs| {
                    self.glass.drawRim(gs.src, clip, phys_w, phys_h, gs.el.rect, gs.el.radius, gs.el.opacity, gs.el.prm, scale);
                    self.bindQuadVbo();
                }
                continue;
            }

            // Compositor-direct AGX GPU cell-grid path (SGTG v1): renders directly
            // from brygga-panes' lock-free shared-memory grid with zero dma-bufs
            // and 0ms instant resume. Falls through cleanly when HAS_IMAGES is set.
            if (self.termgrid.snapshotFor(@intCast(pw.win_id))) |gsnap| {
                if (self.snaps.findResizeMorph(pw.win_id)) |msnap| {
                    msnap.new_ready = true;
                    msnap.active = false;
                    msnap.kind = .none;
                }
                self.audit.grid_frames += 1;
                const glass_src = self.glassSource(fr, plan, pw.win_id, clip);
                if (glass_src) |gs| self.glass.drawBackdrop(gs.src, clip, phys_w, phys_h, gs.el.rect, gs.el.radius, gs.el.opacity, gs.el.prm, scale);
                if (glass_src != null) self.bindQuadVbo();
                self.drawTermGrid(proj, px, py, pwidth, pheight, pradius, pborder, pw.border_col, pw.opacity, gsnap);
                if (glass_src) |gs| {
                    self.glass.drawRim(gs.src, clip, phys_w, phys_h, gs.el.rect, gs.el.radius, gs.el.opacity, gs.el.prm, scale);
                    self.bindQuadVbo();
                }
                continue;
            }

            const surf = fr.lookup.get_surface(fr.lookup.ctx, pw.win_id) orelse continue;
            const tex = c.wlr_surface_get_texture(surf) orelse continue;
            if (!c.wlr_texture_is_gles2(tex)) continue;
            self.fence.before(surf);
            var attribs: c.wlr_gles2_texture_attribs = undefined;
            c.wlr_gles2_texture_get_attribs(tex, &attribs);

            const prog = if (attribs.target == c.GL_TEXTURE_EXTERNAL_OES and self.p_winext.prog != 0)
                &self.p_winext
            else
                &self.p_win2d;

            // A window whose buffer is not exactly its slot (it has not drawn its
            // new size yet, or it draws its own shadow around its window
            // geometry) shows at its own size, its geometry at the slot's corner,
            // clipped to the slot over a plain backdrop: never stretched.
            const pl = surfacePlacement(surf, pw, px, py, pwidth, pheight, scale);
            const slot = Box.around(px, py, pwidth, pheight);

            // The glass goes under the window (and its subsurfaces), at its slot.
            const glass_src = self.glassSource(fr, plan, pw.win_id, clip);
            if (glass_src) |gs| self.glass.drawBackdrop(gs.src, clip, phys_w, phys_h, gs.el.rect, gs.el.radius, gs.el.opacity, gs.el.prm, scale);
            if (glass_src != null) self.bindQuadVbo();

            // Dual-texture 1:1 crossfade resize morph: both old snapshot and new
            // buffer sample at exact 1:1 physical pixels anchored top-left inside
            // the gliding rounded rect — zero text stretching and zero lag_backdrop gap.
            var src: c.wlr_fbox = undefined;
            c.wlr_surface_get_buffer_source_box(surf, &src);
            const uv = scene_mod.sourceUv(src.x, src.y, src.width, src.height, surf.*.current.buffer_width, surf.*.current.buffer_height);
            const tree = SurfaceTree.of(surf);

            if (self.snaps.findResizeMorph(pw.win_id)) |msnap| morph_blk: {
                if (msnap.tex == 0 or tree.len > 0) break :morph_blk;
                const mprog = if (attribs.target == c.GL_TEXTURE_EXTERNAL_OES and self.p_morphext.prog != 0)
                    &self.p_morphext
                else
                    &self.p_morph2d;
                if (mprog.prog == 0) break :morph_blk;
                if (!pl.backdrop and !pl.clip) msnap.new_ready = true;
                const mix_w: f32 = if (msnap.new_ready) scene_mod.easeOut(msnap.t) else 0.0;
                const new_pw: f32 = @floatFromInt(scene_mod.toPhysical(@floatFromInt(@max(surf.*.current.width, 1)), scale));
                const new_ph: f32 = @floatFromInt(scene_mod.toPhysical(@floatFromInt(@max(surf.*.current.height, 1)), scale));
                self.drawMorphQuad(
                    mprog,
                    attribs.target,
                    attribs.tex,
                    msnap.tex,
                    proj,
                    px,
                    py,
                    pwidth,
                    pheight,
                    @floatFromInt(msnap.cap_w),
                    @floatFromInt(msnap.cap_h),
                    new_pw,
                    new_ph,
                    mix_w,
                    pradius,
                    pborder,
                    pw.border_col,
                    pw.opacity,
                    attribs.has_alpha,
                    uv,
                );
                if (glass_src) |gs| {
                    self.glass.drawRim(gs.src, clip, phys_w, phys_h, gs.el.rect, gs.el.radius, gs.el.opacity, gs.el.prm, scale);
                    self.bindQuadVbo();
                }
                continue;
            }

            if (pl.clip) {
                if (pl.backdrop and glass_src == null) {
                    self.drawUiQuad(proj, px, py, pwidth, pheight, 0, pradius, 0, lag_backdrop, .{}, 0);
                    self.bindQuadVbo();
                }
                if (!clip.narrow(slot)) continue;
            }

            for (tree.underneath()) |it| {
                if (it.surf != fr.skip) self.drawSurfaceRect(proj, it.surf, subRect(it, pl.x, pl.y, scale), pw.opacity);
            }
            self.drawTexturedQuadUv(prog, attribs.target, attribs.tex, proj, pl.x, pl.y, pl.w, pl.h, pradius, pborder, pw.border_col, pw.opacity, attribs.has_alpha, uv);
            for (tree.over()) |it| {
                if (it.surf != fr.skip) self.drawSurfaceRect(proj, it.surf, subRect(it, pl.x, pl.y, scale), pw.opacity);
            }
            if (pl.clip) clip.apply();
            if (glass_src) |gs| {
                self.glass.drawRim(gs.src, clip, phys_w, phys_h, gs.el.rect, gs.el.radius, gs.el.opacity, gs.el.prm, scale);
                self.bindQuadVbo();
            }
        }

        // Disjoint tab / workspace switch crossfade ghosts drawn OVER active_wins
        // (and under the tab bar / popups) for exact linear mix(old, new, k).
        // Skip while a layout barrier is still pending (active_wins still holds
        // the outgoing window itself, so drawing its ghost over it double-blends).
        for (self.snaps.slots) |s| {
            if (!s.active or s.kind != .fade_ghost or s.tex == 0) continue;
            if (s.hold_until_flip and scene.has_pending) continue;
            const k = scene_mod.easeOut(s.t);
            const alpha = (1.0 - k) * s.opacity;
            if (alpha <= 0.001) continue;
            const gbox = Box{
                .x = scene_mod.toPhysical(s.rect.x, scale),
                .y = scene_mod.toPhysical(s.rect.y, scale),
                .w = scene_mod.toPhysical(s.rect.w, scale),
                .h = scene_mod.toPhysical(s.rect.h, scale),
            };
            self.drawTexturedQuad(&self.p_win2d, c.GL_TEXTURE_2D, s.tex, proj, @floatFromInt(gbox.x), @floatFromInt(gbox.y), @floatFromInt(gbox.w), @floatFromInt(gbox.h), s.radius * scale, 0, .{}, alpha, s.has_alpha);
        }

        // Popups (menus, dropdowns) over every window, square and unclipped,
        // then the layer surfaces; glass under those of glass windows.
        var popups: PopupList = .{};
        popups.collect(scene, scale, fr.lookup, phys_w, phys_h);
        for (popups.items[0..popups.len]) |pd| {
            const glass_src = if (pd.glass != null) self.glassSource(fr, plan, @intFromPtr(pd.surf), clip) else null;
            if (glass_src) |gs| {
                self.glass.drawBackdrop(gs.src, clip, phys_w, phys_h, gs.el.rect, gs.el.radius, gs.el.opacity, gs.el.prm, scale);
                self.bindQuadVbo();
            }
            self.drawSurfaceRect(proj, pd.surf, pd.rect, pd.opacity);
            if (glass_src) |gs| {
                self.glass.drawRim(gs.src, clip, phys_w, phys_h, gs.el.rect, gs.el.radius, gs.el.opacity, gs.el.prm, scale);
                self.bindQuadVbo();
            }
        }

        // Built-in UI quads (tab bars, toasts, OSD, launcher, which-key, hints);
        // the cards that ask for :blur sit on glass.
        for (scene.ui_tree.quads[0..scene.ui_tree.quads_len], 0..) |q, i| {
            if (q.opacity <= 0.001) continue;
            const px: f32 = q.x * scale;
            const py: f32 = q.y * scale;
            const pwidth: f32 = q.w * scale;
            const pheight: f32 = q.h * scale;
            const pradius: f32 = q.radius * scale;
            const sigma = q.shadow_sigma * scale;
            const pad = if (sigma > 0.5) sigma * 2.5 else 0.0;
            const glass_src = if (q.blur) self.glassSource(fr, plan, uiCardKey(scene, q, i), clip) else null;
            if (glass_src) |gs| {
                // The shadow first, then the glass over it, then the fill.
                if (sigma > 0.5) self.drawUiQuad(proj, px - pad, py - pad, pwidth + pad * 2.0, pheight + pad * 2.0, pad, pradius, 0, .{}, .{}, sigma);
                self.bindQuadVbo();
                self.glass.drawBackdrop(gs.src, clip, phys_w, phys_h, gs.el.rect, gs.el.radius, gs.el.opacity, gs.el.prm, scale);
                self.bindQuadVbo();
                self.drawUiQuad(proj, px, py, pwidth, pheight, 0, pradius, q.border_w * scale, q.fill, q.border, 0);
                self.glass.drawRim(gs.src, clip, phys_w, phys_h, gs.el.rect, gs.el.radius, gs.el.opacity, gs.el.prm, scale);
                self.bindQuadVbo();
                continue;
            }
            self.drawUiQuad(proj, px - pad, py - pad, pwidth + pad * 2.0, pheight + pad * 2.0, pad, pradius, q.border_w * scale, q.fill, q.border, sigma);
        }

        // Built-in FreeType glyph atlas text runs.
        self.drawUiTextRuns(scene, proj, scale);

        // Compositor-internal frame-audit oracle (zero overhead when disabled).
        if (self.audit.enabled) {
            self.audit.recordSceneFrame(scene, self.activeGhostArea(), fr.logical_w, fr.logical_h, @intCast(@divTrunc(sys.nanoTimestamp(), 1_000_000)));
            for (scene.active_wins[0..scene.active_len]) |pw| {
                if (self.audit.isNewlyVisible(pw.win_id) and (self.termgrid.isKnownSlot(@intCast(pw.win_id)) or self.sgtg2.hasReadySurface(pw.win_id))) {
                    self.auditPanePixelsGles(drawnBox(pw, scale), phys_w, phys_h);
                }
            }
            self.audit.commitVisibleIds(scene.active_wins[0..scene.active_len]);
        }

        // Software cursors (required on Apple Silicon DCP which has no hardware cursor plane).
        self.drawSoftwareCursors(fr.output, proj);
    }

    /// The glass to draw under element KEY this frame, building its live blur
    /// when the plan says so; null for no glass.
    fn glassSource(self: *GpuRenderer, fr: Frame, plan: *GlassPlan, key: u64, clip: Clip) ?struct { el: GlassEl, src: glass_mod.Source } {
        const el = plan.find(key) orelse return null;
        if (!el.live) {
            return .{ .el = el.*, .src = self.glass.bgSource(fr.phys_w, fr.phys_h, self.wp_tex, wpArr(self, fr)) };
        }
        const perf = &fr.scene.perf;
        var live: *glass_mod.Live = undefined;
        if (el.rebuild) {
            live = self.glass.buildLive(key, fr.target_fbo, fr.phys_w, fr.phys_h, el.box, fr.scene.glass.levels);
            el.rebuild = false;
            if (el.card) perf.blur_passes_run += 1 else perf.glass_live_builds += 1;
        } else {
            // planGlass kept it: nothing under its box changed.
            live = self.glass.liveFor(key, el.box) orelse return null;
            if (el.card) perf.blur_passes_skipped += 1 else perf.glass_live_reused += 1;
        }
        clip.apply();
        self.bindQuadVbo();
        return .{ .el = el.*, .src = glass_mod.Glass.liveSource(live) };
    }

    fn wpArr(self: *const GpuRenderer, fr: Frame) [4]f32 {
        const wp = scene_mod.coverRect(self.wp_w, self.wp_h, @floatFromInt(fr.phys_w), @floatFromInt(fr.phys_h));
        return .{ wp.x, wp.y, wp.w, wp.h };
    }

    /// The damage check (set-damage-check!): read the frame just drawn inside
    /// CLIP, draw it again whole with every glass blur rebuilt, and count the
    /// pixels that differ. A damage-limited frame must equal a full redraw.
    fn checkDamage(self: *GpuRenderer, fr: Frame, clip: Clip) void {
        const n: usize = @intCast(@as(i64, fr.phys_w) * fr.phys_h * 4);
        if (self.check_buf.len != n * 2) {
            if (self.check_buf.len > 0) std.heap.page_allocator.free(self.check_buf);
            self.check_buf = std.heap.page_allocator.alloc(u8, n * 2) catch {
                self.check_buf = &.{};
                return;
            };
        }
        const a = self.check_buf[0..n];
        const b = self.check_buf[n .. n * 2];
        c.glDisable(c.GL_SCISSOR_TEST);
        c.glReadPixels(0, 0, fr.phys_w, fr.phys_h, c.GL_RGBA, c.GL_UNSIGNED_BYTE, a.ptr);

        self.glass.invalidateAll();
        var plan: GlassPlan = .{};
        fr.scene.markFullDamage();
        self.planGlass(&plan, fr);
        const whole = Clip{ .region = clip.output, .output = clip.output };
        self.drawFrame(fr, &plan, whole);
        c.glDisable(c.GL_SCISSOR_TEST);
        c.glReadPixels(0, 0, fr.phys_w, fr.phys_h, c.GL_RGBA, c.GL_UNSIGNED_BYTE, b.ptr);

        var diff: u64 = 0;
        var i: usize = 0;
        while (i < n) : (i += 4) {
            if (!std.mem.eql(u8, a[i .. i + 3], b[i .. i + 3])) diff += 1;
        }
        const perf = &fr.scene.perf;
        perf.damage_checked += 1;
        if (diff > 0) {
            perf.damage_mismatch_frames += 1;
            perf.damage_mismatch_px_max = @max(perf.damage_mismatch_px_max, diff);
            if (sys.getenv("SEGEL_DAMAGE_DUMP")) |dir| {
                var pbuf: [256]u8 = undefined;
                const pa = std.fmt.bufPrint(&pbuf, "{s}/mismatch-{d}-partial.ppm", .{ dir, perf.damage_mismatch_frames }) catch return;
                writePpm(pa, a, fr.phys_w, fr.phys_h);
                const pb = std.fmt.bufPrint(&pbuf, "{s}/mismatch-{d}-full.ppm", .{ dir, perf.damage_mismatch_frames }) catch return;
                writePpm(pb, b, fr.phys_w, fr.phys_h);
            }
        }
    }

    fn drawTexturedQuad(
        self: *GpuRenderer,
        p: *const QuadProg,
        target: c.GLenum,
        tex: c.GLuint,
        proj: [4]f32,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        radius: f32,
        border_w: f32,
        border_col: ui.Color,
        opacity: f32,
        has_alpha: bool,
    ) void {
        self.drawTexturedQuadUv(p, target, tex, proj, x, y, w, h, radius, border_w, border_col, opacity, has_alpha, .{ 0, 0, 1, 1 });
    }

    /// Draw SURF's buffer square at physical RECT (a popup, a subsurface).
    fn drawSurfaceRect(self: *GpuRenderer, proj: [4]f32, surf: *c.wlr_surface, rect: scene_mod.FRect, opacity: f32) void {
        const tex = c.wlr_surface_get_texture(surf) orelse return;
        if (!c.wlr_texture_is_gles2(tex)) return;
        self.fence.before(surf);
        var attribs: c.wlr_gles2_texture_attribs = undefined;
        c.wlr_gles2_texture_get_attribs(tex, &attribs);
        const prog = if (attribs.target == c.GL_TEXTURE_EXTERNAL_OES and self.p_winext.prog != 0)
            &self.p_winext
        else
            &self.p_win2d;
        var src: c.wlr_fbox = undefined;
        c.wlr_surface_get_buffer_source_box(surf, &src);
        const uv = scene_mod.sourceUv(src.x, src.y, src.width, src.height, surf.*.current.buffer_width, surf.*.current.buffer_height);
        self.drawTexturedQuadUv(prog, attribs.target, attribs.tex, proj, rect.x, rect.y, rect.w, rect.h, 0, 0, .{}, opacity, attribs.has_alpha, uv);
    }

    /// drawTexturedQuad showing only the part UV (u0, v0, du, dv) of the texture.
    fn drawTexturedQuadUv(
        self: *GpuRenderer,
        p: *const QuadProg,
        target: c.GLenum,
        tex: c.GLuint,
        proj: [4]f32,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        radius: f32,
        border_w: f32,
        border_col: ui.Color,
        opacity: f32,
        has_alpha: bool,
        uv: [4]f32,
    ) void {
        _ = self;
        if (p.prog == 0 or w <= 0 or h <= 0) return;
        c.glUseProgram(p.prog);
        c.glUniform4fv(p.u_proj, 1, &proj);
        c.glUniform4f(p.u_rect, x, y, w, h);
        c.glUniform4f(p.u_uv, uv[0], uv[1], uv[2], uv[3]);
        c.glUniform2f(p.u_size, w, h);
        c.glUniform1f(p.u_radius, radius);
        c.glUniform1f(p.u_border_w, border_w);
        c.glUniform4f(p.u_border_col, border_col.r, border_col.g, border_col.b, border_col.a);
        c.glUniform1f(p.u_opacity, opacity);
        c.glUniform1f(p.u_has_alpha, if (has_alpha) 1.0 else 0.0);
        c.glActiveTexture(c.GL_TEXTURE0);
        c.glBindTexture(target, tex);
        c.glTexParameteri(target, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
        c.glTexParameteri(target, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
        c.glTexParameteri(target, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
        c.glTexParameteri(target, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
        c.glUniform1i(p.u_tex, 0);
        c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
    }

    /// Dual-texture 1:1 physical-pixel crossfade morph inside the gliding SDF
    /// rounded rect: old_tex and new_tex both sample anchored top-left at 1:1
    /// resolution, eliminating text stretching and lag_backdrop flashes.
    fn drawMorphQuad(
        self: *GpuRenderer,
        p: *const QuadProg,
        target: c.GLenum,
        new_tex: c.GLuint,
        old_tex: c.GLuint,
        proj: [4]f32,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        old_w: f32,
        old_h: f32,
        new_w: f32,
        new_h: f32,
        mix_w: f32,
        radius: f32,
        border_w: f32,
        border_col: ui.Color,
        opacity: f32,
        has_alpha: bool,
        uv: [4]f32,
    ) void {
        _ = self;
        if (p.prog == 0 or w <= 0 or h <= 0) return;
        c.glUseProgram(p.prog);
        c.glUniform4fv(p.u_proj, 1, &proj);
        c.glUniform4f(p.u_rect, x, y, w, h);
        c.glUniform4f(p.u_uv, uv[0], uv[1], uv[2], uv[3]);
        c.glUniform2f(p.u_size, w, h);
        c.glUniform2f(p.u_old_size, @max(old_w, 1.0), @max(old_h, 1.0));
        c.glUniform2f(p.u_new_size, @max(new_w, 1.0), @max(new_h, 1.0));
        c.glUniform1f(p.u_mix, mix_w);
        c.glUniform1f(p.u_radius, radius);
        c.glUniform1f(p.u_border_w, border_w);
        c.glUniform4f(p.u_border_col, border_col.r, border_col.g, border_col.b, border_col.a);
        c.glUniform1f(p.u_opacity, opacity);
        c.glUniform1f(p.u_has_alpha, if (has_alpha) 1.0 else 0.0);
        c.glActiveTexture(c.GL_TEXTURE0);
        c.glBindTexture(target, new_tex);
        c.glTexParameteri(target, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
        c.glTexParameteri(target, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
        c.glTexParameteri(target, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
        c.glTexParameteri(target, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
        c.glUniform1i(p.u_tex, 0);
        c.glActiveTexture(c.GL_TEXTURE1);
        c.glBindTexture(c.GL_TEXTURE_2D, old_tex);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
        c.glUniform1i(p.u_old_tex, 1);
        c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
        c.glActiveTexture(c.GL_TEXTURE0);
    }

    /// Render a brygga-panes terminal directly on the AGX GPU from its lock-free
    /// SGTG v1 shared-memory cell grid: SDF rounded background + coalesced cell
    /// backgrounds/decorations/cursor + batched FreeType atlas glyph quads.
    fn drawTermGrid(
        self: *GpuRenderer,
        proj: [4]f32,
        px: f32,
        py: f32,
        pwidth: f32,
        pheight: f32,
        pradius: f32,
        pborder: f32,
        border_col: ui.Color,
        opacity: f32,
        snap: termgrid_mod.Snapshot,
    ) void {
        const hdr = snap.hdr;
        const bg4 = termgrid_mod.unpackRgba(hdr.bg_rgba);
        const bg_col = ui.Color{ .r = bg4[0], .g = bg4[1], .b = bg4[2], .a = bg4[3] * opacity };
        const b_col = ui.Color{ .r = border_col.r, .g = border_col.g, .b = border_col.b, .a = border_col.a * opacity };
        self.bindQuadVbo();
        self.drawUiQuad(proj, px, py, pwidth, pheight, 0.0, pradius, pborder, bg_col, b_col, 0.0);

        const ox: f32 = px + @as(f32, @floatFromInt(hdr.pad_x));
        const oy: f32 = py + @as(f32, @floatFromInt(hdr.pad_y));
        const cw: f32 = @floatFromInt(hdr.cell_w);
        const ch: f32 = @floatFromInt(hdr.cell_h);
        const cols: usize = snap.cols;
        const rows: usize = snap.rows;
        const focused = snap.isFocused();
        const cur_vis = snap.cursorVisible();
        const cur_block = cur_vis and focused and snap.cursor_style == termgrid_mod.CURSOR_BLOCK;

        // Pass 1: batched coalesced cell backgrounds, underlines, strikethroughs, cursor.
        if (self.p_term_bg.prog != 0) {
            const BG_BATCH_QUADS = 256;
            var verts: [BG_BATCH_QUADS * 6 * 6]f32 = undefined;
            var nq: usize = 0;

            const flushBg = struct {
                fn run(prog: *const QuadProg, prj: [4]f32, cx: f32, cy: f32, cw_: f32, ch_: f32, rad: f32, v: []const f32, count: usize) void {
                    if (count == 0) return;
                    c.glUseProgram(prog.prog);
                    c.glUniform4fv(prog.u_proj, 1, &prj);
                    c.glUniform4f(prog.u_clip_rect, cx, cy, cw_, ch_);
                    c.glUniform1f(prog.u_clip_radius, rad);
                    c.glBindBuffer(c.GL_ARRAY_BUFFER, 0);
                    c.glEnableVertexAttribArray(0);
                    c.glEnableVertexAttribArray(1);
                    c.glDisableVertexAttribArray(2);
                    c.glVertexAttribPointer(0, 2, c.GL_FLOAT, c.GL_FALSE, 6 * @sizeOf(f32), v.ptr);
                    c.glVertexAttribPointer(1, 4, c.GL_FLOAT, c.GL_FALSE, 6 * @sizeOf(f32), v.ptr + 2);
                    c.glDrawArrays(c.GL_TRIANGLES, 0, @intCast(count * 6));
                }
            }.run;

            const pushRect = struct {
                fn run(
                    prog: *const QuadProg,
                    prj: [4]f32,
                    clx: f32,
                    cly: f32,
                    clw: f32,
                    clh: f32,
                    rad: f32,
                    v: *[BG_BATCH_QUADS * 6 * 6]f32,
                    nq_ptr: *usize,
                    x0: f32,
                    y0: f32,
                    x1: f32,
                    y1: f32,
                    col: [4]f32,
                ) void {
                    if (x1 <= x0 or y1 <= y0 or col[3] <= 0.001) return;
                    if (nq_ptr.* >= BG_BATCH_QUADS) {
                        flushBg(prog, prj, clx, cly, clw, clh, rad, v, nq_ptr.*);
                        nq_ptr.* = 0;
                    }
                    const base = nq_ptr.* * 36;
                    const pts = [6][2]f32{
                        .{ x0, y0 }, .{ x1, y0 }, .{ x0, y1 },
                        .{ x1, y0 }, .{ x1, y1 }, .{ x0, y1 },
                    };
                    for (pts, 0..) |pt, k| {
                        const o = base + k * 6;
                        v[o + 0] = pt[0];
                        v[o + 1] = pt[1];
                        v[o + 2] = col[0];
                        v[o + 3] = col[1];
                        v[o + 4] = col[2];
                        v[o + 5] = col[3];
                    }
                    nq_ptr.* += 1;
                }
            }.run;

            var runs: [512]termgrid_mod.BgRun = undefined;
            for (0..rows) |y| {
                const row_off = y * cols;
                if (row_off + cols > snap.cells.len) break;
                const row_cells = snap.cells[row_off .. row_off + cols];
                const ry0 = oy + @as(f32, @floatFromInt(y)) * ch;
                const ry1 = ry0 + ch;
                if (ry0 > py + pheight) break;

                const nr = termgrid_mod.coalesceRowBg(row_cells, &runs);
                for (runs[0..nr]) |run| {
                    var c4 = termgrid_mod.unpackRgba(run.rgba);
                    c4[3] *= opacity;
                    pushRect(&self.p_term_bg, proj, px, py, pwidth, pheight, pradius, &verts, &nq, ox + @as(f32, @floatFromInt(run.x0)) * cw, ry0, ox + @as(f32, @floatFromInt(run.x1)) * cw, ry1, c4);
                }
                for (row_cells, 0..) |cell, x| {
                    const ul = (cell.attrs & termgrid_mod.ATTR_UNDERLINE_MASK) >> termgrid_mod.ATTR_UNDERLINE_SHIFT;
                    const st = (cell.attrs & termgrid_mod.ATTR_STRIKETHROUGH) != 0;
                    const ov = (cell.attrs & termgrid_mod.ATTR_OVERLINE) != 0;
                    if (ul == 0 and !st and !ov) continue;
                    const span: f32 = if ((cell.attrs & termgrid_mod.ATTR_WIDE) != 0) 2.0 * cw else cw;
                    const rx0 = ox + @as(f32, @floatFromInt(x)) * cw;
                    const rx1 = rx0 + span;
                    var fc = termgrid_mod.unpackRgba(cell.fg_rgba);
                    fc[3] *= opacity;
                    if (ul != 0) {
                        const uy = ry0 + @as(f32, @floatFromInt(hdr.ul_pos));
                        const ut = @max(@as(f32, @floatFromInt(hdr.ul_th)), 1.0);
                        pushRect(&self.p_term_bg, proj, px, py, pwidth, pheight, pradius, &verts, &nq, rx0, uy, rx1, uy + ut, fc);
                    }
                    if (st) {
                        const sy = ry0 + @as(f32, @floatFromInt(hdr.st_pos));
                        const st_h = @max(@as(f32, @floatFromInt(hdr.st_th)), 1.0);
                        pushRect(&self.p_term_bg, proj, px, py, pwidth, pheight, pradius, &verts, &nq, rx0, sy, rx1, sy + st_h, fc);
                    }
                    if (ov) {
                        const ot = @max(@as(f32, @floatFromInt(hdr.ul_th)), 1.0);
                        pushRect(&self.p_term_bg, proj, px, py, pwidth, pheight, pradius, &verts, &nq, rx0, ry0, rx1, ry0 + ot, fc);
                    }
                }
            }

            if (cur_vis and snap.cursor_x < @as(i32, @intCast(cols)) and snap.cursor_y < @as(i32, @intCast(rows))) {
                const cx_u: usize = @intCast(snap.cursor_x);
                const cy_u: usize = @intCast(snap.cursor_y);
                const cidx = cy_u * cols + cx_u;
                const wide_cur = cidx < snap.cells.len and (snap.cells[cidx].attrs & termgrid_mod.ATTR_WIDE) != 0;
                const cx0 = ox + @as(f32, @floatFromInt(cx_u)) * cw;
                const cx1 = cx0 + (if (wide_cur) 2.0 * cw else cw);
                const cy0 = oy + @as(f32, @floatFromInt(cy_u)) * ch;
                const cy1 = cy0 + ch;
                var cc = termgrid_mod.unpackRgba(hdr.cursor_rgba);
                cc[3] *= opacity;
                const th = @max(@as(f32, @floatFromInt(hdr.ul_th)), 1.0);
                if (cur_block) {
                    pushRect(&self.p_term_bg, proj, px, py, pwidth, pheight, pradius, &verts, &nq, cx0, cy0, cx1, cy1, cc);
                } else if (snap.cursor_style == termgrid_mod.CURSOR_BLOCK or snap.cursor_style == termgrid_mod.CURSOR_BLOCK_HOLLOW) {
                    const b = @max(th * 0.5, 1.0);
                    pushRect(&self.p_term_bg, proj, px, py, pwidth, pheight, pradius, &verts, &nq, cx0, cy0, cx1, cy0 + b, cc);
                    pushRect(&self.p_term_bg, proj, px, py, pwidth, pheight, pradius, &verts, &nq, cx0, cy1 - b, cx1, cy1, cc);
                    pushRect(&self.p_term_bg, proj, px, py, pwidth, pheight, pradius, &verts, &nq, cx0, cy0, cx0 + b, cy1, cc);
                    pushRect(&self.p_term_bg, proj, px, py, pwidth, pheight, pradius, &verts, &nq, cx1 - b, cy0, cx1, cy1, cc);
                } else if (snap.cursor_style == termgrid_mod.CURSOR_BAR) {
                    pushRect(&self.p_term_bg, proj, px, py, pwidth, pheight, pradius, &verts, &nq, cx0, cy0, cx0 + th, cy1, cc);
                } else {
                    const uy = cy0 + @as(f32, @floatFromInt(hdr.ul_pos));
                    pushRect(&self.p_term_bg, proj, px, py, pwidth, pheight, pradius, &verts, &nq, cx0, uy, cx1, uy + th, cc);
                }
            }
            flushBg(&self.p_term_bg, proj, px, py, pwidth, pheight, pradius, &verts, nq);
        }

        // Pass 2: pre-rasterize missing glyphs, upload atlas ONCE, then draw all glyphs in batched GL_TRIANGLES.
        if (self.p_term_glyph.prog != 0) {
            var has_color = false;
            const font_px: u16 = @max(hdr.font_px, 6);
            for (snap.cells) |cell| {
                if (cell.cp == 0 or cell.cp == ' ' or cell.cp == 0x10EEEE or cell.cp > 0x10FFFF) continue;
                if ((cell.attrs & termgrid_mod.ATTR_SPACER) != 0) continue;
                if (self.atlas.getGlyph(@intCast(cell.cp), font_px, (cell.attrs & termgrid_mod.ATTR_BOLD) != 0)) |g| {
                    if (g.color) has_color = true;
                }
            }
            self.atlas.syncGpu(c);

            const GL_BATCH_QUADS = 256;
            var gverts: [GL_BATCH_QUADS * 6 * 8]f32 = undefined;

            const pass_count: usize = if (has_color and self.atlas.gl_tex_color != 0) 2 else 1;
            for (0..pass_count) |pass_idx| {
                const want_color = (pass_idx == 1);
                const tex = if (want_color) self.atlas.gl_tex_color else self.atlas.gl_tex;
                if (tex == 0) continue;
                var gn: usize = 0;

                const flushGl = struct {
                    fn run(prog: *const QuadProg, prj: [4]f32, clx: f32, cly: f32, clw: f32, clh: f32, rad: f32, tex_: c.GLuint, is_col: bool, v: []const f32, count: usize) void {
                        if (count == 0) return;
                        c.glUseProgram(prog.prog);
                        c.glUniform4fv(prog.u_proj, 1, &prj);
                        c.glUniform4f(prog.u_clip_rect, clx, cly, clw, clh);
                        c.glUniform1f(prog.u_clip_radius, rad);
                        c.glUniform1f(prog.u_is_color, if (is_col) 1.0 else 0.0);
                        c.glActiveTexture(c.GL_TEXTURE0);
                        c.glBindTexture(c.GL_TEXTURE_2D, tex_);
                        c.glUniform1i(prog.u_atlas, 0);
                        c.glBindBuffer(c.GL_ARRAY_BUFFER, 0);
                        c.glEnableVertexAttribArray(0);
                        c.glEnableVertexAttribArray(1);
                        c.glEnableVertexAttribArray(2);
                        c.glVertexAttribPointer(0, 2, c.GL_FLOAT, c.GL_FALSE, 8 * @sizeOf(f32), v.ptr);
                        c.glVertexAttribPointer(1, 2, c.GL_FLOAT, c.GL_FALSE, 8 * @sizeOf(f32), v.ptr + 2);
                        c.glVertexAttribPointer(2, 4, c.GL_FLOAT, c.GL_FALSE, 8 * @sizeOf(f32), v.ptr + 4);
                        c.glDrawArrays(c.GL_TRIANGLES, 0, @intCast(count * 6));
                    }
                }.run;

                const asc_f: f32 = @floatFromInt(hdr.asc);
                for (0..rows) |y| {
                    const row_off = y * cols;
                    if (row_off + cols > snap.cells.len) break;
                    const ry0 = oy + @as(f32, @floatFromInt(y)) * ch;
                    if (ry0 > py + pheight) break;
                    const base_y = @round(ry0 + asc_f);
                    const row_cells = snap.cells[row_off .. row_off + cols];
                    for (row_cells, 0..) |cell, x| {
                        if (cell.cp == 0 or cell.cp == ' ' or cell.cp == 0x10EEEE or cell.cp > 0x10FFFF) continue;
                        if ((cell.attrs & termgrid_mod.ATTR_SPACER) != 0) continue;
                        const g = self.atlas.getGlyph(@intCast(cell.cp), font_px, (cell.attrs & termgrid_mod.ATTR_BOLD) != 0) orelse continue;
                        if (g.color != want_color or g.w <= 0 or g.h <= 0) continue;

                        if (gn >= GL_BATCH_QUADS) {
                            flushGl(&self.p_term_glyph, proj, px, py, pwidth, pheight, pradius, tex, want_color, &gverts, gn);
                            gn = 0;
                        }
                        const on_cur = cur_block and @as(i32, @intCast(x)) == snap.cursor_x and @as(i32, @intCast(y)) == snap.cursor_y;
                        var fc = termgrid_mod.unpackRgba(if (on_cur) hdr.cursor_text_rgba else cell.fg_rgba);
                        fc[3] *= opacity;

                        const gx0 = @round(ox + @as(f32, @floatFromInt(x)) * cw) + @as(f32, @floatFromInt(g.bearing_x));
                        const gy0 = base_y - @as(f32, @floatFromInt(g.bearing_y));
                        const gx1 = gx0 + @as(f32, @floatFromInt(g.w));
                        const gy1 = gy0 + @as(f32, @floatFromInt(g.h));

                        const base = gn * 48;
                        const pts = [6][4]f32{
                            .{ gx0, gy0, g.u0, g.v0 },
                            .{ gx1, gy0, g.u1, g.v0 },
                            .{ gx0, gy1, g.u0, g.v1 },
                            .{ gx1, gy0, g.u1, g.v0 },
                            .{ gx1, gy1, g.u1, g.v1 },
                            .{ gx0, gy1, g.u0, g.v1 },
                        };
                        for (pts, 0..) |pt, k| {
                            const o = base + k * 8;
                            gverts[o + 0] = pt[0];
                            gverts[o + 1] = pt[1];
                            gverts[o + 2] = pt[2];
                            gverts[o + 3] = pt[3];
                            gverts[o + 4] = fc[0];
                            gverts[o + 5] = fc[1];
                            gverts[o + 6] = fc[2];
                            gverts[o + 7] = fc[3];
                        }
                        gn += 1;
                    }
                }
                flushGl(&self.p_term_glyph, proj, px, py, pwidth, pheight, pradius, tex, want_color, &gverts, gn);
            }
        }

        c.glDisableVertexAttribArray(2);
        self.bindQuadVbo();
    }

    /// Render an SGTG v2 typed scene/grid surface directly on the AGX GPU:
    ///   - SDF background + below_bg GPU images
    ///   - LayerRects (layer 0) + TableDesc zebra/borders/selection
    ///   - Monospace cell grid (fractional scroll_x/y_px) + below_text GPU images
    ///   - Proportional/italic/bold TextSpans (layer 0) + above_text GPU images
    ///   - Sticky TableDesc headers / LayerRects / TextSpans (layer >= 1, un-scrolled)
    ///   - Sub-pixel cursor
    /// Zero heap allocations on the 60 Hz frame path.
    fn drawTermGridV2(
        self: *GpuRenderer,
        proj: [4]f32,
        px: f32,
        py: f32,
        pwidth: f32,
        pheight: f32,
        pradius: f32,
        pborder: f32,
        border_col: ui.Color,
        opacity: f32,
        snap: sgtg2_pool.V2Snapshot,
    ) void {
        var cur_snap = snap;
        var attempt: u8 = 0;
        while (attempt < 2) : (attempt += 1) {
            if (self.drawTermGridV2Once(proj, px, py, pwidth, pheight, pradius, pborder, border_col, opacity, cur_snap)) {
                return;
            }
            self.audit.sgtg_invalid_frames += 1;
            const opaque_overwrite = ((cur_snap.res.meta.flags & sgtg2.FLAG_OPAQUE) != 0) and opacity >= 0.999;
            if (opaque_overwrite and attempt == 0) {
                if (sgtg2.beginRead(cur_snap.slab)) |fresh| {
                    cur_snap.res = fresh;
                    continue;
                }
            }
            // Translucent surface or second consecutive tear: schedule immediate repaint on next vblank.
            self.sgtg2.requestRepaint(cur_snap.surface_idx);
            return;
        }
    }

    fn drawTermGridV2Once(
        self: *GpuRenderer,
        proj: [4]f32,
        px: f32,
        py: f32,
        pwidth: f32,
        pheight: f32,
        pradius: f32,
        pborder: f32,
        border_col: ui.Color,
        opacity: f32,
        snap: sgtg2_pool.V2Snapshot,
    ) bool {
        const hdr = snap.slab.hdr;
        const meta = snap.res.meta;
        const metrics = meta.resolveMetrics(&hdr);
        const slot = snap.res.slot;

        const bg4 = sgtg2_core.unpackRgba(meta.bg_rgba);
        const bg_col = ui.Color{ .r = bg4[0], .g = bg4[1], .b = bg4[2], .a = bg4[3] * opacity };
        const b_col = ui.Color{ .r = border_col.r, .g = border_col.g, .b = border_col.b, .a = border_col.a * opacity };
        self.bindQuadVbo();
        self.drawUiQuad(proj, px, py, pwidth, pheight, 0.0, pradius, pborder, bg_col, b_col, 0.0);

        const scroll_x = meta.scroll_x_px;
        const scroll_y = meta.scroll_y_px;
        const ox = px + @as(f32, @floatFromInt(meta.pad_x)) - scroll_x;
        const oy = py + @as(f32, @floatFromInt(meta.pad_y)) - scroll_y;
        const cw: f32 = @floatFromInt(@max(metrics.cell_w, 1));
        const ch: f32 = @floatFromInt(@max(metrics.cell_h, 1));
        const cols: usize = meta.cols;
        const rows: usize = meta.rows;
        const cell_limit = @min(@as(usize, meta.cell_count), sgtg2.MAX_CELLS);

        // Helper to draw GPU images for a specific layer (0=below_bg, 1=below_text, 2=above_text).
        const img_count = @min(@as(usize, meta.image_count), sgtg2.MAX_IMAGES);
        const drawImagesLayer = struct {
            fn run(
                r: *GpuRenderer,
                prj: [4]f32,
                sx: f32,
                sy: f32,
                scx: f32,
                scy: f32,
                op: f32,
                surf_id: u64,
                imgs: []const sgtg2.ImagePlacement,
                target_layer: u8,
            ) void {
                for (imgs) |im| {
                    if (im.layer != target_layer) continue;
                    const tex_info = r.sgtg2.findImageTex(surf_id, im.image_id) orelse continue;
                    const prog = if (tex_info.gl_target == c.GL_TEXTURE_EXTERNAL_OES and r.p_winext.prog != 0)
                        &r.p_winext
                    else
                        &r.p_win2d;
                    const apply_scroll = (im.flags & sgtg2.IMG_APPLY_SCROLL) != 0;
                    const dx = sx + im.dst_x - (if (apply_scroll) scx else 0.0);
                    const dy = sy + im.dst_y - (if (apply_scroll) scy else 0.0);
                    const rad = if ((im.flags & sgtg2.IMG_ROUNDED_CLIP) != 0) im.radius_px else 0.0;
                    const uv = [4]f32{ im.src_u0, im.src_v0, im.src_u1 - im.src_u0, im.src_v1 - im.src_v0 };
                    r.bindQuadVbo();
                    r.drawTexturedQuadUv(prog, tex_info.gl_target, tex_info.gl_tex, prj, dx, dy, im.dst_w, im.dst_h, rad, 0.0, .{}, im.opacity * op, true, uv);
                }
            }
        }.run;

        // 1. below_bg GPU images
        drawImagesLayer(self, proj, px, py, scroll_x, scroll_y, opacity, snap.surface_id, slot.images[0..img_count], 0);

        // 2. Layer 0 SDF LayerRects + TableDesc backgrounds/zebra/selection
        const rect_count = @min(@as(usize, meta.rect_count), sgtg2.MAX_RECTS);
        const table_count = @min(@as(usize, meta.table_count), sgtg2.MAX_TABLES);
        self.bindQuadVbo();
        for (slot.rects[0..rect_count]) |rc| {
            if (rc.layer != 0) continue;
            const apply_scroll = (rc.flags & sgtg2.RECT_APPLY_SCROLL) != 0;
            const rx = px + rc.x_px - (if (apply_scroll) scroll_x else 0.0);
            const ry = py + rc.y_px - (if (apply_scroll) scroll_y else 0.0);
            const f4 = sgtg2_core.unpackRgba(rc.fill_rgba);
            const br4 = sgtg2_core.unpackRgba(rc.border_rgba);
            self.drawUiQuad(proj, rx, ry, rc.w_px, rc.h_px, 0.0, rc.radius_px, rc.border_w_px, .{ .r = f4[0], .g = f4[1], .b = f4[2], .a = f4[3] * opacity }, .{ .r = br4[0], .g = br4[1], .b = br4[2], .a = br4[3] * opacity }, 0.0);
        }
        for (slot.tables[0..table_count]) |tbl| {
            const tx = px + tbl.x_px;
            const ty = py + tbl.y_px;
            if ((tbl.flags & sgtg2.TABLE_BORDERED) != 0) {
                self.drawUiQuad(proj, tx, ty, tbl.w_px, tbl.h_px, 0.0, 6.0, 1.0, .{ .r = 0.09, .g = 0.10, .b = 0.14, .a = 0.85 * opacity }, .{ .r = 0.25, .g = 0.28, .b = 0.36, .a = 0.9 * opacity }, 0.0);
            }
            // Zebra rows & selected row pill
            for (0..tbl.vis_rows) |r_i| {
                const ry = ty + tbl.header_h_px + @as(f32, @floatFromInt(r_i)) * tbl.row_h_px;
                if (ry >= ty + tbl.h_px) break;
                const logical_row: i32 = @intCast(tbl.scroll_row + r_i);
                if (logical_row == tbl.selected_row) {
                    self.drawUiQuad(proj, tx + 2.0, ry, @max(tbl.w_px - 4.0, 0.0), tbl.row_h_px, 0.0, 4.0, 0.0, .{ .r = 0.22, .g = 0.45, .b = 0.65, .a = 0.35 * opacity }, .{}, 0.0);
                } else if ((tbl.flags & sgtg2.TABLE_ZEBRA) != 0 and (r_i & 1) == 1) {
                    self.drawUiQuad(proj, tx + 1.0, ry, @max(tbl.w_px - 2.0, 0.0), tbl.row_h_px, 0.0, 0.0, 0.0, .{ .r = 1.0, .g = 1.0, .b = 1.0, .a = 0.03 * opacity }, .{}, 0.0);
                }
            }
        }

        // 3. Cell-grid coalesced backgrounds, decorations, and sub-pixel cursor
        if (self.p_term_bg.prog != 0) {
            const BG_BATCH_QUADS = 256;
            var verts: [BG_BATCH_QUADS * 6 * 6]f32 = undefined;
            var nq: usize = 0;

            const flushBg = struct {
                fn run(prog: *const QuadProg, prj: [4]f32, cx: f32, cy: f32, cw_: f32, ch_: f32, rad: f32, v: []const f32, count: usize) void {
                    if (count == 0) return;
                    c.glUseProgram(prog.prog);
                    c.glUniform4fv(prog.u_proj, 1, &prj);
                    c.glUniform4f(prog.u_clip_rect, cx, cy, cw_, ch_);
                    c.glUniform1f(prog.u_clip_radius, rad);
                    c.glBindBuffer(c.GL_ARRAY_BUFFER, 0);
                    c.glEnableVertexAttribArray(0);
                    c.glEnableVertexAttribArray(1);
                    c.glDisableVertexAttribArray(2);
                    c.glVertexAttribPointer(0, 2, c.GL_FLOAT, c.GL_FALSE, 6 * @sizeOf(f32), v.ptr);
                    c.glVertexAttribPointer(1, 4, c.GL_FLOAT, c.GL_FALSE, 6 * @sizeOf(f32), v.ptr + 2);
                    c.glDrawArrays(c.GL_TRIANGLES, 0, @intCast(count * 6));
                }
            }.run;

            const pushRect = struct {
                fn run(
                    prog: *const QuadProg,
                    prj: [4]f32,
                    clx: f32,
                    cly: f32,
                    clw: f32,
                    clh: f32,
                    rad: f32,
                    v: *[BG_BATCH_QUADS * 6 * 6]f32,
                    nq_ptr: *usize,
                    x0: f32,
                    y0: f32,
                    x1: f32,
                    y1: f32,
                    col: [4]f32,
                ) void {
                    if (x1 <= x0 or y1 <= y0 or col[3] <= 0.001) return;
                    if (nq_ptr.* >= BG_BATCH_QUADS) {
                        flushBg(prog, prj, clx, cly, clw, clh, rad, v, nq_ptr.*);
                        nq_ptr.* = 0;
                    }
                    const base = nq_ptr.* * 36;
                    const pts = [6][2]f32{
                        .{ x0, y0 }, .{ x1, y0 }, .{ x0, y1 },
                        .{ x1, y0 }, .{ x1, y1 }, .{ x0, y1 },
                    };
                    for (pts, 0..) |pt, k| {
                        const o = base + k * 6;
                        v[o + 0] = pt[0];
                        v[o + 1] = pt[1];
                        v[o + 2] = col[0];
                        v[o + 3] = col[1];
                        v[o + 4] = col[2];
                        v[o + 5] = col[3];
                    }
                    nq_ptr.* += 1;
                }
            }.run;

            var runs: [512]sgtg2_core.BgRun = undefined;
            for (0..rows) |y| {
                const row_off = y * cols;
                if (row_off + cols > cell_limit) break;
                const row_cells = slot.cells[row_off .. row_off + cols];
                const ry0 = oy + @as(f32, @floatFromInt(y)) * ch;
                const ry1 = ry0 + ch;
                if (ry1 < py) continue;
                if (ry0 > py + pheight) break;

                const nr = sgtg2_core.coalesceRowBg(row_cells, &runs);
                for (runs[0..nr]) |run| {
                    var c4 = sgtg2_core.unpackRgba(run.rgba);
                    c4[3] *= opacity;
                    pushRect(&self.p_term_bg, proj, px, py, pwidth, pheight, pradius, &verts, &nq, ox + @as(f32, @floatFromInt(run.x0)) * cw, ry0, ox + @as(f32, @floatFromInt(run.x1)) * cw, ry1, c4);
                }
                for (row_cells, 0..) |cell, x| {
                    const ul = (cell.attrs & sgtg2.ATTR_UNDERLINE_MASK) >> sgtg2.ATTR_UNDERLINE_SHIFT;
                    const st = (cell.attrs & sgtg2.ATTR_STRIKETHROUGH) != 0;
                    const ov = (cell.attrs & sgtg2.ATTR_OVERLINE) != 0;
                    if (ul == 0 and !st and !ov) continue;
                    const span_w: f32 = if ((cell.attrs & sgtg2.ATTR_WIDE) != 0) 2.0 * cw else cw;
                    const rx0 = ox + @as(f32, @floatFromInt(x)) * cw;
                    const rx1 = rx0 + span_w;
                    var fc = sgtg2_core.unpackRgba(cell.fg_rgba);
                    fc[3] *= opacity;
                    if (ul != 0) {
                        const uy = ry0 + @as(f32, @floatFromInt(metrics.ul_pos));
                        const ut = @max(@as(f32, @floatFromInt(metrics.ul_th)), 1.0);
                        pushRect(&self.p_term_bg, proj, px, py, pwidth, pheight, pradius, &verts, &nq, rx0, uy, rx1, uy + ut, fc);
                    }
                    if (st) {
                        const sy = ry0 + @as(f32, @floatFromInt(metrics.st_pos));
                        const sth = @max(@as(f32, @floatFromInt(metrics.st_th)), 1.0);
                        pushRect(&self.p_term_bg, proj, px, py, pwidth, pheight, pradius, &verts, &nq, rx0, sy, rx1, sy + sth, fc);
                    }
                    if (ov) {
                        const ot = @max(@as(f32, @floatFromInt(metrics.ul_th)), 1.0);
                        pushRect(&self.p_term_bg, proj, px, py, pwidth, pheight, pradius, &verts, &nq, rx0, ry0, rx1, ry0 + ot, fc);
                    }
                }
            }

            // Sub-pixel cursor
            if ((meta.flags & sgtg2.FLAG_CURSOR_VIS) != 0 and meta.cursor_w_px > 0 and meta.cursor_h_px > 0) {
                const cx0 = px + meta.cursor_x_px - scroll_x;
                const cy0 = py + meta.cursor_y_px - scroll_y;
                const cx1 = cx0 + meta.cursor_w_px;
                const cy1 = cy0 + meta.cursor_h_px;
                var cc = sgtg2_core.unpackRgba(meta.cursor_rgba);
                cc[3] *= opacity;
                const focused = (meta.flags & sgtg2.FLAG_FOCUSED) != 0;
                const th = @max(@as(f32, @floatFromInt(metrics.ul_th)), 1.0);
                if (focused and meta.cursor_style == sgtg2.CURSOR_BLOCK) {
                    pushRect(&self.p_term_bg, proj, px, py, pwidth, pheight, pradius, &verts, &nq, cx0, cy0, cx1, cy1, cc);
                } else if (meta.cursor_style == sgtg2.CURSOR_BAR) {
                    pushRect(&self.p_term_bg, proj, px, py, pwidth, pheight, pradius, &verts, &nq, cx0, cy0, cx0 + th, cy1, cc);
                } else if (meta.cursor_style == sgtg2.CURSOR_UNDERLINE) {
                    pushRect(&self.p_term_bg, proj, px, py, pwidth, pheight, pradius, &verts, &nq, cx0, cy1 - th, cx1, cy1, cc);
                } else {
                    const b = @max(th * 0.5, 1.0);
                    pushRect(&self.p_term_bg, proj, px, py, pwidth, pheight, pradius, &verts, &nq, cx0, cy0, cx1, cy0 + b, cc);
                    pushRect(&self.p_term_bg, proj, px, py, pwidth, pheight, pradius, &verts, &nq, cx0, cy1 - b, cx1, cy1, cc);
                    pushRect(&self.p_term_bg, proj, px, py, pwidth, pheight, pradius, &verts, &nq, cx0, cy0, cx0 + b, cy1, cc);
                    pushRect(&self.p_term_bg, proj, px, py, pwidth, pheight, pradius, &verts, &nq, cx1 - b, cy0, cx1, cy1, cc);
                }
            }
            flushBg(&self.p_term_bg, proj, px, py, pwidth, pheight, pradius, &verts, nq);
        }

        // 4. below_text GPU images (inline varv-images & Kitty graphics)
        drawImagesLayer(self, proj, px, py, scroll_x, scroll_y, opacity, snap.surface_id, slot.images[0..img_count], 1);

        // 5. Batched monospace cell glyphs + proportional/styled TextSpans (layer 0..2)
        const span_count = @min(@as(usize, meta.span_count), sgtg2.MAX_SPANS);
        if (self.p_term_glyph.prog != 0) {
            var has_color = false;
            const font_px: u16 = @max(metrics.base_font_px, 6);

            // Pre-rasterize cell glyphs
            for (slot.cells[0..cell_limit]) |cell| {
                if (cell.cp == 0 or cell.cp == ' ' or cell.cp == 0x10EEEE or cell.cp > 0x10FFFF) continue;
                if ((cell.attrs & sgtg2.ATTR_SPACER) != 0) continue;
                const style: u8 = @as(u8, if ((cell.attrs & sgtg2.ATTR_BOLD) != 0) 1 else 0) |
                    @as(u8, if ((cell.attrs & sgtg2.ATTR_ITALIC) != 0) 2 else 0);
                if (self.atlas.getGlyphStyled(@intCast(cell.cp), font_px, style)) |g| {
                    if (g.color) has_color = true;
                }
            }
            // Pre-rasterize TextSpan glyphs (and count invalid out-of-bounds spans)
            for (slot.spans[0..span_count]) |*sp| {
                const txt = sgtg2.spanText(slot, &meta, sp) orelse {
                    self.audit.sgtg_invalid_frames += 1;
                    continue;
                };
                const sp_px: u16 = @max(sp.font_px, 6);
                var it = self.atlas.layoutStyled(txt, sp_px, sp.face_id);
                while (it.next()) |pl| {
                    if (pl.g.color) has_color = true;
                }
            }
            self.atlas.syncGpu(c);

            const GL_BATCH_QUADS = 256;
            var gverts: [GL_BATCH_QUADS * 6 * 8]f32 = undefined;
            const pass_count: usize = if (has_color and self.atlas.gl_tex_color != 0) 2 else 1;
            const asc_f: f32 = @floatFromInt(metrics.asc);

            const flushGl = struct {
                fn run(prog: *const QuadProg, prj: [4]f32, clx: f32, cly: f32, clw: f32, clh: f32, rad: f32, tex_: c.GLuint, is_col: bool, v: []const f32, count: usize) void {
                    if (count == 0) return;
                    c.glUseProgram(prog.prog);
                    c.glUniform4fv(prog.u_proj, 1, &prj);
                    c.glUniform4f(prog.u_clip_rect, clx, cly, clw, clh);
                    c.glUniform1f(prog.u_clip_radius, rad);
                    c.glUniform1f(prog.u_is_color, if (is_col) 1.0 else 0.0);
                    c.glActiveTexture(c.GL_TEXTURE0);
                    c.glBindTexture(c.GL_TEXTURE_2D, tex_);
                    c.glUniform1i(prog.u_atlas, 0);
                    c.glBindBuffer(c.GL_ARRAY_BUFFER, 0);
                    c.glEnableVertexAttribArray(0);
                    c.glEnableVertexAttribArray(1);
                    c.glEnableVertexAttribArray(2);
                    c.glVertexAttribPointer(0, 2, c.GL_FLOAT, c.GL_FALSE, 8 * @sizeOf(f32), v.ptr);
                    c.glVertexAttribPointer(1, 2, c.GL_FLOAT, c.GL_FALSE, 8 * @sizeOf(f32), v.ptr + 2);
                    c.glVertexAttribPointer(2, 4, c.GL_FLOAT, c.GL_FALSE, 8 * @sizeOf(f32), v.ptr + 4);
                    c.glDrawArrays(c.GL_TRIANGLES, 0, @intCast(count * 6));
                }
            }.run;

            for (0..pass_count) |pass_idx| {
                const want_color = (pass_idx == 1);
                const tex = if (want_color) self.atlas.gl_tex_color else self.atlas.gl_tex;
                if (tex == 0) continue;
                var gn: usize = 0;

                // 5a. Monospace cell grid glyphs
                for (0..rows) |y| {
                    const row_off = y * cols;
                    if (row_off + cols > cell_limit) break;
                    const ry0 = oy + @as(f32, @floatFromInt(y)) * ch;
                    if (ry0 + ch < py) continue;
                    if (ry0 > py + pheight) break;
                    const base_y = @round(ry0 + asc_f);
                    const row_cells = slot.cells[row_off .. row_off + cols];
                    for (row_cells, 0..) |cell, x| {
                        if (cell.cp == 0 or cell.cp == ' ' or cell.cp == 0x10EEEE or cell.cp > 0x10FFFF) continue;
                        if ((cell.attrs & sgtg2.ATTR_SPACER) != 0) continue;
                        const style: u8 = @as(u8, if ((cell.attrs & sgtg2.ATTR_BOLD) != 0) 1 else 0) |
                            @as(u8, if ((cell.attrs & sgtg2.ATTR_ITALIC) != 0) 2 else 0);
                        const g = self.atlas.getGlyphStyled(@intCast(cell.cp), font_px, style) orelse continue;
                        if (g.color != want_color or g.w <= 0 or g.h <= 0) continue;

                        if (gn >= GL_BATCH_QUADS) {
                            flushGl(&self.p_term_glyph, proj, px, py, pwidth, pheight, pradius, tex, want_color, &gverts, gn);
                            gn = 0;
                        }
                        var fc = sgtg2_core.unpackRgba(cell.fg_rgba);
                        fc[3] *= opacity;
                        const gx0 = @round(ox + @as(f32, @floatFromInt(x)) * cw) + @as(f32, @floatFromInt(g.bearing_x));
                        const gy0 = base_y - @as(f32, @floatFromInt(g.bearing_y));
                        const gx1 = gx0 + @as(f32, @floatFromInt(g.w));
                        const gy1 = gy0 + @as(f32, @floatFromInt(g.h));
                        const base = gn * 48;
                        const pts = [6][4]f32{
                            .{ gx0, gy0, g.u0, g.v0 }, .{ gx1, gy0, g.u1, g.v0 }, .{ gx0, gy1, g.u0, g.v1 },
                            .{ gx1, gy0, g.u1, g.v0 }, .{ gx1, gy1, g.u1, g.v1 }, .{ gx0, gy1, g.u0, g.v1 },
                        };
                        for (pts, 0..) |pt, k| {
                            const o = base + k * 8;
                            gverts[o + 0] = pt[0];
                            gverts[o + 1] = pt[1];
                            gverts[o + 2] = pt[2];
                            gverts[o + 3] = pt[3];
                            gverts[o + 4] = fc[0];
                            gverts[o + 5] = fc[1];
                            gverts[o + 6] = fc[2];
                            gverts[o + 7] = fc[3];
                        }
                        gn += 1;
                    }
                }
                flushGl(&self.p_term_glyph, proj, px, py, pwidth, pheight, pradius, tex, want_color, &gverts, gn);
                gn = 0;

                // 5b. Proportional / styled TextSpans (layer 0 content first, then sticky headers/popups)
                for ([_]u8{ 0, 1, 2 }) |target_layer| {
                    for (slot.spans[0..span_count]) |*sp| {
                        if (sp.layer != target_layer) continue;
                        const txt = sgtg2.spanText(slot, &meta, sp) orelse continue;
                        const apply_scroll = (sp.layer == 0) and ((sp.flags & sgtg2.SPAN_APPLY_SCROLL) != 0);
                        const sx0 = px + sp.x_px - (if (apply_scroll) scroll_x else 0.0);
                        const sy0 = py + sp.y_px - (if (apply_scroll) scroll_y else 0.0);
                        if (sy0 < py - 128.0 or sy0 > py + pheight + 128.0) continue;

                        const clx = if (sp.clip_w > 0) px + @as(f32, @floatFromInt(sp.clip_x)) else px;
                        const cly = if (sp.clip_h > 0) py + @as(f32, @floatFromInt(sp.clip_y)) else py;
                        const clw = if (sp.clip_w > 0) @as(f32, @floatFromInt(sp.clip_w)) else pwidth;
                        const clh = if (sp.clip_h > 0) @as(f32, @floatFromInt(sp.clip_h)) else pheight;
                        const custom_clip = (sp.clip_w > 0 and sp.clip_h > 0);
                        if (custom_clip and gn > 0) {
                            flushGl(&self.p_term_glyph, proj, px, py, pwidth, pheight, pradius, tex, want_color, &gverts, gn);
                            gn = 0;
                        }

                        var fc = sgtg2_core.unpackRgba(sp.fg_rgba);
                        fc[3] *= opacity;
                        const sp_px: u16 = @max(sp.font_px, 6);
                        var it = self.atlas.layoutStyled(txt, sp_px, sp.face_id);
                        while (it.next()) |pl| {
                            const g = pl.g;
                            if (g.color != want_color or g.w <= 0 or g.h <= 0) continue;
                            if (gn >= GL_BATCH_QUADS) {
                                flushGl(&self.p_term_glyph, proj, clx, cly, clw, clh, if (custom_clip) 0.0 else pradius, tex, want_color, &gverts, gn);
                                gn = 0;
                            }
                            const gx0 = @round(sx0 + pl.pen_x) + @as(f32, @floatFromInt(g.bearing_x));
                            const gy0 = @round(sy0) - @as(f32, @floatFromInt(g.bearing_y));
                            const gx1 = gx0 + @as(f32, @floatFromInt(g.w));
                            const gy1 = gy0 + @as(f32, @floatFromInt(g.h));
                            const base = gn * 48;
                            const pts = [6][4]f32{
                                .{ gx0, gy0, g.u0, g.v0 }, .{ gx1, gy0, g.u1, g.v0 }, .{ gx0, gy1, g.u0, g.v1 },
                                .{ gx1, gy0, g.u1, g.v0 }, .{ gx1, gy1, g.u1, g.v1 }, .{ gx0, gy1, g.u0, g.v1 },
                            };
                            for (pts, 0..) |pt, k| {
                                const o = base + k * 8;
                                gverts[o + 0] = pt[0];
                                gverts[o + 1] = pt[1];
                                gverts[o + 2] = pt[2];
                                gverts[o + 3] = pt[3];
                                gverts[o + 4] = fc[0];
                                gverts[o + 5] = fc[1];
                                gverts[o + 6] = fc[2];
                                gverts[o + 7] = fc[3];
                            }
                            gn += 1;
                        }
                        if (custom_clip and gn > 0) {
                            flushGl(&self.p_term_glyph, proj, clx, cly, clw, clh, 0.0, tex, want_color, &gverts, gn);
                            gn = 0;
                        }
                    }
                }
                flushGl(&self.p_term_glyph, proj, px, py, pwidth, pheight, pradius, tex, want_color, &gverts, gn);
            }
        }

        // 6. above_text GPU images & layer >= 1 sticky headers/overlays
        drawImagesLayer(self, proj, px, py, scroll_x, scroll_y, opacity, snap.surface_id, slot.images[0..img_count], 2);

        // Post-read seqlock validation (caller retries once on opaque surfaces or requests repaint)
        const seq_ok = sgtg2.validateSeq(snap.slab, snap.res.slot_idx, snap.res.seq);

        c.glDisableVertexAttribArray(2);
        self.bindQuadVbo();
        return seq_ok;
    }

    fn activeGhostArea(self: *const GpuRenderer) i64 {
        var area: i64 = 0;
        for (self.snaps.slots) |s| {
            if (!s.active or (s.kind != .close_ghost and s.kind != .fade_ghost)) continue;
            area += @as(i64, @intFromFloat(@max(s.rect.w, 0.0))) * @as(i64, @intFromFloat(@max(s.rect.h, 0.0)));
        }
        return area;
    }

    fn auditPanePixelsGles(self: *GpuRenderer, box: Box, phys_w: i32, phys_h: i32) void {
        if (box.w < 120 or box.h < 80) return;
        // Read the top-left 320x120 physical pixel band (covers rows 0..4 and
        // cols 0..32 where a fresh shell prompt/cursor lives) in a single
        // glReadPixels call; if every pixel in that band AND a 3x3 coarse grid
        // across the rest of the pane is identical, flag a blank pane.
        const x0 = @max(box.x + 8, 0);
        const y0 = @max(box.y + 8, 0);
        const rw = @min(@min(box.w - 16, 320), phys_w - x0);
        const rh = @min(@min(box.h - 16, 120), phys_h - y0);
        if (rw <= 8 or rh <= 8) return;

        var buf: [320 * 120 * 4]u8 = undefined;
        c.glReadPixels(x0, y0, rw, rh, c.GL_RGBA, c.GL_UNSIGNED_BYTE, &buf);

        const first_r: i32 = buf[0];
        const first_g: i32 = buf[1];
        const first_b: i32 = buf[2];
        const npix: usize = @intCast(rw * rh);
        var varied = false;
        var i: usize = 1;
        while (i < npix) : (i += 1) {
            const o = i * 4;
            const d = @abs(@as(i32, buf[o + 0]) - first_r) +
                @abs(@as(i32, buf[o + 1]) - first_g) +
                @abs(@as(i32, buf[o + 2]) - first_b);
            if (d > 8) {
                varied = true;
                break;
            }
        }
        if (!varied) {
            // Also check 3x3 across full pane (in case content is centered/bottom-aligned).
            const fx1 = @min(box.x + box.w - 20, phys_w - 1);
            const fy1 = @min(box.y + box.h - 20, phys_h - 1);
            if (fx1 > x0 + 10 and fy1 > y0 + 10) {
                var gy: i32 = 0;
                while (gy < 3 and !varied) : (gy += 1) {
                    const py = y0 + @divTrunc((fy1 - y0) * gy, 2);
                    var gx: i32 = 0;
                    while (gx < 3 and !varied) : (gx += 1) {
                        const px = x0 + @divTrunc((fx1 - x0) * gx, 2);
                        var rgba: [4]u8 = .{ 0, 0, 0, 0 };
                        c.glReadPixels(px, py, 1, 1, c.GL_RGBA, c.GL_UNSIGNED_BYTE, &rgba);
                        const d = @abs(@as(i32, rgba[0]) - first_r) +
                            @abs(@as(i32, rgba[1]) - first_g) +
                            @abs(@as(i32, rgba[2]) - first_b);
                        if (d > 8) varied = true;
                    }
                }
            }
        }
        if (!varied) self.audit.recordBlankPane();
    }

    fn drawUiQuad(
        self: *GpuRenderer,
        proj: [4]f32,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        pad: f32,
        radius: f32,
        border_w: f32,
        fill: ui.Color,
        border: ui.Color,
        shadow_sigma: f32,
    ) void {
        const p = &self.p_ui_sdf;
        if (p.prog == 0 or w <= 0 or h <= 0) return;
        c.glUseProgram(p.prog);
        c.glUniform4fv(p.u_proj, 1, &proj);
        c.glUniform4f(p.u_rect, x, y, w, h);
        c.glUniform2f(p.u_size, w, h);
        c.glUniform2f(p.u_pad, pad, pad);
        c.glUniform1f(p.u_radius, radius);
        c.glUniform1f(p.u_border_w, border_w);
        c.glUniform4f(p.u_fill_col, fill.r, fill.g, fill.b, fill.a);
        c.glUniform4f(p.u_border_col, border.r, border.g, border.b, border.a);
        c.glUniform1f(p.u_shadow_sigma, shadow_sigma);
        c.glUniform4f(p.u_shadow_col, 0.0, 0.0, 0.0, 0.42);
        c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
    }

    fn drawUiTextRuns(self: *GpuRenderer, scene: *scene_mod.Scene, proj: [4]f32, scale: f32) void {
        if (scene.ui_tree.runs_len == 0 or self.p_glyph.prog == 0) return;

        var placed: [512]font.Placed = undefined;
        var bound: enum { none, alpha, color } = .none;
        for (scene.ui_tree.runs[0..scene.ui_tree.runs_len]) |run| {
            const text = ui.textSlice(&scene.ui_tree, run.text_off, run.text_len);
            const px_size: u16 = @intFromFloat(@max(8.0, @round(run.font_size * scale)));
            const pen0: f32 = run.x * scale;
            const baseline_y: f32 = (run.y + run.h * 0.5 + run.font_size * 0.35) * scale;
            const max_x: f32 = (run.x + run.w) * scale;

            // Lay the run out first (rasterizing what's new), then upload the
            // atlases once, so every glyph drawn is already on the GPU.
            // A run never draws past its width: what does not fit ends in
            // an ellipsis inside it (ui.zig bounds the width by the parent).
            const max_w: f32 = max_x - pen0;
            var ends: [512]f32 = undefined;
            var n: usize = 0;
            var more = false;
            var it = self.atlas.layout(text, px_size, run.bold);
            while (it.next()) |p| {
                if (n == placed.len or p.pen_x > max_w) {
                    more = true;
                    break;
                }
                placed[n] = p;
                ends[n] = p.pen_x + p.g.advance_x;
                n += 1;
            }
            if (more or (n > 0 and ends[n - 1] > max_w + 0.5)) {
                var eit = self.atlas.layout("\u{2026}", px_size, run.bold);
                const ell = eit.next();
                const fit = ui.fitRun(ends[0..n], true, max_w, if (ell) |e| e.g.advance_x else max_w + 1);
                n = @min(fit.n, placed.len - 1);
                if (fit.ellipsis) {
                    placed[n] = .{ .g = ell.?.g, .pen_x = if (n == 0) 0 else ends[n - 1] };
                    n += 1;
                }
            }
            if (n == 0) continue;
            self.atlas.syncGpu(c);
            // Uploading binds the atlas textures, so bind again below.
            bound = .none;

            for (placed[0..n]) |p| {
                const g = p.g;
                if (g.w <= 0 or g.h <= 0) continue;
                const want: @TypeOf(bound) = if (g.color) .color else .alpha;
                if (want != bound) {
                    const prog = if (g.color) &self.p_glyph_color else &self.p_glyph;
                    const tex = if (g.color) self.atlas.gl_tex_color else self.atlas.gl_tex;
                    if (prog.prog == 0 or tex == 0) continue;
                    c.glUseProgram(prog.prog);
                    c.glUniform4fv(prog.u_proj, 1, &proj);
                    c.glActiveTexture(c.GL_TEXTURE0);
                    c.glBindTexture(c.GL_TEXTURE_2D, tex);
                    c.glUniform1i(prog.u_atlas, 0);
                    bound = want;
                }
                const prog = if (g.color) &self.p_glyph_color else &self.p_glyph;
                c.glUniform4f(prog.u_color, run.color.r, run.color.g, run.color.b, run.color.a);
                // Whole pixels: the atlas holds glyphs at physical size, and
                // a fractional pen would smear them over two pixels.
                const gx = @round(pen0 + p.pen_x) + @as(f32, @floatFromInt(g.bearing_x));
                const gy = @round(baseline_y) - @as(f32, @floatFromInt(g.bearing_y));
                const gw: f32 = @floatFromInt(g.w);
                const gh: f32 = @floatFromInt(g.h);
                // Draw glyph sub-quad with exact atlas UVs.
                const verts = [_]f32{
                    0.0, 0.0, g.u0, g.v0,
                    1.0, 0.0, g.u1, g.v0,
                    0.0, 1.0, g.u0, g.v1,
                    1.0, 1.0, g.u1, g.v1,
                };
                c.glBindBuffer(c.GL_ARRAY_BUFFER, 0);
                c.glVertexAttribPointer(0, 2, c.GL_FLOAT, c.GL_FALSE, 4 * @sizeOf(f32), &verts[0]);
                c.glVertexAttribPointer(1, 2, c.GL_FLOAT, c.GL_FALSE, 4 * @sizeOf(f32), &verts[2]);
                c.glUniform4f(prog.u_rect, gx, gy, gw, gh);
                c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
            }
        }
        self.bindQuadVbo();
    }

    fn drawSoftwareCursors(self: *GpuRenderer, output: *c.wlr_output, proj: [4]f32) void {
        var link: ?*c.wl_list = output.cursors.next;
        var guard: usize = 0;
        while (link != null and link.? != &output.cursors and guard < 16) : (guard += 1) {
            const oc: *c.wlr_output_cursor = @fieldParentPtr("link", link.?);
            link = link.?.next;
            if (!oc.enabled or !oc.visible or oc == output.hardware_cursor) continue;
            const tex = oc.texture orelse continue;
            if (!c.wlr_texture_is_gles2(tex)) continue;
            if (oc.width == 0 or oc.height == 0) continue;

            var attribs: c.wlr_gles2_texture_attribs = undefined;
            c.wlr_gles2_texture_get_attribs(tex, &attribs);

            const cx: f32 = @floatCast(oc.x - @as(f64, @floatFromInt(oc.hotspot_x)));
            const cy: f32 = @floatCast(oc.y - @as(f64, @floatFromInt(oc.hotspot_y)));
            const cw: f32 = @floatFromInt(oc.width);
            const ch: f32 = @floatFromInt(oc.height);

            const prog = if (attribs.target == c.GL_TEXTURE_EXTERNAL_OES and self.p_winext.prog != 0)
                &self.p_winext
            else
                &self.p_win2d;

            self.drawTexturedQuad(
                prog,
                attribs.target,
                attribs.tex,
                proj,
                cx,
                cy,
                cw,
                ch,
                0.0,
                0.0,
                .{},
                1.0,
                true,
            );
        }
    }

    fn captureGlesPpm(self: *GpuRenderer, w: i32, h: i32, path: []const u8) void {
        if (w <= 0 or h <= 0) return;
        const uw: usize = @intCast(w);
        const uh: usize = @intCast(h);
        const rgba = std.heap.page_allocator.alloc(u8, uw * uh * 4) catch return;
        defer std.heap.page_allocator.free(rgba);
        c.glReadPixels(0, 0, w, h, c.GL_RGBA, c.GL_UNSIGNED_BYTE, rgba.ptr);

        var hasher = std.hash.Wyhash.init(0);
        hasher.update(rgba);
        self.last_pixel_hash = hasher.final();

        const file = std.Io.Dir.cwd().createFile(sys.io(), path, .{}) catch return;
        defer file.close(sys.io());
        var hdr_buf: [64]u8 = undefined;
        const hdr = std.fmt.bufPrint(&hdr_buf, "P6\n{d} {d}\n255\n", .{ uw, uh }) catch return;
        file.writeStreamingAll(sys.io(), hdr) catch return;

        // Write top-down RGB (FBO row 0 is already the top scanline).
        const row_rgb = std.heap.page_allocator.alloc(u8, uw * 3) catch return;
        defer std.heap.page_allocator.free(row_rgb);
        for (0..uh) |y| {
            const src_row = rgba[y * uw * 4 .. (y + 1) * uw * 4];
            for (0..uw) |x| {
                row_rgb[x * 3 + 0] = src_row[x * 4 + 0];
                row_rgb[x * 3 + 1] = src_row[x * 4 + 1];
                row_rgb[x * 3 + 2] = src_row[x * 4 + 2];
            }
            file.writeStreamingAll(sys.io(), row_rgb) catch return;
        }
    }

    fn renderFallbackPass(
        self: *GpuRenderer,
        output: *c.wlr_output,
        state: *c.wlr_output_state,
        scene: *scene_mod.Scene,
        phys_w: i32,
        phys_h: i32,
        scale: f32,
        lookup: WindowTexLookup,
    ) bool {
        const pass = c.wlr_output_begin_render_pass(output, state, null) orelse return false;

        // Clear background.
        c.wlr_render_pass_add_rect(pass, &c.wlr_render_rect_options{
            .box = .{ .x = 0, .y = 0, .width = phys_w, .height = phys_h },
            .color = .{ .r = 0.067, .g = 0.067, .b = 0.106, .a = 1.0 },
            .clip = null,
            .blend_mode = c.WLR_RENDER_BLEND_MODE_NONE,
        });

        for (scene.active_wins[0..scene.active_len]) |pw| {
            const surf = lookup.get_surface(lookup.ctx, pw.win_id) orelse continue;
            const tex = c.wlr_surface_get_texture(surf) orelse continue;
            var alpha = pw.opacity;
            // As in renderGles: a lagging buffer shows at its own size, clipped
            // to its slot over a backdrop, never stretched.
            const rx = scene_mod.toPhysical(@floatFromInt(pw.x), scale);
            const ry = scene_mod.toPhysical(@floatFromInt(pw.y), scale);
            const rw = scene_mod.toPhysical(@floatFromInt(pw.w), scale);
            const rh = scene_mod.toPhysical(@floatFromInt(pw.h), scale);
            var dx = rx;
            var dy = ry;
            var dw = rw;
            var dh = rh;
            // The wp_viewport source box, as in renderGles.
            var vsrc: c.wlr_fbox = undefined;
            c.wlr_surface_get_buffer_source_box(surf, &vsrc);
            if (vsrc.width <= 0 or vsrc.height <= 0) vsrc = .{ .x = 0, .y = 0, .width = @floatFromInt(tex.*.width), .height = @floatFromInt(tex.*.height) };
            var src = vsrc;
            const pl = surfacePlacement(surf, pw, @floatFromInt(rx), @floatFromInt(ry), @floatFromInt(rw), @floatFromInt(rh), scale);
            if (pl.clip) {
                // The part of the buffer inside the slot, and where it lands.
                const x0 = @max(pl.x, @as(f32, @floatFromInt(rx)));
                const y0 = @max(pl.y, @as(f32, @floatFromInt(ry)));
                const x1 = @min(pl.x + pl.w, @as(f32, @floatFromInt(rx + rw)));
                const y1 = @min(pl.y + pl.h, @as(f32, @floatFromInt(ry + rh)));
                if (x1 <= x0 or y1 <= y0) continue;
                dx = @intFromFloat(@round(x0));
                dy = @intFromFloat(@round(y0));
                dw = @intFromFloat(@round(x1 - x0));
                dh = @intFromFloat(@round(y1 - y0));
                const kx: f64 = vsrc.width / @as(f64, pl.w);
                const ky: f64 = vsrc.height / @as(f64, pl.h);
                src = .{
                    .x = vsrc.x + @as(f64, x0 - pl.x) * kx,
                    .y = vsrc.y + @as(f64, y0 - pl.y) * ky,
                    .width = @as(f64, x1 - x0) * kx,
                    .height = @as(f64, y1 - y0) * ky,
                };
                if (pl.backdrop) {
                    c.wlr_render_pass_add_rect(pass, &c.wlr_render_rect_options{
                        .box = .{ .x = rx, .y = ry, .width = rw, .height = rh },
                        .color = .{ .r = lag_backdrop.r, .g = lag_backdrop.g, .b = lag_backdrop.b, .a = 1.0 },
                        .clip = null,
                        .blend_mode = c.WLR_RENDER_BLEND_MODE_NONE,
                    });
                }
            }
            const tree = SurfaceTree.of(surf);
            for (tree.underneath()) |it| addSurfaceTexture(pass, it.surf, subRect(it, pl.x, pl.y, scale), pw.opacity);
            c.wlr_render_pass_add_texture(pass, &c.wlr_render_texture_options{
                .texture = tex,
                .src_box = src,
                .dst_box = .{ .x = dx, .y = dy, .width = dw, .height = dh },
                .alpha = &alpha,
                .clip = null,
                .transform = c.WL_OUTPUT_TRANSFORM_NORMAL,
                .filter_mode = c.WLR_SCALE_FILTER_BILINEAR,
                .blend_mode = c.WLR_RENDER_BLEND_MODE_PREMULTIPLIED,
                .transfer_function = c.WLR_COLOR_TRANSFER_FUNCTION_SRGB,
                .primaries = null,
                .color_encoding = c.WLR_COLOR_ENCODING_NONE,
                .color_range = c.WLR_COLOR_RANGE_NONE,
                .luminance_multiplier = null,
                .wait_timeline = if (acquireOf(surf)) |a| a.timeline else null,
                .wait_point = if (acquireOf(surf)) |a| a.point else 0,
            });
            for (tree.over()) |it| addSurfaceTexture(pass, it.surf, subRect(it, pl.x, pl.y, scale), pw.opacity);
        }

        var popups: PopupList = .{};
        popups.collect(scene, scale, lookup, phys_w, phys_h);
        for (popups.items[0..popups.len]) |pd| addSurfaceTexture(pass, pd.surf, pd.rect, pd.opacity);
        for (scene.ui_tree.quads[0..scene.ui_tree.quads_len]) |q| {
            c.wlr_render_pass_add_rect(pass, &c.wlr_render_rect_options{
                .box = .{
                    .x = scene_mod.toPhysical(q.x, scale),
                    .y = scene_mod.toPhysical(q.y, scale),
                    .width = scene_mod.toPhysical(q.w, scale),
                    .height = scene_mod.toPhysical(q.h, scale),
                },
                .color = .{
                    .r = q.fill.r * q.fill.a,
                    .g = q.fill.g * q.fill.a,
                    .b = q.fill.b * q.fill.a,
                    .a = q.fill.a,
                },
                .clip = null,
                .blend_mode = c.WLR_RENDER_BLEND_MODE_PREMULTIPLIED,
            });
        }

        // Terminal (SGTG v2, termgrid) and UI text draw only through GLES, so
        // without it a terminal looks empty: say why, at the bottom (T581).
        if (self.fallbackBanner(output.renderer, @intFromFloat(@max(12.0, @round(14.0 * scale))))) |t| {
            const bw = @min(t.*.width, @as(u32, @intCast(@max(0, phys_w))));
            c.wlr_render_pass_add_rect(pass, &c.wlr_render_rect_options{
                .box = .{ .x = 0, .y = phys_h - @as(i32, @intCast(t.*.height)), .width = phys_w, .height = @intCast(t.*.height) },
                .color = .{ .r = 0.6, .g = 0.08, .b = 0.08, .a = 1.0 },
                .clip = null,
                .blend_mode = c.WLR_RENDER_BLEND_MODE_NONE,
            });
            c.wlr_render_pass_add_texture(pass, &c.wlr_render_texture_options{
                .texture = t,
                .src_box = .{ .x = 0, .y = 0, .width = @floatFromInt(bw), .height = @floatFromInt(t.*.height) },
                .dst_box = .{ .x = 0, .y = phys_h - @as(i32, @intCast(t.*.height)), .width = @intCast(bw), .height = @intCast(t.*.height) },
                .alpha = null,
                .clip = null,
                .transform = c.WL_OUTPUT_TRANSFORM_NORMAL,
                .filter_mode = c.WLR_SCALE_FILTER_NEAREST,
                .blend_mode = c.WLR_RENDER_BLEND_MODE_PREMULTIPLIED,
                .transfer_function = c.WLR_COLOR_TRANSFER_FUNCTION_SRGB,
                .primaries = null,
                .color_encoding = c.WLR_COLOR_ENCODING_NONE,
                .color_range = c.WLR_COLOR_RANGE_NONE,
                .luminance_multiplier = null,
                .wait_timeline = null,
                .wait_point = 0,
            });
        }

        c.wlr_output_add_software_cursors_to_render_pass(output, pass, null);
        if (self.audit.enabled) {
            const lw: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(phys_w)) / @max(scale, 0.25)));
            const lh: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(phys_h)) / @max(scale, 0.25)));
            self.audit.recordSceneFrame(scene, self.activeGhostArea(), lw, lh, @intCast(@divTrunc(sys.nanoTimestamp(), 1_000_000)));
            self.audit.commitVisibleIds(scene.active_wins[0..scene.active_len]);
        }
        if (!c.wlr_render_pass_submit(pass)) return false;
        applyDamageToOutputState(state, scene, phys_w, phys_h);
        markTextured(output, scene, scale, lookup);
        return commitConsumed(output, state, scene);
    }

    const fallback_banner_text = "No GPU renderer (EGL and Vulkan failed): terminal text is not drawn. See ~/.local/state/segel/segel.log";

    /// White FALLBACK_BANNER_TEXT at PX on a transparent strip, rasterized on
    /// the CPU from the font atlas into a texture of RENDERER, made once.
    fn fallbackBanner(self: *GpuRenderer, renderer: ?*c.wlr_renderer, px: u16) ?*c.wlr_texture {
        if (self.fallback_banner) |t| return t;
        const r = renderer orelse return null;
        if (!self.atlas.isReady()) return null;
        const pad: i32 = @divTrunc(px, 2);
        const h: i32 = @as(i32, px) + 2 * pad;
        const baseline: i32 = pad + @divTrunc(@as(i32, px) * 4, 5);
        var it = self.atlas.layout(fallback_banner_text, px, true);
        var w: i32 = 2 * pad;
        while (it.next()) |p| w = 2 * pad + @as(i32, @intFromFloat(@ceil(p.pen_x + p.g.advance_x)));
        const stride: usize = @as(usize, @intCast(w)) * 4;
        const buf = std.heap.page_allocator.alloc(u8, stride * @as(usize, @intCast(h))) catch return null;
        defer std.heap.page_allocator.free(buf);
        @memset(buf, 0);
        // Copy each glyph out of the alpha atlas as soon as it is laid out:
        // a full atlas starts over, so earlier glyphs' cells may be reused.
        const aw: i32 = @intCast(self.atlas.alpha.width);
        const ah: i32 = @intCast(self.atlas.alpha.height);
        it = self.atlas.layout(fallback_banner_text, px, true);
        while (it.next()) |p| {
            const g = p.g;
            if (g.color or g.w <= 0 or g.h <= 0) continue;
            const pixels = self.atlas.alpha.pixels orelse return null;
            const sx: i32 = @intFromFloat(@round(g.u0 * @as(f32, @floatFromInt(aw))));
            const sy: i32 = @intFromFloat(@round(g.v0 * @as(f32, @floatFromInt(ah))));
            const gx: i32 = pad + @as(i32, @intFromFloat(@round(p.pen_x))) + g.bearing_x;
            const gy: i32 = baseline - g.bearing_y;
            var y: i32 = 0;
            while (y < g.h) : (y += 1) {
                var x: i32 = 0;
                while (x < g.w) : (x += 1) {
                    const dx = gx + x;
                    const dy = gy + y;
                    if (dx < 0 or dy < 0 or dx >= w or dy >= h or sx + x >= aw or sy + y >= ah) continue;
                    const a = pixels[@intCast((sy + y) * aw + sx + x)];
                    // ARGB8888, little-endian B G R A, premultiplied white.
                    const o: usize = @as(usize, @intCast(dy)) * stride + @as(usize, @intCast(dx)) * 4;
                    @memset(buf[o .. o + 4], a);
                }
            }
        }
        self.fallback_banner = c.wlr_texture_from_pixels(r, drm_format_argb8888, @intCast(stride), @intCast(w), @intCast(h), buf.ptr);
        return self.fallback_banner;
    }
};

/// DRM_FORMAT_ARGB8888, fourcc 'AR24'.
const drm_format_argb8888: u32 = @as(u32, 'A') | @as(u32, 'R') << 8 | @as(u32, '2') << 16 | @as(u32, '4') << 24;
