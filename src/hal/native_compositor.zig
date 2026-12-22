//! Pure Zig + Malm Native Compositor Runtime (`-Dbackend=native`).
//!
//! Unites the zero-C-library stack on a single Linux `epoll` loop:
//!   - `native/wl_server.zig`     (Wayland wire server + SCM_RIGHTS + Phoenix)
//!   - `native/drm_dcp.zig`       (Direct DRM/KMS atomic + Apple M1 DCP 2-plane)
//!   - `native/session.zig`       (seatd or elogind session + netlink hotplug)
//!   - `input/evdev.zig`          (Direct evdev + Force Touch + US/SE keymap)
//!   - `render/sgtg2_pool.zig`    (SGTG v2 slabs via backend-neutral `FdWatcher`)
//!   - `render/scene.zig` + `clip`(Window layout, configure barriers, partial damage)
//!   - `hotswap.zig`              (Pure-Zig signal-safe rollback)
//!
//! Zero wlroots, zero libwayland-server, zero libinput, zero libxkbcommon,
//! zero pixman-1, zero libdrm, zero C source files, and compiles with `link_libc = false`.
const std = @import("std");
const linux = std.os.linux;
const sgtg2 = @import("sgtg2");
const wl_server = @import("../native/wl_server.zig");
const drm_dcp = @import("../native/drm_dcp.zig");
const session = @import("../native/session.zig");
const evdev = @import("../input/evdev.zig");
const touchpad = @import("../input/touchpad.zig");
const keymap = @import("../input/keymap_malm.zig");
const sgtg2_pool = @import("../render/sgtg2_pool.zig");
const scene_mod = @import("../render/scene.zig");
const clip = @import("../render/clip.zig");
const hotswap = @import("../hotswap.zig");
const egl = @import("../native/egl_gles.zig");
const dl = @import("../native/draw_list.zig");
const font = @import("../render/font.zig");
const ui = @import("../render/ui.zig");
const sao_mod = @import("../native/sao.zig");
const frame_facts = @import("frame_facts.zig");

pub const Config = struct {
    output_w: i32 = 2560,
    output_h: i32 = 1600,
    output_scale: i32 = 2,
    output_scale_120: u32 = 240,
    wayland_sock_path: ?[]const u8 = null,
    sgtg2_sock_path: ?[]const u8 = null,
    seatd_sock_path: ?[]const u8 = null,
    /// The system bus, for elogind when seatd does not answer.
    dbus_sock_path: ?[]const u8 = null,
    /// null: the first KMS card with a connector (`session.detectKmsCard`).
    drm_card_path: ?[]const u8 = null,
    layout: keymap.Layout = .us,
    natural_scroll: bool = true,
    pointer_speed: f32 = 0.0,
    /// How frames are composed (none: protocol only, as before).
    render: RenderMode = .none,
    /// Load system fonts for SGTG v2 text (render != .none).
    text: bool = true,
    /// Optional biogate SAO socket path (e.g. "/run/biogate/sao.sock").
    sao_sock_path: ?[]const u8 = null,
};

pub const StepStats = struct {
    epoll_events: usize = 0,
    input_events: usize = 0,
    drm_events: usize = 0,
    sgtg2_woke: bool = false,
    session_changed: bool = false,
    active_toplevels: usize = 0,
    frame_number: u64 = 0,
    frame: FrameReport = .{},
    /// A flip this step showed a damaged frame, this long after the damage.
    present_lat_us: ?u32 = null,
};

pub const EpollFdWatcher = struct {
    epoll_fd: i32 = -1,
    registered_count: usize = 0,
    removed_count: usize = 0,

    pub fn watcher(self: *EpollFdWatcher) sgtg2_pool.FdWatcher {
        return .{
            .ctx = @ptrCast(self),
            .addFd = addFdCb,
            .removeFd = removeFdCb,
        };
    }

    fn addFdCb(ctx: ?*anyopaque, fd: i32) sgtg2_pool.WatchHandle {
        const self: *EpollFdWatcher = @ptrCast(@alignCast(ctx orelse return null));
        if (self.epoll_fd < 0 or fd < 0) return null;
        var ev: linux.epoll_event = .{
            .events = linux.EPOLL.IN | linux.EPOLL.ERR | linux.EPOLL.HUP,
            .data = .{ .fd = fd },
        };
        _ = linux.epoll_ctl(self.epoll_fd, linux.EPOLL.CTL_ADD, fd, &ev);
        self.registered_count += 1;
        return @ptrFromInt(@as(usize, @intCast(fd)) + 1);
    }

    fn removeFdCb(ctx: ?*anyopaque, fd: i32, _: sgtg2_pool.WatchHandle) void {
        const self: *EpollFdWatcher = @ptrCast(@alignCast(ctx orelse return));
        if (self.epoll_fd < 0 or fd < 0) return;
        _ = linux.epoll_ctl(self.epoll_fd, linux.EPOLL.CTL_DEL, fd, null);
        self.removed_count += 1;
    }
};

// ---------------------------------------------------------------------------
// Output rendering: DrawList -> SoftRaster, GLES offscreen, or DRM scanout
// ---------------------------------------------------------------------------

pub const RenderMode = enum {
    /// No composition (the default; tests that only exercise protocol).
    none,
    /// Pure-Zig SoftRaster into a CPU framebuffer (no GPU, no libc).
    soft,
    /// GLES2 through egl_gles.Gpu (-Dnative_gpu): offscreen when headless,
    /// GBM scanout buffers + atomic page flips on DRM.
    gpu,
};

/// The draw list's capacity: commands past it are dropped and counted.
pub const MAX_DRAW_CMDS = 16384;

const SoftSurface = struct {
    pixels: []u32 = &.{},
    width: u32 = 0,
    height: u32 = 0,
    has_alpha: bool = false,
};

pub const FrameReport = struct {
    rendered: bool = false,
    /// Drawn only where `OutputRenderer.damage` said (else the whole output).
    partial: bool = false,
    /// Pixels repainted (the damage, or the output).
    repaint_px: u64 = 0,
    /// The wallpaper's glass blur was built this frame.
    bg_built: bool = false,
    /// The damage check compared this frame with a full redraw; how many
    /// pixels differed.
    checked: bool = false,
    mismatch_px: u64 = 0,
    cmds: usize = 0,
    dropped: usize = 0,
    skipped: usize = 0,
    committed: bool = false,
    /// The committed frame waited on a GPU sync_file (IN_FENCE_FD).
    in_fence: bool = false,
    /// The kernel returned an OUT_FENCE_PTR sync_file for the committed frame.
    out_fence: bool = false,
    /// Draw plus glFinish, in us, on a sampled frame (GL_TIME_ELAPSED is
    /// wrong on AGX, T405): perf's :gpu-p50-us and :gpu-p99-us.
    gpu_us: ?u32 = null,
};

