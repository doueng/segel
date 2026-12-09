//! Custom Apple M1 AGX TBDR OpenGL ES renderer over wlroots 0.20's GLES2/EGL
//! context, with a clean Pixman fallback for headless software CI.
//!
//! Pipeline per frame (when direct scanout is not active):
//!   1. Bind wlroots swapchain buffer FBO via wlr_gles2_renderer_get_buffer_fbo.
//!   2. Skip background/wallpaper if front-to-back opaque windows cover the screen.
//!   3. Render visible client surfaces with single-pass SDF rounded corners + 1px AA.
//!   4. Render UI quads (tabs, Dusk cards, toasts, OSD, launcher, hints):
//!      - For blur-enabled translucent cards, run 2-pass Dual-Kawase blur ONLY
//!        when damage underneath changed (damage-gated blur cache).
//!      - Draw analytical Gaussian SDF drop shadows + rounded borders in one pass.
//!   5. Sync dirty FreeType glyph atlas rows and render all UI text runs.
const std = @import("std");
const sys = @import("sys");
const trace = @import("trace");
const c = @import("../c.zig").c;
const limits = @import("../limits.zig");
const shaders = @import("shaders.zig");
const font = @import("font.zig");
const ui = @import("ui.zig");
const scene_mod = @import("scene.zig");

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

/// A mapped popup surface (a right-click menu, a dropdown) to draw over the
/// windows, at physical RECT.
const PopupDraw = struct { surf: *c.wlr_surface, rect: scene_mod.FRect, opacity: f32 };

