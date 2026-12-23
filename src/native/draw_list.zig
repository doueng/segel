//! The native backend's frame model: what one composed output frame draws,
//! as a flat list of commands in physical output pixels (origin top-left,
//! y down), built from mapped Wayland surfaces and SGTG v2 slab snapshots.
//!
//! Two executors take a DrawList: the GLES2 backend (native/egl_gles.zig,
//! `-Dnative_gpu=true`) and `SoftRaster` below, pure Zig with no GPU and no
//! libc. SoftRaster is how `zig build native-test` sees real pixels from the
//! native pipeline, and the oracle the GPU path's pixels are checked against.
const std = @import("std");
const sgtg2 = @import("sgtg2");
const sgtg2_core = @import("../render/sgtg2_core.zig");
const font = @import("../render/font.zig");
const ui = @import("../render/ui.zig");
const annotations = @import("../render/annotations.zig");
const geo = @import("../render/scene_malm.zig");
const limits = @import("../limits.zig");
const math = @import("draw_list_math_malm.zig");
// The ^:dual sd_round_box the GLES shaders also compile, so the SoftRaster
// edge and the GPU edge stay one function.
const shaders = @import("../render/shaders_malm.zig");
pub const cursor_atlas = @import("cursor_atlas.zig");

/// Liquid Glass look (render/scene.malm).
pub const GlassParams = geo.GlassParams;
/// Glass panes one frame can blur (backdrops; their rims reuse the blur).
pub const GLASS_SLOTS = math.GLASS_SLOTS;
/// Live blurs kept across frames (limits.glass_live_max).
pub const GLASS_LIVE_MAX = limits.glass_live_max;
/// Glass keys of segel's cards: stable by anim_id, else by unshifted quad
/// index.
pub const card_key: u64 = 1 << 63;

/// Straight (non-premultiplied) RGBA in 0..1 (Z3-verified draw_list_math.malm).
pub const Color = math.Color;

pub const Rect = math.Rect;

/// Where a textured quad's pixels come from.
pub const TexSource = union(enum) {
    /// A wl_server surface slot: the executor's texture cache holds what the
    /// surface's last committed buffer showed (SHM copied on commit, dma-buf imported).
    surface: u16,
    /// A GL texture name that already exists (an SGTG v2 GPU image).
    gl: struct { name: u32, external: bool = false },
    /// The output's wallpaper, as the executor holds it (setWallpaper).
    wallpaper,
    /// The pointer's image (premultiplied ARGB), as the executor holds it
    /// (OutputRenderer.setCursorImage): the XCursor theme's `default`.
    cursor,
    /// Built-in high-DPI macOS cursor atlas (cursor_atlas.zig, 384x256 ARGB8888).
    cursor_atlas,
};

pub const RectCmd = struct {
    rect: Rect,
    radius: f32 = 0,
    border_w: f32 = 0,
    fill: Color,
    border: Color = .{},
    clip: Rect,
};

pub const TexCmd = struct {
    src: TexSource,
    rect: Rect,
    /// u0, v0, u1, v1 in texture space, v down (row 0 is the first row in memory).
    uv: [4]f32 = .{ 0, 0, 1, 1 },
    radius: f32 = 0,
    opacity: f32 = 1,
    has_alpha: bool = true,
    clip: Rect,
};

pub const GlyphCmd = struct {
    rect: Rect,
    uv: [4]f32,
    color: Color,
    /// From the RGBA colour atlas (premultiplied) rather than the alpha atlas.
    color_glyph: bool = false,
    clip: Rect,
};

/// Liquid Glass over `rect`, as render/glass.malm draws it: what the frame
/// shows so far around `rect` is copied and blurred with dual Kawase (down
/// then up through `prm.levels` half-size steps), then drawn back through
/// the edge shader (the bezel refracts and sharpens, the inside is graded and
/// tinted). With `rim` the light catch along the edge is added instead,
/// reading the blur its backdrop (same `slot`) made earlier in the frame.
pub const GlassCmd = struct {
    rect: Rect,
    radius: f32 = 0,
    opacity: f32 = 1,
    /// Bezel and refraction in physical px (scaledGlass).
    prm: GlassParams = .{},
    slot: u8 = 0,
    rim: bool = false,
    clip: Rect,
    /// The live blur cache's key (a window id, or `card_key` for segel's
    /// cards); 0 keeps nothing across frames.
    key: u64 = 0,
    /// Read the wallpaper's blur over the whole output (built once) instead
    /// of blurring what the frame shows so far: tiled windows, which only
    /// have the wallpaper behind them.
    bg: bool = false,
    /// Build the blur this frame; false reuses the cache's for `key` (the
    /// adapter plans this from the scene's backdrop damage).
    rebuild: bool = true,

    /// The integer box the blur covers: `rect` grown by the refraction's
    /// reach, within the output; null when it is too small to blur.
    pub fn blurBox(self: GlassCmd, out_w: u32, out_h: u32) ?[4]i32 {
        const reach = @min(self.prm.refraction, 0.45 * self.prm.bezel) + 8;
        const x0 = @max(@floor(self.rect.x - reach), 0);
        const y0 = @max(@floor(self.rect.y - reach), 0);
        const x1 = @min(@ceil(self.rect.x + self.rect.w + reach), @as(f32, @floatFromInt(out_w)));
        const y1 = @min(@ceil(self.rect.y + self.rect.h + reach), @as(f32, @floatFromInt(out_h)));
        if (x1 - x0 < 16 or y1 - y0 < 16) return null;
        std.debug.assert(x0 >= 0 and y0 >= 0);
        std.debug.assert(x1 - x0 >= 16 and y1 - y0 >= 16);
        return .{ @intFromFloat(x0), @intFromFloat(y0), @intFromFloat(x1 - x0), @intFromFloat(y1 - y0) };
    }
};

/// `prm` (logical px) at `scale`: bezel and refraction in physical px.
pub fn scaledGlass(prm: GlassParams, scale: f32) GlassParams {
    var p = prm;
    p.bezel = @max(1, prm.bezel * scale);
    p.refraction = prm.refraction * scale;
    return p;
}

/// The blur chain's level sizes for a W x H box: a quarter, an eighth and a
/// sixteenth, never under 8 px (render/glass.malm's chain-ensure).
pub fn blurLevelSize(w: i32, h: i32, level: usize) [2]i32 {
    return math.blur_level_size(w, h, level);
}

/// The pointer's bitmap (addArrowCursor): X outline, . fill, space clear;
/// the tip is the top-left cell.
pub const arrow_rows = [_][]const u8{
    "X",
    "XX",
    "X.X",
    "X..X",
    "X...X",
    "X....X",
    "X.....X",
    "X......X",
    "X.......X",
    "X........X",
    "X.........X",
    "X......XXXXX",
    "X...X..X",
    "X..XX..X",
    "X.X  X..X",
    "XX   X..X",
    "X     X..X",
    "      X..X",
    "       XX",
};
pub const arrow_w: f32 = 12;
pub const arrow_h: f32 = arrow_rows.len;

/// Physical px per arrow cell for a pointer of `target_px` (XCURSOR_SIZE x
/// scale), when no XCursor theme is installed: whole pixels, so the arrow
/// stays crisp, about as tall as the theme's arrow (some 0.8 of its size).
pub fn arrowUnit(target_px: f32) f32 {
    return @max(1, @floor(target_px * 0.8 / arrow_h));
}

/// Dots in one straight piece of an annotation arrow.
const arrow_dots_max = 128;
/// Commands the marks leave free: the biogate prompt and the pointer are
/// drawn after them, and a full list would drop those instead.
pub const annotation_reserve = 4096;
/// An annotation label's height and its gap to the mark, in logical px.
const annotation_label_h = 28;

pub const Cmd = union(enum) {
    rect: RectCmd,
    texture: TexCmd,
    glyph: GlyphCmd,
    glass: GlassCmd,
};

/// Finds an SGTG v2 image's GL texture (sgtg2_pool.findImageTex), or nothing.
pub const ImageLookup = struct {
    ctx: ?*anyopaque = null,
    find: ?*const fn (ctx: ?*anyopaque, surface_id: u64, image_id: u32) ?TexSource = null,

    fn get(self: ImageLookup, surface_id: u64, image_id: u32) ?TexSource {
        const f = self.find orelse return null;
        return f(self.ctx, surface_id, image_id);
    }
};

/// One SGTG v2 frame as sgtg2.beginRead returned it.
pub const Sgtg2Frame = struct {
    surface_id: u64,
    hdr: *const sgtg2.Sgtg2SlabHeader,
    meta: sgtg2.FrameMeta,
    slot: *const sgtg2.FrameSlot,
};