/// Composes one output: builds a DrawList from mapped surfaces and SGTG v2
/// slabs, executes it on the CPU or the GPU, and on DRM queues the result
/// with an atomic commit (modeset first, then page flips with fences).
pub const OutputRenderer = struct {
    mode: RenderMode = .none,
    width: u32 = 0,
    height: u32 = 0,
    clear: dl.Color = .{ .r = 0.05, .g = 0.06, .b = 0.08, .a = 1 },
    atlas: ?*font.FontAtlas = null,
    cmds: []dl.Cmd = &.{},
    list: dl.DrawList = .{ .width = 0, .height = 0, .clear = .{}, .cmds = &.{} },
    dirty: bool = true,
    frames: u64 = 0,
    /// When renderScanout next times a frame with glFinish (once a second,
    /// so the CPU waits for the GPU on one frame in 60).
    gpu_sample_ns: u64 = 0,

    // soft
    soft_fb: []u32 = &.{},
    soft_surfaces: [wl_server.MAX_SURFACES]SoftSurface = @splat(.{}),
    /// The wallpaper's pixels (soft) or its size (gpu: the texture is egl's).
    wallpaper: SoftSurface = .{},
    has_wallpaper: bool = false,
    /// The pointer's image (soft) or its size (gpu: the texture is egl's).
    cursor: SoftSurface = .{},

    // gpu
    gpu: egl.Gpu = .{},
    gpu_ready: bool = false,
    offscreen: egl.Target = .{},

    // drm scanout
    pipe: ?drm_dcp.OutputPipe = null,
    mode_blob: u32 = 0,
    scanout: [drm_dcp.ScanoutState.SLOTS]egl.ScanoutBuffer = @splat(.{}),
    fb_ids: [drm_dcp.ScanoutState.SLOTS]u32 = @splat(0),
    out_fences: [drm_dcp.ScanoutState.SLOTS]i32 = @splat(-1),
    out_fence_slot: i32 = -1,
    state: drm_dcp.ScanoutState = .{},
    /// The overlay plane's content for scanout commits (off by default).
    plan: drm_dcp.DcpPlanePlan = .{},
    /// The last compose was of a locked session: nothing but the lock
    /// surface reaches the screen, not even a video on the overlay plane.
    locked: bool = false,
    /// True whenever biogate SAO is active: disables Apple DCP hardware overlay
    /// plane and direct scanout so no video subsurface can occlude SAO in hardware.
    sao_active: bool = false,
    /// A mirror (hotplugged) output: it draws with this renderer's surfaces,
    /// wallpaper, atlas and GPU context into its own framebuffer or target.
    share: ?*OutputRenderer = null,

    /// Damage-limited redraws (the adapter's plan): repaint only this
    /// physical-px region next render; null repaints the whole output.
    damage: ?dl.Rect = null,
    /// Keep glass blurs across frames (the wallpaper's and live ones by
    /// key); mirrors and the standalone compositor rebuild them each frame.
    cache_glass: bool = false,
    soft_glass: dl.SoftGlassCache = .{},
    /// Compare each damage-limited frame with a full redraw that rebuilds
    /// every blur (set-damage-check!); headless targets only.
    damage_check: bool = false,
    check_fb: []u32 = &.{},
    check_px: []u32 = &.{},
    check_target: egl.Target = .{},
    /// What each scanout buffer missed since it was last drawn into.
    slot_damage: [drm_dcp.ScanoutState.SLOTS]dl.Rect = @splat(.{}),
    slot_full: [drm_dcp.ScanoutState.SLOTS]bool = @splat(true),

    const gpa = std.heap.page_allocator;

    /// The renderer that owns surfaces, wallpaper and the GPU context.
    fn res(self: *OutputRenderer) *OutputRenderer {
        return self.share orelse self;
    }

    /// A `width` x `height` mirror of `primary`'s resources (initMirror's
    /// output draws its own list; deinit leaves `primary` alone).
    pub fn initMirror(self: *OutputRenderer, primary: *OutputRenderer, width: u32, height: u32) !void {
        self.* = .{ .share = primary, .clear = primary.clear, .atlas = primary.atlas };
        self.mode = primary.mode;
        self.width = width;
        self.height = height;
        if (self.mode == .none) return;
        self.cmds = try gpa.alloc(dl.Cmd, MAX_DRAW_CMDS);
        errdefer self.deinitMirror();
        self.list = dl.DrawList.init(self.cmds, width, height, self.clear);
        switch (self.mode) {
            .none => {},
            .soft => self.soft_fb = try gpa.alloc(u32, @as(usize, width) * height),
            .gpu => {
                if (!primary.gpu_ready) return error.NoGpu;
                self.offscreen = try primary.gpu.createOffscreenTarget(width, height);
            },
        }
    }

    fn deinitMirror(self: *OutputRenderer) void {
        const p = self.share orelse return;
        if (self.soft_fb.len > 0) gpa.free(self.soft_fb);
        self.soft_fb = &.{};
        if (self.offscreen.fbo != 0 and p.gpu_ready) p.gpu.destroyTarget(&self.offscreen);
        if (self.cmds.len > 0) gpa.free(self.cmds);
        self.cmds = &.{};
        self.* = .{};
    }

    /// Allocate the draw list (and the soft framebuffer, or the GPU) for a
    /// `width` x `height` output. `drm_fd` >= 0 creates GBM on that device.
    pub fn init(self: *OutputRenderer, mode: RenderMode, width: u32, height: u32, drm_fd: i32) !void {
        self.mode = mode;
        self.width = width;
        self.height = height;
        if (mode == .none) return;
        self.cmds = try gpa.alloc(dl.Cmd, MAX_DRAW_CMDS);
        self.list = dl.DrawList.init(self.cmds, width, height, self.clear);
        switch (mode) {
            .none => {},
            .soft => self.soft_fb = try gpa.alloc(u32, @as(usize, width) * height),
            .gpu => {
                try self.gpu.init(.{ .drm_fd = drm_fd });
                self.gpu_ready = true;
                if (drm_fd < 0) self.offscreen = try self.gpu.createOffscreenTarget(width, height);
            },
        }
    }

    pub fn deinit(self: *OutputRenderer, drm: ?*const drm_dcp.DrmDevice) void {
        if (self.share != null) return self.deinitMirror();
        for (&self.soft_surfaces) |*s| self.dropSoft(s);
        self.dropSoft(&self.wallpaper);
        self.has_wallpaper = false;
        self.dropSoft(&self.cursor);
        self.soft_glass.deinit();
        if (self.check_fb.len > 0) gpa.free(self.check_fb);
        if (self.check_px.len > 0) gpa.free(self.check_px);
        self.check_fb = &.{};
        self.check_px = &.{};
        if (self.check_target.fbo != 0 and self.gpu_ready) self.gpu.destroyTarget(&self.check_target);
        if (self.soft_fb.len > 0) gpa.free(self.soft_fb);
        self.soft_fb = &.{};
        for (&self.out_fences) |*f| closeFd(f);
        if (self.gpu_ready) {
            for (&self.scanout, &self.fb_ids) |*sb, *fb| {
                if (fb.* != 0) if (drm) |d| {
                    _ = d.rmFb(fb.*);
                };
                fb.* = 0;
                if (sb.bo != null) self.gpu.freeScanout(sb);
            }
            if (self.offscreen.fbo != 0) self.gpu.destroyTarget(&self.offscreen);
            self.gpu.deinit();
            self.gpu_ready = false;
        }
        if (self.mode_blob != 0) if (drm) |d| {
            _ = d.destroyPropBlob(self.mode_blob);
        };
        self.mode_blob = 0;
        if (self.cmds.len > 0) gpa.free(self.cmds);
        self.cmds = &.{};
        self.mode = .none;
    }

    fn closeFd(fd: *i32) void {
        if (fd.* >= 0) _ = linux.close(fd.*);
        fd.* = -1;
    }

    fn dropSoft(_: *OutputRenderer, s: *SoftSurface) void {
        if (s.pixels.len > 0) gpa.free(s.pixels);
        s.* = .{};
    }

    /// wl_server.CommitHook: copy or import what a surface committed.
    pub fn commitHook(self: *OutputRenderer) wl_server.CommitHook {
        return .{ .ctx = @ptrCast(self), .func = onCommit };
    }

    fn onCommit(ctx: ?*anyopaque, idx: u16, buf: wl_server.CommittedBuffer) void {
        const self: *OutputRenderer = @ptrCast(@alignCast(ctx orelse return));
        if (idx >= wl_server.MAX_SURFACES) return;
        self.dirty = true;
        switch (buf) {
            .none => {
                self.dropSoft(&self.soft_surfaces[idx]);
                if (self.gpu_ready) self.gpu.dropSurface(idx);
            },
            .shm => |s| switch (self.mode) {
                .none => {},
                .soft => {
                    const w: u32 = @intCast(s.width);
                    const h: u32 = @intCast(s.height);
                    const ss = &self.soft_surfaces[idx];
                    if (ss.width != w or ss.height != h) {
                        self.dropSoft(ss);
                        ss.pixels = gpa.alloc(u32, @as(usize, w) * h) catch return;
                        ss.width = w;
                        ss.height = h;
                    }
                    ss.has_alpha = egl.formatHasAlpha(egl.shmFormatToFourcc(s.format));
                    if (!egl.copyShmToArgb(s.pixels, s.format, w, h, @intCast(s.stride), ss.pixels)) self.dropSoft(ss);
                },
                .gpu => _ = self.gpu.uploadShm(idx, s.pixels, s.format, s.width, s.height, s.stride),
            },
            .dmabuf => |b| if (self.gpu_ready) {
                const desc = dmabufDesc(b);
                _ = self.gpu.importDmabuf(idx, &desc);
            },
        }
    }

    /// sgtg2_pool.TexOps for SGTG v2 images when the GPU is up.
    pub fn texOps(self: *const OutputRenderer) ?sgtg2_pool.TexOps {
        if (!self.gpu_ready or !egl.enabled) return null;
        return .{ .uploadRgba = egl.Gpu.uploadRgbaTex, .deleteTex = egl.Gpu.deleteTex };
    }

    fn imageLookup(ctx: ?*anyopaque, surface_id: u64, image_id: u32) ?dl.TexSource {
        const pool: *sgtg2_pool.Sgtg2Pool = @ptrCast(@alignCast(ctx orelse return null));
        const im = pool.findImageTex(surface_id, image_id) orelse return null;
        return .{ .gl = .{ .name = im.gl_tex, .external = im.gl_target != egl.GL_TEXTURE_2D } };
    }

    fn softLookup(ctx: ?*anyopaque, src: dl.TexSource) ?dl.SoftImage {
        const me: *OutputRenderer = @ptrCast(@alignCast(ctx orelse return null));
        const self = me.res();
        return switch (src) {
            .surface => |idx| blk: {
                if (idx >= wl_server.MAX_SURFACES) break :blk null;
                const s = &self.soft_surfaces[idx];
                if (s.pixels.len == 0) break :blk null;
                break :blk .{ .pixels = s.pixels, .width = s.width, .height = s.height, .stride_px = s.width, .has_alpha = s.has_alpha };
            },
            .gl => null,
            .wallpaper => if (self.wallpaper.pixels.len == 0) null else .{ .pixels = self.wallpaper.pixels, .width = self.wallpaper.width, .height = self.wallpaper.height, .stride_px = self.wallpaper.width, .has_alpha = false },
            .cursor => if (self.cursor.pixels.len == 0) null else .{ .pixels = self.cursor.pixels, .width = self.cursor.width, .height = self.cursor.height, .stride_px = self.cursor.width, .has_alpha = true },
            .cursor_atlas => blk: {
                const px = dl.cursor_atlas.sharedPixels();
                if (px.len == 0) break :blk null;
                break :blk .{ .pixels = px, .width = dl.cursor_atlas.ATLAS_W, .height = dl.cursor_atlas.ATLAS_H, .stride_px = dl.cursor_atlas.ATLAS_W, .has_alpha = true };
            },
        };
    }

    /// The pointer's image for the `.cursor` texture source: `argb`,
    /// premultiplied rows of `width` x `height` (an XCursor image).
    pub fn setCursorImage(self: *OutputRenderer, argb: []const u32, width: u32, height: u32) bool {
        const n = @as(usize, width) * height;
        if (n == 0 or argb.len < n) return false;
        self.dropSoft(&self.cursor);
        switch (self.mode) {
            .none => return false,
            .soft => {
                const px = gpa.alloc(u32, n) catch return false;
                @memcpy(px, argb[0..n]);
                self.cursor.pixels = px;
            },
            .gpu => if (!self.gpu_ready or !self.gpu.setCursorImage(argb[0..n], width, height)) return false,
        }
        self.cursor.width = width;
        self.cursor.height = height;
        self.cursor.has_alpha = true;
        self.dirty = true;
        return true;
    }

    /// Show `rgb` (packed rows of a `width` x `height` image) under every
    /// window, covering the output as wlroots' renderer does (scene.coverRect).
    pub fn setWallpaper(self: *OutputRenderer, rgb: []const u8, width: u32, height: u32) bool {
        const n = @as(usize, width) * height;
        if (n == 0 or rgb.len < n * 3) return false;
        self.dropSoft(&self.wallpaper);
        self.has_wallpaper = false;
        switch (self.mode) {
            .none => return false,
            .soft => {
                const px = gpa.alloc(u32, n) catch return false;
                for (px, 0..) |*p, i| p.* = 0xFF000000 | (@as(u32, rgb[i * 3]) << 16) | (@as(u32, rgb[i * 3 + 1]) << 8) | rgb[i * 3 + 2];
                self.wallpaper.pixels = px;
            },
            .gpu => if (!self.gpu_ready or !self.gpu.setWallpaper(rgb, width, height)) return false,
        }
        self.wallpaper.width = width;
        self.wallpaper.height = height;
        self.has_wallpaper = true;
        self.soft_glass.invalidateAll();
        self.dirty = true;
        return true;
    }

    /// Liquid Glass for composeWith: the scene's look (render/scene.malm),
    /// under :glass windows and under UI cards that ask for :blur.
    pub const GlassLook = struct {
        windows: ?dl.GlassParams = null,
        cards: ?dl.GlassParams = null,
        /// segel's UiMotion shift (card glass keys).
        ui_shift: usize = 0,
    };

    /// What a locked session shows where the lock surface has no buffer.
    pub const lock_clear: dl.Color = .{ .r = 0, .g = 0, .b = 0, .a = 1 };

    /// Build this frame's draw list: each placed window (physical px) shows
    /// its SGTG v2 slab when one is bound, else its surface's last buffer.
    /// While the session is locked (ext-session-lock) it shows only the lock
    /// surface over the whole output, or black, so no window's pixels leak.
    pub fn compose(self: *OutputRenderer, wl: *const wl_server.NativeWaylandServer, pool: *sgtg2_pool.Sgtg2Pool, wins: []const scene_mod.PlacedWindow, scale: i32) void {
        self.composeWith(wl, pool, wins, @floatFromInt(@max(scale, 1)), 0, .{}, null, .{});
    }

    /// Which wl_server surface slot shows window `win_id` (null: none yet).
    /// The default is the standalone compositor's: window id = toplevel slot + 1.
    pub const SurfaceOf = struct {
        ctx: ?*const anyopaque = null,
        func: ?*const fn (ctx: ?*const anyopaque, wl: *const wl_server.NativeWaylandServer, win_id: u64) ?u16 = null,

        fn get(self: SurfaceOf, wl: *const wl_server.NativeWaylandServer, win_id: u64) ?u16 {
            if (self.func) |f| return f(self.ctx, wl, win_id);
            const ti = win_id -% 1;
            if (ti >= wl.toplevels.len) return null;
            return wl.toplevels[ti].surface_idx;
        }
    };

    /// compose at a fractional `scale` (logical to physical px) with windows'
    /// corners rounded to `radius` logical px, finding each window's surface
    /// with `surface_of`, then `ui_tree` (segel's tab bars, launcher,
    /// notifications, hints) over the windows; the wallpaper under them all
    /// and Liquid Glass under what `glass` says.
    pub fn composeWith(self: *OutputRenderer, wl: *const wl_server.NativeWaylandServer, pool: *sgtg2_pool.Sgtg2Pool, wins: []const scene_mod.PlacedWindow, scale: f32, radius: f32, surface_of: SurfaceOf, ui_tree: ?*const ui.UiTree, glass: GlassLook) void {
        self.locked = wl.session_locked;
        if (self.locked) {
            self.list.reset(self.width, self.height, lock_clear);
            const full: dl.Rect = .{ .x = 0, .y = 0, .w = @floatFromInt(self.width), .h = @floatFromInt(self.height) };
            if (wl.lockSurfaceIdx()) |sidx| self.list.addSurface(sidx, full, if (wl.surfaceViewOf(sidx)) |v| v.uv() else .{ 0, 0, 1, 1 }, true, 0);
            return;
        }
        self.list.reset(self.width, self.height, self.clear);
        const s: f32 = if (scale > 0) scale else 1;
        const r0 = self.res();
        if (self.share != null) self.atlas = r0.atlas;
        const images: dl.ImageLookup = if (r0.gpu_ready) .{ .ctx = @ptrCast(pool), .find = imageLookup } else .{};
        if (r0.has_wallpaper) {
            const out = self.list.output();
            const c = scene_mod.coverRect(@intCast(r0.wallpaper.width), @intCast(r0.wallpaper.height), out.w, out.h);
            const wp: dl.TexCmd = .{ .src = .wallpaper, .rect = .{ .x = c.x, .y = c.y, .w = c.w, .h = c.h }, .has_alpha = false, .clip = out };
            self.list.wallpaper = wp;
            self.list.addTexture(wp);
        }
        // Layer shells: background and bottom under the windows.
        self.addLayers(wl, s, 1);
        for (wins) |w| {
            const rect: dl.Rect = .{
                .x = @as(f32, @floatFromInt(w.x)) * s,
                .y = @as(f32, @floatFromInt(w.y)) * s,
                .w = @as(f32, @floatFromInt(w.w)) * s,
                .h = @as(f32, @floatFromInt(w.h)) * s,
            };
            const r = if (w.fullscreen) 0 else radius * s;
            // scene.glassy: glass on, the window asks for it, not fullscreen.
            // Tiled windows only have the wallpaper behind them.
            const pane = if (glass.windows) |base| (if (w.glass and !w.fullscreen) self.list.addGlassKeyed(rect, r, w.opacity, dl.scaledGlass(w.glass_over.apply(base), s), self.list.output(), w.win_id, !w.floating) else null) else null;
            defer self.list.addGlassRim(pane);
            if (pool.snapshotFor(w.win_id)) |snap| {
                self.list.addSgtg2(.{ .surface_id = snap.surface_id, .hdr = &snap.slab.hdr, .meta = snap.res.meta, .slot = snap.res.slot }, rect, 1.0, self.atlas, images);
                continue;
            }
            const sidx = surface_of.get(wl, w.win_id) orelse continue;
            if (sidx >= wl.surfaces.len or !wl.surfaces[sidx].used) continue;
            // Only the window's part of the surface fills the slot: a
            // shadow a client draws around it (Chrome, GTK) stays outside,
            // as pointer input maps it (native_adapter updatePointerFocus).
            const surf = &wl.surfaces[sidx];
            const view = wl_server.windowView(surf.current, surf.buf_w, surf.buf_h);
            // On whole output pixels, so a buffer drawn 1:1 at a fractional
            // scale samples texel centres (1-px stripes stay sharp, as wlroots).
            const px = pixelSnap(rect);
            const f = surfaceFrame(rect, view, s);
            var tree: [48]wl_server.TreeSurface = undefined;
            const tn = wl.surfaceTree(sidx, &tree);
            for (tree[0..tn]) |t| if (t.below) self.list.addTexture(.{ .src = .{ .surface = t.surface_idx }, .rect = treeRect(f, t), .uv = t.uv, .has_alpha = true, .clip = rect });
            self.list.addTexture(.{ .src = .{ .surface = sidx }, .rect = px, .uv = if (view) |v| v.uv() else .{ 0, 0, 1, 1 }, .has_alpha = true, .radius = r, .clip = rect });
            // Its subsurfaces (video, Chrome's bubbles), inside its box.
            // Subsurfaces keep the exact frame: each is its own buffer, and
            // the slot's rounding would shift or stretch a small one.
            for (tree[0..tn]) |t| if (!t.popup and !t.below) self.list.addTexture(.{ .src = .{ .surface = t.surface_idx }, .rect = treeRect(f, t), .uv = t.uv, .has_alpha = true, .clip = rect });
        }
        // Popups (menus, dropdowns) above every window, clipped to the output.
        for (wins) |w| {
            if (pool.snapshotFor(w.win_id) != null) continue;
            const sidx = surface_of.get(wl, w.win_id) orelse continue;
            if (sidx >= wl.surfaces.len or !wl.surfaces[sidx].used) continue;
            const rect: dl.Rect = .{ .x = @as(f32, @floatFromInt(w.x)) * s, .y = @as(f32, @floatFromInt(w.y)) * s, .w = @as(f32, @floatFromInt(w.w)) * s, .h = @as(f32, @floatFromInt(w.h)) * s };
            const surf = &wl.surfaces[sidx];
            const f = surfaceFrame(rect, wl_server.windowView(surf.current, surf.buf_w, surf.buf_h), s);
            var tree: [48]wl_server.TreeSurface = undefined;
            const tn = wl.surfaceTree(sidx, &tree);
            for (tree[0..tn]) |t| if (t.popup) self.list.addTexture(.{ .src = .{ .surface = t.surface_idx }, .rect = treeRect(f, t), .uv = t.uv, .has_alpha = true, .clip = self.list.output() });
        }
        // Top layer shells over the windows, under segel's UI; overlay over all.
        self.addLayers(wl, s, 2);
        self.list.ui_shift = glass.ui_shift;
        if (ui_tree) |t| self.list.addUiTree(t, s, self.atlas, glass.cards);
        self.addLayers(wl, s, 3);
    }

    /// `r` with its corner and its size each rounded to whole output pixels,
    /// as wlr_scene places a buffer. A client at a fractional scale crops its
    /// buffer to round(logical size x scale) px, so only a slot of exactly
    /// that size samples it 1:1; rounding both edges instead can make it a
    /// pixel wider, and the 1-texel drift greys 1-px detail.
    fn pixelSnap(r: dl.Rect) dl.Rect {
        return .{ .x = @round(r.x), .y = @round(r.y), .w = @round(r.w), .h = @round(r.h) };
    }

    /// Draw the configured layer surfaces of zwlr layer LAYER (0 background,
    /// 1 bottom, 2 top, 3 overlay; LAYER 1 takes 0 and 1) that have a
    /// buffer, where wl_server.arrangeLayers places them, at scale S.
    fn addLayers(self: *OutputRenderer, wl: *const wl_server.NativeWaylandServer, s: f32, layer: u32) void {
        const out = self.list.output();
        const arr = wl_server.arrangeLayers(&wl.layer_surfaces, out.w / s, out.h / s);
        for (wl.layer_surfaces, 0..) |ls, i| {
            if (if (layer == 1) ls.layer > 1 else ls.layer != layer) continue;
            const v = wl.surfaceViewOf(ls.surface_idx) orelse continue;
            const b = arr.boxes[i] orelse continue;
            const rect: dl.Rect = .{ .x = b[0] * s, .y = b[1] * s, .w = v.sw * s, .h = v.sh * s };
            self.list.addTexture(.{ .src = .{ .surface = ls.surface_idx }, .rect = rect, .uv = v.uv(), .has_alpha = true, .clip = out });
        }
    }

    /// Where the toplevel surface of a window drawn in slot RECT (VIEW of it
    /// shown) has its top-left, physical px, and the px per surface unit
    /// across and down: the shadow the view leaves out lies left and up.
    fn surfaceFrame(rect: dl.Rect, view: ?wl_server.WindowView, s: f32) [4]f32 {
        const v = view orelse return .{ rect.x, rect.y, s, s };
        const kx = if (v.w > 0) rect.w / v.w else s;
        const ky = if (v.h > 0) rect.h / v.h else s;
        return .{ rect.x - v.x * kx, rect.y - v.y * ky, kx, ky };
    }

    /// Where tree surface `t` goes, physical px, given its toplevel's surfaceFrame F.
    fn treeRect(f: [4]f32, t: wl_server.TreeSurface) dl.Rect {
        return .{ .x = f[0] + @as(f32, @floatFromInt(t.x)) * f[2], .y = f[1] + @as(f32, @floatFromInt(t.y)) * f[3], .w = @as(f32, @floatFromInt(t.w)) * f[2], .h = @as(f32, @floatFromInt(t.h)) * f[3] };
    }

    /// Render the Secure Attention Overlay in the final top-most compositor pass
    /// and suppress Apple DCP hardware overlay plane + direct scanout while active.
    pub fn composeSao(self: *OutputRenderer, ctrl: *const sao_mod.SaoController, scale: f32, glass: ?dl.GlassParams) void {
        self.sao_active = ctrl.blocksUntrustedIo();
        if (self.sao_active) {
            ctrl.renderIntoDrawListEx(&self.list, self.atlas, glass, scale);
        }
    }

    /// Execute the draw list. On DRM (`drm` with a selected pipe) draw into a
    /// free scanout buffer and queue it with an atomic commit.
    pub fn render(self: *OutputRenderer, drm: ?*const drm_dcp.DrmDevice) FrameReport {
        var rep: FrameReport = .{ .cmds = self.list.len, .dropped = self.list.dropped };
        switch (self.mode) {
            .none => return rep,
            .soft => {
                const t: dl.SoftTarget = .{ .pixels = self.soft_fb, .width = self.width, .height = self.height, .stride_px = self.width };
                const tex: dl.SoftTextures = .{ .ctx = @ptrCast(self.res()), .lookup = softLookup };
                const check = self.damage_check and self.damage != null and self.ensureCheckBuffers();
                if (check) {
                    const ref: dl.SoftTarget = .{ .pixels = self.check_fb, .width = self.width, .height = self.height, .stride_px = self.width };
                    _ = dl.rasterizeCached(&self.list, &ref, tex, self.atlas, null);
                }
                self.limitList(self.damage, &rep);
                const st = dl.rasterizeCached(&self.list, &t, tex, self.atlas, if (self.cache_glass) &self.soft_glass else null);
                rep.skipped = st.skipped;
                rep.bg_built = st.bg_built;
                rep.rendered = true;
                if (check) rep.mismatch_px = countDiff(self.soft_fb, self.check_fb);
                rep.checked = check;
            },
            .gpu => {
                const g = self.res();
                if (!g.gpu_ready) return rep;
                if (drm != null and self.pipe != null) return self.renderScanout(drm.?, rep);
                const check = self.damage_check and self.damage != null and self.ensureCheckBuffers();
                if (check) {
                    _ = g.gpu.drawCached(&self.list, &self.check_target, self.atlas, false);
                    _ = g.gpu.readPixels(&self.check_target, self.check_fb);
                }
                self.limitList(self.damage, &rep);
                const t0 = monoNs();
                const st = g.gpu.drawCached(&self.list, &self.offscreen, self.atlas, self.cache_glass);
                g.gpu.finish();
                rep.gpu_us = elapsedUs(t0);
                rep.skipped = st.skipped;
                rep.bg_built = st.bg_built;
                rep.rendered = true;
                if (check) {
                    rep.checked = g.gpu.readPixels(&self.offscreen, self.check_px);
                    if (rep.checked) rep.mismatch_px = countDiff(self.check_px, self.check_fb);
                }
            },
        }
        self.damage = null;
        self.frames += 1;
        self.dirty = false;
        return rep;
    }

    /// Clip this frame's list to `damage` (null: the whole output) and count
    /// what it repaints.
    fn limitList(self: *OutputRenderer, damage: ?dl.Rect, rep: *FrameReport) void {
        if (damage) |d| {
            self.list.limitTo(d);
            const c = self.list.damage.?;
            rep.partial = true;
            rep.repaint_px = @as(u64, @intFromFloat(@ceil(c.w))) * @as(u64, @intFromFloat(@ceil(c.h)));
        } else rep.repaint_px = @as(u64, self.width) * self.height;
    }

    /// The damage check's buffers: the reference frame and a readback.
    fn ensureCheckBuffers(self: *OutputRenderer) bool {
        const n = @as(usize, self.width) * self.height;
        if (self.check_fb.len != n) {
            if (self.check_fb.len > 0) gpa.free(self.check_fb);
            self.check_fb = gpa.alloc(u32, n) catch {
                self.check_fb = &.{};
                return false;
            };
        }
        if (self.mode != .gpu) return true;
        if (self.check_px.len != n) {
            if (self.check_px.len > 0) gpa.free(self.check_px);
            self.check_px = gpa.alloc(u32, n) catch {
                self.check_px = &.{};
                return false;
            };
        }
        const g = self.res();
        if (self.check_target.fbo != 0 and (self.check_target.width != self.width or self.check_target.height != self.height)) g.gpu.destroyTarget(&self.check_target);
        if (self.check_target.fbo == 0) self.check_target = g.gpu.createOffscreenTarget(self.width, self.height) catch return false;
        return true;
    }

    fn countDiff(a: []const u32, b: []const u32) u64 {
        var n: u64 = 0;
        for (a, b) |x, y| n += @intFromBool((x ^ y) & 0x00FFFFFF != 0);
        return n;
    }

    /// Allocate GBM scanout buffers as DRM framebuffers for `pipe`'s mode.
    pub fn setupScanout(self: *OutputRenderer, drm: *const drm_dcp.DrmDevice, pipe: drm_dcp.OutputPipe) !void {
        if (!self.gpu_ready) return error.NoGpu;
        self.pipe = pipe;
        self.mode_blob = drm.createModeBlob(&pipe.mode) orelse return error.ModeBlobFailed;
        self.state = .{ .slot_count = 2 };
        self.slot_full = @splat(true);
        for (0..self.state.slot_count) |i| {
            self.scanout[i] = try self.gpu.allocScanout(pipe.width(), pipe.height(), egl.DRM_FORMAT_XRGB8888);
            const d = &self.scanout[i].desc;
            const mods: [4]u64 = @splat(d.planes[0].modifier);
            self.fb_ids[i] = drm.addFb2(d.width, d.height, d.format, .{ self.scanout[i].handle, 0, 0, 0 }, .{ d.planes[0].pitch, 0, 0, 0 }, .{ d.planes[0].offset, 0, 0, 0 }, mods, if (d.planes[0].modifier != egl.DRM_FORMAT_MOD_INVALID) drm_dcp.DRM_MODE_FB_MODIFIERS else 0) orelse return error.AddFbFailed;
        }
    }

    fn renderScanout(self: *OutputRenderer, drm: *const drm_dcp.DrmDevice, rep_in: FrameReport) FrameReport {
        var rep = rep_in;
        const pipe = &self.pipe.?;
        const slot = self.state.acquire() orelse return rep;
        // The buffer may still be on screen until its out-fence signals.
        if (!drm_dcp.fenceSignaled(self.out_fences[slot])) return rep;
        closeFd(&self.out_fences[slot]);
        // This buffer last showed some frames ago: repaint what changed since.
        for (&self.slot_damage, &self.slot_full) |*sd, *sf| {
            if (self.damage) |d| sd.* = sd.unite(d) else sf.* = true;
        }
        self.damage = null;
        self.limitList(if (self.slot_full[slot]) null else self.slot_damage[slot], &rep);
        self.slot_full[slot] = false;
        self.slot_damage[slot] = .{};
        const t0 = monoNs();
        const st = self.gpu.drawCached(&self.list, &self.scanout[slot].target, self.atlas, self.cache_glass);
        if (t0 >= self.gpu_sample_ns) {
            self.gpu.finish();
            rep.gpu_us = elapsedUs(t0);
            self.gpu_sample_ns = t0 + std.time.ns_per_s;
        }
        rep.skipped = st.skipped;
        rep.bg_built = st.bg_built;
        rep.rendered = true;
        var in_fence = self.gpu.createFenceFd();
        defer closeFd(&in_fence);
        if (in_fence < 0) self.gpu.finish();
        var out_fence: i32 = -1;
        const frame: drm_dcp.FrameCommit = .{ .primary_fb_id = self.fb_ids[slot], .plan = if (self.locked or self.sao_active) .{} else self.plan, .in_fence_fd = in_fence, .out_fence = &out_fence };
        var batch: drm_dcp.AtomicBatch = .{};
        const built = if (self.state.needs_modeset)
            drm_dcp.buildModeset(&batch, pipe, self.mode_blob, frame)
        else
            drm_dcp.buildPageFlip(&batch, pipe, frame);
        if (built and drm.commitBatchUser(&batch, self.state.commitFlags(), slot)) {
            self.state.committed(slot);
            rep.in_fence = in_fence >= 0;
            rep.out_fence = out_fence >= 0;
            // The previous front leaves the screen when this frame's out-fence signals.
            if (self.state.front) |f| {
                closeFd(&self.out_fences[f]);
                self.out_fences[f] = out_fence;
            } else closeFd(&out_fence);
            rep.committed = true;
        } else {
            closeFd(&out_fence);
            self.state.commitFailed();
        }
        self.frames += 1;
        self.dirty = false;
        return rep;
    }

    /// DPMS (zwlr_output_power_v1) on the scanout CRTC: ACTIVE=0 for off,
    /// ACTIVE=1 for on. Nothing to do without a pipe or while the seat is
    /// paused (resume re-applies it). False when not applied yet: a flip is
    /// still pending (a modeset then fails with EBUSY) or the kernel refused
    /// the commit; the caller retries next step.
    pub fn setPower(self: *OutputRenderer, drm: *const drm_dcp.DrmDevice, on: bool) bool {
        if (self.pipe == null or self.state.paused) return true;
        const pipe = &self.pipe.?;
        const active = self.state.powerCommit(on) orelse {
            self.state.powered(on);
            return true;
        };
        if (self.state.pending != null) return false;
        var batch: drm_dcp.AtomicBatch = .{};
        if (!drm_dcp.buildCrtcPower(&batch, pipe, active, self.mode_blob) or !drm.commitBatch(&batch, drm_dcp.ScanoutState.power_flags)) {
            self.state.commitFailed();
            return false;
        }
        self.state.powered(on);
        if (on) self.dirty = true;
        return true;
    }

    /// The composed pixels as 0xAARRGGBB (soft framebuffer, or read back from the GPU).
    pub fn readback(self: *OutputRenderer, out: []u32) bool {
        if (out.len < @as(usize, self.width) * self.height) return false;
        return switch (self.mode) {
            .none => false,
            .soft => blk: {
                @memcpy(out[0..self.soft_fb.len], self.soft_fb);
                break :blk true;
            },
            .gpu => self.res().gpu_ready and self.res().gpu.readPixels(if (self.pipe != null) &self.scanout[self.state.front orelse 0].target else &self.offscreen, out),
        };
    }
};

