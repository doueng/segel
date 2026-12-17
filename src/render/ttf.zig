//! Pure Zig + Malm TrueType / OpenType Font Parser, GSUB Emoji Shaper,
//! CBDT/CBLC Colour Bitmap Strike Reader, and Analytic Quadratic-Bezier
//! Glyph Rasterizer.
//!
//! Replaces freetype2, fontconfig, and harfbuzz with zero C dependencies:
//!   - sfnt / TTC table directory (`head`, `maxp`, `hhea`, `hmtx`, `cmap`,
//!     `loca`, `glyf`, `GSUB`, `CBLC`, `CBDT`)
//!   - `cmap` format 4 (BMP) + format 12 (full Unicode U+0000..U+10FFFF)
//!   - `glyf` simple + compound outlines -> normalized quadratic Bezier curves
//!   - Exact analytic signed-area scanline coverage rasterizer (smooth AA)
//!   - `GSUB` Lookup Type 1 (single) & Type 4 (ligature) shaper for ZWJ emoji,
//!     flags, skin tones, keycaps, and programming ligatures
//!   - `CBLC`/`CBDT` formats 17/18/19 embedded PNG decoding via `render/image.zig`
const std = @import("std");
const image = @import("image.zig");
const tm = @import("ttf_math_malm.zig");

pub const QuadCurve = struct {
    x0: f32,
    y0: f32,
    cx: f32,
    cy: f32,
    x1: f32,
    y1: f32,
};

pub const AlphaGlyph = struct {
    width: u32,
    height: u32,
    bearing_x: i32,
    bearing_y: i32,
    advance_x: f32,
    pixels: []u8,
};

pub const ColorGlyph = struct {
    width: u32,
    height: u32,
    bearing_x: i32,
    bearing_y: i32,
    advance_x: f32,
    strike_ppem: u16,
    /// Straight RGBA8 pixels (width * height * 4).
    pixels: []u8,
};

const TableSlice = struct {
    off: usize = 0,
    len: usize = 0,
    fn valid(self: TableSlice) bool {
        return self.len > 0;
    }
};

fn readU16(data: []const u8, off: usize) ?u16 {
    if (off + 2 > data.len) return null;
    return std.mem.readInt(u16, data[off..][0..2], .big);
}

fn readI16(data: []const u8, off: usize) ?i16 {
    if (off + 2 > data.len) return null;
    return std.mem.readInt(i16, data[off..][0..2], .big);
}

fn readU32(data: []const u8, off: usize) ?u32 {
    if (off + 4 > data.len) return null;
    return std.mem.readInt(u32, data[off..][0..4], .big);
}

fn tagU32(s: *const [4]u8) u32 {
    return std.mem.readInt(u32, s, .big);
}