pub const DrawList = struct {
    width: u32,
    height: u32,
    clear: Color,
    cmds: []Cmd,
    len: usize = 0,
    /// Commands that did not fit in `cmds` (the frame drew without them).
    dropped: usize = 0,
    /// Glass backdrops so far this frame (their blur slots).
    glass_n: u8 = 0,
    /// The region this frame repaints (limitTo); null repaints everything.
    damage: ?Rect = null,
    /// segel's UiMotion shift, so card glass keys stay put (addUiTree).
    ui_shift: usize = 0,
    /// How the wallpaper covers the output (bg glass blurs it alone).
    wallpaper: ?TexCmd = null,

    pub fn init(buf: []Cmd, width: u32, height: u32, clear: Color) DrawList {
        return .{ .width = width, .height = height, .clear = clear, .cmds = buf };
    }

    pub fn reset(self: *DrawList, width: u32, height: u32, clear: Color) void {
        self.width = width;
        self.height = height;
        self.clear = clear;
        self.len = 0;
        self.dropped = 0;
        self.glass_n = 0;
        self.damage = null;
        self.wallpaper = null;
    }

    /// Repaint only `damage` (physical px): every command is clipped to it
    /// and the clear covers only it; the rest keeps what the target showed.
    pub fn limitTo(self: *DrawList, damage: Rect) void {
        const d = damage.intersect(self.output());
        self.damage = d;
        for (self.cmds[0..self.len]) |*cmd| switch (cmd.*) {
            inline else => |*c| c.clip = c.clip.intersect(d),
        };
    }

    pub fn items(self: *const DrawList) []const Cmd {
        return self.cmds[0..self.len];
    }

    pub fn output(self: *const DrawList) Rect {
        return .{ .w = @floatFromInt(self.width), .h = @floatFromInt(self.height) };
    }

    /// Append `cmd` unless nothing of it can show (outside its clip or the output).
    fn push(self: *DrawList, cmd: Cmd) void {
        const r, const clip = switch (cmd) {
            inline else => |c| .{ c.rect, c.clip },
        };
        if (r.intersect(clip).intersect(self.output()).isEmpty()) return;
        std.debug.assert(self.len <= self.cmds.len);
        std.debug.assert(std.math.isFinite(r.x) and std.math.isFinite(r.y) and std.math.isFinite(r.w) and std.math.isFinite(r.h));
        std.debug.assert(r.w > 0 and r.h > 0);
        if (self.len >= self.cmds.len) {
            self.dropped += 1;
            return;
        }
        self.cmds[self.len] = cmd;
        self.len += 1;
    }

    pub fn addRect(self: *DrawList, cmd: RectCmd) void {
        if (cmd.fill.a <= 0 and (cmd.border_w <= 0 or cmd.border.a <= 0)) return;
        self.push(.{ .rect = cmd });
    }

    pub fn addTexture(self: *DrawList, cmd: TexCmd) void {
        if (cmd.opacity <= 0) return;
        self.push(.{ .texture = cmd });
    }

    pub fn addGlyph(self: *DrawList, cmd: GlyphCmd) void {
        if (cmd.color.a <= 0) return;
        self.push(.{ .glyph = cmd });
    }

    /// Glass under `rect` (physical px, `prm` already scaled): its index in
    /// the list for addGlassRim, or null when none is drawn.
    pub fn addGlass(self: *DrawList, rect: Rect, radius: f32, opacity: f32, prm: GlassParams, clip: Rect) ?usize {
        return self.addGlassKeyed(rect, radius, opacity, prm, clip, 0, false);
    }

    /// addGlass with the live cache's `key` (0: none) and `bg` (blur the
    /// wallpaper, not the frame).
    pub fn addGlassKeyed(self: *DrawList, rect: Rect, radius: f32, opacity: f32, prm: GlassParams, clip: Rect, key: u64, bg: bool) ?usize {
        if (opacity <= 0.001) return null;
        if (self.glass_n >= GLASS_SLOTS) {
            self.dropped += 1;
            return null;
        }
        const cmd: GlassCmd = .{ .rect = rect, .radius = radius, .opacity = opacity, .prm = prm, .slot = self.glass_n, .clip = clip, .key = key, .bg = bg };
        if (cmd.blurBox(self.width, self.height) == null) return null;
        const before = self.len;
        self.push(.{ .glass = cmd });
        if (self.len == before) return null;
        std.debug.assert(cmd.slot < GLASS_SLOTS);
        self.glass_n += 1;
        std.debug.assert(self.glass_n <= GLASS_SLOTS);
        return before;
    }

    /// The light catch of the glass at `idx` (addGlass), over what was drawn since.
    pub fn addGlassRim(self: *DrawList, idx: ?usize) void {
        const i = idx orelse return;
        std.debug.assert(i < self.len);
        std.debug.assert(self.cmds[i] == .glass);
        var g = self.cmds[i].glass;
        std.debug.assert(g.slot < GLASS_SLOTS);
        if (g.prm.highlight <= 0) return;
        g.rim = true;
        self.push(.{ .glass = g });
    }

    /// The part `uv` of a mapped Wayland surface's last committed buffer
    /// (wl_server.surfaceView), scaled into `win`.
    pub fn addSurface(self: *DrawList, surface_idx: u16, win: Rect, uv: [4]f32, has_alpha: bool, radius: f32) void {
        self.addTexture(.{ .src = .{ .surface = surface_idx }, .rect = win, .uv = uv, .has_alpha = has_alpha, .radius = radius, .clip = win });
    }

    /// Built-in macOS Retina cursor shape (`wp_cursor_shape_v1` 1..34) centered on
    /// its hotspot at logical `(cx, cy)`, logical size `size_pt`, at `scale`.
    pub fn addCursorShape(self: *DrawList, shape: u32, cx: f32, cy: f32, size_pt: f32, scale: f32) void {
        const sp = cursor_atlas.specForShape(shape);
        const r = cursor_atlas.shapeRect(shape, cx, cy, size_pt, scale);
        self.addTexture(.{
            .src = .cursor_atlas,
            .rect = .{ .x = r[0], .y = r[1], .w = r[2], .h = r[3] },
            .uv = cursor_atlas.glyphUv(sp.glyph),
            .has_alpha = true,
            .clip = self.output(),
        });
    }

    /// Client-supplied cursor surface (`wl_pointer.set_cursor`), already positioned
    /// in physical pixels with its hotspot aligned to the pointer, showing
    /// part `uv` of its buffer (wl_server.surfaceView).
    pub fn addCursorSurface(self: *DrawList, surface_idx: u16, rect: Rect, uv: [4]f32) void {
        self.addTexture(.{
            .src = .{ .surface = surface_idx },
            .rect = rect,
            .uv = uv,
            .has_alpha = true,
            .clip = self.output(),
        });
    }

    /// segel's pointer at (x, y) physical px, its tip there: the arrow,
    /// `unit` physical px per bitmap cell, as rect runs (no texture, so both
    /// executors draw it), black outline and white fill.
    pub fn addArrowCursor(self: *DrawList, x: f32, y: f32, unit: f32) void {
        const outline: Color = .{ .r = 0, .g = 0, .b = 0, .a = 1 };
        const fill: Color = .{ .r = 1, .g = 1, .b = 1, .a = 1 };
        const clip = self.output();
        for (arrow_rows, 0..) |row, r| {
            var c: usize = 0;
            while (c < row.len) {
                const ch = row[c];
                var e = c + 1;
                while (e < row.len and row[e] == ch) e += 1;
                if (ch != ' ') self.addRect(.{
                    .rect = .{ .x = x + @as(f32, @floatFromInt(c)) * unit, .y = y + @as(f32, @floatFromInt(r)) * unit, .w = @as(f32, @floatFromInt(e - c)) * unit, .h = unit },
                    .fill = if (ch == 'X') outline else fill,
                    .clip = clip,
                });
                c = e;
            }
        }
    }

    /// One SGTG v2 frame inside `win` (physical px), in this
    /// order: background, below-bg images, layer-0 rects and tables, cell
    /// backgrounds and decorations, cursor, below-text images, cell glyphs,
    /// text spans, above-text images. `atlas` null leaves the text out.
    pub fn addSgtg2(self: *DrawList, frame: Sgtg2Frame, win: Rect, opacity: f32, atlas: ?*font.FontAtlas, images: ImageLookup) void {
        const meta = frame.meta;
        const slot = frame.slot;
        // Cell and font metrics are per frame (FrameMeta, inside the seqlock);
        // the slab header keeps only the producer's initial defaults, so read
        // them from the frame, falling back to it for legacy producers.
        const mt = meta.resolveMetrics(frame.hdr);
        self.addRect(.{ .rect = win, .fill = Color.fromSgtg(meta.bg_rgba, opacity), .clip = win });

        const scroll_x = meta.scroll_x_px;
        const scroll_y = meta.scroll_y_px;
        const ox = win.x + @as(f32, @floatFromInt(meta.pad_x)) - scroll_x;
        const oy = win.y + @as(f32, @floatFromInt(meta.pad_y)) - scroll_y;
        const cw: f32 = @floatFromInt(@max(mt.cell_w, 1));
        const ch: f32 = @floatFromInt(@max(mt.cell_h, 1));
        const cols: usize = meta.cols;
        const rows: usize = meta.rows;
        const cell_limit = @min(@as(usize, meta.cell_count), sgtg2.MAX_CELLS);
        const imgs = slot.images[0..@min(@as(usize, meta.image_count), sgtg2.MAX_IMAGES)];

        self.addSgtg2Images(frame.surface_id, imgs, 0, win, scroll_x, scroll_y, opacity, images);

        for (slot.rects[0..@min(@as(usize, meta.rect_count), sgtg2.MAX_RECTS)]) |rc| {
            if (rc.layer != 0) continue;
            const scroll = (rc.flags & sgtg2.RECT_APPLY_SCROLL) != 0;
            self.addRect(.{
                .rect = .{
                    .x = win.x + rc.x_px - (if (scroll) scroll_x else 0),
                    .y = win.y + rc.y_px - (if (scroll) scroll_y else 0),
                    .w = rc.w_px,
                    .h = rc.h_px,
                },
                .radius = rc.radius_px,
                .border_w = rc.border_w_px,
                .fill = Color.fromSgtg(rc.fill_rgba, opacity),
                .border = Color.fromSgtg(rc.border_rgba, opacity),
                .clip = win,
            });
        }
        for (slot.tables[0..@min(@as(usize, meta.table_count), sgtg2.MAX_TABLES)]) |tbl| {
            const tx = win.x + tbl.x_px;
            const ty = win.y + tbl.y_px;
            if ((tbl.flags & sgtg2.TABLE_BORDERED) != 0) {
                self.addRect(.{
                    .rect = .{ .x = tx, .y = ty, .w = tbl.w_px, .h = tbl.h_px },
                    .radius = 6,
                    .border_w = 1,
                    .fill = .{ .r = 0.09, .g = 0.10, .b = 0.14, .a = 0.85 * opacity },
                    .border = .{ .r = 0.25, .g = 0.28, .b = 0.36, .a = 0.9 * opacity },
                    .clip = win,
                });
            }
            for (0..tbl.vis_rows) |r_i| {
                const ry = ty + tbl.header_h_px + @as(f32, @floatFromInt(r_i)) * tbl.row_h_px;
                if (ry >= ty + tbl.h_px) break;
                const logical_row: i64 = @intCast(tbl.scroll_row + r_i);
                if (logical_row == tbl.selected_row) {
                    self.addRect(.{ .rect = .{ .x = tx + 2, .y = ry, .w = @max(tbl.w_px - 4, 0), .h = tbl.row_h_px }, .radius = 4, .fill = .{ .r = 0.22, .g = 0.45, .b = 0.65, .a = 0.35 * opacity }, .clip = win });
                } else if ((tbl.flags & sgtg2.TABLE_ZEBRA) != 0 and (r_i & 1) == 1) {
                    self.addRect(.{ .rect = .{ .x = tx + 1, .y = ry, .w = @max(tbl.w_px - 2, 0), .h = tbl.row_h_px }, .fill = .{ .r = 1, .g = 1, .b = 1, .a = 0.03 * opacity }, .clip = win });
                }
            }
        }

        // Cell backgrounds (coalesced runs) and decorations.
        var runs: [512]sgtg2_core.BgRun = undefined;
        for (0..rows) |y| {
            const row_off = y * cols;
            if (row_off + cols > cell_limit) break;
            const ry0 = oy + @as(f32, @floatFromInt(y)) * ch;
            if (ry0 + ch < win.y) continue;
            if (ry0 > win.y + win.h) break;
            const row_cells = slot.cells[row_off .. row_off + cols];
            const nr = sgtg2_core.coalesceRowBg(row_cells, &runs);
            for (runs[0..nr]) |run| {
                const x0 = ox + @as(f32, @floatFromInt(run.x0)) * cw;
                self.addRect(.{ .rect = .{ .x = x0, .y = ry0, .w = @as(f32, @floatFromInt(run.x1 - run.x0)) * cw, .h = ch }, .fill = Color.fromSgtg(run.rgba, opacity), .clip = win });
            }
            for (row_cells, 0..) |cell, x| {
                const ul = (cell.attrs & sgtg2.ATTR_UNDERLINE_MASK) >> sgtg2.ATTR_UNDERLINE_SHIFT;
                const st = (cell.attrs & sgtg2.ATTR_STRIKETHROUGH) != 0;
                const ov = (cell.attrs & sgtg2.ATTR_OVERLINE) != 0;
                if (ul == 0 and !st and !ov) continue;
                const span_w: f32 = if ((cell.attrs & sgtg2.ATTR_WIDE) != 0) 2 * cw else cw;
                const rx0 = ox + @as(f32, @floatFromInt(x)) * cw;
                const fc = Color.fromSgtg(cell.fg_rgba, opacity);
                const th = @max(@as(f32, @floatFromInt(mt.ul_th)), 1);
                if (ul != 0) self.addRect(.{ .rect = .{ .x = rx0, .y = ry0 + @as(f32, @floatFromInt(mt.ul_pos)), .w = span_w, .h = th }, .fill = fc, .clip = win });
                if (st) self.addRect(.{ .rect = .{ .x = rx0, .y = ry0 + @as(f32, @floatFromInt(mt.st_pos)), .w = span_w, .h = @max(@as(f32, @floatFromInt(mt.st_th)), 1) }, .fill = fc, .clip = win });
                if (ov) self.addRect(.{ .rect = .{ .x = rx0, .y = ry0, .w = span_w, .h = th }, .fill = fc, .clip = win });
            }
        }

        if ((meta.flags & sgtg2.FLAG_CURSOR_VIS) != 0 and meta.cursor_w_px > 0 and meta.cursor_h_px > 0) {
            const cx0 = win.x + meta.cursor_x_px - scroll_x;
            const cy0 = win.y + meta.cursor_y_px - scroll_y;
            const cwid = meta.cursor_w_px;
            const chei = meta.cursor_h_px;
            const cc = Color.fromSgtg(meta.cursor_rgba, opacity);
            const th = @max(@as(f32, @floatFromInt(mt.ul_th)), 1);
            const focused = (meta.flags & sgtg2.FLAG_FOCUSED) != 0;
            if (focused and meta.cursor_style == sgtg2.CURSOR_BLOCK) {
                self.addRect(.{ .rect = .{ .x = cx0, .y = cy0, .w = cwid, .h = chei }, .fill = cc, .clip = win });
            } else if (meta.cursor_style == sgtg2.CURSOR_BAR) {
                self.addRect(.{ .rect = .{ .x = cx0, .y = cy0, .w = th, .h = chei }, .fill = cc, .clip = win });
            } else if (meta.cursor_style == sgtg2.CURSOR_UNDERLINE) {
                self.addRect(.{ .rect = .{ .x = cx0, .y = cy0 + chei - th, .w = cwid, .h = th }, .fill = cc, .clip = win });
            } else {
                self.addRect(.{ .rect = .{ .x = cx0, .y = cy0, .w = cwid, .h = chei }, .fill = .{}, .border_w = @max(th * 0.5, 1), .border = cc, .clip = win });
            }
        }

        self.addSgtg2Images(frame.surface_id, imgs, 1, win, scroll_x, scroll_y, opacity, images);

        if (atlas) |a| {
            const font_px: u16 = @max(mt.base_font_px, 6);
            const asc: f32 = @floatFromInt(mt.asc);
            for (0..rows) |y| {
                const row_off = y * cols;
                if (row_off + cols > cell_limit) break;
                const ry0 = oy + @as(f32, @floatFromInt(y)) * ch;
                if (ry0 + ch < win.y) continue;
                if (ry0 > win.y + win.h) break;
                const base_y = @round(ry0 + asc);
                for (slot.cells[row_off .. row_off + cols], 0..) |cell, x| {
                    if (cell.cp == 0 or cell.cp == ' ' or cell.cp == 0x10EEEE or cell.cp > 0x10FFFF) continue;
                    if ((cell.attrs & sgtg2.ATTR_SPACER) != 0) continue;
                    const style: u8 = @as(u8, if ((cell.attrs & sgtg2.ATTR_BOLD) != 0) 1 else 0) |
                        @as(u8, if ((cell.attrs & sgtg2.ATTR_ITALIC) != 0) 2 else 0);
                    const g = a.getGlyphStyled(@intCast(cell.cp), font_px, style) orelse continue;
                    self.addGlyphInfo(g, @round(ox + @as(f32, @floatFromInt(x)) * cw), base_y, Color.fromSgtg(cell.fg_rgba, opacity), win);
                }
            }
            for ([_]u8{ 0, 1, 2 }) |layer| {
                for (slot.spans[0..@min(@as(usize, meta.span_count), sgtg2.MAX_SPANS)]) |*sp| {
                    if (sp.layer != layer) continue;
                    const txt = sgtg2.spanText(slot, &meta, sp) orelse continue;
                    const scroll = (sp.layer == 0) and ((sp.flags & sgtg2.SPAN_APPLY_SCROLL) != 0);
                    const sx0 = win.x + sp.x_px - (if (scroll) scroll_x else 0);
                    const sy0 = win.y + sp.y_px - (if (scroll) scroll_y else 0);
                    const clip = if (sp.clip_w > 0 and sp.clip_h > 0) win.intersect(.{
                        .x = win.x + @as(f32, @floatFromInt(sp.clip_x)),
                        .y = win.y + @as(f32, @floatFromInt(sp.clip_y)),
                        .w = @floatFromInt(sp.clip_w),
                        .h = @floatFromInt(sp.clip_h),
                    }) else win;
                    const fc = Color.fromSgtg(sp.fg_rgba, opacity);
                    var it = a.layoutStyled(txt, @max(sp.font_px, 6), sp.face_id);
                    while (it.next()) |pl| self.addGlyphInfo(pl.g, @round(sx0 + pl.pen_x), @round(sy0), fc, clip);
                }
            }
        }

        self.addSgtg2Images(frame.surface_id, imgs, 2, win, scroll_x, scroll_y, opacity, images);
    }

    /// segel's own UI (tab bars, launcher, notifications, which-key, hints),
    /// a flexbox tree solved in logical px, drawn at `scale` over the windows:
    /// each card a rounded rect with its border (no drop shadow), on Liquid Glass when it asks for :blur and `glass` (the scene's
    /// look) is given, then each text run on one baseline, clipped to its box.
    /// `atlas` null leaves the text out.
    pub fn addUiTree(self: *DrawList, tree: *const ui.UiTree, scale: f32, atlas: ?*font.FontAtlas, glass: ?GlassParams) void {
        const out = self.output();
        for (tree.quads[0..tree.quads_len], 0..) |q, i| {
            if (q.opacity <= 0.001) continue;
            const r: Rect = .{ .x = q.x * scale, .y = q.y * scale, .w = q.w * scale, .h = q.h * scale };
            const key: u64 = if (q.anim_id != 0) card_key | (1 << 62) | @as(u64, q.anim_id) else card_key | @as(u64, if (i >= self.ui_shift) i - self.ui_shift else i);
            const pane = if (glass) |base| (if (q.blur) self.addGlassKeyed(r, q.radius * scale, q.opacity, scaledGlass(q.glass.apply(base), scale), out, key, false) else null) else null;
            self.addRect(.{
                .rect = r,
                .radius = q.radius * scale,
                .border_w = q.border_w * scale,
                .fill = .{ .r = q.fill.r, .g = q.fill.g, .b = q.fill.b, .a = q.fill.a * q.opacity },
                .border = .{ .r = q.border.r, .g = q.border.g, .b = q.border.b, .a = q.border.a * q.opacity },
                .clip = out,
            });
            self.addGlassRim(pane);
        }
        const a = atlas orelse return;
        for (tree.runs[0..tree.runs_len]) |run| {
            const text = ui.textSlice(tree, run.text_off, run.text_len);
            const px: u16 = @intFromFloat(@max(8.0, @round(run.font_size * scale)));
            const box: Rect = .{ .x = run.x * scale, .y = run.y * scale, .w = run.w * scale, .h = run.h * scale };
            const base_y = @round((run.y + run.h * 0.5 + run.font_size * 0.35) * scale);
            const color: Color = .{ .r = run.color.r, .g = run.color.g, .b = run.color.b, .a = run.color.a };
            var it = a.layout(text, px, run.bold);
            while (it.next()) |p| {
                if (p.pen_x > box.w) break;
                self.addGlyphInfo(p.g, @round(box.x + p.pen_x), base_y, color, box);
            }
        }
    }

    fn addGlyphInfo(self: *DrawList, g: font.GlyphInfo, pen_x: f32, base_y: f32, color: Color, clip: Rect) void {
        if (g.w <= 0 or g.h <= 0) return;
        self.addGlyph(.{
            .rect = .{
                .x = pen_x + @as(f32, @floatFromInt(g.bearing_x)),
                .y = base_y - @as(f32, @floatFromInt(g.bearing_y)),
                .w = @floatFromInt(g.w),
                .h = @floatFromInt(g.h),
            },
            .uv = .{ g.u0, g.v0, g.u1, g.v1 },
            .color = color,
            .color_glyph = g.color,
            .clip = clip,
        });
    }

    /// A co-pilot's marks over everything drawn so far. Each costs a bounded
    /// number of commands: at most arrow_dots_max dots a segment and a label.
    pub fn addAnnotations(self: *DrawList, list: []const annotations.Annotation, scale: f32, atlas: ?*font.FontAtlas) void {
        const all = self.cmds;
        self.cmds = all[0..@max(self.len, all.len -| annotation_reserve)];
        defer self.cmds = all;
        for (list) |*a| {
            const color = Color.fromArgb(a.argb);
            const x = a.p[0] * scale;
            const y = a.p[1] * scale;
            const pt = 3 * scale;
            var at: [2]f32 = .{ x, y };
            switch (a.kind) {
                .ring => {
                    const r = a.p[2] * scale;
                    self.addRect(.{ .rect = .{ .x = x - r, .y = y - r, .w = 2 * r, .h = 2 * r }, .radius = r, .border_w = @min(pt, r), .fill = .{}, .border = color, .clip = self.output() });
                    at = .{ x - r, y - r - annotation_label_h * scale };
                },
                .box => {
                    self.addRect(.{ .rect = .{ .x = x, .y = y, .w = a.p[2] * scale, .h = a.p[3] * scale }, .radius = 6 * scale, .border_w = pt, .fill = .{}, .border = color, .clip = self.output() });
                    at = .{ x, y - annotation_label_h * scale };
                },
                .arrow => {
                    const tip: [2]f32 = .{ a.p[2] * scale, a.p[3] * scale };
                    const len = std.math.hypot(tip[0] - x, tip[1] - y);
                    if (len > 0) {
                        const ux = (tip[0] - x) / len;
                        const uy = (tip[1] - y) / len;
                        const barb = @min(20 * scale, len);
                        const dot = 5 * scale;
                        self.addDots(at, tip, dot, dot, color);
                        for ([_]f32{ 1, -1 }) |side| {
                            // 30 degrees off the shaft: at 45 a diagonal arrow's
                            // head is level and plumb, and reads as a corner.
                            const bx = ux * 0.866 - side * uy * 0.5;
                            const by = uy * 0.866 + side * ux * 0.5;
                            self.addDots(.{ tip[0] - bx * barb, tip[1] - by * barb }, tip, dot / 2, dot, color);
                        }
                    }
                },
                .label => {},
            }
            if (a.label_len > 0) self.addAnnotationLabel(a.label(), at, scale, color, atlas);
        }
    }

    /// Dots of diameter `d` from `from` up to and including `to`, `gap` apart
    /// or as far as arrow_dots_max of them must be. The list has no slanted
    /// line, and a shader for one would serve only arrows.
    fn addDots(self: *DrawList, from: [2]f32, to: [2]f32, gap: f32, d: f32, color: Color) void {
        const len = std.math.hypot(to[0] - from[0], to[1] - from[1]);
        const n: usize = @intFromFloat(std.math.clamp(@floor(len / gap), 1, arrow_dots_max));
        for (0..n + 1) |i| {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            self.addRect(.{
                .rect = .{ .x = from[0] + (to[0] - from[0]) * t - d / 2, .y = from[1] + (to[1] - from[1]) * t - d / 2, .w = d, .h = d },
                .radius = d / 2,
                .fill = color,
                .clip = self.output(),
            });
        }
    }

    /// `text` in a dark pill with its top left at `at`, moved to stay on the output.
    fn addAnnotationLabel(self: *DrawList, text: []const u8, at: [2]f32, scale: f32, color: Color, atlas: ?*font.FontAtlas) void {
        const a = atlas orelse return;
        const out = self.output();
        const size = 13 * scale;
        const px: u16 = @intFromFloat(@max(8.0, @round(size)));
        const pad = 8 * scale;
        var w: f32 = 0;
        var measure = a.layout(text, px, true);
        while (measure.next()) |p| w = @max(w, p.pen_x + p.g.advance_x);
        const h = (annotation_label_h - 4) * scale;
        const box_w = @min(w + 2 * pad, out.w);
        const x = @round(std.math.clamp(at[0], 0, out.w - box_w));
        const y = @round(std.math.clamp(at[1], 0, @max(out.h - h, 0)));
        self.addRect(.{
            .rect = .{ .x = x, .y = y, .w = box_w, .h = h },
            .radius = h / 2,
            .border_w = scale,
            .fill = .{ .r = 0.08, .g = 0.09, .b = 0.11, .a = 0.94 },
            .border = color,
            .clip = out,
        });
        const clip: Rect = .{ .x = x, .y = y, .w = @max(box_w - pad, 0), .h = h };
        const base_y = @round(y + h * 0.5 + size * 0.35);
        var it = a.layout(text, px, true);
        while (it.next()) |p| {
            if (p.pen_x > box_w) break;
            self.addGlyphInfo(p.g, @round(x + pad + p.pen_x), base_y, .{ .r = 0.95, .g = 0.95, .b = 0.96, .a = 1 }, clip);
        }
    }

    /// A hash of what the first `n` commands draw. `commits` maps a surface
    /// index to its commit count: a client's pixels may be in GPU memory, so
    /// a new commit is what says they changed. Clips are left out, because
    /// limitTo cuts them to each frame's damage.
    pub fn contentHash(self: *const DrawList, n: usize, commits: anytype) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(std.mem.asBytes(&[_]u32{ self.width, self.height }));
        for (self.cmds[0..@min(n, self.len)]) |cmd| switch (cmd) {
            .rect => |c| {
                hashFloats(&h, 1, c.rect, .{ c.radius, c.border_w, c.fill.r, c.fill.g, c.fill.b, c.fill.a, c.border.r, c.border.g, c.border.b, c.border.a });
            },
            .texture => |c| {
                hashFloats(&h, 2, c.rect, .{ c.uv[0], c.uv[1], c.uv[2], c.uv[3], c.radius, c.opacity });
                const src: [2]u64 = switch (c.src) {
                    .surface => |i| .{ i, commits.of(i) },
                    .gl => |g| .{ g.name, 1 << 62 },
                    .wallpaper => .{ 0, 1 << 63 },
                    .cursor => .{ 1, 1 << 63 },
                    .cursor_atlas => .{ 2, 1 << 63 },
                };
                h.update(std.mem.asBytes(&src));
            },
            .glyph => |c| hashFloats(&h, 3, c.rect, .{ c.uv[0], c.uv[1], c.uv[2], c.uv[3], c.color.r, c.color.g, c.color.b, c.color.a }),
            .glass => |c| hashFloats(&h, 4, c.rect, .{ c.radius, c.opacity }),
        };
        return h.final();
    }

    fn hashFloats(h: *std.hash.Wyhash, tag: u32, r: Rect, rest: anytype) void {
        const more: [rest.len]f32 = rest;
        h.update(std.mem.asBytes(&tag));
        h.update(std.mem.asBytes(&[_]f32{ r.x, r.y, r.w, r.h }));
        h.update(std.mem.asBytes(&more));
    }

    fn addSgtg2Images(self: *DrawList, surface_id: u64, imgs: []const sgtg2.ImagePlacement, layer: u8, win: Rect, scroll_x: f32, scroll_y: f32, opacity: f32, images: ImageLookup) void {
        for (imgs) |im| {
            if (im.layer != layer) continue;
            const src = images.get(surface_id, im.image_id) orelse continue;
            const scroll = (im.flags & sgtg2.IMG_APPLY_SCROLL) != 0;
            self.addTexture(.{
                .src = src,
                .rect = .{
                    .x = win.x + im.dst_x - (if (scroll) scroll_x else 0),
                    .y = win.y + im.dst_y - (if (scroll) scroll_y else 0),
                    .w = im.dst_w,
                    .h = im.dst_h,
                },
                .uv = .{ im.src_u0, im.src_v0, im.src_u1, im.src_v1 },
                .radius = if ((im.flags & sgtg2.IMG_ROUNDED_CLIP) != 0) im.radius_px else 0,
                .opacity = im.opacity * opacity,
                .clip = win,
            });
        }
    }
};