/// Turns evdev's per-frame touchpad pinch/swipe deltas into
/// zwp_pointer_gestures_v1 begin/update/end for the focused pointer client:
/// a gesture begins on its first frame; a change of kind, finger count or
/// client cancels it and begins the next; evdev's gesture_end ends it.
pub const GestureTracker = struct {
    const Gesture = wl_server.NativeWaylandServer.Gesture;
    /// Touchpad millimetres to surface-local units (as for 2-finger scroll).
    pub const mm_to_px: f32 = 8.0;

    active: ?Gesture = null,
    fingers: u8 = 0,
    client: usize = 0,
    /// The pinch's scale relative to its begin (the product of frame ratios).
    scale: f32 = 1.0,

    /// Feed one input event; events other than pinch, swipe, hold and gesture_end are ignored.
    pub fn feed(self: *GestureTracker, wl: *wl_server.NativeWaylandServer, target: ?usize, surface_obj_id: u32, time_ms: u32, ev: evdev.EmittedEvent) void {
        switch (ev) {
            .hold_begin => |h| _ = self.want(wl, target, surface_obj_id, time_ms, .hold, h.fingers),
            .hold_end => |e| if (self.active == .hold) self.end(wl, time_ms, e.cancelled),
            .swipe => |s| if (self.want(wl, target, surface_obj_id, time_ms, .swipe, s.fingers)) {
                wl.sendGestureUpdate(self.client, .swipe, time_ms, s.dx_mm * mm_to_px, s.dy_mm * mm_to_px, 1.0, 0);
            },
            .pinch => |p| if (self.want(wl, target, surface_obj_id, time_ms, .pinch, p.fingers)) {
                self.scale *= p.scale_delta;
                wl.sendGestureUpdate(self.client, .pinch, time_ms, p.dx_mm * mm_to_px, p.dy_mm * mm_to_px, self.scale, p.rotation_deg);
            },
            .gesture_end => |e| self.end(wl, time_ms, e.cancelled),
            else => {},
        }
    }

    /// Make `g` with `fingers` to `target` the gesture in progress; false when there is no target.
    fn want(self: *GestureTracker, wl: *wl_server.NativeWaylandServer, target: ?usize, surface_obj_id: u32, time_ms: u32, g: Gesture, fingers: u8) bool {
        if (self.active) |a| {
            if (a == g and self.fingers == fingers and target != null and target.? == self.client) return true;
            self.end(wl, time_ms, true);
        }
        const ci = target orelse return false;
        self.* = .{ .active = g, .fingers = fingers, .client = ci };
        wl.sendGestureBegin(ci, g, time_ms, surface_obj_id, fingers);
        return true;
    }

    pub fn end(self: *GestureTracker, wl: *wl_server.NativeWaylandServer, time_ms: u32, cancelled: bool) void {
        const g = self.active orelse return;
        wl.sendGestureEnd(self.client, g, time_ms, cancelled);
        self.* = .{};
    }
};