/// Every placed window's mapped popups, in draw order: drawn after all the
/// windows, so a menu that hangs over a neighbour shows on top of it.
const PopupList = struct {
    items: [limits.popups_max + limits.layers_max * 4]PopupDraw = undefined,
    len: usize = 0,
    /// The window being walked: its buffer origin (physical), scale, opacity.
    ox: f32 = 0,
    oy: f32 = 0,
    scale: f32 = 1,
    opacity: f32 = 1,

    fn add(surf: [*c]c.wlr_surface, sx: c_int, sy: c_int, data: ?*anyopaque) callconv(.c) void {
        const self: *PopupList = @ptrCast(@alignCast(data orelse return));
        const s: *c.wlr_surface = surf orelse return;
        if (self.len >= self.items.len) return;
        self.items[self.len] = .{
            .surf = s,
            .rect = scene_mod.popupRect(self.ox, self.oy, sx, sy, s.current.width, s.current.height, self.scale),
            .opacity = self.opacity,
        };
        self.len += 1;
    }

    fn collect(self: *PopupList, scene: *scene_mod.Scene, scale: f32, lookup: WindowTexLookup) void {
        self.len = 0;
        for (scene.active_wins[0..scene.active_len]) |pw| {
            const surf = lookup.get_surface(lookup.ctx, pw.win_id) orelse continue;
            const xs = c.wlr_xdg_surface_try_from_wlr_surface(surf) orelse continue;
            if (c.wl_list_empty(&xs.*.popups) != 0) continue;
            const px: f32 = @floatFromInt(scene_mod.toPhysical(@floatFromInt(pw.x), scale));
            const py: f32 = @floatFromInt(scene_mod.toPhysical(@floatFromInt(pw.y), scale));
            const pwidth: f32 = @floatFromInt(scene_mod.toPhysical(@floatFromInt(pw.w), scale));
            const pheight: f32 = @floatFromInt(scene_mod.toPhysical(@floatFromInt(pw.h), scale));
            const pl = surfacePlacement(surf, pw, px, py, pwidth, pheight, scale);
            self.ox = pl.x;
            self.oy = pl.y;
            self.scale = scale;
            self.opacity = pw.opacity;
            c.wlr_xdg_surface_for_each_popup_surface(xs, add, self);
        }
        // Layer surfaces (slurp's picker, T353) over the menus, unfaded.
        self.scale = scale;
        if (lookup.each_layer) |each| each(lookup.ctx, addLayer, self);
    }

    fn addLayer(data: ?*anyopaque, ls: *c.wlr_layer_surface_v1, lx: i32, ly: i32) void {
        const self: *PopupList = @ptrCast(@alignCast(data orelse return));
        self.ox = @floatFromInt(scene_mod.toPhysical(@floatFromInt(lx), self.scale));
        self.oy = @floatFromInt(scene_mod.toPhysical(@floatFromInt(ly), self.scale));
        self.opacity = 1;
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
    popups.collect(scene, scale, lookup);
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

/// Add SURF's texture to PASS at physical RECT (the fallback renderer).
fn addSurfaceTexture(pass: *c.wlr_render_pass, surf: *c.wlr_surface, rect: scene_mod.FRect, opacity: f32) void {
    const tex = c.wlr_surface_get_texture(surf) orelse return;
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
        .wait_timeline = null,
        .wait_point = 0,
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
    // UI SDF uniforms
    u_pad: c.GLint = -1,
    u_fill_col: c.GLint = -1,
    u_shadow_sigma: c.GLint = -1,
    u_shadow_col: c.GLint = -1,
    // Kawase uniforms
    u_halfpixel: c.GLint = -1,
    u_offset: c.GLint = -1,
    // Glyph uniforms
    u_atlas: c.GLint = -1,
    u_color: c.GLint = -1,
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
    p_kawase_down: QuadProg = .{},
    p_kawase_up: QuadProg = .{},
    p_ui_sdf: QuadProg = .{},
    p_glyph: QuadProg = .{},
    p_glyph_color: QuadProg = .{},

    // Quarter-res ping-pong FBOs for 2-pass Dual-Kawase backdrop blur.
    blur_fbo: [2]c.GLuint = .{ 0, 0 },
    blur_tex: [2]c.GLuint = .{ 0, 0 },
    blur_w: i32 = 0,
    blur_h: i32 = 0,
    blur_valid: bool = false,

    // Wallpaper texture (decoded once via libjpeg-turbo).
    wp_tex: c.GLuint = 0,
    wp_w: i32 = 0,
    wp_h: i32 = 0,
    wp_rgb: ?[]u8 = null,
    wp_needs_upload: bool = false,

    atlas: font.FontAtlas = .{},

    // Last captured screenshot buffer (RGBA8) when requested by headless E2E or user.
    pending_screenshot_path: [256]u8 = @splat(0),
    pending_screenshot_len: usize = 0,
    last_pixel_hash: u64 = 0,

    pub fn init(self: *GpuRenderer) void {
        self.atlas.init();
        self.initialized = true;
    }

    pub fn deinit(self: *GpuRenderer) void {
        self.atlas.deinit();
        if (self.wp_rgb) |buf| {
            std.heap.page_allocator.free(buf);
            self.wp_rgb = null;
        }
    }

    pub fn requestScreenshot(self: *GpuRenderer, path: []const u8) void {
        const n = @min(path.len, self.pending_screenshot_path.len - 1);
        @memcpy(self.pending_screenshot_path[0..n], path[0..n]);
        self.pending_screenshot_path[n] = 0;
        self.pending_screenshot_len = n;
    }

    /// Decode a JPEG wallpaper on CPU via libjpeg-turbo; uploaded to GPU on next frame.
    pub fn loadWallpaperJpeg(self: *GpuRenderer, path: []const u8) bool {
        var path_z: [256]u8 = undefined;
        if (path.len >= path_z.len) return false;
        @memcpy(path_z[0..path.len], path);
        path_z[path.len] = 0;

        const fp = c.fopen(&path_z, "rb") orelse return false;
        defer _ = c.fclose(fp);

        var cinfo: c.jpeg_decompress_struct = std.mem.zeroes(c.jpeg_decompress_struct);
        var jerr: c.jpeg_error_mgr = std.mem.zeroes(c.jpeg_error_mgr);
        cinfo.err = c.jpeg_std_error(&jerr);
        c.jpeg_create_decompress(&cinfo);
        defer c.jpeg_destroy_decompress(&cinfo);

        c.jpeg_stdio_src(&cinfo, fp);
        if (c.jpeg_read_header(&cinfo, 1) != c.JPEG_HEADER_OK) return false;
        cinfo.out_color_space = c.JCS_RGB;
        _ = c.jpeg_start_decompress(&cinfo);

        const w: usize = cinfo.output_width;
        const h: usize = cinfo.output_height;
        const stride = w * 3;
        if (w == 0 or h == 0 or w > 8192 or h > 8192) return false;

        if (self.wp_rgb) |old| std.heap.page_allocator.free(old);
        const buf = std.heap.page_allocator.alloc(u8, stride * h) catch return false;

        var row: usize = 0;
        while (cinfo.output_scanline < cinfo.output_height and row < h) {
            var ptr: [*c]u8 = @ptrCast(&buf[row * stride]);
            const read = c.jpeg_read_scanlines(&cinfo, &ptr, 1);
            if (read == 0) break;
            row += read;
        }
        _ = c.jpeg_finish_decompress(&cinfo);

        self.wp_rgb = buf;
        self.wp_w = @intCast(w);
        self.wp_h = @intCast(h);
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
            .u_pad = c.glGetUniformLocation(p, "u_pad"),
            .u_fill_col = c.glGetUniformLocation(p, "u_fill_col"),
            .u_shadow_sigma = c.glGetUniformLocation(p, "u_shadow_sigma"),
            .u_shadow_col = c.glGetUniformLocation(p, "u_shadow_col"),
            .u_halfpixel = c.glGetUniformLocation(p, "u_halfpixel"),
            .u_offset = c.glGetUniformLocation(p, "u_offset"),
            .u_atlas = c.glGetUniformLocation(p, "u_atlas"),
            .u_color = c.glGetUniformLocation(p, "u_color"),
        };
    }

    fn ensureGlesInit(self: *GpuRenderer) bool {
        if (self.gles_ready) return true;
        c.glGenBuffers(1, &self.vbo);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, self.vbo);
        c.glBufferData(c.GL_ARRAY_BUFFER, @sizeOf(@TypeOf(unit_quad)), &unit_quad, c.GL_STATIC_DRAW);

        self.p_win2d = linkProgram(shaders.window_vert, shaders.window_2d_frag);
        self.p_winext = linkProgram(shaders.window_vert, shaders.window_ext_frag);
        self.p_kawase_down = linkProgram(shaders.quad_vert, shaders.kawase_down_frag);
        self.p_kawase_up = linkProgram(shaders.quad_vert, shaders.kawase_up_frag);
        self.p_ui_sdf = linkProgram(shaders.quad_vert, shaders.ui_sdf_frag);
        self.p_glyph = linkProgram(shaders.quad_vert, shaders.glyph_frag);
        self.p_glyph_color = linkProgram(shaders.quad_vert, shaders.color_glyph_frag);

        self.gles_ready = (self.p_win2d.prog != 0 and self.p_ui_sdf.prog != 0 and self.p_glyph.prog != 0);
        return self.gles_ready;
    }

    fn ensureBlurTargets(self: *GpuRenderer, phys_w: i32, phys_h: i32) void {
        const bw = @max(16, @divTrunc(phys_w, 4));
        const bh = @max(16, @divTrunc(phys_h, 4));
        if (self.blur_w == bw and self.blur_h == bh and self.blur_fbo[0] != 0) return;

        if (self.blur_fbo[0] != 0) {
            c.glDeleteFramebuffers(2, &self.blur_fbo);
            c.glDeleteTextures(2, &self.blur_tex);
        }
        c.glGenFramebuffers(2, &self.blur_fbo);
        c.glGenTextures(2, &self.blur_tex);

        for (0..2) |i| {
            c.glBindTexture(c.GL_TEXTURE_2D, self.blur_tex[i]);
            c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA, bw, bh, 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, null);
            c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
            c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
            c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
            c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
            c.glBindFramebuffer(c.GL_FRAMEBUFFER, self.blur_fbo[i]);
            c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, self.blur_tex[i], 0);
        }
        self.blur_w = bw;
        self.blur_h = bh;
        self.blur_valid = false;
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

        const phys_w: i32 = output.width;
        const phys_h: i32 = output.height;
        const logical_w: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(phys_w)) / scale));
        const logical_h: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(phys_h)) / scale));

        var state: c.wlr_output_state = undefined;
        c.wlr_output_state_init(&state);
        defer c.wlr_output_state_finish(&state);

        // 1. Direct scanout fast path (+ hardware Overlay Plane 1 cursor offload
        //    via wlr_output_layer when libliftoff is present on Apple DCP).
        const scanout_surf: ?*c.wlr_surface = blk: {
            const win_id = scene.directScanoutCandidate(logical_w, logical_h) orelse break :blk null;
            const surf = lookup.get_surface(lookup.ctx, win_id) orelse break :blk null;
            if (hasMappedPopup(surf)) break :blk null;
            if (SurfaceTree.of(surf).len > 0) break :blk null;
            if (layerUp(lookup)) break :blk null;
            break :blk surf;
        };
        updateScanoutFeedback(wlr_renderer, output, scene, lookup, scanout_surf);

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
                        if (c.wlr_output_test_state(output, &state)) {
                            applyDamageToOutputState(&state, scene, phys_w, phys_h);
                            c.wlr_presentation_surface_scanned_out_on_output(surf, output);
                            if (c.wlr_output_commit_state(output, &state)) {
                                const dt_us: u32 = @intCast(@max(0, @divTrunc(sys.nanoTimestamp() - t0, 1000)));
                                scene.perf.recordFrame(dt_us, true);
                                scene.clearDamage();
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
                                    var layer_state = c.wlr_output_layer_state{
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
                                    if (c.wlr_output_test_state(output, &state) and layer_state.accepted) {
                                        applyDamageToOutputState(&state, scene, phys_w, phys_h);
                                        c.wlr_presentation_surface_scanned_out_on_output(surf, output);
                                        if (c.wlr_output_commit_state(output, &state)) {
                                            const dt_us: u32 = @intCast(@max(0, @divTrunc(sys.nanoTimestamp() - t0, 1000)));
                                            scene.perf.overlay_frames += 1;
                                            scene.perf.recordFrame(dt_us, true);
                                            scene.clearDamage();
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

        // 2. Custom AGX GLES 2/3 path (direct FBO access inside wlroots' EGL context).
        if (c.wlr_renderer_is_gles2(wlr_renderer)) {
            if (self.renderGles(wlr_renderer, output, &state, scene, phys_w, phys_h, logical_w, logical_h, scale, lookup)) {
                const dt_us: u32 = @intCast(@max(0, @divTrunc(sys.nanoTimestamp() - t0, 1000)));
                scene.perf.recordFrame(dt_us, false);
                scene.clearDamage();
                return true;
            }
        }

        // 3. Pixman / software fallback path (guarantees headless tests run everywhere).
        const ok = self.renderFallbackPass(output, &state, scene, phys_w, phys_h, scale, lookup);
        const dt_us: u32 = @intCast(@max(0, @divTrunc(sys.nanoTimestamp() - t0, 1000)));
        scene.perf.recordFrame(dt_us, false);
        scene.clearDamage();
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
    ) bool {
        if (!c.wlr_output_configure_primary_swapchain(output, state, &output.swapchain)) return false;
        const buf = c.wlr_swapchain_acquire(output.swapchain) orelse return false;
        defer c.wlr_buffer_unlock(buf);

        const egl = c.wlr_gles2_renderer_get_egl(wlr_renderer) orelse return false;
        const egl_disp = c.wlr_egl_get_display(egl);
        const egl_ctx = c.wlr_egl_get_context(egl);
        const prev_disp = c.eglGetCurrentDisplay();
        const prev_draw = c.eglGetCurrentSurface(c.EGL_DRAW);
        const prev_read = c.eglGetCurrentSurface(c.EGL_READ);
        const prev_ctx = c.eglGetCurrentContext();

        if (c.eglMakeCurrent(egl_disp, c.EGL_NO_SURFACE, c.EGL_NO_SURFACE, egl_ctx) == c.EGL_FALSE) return false;
        defer {
            if (prev_disp != c.EGL_NO_DISPLAY and prev_ctx != c.EGL_NO_CONTEXT) {
                _ = c.eglMakeCurrent(prev_disp, prev_draw, prev_read, prev_ctx);
            } else {
                _ = c.eglMakeCurrent(egl_disp, c.EGL_NO_SURFACE, c.EGL_NO_SURFACE, c.EGL_NO_CONTEXT);
            }
        }

        if (!self.ensureGlesInit()) return false;
        self.uploadWallpaperIfNeeded();

        const target_fbo = c.wlr_gles2_renderer_get_buffer_fbo(wlr_renderer, buf);
        if (target_fbo == 0) return false;

        c.glBindFramebuffer(c.GL_FRAMEBUFFER, target_fbo);
        c.glViewport(0, 0, phys_w, phys_h);
        c.glDisable(c.GL_DEPTH_TEST);
        c.glDisable(c.GL_CULL_FACE);
        c.glDisable(c.GL_SCISSOR_TEST);
        c.glEnable(c.GL_BLEND);
        c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);

        const fw: f32 = @floatFromInt(phys_w);
        const fh: f32 = @floatFromInt(phys_h);
        // wlroots swapchain FBO row 0 is the top scanline (DRM/Wayland top-down),
        // so NDC y = -1 maps to y = 0 (top) and NDC y = +1 maps to y = H (bottom).
        const proj = [4]f32{ 2.0 / fw, 2.0 / fh, -1.0, -1.0 };

        self.bindQuadVbo();

        // Background / wallpaper (skipped when opaque windows occlude 100%).
        if (!scene.isBackgroundOccluded(logical_w, logical_h)) {
            c.glClearColor(0.067, 0.067, 0.106, 1.0); // Catppuccin Mocha crust #11111b
            c.glClear(c.GL_COLOR_BUFFER_BIT);
            if (self.wp_tex != 0) {
                // Covered, not stretched: the image keeps its shape and the
                // overflow falls outside the viewport.
                const wp = scene_mod.coverRect(self.wp_w, self.wp_h, fw, fh);
                self.drawTexturedQuad(
                    &self.p_win2d,
                    c.GL_TEXTURE_2D,
                    self.wp_tex,
                    proj,
                    wp.x,
                    wp.y,
                    wp.w,
                    wp.h,
                    0,
                    0,
                    .{},
                    1.0,
                    false,
                );
            }
        }

        // Visible Wayland windows with analytical SDF rounded corners + 1px borders.
        for (scene.active_wins[0..scene.active_len]) |pw| {
            const surf = lookup.get_surface(lookup.ctx, pw.win_id) orelse continue;
            const tex = c.wlr_surface_get_texture(surf) orelse continue;
            if (!c.wlr_texture_is_gles2(tex)) continue;
            var attribs: c.wlr_gles2_texture_attribs = undefined;
            c.wlr_gles2_texture_get_attribs(tex, &attribs);

            const px: f32 = @floatFromInt(scene_mod.toPhysical(@floatFromInt(pw.x), scale));
            const py: f32 = @floatFromInt(scene_mod.toPhysical(@floatFromInt(pw.y), scale));
            const pwidth: f32 = @floatFromInt(scene_mod.toPhysical(@floatFromInt(pw.w), scale));
            const pheight: f32 = @floatFromInt(scene_mod.toPhysical(@floatFromInt(pw.h), scale));
            const pradius: f32 = if (pw.fullscreen) 0.0 else pw.radius * scale;
            const pborder: f32 = pw.border_w * scale;

            const prog = if (attribs.target == c.GL_TEXTURE_EXTERNAL_OES and self.p_winext.prog != 0)
                &self.p_winext
            else
                &self.p_win2d;

            // A window whose buffer is not exactly its slot (it has not drawn its
            // new size yet, or it draws its own shadow around its window
            // geometry) shows at its own size, its geometry at the slot's corner,
            // clipped to the slot over a plain backdrop: never stretched.
            const pl = surfacePlacement(surf, pw, px, py, pwidth, pheight, scale);
            if (pl.clip) {
                if (pl.backdrop) {
                    self.drawUiQuad(proj, px, py, pwidth, pheight, 0, pradius, 0, lag_backdrop, .{}, 0);
                    self.bindQuadVbo();
                }
                c.glEnable(c.GL_SCISSOR_TEST);
                c.glScissor(@intFromFloat(px), @intFromFloat(py), @intFromFloat(pwidth), @intFromFloat(pheight));
            }

            // Only the wp_viewport source box: a client that rounds its buffer
            // up (Chrome) would otherwise be squeezed into the window and blur.
            var src: c.wlr_fbox = undefined;
            c.wlr_surface_get_buffer_source_box(surf, &src);
            const uv = scene_mod.sourceUv(src.x, src.y, src.width, src.height, surf.*.current.buffer_width, surf.*.current.buffer_height);

            const tree = SurfaceTree.of(surf);
            for (tree.underneath()) |it| self.drawSurfaceRect(proj, it.surf, subRect(it, pl.x, pl.y, scale), pw.opacity);
            self.drawTexturedQuadUv(
                prog,
                attribs.target,
                attribs.tex,
                proj,
                pl.x,
                pl.y,
                pl.w,
                pl.h,
                pradius,
                pborder,
                pw.border_col,
                pw.opacity,
                attribs.has_alpha,
                uv,
            );
            for (tree.over()) |it| self.drawSurfaceRect(proj, it.surf, subRect(it, pl.x, pl.y, scale), pw.opacity);
            if (pl.clip) c.glDisable(c.GL_SCISSOR_TEST);
        }

        // Popups (menus, dropdowns) over every window, square and unclipped.
        var popups: PopupList = .{};
        popups.collect(scene, scale, lookup);
        for (popups.items[0..popups.len]) |pd| self.drawSurfaceRect(proj, pd.surf, pd.rect, pd.opacity);

        // Check if any UI quad requests translucent backdrop blur.
        var any_blur = false;
        if (scene.blur_enabled) {
            for (scene.ui_tree.quads[0..scene.ui_tree.quads_len]) |q| {
                if (q.blur) {
                    any_blur = true;
                    break;
                }
            }
        }
        if (any_blur) {
            if (scene.blurDamageNeeded(scale) or !self.blur_valid) {
                self.runKawaseBlur(target_fbo, phys_w, phys_h, scene.blur_offset);
                scene.perf.blur_passes_run += 1;
                self.blur_valid = true;
            } else {
                scene.perf.blur_passes_skipped += 1;
            }
            c.glBindFramebuffer(c.GL_FRAMEBUFFER, target_fbo);
            c.glViewport(0, 0, phys_w, phys_h);
            self.bindQuadVbo();
        } else {
            self.blur_valid = false;
        }

        // Built-in Dusk UI quads (tab bars, toasts, OSD, launcher, which-key, hints).
        for (scene.ui_tree.quads[0..scene.ui_tree.quads_len]) |q| {
            const px: f32 = q.x * scale;
            const py: f32 = q.y * scale;
            const pwidth: f32 = q.w * scale;
            const pheight: f32 = q.h * scale;
            const pradius: f32 = q.radius * scale;

            if (q.blur and scene.blur_enabled and self.blur_tex[0] != 0) {
                self.drawTexturedQuad(
                    &self.p_win2d,
                    c.GL_TEXTURE_2D,
                    self.blur_tex[0],
                    proj,
                    px,
                    py,
                    pwidth,
                    pheight,
                    pradius,
                    0,
                    .{},
                    1.0,
                    false,
                );
            }

            const sigma = q.shadow_sigma * scale;
            const pad = if (sigma > 0.5) sigma * 2.5 else 0.0;
            self.drawUiQuad(proj, px - pad, py - pad, pwidth + pad * 2.0, pheight + pad * 2.0, pad, pradius, q.border_w * scale, q.fill, q.border, sigma);
        }

        // Built-in FreeType glyph atlas text runs.
        self.drawUiTextRuns(scene, proj, scale);

        // Software cursors (required on Apple Silicon DCP which has no hardware cursor plane).
        self.drawSoftwareCursors(output, proj);

        // Optional pixel hash & screenshot readback (for headless E2E & native Shift+Print).
        if (self.pending_screenshot_len > 0) {
            self.captureGlesPpm(phys_w, phys_h, self.pending_screenshot_path[0..self.pending_screenshot_len]);
            self.pending_screenshot_len = 0;
        }

        c.glFlush();
        c.wlr_output_state_set_buffer(state, buf);
        applyDamageToOutputState(state, scene, phys_w, phys_h);
        markTextured(output, scene, scale, lookup);
        return c.wlr_output_commit_state(output, state);
    }

    fn runKawaseBlur(self: *GpuRenderer, src_fbo: c.GLuint, phys_w: i32, phys_h: i32, offset: f32) void {
        if (self.p_kawase_down.prog == 0 or self.p_kawase_up.prog == 0) return;
        self.ensureBlurTargets(phys_w, phys_h);

        // Copy current framebuffer into blur_tex[0] via glCopyTexSubImage2D on a bound FBO.
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, src_fbo);
        c.glBindTexture(c.GL_TEXTURE_2D, self.blur_tex[0]);
        c.glCopyTexSubImage2D(c.GL_TEXTURE_2D, 0, 0, 0, 0, 0, @min(self.blur_w, phys_w), @min(self.blur_h, phys_h));

        const bw: f32 = @floatFromInt(self.blur_w);
        const bh: f32 = @floatFromInt(self.blur_h);
        const bproj = [4]f32{ 2.0 / bw, 2.0 / bh, -1.0, -1.0 };

        c.glDisable(c.GL_BLEND);
        c.glViewport(0, 0, self.blur_w, self.blur_h);
        self.bindQuadVbo();

        // Pass 1: Downsample blur_tex[0] -> blur_fbo[1].
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, self.blur_fbo[1]);
        c.glUseProgram(self.p_kawase_down.prog);
        c.glUniform4fv(self.p_kawase_down.u_proj, 1, &bproj);
        c.glUniform4f(self.p_kawase_down.u_rect, 0, 0, bw, bh);
        c.glUniform2f(self.p_kawase_down.u_halfpixel, 0.5 / bw, 0.5 / bh);
        c.glUniform1f(self.p_kawase_down.u_offset, offset);
        c.glActiveTexture(c.GL_TEXTURE0);
        c.glBindTexture(c.GL_TEXTURE_2D, self.blur_tex[0]);
        c.glUniform1i(self.p_kawase_down.u_tex, 0);
        c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);

        // Pass 2: Upsample blur_tex[1] -> blur_fbo[0].
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, self.blur_fbo[0]);
        c.glUseProgram(self.p_kawase_up.prog);
        c.glUniform4fv(self.p_kawase_up.u_proj, 1, &bproj);
        c.glUniform4f(self.p_kawase_up.u_rect, 0, 0, bw, bh);
        c.glUniform2f(self.p_kawase_up.u_halfpixel, 0.5 / bw, 0.5 / bh);
        c.glUniform1f(self.p_kawase_up.u_offset, offset);
        c.glActiveTexture(c.GL_TEXTURE0);
        c.glBindTexture(c.GL_TEXTURE_2D, self.blur_tex[1]);
        c.glUniform1i(self.p_kawase_up.u_tex, 0);
        c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);

        c.glEnable(c.GL_BLEND);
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
            const text = scene.ui_tree.textSlice(run.text_off, run.text_len);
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
            self.atlas.syncGpu();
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
        _ = self;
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
                .wait_timeline = null,
                .wait_point = 0,
            });
            for (tree.over()) |it| addSurfaceTexture(pass, it.surf, subRect(it, pl.x, pl.y, scale), pw.opacity);
        }

        var popups: PopupList = .{};
        popups.collect(scene, scale, lookup);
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

        c.wlr_output_add_software_cursors_to_render_pass(output, pass, null);
        if (!c.wlr_render_pass_submit(pass)) return false;
        applyDamageToOutputState(state, scene, phys_w, phys_h);
        markTextured(output, scene, scale, lookup);
        return c.wlr_output_commit_state(output, state);
    }
};