// ---------------------------------------------------------------------------
// SoftRaster: the CPU executor
// ---------------------------------------------------------------------------

/// Pixels a texture command samples on the CPU: 32-bit little-endian words
/// of `format` (ARGB8888/XRGB8888 as 0xAARRGGBB, premultiplied as wl_shm's are).
pub const SoftImage = struct {
    pixels: []const u32,
    width: u32,
    height: u32,
    stride_px: u32,
    has_alpha: bool,
};

pub const SoftTextures = struct {
    ctx: ?*anyopaque = null,
    lookup: ?*const fn (ctx: ?*anyopaque, src: TexSource) ?SoftImage = null,

    fn get(self: SoftTextures, src: TexSource) ?SoftImage {
        const f = self.lookup orelse return null;
        return f(self.ctx, src);
    }
};

/// An ARGB8888 render target (0xAARRGGBB, premultiplied), as a DRM XRGB8888/ARGB8888 buffer holds it.
pub const SoftTarget = struct {
    pixels: []u32,
    width: u32,
    height: u32,
    stride_px: u32,

    pub fn at(self: *const SoftTarget, x: u32, y: u32) u32 {
        return self.pixels[@as(usize, y) * self.stride_px + x];
    }
};

pub const SoftStats = struct {
    cmds: usize = 0,
    skipped: usize = 0,
    /// The wallpaper's blur was (re)built this frame.
    bg_built: bool = false,
};