/// What drmSyncobjOps works on: the DRM device, and the event loop's epoll
/// that acquire-point eventfds join (-1: none; held commits are polled per step).
pub const DrmSyncobj = struct {
    drm: *const drm_dcp.DrmDevice,
    epoll_fd: i32 = -1,
};

/// linux-drm-syncobj-v1 on the DRM device's timeline syncobj ioctls. Nothing
/// here blocks: acquire points are polled, and watched through eventfds in epoll.
pub fn drmSyncobjOps(s: *const DrmSyncobj) wl_server.SyncobjOps {
    const S = struct {
        fn get(ctx: ?*anyopaque) *const DrmSyncobj {
            return @ptrCast(@alignCast(ctx.?));
        }
        fn import(ctx: ?*anyopaque, fd: i32) ?u32 {
            return get(ctx).drm.syncobjFdToHandle(fd, 0);
        }
        fn ready(ctx: ?*anyopaque, handle: u32, point: u64) bool {
            return get(ctx).drm.syncobjSignaled(handle, point);
        }
        fn watch(ctx: ?*anyopaque, handle: u32, point: u64) i32 {
            const c = get(ctx);
            const rc = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
            if (@as(isize, @bitCast(rc)) < 0) return -1;
            const efd: i32 = @intCast(rc);
            if (!c.drm.syncobjEventfd(handle, point, efd)) {
                _ = linux.close(efd);
                return -1;
            }
            if (c.epoll_fd >= 0) {
                var ev: linux.epoll_event = .{ .events = linux.EPOLL.IN, .data = .{ .fd = efd } };
                _ = linux.epoll_ctl(c.epoll_fd, linux.EPOLL.CTL_ADD, efd, &ev);
            }
            return efd;
        }
        fn unwatch(ctx: ?*anyopaque, fd: i32) void {
            const c = get(ctx);
            if (c.epoll_fd >= 0) _ = linux.epoll_ctl(c.epoll_fd, linux.EPOLL.CTL_DEL, fd, null);
            _ = linux.close(fd);
        }
        fn signal(ctx: ?*anyopaque, handle: u32, point: u64) void {
            _ = get(ctx).drm.syncobjTimelineSignal(handle, point);
        }
        fn destroy(ctx: ?*anyopaque, handle: u32) void {
            _ = get(ctx).drm.syncobjDestroy(handle);
        }
    };
    return .{ .ctx = @ptrCast(@constCast(s)), .import_timeline = S.import, .ready = S.ready, .watch = S.watch, .unwatch = S.unwatch, .signal = S.signal, .destroy_timeline = S.destroy };
}

