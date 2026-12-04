//! FreeType 2 glyph rasterizer and 2048x2048 shelf-packed R8/Alpha texture atlas.
//! Single GPU texture shared by tab bars, notification toasts, OSD, launcher,
//! which-key leader hints, and window/token hints.
const std = @import("std");
const sys = @import("../sys.zig");
const c = @import("../c.zig").c;
const limits = @import("../limits.zig");

pub const GlyphKey = packed struct(u64) {
    codepoint: u32,
    px_size: u16,
    bold: u8,
    _pad: u8 = 0,
};

pub const GlyphInfo = struct {
    key: GlyphKey = .{ .codepoint = 0, .px_size = 0, .bold = 0 },
    used: bool = false,
    u0: f32 = 0,
    v0: f32 = 0,
    u1: f32 = 0,
    v1: f32 = 0,
    w: i32 = 0,
    h: i32 = 0,
    bearing_x: i32 = 0,
    bearing_y: i32 = 0,
    advance_x: f32 = 0,
};

const font_candidates = [_][:0]const u8{
    "/run/current-system/profile/share/fonts/truetype/JetBrainsMono-Regular.ttf",
    "/run/current-system/profile/share/fonts/truetype/JetBrainsMonoNerdFont-Regular.ttf",
    "/run/current-system/profile/share/fonts/truetype/DejaVuSansMono.ttf",
    "/run/current-system/profile/share/fonts/truetype/DejaVuSans.ttf",
    "/home/engstrand/.guix-home/profile/share/fonts/truetype/JetBrainsMono-Regular.ttf",
    "/home/engstrand/.guix-home/profile/share/fonts/truetype/DejaVuSans.ttf",
};

const bold_candidates = [_][:0]const u8{
    "/run/current-system/profile/share/fonts/truetype/JetBrainsMono-Bold.ttf",
    "/run/current-system/profile/share/fonts/truetype/JetBrainsMonoNerdFont-Bold.ttf",
    "/run/current-system/profile/share/fonts/truetype/DejaVuSansMono-Bold.ttf",
    "/run/current-system/profile/share/fonts/truetype/DejaVuSans-Bold.ttf",
};