fn sdRoundBox(px: f32, py: f32, hx: f32, hy: f32, r: f32) f32 {
    return shaders.sd_round_box(.{ px, py }, .{ hx, hy }, r);
}

fn smoothstep(e0: f32, e1: f32, x: f32) f32 {
    const t = std.math.clamp((x - e0) / (e1 - e0), 0, 1);
    return t * t * (3 - 2 * t);
}

/// Premultiplied src-over of (r, g, b, a) in 0..1 onto one 0xAARRGGBB pixel.
fn blend(dst: *u32, r: f32, g: f32, b: f32, a: f32) void {
    if (a <= 0.001) return;
    const d = dst.*;
    const inv = 1 - a;
    const dr: f32 = @floatFromInt((d >> 16) & 0xFF);
    const dg: f32 = @floatFromInt((d >> 8) & 0xFF);
    const db: f32 = @floatFromInt(d & 0xFF);
    const da: f32 = @floatFromInt(d >> 24);
    const to8 = struct {
        fn f(v: f32) u32 {
            return @intFromFloat(std.math.clamp(@round(v), 0, 255));
        }
    }.f;
    dst.* = (to8(a * 255 + da * inv) << 24) | (to8(r * 255 + dr * inv) << 16) | (to8(g * 255 + dg * inv) << 8) | to8(b * 255 + db * inv);
}