pub const FontFace = struct {
    data: []const u8 = &.{},
    owns_data: bool = false,
    units_per_em: u16 = 1000,
    index_to_loc_format: i16 = 0,
    num_glyphs: u16 = 0,
    num_hmetrics: u16 = 0,
    ascender: i16 = 800,
    descender: i16 = -200,
    is_color: bool = false,
    is_scalable: bool = false,
    best_strike_idx: usize = 0,
    best_strike_ppem: u16 = 0,

    t_cmap: TableSlice = .{},
    t_hmtx: TableSlice = .{},
    t_loca: TableSlice = .{},
    t_glyf: TableSlice = .{},
    t_gsub: TableSlice = .{},
    t_cblc: TableSlice = .{},
    t_cbdt: TableSlice = .{},

    cmap_fmt4_off: usize = 0,
    cmap_fmt12_off: usize = 0,

    pub fn initFromBytes(bytes: []const u8, owns: bool) ?FontFace {
        if (bytes.len < 12 or bytes.len > tm.max_font_bytes) return null;
        var sfnt_off: usize = 0;
        const magic = readU32(bytes, 0) orelse return null;
        if (magic == tagU32("ttcf")) {
            // TrueType Collection: pick face 0
            const num_fonts = readU32(bytes, 8) orelse return null;
            if (num_fonts == 0) return null;
            sfnt_off = readU32(bytes, 12) orelse return null;
        }
        if (sfnt_off + 12 > bytes.len) return null;
        const sfnt_ver = readU32(bytes, sfnt_off) orelse return null;
        if (sfnt_ver != 0x00010000 and sfnt_ver != tagU32("OTTO") and sfnt_ver != tagU32("true")) {
            return null;
        }
        const num_tables = readU16(bytes, sfnt_off + 4) orelse return null;
        var f: FontFace = .{ .data = bytes, .owns_data = owns };

        var t_head: TableSlice = .{};
        var t_maxp: TableSlice = .{};
        var t_hhea: TableSlice = .{};

        var ti: usize = 0;
        while (ti < num_tables) : (ti += 1) {
            const rec = sfnt_off + 12 + ti * 16;
            if (rec + 16 > bytes.len) break;
            const tag = readU32(bytes, rec) orelse break;
            const off: usize = readU32(bytes, rec + 8) orelse break;
            const len: usize = readU32(bytes, rec + 12) orelse break;
            if (!tm.slice_in_bounds(bytes.len, off, len)) continue;
            const sl = TableSlice{ .off = off, .len = len };
            if (tag == tagU32("head")) t_head = sl
            else if (tag == tagU32("maxp")) t_maxp = sl
            else if (tag == tagU32("hhea")) t_hhea = sl
            else if (tag == tagU32("hmtx")) f.t_hmtx = sl
            else if (tag == tagU32("cmap")) f.t_cmap = sl
            else if (tag == tagU32("loca")) f.t_loca = sl
            else if (tag == tagU32("glyf")) f.t_glyf = sl
            else if (tag == tagU32("GSUB")) f.t_gsub = sl
            else if (tag == tagU32("CBLC")) f.t_cblc = sl
            else if (tag == tagU32("CBDT")) f.t_cbdt = sl;
        }

        if (!t_head.valid() or !t_maxp.valid() or !t_hhea.valid() or !f.t_cmap.valid()) return null;
        f.units_per_em = readU16(bytes, t_head.off + 18) orelse return null;
        if (f.units_per_em == 0) return null;
        f.index_to_loc_format = readI16(bytes, t_head.off + 50) orelse return null;
        f.num_glyphs = readU16(bytes, t_maxp.off + 4) orelse return null;
        f.ascender = readI16(bytes, t_hhea.off + 4) orelse 800;
        f.descender = readI16(bytes, t_hhea.off + 6) orelse -200;
        f.num_hmetrics = readU16(bytes, t_hhea.off + 34) orelse 1;
        f.is_scalable = f.t_glyf.valid() and f.t_loca.valid();
        f.is_color = f.t_cblc.valid() and f.t_cbdt.valid();

        // Parse cmap subtables (prefer Unicode format 12, then format 4)
        const num_sub = readU16(bytes, f.t_cmap.off + 2) orelse 0;
        for (0..num_sub) |si| {
            const srec = f.t_cmap.off + 4 + si * 8;
            if (srec + 8 > bytes.len) break;
            const pid = readU16(bytes, srec) orelse break;
            const eid = readU16(bytes, srec + 2) orelse break;
            const sub_off = f.t_cmap.off + (readU32(bytes, srec + 4) orelse break);
            if (sub_off + 2 > bytes.len) continue;
            const fmt = readU16(bytes, sub_off) orelse continue;
            const is_unicode = (pid == 0) or (pid == 3 and (eid == 1 or eid == 10));
            if (!is_unicode) continue;
            if (fmt == 12) f.cmap_fmt12_off = sub_off;
            if (fmt == 4 and f.cmap_fmt4_off == 0) f.cmap_fmt4_off = sub_off;
        }
        if (f.cmap_fmt12_off == 0 and f.cmap_fmt4_off == 0) return null;

        // If color bitmap font (CBLC/CBDT), find the largest available strike
        if (f.is_color) {
            f.selectBestStrike();
        }
        return f;
    }

    pub fn deinit(self: *FontFace, gpa: std.mem.Allocator) void {
        if (self.owns_data and self.data.len > 0) {
            gpa.free(self.data);
        }
        self.* = .{};
    }

    fn selectBestStrike(self: *FontFace) void {
        const cblc = self.t_cblc;
        if (cblc.len < 8) return;
        const num_sizes = readU32(self.data, cblc.off + 4) orelse return;
        var best_ppem: u16 = 0;
        var best_idx: usize = 0;
        for (0..@min(num_sizes, 32)) |i| {
            const rec = cblc.off + 8 + i * 48;
            if (rec + 48 > self.data.len) break;
            const ppem_y: u16 = self.data[rec + 45];
            if (ppem_y > best_ppem) {
                best_ppem = ppem_y;
                best_idx = i;
            }
        }
        self.best_strike_idx = best_idx;
        self.best_strike_ppem = best_ppem;
    }

    // -------------------------------------------------------------- cmap

    pub fn glyphIndex(self: *const FontFace, cp: u32) u16 {
        if (self.cmap_fmt12_off != 0) {
            if (self.lookupFmt12(cp)) |gid| return gid;
        }
        if (self.cmap_fmt4_off != 0 and cp <= 0xFFFF) {
            if (self.lookupFmt4(@intCast(cp))) |gid| return gid;
        }
        return 0;
    }

    fn lookupFmt12(self: *const FontFace, cp: u32) ?u16 {
        const base = self.cmap_fmt12_off;
        const n_groups = readU32(self.data, base + 12) orelse return null;
        var lo: usize = 0;
        var hi: usize = n_groups;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const rec = base + 16 + mid * 12;
            const start = readU32(self.data, rec) orelse return null;
            const end = readU32(self.data, rec + 4) orelse return null;
            if (cp < start) {
                hi = mid;
            } else if (cp > end) {
                lo = mid + 1;
            } else {
                const start_gid = readU32(self.data, rec + 8) orelse return null;
                return @truncate(start_gid + (cp - start));
            }
        }
        return null;
    }

    fn lookupFmt4(self: *const FontFace, cp: u16) ?u16 {
        const base = self.cmap_fmt4_off;
        const seg_x2 = readU16(self.data, base + 6) orelse return null;
        const seg_count: usize = seg_x2 / 2;
        if (seg_count == 0) return null;
        const end_codes = base + 14;
        const start_codes = end_codes + seg_x2 + 2;
        const id_deltas = start_codes + seg_x2;
        const id_ranges = id_deltas + seg_x2;

        var lo: usize = 0;
        var hi: usize = seg_count;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const end_c = readU16(self.data, end_codes + mid * 2) orelse return null;
            if (cp > end_c) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        if (lo >= seg_count) return null;
        const start_c = readU16(self.data, start_codes + lo * 2) orelse return null;
        if (cp < start_c) return null;
        const delta = readI16(self.data, id_deltas + lo * 2) orelse return null;
        const range_off_pos = id_ranges + lo * 2;
        const range_off = readU16(self.data, range_off_pos) orelse return null;
        if (range_off == 0) {
            return @bitCast(@as(i16, @bitCast(cp)) +% delta);
        }
        const glyph_off = range_off_pos + range_off + @as(usize, cp - start_c) * 2;
        const raw_gid = readU16(self.data, glyph_off) orelse return null;
        if (raw_gid == 0) return 0;
        return @bitCast(@as(i16, @bitCast(raw_gid)) +% delta);
    }

    pub fn hasChar(self: *const FontFace, cp: u32) bool {
        return self.glyphIndex(cp) != 0;
    }

    // -------------------------------------------------------------- hmtx

    pub fn advanceWidthUnits(self: *const FontFace, gid: u16) u16 {
        if (!self.t_hmtx.valid() or self.num_hmetrics == 0) return self.units_per_em / 2;
        if (gid < self.num_hmetrics) {
            return readU16(self.data, self.t_hmtx.off + @as(usize, gid) * 4) orelse (self.units_per_em / 2);
        }
        return readU16(self.data, self.t_hmtx.off + @as(usize, self.num_hmetrics - 1) * 4) orelse (self.units_per_em / 2);
    }

    // -------------------------------------------------------------- GSUB (Emoji ZWJ / Flags / Ligatures)

    /// Shape a sequence of glyph IDs through the font's GSUB table (Lookup Type 1
    /// single substitutions + Lookup Type 4 ligature substitutions — covers
    /// NotoColorEmoji ZWJ, skin-tone, flag, keycap, and monospace ligatures).
    pub fn shapeGsub(self: *const FontFace, gids: []u16, len_in: usize) usize {
        if (!self.t_gsub.valid() or len_in == 0) return len_in;
        const gsub = self.t_gsub.off;
        const lookup_list_rel = readU16(self.data, gsub + 8) orelse return len_in;
        const ll = gsub + lookup_list_rel;
        const lookup_count = readU16(self.data, ll) orelse return len_in;

        var cur_len = len_in;
        for (0..@min(lookup_count, 256)) |li| {
            const lrel = readU16(self.data, ll + 2 + li * 2) orelse break;
            const lookup = ll + lrel;
            const ltype = readU16(self.data, lookup) orelse continue;
            const sub_count = readU16(self.data, lookup + 4) orelse continue;

            for (0..@min(sub_count, 64)) |si| {
                const srel = readU16(self.data, lookup + 6 + si * 2) orelse break;
                var sub = lookup + srel;
                var eff_type = ltype;
                if (ltype == 7) { // Extension substitution
                    eff_type = readU16(self.data, sub + 2) orelse continue;
                    const ext_off = readU32(self.data, sub + 4) orelse continue;
                    sub = sub + ext_off;
                }
                if (eff_type == 4) {
                    cur_len = self.applyLigatureSubtable(sub, gids, cur_len);
                } else if (eff_type == 1) {
                    self.applySingleSubtable(sub, gids[0..cur_len]);
                }
            }
        }
        return cur_len;
    }

    fn coverageIndex(self: *const FontFace, cov_off: usize, gid: u16) ?usize {
        const fmt = readU16(self.data, cov_off) orelse return null;
        if (fmt == 1) {
            const cnt = readU16(self.data, cov_off + 2) orelse return null;
            var lo: usize = 0;
            var hi: usize = cnt;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                const g = readU16(self.data, cov_off + 4 + mid * 2) orelse return null;
                if (gid < g) hi = mid else if (gid > g) lo = mid + 1 else return mid;
            }
            return null;
        } else if (fmt == 2) {
            const cnt = readU16(self.data, cov_off + 2) orelse return null;
            var lo: usize = 0;
            var hi: usize = cnt;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                const rec = cov_off + 4 + mid * 6;
                const start = readU16(self.data, rec) orelse return null;
                const end = readU16(self.data, rec + 2) orelse return null;
                if (gid < start) hi = mid else if (gid > end) lo = mid + 1 else {
                    const start_cov = readU16(self.data, rec + 4) orelse return null;
                    return start_cov + (gid - start);
                }
            }
            return null;
        }
        return null;
    }

    fn applySingleSubtable(self: *const FontFace, sub: usize, gids: []u16) void {
        const fmt = readU16(self.data, sub) orelse return;
        const cov_rel = readU16(self.data, sub + 2) orelse return;
        const cov = sub + cov_rel;
        for (gids) |*g| {
            const ci = self.coverageIndex(cov, g.*) orelse continue;
            if (fmt == 1) {
                const delta = readI16(self.data, sub + 4) orelse continue;
                g.* = @bitCast(@as(i16, @bitCast(g.*)) +% delta);
            } else if (fmt == 2) {
                const cnt = readU16(self.data, sub + 4) orelse continue;
                if (ci < cnt) {
                    g.* = readU16(self.data, sub + 6 + ci * 2) orelse g.*;
                }
            }
        }
    }

    fn applyLigatureSubtable(self: *const FontFace, sub: usize, gids: []u16, len_in: usize) usize {
        const fmt = readU16(self.data, sub) orelse return len_in;
        if (fmt != 1) return len_in;
        const cov_rel = readU16(self.data, sub + 2) orelse return len_in;
        const set_count = readU16(self.data, sub + 4) orelse return len_in;
        const cov = sub + cov_rel;

        var out_len = len_in;
        var i: usize = 0;
        while (i < out_len) {
            const ci = self.coverageIndex(cov, gids[i]) orelse {
                i += 1;
                continue;
            };
            if (ci >= set_count) {
                i += 1;
                continue;
            }
            const set_rel = readU16(self.data, sub + 6 + ci * 2) orelse {
                i += 1;
                continue;
            };
            const lset = sub + set_rel;
            const lig_count = readU16(self.data, lset) orelse {
                i += 1;
                continue;
            };
            for (0..lig_count) |k| {
                const lig_rel = readU16(self.data, lset + 2 + k * 2) orelse break;
                const lig = lset + lig_rel;
                const lig_glyph = readU16(self.data, lig) orelse break;
                const comp_count = readU16(self.data, lig + 2) orelse break;
                if (comp_count == 0 or i + comp_count > out_len) continue;
                var ok = true;
                for (1..comp_count) |c_idx| {
                    const want = readU16(self.data, lig + 4 + (c_idx - 1) * 2) orelse {
                        ok = false;
                        break;
                    };
                    if (gids[i + c_idx] != want) {
                        ok = false;
                        break;
                    }
                }
                if (ok) {
                    gids[i] = lig_glyph;
                    const drop = comp_count - 1;
                    if (drop > 0 and i + comp_count < out_len) {
                        std.mem.copyForwards(u16, gids[i + 1 .. out_len - drop], gids[i + comp_count .. out_len]);
                    }
                    out_len -= drop;
                    break;
                }
            }
            i += 1;
        }
        return out_len;
    }

    // -------------------------------------------------------------- CBLC / CBDT Color Emoji

    pub fn loadColorBitmap(self: *const FontFace, gpa: std.mem.Allocator, gid: u16) ?ColorGlyph {
        if (!self.is_color or self.best_strike_ppem == 0) return null;
        const cblc = self.t_cblc.off;
        const cbdt = self.t_cbdt.off;
        const strike_rec = cblc + 8 + self.best_strike_idx * 48;
        if (strike_rec + 48 > self.data.len) return null;

        const sub_array_off = cblc + (readU32(self.data, strike_rec) orelse return null);
        const num_subtables = readU32(self.data, strike_rec + 8) orelse return null;

        for (0..@min(num_subtables, 256)) |si| {
            const elem = sub_array_off + si * 8;
            const first_gid = readU16(self.data, elem) orelse break;
            const last_gid = readU16(self.data, elem + 2) orelse break;
            if (gid < first_gid or gid > last_gid) continue;
            const add_off = readU32(self.data, elem + 4) orelse break;
            const sub = sub_array_off + add_off;
            const index_fmt = readU16(self.data, sub) orelse continue;
            const img_fmt = readU16(self.data, sub + 2) orelse continue;
            const img_data_base = cbdt + (readU32(self.data, sub + 4) orelse continue);

            var data_off: usize = 0;
            var data_len: usize = 0;
            if (index_fmt == 1) {
                const idx = gid - first_gid;
                const o0 = readU32(self.data, sub + 8 + @as(usize, idx) * 4) orelse continue;
                const o1 = readU32(self.data, sub + 8 + @as(usize, idx + 1) * 4) orelse continue;
                if (o1 <= o0) return null;
                data_off = img_data_base + o0;
                data_len = o1 - o0;
            } else if (index_fmt == 3) {
                const idx = gid - first_gid;
                const o0 = readU16(self.data, sub + 8 + @as(usize, idx) * 2) orelse continue;
                const o1 = readU16(self.data, sub + 8 + @as(usize, idx + 1) * 2) orelse continue;
                if (o1 <= o0) return null;
                data_off = img_data_base + o0;
                data_len = o1 - o0;
            } else continue;

            if (!tm.slice_in_bounds(self.data.len, data_off, data_len)) return null;
            const rec = self.data[data_off .. data_off + data_len];

            var bearing_x: i32 = 0;
            var bearing_y: i32 = @intCast(self.best_strike_ppem);
            var advance_x: f32 = @floatFromInt(self.best_strike_ppem);
            var png_slice: []const u8 = &.{};

            if (img_fmt == 17 and rec.len >= 9) {
                // SmallGlyphMetrics (5 bytes) + u32 dataLen + PNG
                bearing_x = @as(i8, @bitCast(rec[2]));
                bearing_y = @as(i8, @bitCast(rec[3]));
                advance_x = @floatFromInt(rec[4]);
                const plen = readU32(rec, 5) orelse return null;
                if (9 + plen > rec.len) return null;
                png_slice = rec[9 .. 9 + plen];
            } else if (img_fmt == 18 and rec.len >= 12) {
                // BigGlyphMetrics (8 bytes) + u32 dataLen + PNG
                bearing_x = @as(i8, @bitCast(rec[2]));
                bearing_y = @as(i8, @bitCast(rec[3]));
                advance_x = @floatFromInt(rec[4]);
                const plen = readU32(rec, 8) orelse return null;
                if (12 + plen > rec.len) return null;
                png_slice = rec[12 .. 12 + plen];
            } else if (img_fmt == 19 and rec.len >= 4) {
                const plen = readU32(rec, 0) orelse return null;
                if (4 + plen > rec.len) return null;
                png_slice = rec[4 .. 4 + plen];
            } else continue;

            const dec = image.decodePngRgba(gpa, png_slice) catch return null;
            return .{
                .width = dec.width,
                .height = dec.height,
                .bearing_x = bearing_x,
                .bearing_y = bearing_y,
                .advance_x = advance_x,
                .strike_ppem = self.best_strike_ppem,
                .pixels = dec.pixels,
            };
        }
        return null;
    }

    // -------------------------------------------------------------- glyf Quadratic Bezier Extraction

    fn glyfOffset(self: *const FontFace, gid: u16) ?struct { off: usize, len: usize } {
        if (!self.is_scalable or gid >= self.num_glyphs) return null;
        var o0: usize = 0;
        var o1: usize = 0;
        if (self.index_to_loc_format == 0) {
            o0 = @as(usize, readU16(self.data, self.t_loca.off + @as(usize, gid) * 2) orelse return null) * 2;
            o1 = @as(usize, readU16(self.data, self.t_loca.off + @as(usize, gid + 1) * 2) orelse return null) * 2;
        } else {
            o0 = readU32(self.data, self.t_loca.off + @as(usize, gid) * 4) orelse return null;
            o1 = readU32(self.data, self.t_loca.off + @as(usize, gid + 1) * 4) orelse return null;
        }
        if (o1 <= o0 or o1 > self.t_glyf.len) return null;
        return .{ .off = self.t_glyf.off + o0, .len = o1 - o0 };
    }

    /// Extract all quadratic Bezier curves of glyph `gid` (supporting simple and
    /// compound glyphs), transformed by affine `(a,b,c,d,tx,ty)` into font units.
    pub fn extractCurves(
        self: *const FontFace,
        gpa: std.mem.Allocator,
        gid: u16,
        curves: *std.ArrayList(QuadCurve),
        depth: u8,
        m_a: f32,
        m_b: f32,
        m_c: f32,
        m_d: f32,
        tx: f32,
        ty: f32,
    ) void {
        if (depth > 8) return;
        const loc = self.glyfOffset(gid) orelse return;
        if (loc.len < 10) return;
        const g = self.data[loc.off .. loc.off + loc.len];
        const num_contours = readI16(g, 0) orelse return;

        if (num_contours > 0) {
            const nc: usize = @intCast(num_contours);
            if (10 + nc * 2 + 2 > g.len) return;
            const last_pt = readU16(g, 10 + (nc - 1) * 2) orelse return;
            const npts: usize = @as(usize, last_pt) + 1;
            if (npts > 4096) return;
            const instr_len = readU16(g, 10 + nc * 2) orelse return;
            var pos: usize = 10 + nc * 2 + 2 + instr_len;
            if (pos > g.len) return;

            var flags: [4096]u8 = undefined;
            var fi: usize = 0;
            while (fi < npts and pos < g.len) {
                const fl = g[pos];
                pos += 1;
                flags[fi] = fl;
                fi += 1;
                if ((fl & 0x08) != 0 and pos < g.len) {
                    const rep = g[pos];
                    pos += 1;
                    for (0..rep) |_| {
                        if (fi >= npts) break;
                        flags[fi] = fl;
                        fi += 1;
                    }
                }
            }
            if (fi < npts) return;

            var xs: [4096]f32 = undefined;
            var ys: [4096]f32 = undefined;
            var cx_i: i32 = 0;
            for (0..npts) |i| {
                const fl = flags[i];
                if ((fl & 0x02) != 0) {
                    if (pos >= g.len) return;
                    const dx: i32 = g[pos];
                    pos += 1;
                    cx_i += if ((fl & 0x10) != 0) dx else -dx;
                } else if ((fl & 0x10) == 0) {
                    const dx = readI16(g, pos) orelse return;
                    pos += 2;
                    cx_i += dx;
                }
                xs[i] = @floatFromInt(cx_i);
            }
            var cy_i: i32 = 0;
            for (0..npts) |i| {
                const fl = flags[i];
                if ((fl & 0x04) != 0) {
                    if (pos >= g.len) return;
                    const dy: i32 = g[pos];
                    pos += 1;
                    cy_i += if ((fl & 0x20) != 0) dy else -dy;
                } else if ((fl & 0x20) == 0) {
                    const dy = readI16(g, pos) orelse return;
                    pos += 2;
                    cy_i += dy;
                }
                ys[i] = @floatFromInt(cy_i);
            }

            // Apply affine transform
            for (0..npts) |i| {
                const ox = xs[i];
                const oy = ys[i];
                xs[i] = m_a * ox + m_c * oy + tx;
                ys[i] = m_b * ox + m_d * oy + ty;
            }

            // Convert each contour into explicit quadratic Bezier segments
            var start: usize = 0;
            for (0..nc) |ci| {
                const end_pt: usize = readU16(g, 10 + ci * 2) orelse break;
                if (end_pt < start or end_pt >= npts) break;
                const cnt = end_pt - start + 1;
                if (cnt >= 2) {
                    const first_on = (flags[start] & 1) != 0;
                    const last_on = (flags[end_pt] & 1) != 0;
                    var sx: f32 = undefined;
                    var sy: f32 = undefined;
                    var idx_start: usize = 0;
                    if (first_on) {
                        sx = xs[start];
                        sy = ys[start];
                        idx_start = 1;
                    } else if (last_on) {
                        sx = xs[end_pt];
                        sy = ys[end_pt];
                        idx_start = 0;
                    } else {
                        sx = 0.5 * (xs[start] + xs[end_pt]);
                        sy = 0.5 * (ys[start] + ys[end_pt]);
                        idx_start = 0;
                    }
                    var px = sx;
                    var py = sy;
                    var have_ctrl = false;
                    var ctrl_x: f32 = 0;
                    var ctrl_y: f32 = 0;

                    var k: usize = 0;
                    while (k < cnt) : (k += 1) {
                        const pi = start + ((idx_start + k) % cnt);
                        const on = (flags[pi] & 1) != 0;
                        const nx = xs[pi];
                        const ny = ys[pi];
                        if (on) {
                            if (have_ctrl) {
                                curves.append(gpa, .{ .x0 = px, .y0 = py, .cx = ctrl_x, .cy = ctrl_y, .x1 = nx, .y1 = ny }) catch return;
                                have_ctrl = false;
                            } else {
                                curves.append(gpa, .{ .x0 = px, .y0 = py, .cx = 0.5 * (px + nx), .cy = 0.5 * (py + ny), .x1 = nx, .y1 = ny }) catch return;
                            }
                            px = nx;
                            py = ny;
                        } else {
                            if (have_ctrl) {
                                const mx = 0.5 * (ctrl_x + nx);
                                const my = 0.5 * (ctrl_y + ny);
                                curves.append(gpa, .{ .x0 = px, .y0 = py, .cx = ctrl_x, .cy = ctrl_y, .x1 = mx, .y1 = my }) catch return;
                                px = mx;
                                py = my;
                            }
                            ctrl_x = nx;
                            ctrl_y = ny;
                            have_ctrl = true;
                        }
                    }
                    if (have_ctrl) {
                        curves.append(gpa, .{ .x0 = px, .y0 = py, .cx = ctrl_x, .cy = ctrl_y, .x1 = sx, .y1 = sy }) catch return;
                    } else if (px != sx or py != sy) {
                        curves.append(gpa, .{ .x0 = px, .y0 = py, .cx = 0.5 * (px + sx), .cy = 0.5 * (py + sy), .x1 = sx, .y1 = sy }) catch return;
                    }
                }
                start = end_pt + 1;
            }
        } else if (num_contours < 0) {
            // Compound glyph
            var pos: usize = 10;
            while (pos + 4 <= g.len) {
                const fl = readU16(g, pos) orelse break;
                const sub_gid = readU16(g, pos + 2) orelse break;
                pos += 4;
                var dx: f32 = 0;
                var dy: f32 = 0;
                if ((fl & 0x0001) != 0) {
                    // ARG_1_AND_2_ARE_WORDS
                    if ((fl & 0x0002) != 0) {
                        dx = @floatFromInt(readI16(g, pos) orelse break);
                        dy = @floatFromInt(readI16(g, pos + 2) orelse break);
                    }
                    pos += 4;
                } else {
                    if ((fl & 0x0002) != 0 and pos + 2 <= g.len) {
                        dx = @floatFromInt(@as(i8, @bitCast(g[pos])));
                        dy = @floatFromInt(@as(i8, @bitCast(g[pos + 1])));
                    }
                    pos += 2;
                }
                var ca: f32 = 1;
                var cb: f32 = 0;
                var cc: f32 = 0;
                var cd: f32 = 1;
                if ((fl & 0x0008) != 0) {
                    const s = @as(f32, @floatFromInt(readI16(g, pos) orelse break)) / 16384.0;
                    ca = s;
                    cd = s;
                    pos += 2;
                } else if ((fl & 0x0040) != 0) {
                    ca = @as(f32, @floatFromInt(readI16(g, pos) orelse break)) / 16384.0;
                    cd = @as(f32, @floatFromInt(readI16(g, pos + 2) orelse break)) / 16384.0;
                    pos += 4;
                } else if ((fl & 0x0080) != 0) {
                    ca = @as(f32, @floatFromInt(readI16(g, pos) orelse break)) / 16384.0;
                    cb = @as(f32, @floatFromInt(readI16(g, pos + 2) orelse break)) / 16384.0;
                    cc = @as(f32, @floatFromInt(readI16(g, pos + 4) orelse break)) / 16384.0;
                    cd = @as(f32, @floatFromInt(readI16(g, pos + 6) orelse break)) / 16384.0;
                    pos += 8;
                }
                const na = m_a * ca + m_c * cb;
                const nb = m_b * ca + m_d * cb;
                const nc = m_a * cc + m_c * cd;
                const nd = m_b * cc + m_d * cd;
                const ntx = m_a * dx + m_c * dy + tx;
                const nty = m_b * dx + m_d * dy + ty;
                self.extractCurves(gpa, sub_gid, curves, depth + 1, na, nb, nc, nd, ntx, nty);
                if ((fl & 0x0020) == 0) break; // MORE_COMPONENTS
            }
        }
    }

    // -------------------------------------------------------------- Analytic Area-Coverage Rasterizer

    const Edge = struct {
        x0: f32,
        y0: f32,
        x1: f32,
        y1: f32,
        dir: f32, // +1 downward, -1 upward
    };

    fn flattenCurve(gpa: std.mem.Allocator, edges: *std.ArrayList(Edge), x0: f32, y0: f32, cx: f32, cy: f32, x1: f32, y1: f32, depth: u8) void {
        const mx = 0.25 * (x0 + 2.0 * cx + x1);
        const my = 0.25 * (y0 + 2.0 * cy + y1);
        const lx = 0.5 * (x0 + x1);
        const ly = 0.5 * (y0 + y1);
        const dx = mx - lx;
        const dy = my - ly;
        if (depth >= 7 or (dx * dx + dy * dy) <= 0.04) {
            if (@abs(y1 - y0) > 1e-5) {
                if (y0 < y1) {
                    edges.append(gpa, .{ .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1, .dir = 1.0 }) catch {};
                } else {
                    edges.append(gpa, .{ .x0 = x1, .y0 = y1, .x1 = x0, .y1 = y0, .dir = -1.0 }) catch {};
                }
            }
            return;
        }
        const ax = 0.5 * (x0 + cx);
        const ay = 0.5 * (y0 + cy);
        const bx = 0.5 * (cx + x1);
        const by = 0.5 * (cy + y1);
        flattenCurve(gpa, edges, x0, y0, ax, ay, mx, my, depth + 1);
        flattenCurve(gpa, edges, mx, my, bx, by, x1, y1, depth + 1);
    }

    /// Rasterize glyph `gid` at `px_size` using exact analytic signed-area coverage
    /// directly from TrueType quadratic Bezier outlines (zero FreeType).
    pub fn rasterizeAlpha(self: *const FontFace, gpa: std.mem.Allocator, gid: u16, px_size: u16) ?AlphaGlyph {
        const scale: f32 = @as(f32, @floatFromInt(px_size)) / @as(f32, @floatFromInt(self.units_per_em));
        const advance_x: f32 = @as(f32, @floatFromInt(self.advanceWidthUnits(gid))) * scale;

        var curves: std.ArrayList(QuadCurve) = .empty;
        defer curves.deinit(gpa);
        self.extractCurves(gpa, gid, &curves, 0, 1, 0, 0, 1, 0, 0);

        if (curves.items.len == 0) {
            // Space or empty glyph: still return valid advance width
            return .{
                .width = 0,
                .height = 0,
                .bearing_x = 0,
                .bearing_y = 0,
                .advance_x = advance_x,
                .pixels = &.{},
            };
        }

        // Compute tight scaled pixel bounding box (y flipped: top = -ymax, bottom = -ymin)
        var min_x: f32 = std.math.inf(f32);
        var max_x: f32 = -std.math.inf(f32);
        var min_y: f32 = std.math.inf(f32);
        var max_y: f32 = -std.math.inf(f32);
        for (curves.items) |cv| {
            const pts_x = [_]f32{ cv.x0 * scale, cv.cx * scale, cv.x1 * scale };
            const pts_y = [_]f32{ -cv.y0 * scale, -cv.cy * scale, -cv.y1 * scale };
            for (pts_x) |px| {
                if (px < min_x) min_x = px;
                if (px > max_x) max_x = px;
            }
            for (pts_y) |py| {
                if (py < min_y) min_y = py;
                if (py > max_y) max_y = py;
            }
        }
        const ix0: i32 = @intFromFloat(@floor(min_x));
        const iy0: i32 = @intFromFloat(@floor(min_y));
        const ix1: i32 = @intFromFloat(@ceil(max_x));
        const iy1: i32 = @intFromFloat(@ceil(max_y));
        const box = tm.clamp_glyph_box(ix0, iy0, ix1, iy1);
        if (box.w == 0 or box.h == 0) {
            return .{
                .width = 0,
                .height = 0,
                .bearing_x = 0,
                .bearing_y = 0,
                .advance_x = advance_x,
                .pixels = &.{},
            };
        }
        const w: usize = @intCast(box.w);
        const h: usize = @intCast(box.h);
        const ox: f32 = @floatFromInt(box.x0);
        const oy: f32 = @floatFromInt(box.y0);

        var edges: std.ArrayList(Edge) = .empty;
        defer edges.deinit(gpa);
        for (curves.items) |cv| {
            flattenCurve(
                gpa,
                &edges,
                cv.x0 * scale - ox,
                -cv.y0 * scale - oy,
                cv.cx * scale - ox,
                -cv.cy * scale - oy,
                cv.x1 * scale - ox,
                -cv.y1 * scale - oy,
                0,
            );
        }

        // Accumulate exact analytic signed coverage per pixel row
        const pixels = gpa.alloc(u8, w * h) catch return null;
        const cov = gpa.alloc(f32, w + 1) catch {
            gpa.free(pixels);
            return null;
        };
        defer gpa.free(cov);
        const area = gpa.alloc(f32, w + 1) catch {
            gpa.free(pixels);
            return null;
        };
        defer gpa.free(area);

        for (0..h) |row| {
            @memset(cov, 0.0);
            @memset(area, 0.0);
            const y_top: f32 = @floatFromInt(row);
            const y_bot: f32 = y_top + 1.0;

            for (edges.items) |e| {
                if (e.y1 <= y_top or e.y0 >= y_bot) continue;
                const sy0 = @max(e.y0, y_top);
                const sy1 = @min(e.y1, y_bot);
                const dy = sy1 - sy0;
                if (dy <= 1e-6) continue;

                const inv_dy = 1.0 / (e.y1 - e.y0);
                const sx0 = e.x0 + (sy0 - e.y0) * (e.x1 - e.x0) * inv_dy;
                const sx1 = e.x0 + (sy1 - e.y0) * (e.x1 - e.x0) * inv_dy;
                const x_min = @min(sx0, sx1);
                const x_max = @max(sx0, sx1);
                const sdy = dy * e.dir;

                const ix_min: i32 = @intFromFloat(@floor(x_min));
                const ix_max: i32 = @intFromFloat(@floor(x_max));

                if (ix_min == ix_max) {
                    if (ix_min < 0) {
                        cov[0] += sdy;
                    } else if (ix_min < box.w) {
                        const xi: usize = @intCast(ix_min);
                        const x_mid = 0.5 * (sx0 + sx1) - @as(f32, @floatFromInt(ix_min));
                        area[xi] += sdy * (1.0 - x_mid);
                        cov[xi + 1] += sdy;
                    }
                } else {
                    const dx = x_max - x_min;
                    const slope = dy / dx;
                    var x_cur = ix_min;
                    while (x_cur <= ix_max) : (x_cur += 1) {
                        const px0 = @max(x_min, @as(f32, @floatFromInt(x_cur)));
                        const px1 = @min(x_max, @as(f32, @floatFromInt(x_cur + 1)));
                        const seg_dx = px1 - px0;
                        if (seg_dx <= 1e-6) continue;
                        const seg_dy = seg_dx * slope * e.dir;
                        if (x_cur < 0) {
                            cov[0] += seg_dy;
                        } else if (x_cur < box.w) {
                            const xi: usize = @intCast(x_cur);
                            const mid_local = 0.5 * (px0 + px1) - @as(f32, @floatFromInt(x_cur));
                            area[xi] += seg_dy * (1.0 - mid_local);
                            cov[xi + 1] += seg_dy;
                        }
                    }
                }
            }

            var accum: f32 = 0.0;
            for (0..w) |col| {
                accum += cov[col];
                pixels[row * w + col] = tm.coverage_to_alpha(accum + area[col]);
            }
        }

        return .{
            .width = @intCast(w),
            .height = @intCast(h),
            .bearing_x = box.x0,
            .bearing_y = -box.y0,
            .advance_x = advance_x,
            .pixels = pixels,
        };
    }
};
