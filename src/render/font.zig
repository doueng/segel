//! Pure Zig + Malm glyph rasterizer & GSUB emoji shaper with two shelf-packed
//! texture atlases shared by tab bars, notification toasts, OSD, launcher,
//! which-key leader hints, SGTG v2 terminals, and window/token hints:
//! a 2048x2048 alpha atlas for text glyphs and a 1024x1024 RGBA atlas for
//! colour emoji.
//!
//! Zero C typography dependencies (replaces FreeType 2, fontconfig, and HarfBuzz):
//!   - TrueType/OpenType `cmap`/`hmtx`/`loca`/`glyf` parsing + analytic signed-area
//!     quadratic Bezier rasterizer (`render/ttf.zig` + `render/ttf_math.malm`)
//!   - OpenType `GSUB` Type 1/4 shaper for emoji ZWJ, skin-tone, flag, and keycap
//!     sequences on `NotoColorEmoji.ttf`
//!   - `CBLC`/`CBDT` embedded PNG colour emoji decoding via `render/image.zig`
//!   - Deterministic font directory fallback scanner (no fontconfig / libexpat)
const std = @import("std");
const sys = @import("sys");
const c = @import("../c.zig").c;
const limits = @import("../limits.zig");
const emoji = @import("emoji.zig");
const ttf = @import("ttf.zig");
const tm = @import("ttf_math_malm.zig");

pub const GlyphKey = packed struct(u64) {
    /// A Unicode code point, or for shaped glyphs `glyph_index_bit | index`.
    codepoint: u32,
    px_size: u16,
    /// FontFaceId (0..8) or legacy bold flag (0/1).
    bold: u8,
    /// Index into FontAtlas.faces.
    face: u8 = 0,
};

const glyph_index_bit: u32 = 0x8000_0000;