// ---- SoftRaster Liquid Glass: render/glass.malm's shaders on the CPU ----

/// A premultiplied RGBA float image, as the GL blur chain's RGBA8 textures.
const FImg = struct {
    w: usize = 0,
    h: usize = 0,
    px: [][4]f32 = &.{},

    fn init(w: usize, h: usize) ?FImg {
        const px = std.heap.page_allocator.alloc([4]f32, w * h) catch return null;
        return .{ .w = w, .h = h, .px = px };
    }

    fn deinit(self: *FImg) void {
        if (self.px.len > 0) std.heap.page_allocator.free(self.px);
        self.* = .{};
    }

    fn at(self: *const FImg, x: isize, y: isize) [4]f32 {
        const cx: usize = @intCast(std.math.clamp(x, 0, @as(isize, @intCast(self.w)) - 1));
        const cy: usize = @intCast(std.math.clamp(y, 0, @as(isize, @intCast(self.h)) - 1));
        return self.px[cy * self.w + cx];
    }

    /// texture2D with GL_LINEAR and GL_CLAMP_TO_EDGE at (u, v).
    fn sample(self: *const FImg, u: f32, v: f32) [4]f32 {
        const fx = u * @as(f32, @floatFromInt(self.w)) - 0.5;
        const fy = v * @as(f32, @floatFromInt(self.h)) - 0.5;
        const x0 = @floor(fx);
        const y0 = @floor(fy);
        const tx = fx - x0;
        const ty = fy - y0;
        const ix: isize = @intFromFloat(std.math.clamp(x0, -2, @as(f32, @floatFromInt(self.w)) + 1));
        const iy: isize = @intFromFloat(std.math.clamp(y0, -2, @as(f32, @floatFromInt(self.h)) + 1));
        const a = self.at(ix, iy);
        const b = self.at(ix + 1, iy);
        const c = self.at(ix, iy + 1);
        const d = self.at(ix + 1, iy + 1);
        var o: [4]f32 = undefined;
        for (0..4) |k| o[k] = (a[k] * (1 - tx) + b[k] * tx) * (1 - ty) + (c[k] * (1 - tx) + d[k] * tx) * ty;
        return o;
    }

    /// What an RGBA8 render target keeps of each pixel.
    fn quantize(self: *FImg) void {
        for (self.px) |*p| {
            for (p) |*c| c.* = @round(std.math.clamp(c.*, 0, 1) * 255) / 255;
        }
    }
};