fn dmabufDesc(b: *const wl_server.Buffer) egl.DmabufDesc {
    var d: egl.DmabufDesc = .{ .width = @intCast(@max(b.width, 0)), .height = @intCast(@max(b.height, 0)), .format = b.format };
    d.plane_count = b.dmabuf_plane_count;
    for (0..@min(b.dmabuf_plane_count, 4)) |i| {
        const p = b.dmabuf_planes[i];
        d.planes[i] = .{ .fd = p.fd, .offset = p.offset, .pitch = p.stride, .modifier = p.modifier };
    }
    return d;
}

/// A window manager over the native stack (full segel, native_adapter.zig):
/// it gets every input event instead of the focused client, places the
/// windows itself, and composes the frame. Null keeps the standalone
/// behaviour (focus the first toplevel, tile side by side, compose them).
pub const Policy = struct {
    ctx: *anyopaque,
    input: *const fn (ctx: *anyopaque, events: []const evdev.EmittedEvent) void,
    compose: *const fn (ctx: *anyopaque) void,
};

pub const NativeCompositor = struct {
    epoll_fd: i32 = -1,
    policy: ?Policy = null,
    sgtg2_watcher: EpollFdWatcher = .{},
    wl: wl_server.NativeWaylandServer = .{},
    drm: drm_dcp.DrmDevice = .{},
    drm_dev_id: i32 = -1,
    seat: session.Session = .none,
    drm_card_buf: [32]u8 = @splat(0),
    hotplug: session.HotplugMonitor = .{},
    evdev_mgr: evdev.EvdevManager = .{},
    sgtg2: sgtg2_pool.Sgtg2Pool = .{},
    scene: scene_mod.Scene = .{},

    tp_cfg: touchpad.Config = .{},
    user_speed: f32 = 0.55,
    natural_scroll: bool = true,
    session_active: bool = true,
    running: bool = true,

    cursor_x: f32 = 640.0,
    cursor_y: f32 = 400.0,
    frame_count: u64 = 0,
    last_page_flip_seq: u32 = 0,
    present: frame_facts.PresentClock = .{},
    last_power_mode: u32 = 1,
    last_locked: bool = false,
    gestures: GestureTracker = .{},
    watched_client_fds: [wl_server.MAX_CLIENTS]i32 = @splat(-1),
    last_layout_hash: u64 = 0,
    placed: [wl_server.MAX_TOPLEVELS]scene_mod.PlacedWindow = undefined,
    placed_count: usize = 0,
    out: OutputRenderer = .{},
    sao: sao_mod.SaoController = .{},
    sao_path_buf: [128]u8 = @splat(0),
    sao_path_len: usize = 0,
    sao_watched_fd: i32 = -1,
    sao_last_active: bool = false,
    /// Hotplugged headless outputs by wl_server output slot (0, the primary,
    /// is `out`): each mirrors the primary's layout at `mirror_scale`.
    mirrors: [wl_server.MAX_OUTPUTS]OutputRenderer = @splat(.{}),
    mirror_scale: [wl_server.MAX_OUTPUTS]f32 = @splat(1.0),
    /// An SGTG v2 slab woke the loop: the adapter repaints the boxes of
    /// the windows whose surfaces woke (damageSgtg2Wakes).
    sgtg2_dirty: bool = false,
    /// drmSyncobjOps' context (points into this struct: the compositor stays put once initialised).
    syncobj: DrmSyncobj = .{ .drm = undefined },
    /// Render node opened headless only for linux-drm-syncobj-v1 (-1 fd: none).
    syncobj_node: drm_dcp.DrmDevice = .{},

    pub fn syncSaoGuards(self: *NativeCompositor) void {
        const active = self.sao.blocksUntrustedIo();
        self.wl.sao_active = active;
        self.evdev_mgr.drop_virtual = active;
        self.out.sao_active = active;
    }

    fn syncSaoWatch(self: *NativeCompositor) void {
        const want = self.sao.sock_fd;
        if (self.sao_watched_fd == want) return;
        if (self.sao_watched_fd >= 0) self.epollDel(self.sao_watched_fd);
        if (want >= 0) self.epollAdd(want);
        self.sao_watched_fd = want;
    }

    /// Fill the screencopy frames waiting in copy() (grim, Cmd+Shift+I's
    /// capture) from the output as it was last shown.
    fn serviceScreencopy(self: *NativeCompositor) void {
        const w: u32 = self.out.width;
        const h: u32 = self.out.height;
        const px = std.heap.page_allocator.alloc(u32, @as(usize, w) * h) catch
            return self.wl.completeScreencopy(null, 0, 0, monoNs());
        defer std.heap.page_allocator.free(px);
        const ok = w > 0 and h > 0 and self.out.readback(px);
        self.wl.completeScreencopy(if (ok) px else null, w, h, monoNs());
    }

    fn tickSao(self: *NativeCompositor, now_ms: i64) void {
        if (self.sao_path_len > 0 and self.sao.sock_fd < 0) {
            _ = self.sao.connectIfNeeded(self.sao_path_buf[0..self.sao_path_len], now_ms);
        }
        self.syncSaoWatch();
        var changed = self.sao.pollSocket(now_ms);
        // pollSocket may close sock_fd on EOF; sync epoll state immediately.
        self.syncSaoWatch();
        if (self.sao.tick(now_ms)) changed = true;
        const active = self.sao.blocksUntrustedIo();
        self.syncSaoGuards();
        // composeSao draws only while it blocks: a line biogate sends while the
        // overlay is hidden (HELLO, a trust phrase) changes nothing on screen.
        if ((changed and active) or active != self.sao_last_active) {
            if (active and !self.sao_last_active and self.policy == null) {
                if (self.wl.focused_client) |fc| self.wl.sendKeyboardLeave(fc, self.wl.focused_surface_id);
            }
            self.sao_last_active = active;
            self.scene.full_damage = true;
            self.out.dirty = true;
        }
    }

    fn epollAdd(self: *const NativeCompositor, fd: i32) void {
        if (self.epoll_fd < 0 or fd < 0) return;
        var ev: linux.epoll_event = .{
            .events = linux.EPOLL.IN | linux.EPOLL.ERR | linux.EPOLL.HUP,
            .data = .{ .fd = fd },
        };
        _ = linux.epoll_ctl(self.epoll_fd, linux.EPOLL.CTL_ADD, fd, &ev);
    }

    fn epollDel(self: *const NativeCompositor, fd: i32) void {
        if (self.epoll_fd < 0 or fd < 0) return;
        _ = linux.epoll_ctl(self.epoll_fd, linux.EPOLL.CTL_DEL, fd, null);
    }

    /// Initialize headless native compositor (zero DRM/seatd required; full Wayland + SGTG v2 + epoll + evdev).
    pub fn initHeadless(self: *NativeCompositor, cfg: Config) !void {
        try self.initCore(cfg);
        errdefer self.deinit();
        try self.initRenderer(cfg, -1);
        if (cfg.render != .none) self.enableHeadlessSyncobj();
    }

    /// Headless has no KMS card, so explicit sync runs on the render node's syncobjs.
    fn enableHeadlessSyncobj(self: *NativeCompositor) void {
        const rc = linux.open("/dev/dri/renderD128", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
        if (@as(isize, @bitCast(rc)) < 0) return;
        self.syncobj_node = drm_dcp.DrmDevice.init(@intCast(rc));
        if (!self.syncobj_node.supportsSyncobjTimeline()) return self.syncobj_node.close();
        self.syncobj = .{ .drm = &self.syncobj_node, .epoll_fd = self.epoll_fd };
        self.wl.syncobj_ops = drmSyncobjOps(&self.syncobj);
    }

    /// Compose frames with `cfg.render` into `fd`'s GBM device (or offscreen with -1).
    fn initRenderer(self: *NativeCompositor, cfg: Config, drm_fd: i32) !void {
        if (cfg.render == .none) return;
        try self.out.init(cfg.render, @intCast(self.wl.output_w), @intCast(self.wl.output_h), drm_fd);
        if (cfg.text) {
            const a = try std.heap.page_allocator.create(font.FontAtlas);
            a.init();
            if (a.isReady()) self.out.atlas = a else {
                a.deinit();
                std.heap.page_allocator.destroy(a);
            }
        }
        self.wl.commit_hook = self.out.commitHook();
        self.sgtg2.setTexOps(self.out.texOps());
    }

    fn initCore(self: *NativeCompositor, cfg: Config) !void {
        self.* = .{};
        hotswap.initDefaults();
        const ep_rc = linux.epoll_create1(linux.EPOLL.CLOEXEC);
        if (@as(isize, @bitCast(ep_rc)) < 0) return error.EpollCreateFailed;
        self.epoll_fd = @intCast(ep_rc);
        self.sgtg2_watcher = .{ .epoll_fd = self.epoll_fd };

        self.wl.output_w = cfg.output_w;
        self.wl.output_h = cfg.output_h;
        self.wl.output_scale = cfg.output_scale;
        self.wl.output_scale_120 = cfg.output_scale_120;
        self.wl.layout = cfg.layout;
        self.user_speed = cfg.pointer_speed;
        self.natural_scroll = cfg.natural_scroll;

        self.evdev_mgr = try evdev.EvdevManager.init();
        self.epollAdd(self.evdev_mgr.epoll_fd);

        if (cfg.wayland_sock_path) |wpath| {
            try self.wl.bindSocket(wpath);
            self.epollAdd(self.wl.listen_fd);
        }

        if (cfg.sgtg2_sock_path) |spath| {
            self.sgtg2.initAtPath(spath, self.sgtg2_watcher.watcher(), null);
        }

        if (cfg.sao_sock_path) |saopath| {
            const n = @min(saopath.len, self.sao_path_buf.len);
            @memcpy(self.sao_path_buf[0..n], saopath[0..n]);
            self.sao_path_len = n;
            _ = self.sao.connectIfNeeded(self.sao_path_buf[0..self.sao_path_len], monoMs());
            self.syncSaoWatch();
        }
    }

    /// Initialize DRM/KMS + session (seatd, else elogind) + uevent hotplug
    /// native compositor (bare-metal Apple M1 DCP). With SEGEL_DRM_CARD set, that
    /// card alone, with no session.
    pub fn initDrm(self: *NativeCompositor, cfg: Config) !void {
        try self.initCore(cfg);
        errdefer self.deinit();

        if (try session.openNamedCard()) |fd| {
            // No seat, so no input devices and no VT switches either.
            self.drm = drm_dcp.DrmDevice.init(fd);
        } else {
            self.seat = try session.Session.open(.{ .seatd_sock_path = cfg.seatd_sock_path, .dbus_sock_path = cfg.dbus_sock_path });
            self.epollAdd(self.seat.fd());
            self.session_active = self.seat.isActive();

            const card = cfg.drm_card_path orelse session.detectKmsCard(&self.drm_card_buf);
            const opened = try self.seat.openDevice(card);
            self.drm_dev_id = opened.device_id;
            self.drm = drm_dcp.DrmDevice.init(opened.fd);
        }
        self.enableSyncobj();
        const topo = self.drm.discoverTopology();
        for (topo.connectors[0..topo.connector_count]) |conn| {
            if (conn.connected and conn.pref_w > 0 and conn.pref_h > 0) {
                self.wl.output_w = @intCast(conn.pref_w);
                self.wl.output_h = @intCast(conn.pref_h);
                break;
            }
        }
        self.epollAdd(self.drm.fd);
        try self.initRenderer(cfg, if (cfg.render == .gpu) self.drm.fd else -1);
        if (cfg.render == .gpu) {
            const pipe = drm_dcp.selectOutputPipe(&topo) orelse return error.NoOutputPipe;
            try self.out.setupScanout(&self.drm, pipe);
        }

        if (session.HotplugMonitor.open()) |hp| {
            self.hotplug = hp;
            self.epollAdd(self.hotplug.fd);
        } else |_| {}

        _ = self.scanInputDevices("/dev/input");
    }

    /// Open a single `/dev/input/eventN` node through the active session (seatd/elogind)
    /// and attach it to `evdev_mgr`. Deduplicates by path and skips real evdev devices
    /// with no key/pointer/touchpad/switch capability.
    pub fn openInputDevice(self: *NativeCompositor, path: []const u8) bool {
        if (self.seat.fd() < 0) return false;
        if (self.evdev_mgr.findByPath(path) != null) return false;
        const opened = self.seat.openDevice(path) catch |err| {
            // Silent, this left a restarted roder's keyboard unattached with nothing in the log.
            var lbuf: [256]u8 = undefined;
            if (std.fmt.bufPrint(&lbuf, "segel: input: cannot open {s}: {s}\n", .{ path, @errorName(err) })) |line| {
                _ = linux.write(2, line.ptr, line.len);
            } else |_| {}
            return false;
        };
        var dev = evdev.EvdevDevice.initFromFd(opened.fd);
        if (dev.is_evdev and dev.kind == .unknown) {
            dev.close();
            _ = self.seat.closeDevice(opened.device_id);
            return false;
        }
        dev.km.layout = self.wl.layout;
        const slot = self.evdev_mgr.addDevice(dev, opened.device_id, path) orelse {
            dev.close();
            _ = self.seat.closeDevice(opened.device_id);
            return false;
        };
        self.evdev_mgr.slots[slot].session_owned = true;
        const attached = &self.evdev_mgr.slots[slot].dev;
        if (attached.name_len > 0) {
            var lbuf: [256]u8 = undefined;
            if (std.fmt.bufPrint(&lbuf, "segel: input: {s} \"{s}\" ({s})\n", .{ @tagName(attached.kind), attached.name(), path })) |line| {
                _ = linux.write(2, line.ptr, line.len);
            } else |_| {}
        }
        return true;
    }

    /// Enumerate all `eventN` nodes in `dir_path` (sorted ascending) and open each via the session.
    pub fn scanInputDevices(self: *NativeCompositor, dir_path: [*:0]const u8) usize {
        var nums: [evdev.EvdevManager.MAX_DEVICES * 2]u32 = undefined;
        const count = session.listInputEventNodes(dir_path, &nums);
        const dir_slice = std.mem.span(dir_path);
        var opened: usize = 0;
        for (nums[0..count]) |num| {
            var pbuf: [160]u8 = undefined;
            const full = std.fmt.bufPrint(&pbuf, "{s}/event{d}", .{ dir_slice, num }) catch continue;
            if (self.openInputDevice(full)) opened += 1;
        }
        return opened;
    }

    fn reopenPausedInputDevices(self: *NativeCompositor) void {
        if (self.seat.fd() < 0) return;
        for (&self.evdev_mgr.slots) |*s| {
            if (!s.used or !s.paused or s.path_len == 0) continue;
            var pbuf: [128]u8 = s.path_buf;
            const p = pbuf[0..s.path_len];
            const old_id = s.dev_id;
            const opened = self.seat.openDevice(p) catch continue;
            if (old_id >= 0) _ = self.seat.closeDevice(old_id);
            s.dev_id = opened.device_id;
            if (!self.evdev_mgr.resumeDeviceByDevId(opened.device_id, opened.fd)) {
                _ = linux.close(opened.fd);
            }
        }
    }

    pub fn deinit(self: *NativeCompositor) void {
        if (self.sao_watched_fd >= 0) {
            self.epollDel(self.sao_watched_fd);
            self.sao_watched_fd = -1;
        }
        self.sao.deinit();
        self.sgtg2.deinit();
        for (&self.mirrors) |*m| m.deinit(null);
        self.out.deinit(&self.drm);
        if (self.out.atlas) |a| {
            a.deinit();
            std.heap.page_allocator.destroy(a);
            self.out.atlas = null;
        }
        self.wl.commit_hook = .{};
        if (self.seat.fd() >= 0) {
            for (self.evdev_mgr.slots) |s| {
                if (s.used and s.session_owned and s.dev_id >= 0) _ = self.seat.closeDevice(s.dev_id);
            }
        }
        self.evdev_mgr.deinit();
        self.hotplug.close();
        if (self.drm_dev_id >= 0 and self.seat.fd() >= 0) {
            _ = self.seat.closeDevice(self.drm_dev_id);
            self.drm_dev_id = -1;
        }
        self.drm.close();
        self.seat.close();
        self.wl.deinit();
        self.syncobj_node.close();
        if (self.epoll_fd >= 0) {
            _ = linux.close(self.epoll_fd);
            self.epoll_fd = -1;
        }
    }

    /// Attach an external seatd client fd (for deterministic VT-switch testing).
    pub fn attachSeatFd(self: *NativeCompositor, fd: i32) void {
        self.seat = .{ .seatd = session.SeatdClient.initFromFd(fd) };
        self.session_active = self.seat.isActive();
        self.epollAdd(self.seat.fd());
    }

    /// Attach an external elogind D-Bus client fd (for deterministic VT-switch testing).
    pub fn attachElogindFd(self: *NativeCompositor, fd: i32) void {
        self.seat = .{ .elogind = session.ElogindClient.initFromFd(fd) };
        self.session_active = self.seat.isActive();
        self.epollAdd(self.seat.fd());
    }

    /// Attach an external uevent datagram fd (for deterministic hotplug testing).
    pub fn attachHotplugFd(self: *NativeCompositor, fd: i32) void {
        self.hotplug = .{ .fd = fd };
        self.epollAdd(self.hotplug.fd);
    }

    /// Attach an external DRM fd (or mock pipe fd in tests).
    pub fn attachDrmFd(self: *NativeCompositor, fd: i32) void {
        self.drm = drm_dcp.DrmDevice.init(fd);
        self.epollAdd(self.drm.fd);
    }

    /// Snapshot live descriptors for zero-disconnect Phoenix upgrade.
    pub fn exportPhoenix(self: *const NativeCompositor) wl_server.PhoenixSnapshot {
        return self.wl.exportPhoenix(self.drm.fd);
    }

    /// Rehydrate a `NativeCompositor` from a `PhoenixSnapshot` without closing client fds.
    pub fn importPhoenix(self: *NativeCompositor, snap: wl_server.PhoenixSnapshot) !void {
        self.* = .{};
        hotswap.initDefaults();
        const ep_rc = linux.epoll_create1(linux.EPOLL.CLOEXEC);
        if (@as(isize, @bitCast(ep_rc)) < 0) return error.EpollCreateFailed;
        self.epoll_fd = @intCast(ep_rc);
        self.sgtg2_watcher = .{ .epoll_fd = self.epoll_fd };
        self.wl = try wl_server.NativeWaylandServer.importPhoenix(snap);
        self.evdev_mgr = try evdev.EvdevManager.init();
        self.epollAdd(self.evdev_mgr.epoll_fd);
        if (self.wl.listen_fd >= 0) self.epollAdd(self.wl.listen_fd);
        if (snap.drm_fd >= 0) {
            self.drm = drm_dcp.DrmDevice.init(snap.drm_fd);
            self.epollAdd(self.drm.fd);
            self.enableSyncobj();
        }
        self.syncClientEpoll();
    }

    /// Advertise wp_linux_drm_syncobj_manager_v1 when the DRM device has timeline syncobjs.
    fn enableSyncobj(self: *NativeCompositor) void {
        if (!self.drm.supportsSyncobjTimeline()) return;
        self.syncobj = .{ .drm = &self.drm, .epoll_fd = self.epoll_fd };
        self.wl.syncobj_ops = drmSyncobjOps(&self.syncobj);
    }

    fn syncClientEpoll(self: *NativeCompositor) void {
        for (0..wl_server.MAX_CLIENTS) |i| {
            const want: i32 = if (self.wl.clients[i].used) self.wl.clients[i].fd else -1;
            const prev = self.watched_client_fds[i];
            if (prev != want) {
                if (prev >= 0) self.epollDel(prev);
                if (want >= 0) self.epollAdd(want);
                self.watched_client_fds[i] = want;
            }
        }
    }

    fn ensureFocus(self: *NativeCompositor) void {
        if (self.wl.focused_client) |fc| {
            if (fc < wl_server.MAX_CLIENTS and self.wl.clients[fc].used and self.wl.focused_surface_id != 0) return;
        }
        for (self.wl.toplevels) |tl| {
            if (tl.used and tl.surface_idx < self.wl.surfaces.len and self.wl.surfaces[tl.surface_idx].used) {
                const surf_id = self.wl.surfaces[tl.surface_idx].obj_id;
                self.wl.sendKeyboardEnter(tl.client_idx, surf_id, &.{});
                self.wl.sendPointerEnter(tl.client_idx, surf_id, self.cursor_x, self.cursor_y);
                return;
            }
        }
    }

    /// Deliver input to the focused client (only the lock surface's while locked).
    pub fn routeInputEvents(self: *NativeCompositor, events: []const evdev.EmittedEvent) void {
        const log_w: f32 = @floatFromInt(@divTrunc(self.wl.output_w, @max(self.wl.output_scale, 1)));
        const log_h: f32 = @floatFromInt(@divTrunc(self.wl.output_h, @max(self.wl.output_scale, 1)));
        const time_ms: u32 = @truncate(self.frame_count * 16);

        self.wl.notifyActivity(monoMs());
        // Locked: only the lock surface's client gets input (none if its locker died).
        if (self.wl.session_locked) {
            const lc = self.wl.lockSurfaceClient();
            if (lc) |c| if (self.wl.focused_client != c) {
                if (self.wl.focused_client) |old| self.wl.sendKeyboardLeave(old, self.wl.focused_surface_id);
                self.wl.sendKeyboardEnter(c, self.wl.lockSurfaceObjId(), &.{});
            };
            if (lc == null) return;
        } else self.ensureFocus();
        const target_ci = self.wl.focused_client;

        for (events) |ev| {
            switch (ev) {
                .key => |k| {
                    if (target_ci) |ci| {
                        self.wl.sendKeyboardKey(ci, time_ms, k.evdev_code, k.pressed);
                        const depressed: u32 =
                            (if ((k.mods & keymap.km_mod_shift) != 0) @as(u32, 1) else 0) |
                            (if ((k.mods & keymap.km_mod_ctrl) != 0) @as(u32, 4) else 0) |
                            (if ((k.mods & keymap.km_mod_alt) != 0) @as(u32, 8) else 0) |
                            (if ((k.mods & keymap.km_mod_super) != 0) @as(u32, 64) else 0);
                        const locked: u32 = if ((k.mods & keymap.km_mod_caps) != 0) @as(u32, 2) else 0;
                        self.wl.sendKeyboardModifiers(ci, depressed, 0, locked, 0);
                        _ = self.sgtg2.forwardInput(ci + 1, .{
                            .kind = @intFromEnum(sgtg2.InputKind.key),
                            .mods = k.mods,
                            .state = if (k.pressed) 1 else 0,
                            .keysym = k.keysym,
                            .keycode = k.evdev_code,
                        });
                    }
                },
                .pointer_motion => |m| {
                    self.cursor_x = std.math.clamp(self.cursor_x + m.dx, 0.0, log_w);
                    self.cursor_y = std.math.clamp(self.cursor_y + m.dy, 0.0, log_h);
                    if (target_ci) |ci| {
                        self.wl.sendPointerMotion(ci, time_ms, self.cursor_x, self.cursor_y);
                    }
                },
                .pointer_button => |b| {
                    if (target_ci) |ci| {
                        self.wl.sendPointerButton(ci, time_ms, b.button, b.pressed);
                    }
                },
                .scroll => |s| {
                    if (target_ci) |ci| {
                        self.wl.sendPointerAxisBundle(ci, time_ms, @intFromEnum(s.source), s.natural, s.dx, s.dy, s.v120_x, s.v120_y);
                    }
                },
                .scroll_stop => |st| {
                    if (target_ci) |ci| {
                        self.wl.sendPointerAxisStopBundle(ci, time_ms, @intFromEnum(st.source), st.vertical, st.horizontal);
                    }
                },
                .hold_begin, .hold_end, .swipe, .pinch, .gesture_end => self.gestures.feed(&self.wl, target_ci, self.wl.focused_surface_id, time_ms, ev),
                else => {},
            }
        }
    }

    fn deliverInput(self: *NativeCompositor, events: []const evdev.EmittedEvent) void {
        if (self.policy) |p| p.input(p.ctx, events) else self.routeInputEvents(events);
    }

    /// Lazily attach an in-memory virtual evdev device (with Apple SPI Trackpad
    /// calibration defaults for `.touchpad`) for headless injection and trace replay.
    pub fn ensureVirtualEvdev(self: *NativeCompositor, kind: evdev.DeviceKind) ?usize {
        const path = switch (kind) {
            .touchpad => "virtual:touchpad",
            .keyboard => "virtual:keyboard",
            .mouse => "virtual:mouse",
            else => return null,
        };
        if (self.evdev_mgr.findByPath(path)) |idx| return idx;
        var dev: evdev.EvdevDevice = .{ .kind = kind, .fd = -1, .is_virtual = false };
        if (kind == .touchpad) {
            const spi_res = evdev.touchSizeResPerMm(.{ .minimum = 0, .maximum = 5000, .resolution = 0 }, 95.0);
            dev.cal_x = .{ .min = -5600, .max = 5705, .res_per_mm = 95.0 };
            dev.cal_y = .{ .min = -7400, .max = 200, .res_per_mm = 95.0 };
            dev.cal_major_res = spi_res;
            dev.cal_minor_res = spi_res;
            dev.tp.width_mm = dev.cal_x.spanMm();
            dev.tp.height_mm = dev.cal_y.spanMm();
        } else if (kind == .keyboard) {
            dev.km.layout = self.wl.layout;
        }
        return self.evdev_mgr.addVirtualDevice(dev, path);
    }

    /// Inject raw Linux `InputEvent`s through the full production `EvdevManager ->
    /// EvdevDevice -> gesture.malm -> deliverInput -> wl_server` pipeline.
    pub fn injectEvdevEvents(self: *NativeCompositor, kind: evdev.DeviceKind, raw_events: []const evdev.InputEvent) usize {
        const idx = self.ensureVirtualEvdev(kind) orelse return 0;
        var total: usize = 0;
        var offset: usize = 0;
        while (offset < raw_events.len) {
            const chunk_end = @min(offset + 32, raw_events.len);
            var out: [64]evdev.EmittedEvent = undefined;
            const n = self.evdev_mgr.feedDeviceEvents(idx, raw_events[offset..chunk_end], self.tp_cfg, self.user_speed, self.natural_scroll, &out);
            if (n > 0 and self.session_active) self.deliverInput(out[0..n]);
            total += n;
            offset = chunk_end;
        }
        return total;
    }

    /// Tick touchpad deadlines (e.g. 3-finger drag clutch) at `now_ms` and deliver emitted events.
    pub fn tickInputDeadlines(self: *NativeCompositor, now_ms: i64) usize {
        var out: [32]evdev.EmittedEvent = undefined;
        const n = self.evdev_mgr.tickDeadlines(now_ms, &out);
        if (n > 0 and self.session_active) self.deliverInput(out[0..n]);
        return n;
    }

    /// Dump the rolling privacy-safe evdev flight recorder to `path`.
    pub fn dumpInputTrace(self: *const NativeCompositor, path: []const u8) !usize {
        return self.evdev_mgr.dumpTrace(path);
    }

    /// Replay a `.evtrace` file through the full `EvdevManager -> deliverInput` pipeline,
    /// applying the trace header's touchpad calibration first.
    pub fn replayInputTrace(self: *NativeCompositor, path: []const u8) !usize {
        var hdr: evdev.TraceHeader = .{};
        const recs = try std.heap.page_allocator.alloc(evdev.TraceRecord, evdev.EvdevManager.TRACE_CAP);
        defer std.heap.page_allocator.free(recs);
        const count = try evdev.EvdevManager.loadTraceFile(path, &hdr, recs);
        if (self.ensureVirtualEvdev(.touchpad)) |tp_idx| {
            const dev = &self.evdev_mgr.slots[tp_idx].dev;
            dev.cal_x = .{ .min = hdr.cal_x_min, .max = hdr.cal_x_max, .res_per_mm = hdr.cal_x_res };
            dev.cal_y = .{ .min = hdr.cal_y_min, .max = hdr.cal_y_max, .res_per_mm = hdr.cal_y_res };
            dev.cal_major_res = hdr.cal_major_res;
            dev.cal_minor_res = hdr.cal_minor_res;
            dev.tp.width_mm = dev.cal_x.spanMm();
            dev.tp.height_mm = dev.cal_y.spanMm();
        }
        var total: usize = 0;
        for (recs[0..count]) |rec| {
            const kind: evdev.DeviceKind = switch (rec.dev_kind) {
                @intFromEnum(evdev.DeviceKind.keyboard) => .keyboard,
                @intFromEnum(evdev.DeviceKind.mouse) => .mouse,
                @intFromEnum(evdev.DeviceKind.touchpad) => .touchpad,
                else => continue,
            };
            const ie = [1]evdev.InputEvent{rec.toInputEvent()};
            total += self.injectEvdevEvents(kind, &ie);
        }
        return total;
    }

    fn syncSceneLayout(self: *NativeCompositor) usize {
        var wins: [wl_server.MAX_TOPLEVELS]scene_mod.PlacedWindow = undefined;
        var count: usize = 0;
        const log_w = @divTrunc(self.wl.output_w, @max(self.wl.output_scale, 1));
        const log_h = @divTrunc(self.wl.output_h, @max(self.wl.output_scale, 1));
        const out_box: clip.Box = .{ .x = 0, .y = 0, .w = log_w, .h = log_h };

        for (self.wl.toplevels, 0..) |tl, ti| {
            if (!tl.used) continue;
            const win_id: u64 = @intCast(ti + 1);
            const surf_obj_id: u32 = if (tl.surface_idx < self.wl.surfaces.len) self.wl.surfaces[tl.surface_idx].obj_id else 0;
            self.sgtg2.bindWindow(win_id, sgtg2_pool.surfaceKey(self.wl.clients[tl.client_idx].pid, surf_obj_id), tl.title());
            wins[count] = .{
                .win_id = win_id,
                .x = out_box.x,
                .y = out_box.y,
                .w = out_box.w,
                .h = out_box.h,
                .fullscreen = tl.fullscreen,
                .opaque_surface = true,
            };
            count += 1;
        }

        // Tile windows side-by-side cleanly inside output bounds
        if (count > 1) {
            const slot_w = @divTrunc(log_w, @as(i32, @intCast(count)));
            for (0..count) |i| {
                wins[i].x = @as(i32, @intCast(i)) * slot_w;
                wins[i].w = if (i + 1 == count) log_w - wins[i].x else slot_w;
            }
        }

        // Re-stage only when layout changes
        var h: u64 = count;
        for (wins[0..count]) |w| {
            h = h *% 1315423911 ^ w.win_id ^ (@as(u64, @intCast(@max(w.w, 0))) << 16) ^ (@as(u64, @intCast(@max(w.x, 0))) << 32);
        }
        @memcpy(self.placed[0..count], wins[0..count]);
        self.placed_count = count;
        if (h != self.last_layout_hash) {
            self.out.dirty = true;
            self.scene.stageLayout(wins[0..count], &.{}, @intCast(self.frame_count * 16));
            self.last_layout_hash = h;
        }
        return count;
    }

    /// What clients asked of the compositor this step: virtual pointer input
    /// (wlr-virtual-pointer), xdg-activation focus, DPMS coming back on.
    fn applyProtocolRequests(self: *NativeCompositor) void {
        var evs: [wl_server.MAX_VIRTUAL_INPUT]evdev.EmittedEvent = undefined;
        var n: usize = 0;
        while (self.wl.popVirtualInput()) |vi| {
            switch (vi) {
                .motion => |m| {
                    evs[n] = .{ .pointer_motion = .{ .dx = m.dx, .dy = m.dy } };
                    n += 1;
                },
                .motion_absolute => |m| {
                    // Absolute: move by the difference to the target point.
                    const log_w: f32 = @floatFromInt(@divTrunc(self.wl.output_w, @max(self.wl.output_scale, 1)));
                    const log_h: f32 = @floatFromInt(@divTrunc(self.wl.output_h, @max(self.wl.output_scale, 1)));
                    const tx = @as(f32, @floatFromInt(m.x)) * log_w / @as(f32, @floatFromInt(m.x_extent));
                    const ty = @as(f32, @floatFromInt(m.y)) * log_h / @as(f32, @floatFromInt(m.y_extent));
                    evs[n] = .{ .pointer_motion = .{ .dx = tx - self.cursor_x, .dy = ty - self.cursor_y } };
                    n += 1;
                },
                .button => |b| {
                    evs[n] = .{ .pointer_button = .{ .button = b.button, .pressed = b.pressed } };
                    n += 1;
                },
                .axis => |a| {
                    evs[n] = .{ .scroll = if (a.axis == 0) .{ .dx = 0, .dy = a.value } else .{ .dx = a.value, .dy = 0 } };
                    n += 1;
                },
                .frame => {},
                .key => |k| {
                    evs[n] = .{ .key = .{ .evdev_code = k.evdev_code, .pressed = k.pressed, .keysym = k.keysym, .codepoint = k.codepoint, .mods = k.mods } };
                    n += 1;
                },
            }
        }
        if (n > 0 and self.session_active) self.deliverInput(evs[0..n]);
        self.wl.flushDeferredSyncs();

        // With a policy (segel's adapter) the activation is its to decide.
        if (self.policy == null) if (self.wl.takeActivation()) |act| {
            if (act.focus and !self.wl.session_locked) {
                if (self.wl.focused_client) |old| self.wl.sendKeyboardLeave(old, self.wl.focused_surface_id);
                self.wl.sendKeyboardEnter(act.client_idx, act.surface_obj_id, &.{});
            }
        };

        if (self.wl.outputPowerMode(0) != self.last_power_mode) {
            self.last_power_mode = self.wl.outputPowerMode(0);
            if (self.last_power_mode != 0) {
                self.scene.full_damage = true;
                self.out.dirty = true;
            }
        }

        // Locking and unlocking change everything on screen.
        if (self.wl.session_locked != self.last_locked) {
            self.last_locked = self.wl.session_locked;
            self.scene.full_damage = true;
            self.out.dirty = true;
            if (self.last_locked) self.gestures.end(&self.wl, @truncate(self.frame_count * 16), true);
        }
    }

    /// Plug in a headless output of `w` x `h` px mirroring the primary at
    /// `scale` (its wl_output advertises the ceiling): its wl_server slot.
    pub fn addHeadlessOutput(self: *NativeCompositor, w: u32, h: u32, scale: f32, label: []const u8) ?usize {
        if (self.out.mode == .none or self.drm.fd >= 0 or w == 0 or h == 0) return null;
        const slot = self.wl.addOutput(@intCast(w), @intCast(h), @intFromFloat(@ceil(scale)), label) orelse return null;
        self.mirrors[slot].initMirror(&self.out, w, h) catch {
            _ = self.wl.removeOutput(slot);
            return null;
        };
        self.mirror_scale[slot] = scale;
        self.out.dirty = true;
        return slot;
    }

    /// Unplug hotplugged output `slot` (the primary stays).
    pub fn removeHeadlessOutput(self: *NativeCompositor, slot: usize) bool {
        if (slot == 0 or slot >= wl_server.MAX_OUTPUTS or !self.wl.removeOutput(slot)) return false;
        self.mirrors[slot].deinit(null);
        self.out.dirty = true;
        return true;
    }

    /// The renderers of every output in slot order (primary first), into `buf`.
    pub fn renderers(self: *NativeCompositor, buf: *[wl_server.MAX_OUTPUTS]*OutputRenderer) []*OutputRenderer {
        buf[0] = &self.out;
        var n: usize = 1;
        for (self.mirrors[1..], 1..) |*m, i| {
            if (m.share != null and self.wl.outputActive(i)) {
                buf[n] = m;
                n += 1;
            }
        }
        return buf[0..n];
    }

    /// Draw every mirror (after the primary): what each composed, else the
    /// standalone layout at its scale.
    fn renderMirrors(self: *NativeCompositor) void {
        for (self.mirrors[1..], 1..) |*m, i| {
            if (m.share == null or !self.wl.outputActive(i)) continue;
            if (self.policy == null) m.composeWith(&self.wl, &self.sgtg2, self.placed[0..self.placed_count], self.mirror_scale[i], 0, .{}, null, .{});
            _ = m.render(null);
        }
    }

    /// Execute one non-blocking or timed iteration of the native `epoll` event loop.
    pub fn stepOnce(self: *NativeCompositor, timeout_ms: i32) StepStats {
        var stats: StepStats = .{};
        self.syncClientEpoll();

        if (self.epoll_fd >= 0) {
            var evs: [32]linux.epoll_event = undefined;
            // A held commit without an acquire eventfd (pre-6.6 kernel) is re-checked soon.
            var wait_ms = if (self.wl.heldCommits(true) > 0 and (timeout_ms < 0 or timeout_ms > 2)) 2 else timeout_ms;
            if (self.sao.state == .settling and (wait_ms < 0 or wait_ms > 50)) wait_ms = 50;
            if (self.evdev_mgr.nextDeadlineMs(monoMs())) |dl_ms| {
                if (wait_ms < 0 or wait_ms > dl_ms) wait_ms = dl_ms;
            }
            const rc = linux.epoll_wait(self.epoll_fd, &evs, evs.len, wait_ms);
            if (@as(isize, @bitCast(rc)) > 0) {
                stats.epoll_events = @intCast(rc);
            }
        }
        // Damage found this step arrived by now (input, a commit, a wake).
        const woke_ns = monoNs();

        // 0. Secure Attention Overlay (biogate /run/biogate/sao.sock) before input/compose
        self.tickSao(monoMs());

        // 1. Session VT switch events (suspend/resume) and elogind device fd swaps
        while (self.seat.pollEvent()) |sev| {
            switch (sev) {
                .disable_seat => {
                    self.session_active = false;
                    _ = self.seat.disableSeatAck();
                    self.out.state.pause();
                    stats.session_changed = true;
                },
                .enable_seat => {
                    self.session_active = true;
                    if (self.seat == .seatd) self.reopenPausedInputDevices();
                    self.scene.full_damage = true;
                    self.out.state.resumeSeat();
                    self.out.dirty = true;
                    stats.session_changed = true;
                },
                .device_paused => |p| {
                    if (p.gone) {
                        _ = self.evdev_mgr.removeDeviceByDevId(p.device_id);
                    } else {
                        _ = self.evdev_mgr.suspendDeviceByDevId(p.device_id);
                    }
                },
                .device_resumed => |r| {
                    if (!self.evdev_mgr.resumeDeviceByDevId(r.device_id, r.fd)) {
                        _ = linux.close(r.fd);
                    }
                },
                .device_opened => |d| if (d.fd >= 0) {
                    _ = linux.close(d.fd);
                },
                else => {},
            }
        }

        // 2. Netlink hotplug events
        while (self.hotplug.pollEvent()) |uev| {
            if (std.mem.eql(u8, uev.subsystem(), "input")) {
                const dn = uev.devname();
                const base = if (std.mem.lastIndexOfScalar(u8, dn, '/')) |slash| dn[slash + 1 ..] else dn;
                if (session.isEventNodeName(base)) {
                    var pbuf: [160]u8 = undefined;
                    if (std.fmt.bufPrint(&pbuf, "/dev/{s}", .{dn})) |full| {
                        switch (uev.action) {
                            .add => _ = self.openInputDevice(full),
                            .remove => {
                                var dev_id: i32 = -1;
                                if (self.evdev_mgr.findByPath(full)) |idx| {
                                    if (self.evdev_mgr.slots[idx].session_owned) {
                                        dev_id = self.evdev_mgr.slots[idx].dev_id;
                                    }
                                }
                                _ = self.evdev_mgr.removeDeviceByPath(full);
                                if (dev_id >= 0) _ = self.seat.closeDevice(dev_id);
                            },
                            else => {},
                        }
                    } else |_| {}
                }
            }
        }

        // 3. Input events from evdev_mgr (only when session is active)
        if (self.session_active) {
            var in_buf: [64]evdev.EmittedEvent = undefined;
            var n_in = self.evdev_mgr.pollEvents(0, self.tp_cfg, self.user_speed, self.natural_scroll, &in_buf);
            if (n_in < in_buf.len) {
                n_in += self.evdev_mgr.tickDeadlines(monoMs(), in_buf[n_in..]);
            }
            stats.input_events = n_in;
            if (n_in > 0) self.deliverInput(in_buf[0..n_in]);
        }

        // 4. Wayland client wire protocol dispatch
        // The wait may have been long: a new idle notification counts from now.
        self.wl.now_ms = monoMs();
        self.wl.step();
        if (self.wl.screencopyPending()) self.serviceScreencopy();
        self.syncClientEpoll();
        self.applyProtocolRequests();

        // 5. SGTG v2 slab pool step (via FdWatcher)
        stats.sgtg2_woke = self.sgtg2.step();
        if (stats.sgtg2_woke) {
            self.scene.full_damage = true;
        }

        // 6. Scene sync + DRM page-flip event drain
        stats.active_toplevels = if (self.policy == null) self.syncSceneLayout() else self.placed_count;
        if (self.drm.fd >= 0) {
            var drm_evs: [8]drm_dcp.DrmEvent = undefined;
            const n_drm = self.drm.readEvents(&drm_evs);
            stats.drm_events = n_drm;
            for (drm_evs[0..n_drm]) |de| switch (de) {
                .flip_complete => |fc| {
                    self.last_page_flip_seq = fc.sequence;
                    _ = self.out.state.flipComplete(fc.sequence);
                    if (self.present.presented(monoNs())) |us| stats.present_lat_us = us;
                    // VSYNC | HW_COMPLETION: shown at this flip (our clock, not the hardware's).
                    _ = self.wl.presentFeedback(monoNs(), 16_666_666, fc.sequence, 0x1 | 0x4);
                },
                .vblank => |vb| self.last_page_flip_seq = vb.sequence,
                else => {},
            };
        }

        // DPMS: every step until the CRTC matches (a no-op then), after the flip
        // drain so a commit put off by a pending flip, refused, or lost to a VT
        // switch is retried as soon as it can be.
        if (self.drm.fd >= 0 and self.session_active) _ = self.out.setPower(&self.drm, self.wl.outputPowerMode(0) != 0);

        // 7. Compose and present when anything changed.
        // DPMS off (zwlr_output_power_v1): compose nothing until it is back on.
        if (self.out.mode != .none and self.session_active and self.wl.outputPowerMode(0) != 0) {
            if (stats.sgtg2_woke) {
                self.out.dirty = true;
                self.sgtg2_dirty = true;
            }
            if (self.out.dirty) {
                self.present.damaged(woke_ns);
                self.sgtg2.uploadPendingImages();
                if (self.policy) |p| p.compose(p.ctx) else {
                    self.out.compose(&self.wl, &self.sgtg2, self.placed[0..self.placed_count], self.wl.output_scale);
                    self.out.composeSao(&self.sao, @floatFromInt(@max(self.wl.output_scale, 1)), null);
                }
                stats.frame = self.out.render(if (self.drm.fd >= 0) &self.drm else null);
                if (stats.frame.committed) self.present.committed();
                if (stats.frame.rendered) self.renderMirrors();
                // Without a KMS flip to wait for, the frame is shown once rendered.
                if (self.drm.fd < 0) {
                    _ = self.wl.presentFeedback(monoNs(), 0, self.frame_count, 0);
                    if (stats.frame.rendered) {
                        self.present.committed();
                        stats.present_lat_us = self.present.presented(monoNs());
                    }
                }
            }
        }
        _ = self.wl.tickIdle(monoMs());

        self.frame_count += 1;
        stats.frame_number = self.frame_count;
        return stats;
    }
};

fn elapsedUs(t0_ns: u64) u32 {
    return @intCast(@min((monoNs() -| t0_ns) / std.time.ns_per_us, std.math.maxInt(u32)));
}

fn monoNs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

pub fn monoMs() i64 {
    return @intCast(monoNs() / std.time.ns_per_ms);
}