pub const FontAtlas = struct {
    ft_lib: c.FT_Library = null,
    face_regular: c.FT_Face = null,
    face_bold: c.FT_Face = null,
    cur_px_reg: u16 = 0,
    cur_px_bold: u16 = 0,

    // Shelf packer cursor inside 2048x2048 atlas
    shelf_x: u32 = 1,
    shelf_y: u32 = 1,
    shelf_h: u32 = 0,

    // CPU shadow bitmap (allocated once via page_allocator on init)
    pixels: ?[]u8 = null,
    dirty: bool = false,
    dirty_y0: u32 = limits.atlas_height,
    dirty_y1: u32 = 0,
    gl_tex: c.GLuint = 0,

    // Open-addressed fixed glyph cache
    cache: [limits.glyph_cache_max]GlyphInfo = @splat(.{}),

    pub fn init(self: *FontAtlas) void {
        self.pixels = std.heap.page_allocator.alloc(u8, limits.atlas_width * limits.atlas_height) catch null;
        if (self.pixels) |p| @memset(p, 0);

        if (c.FT_Init_FreeType(&self.ft_lib) != 0) {
            self.ft_lib = null;
            return;
        }
        self.face_regular = openFirstFont(self.ft_lib, &font_candidates);
        self.face_bold = openFirstFont(self.ft_lib, &bold_candidates) orelse self.face_regular;
    }

    pub fn deinit(self: *FontAtlas) void {
        if (self.face_bold != null and self.face_bold != self.face_regular) {
            _ = c.FT_Done_Face(self.face_bold);
        }
        if (self.face_regular != null) {
            _ = c.FT_Done_Face(self.face_regular);
        }
        if (self.ft_lib != null) {
            _ = c.FT_Done_FreeType(self.ft_lib);
        }
        if (self.pixels) |p| {
            std.heap.page_allocator.free(p);
            self.pixels = null;
        }
    }

    fn openFirstFont(lib: c.FT_Library, candidates: []const [:0]const u8) c.FT_Face {
        for (candidates) |path| {
            var face: c.FT_Face = null;
            if (c.FT_New_Face(lib, path.ptr, 0, &face) == 0) return face;
        }
        // Fallback: search /run/current-system/profile/share/fonts for any .ttf
        if (findAnyTtf("/run/current-system/profile/share/fonts")) |buf| {
            var face: c.FT_Face = null;
            if (c.FT_New_Face(lib, @ptrCast(&buf), 0, &face) == 0) return face;
        }
        return null;
    }

    fn findAnyTtf(dir_path: []const u8) ?[256]u8 {
        var dir = std.Io.Dir.openDirAbsolute(sys.io(), dir_path, .{ .iterate = true }) catch return null;
        defer dir.close(sys.io());
        var walker = dir.walk(std.heap.page_allocator) catch return null;
        defer walker.deinit();
        var count: usize = 0;
        while (count < 256) : (count += 1) {
            const entry = (walker.next(sys.io()) catch break) orelse break;
            if (entry.kind == .file and std.mem.endsWith(u8, entry.path, ".ttf")) {
                var out: [256]u8 = @splat(0);
                const s = std.fmt.bufPrint(&out, "{s}/{s}", .{ dir_path, entry.path }) catch continue;
                if (s.len < out.len) {
                    out[s.len] = 0;
                    return out;
                }
            }
        }
        return null;
    }

    fn hashKey(k: GlyphKey) usize {
        const raw: u64 = @bitCast(k);
        return @intCast((raw *% 0x9e3779b97f4a7c15) >> 52);
    }

    pub fn getGlyph(self: *FontAtlas, codepoint: u32, px_size: u16, bold: bool) ?GlyphInfo {
        const key = GlyphKey{ .codepoint = codepoint, .px_size = px_size, .bold = if (bold) 1 else 0 };
        const mask = limits.glyph_cache_max - 1;
        var slot = hashKey(key) & mask;
        var probes: usize = 0;
        while (probes < 32) : (probes += 1) {
            const g = self.cache[slot];
            if (!g.used) break;
            if (@as(u64, @bitCast(g.key)) == @as(u64, @bitCast(key))) return g;
            slot = (slot + 1) & mask;
        }

        const rendered = self.rasterize(key) orelse return null;
        self.cache[slot] = rendered;
        return rendered;
    }

    fn rasterize(self: *FontAtlas, key: GlyphKey) ?GlyphInfo {
        const face = if (key.bold != 0) self.face_bold else self.face_regular;
        if (face == null) return null;
        const pixels = self.pixels orelse return null;

        if (key.bold != 0) {
            if (self.cur_px_bold != key.px_size) {
                _ = c.FT_Set_Pixel_Sizes(face, 0, key.px_size);
                self.cur_px_bold = key.px_size;
            }
        } else {
            if (self.cur_px_reg != key.px_size) {
                _ = c.FT_Set_Pixel_Sizes(face, 0, key.px_size);
                self.cur_px_reg = key.px_size;
            }
        }

        if (c.FT_Load_Char(face, key.codepoint, c.FT_LOAD_RENDER) != 0) return null;
        const slot = face.*.glyph;
        const bmp = slot.*.bitmap;
        const bw: u32 = bmp.width;
        const bh: u32 = bmp.rows;

        if (self.shelf_x + bw + 2 >= limits.atlas_width) {
            self.shelf_x = 1;
            self.shelf_y += self.shelf_h + 2;
            self.shelf_h = 0;
        }
        if (self.shelf_y + bh + 2 >= limits.atlas_height) {
            // Atlas full: reset cleanly.
            self.shelf_x = 1;
            self.shelf_y = 1;
            self.shelf_h = 0;
            @memset(pixels, 0);
            for (&self.cache) |*e| e.used = false;
            self.dirty_y0 = 0;
            self.dirty_y1 = limits.atlas_height;
            self.dirty = true;
        }

        const dst_x = self.shelf_x;
        const dst_y = self.shelf_y;
        if (bw > 0 and bh > 0 and bmp.buffer != null) {
            const pitch: usize = @intCast(@abs(bmp.pitch));
            var row: u32 = 0;
            while (row < bh) : (row += 1) {
                const dst_off = (@as(usize, dst_y + row) * limits.atlas_width) + dst_x;
                const src_off = @as(usize, row) * pitch;
                @memcpy(pixels[dst_off .. dst_off + bw], bmp.buffer[src_off .. src_off + bw]);
            }
            self.dirty = true;
            self.dirty_y0 = @min(self.dirty_y0, dst_y);
            self.dirty_y1 = @max(self.dirty_y1, dst_y + bh);
        }

        self.shelf_x += bw + 2;
        self.shelf_h = @max(self.shelf_h, bh);

        const aw: f32 = @floatFromInt(limits.atlas_width);
        const ah: f32 = @floatFromInt(limits.atlas_height);
        return GlyphInfo{
            .key = key,
            .used = true,
            .u0 = @as(f32, @floatFromInt(dst_x)) / aw,
            .v0 = @as(f32, @floatFromInt(dst_y)) / ah,
            .u1 = @as(f32, @floatFromInt(dst_x + bw)) / aw,
            .v1 = @as(f32, @floatFromInt(dst_y + bh)) / ah,
            .w = @intCast(bw),
            .h = @intCast(bh),
            .bearing_x = slot.*.bitmap_left,
            .bearing_y = slot.*.bitmap_top,
            .advance_x = @as(f32, @floatFromInt(slot.*.advance.x)) / 64.0,
        };
    }

    /// Upload only the dirty row band of the glyph atlas to GL.
    pub fn syncGpu(self: *FontAtlas) void {
        const pixels = self.pixels orelse return;
        if (self.gl_tex == 0) {
            c.glGenTextures(1, &self.gl_tex);
            c.glBindTexture(c.GL_TEXTURE_2D, self.gl_tex);
            c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
            c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
            c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
            c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
            c.glPixelStorei(c.GL_UNPACK_ALIGNMENT, 1);
            c.glTexImage2D(
                c.GL_TEXTURE_2D,
                0,
                c.GL_ALPHA,
                @intCast(limits.atlas_width),
                @intCast(limits.atlas_height),
                0,
                c.GL_ALPHA,
                c.GL_UNSIGNED_BYTE,
                pixels.ptr,
            );
            self.dirty = false;
            self.dirty_y0 = limits.atlas_height;
            self.dirty_y1 = 0;
            return;
        }
        if (!self.dirty or self.dirty_y1 <= self.dirty_y0) return;
        c.glBindTexture(c.GL_TEXTURE_2D, self.gl_tex);
        c.glPixelStorei(c.GL_UNPACK_ALIGNMENT, 1);
        const h = self.dirty_y1 - self.dirty_y0;
        const off = @as(usize, self.dirty_y0) * limits.atlas_width;
        c.glTexSubImage2D(
            c.GL_TEXTURE_2D,
            0,
            0,
            @intCast(self.dirty_y0),
            @intCast(limits.atlas_width),
            @intCast(h),
            c.GL_ALPHA,
            c.GL_UNSIGNED_BYTE,
            pixels[off..].ptr,
        );
        self.dirty = false;
        self.dirty_y0 = limits.atlas_height;
        self.dirty_y1 = 0;
    }
};