fn add4(a: [4]f32, b: [4]f32, k: f32) [4]f32 {
    return .{ a[0] + b[0] * k, a[1] + b[1] * k, a[2] + b[2] * k, a[3] + b[3] * k };
}

/// glass.malm's down_frag into `dst` (half-pixel offsets of the destination).
fn kawaseDown(src: *const FImg, dst: *FImg) void {
    const ox = 0.5 / @as(f32, @floatFromInt(dst.w));
    const oy = 0.5 / @as(f32, @floatFromInt(dst.h));
    for (0..dst.h) |y| for (0..dst.w) |x| {
        const u = (@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(dst.w));
        const v = (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(dst.h));
        var s = add4(.{ 0, 0, 0, 0 }, src.sample(u, v), 4);
        s = add4(s, src.sample(u - ox, v - oy), 1);
        s = add4(s, src.sample(u + ox, v + oy), 1);
        s = add4(s, src.sample(u + ox, v - oy), 1);
        s = add4(s, src.sample(u - ox, v + oy), 1);
        dst.px[y * dst.w + x] = .{ s[0] * 0.125, s[1] * 0.125, s[2] * 0.125, s[3] * 0.125 };
    };
    dst.quantize();
}

/// glass.malm's up_frag into `dst` (half-pixel offsets of the source).
fn kawaseUp(src: *const FImg, dst: *FImg) void {
    const ox = 0.5 / @as(f32, @floatFromInt(src.w));
    const oy = 0.5 / @as(f32, @floatFromInt(src.h));
    for (0..dst.h) |y| for (0..dst.w) |x| {
        const u = (@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(dst.w));
        const v = (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(dst.h));
        var s = add4(.{ 0, 0, 0, 0 }, src.sample(u - 2 * ox, v), 1);
        s = add4(s, src.sample(u - ox, v + oy), 2);
        s = add4(s, src.sample(u, v + 2 * oy), 1);
        s = add4(s, src.sample(u + ox, v + oy), 2);
        s = add4(s, src.sample(u + 2 * ox, v), 1);
        s = add4(s, src.sample(u + ox, v - oy), 2);
        s = add4(s, src.sample(u, v - 2 * oy), 1);
        s = add4(s, src.sample(u - ox, v - oy), 2);
        dst.px[y * dst.w + x] = .{ s[0] / 12, s[1] / 12, s[2] / 12, s[3] / 12 };
    };
    dst.quantize();
}

/// One glass pane's backdrop: the copied box (the sharp source) and its blur.
const SoftGlass = struct {
    box: [4]i32 = .{ 0, 0, 0, 0 },
    src: FImg = .{},
    blur: FImg = .{},

    fn deinit(self: *SoftGlass) void {
        self.src.deinit();
        self.blur.deinit();
    }

    /// Copy `box` of `t` and blur it through `levels` (1..3) Kawase steps.
    fn build(t: *const SoftTarget, box: [4]i32, levels: u8) ?SoftGlass {
        const bw: usize = @intCast(box[2]);
        const bh: usize = @intCast(box[3]);
        var g: SoftGlass = .{ .box = box, .src = FImg.init(bw, bh) orelse return null };
        for (0..bh) |y| for (0..bw) |x| {
            const p = t.at(@intCast(box[0] + @as(i32, @intCast(x))), @intCast(box[1] + @as(i32, @intCast(y))));
            g.src.px[y * bw + x] = .{
                @as(f32, @floatFromInt((p >> 16) & 0xFF)) / 255,
                @as(f32, @floatFromInt((p >> 8) & 0xFF)) / 255,
                @as(f32, @floatFromInt(p & 0xFF)) / 255,
                @as(f32, @floatFromInt(p >> 24)) / 255,
            };
        };
        const n: usize = std.math.clamp(levels, 1, 3);
        var lv: [3]FImg = @splat(.{});
        defer for (lv[1..]) |*l| l.deinit();
        for (0..n) |i| {
            const sz = blurLevelSize(box[2], box[3], i);
            lv[i] = FImg.init(@intCast(sz[0]), @intCast(sz[1])) orelse {
                for (lv[0..i]) |*l| l.deinit();
                g.deinit();
                return null;
            };
            kawaseDown(if (i == 0) &g.src else &lv[i - 1], &lv[i]);
        }
        var i = n - 1;
        while (i > 0) : (i -= 1) kawaseUp(&lv[i], &lv[i - 1]);
        g.blur = lv[0];
        lv[0] = .{};
        return g;
    }

    /// The blur of the wallpaper alone over the whole `w` x `h` output, as
    /// `list` places it (its `wallpaper` command over its clear colour).
    fn buildBackground(list: *const DrawList, textures: SoftTextures, w: u32, h: u32, levels: u8) ?SoftGlass {
        const px = std.heap.page_allocator.alloc(u32, @as(usize, w) * h) catch return null;
        defer std.heap.page_allocator.free(px);
        var one: [1]Cmd = undefined;
        var wl = DrawList.init(&one, w, h, list.clear);
        if (list.wallpaper) |wp| {
            var c = wp;
            c.clip = wl.output();
            wl.addTexture(c);
        }
        const t: SoftTarget = .{ .pixels = px, .width = w, .height = h, .stride_px = w };
        _ = rasterizeCached(&wl, &t, textures, null, null);
        return build(&t, .{ 0, 0, @intCast(w), @intCast(h) }, levels);
    }

    fn sampleAt(img: *const FImg, box: [4]i32, x: f32, y: f32) [4]f32 {
        return img.sample((x - @as(f32, @floatFromInt(box[0]))) / @as(f32, @floatFromInt(box[2])), (y - @as(f32, @floatFromInt(box[1]))) / @as(f32, @floatFromInt(box[3])));
    }
};

/// glass.malm's grade: more saturation, the tint, bright parts dimmed and
/// dark parts lifted so text on glass reads.
pub fn gradeGlass(col: [3]f32, tint: [4]f32) [3]f32 {
    const lum = col[0] * 0.2126 + col[1] * 0.7152 + col[2] * 0.0722;
    const dim = 1 - 0.25 * smoothstep(0.55, 0.95, lum);
    const lift = 0.06 * (1 - smoothstep(0.1, 0.45, lum));
    var o: [3]f32 = undefined;
    for (0..3) |k| {
        const c1 = lum + (col[k] - lum) * 1.35;
        const c2 = c1 + (tint[k] - c1) * tint[3];
        o[k] = c2 * dim + lift;
    }
    return o;
}