pub const GlyphInfo = struct {
    key: GlyphKey = .{ .codepoint = 0, .px_size = 0, .bold = 0 },
    used: bool = false,
    /// In the RGBA colour atlas (premultiplied) rather than the alpha atlas.
    color: bool = false,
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

/// A glyph and its pen position from the start of its run.
pub const Placed = struct {
    g: GlyphInfo,
    pen_x: f32,
};

const font_candidates = [_][:0]const u8{
    "/run/current-system/profile/share/fonts/truetype/JetBrainsMono-Regular.ttf",
    "/run/current-system/profile/share/fonts/truetype/JetBrainsMonoNerdFont-Regular.ttf",
    "/run/current-system/profile/share/fonts/truetype/DejaVuSansMono.ttf",
    "/run/current-system/profile/share/fonts/truetype/DejaVuSans.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
    "/usr/share/fonts/TTF/DejaVuSansMono.ttf",
    "/usr/share/fonts/dejavu-sans-mono-fonts/DejaVuSansMono.ttf",
};

const bold_candidates = [_][:0]const u8{
    "/run/current-system/profile/share/fonts/truetype/JetBrainsMono-Bold.ttf",
    "/run/current-system/profile/share/fonts/truetype/JetBrainsMonoNerdFont-Bold.ttf",
    "/run/current-system/profile/share/fonts/truetype/DejaVuSansMono-Bold.ttf",
    "/run/current-system/profile/share/fonts/truetype/DejaVuSans-Bold.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSansMono-Bold.ttf",
    "/usr/share/fonts/TTF/DejaVuSansMono-Bold.ttf",
    "/usr/share/fonts/dejavu-sans-mono-fonts/DejaVuSansMono-Bold.ttf",
};

const italic_candidates = [_][:0]const u8{
    "/run/current-system/profile/share/fonts/truetype/JetBrainsMono-Italic.ttf",
    "/run/current-system/profile/share/fonts/truetype/JetBrainsMonoNerdFont-Italic.ttf",
    "/run/current-system/profile/share/fonts/truetype/DejaVuSansMono-Oblique.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSansMono-Oblique.ttf",
};

const bold_italic_candidates = [_][:0]const u8{
    "/run/current-system/profile/share/fonts/truetype/JetBrainsMono-BoldItalic.ttf",
    "/run/current-system/profile/share/fonts/truetype/JetBrainsMonoNerdFont-BoldItalic.ttf",
    "/run/current-system/profile/share/fonts/truetype/DejaVuSansMono-BoldOblique.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSansMono-BoldOblique.ttf",
};

const prose_candidates = [_][:0]const u8{
    "/run/current-system/profile/share/fonts/truetype/DejaVuSans.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
    "/usr/share/fonts/TTF/DejaVuSans.ttf",
};

const prose_bold_candidates = [_][:0]const u8{
    "/run/current-system/profile/share/fonts/truetype/DejaVuSans-Bold.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
    "/usr/share/fonts/TTF/DejaVuSans-Bold.ttf",
};

const prose_italic_candidates = [_][:0]const u8{
    "/run/current-system/profile/share/fonts/truetype/DejaVuSans-Oblique.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSans-Oblique.ttf",
    "/usr/share/fonts/TTF/DejaVuSans-Oblique.ttf",
};

const prose_bold_italic_candidates = [_][:0]const u8{
    "/run/current-system/profile/share/fonts/truetype/DejaVuSans-BoldOblique.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSans-BoldOblique.ttf",
    "/usr/share/fonts/TTF/DejaVuSans-BoldOblique.ttf",
};

const emoji_candidates = [_][:0]const u8{
    "/run/current-system/profile/share/fonts/truetype/NotoColorEmoji.ttf",
    "/usr/share/fonts/noto/NotoColorEmoji.ttf",
    "/usr/share/fonts/truetype/noto/NotoColorEmoji.ttf",
};

const fallback_dirs = [_][]const u8{
    "/run/current-system/profile/share/fonts/truetype",
    "/run/current-system/profile/share/fonts",
    "/usr/share/fonts",
};

const face_regular = 0;
const face_bold = 1;
const face_italic = 2;
const face_bold_italic = 3;
const face_prose_regular = 4;
const face_prose_bold = 5;
const face_prose_italic = 6;
const face_prose_bold_italic = 7;
const face_emoji = 8;
const face_fallback0 = 9;
const faces_max = 16;
const missing_max = 64;

const color_atlas_w: u32 = 1024;
const color_atlas_h: u32 = 1024;

/// A shelf-packed atlas: CPU pixels, the dirty row band, the GL texture.
const Shelf = struct {
    width: u32,
    height: u32,
    bpp: u32,
    pixels: ?[]u8 = null,
    x: u32 = 1,
    y: u32 = 1,
    row_h: u32 = 0,
    dirty: bool = false,
    dirty_y0: u32 = std.math.maxInt(u32),
    dirty_y1: u32 = 0,
    gl_tex: c.GLuint = 0,

    fn alloc(self: *Shelf) bool {
        if (self.pixels != null) return true;
        self.pixels = std.heap.page_allocator.alloc(u8, self.width * self.height * self.bpp) catch return false;
        @memset(self.pixels.?, 0);
        return true;
    }

    fn free(self: *Shelf) void {
        if (self.pixels) |p| std.heap.page_allocator.free(p);
        self.pixels = null;
    }

    const Spot = struct { x: u32, y: u32, reset: bool };

    fn place(self: *Shelf, w: u32, h: u32) ?Spot {
        const pixels = self.pixels orelse return null;
        if (w + 2 >= self.width or h + 2 >= self.height) return null;
        var reset = false;
        if (self.x + w + 2 >= self.width) {
            self.x = 1;
            self.y += self.row_h + 2;
            self.row_h = 0;
        }
        if (self.y + h + 2 >= self.height) {
            self.x = 1;
            self.y = 1;
            self.row_h = 0;
            @memset(pixels, 0);
            self.dirty_y0 = 0;
            self.dirty_y1 = self.height;
            self.dirty = true;
            reset = true;
        }
        const at = Spot{ .x = self.x, .y = self.y, .reset = reset };
        self.x += w + 2;
        self.row_h = @max(self.row_h, h);
        self.dirty = true;
        self.dirty_y0 = @min(self.dirty_y0, at.y);
        self.dirty_y1 = @max(self.dirty_y1, at.y + h);
        return at;
    }

    fn uv(self: *const Shelf, x: u32, y: u32, w: u32, h: u32, info: *GlyphInfo) void {
        const aw: f32 = @floatFromInt(self.width);
        const ah: f32 = @floatFromInt(self.height);
        info.u0 = @as(f32, @floatFromInt(x)) / aw;
        info.v0 = @as(f32, @floatFromInt(y)) / ah;
        info.u1 = @as(f32, @floatFromInt(x + w)) / aw;
        info.v1 = @as(f32, @floatFromInt(y + h)) / ah;
        info.w = @intCast(w);
        info.h = @intCast(h);
    }

    fn sync(self: *Shelf, format: c.GLenum) void {
        const pixels = self.pixels orelse return;
        c.glPixelStorei(c.GL_UNPACK_ALIGNMENT, 1);
        if (self.gl_tex == 0) {
            c.glGenTextures(1, &self.gl_tex);
            c.glBindTexture(c.GL_TEXTURE_2D, self.gl_tex);
            c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
            c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
            c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
            c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
            c.glTexImage2D(c.GL_TEXTURE_2D, 0, @intCast(format), @intCast(self.width), @intCast(self.height), 0, format, c.GL_UNSIGNED_BYTE, pixels.ptr);
            self.dirty = false;
            self.dirty_y0 = std.math.maxInt(u32);
            self.dirty_y1 = 0;
            return;
        }
        if (!self.dirty or self.dirty_y1 <= self.dirty_y0) return;
        c.glBindTexture(c.GL_TEXTURE_2D, self.gl_tex);
        const h = self.dirty_y1 - self.dirty_y0;
        const off = @as(usize, self.dirty_y0) * self.width * self.bpp;
        c.glTexSubImage2D(c.GL_TEXTURE_2D, 0, 0, @intCast(self.dirty_y0), @intCast(self.width), @intCast(h), format, c.GL_UNSIGNED_BYTE, pixels[off..].ptr);
        self.dirty = false;
        self.dirty_y0 = std.math.maxInt(u32);
        self.dirty_y1 = 0;
    }
};

pub const FontAtlas = struct {
    /// Owned font faces (null when slot unused); aliased styles point to an existing index.
    faces: [faces_max]?*ttf.FontFace = @splat(null),
    faces_len: usize = face_fallback0,
    fallback_ready: bool = false,
    missing: [missing_max]u21 = @splat(0),
    missing_next: usize = 0,

    alpha: Shelf = .{ .width = limits.atlas_width, .height = limits.atlas_height, .bpp = 1 },
    rgba: Shelf = .{ .width = color_atlas_w, .height = color_atlas_h, .bpp = 4 },
    gl_tex: c.GLuint = 0,
    gl_tex_color: c.GLuint = 0,

    // Open-addressed fixed glyph cache
    cache: [limits.glyph_cache_max]GlyphInfo = @splat(.{}),

    pub fn isReady(self: *const FontAtlas) bool {
        return self.faces[face_regular] != null;
    }

    pub fn init(self: *FontAtlas) void {
        self.alpha = .{ .width = limits.atlas_width, .height = limits.atlas_height, .bpp = 1 };
        self.rgba = .{ .width = color_atlas_w, .height = color_atlas_h, .bpp = 4 };
        self.faces = @splat(null);
        self.faces_len = face_fallback0;
        self.fallback_ready = false;
        self.missing = @splat(0);
        self.missing_next = 0;
        self.gl_tex = 0;
        self.gl_tex_color = 0;
        self.cache = @splat(.{});
        _ = self.alpha.alloc();

        self.faces[face_regular] = openEnvFont("SEGEL_FONT") orelse openFirstFont(&font_candidates);
        self.faces[face_bold] = openEnvFont("SEGEL_FONT_BOLD") orelse openFirstFontStrict(&bold_candidates) orelse self.faces[face_regular];
        self.faces[face_italic] = openFirstFontStrict(&italic_candidates) orelse self.faces[face_regular];
        self.faces[face_bold_italic] = openFirstFontStrict(&bold_italic_candidates) orelse self.faces[face_bold];
        self.faces[face_prose_regular] = openEnvFont("SEGEL_FONT_PROSE") orelse openFirstFontStrict(&prose_candidates) orelse self.faces[face_regular];
        self.faces[face_prose_bold] = openFirstFontStrict(&prose_bold_candidates) orelse self.faces[face_prose_regular];
        self.faces[face_prose_italic] = openFirstFontStrict(&prose_italic_candidates) orelse self.faces[face_prose_regular];
        self.faces[face_prose_bold_italic] = openFirstFontStrict(&prose_bold_italic_candidates) orelse self.faces[face_prose_bold];
    }

    pub fn deinit(self: *FontAtlas) void {
        const gpa = std.heap.page_allocator;
        for (self.faces, 0..) |mface, i| {
            const face = mface orelse continue;
            var dup = false;
            for (0..i) |prev| {
                if (self.faces[prev] == face) {
                    dup = true;
                    break;
                }
            }
            if (dup) continue;
            face.deinit(gpa);
            gpa.destroy(face);
        }
        self.faces = @splat(null);
        self.alpha.free();
        self.rgba.free();
    }

    fn loadFontFile(path: []const u8) ?*ttf.FontFace {
        const gpa = std.heap.page_allocator;
        const fd = sys.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch return null;
        defer sys.close(fd);
        const st = sys.fstat(fd) catch return null;
        if (st.size <= 12 or st.size > tm.max_font_bytes) return null;
        const size: usize = @intCast(st.size);
        const buf = gpa.alloc(u8, size) catch return null;
        var off: usize = 0;
        while (off < size) {
            const n = sys.pread(fd, buf[off..], off) catch {
                gpa.free(buf);
                return null;
            };
            if (n == 0) break;
            off += n;
        }
        const parsed = ttf.FontFace.initFromBytes(buf[0..off], true) orelse {
            gpa.free(buf);
            return null;
        };
        const ptr = gpa.create(ttf.FontFace) catch {
            gpa.free(buf);
            return null;
        };
        ptr.* = parsed;
        return ptr;
    }

    fn openEnvFont(name: []const u8) ?*ttf.FontFace {
        const path = sys.getenv(name) orelse return null;
        return loadFontFile(path);
    }

    fn openFirstFontStrict(candidates: []const [:0]const u8) ?*ttf.FontFace {
        for (candidates) |path| {
            if (loadFontFile(path)) |f| return f;
        }
        return null;
    }

    fn openFirstFont(candidates: []const [:0]const u8) ?*ttf.FontFace {
        if (openFirstFontStrict(candidates)) |f| return f;
        if (findFontInDirs(null, false)) |f| return f;
        return null;
    }

    /// Deterministic directory scanner replacing fontconfig: finds either the
    /// colour emoji face or any non-colour face whose `cmap` covers `need_cp`.
    fn findFontInDirs(need_cp: ?u21, want_color: bool) ?*ttf.FontFace {
        const gpa = std.heap.page_allocator;
        var env_dirs_buf: [2][256]u8 = undefined;
        var extra_dirs: [5][]const u8 = undefined;
        var n_dirs: usize = 0;
        if (sys.getenv("GUIX_ENVIRONMENT")) |ge| {
            if (std.fmt.bufPrint(&env_dirs_buf[0], "{s}/share/fonts", .{ge})) |s| {
                extra_dirs[n_dirs] = s;
                n_dirs += 1;
            } else |_| {}
        }
        if (sys.getenv("HOME")) |home| {
            if (std.fmt.bufPrint(&env_dirs_buf[1], "{s}/.guix-home/profile/share/fonts", .{home})) |s| {
                extra_dirs[n_dirs] = s;
                n_dirs += 1;
            } else |_| {}
        }
        for (fallback_dirs) |d| {
            if (n_dirs < extra_dirs.len) {
                extra_dirs[n_dirs] = d;
                n_dirs += 1;
            }
        }

        for (extra_dirs[0..n_dirs]) |dir_path| {
            var dir = std.Io.Dir.openDirAbsolute(sys.io(), dir_path, .{ .iterate = true }) catch continue;
            defer dir.close(sys.io());
            var walker = dir.walk(gpa) catch continue;
            defer walker.deinit();
            var checked: usize = 0;
            while (checked < 256) : (checked += 1) {
                const entry = (walker.next(sys.io()) catch break) orelse break;
                if (entry.kind != .file) continue;
                if (!std.mem.endsWith(u8, entry.path, ".ttf") and !std.mem.endsWith(u8, entry.path, ".otf")) continue;
                if (want_color and std.mem.indexOf(u8, entry.path, "Emoji") == null and std.mem.indexOf(u8, entry.path, "emoji") == null) continue;
                var pbuf: [512]u8 = undefined;
                const full = std.fmt.bufPrint(&pbuf, "{s}/{s}", .{ dir_path, entry.path }) catch continue;
                const f = loadFontFile(full) orelse continue;
                const color_ok = if (want_color) f.is_color else !f.is_color;
                const cp_ok = if (need_cp) |cp| f.hasChar(cp) else true;
                if (color_ok and cp_ok) return f;
                f.deinit(gpa);
                gpa.destroy(f);
            }
        }
        return null;
    }

    // ------------------------------------------------------------ fallback

    fn ensureFallback(self: *FontAtlas) void {
        if (self.fallback_ready) return;
        self.fallback_ready = true;
        var ef = openEnvFont("SEGEL_EMOJI_FONT") orelse openFirstFontStrict(&emoji_candidates);
        if (ef == null) ef = findFontInDirs(null, true);
        if (ef) |f| {
            if (f.is_color) {
                self.faces[face_emoji] = f;
            } else {
                const gpa = std.heap.page_allocator;
                f.deinit(gpa);
                gpa.destroy(f);
            }
        }
    }

    fn hasChar(mface: ?*ttf.FontFace, cp: u21) bool {
        const f = mface orelse return false;
        return f.hasChar(cp);
    }

    const Coverage = struct {
        atlas: *FontAtlas,
        style: u8,
        pub fn primaryHas(self: Coverage, cp: u21) bool {
            const primary: u8 = if (self.style < face_emoji) self.style else face_regular;
            return hasChar(self.atlas.faces[primary], cp);
        }
        pub fn emojiHas(self: Coverage, cp: u21) bool {
            self.atlas.ensureFallback();
            return hasChar(self.atlas.faces[face_emoji], cp);
        }
    };

    fn faceForStyled(self: *FontAtlas, cp: u21, style: u8) u8 {
        const primary: u8 = if (style < face_emoji) style else face_regular;
        if (cp < 0x80 or hasChar(self.faces[primary], cp)) return primary;
        var i: usize = face_fallback0;
        while (i < self.faces_len) : (i += 1) {
            if (hasChar(self.faces[i], cp)) return @intCast(i);
        }
        for (self.missing) |m| if (m == cp) return primary;
        self.ensureFallback();
        if (self.faces_len < faces_max) {
            if (findFontInDirs(cp, false)) |f| {
                self.faces[self.faces_len] = f;
                self.faces_len += 1;
                return @intCast(self.faces_len - 1);
            }
        }
        self.missing[self.missing_next] = cp;
        self.missing_next = (self.missing_next + 1) % missing_max;
        return primary;
    }

    // --------------------------------------------------------------- cache

    fn hashKey(k: GlyphKey) usize {
        const raw: u64 = @bitCast(k);
        return @intCast((raw *% 0x9e3779b97f4a7c15) >> 51);
    }

    fn cached(self: *FontAtlas, key: GlyphKey) struct { hit: ?GlyphInfo, slot: usize } {
        const mask = limits.glyph_cache_max - 1;
        var slot = hashKey(key) & mask;
        var probes: usize = 0;
        while (probes < 32) : (probes += 1) {
            const g = self.cache[slot];
            if (!g.used) break;
            if (@as(u64, @bitCast(g.key)) == @as(u64, @bitCast(key))) return .{ .hit = g, .slot = slot };
            slot = (slot + 1) & mask;
        }
        return .{ .hit = null, .slot = slot };
    }

    fn forget(self: *FontAtlas, color: bool) void {
        for (&self.cache) |*e| {
            if (e.used and e.color == color) e.used = false;
        }
    }

    pub fn getGlyph(self: *FontAtlas, codepoint: u32, px_size: u16, bold: bool) ?GlyphInfo {
        return self.getGlyphStyled(codepoint, px_size, if (bold) face_bold else face_regular);
    }

    pub fn getGlyphStyled(self: *FontAtlas, codepoint: u32, px_size: u16, style: u8) ?GlyphInfo {
        if (style == face_emoji) {
            self.ensureFallback();
            if (self.faces[face_emoji]) |ef| {
                const idx = ef.glyphIndex(codepoint);
                if (idx != 0) return self.getEmojiGlyph(idx, px_size);
            }
        }
        const face_i = self.faceForStyled(@intCast(@min(codepoint, 0x10FFFF)), style);
        const key = GlyphKey{ .codepoint = codepoint, .px_size = px_size, .bold = style, .face = face_i };
        const look = self.cached(key);
        if (look.hit) |g| return g;
        const f = self.faces[face_i] orelse return null;
        const gid = f.glyphIndex(codepoint);
        const rendered = self.rasterize(key, gid) orelse return null;
        self.cache[look.slot] = rendered;
        return rendered;
    }

    fn getEmojiGlyph(self: *FontAtlas, index: u16, px_size: u16) ?GlyphInfo {
        const key = GlyphKey{ .codepoint = glyph_index_bit | index, .px_size = px_size, .bold = 0, .face = face_emoji };
        const look = self.cached(key);
        if (look.hit) |g| return g;
        const rendered = self.rasterize(key, index) orelse return null;
        self.cache[look.slot] = rendered;
        return rendered;
    }

    fn rasterize(self: *FontAtlas, key: GlyphKey, gid: u16) ?GlyphInfo {
        const face = self.faces[key.face] orelse return null;
        const gpa = std.heap.page_allocator;
        if (face.is_color) {
            const cg = face.loadColorBitmap(gpa, gid) orelse return null;
            defer gpa.free(cg.pixels);
            return self.placeColor(key, cg);
        }
        const ag = face.rasterizeAlpha(gpa, gid, key.px_size) orelse return null;
        defer if (ag.pixels.len > 0) gpa.free(ag.pixels);
        return self.placeAlpha(key, ag);
    }

    fn placeAlpha(self: *FontAtlas, key: GlyphKey, ag: ttf.AlphaGlyph) ?GlyphInfo {
        const at = self.alpha.place(ag.width, ag.height) orelse return null;
        if (at.reset) self.forget(false);
        const pixels = self.alpha.pixels.?;
        if (ag.width > 0 and ag.height > 0 and ag.pixels.len >= ag.width * ag.height) {
            for (0..ag.height) |row| {
                const dst_off = (@as(usize, at.y + @as(u32, @intCast(row))) * self.alpha.width) + at.x;
                const src_off = row * ag.width;
                @memcpy(pixels[dst_off .. dst_off + ag.width], ag.pixels[src_off .. src_off + ag.width]);
            }
        }
        var info = GlyphInfo{
            .key = key,
            .used = true,
            .bearing_x = ag.bearing_x,
            .bearing_y = ag.bearing_y,
            .advance_x = ag.advance_x,
        };
        self.alpha.uv(at.x, at.y, ag.width, ag.height, &info);
        return info;
    }

    /// Straight RGBA8 CBDT PNG strike -> premultiplied RGBA8 box-filtered into the colour atlas.
    fn placeColor(self: *FontAtlas, key: GlyphKey, cg: ttf.ColorGlyph) ?GlyphInfo {
        if (!self.rgba.alloc()) return null;
        const sw = cg.width;
        const sh = cg.height;
        const scale = tm.strike_scale(key.px_size, cg.strike_ppem);
        const dw: u32 = if (sw == 0) 0 else @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(sw)) * scale))));
        const dh: u32 = if (sh == 0) 0 else @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(sh)) * scale))));
        const at = self.rgba.place(dw, dh) orelse return null;
        if (at.reset) self.forget(true);
        const pixels = self.rgba.pixels.?;
        if (dw > 0 and dh > 0) {
            for (0..dh) |dy| {
                const sy0 = @as(u32, @intCast(dy)) * sh / dh;
                const sy1 = @max(sy0 + 1, (@as(u32, @intCast(dy)) + 1) * sh / dh);
                for (0..dw) |dx| {
                    const sx0 = @as(u32, @intCast(dx)) * sw / dw;
                    const sx1 = @max(sx0 + 1, (@as(u32, @intCast(dx)) + 1) * sw / dw);
                    var sum: [4]u32 = .{ 0, 0, 0, 0 };
                    var y = sy0;
                    while (y < sy1) : (y += 1) {
                        var x = sx0;
                        while (x < sx1) : (x += 1) {
                            const p = cg.pixels[(@as(usize, y) * sw + x) * 4 ..][0..4];
                            const a: u32 = p[3];
                            // Premultiply straight RGBA from PNG
                            sum[0] += (p[0] * a + 127) / 255;
                            sum[1] += (p[1] * a + 127) / 255;
                            sum[2] += (p[2] * a + 127) / 255;
                            sum[3] += a;
                        }
                    }
                    const n = (sy1 - sy0) * (sx1 - sx0);
                    const off = ((@as(usize, at.y) + dy) * self.rgba.width + at.x + dx) * 4;
                    for (0..4) |k| pixels[off + k] = @intCast(sum[k] / n);
                }
            }
        }
        var info = GlyphInfo{
            .key = key,
            .used = true,
            .color = true,
            .bearing_x = @intFromFloat(@round(@as(f32, @floatFromInt(cg.bearing_x)) * scale)),
            .bearing_y = @intFromFloat(@round(@as(f32, @floatFromInt(cg.bearing_y)) * scale)),
            .advance_x = cg.advance_x * scale,
        };
        self.rgba.uv(at.x, at.y, dw, dh, &info);
        return info;
    }

    // -------------------------------------------------------------- layout

    pub fn layout(self: *FontAtlas, text: []const u8, px_size: u16, bold: bool) RunIter {
        return self.layoutStyled(text, px_size, if (bold) face_bold else face_regular);
    }

    pub fn layoutStyled(self: *FontAtlas, text: []const u8, px_size: u16, style: u8) RunIter {
        return .{ .atlas = self, .text = text, .px = px_size, .style = style };
    }

    pub const RunIter = struct {
        atlas: *FontAtlas,
        text: []const u8,
        px: u16,
        style: u8,
        pos: usize = 0,
        pen: f32 = 0,
        shaped_gids: [64]u16 = @splat(0),
        shaped: usize = 0,
        shaped_i: usize = 0,

        pub fn next(it: *RunIter) ?Placed {
            const a = it.atlas;
            while (true) {
                if (it.shaped_i < it.shaped) {
                    const gid = it.shaped_gids[it.shaped_i];
                    it.shaped_i += 1;
                    if (gid == 0) continue;
                    const g = a.getEmojiGlyph(gid, it.px) orelse continue;
                    return it.emit(g);
                }
                if (it.pos >= it.text.len) return null;
                const len = std.unicode.utf8ByteSequenceLength(it.text[it.pos]) catch {
                    it.pos += 1;
                    continue;
                };
                const cp = emoji.peek(it.text, it.pos);
                const ctx = Coverage{ .atlas = a, .style = it.style };
                const next_cp = emoji.peek(it.text, it.pos + len);
                const candidate = cp >= 0x80 or next_cp == emoji.vs16 or next_cp == emoji.keycap;
                if (candidate and emoji.startsEmoji(cp, next_cp, ctx)) {
                    if (a.faces[face_emoji]) |ef| {
                        const end = emoji.segmentEnd(it.text, it.pos, ctx);
                        var count: usize = 0;
                        var p = it.pos;
                        while (p < end and count < it.shaped_gids.len) {
                            const clen = std.unicode.utf8ByteSequenceLength(it.text[p]) catch {
                                p += 1;
                                continue;
                            };
                            const ecp = emoji.peek(it.text, p);
                            p += clen;
                            if (ecp == emoji.vs16) continue;
                            const gid = ef.glyphIndex(ecp);
                            if (gid != 0) {
                                it.shaped_gids[count] = gid;
                                count += 1;
                            }
                        }
                        it.shaped = ef.shapeGsub(&it.shaped_gids, count);
                        it.shaped_i = 0;
                        it.pos = end;
                        continue;
                    }
                }
                it.pos += len;
                if (cp == 0 or (cp >= 0x80 and emoji.isContinuation(cp))) continue;
                const g = a.getGlyphStyled(cp, it.px, it.style) orelse continue;
                return it.emit(g);
            }
        }

        fn emit(it: *RunIter, g: GlyphInfo) Placed {
            const p = Placed{ .g = g, .pen_x = it.pen };
            it.pen += g.advance_x;
            return p;
        }
    };

    pub fn syncGpu(self: *FontAtlas) void {
        self.alpha.sync(c.GL_ALPHA);
        self.rgba.sync(c.GL_RGBA);
        self.gl_tex = self.alpha.gl_tex;
        self.gl_tex_color = self.rgba.gl_tex;
    }
};
