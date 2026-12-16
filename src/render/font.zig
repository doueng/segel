//! FreeType 2 glyph rasterizer with two shelf-packed texture atlases shared by
//! tab bars, notification toasts, OSD, launcher, which-key leader hints and
//! window/token hints: a 2048x2048 alpha atlas for text glyphs and a
//! 1024x1024 RGBA atlas for colour emoji.
//!
//! A code point the text face lacks falls back, through fontconfig, to the
//! colour emoji face (Noto Color Emoji or whatever fontconfig calls emoji) or
//! to any face that covers it. Emoji runs, found by emoji.zig, are shaped with
//! HarfBuzz on the emoji face, so ZWJ sequences, skin tones, flags and
//! keycaps become the one glyph the font has for them. Bitmap colour fonts
//! (CBDT) come in one strike and are box-filtered down to the text's size.
const std = @import("std");
const sys = @import("sys");
const c = @import("../c.zig").c;
const limits = @import("../limits.zig");
const emoji = @import("emoji.zig");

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

/// Tried when fontconfig names no colour emoji face.
const emoji_candidates = [_][:0]const u8{
    "/run/current-system/profile/share/fonts/truetype/NotoColorEmoji.ttf",
    "/usr/share/fonts/noto/NotoColorEmoji.ttf",
    "/usr/share/fonts/truetype/noto/NotoColorEmoji.ttf",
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

    /// Room for a W x H glyph: its top-left corner, and whether the atlas
    /// had to be cleared to make it (then every glyph in it is gone).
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

    /// Upload only the dirty row band to GL.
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
    ft_lib: c.FT_Library = null,
    /// regular, bold, colour emoji, then fallbacks fontconfig found.
    faces: [faces_max]c.FT_Face = @splat(null),
    cur_px: [faces_max]u16 = @splat(0),
    faces_len: usize = face_fallback0,
    /// The emoji face's strike, when it is a bitmap font.
    emoji_strike_ppem: u16 = 0,
    emoji_hb: ?*c.hb_font_t = null,
    hb_buf: ?*c.hb_buffer_t = null,
    fallback_ready: bool = false,
    /// Code points no face covers, so fontconfig isn't asked every frame.
    missing: [missing_max]u21 = @splat(0),
    missing_next: usize = 0,

    alpha: Shelf = .{ .width = limits.atlas_width, .height = limits.atlas_height, .bpp = 1 },
    rgba: Shelf = .{ .width = color_atlas_w, .height = color_atlas_h, .bpp = 4 },
    gl_tex: c.GLuint = 0,
    gl_tex_color: c.GLuint = 0,

    // Open-addressed fixed glyph cache
    cache: [limits.glyph_cache_max]GlyphInfo = @splat(.{}),

    pub fn init(self: *FontAtlas) void {
        // The renderer may hand us zeroed memory, not the field defaults.
        self.alpha = .{ .width = limits.atlas_width, .height = limits.atlas_height, .bpp = 1 };
        self.rgba = .{ .width = color_atlas_w, .height = color_atlas_h, .bpp = 4 };
        self.faces = @splat(null);
        self.cur_px = @splat(0);
        self.faces_len = face_fallback0;
        self.emoji_strike_ppem = 0;
        self.emoji_hb = null;
        self.hb_buf = null;
        self.fallback_ready = false;
        self.missing = @splat(0);
        self.missing_next = 0;
        _ = self.alpha.alloc();
        if (c.FT_Init_FreeType(&self.ft_lib) != 0) {
            self.ft_lib = null;
            return;
        }
        // SEGEL_FONT and SEGEL_FONT_BOLD (font file paths) come first: the
        // greeter draws in its own face (Alegreya), from the store.
        self.faces[face_regular] = openEnvFont(self.ft_lib, "SEGEL_FONT") orelse openFirstFont(self.ft_lib, &font_candidates);
        self.faces[face_bold] = openEnvFont(self.ft_lib, "SEGEL_FONT_BOLD") orelse openFirstFont(self.ft_lib, &bold_candidates) orelse self.faces[face_regular];
        self.faces[face_italic] = openFirstFontStrict(self.ft_lib, &italic_candidates) orelse self.faces[face_regular];
        self.faces[face_bold_italic] = openFirstFontStrict(self.ft_lib, &bold_italic_candidates) orelse self.faces[face_bold];
        self.faces[face_prose_regular] = openEnvFont(self.ft_lib, "SEGEL_FONT_PROSE") orelse openFirstFontStrict(self.ft_lib, &prose_candidates) orelse self.faces[face_regular];
        self.faces[face_prose_bold] = openFirstFontStrict(self.ft_lib, &prose_bold_candidates) orelse self.faces[face_prose_regular];
        self.faces[face_prose_italic] = openFirstFontStrict(self.ft_lib, &prose_italic_candidates) orelse self.faces[face_prose_regular];
        self.faces[face_prose_bold_italic] = openFirstFontStrict(self.ft_lib, &prose_bold_italic_candidates) orelse self.faces[face_prose_bold];
    }

    pub fn deinit(self: *FontAtlas) void {
        if (self.emoji_hb) |f| c.hb_font_destroy(f);
        if (self.hb_buf) |b| c.hb_buffer_destroy(b);
        self.emoji_hb = null;
        self.hb_buf = null;
        for (self.faces, 0..) |face, i| {
            if (face == null) continue;
            var dup = false;
            for (0..i) |prev| {
                if (self.faces[prev] == face) {
                    dup = true;
                    break;
                }
            }
            if (dup) continue;
            _ = c.FT_Done_Face(face);
        }
        self.faces = @splat(null);
        if (self.ft_lib != null) _ = c.FT_Done_FreeType(self.ft_lib);
        self.ft_lib = null;
        self.alpha.free();
        self.rgba.free();
    }

    fn openEnvFont(lib: c.FT_Library, name: []const u8) c.FT_Face {
        const path = sys.getenv(name) orelse return null;
        var face: c.FT_Face = null;
        if (c.FT_New_Face(lib, path.ptr, 0, &face) == 0) return face;
        return null;
    }

    fn openFirstFontStrict(lib: c.FT_Library, candidates: []const [:0]const u8) c.FT_Face {
        for (candidates) |path| {
            var face: c.FT_Face = null;
            if (c.FT_New_Face(lib, path.ptr, 0, &face) == 0) return face;
        }
        return null;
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

    // ------------------------------------------------------------ fallback

    /// The file fontconfig matches PATTERN to, opened, or null. Takes PATTERN.
    fn openMatch(self: *FontAtlas, pattern: ?*c.FcPattern) c.FT_Face {
        const pat = pattern orelse return null;
        defer c.FcPatternDestroy(pat);
        if (c.FcConfigSubstitute(null, pat, c.FcMatchPattern) == 0) return null;
        c.FcDefaultSubstitute(pat);
        var result: c.FcResult = undefined;
        const match = c.FcFontMatch(null, pat, &result) orelse return null;
        defer c.FcPatternDestroy(match);
        var file: [*c]c.FcChar8 = null;
        if (c.FcPatternGetString(match, c.FC_FILE, 0, &file) != c.FcResultMatch or file == null) return null;
        var index: c_int = 0;
        _ = c.FcPatternGetInteger(match, c.FC_INDEX, 0, &index);
        var face: c.FT_Face = null;
        if (c.FT_New_Face(self.ft_lib, @ptrCast(file), index, &face) != 0) return null;
        return face;
    }

    /// Open the colour emoji face and HarfBuzz on it, the first time a code
    /// point needs it, so plain text never pays for fontconfig.
    fn ensureFallback(self: *FontAtlas) void {
        if (self.fallback_ready or self.ft_lib == null) return;
        self.fallback_ready = true;
        _ = c.FcInit();
        var face: c.FT_Face = null;
        if (c.FcPatternCreate()) |pat| {
            _ = c.FcPatternAddString(pat, c.FC_FAMILY, "emoji");
            _ = c.FcPatternAddBool(pat, c.FC_COLOR, c.FcTrue);
            face = self.openMatch(pat);
            if (face != null and !hasColor(face)) {
                _ = c.FT_Done_Face(face);
                face = null;
            }
        }
        if (face == null) face = openFirstFont(self.ft_lib, &emoji_candidates);
        if (face == null) return;
        if ((face.*.face_flags & c.FT_FACE_FLAG_SCALABLE) == 0 and face.*.num_fixed_sizes > 0) {
            // A bitmap font (CBDT): take its largest strike and scale down.
            var best: c_int = 0;
            var i: c_int = 1;
            while (i < face.*.num_fixed_sizes) : (i += 1) {
                if (face.*.available_sizes[@intCast(i)].y_ppem > face.*.available_sizes[@intCast(best)].y_ppem) best = i;
            }
            if (c.FT_Select_Size(face, best) != 0) {
                _ = c.FT_Done_Face(face);
                return;
            }
            self.emoji_strike_ppem = @intCast(@max(1, face.*.size.*.metrics.y_ppem));
        }
        self.faces[face_emoji] = face;
        self.emoji_hb = c.hb_ft_font_create_referenced(face);
        self.hb_buf = c.hb_buffer_create();
    }

    fn hasColor(face: c.FT_Face) bool {
        return (face.*.face_flags & c.FT_FACE_FLAG_COLOR) != 0;
    }

    fn hasChar(face: c.FT_Face, cp: u21) bool {
        return face != null and c.FT_Get_Char_Index(face, cp) != 0;
    }

    /// Faces the emoji segmenter asks about (emoji.zig's context).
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

    /// The face that draws CP: the styled text face, else a fallback that covers it
    /// (asking fontconfig once per code point), else the text face's tofu.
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
            if (c.FcPatternCreate()) |pat| {
                if (c.FcCharSetCreate()) |cs| {
                    _ = c.FcCharSetAddChar(cs, cp);
                    _ = c.FcPatternAddCharSet(pat, c.FC_CHARSET, cs);
                    c.FcCharSetDestroy(cs);
                }
                _ = c.FcPatternAddString(pat, c.FC_FAMILY, "sans-serif");
                const face = self.openMatch(pat);
                // Colour faces are drawn through the emoji path only.
                if (face != null and hasChar(face, cp) and !hasColor(face)) {
                    self.faces[self.faces_len] = face;
                    self.faces_len += 1;
                    return @intCast(self.faces_len - 1);
                }
                if (face != null) _ = c.FT_Done_Face(face);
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

    /// Drop the cached glyphs of one atlas after it was cleared.
    fn forget(self: *FontAtlas, color: bool) void {
        for (&self.cache) |*e| {
            if (e.used and e.color == color) e.used = false;
        }
    }

    /// The text glyph for CODEPOINT, from whichever face covers it.
    pub fn getGlyph(self: *FontAtlas, codepoint: u32, px_size: u16, bold: bool) ?GlyphInfo {
        return self.getGlyphStyled(codepoint, px_size, if (bold) face_bold else face_regular);
    }

    /// The text glyph for CODEPOINT using SGTG v2 FontFaceId (0..8).
    pub fn getGlyphStyled(self: *FontAtlas, codepoint: u32, px_size: u16, style: u8) ?GlyphInfo {
        if (style == face_emoji) {
            self.ensureFallback();
            if (self.faces[face_emoji]) |ef| {
                const idx = c.FT_Get_Char_Index(ef, codepoint);
                if (idx != 0) return self.getEmojiGlyph(idx, px_size);
            }
        }
        const face = self.faceForStyled(@intCast(@min(codepoint, 0x10FFFF)), style);
        const key = GlyphKey{ .codepoint = codepoint, .px_size = px_size, .bold = style, .face = face };
        const look = self.cached(key);
        if (look.hit) |g| return g;
        const index = c.FT_Get_Char_Index(self.faces[face], codepoint);
        const rendered = self.rasterize(key, index) orelse return null;
        self.cache[look.slot] = rendered;
        return rendered;
    }

    /// Glyph INDEX of the emoji face, as HarfBuzz shaped it.
    fn getEmojiGlyph(self: *FontAtlas, index: u32, px_size: u16) ?GlyphInfo {
        const key = GlyphKey{ .codepoint = glyph_index_bit | index, .px_size = px_size, .bold = 0, .face = face_emoji };
        const look = self.cached(key);
        if (look.hit) |g| return g;
        const rendered = self.rasterize(key, index) orelse return null;
        // A reset of the atlas may have emptied the slot's neighbours; the
        // slot itself is still the right place for this key.
        self.cache[look.slot] = rendered;
        return rendered;
    }

    fn setSize(self: *FontAtlas, face_i: u8, px: u16) void {
        if (face_i == face_emoji and self.emoji_strike_ppem != 0) return;
        if (self.cur_px[face_i] == px) return;
        const target_face = self.faces[face_i];
        _ = c.FT_Set_Pixel_Sizes(target_face, 0, px);
        // Any aliased face slots sharing the same FT_Face handle share cur_px.
        for (self.faces, 0..) |f, idx| {
            if (f == target_face) self.cur_px[idx] = px;
        }
    }

    fn rasterize(self: *FontAtlas, key: GlyphKey, index: c.FT_UInt) ?GlyphInfo {
        const face = self.faces[key.face];
        if (face == null) return null;
        self.setSize(key.face, key.px_size);
        const flags: i32 = if (key.face == face_emoji) @intCast(c.FT_LOAD_COLOR) else @intCast(c.FT_LOAD_DEFAULT);
        const le = c.FT_Load_Glyph(face, index, flags);
        if (le != 0) return null;
        const slot = face.*.glyph;
        if (slot.*.format != c.FT_GLYPH_FORMAT_BITMAP) {
            const re = c.FT_Render_Glyph(slot, c.FT_RENDER_MODE_NORMAL);
            if (re != 0) return null;
        }
        const bmp = slot.*.bitmap;
        if (bmp.pixel_mode == c.FT_PIXEL_MODE_BGRA) return self.placeColor(key, slot);
        return self.placeAlpha(key, slot);
    }

    fn placeAlpha(self: *FontAtlas, key: GlyphKey, slot: c.FT_GlyphSlot) ?GlyphInfo {
        const bmp = slot.*.bitmap;
        const bw: u32 = bmp.width;
        const bh: u32 = bmp.rows;
        const at = self.alpha.place(bw, bh) orelse return null;
        if (at.reset) self.forget(false);
        const pixels = self.alpha.pixels.?;
        if (bw > 0 and bh > 0 and bmp.buffer != null) {
            const pitch: usize = @intCast(@abs(bmp.pitch));
            var row: u32 = 0;
            while (row < bh) : (row += 1) {
                const dst_off = (@as(usize, at.y + row) * self.alpha.width) + at.x;
                const src = bmp.buffer[@as(usize, row) * pitch ..][0..bw];
                if (bmp.pixel_mode == c.FT_PIXEL_MODE_MONO) {
                    for (0..bw) |x| pixels[dst_off + x] = if ((src[x / 8] >> @intCast(7 - x % 8)) & 1 != 0) 255 else 0;
                } else @memcpy(pixels[dst_off .. dst_off + bw], src);
            }
        }
        var info = GlyphInfo{
            .key = key,
            .used = true,
            .bearing_x = slot.*.bitmap_left,
            .bearing_y = slot.*.bitmap_top,
            .advance_x = @as(f32, @floatFromInt(slot.*.advance.x)) / 64.0,
        };
        self.alpha.uv(at.x, at.y, bw, bh, &info);
        return info;
    }

    /// A BGRA (premultiplied) glyph into the RGBA atlas, box-filtered from a
    /// bitmap strike down to the text's pixel size.
    fn placeColor(self: *FontAtlas, key: GlyphKey, slot: c.FT_GlyphSlot) ?GlyphInfo {
        if (!self.rgba.alloc()) return null;
        const bmp = slot.*.bitmap;
        const sw: u32 = bmp.width;
        const sh: u32 = bmp.rows;
        const scale: f32 = if (self.emoji_strike_ppem != 0)
            @as(f32, @floatFromInt(key.px_size)) / @as(f32, @floatFromInt(self.emoji_strike_ppem))
        else
            1.0;
        const dw: u32 = if (sw == 0) 0 else @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(sw)) * scale))));
        const dh: u32 = if (sh == 0) 0 else @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(sh)) * scale))));
        const at = self.rgba.place(dw, dh) orelse return null;
        if (at.reset) self.forget(true);
        const pixels = self.rgba.pixels.?;
        if (dw > 0 and dh > 0 and bmp.buffer != null) {
            const pitch: usize = @intCast(@abs(bmp.pitch));
            var dy: u32 = 0;
            while (dy < dh) : (dy += 1) {
                const sy0 = dy * sh / dh;
                const sy1 = @max(sy0 + 1, (dy + 1) * sh / dh);
                var dx: u32 = 0;
                while (dx < dw) : (dx += 1) {
                    const sx0 = dx * sw / dw;
                    const sx1 = @max(sx0 + 1, (dx + 1) * sw / dw);
                    var sum: [4]u32 = .{ 0, 0, 0, 0 };
                    var y = sy0;
                    while (y < sy1) : (y += 1) {
                        var x = sx0;
                        while (x < sx1) : (x += 1) {
                            const p = bmp.buffer[@as(usize, y) * pitch + @as(usize, x) * 4 ..][0..4];
                            sum[0] += p[2]; // B G R A -> R G B A
                            sum[1] += p[1];
                            sum[2] += p[0];
                            sum[3] += p[3];
                        }
                    }
                    const n = (sy1 - sy0) * (sx1 - sx0);
                    const off = ((@as(usize, at.y + dy) * self.rgba.width) + at.x + dx) * 4;
                    for (0..4) |k| pixels[off + k] = @intCast(sum[k] / n);
                }
            }
        }
        var info = GlyphInfo{
            .key = key,
            .used = true,
            .color = true,
            .bearing_x = @intFromFloat(@round(@as(f32, @floatFromInt(slot.*.bitmap_left)) * scale)),
            .bearing_y = @intFromFloat(@round(@as(f32, @floatFromInt(slot.*.bitmap_top)) * scale)),
            .advance_x = @as(f32, @floatFromInt(slot.*.advance.x)) / 64.0 * scale,
        };
        self.rgba.uv(at.x, at.y, dw, dh, &info);
        return info;
    }

    // -------------------------------------------------------------- layout

    /// The glyphs of TEXT in order, each with its pen position: plain text
    /// code point by code point, emoji segments shaped by HarfBuzz.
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
        shaped: u32 = 0,
        shaped_i: u32 = 0,

        pub fn next(it: *RunIter) ?Placed {
            const a = it.atlas;
            while (true) {
                if (it.shaped_i < it.shaped) {
                    var n: c_uint = 0;
                    const infos = c.hb_buffer_get_glyph_infos(a.hb_buf, &n);
                    const gid = infos[it.shaped_i].codepoint;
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
                // ASCII only starts an emoji as a keycap (1️⃣, #️⃣), so plain text never
                // asks about the emoji face.
                const candidate = cp >= 0x80 or next_cp == emoji.vs16 or next_cp == emoji.keycap;
                if (candidate and emoji.startsEmoji(cp, next_cp, ctx) and a.emoji_hb != null) {
                    const end = emoji.segmentEnd(it.text, it.pos, ctx);
                    const buf = a.hb_buf;
                    c.hb_buffer_clear_contents(buf);
                    c.hb_buffer_add_utf8(buf, it.text.ptr, @intCast(it.text.len), @intCast(it.pos), @intCast(end - it.pos));
                    c.hb_buffer_guess_segment_properties(buf);
                    c.hb_shape(a.emoji_hb, buf, null, 0);
                    it.shaped = c.hb_buffer_get_length(buf);
                    it.shaped_i = 0;
                    it.pos = end;
                    continue;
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

    /// Upload the dirty rows of both atlases to GL.
    pub fn syncGpu(self: *FontAtlas) void {
        self.alpha.sync(c.GL_ALPHA);
        self.rgba.sync(c.GL_RGBA);
        self.gl_tex = self.alpha.gl_tex;
        self.gl_tex_color = self.rgba.gl_tex;
    }
};