/// glass.malm's edge_frag at every pixel of `gc` (mode 0: backdrop, 1: rim).
fn shadeGlass(gc: GlassCmd, g: *const SoftGlass, t: *const SoftTarget) void {
    const b = pixelBounds(gc.rect.intersect(gc.clip), t) orelse return;
    const hx = gc.rect.w * 0.5;
    const hy = gc.rect.h * 0.5;
    const r = @min(gc.radius, @min(hx, hy));
    const bz = @max(gc.prm.bezel, 0.001);
    const sharp_k = gc.prm.sharp;
    const light = gc.prm.light;
    for (b[1]..b[3]) |y| for (b[0]..b[2]) |x| {
        const fx = @as(f32, @floatFromInt(x)) + 0.5;
        const fy = @as(f32, @floatFromInt(y)) + 0.5;
        const px = fx - gc.rect.x - hx;
        const py = fy - gc.rect.y - hy;
        const d = sdRoundBox(px, py, hx, hy, r);
        const aa = 1 - smoothstep(-0.5, 0.5, d);
        if (aa <= 0.001) continue;
        const e = 1 - std.math.clamp(-d / bz, 0, 1);
        const qx = @abs(px) - hx + r;
        const qy = @abs(py) - hy + r;
        const sx = std.math.sign(px);
        const sy = std.math.sign(py);
        var n: [2]f32 = undefined;
        if (qx > 0 and qy > 0) {
            const l = @sqrt(qx * qx + qy * qy);
            n = .{ qx / l * sx, qy / l * sy };
        } else n = if (qx > qy) .{ sx, 0 } else .{ 0, sy };
        const dst = &t.pixels[y * t.stride_px + x];
        if (gc.rim) {
            const lit = @max(-(n[0] * light[0] + n[1] * light[1]), 0);
            const back = @max(n[0] * light[0] + n[1] * light[1], 0);
            const lcx = -std.math.sign(light[0]) * hx;
            const lcy = -std.math.sign(light[1]) * hy;
            const fall = 8 * bz;
            const catchl = lit * lit * (0.2 + 0.8 * @exp(-std.math.hypot(px - lcx, py - lcy) / fall)) +
                0.3 * back * back * @exp(-std.math.hypot(px + lcx, py + lcy) / fall);
            const line = (1 - smoothstep(0, 1, -d)) + 0.3 * (1 - smoothstep(0, 3, -d));
            const e2 = e * e;
            const hl = gc.prm.highlight * catchl * (0.6 * line + 0.12 * e2 * e2);
            const bd = SoftGlass.sampleAt(&g.blur, g.box, fx, fy);
            const mx = @max(@max(bd[0], bd[1]), @max(bd[2], 0.001));
            const k = hl * aa * gc.opacity;
            addPx(dst, .{ (1 + (bd[0] / mx - 1) * 0.35) * k, (1 + (bd[1] / mx - 1) * 0.35) * k, (1 + (bd[2] / mx - 1) * 0.35) * k });
            continue;
        }
        const rf = @min(gc.prm.refraction, 0.45 * bz);
        const spx = fx - n[0] * e * e * rf;
        const spy = fy - n[1] * e * e * rf;
        const bs = SoftGlass.sampleAt(&g.blur, g.box, spx, spy);
        var col: [3]f32 = .{ bs[0], bs[1], bs[2] };
        if (sharp_k > 0) {
            const sc = SoftGlass.sampleAt(&g.src, g.box, spx, spy);
            const m = sharp_k * e * e * e;
            for (0..3) |k| col[k] += (sc[k] - col[k]) * m;
        }
        const gr = gradeGlass(col, gc.prm.tint);
        const k = aa * gc.opacity;
        blend(dst, std.math.clamp(gr[0], 0, 1) * k, std.math.clamp(gr[1], 0, 1) * k, std.math.clamp(gr[2], 0, 1) * k, k);
    };
}

/// SoftRaster's glass blurs kept across frames (render/glass.malm's Glass):
/// the wallpaper's, which tiled windows read, and up to GLASS_LIVE_MAX live
/// ones by key, which the adapter reuses while nothing under them changed.
/// Pure LRU slot selection & expiry delegate to Z3-verified `draw_list_math.malm`.
pub const SoftGlassCache = struct {
    bg: ?SoftGlass = null,
    bg_levels: u8 = 0,
    bg_size: [2]u32 = .{ 0, 0 },
    meta: math.GlassLiveTable = .{},
    imgs: [GLASS_LIVE_MAX]?SoftGlass = @splat(null),

    pub fn deinit(self: *SoftGlassCache) void {
        self.invalidateAll();
    }

    /// The wallpaper or the output changed: build its blur again.
    pub fn invalidateBackground(self: *SoftGlassCache) void {
        if (self.bg) |*g| g.deinit();
        self.bg = null;
    }

    pub fn invalidateAll(self: *SoftGlassCache) void {
        self.invalidateBackground();
        for (&self.imgs, 0..) |*img, i| {
            if (img.*) |*g| g.deinit();
            img.* = null;
            math.glass_clear_slot(&self.meta, i);
        }
    }

    /// A live blur for `key` over exactly `box` is kept.
    pub fn has(self: *const SoftGlassCache, key: u64, box: [4]i32) bool {
        const idx = math.glass_find_key(&self.meta, key) orelse return false;
        if (self.imgs[idx]) |g| return std.mem.eql(i32, &g.box, &box);
        return false;
    }

    fn beginFrame(self: *SoftGlassCache) void {
        math.glass_advance_frame(&self.meta);
        for (&self.imgs, 0..) |*img, i| {
            const m = self.meta.slots[i];
            if (m.active and math.glass_slot_expired(self.meta.frame, m.used)) {
                if (img.*) |*g| g.deinit();
                img.* = null;
                math.glass_clear_slot(&self.meta, i);
            }
        }
    }

    /// The slot index `key` keeps its blur in: its own, a free one, or the one
    /// unused longest (never one used this frame).
    fn pickSlot(self: *const SoftGlassCache, key: u64) ?usize {
        return math.glass_pick_slot(&self.meta, key);
    }
};

/// Additive blending (glBlendFunc(GL_ONE, GL_ONE)) of RGB onto one pixel.
fn addPx(dst: *u32, rgb: [3]f32) void {
    const d = dst.*;
    var o: u32 = d & 0xFF000000;
    inline for (.{ 16, 8, 0 }, 0..) |sh, k| {
        const c: f32 = @floatFromInt((d >> sh) & 0xFF);
        const v: u32 = @intFromFloat(std.math.clamp(@round(c + std.math.clamp(rgb[k], 0, 1) * 255), 0, 255));
        o |= v << sh;
    }
    dst.* = o;
}

/// The wallpaper's blur for `list`: the cache's, built when missing or
/// stale, else one for this frame alone in `local`.
fn backgroundBlur(list: *const DrawList, textures: SoftTextures, target: *const SoftTarget, cache: ?*SoftGlassCache, local: *?SoftGlass, levels: u8, stats: *SoftStats) ?*const SoftGlass {
    if (cache) |c| {
        if (c.bg == null or c.bg_levels != levels or c.bg_size[0] != target.width or c.bg_size[1] != target.height) {
            c.invalidateBackground();
            c.bg = SoftGlass.buildBackground(list, textures, target.width, target.height, levels);
            c.bg_levels = levels;
            c.bg_size = .{ target.width, target.height };
            stats.bg_built = c.bg != null;
        }
        return if (c.bg) |*g| g else null;
    }
    if (local.* == null) local.* = SoftGlass.buildBackground(list, textures, target.width, target.height, levels);
    return if (local.*) |*g| g else null;
}

/// Integer pixel bounds [x0, x1) x [y0, y1) of `r` within the target.
fn pixelBounds(r: Rect, t: *const SoftTarget) ?[4]u32 {
    const full: Rect = .{ .w = @floatFromInt(t.width), .h = @floatFromInt(t.height) };
    const c = r.intersect(full);
    if (c.isEmpty()) return null;
    const x0: u32 = @intFromFloat(@floor(c.x));
    const y0: u32 = @intFromFloat(@floor(c.y));
    const x1: u32 = @min(@as(u32, @intFromFloat(@ceil(c.x + c.w))), t.width);
    const y1: u32 = @min(@as(u32, @intFromFloat(@ceil(c.y + c.h))), t.height);
    if (x1 <= x0 or y1 <= y0) return null;
    return .{ x0, y0, x1, y1 };
}

/// Draw `list` into `target` on the CPU: the same SDF coverage as the
/// GLES shaders (render/shaders.malm), nearest-texel sampling.
pub fn rasterize(list: *const DrawList, target: *const SoftTarget, textures: SoftTextures, atlas: ?*const font.FontAtlas) SoftStats {
    return rasterizeCached(list, target, textures, atlas, null);
}

/// rasterize, keeping glass blurs in `cache` across frames: a command with
/// `bg` reads the wallpaper's blur, one with a `key` and not `rebuild`
/// reuses its live blur. Without a cache every blur is built (the reference
/// a damage check compares with). A `list.damage` repaints only that region.
pub fn rasterizeCached(list: *const DrawList, target: *const SoftTarget, textures: SoftTextures, atlas: ?*const font.FontAtlas, cache: ?*SoftGlassCache) SoftStats {
    var stats: SoftStats = .{};
    const cl = list.clear;
    const clear_px: u32 = blk: {
        var p: u32 = 0;
        blend(&p, cl.r * cl.a, cl.g * cl.a, cl.b * cl.a, cl.a);
        break :blk p;
    };
    if (list.damage) |d| {
        if (pixelBounds(d, target)) |b| {
            for (b[1]..b[3]) |y| @memset(target.pixels[y * target.stride_px ..][b[0]..b[2]], clear_px);
        }
    } else for (0..target.height) |y| @memset(target.pixels[y * target.stride_px ..][0..target.width], clear_px);
    // The blur each slot's backdrop made (its rim reads it too), and those
    // built for this frame alone.
    var panes: [GLASS_SLOTS]?*const SoftGlass = @splat(null);
    var owned: [GLASS_SLOTS]?SoftGlass = @splat(null);
    defer for (&owned) |*p| if (p.*) |*g| g.deinit();
    var local_bg: ?SoftGlass = null;
    defer if (local_bg) |*g| g.deinit();
    if (cache) |c| c.beginFrame();

    for (list.items()) |cmd| {
        switch (cmd) {
            .rect => |rc| {
                const b = pixelBounds(rc.rect.intersect(rc.clip), target) orelse continue;
                const hx = rc.rect.w * 0.5;
                const hy = rc.rect.h * 0.5;
                const rad = @min(rc.radius, @min(hx, hy));
                for (b[1]..b[3]) |y| for (b[0]..b[2]) |x| {
                    const lx = @as(f32, @floatFromInt(x)) + 0.5 - (rc.rect.x + hx);
                    const ly = @as(f32, @floatFromInt(y)) + 0.5 - (rc.rect.y + hy);
                    const d = sdRoundBox(lx, ly, hx, hy, rad);
                    const cov = 1 - smoothstep(-0.5, 0.5, d);
                    if (cov <= 0.001) continue;
                    var col = rc.fill;
                    if (rc.border_w > 0) {
                        const inner = 1 - smoothstep(-0.5, 0.5, d + rc.border_w);
                        col = .{
                            .r = rc.border.r + (col.r - rc.border.r) * inner,
                            .g = rc.border.g + (col.g - rc.border.g) * inner,
                            .b = rc.border.b + (col.b - rc.border.b) * inner,
                            .a = rc.border.a + (col.a - rc.border.a) * inner,
                        };
                    }
                    const a = col.a * cov;
                    blend(&target.pixels[y * target.stride_px + x], col.r * a, col.g * a, col.b * a, a);
                };
                stats.cmds += 1;
            },
            .texture => |tc| {
                const img = textures.get(tc.src) orelse {
                    stats.skipped += 1;
                    continue;
                };
                const b = pixelBounds(tc.rect.intersect(tc.clip), target) orelse continue;
                const hx = tc.rect.w * 0.5;
                const hy = tc.rect.h * 0.5;
                const rad = @min(tc.radius, @min(hx, hy));
                const iw: f32 = @floatFromInt(img.width);
                const ih: f32 = @floatFromInt(img.height);
                for (b[1]..b[3]) |y| for (b[0]..b[2]) |x| {
                    const fx = @as(f32, @floatFromInt(x)) + 0.5 - tc.rect.x;
                    const fy = @as(f32, @floatFromInt(y)) + 0.5 - tc.rect.y;
                    const cov = if (rad > 0) 1 - smoothstep(-0.5, 0.5, sdRoundBox(fx - hx, fy - hy, hx, hy, rad)) else 1;
                    if (cov <= 0.001) continue;
                    const u = tc.uv[0] + (tc.uv[2] - tc.uv[0]) * (fx / tc.rect.w);
                    const v = tc.uv[1] + (tc.uv[3] - tc.uv[1]) * (fy / tc.rect.h);
                    const tx: u32 = @intFromFloat(std.math.clamp(@floor(u * iw), 0, iw - 1));
                    const ty: u32 = @intFromFloat(std.math.clamp(@floor(v * ih), 0, ih - 1));
                    const s = img.pixels[@as(usize, ty) * img.stride_px + tx];
                    const sa: f32 = if (img.has_alpha and tc.has_alpha) @as(f32, @floatFromInt(s >> 24)) / 255.0 else 1.0;
                    const k = cov * tc.opacity;
                    blend(
                        &target.pixels[y * target.stride_px + x],
                        @as(f32, @floatFromInt((s >> 16) & 0xFF)) / 255.0 * k,
                        @as(f32, @floatFromInt((s >> 8) & 0xFF)) / 255.0 * k,
                        @as(f32, @floatFromInt(s & 0xFF)) / 255.0 * k,
                        sa * k,
                    );
                };
                stats.cmds += 1;
            },
            .glyph => |gc| {
                const a = atlas orelse {
                    stats.skipped += 1;
                    continue;
                };
                const shelf = if (gc.color_glyph) &a.rgba else &a.alpha;
                const px = shelf.pixels orelse {
                    stats.skipped += 1;
                    continue;
                };
                const b = pixelBounds(gc.rect.intersect(gc.clip), target) orelse continue;
                const aw: f32 = @floatFromInt(shelf.width);
                const ah: f32 = @floatFromInt(shelf.height);
                for (b[1]..b[3]) |y| for (b[0]..b[2]) |x| {
                    const fx = (@as(f32, @floatFromInt(x)) + 0.5 - gc.rect.x) / gc.rect.w;
                    const fy = (@as(f32, @floatFromInt(y)) + 0.5 - gc.rect.y) / gc.rect.h;
                    const tx: usize = @intFromFloat(std.math.clamp(@floor((gc.uv[0] + (gc.uv[2] - gc.uv[0]) * fx) * aw), 0, aw - 1));
                    const ty: usize = @intFromFloat(std.math.clamp(@floor((gc.uv[1] + (gc.uv[3] - gc.uv[1]) * fy) * ah), 0, ah - 1));
                    const dst = &target.pixels[y * target.stride_px + x];
                    if (gc.color_glyph) {
                        const o = (ty * shelf.width + tx) * 4;
                        const k = gc.color.a;
                        blend(dst, @as(f32, @floatFromInt(px[o])) / 255.0 * k, @as(f32, @floatFromInt(px[o + 1])) / 255.0 * k, @as(f32, @floatFromInt(px[o + 2])) / 255.0 * k, @as(f32, @floatFromInt(px[o + 3])) / 255.0 * k);
                    } else {
                        const cov = @as(f32, @floatFromInt(px[ty * shelf.width + tx])) / 255.0 * gc.color.a;
                        blend(dst, gc.color.r * cov, gc.color.g * cov, gc.color.b * cov, cov);
                    }
                };
                stats.cmds += 1;
            },
            .glass => |gc| {
                const si = math.glass_slot_index(gc.slot);
                if (!gc.rim) {
                    panes[si] = null;
                    if (owned[si]) |*old| old.deinit();
                    owned[si] = null;
                    if (gc.bg) {
                        panes[si] = backgroundBlur(list, textures, target, cache, &local_bg, gc.prm.levels, &stats);
                    } else if (gc.blurBox(target.width, target.height)) |box| {
                        const kept_idx = if (gc.key != 0) if (cache) |c| c.pickSlot(gc.key) else null else null;
                        if (kept_idx) |ki| {
                            const c = cache.?;
                            const m = c.meta.slots[ki];
                            const reuse = !gc.rebuild and m.active and m.key == gc.key and c.imgs[ki] != null and std.mem.eql(i32, &c.imgs[ki].?.box, &box);
                            if (!reuse) {
                                if (c.imgs[ki]) |*old| old.deinit();
                                c.imgs[ki] = SoftGlass.build(target, box, gc.prm.levels);
                            }
                            math.glass_mark_used(&c.meta, ki, gc.key, c.imgs[ki] != null);
                            if (c.imgs[ki]) |*g| panes[si] = g;
                        } else {
                            owned[si] = SoftGlass.build(target, box, gc.prm.levels);
                            if (owned[si]) |*g| panes[si] = g;
                        }
                    }
                }
                const g = panes[si] orelse {
                    stats.skipped += 1;
                    continue;
                };
                shadeGlass(gc, g, target);
                stats.cmds += 1;
            },
        }
    }
    return stats;
}
