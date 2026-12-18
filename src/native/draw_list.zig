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

/// Straight (non-premultiplied) RGBA in 0..1.
pub const Color = struct {
    r: f32 = 0,
    g: f32 = 0,
    b: f32 = 0,
    a: f32 = 0,

    /// An SGTG v2 colour (r in the low byte, as sgtg2_core.unpackRgba) times `opacity`.
    pub fn fromSgtg(rgba: u32, opacity: f32) Color {
        const c = sgtg2_core.unpackRgba(rgba);
        return .{ .r = c[0], .g = c[1], .b = c[2], .a = c[3] * opacity };
    }

    /// 0xAARRGGBB, opaque.
    pub fn fromArgb(argb: u32) Color {
        return .{
            .r = @as(f32, @floatFromInt((argb >> 16) & 0xFF)) / 255.0,
            .g = @as(f32, @floatFromInt((argb >> 8) & 0xFF)) / 255.0,
            .b = @as(f32, @floatFromInt(argb & 0xFF)) / 255.0,
            .a = @as(f32, @floatFromInt((argb >> 24) & 0xFF)) / 255.0,
        };
    }
};

pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    pub fn isEmpty(r: Rect) bool {
        return !(r.w > 0 and r.h > 0);
    }

    pub fn intersect(a: Rect, b: Rect) Rect {
        const x0 = @max(a.x, b.x);
        const y0 = @max(a.y, b.y);
        const x1 = @min(a.x + a.w, b.x + b.w);
        const y1 = @min(a.y + a.h, b.y + b.h);
        return .{ .x = x0, .y = y0, .w = @max(x1 - x0, 0), .h = @max(y1 - y0, 0) };
    }
};

/// Where a textured quad's pixels come from.
pub const TexSource = union(enum) {
    /// A wl_server surface slot: the executor's texture cache holds what the
    /// surface's last committed buffer showed (SHM copied on commit, dma-buf imported).
    surface: u16,
    /// A GL texture name that already exists (an SGTG v2 GPU image).
    gl: struct { name: u32, external: bool = false },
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

pub const Cmd = union(enum) {
    rect: RectCmd,
    texture: TexCmd,
    glyph: GlyphCmd,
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

    pub fn init(buf: []Cmd, width: u32, height: u32, clear: Color) DrawList {
        return .{ .width = width, .height = height, .clear = clear, .cmds = buf };
    }

    pub fn reset(self: *DrawList, width: u32, height: u32, clear: Color) void {
        self.width = width;
        self.height = height;
        self.clear = clear;
        self.len = 0;
        self.dropped = 0;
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

    /// A mapped Wayland surface's last committed buffer, scaled into `win`.
    pub fn addSurface(self: *DrawList, surface_idx: u16, win: Rect, has_alpha: bool, radius: f32) void {
        self.addTexture(.{ .src = .{ .surface = surface_idx }, .rect = win, .has_alpha = has_alpha, .radius = radius, .clip = win });
    }

    /// One SGTG v2 frame inside `win` (physical px), in gpu.zig's drawSgtg2
    /// order: background, below-bg images, layer-0 rects and tables, cell
    /// backgrounds and decorations, cursor, below-text images, cell glyphs,
    /// text spans, above-text images. `atlas` null leaves the text out.
    pub fn addSgtg2(self: *DrawList, frame: Sgtg2Frame, win: Rect, opacity: f32, atlas: ?*font.FontAtlas, images: ImageLookup) void {
        const hdr = frame.hdr;
        const meta = frame.meta;
        const slot = frame.slot;
        self.addRect(.{ .rect = win, .fill = Color.fromSgtg(meta.bg_rgba, opacity), .clip = win });

        const scroll_x = meta.scroll_x_px;
        const scroll_y = meta.scroll_y_px;
        const ox = win.x + @as(f32, @floatFromInt(meta.pad_x)) - scroll_x;
        const oy = win.y + @as(f32, @floatFromInt(meta.pad_y)) - scroll_y;
        const cw: f32 = @floatFromInt(@max(hdr.cell_w, 1));
        const ch: f32 = @floatFromInt(@max(hdr.cell_h, 1));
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
                const th = @max(@as(f32, @floatFromInt(hdr.ul_th)), 1);
                if (ul != 0) self.addRect(.{ .rect = .{ .x = rx0, .y = ry0 + @as(f32, @floatFromInt(hdr.ul_pos)), .w = span_w, .h = th }, .fill = fc, .clip = win });
                if (st) self.addRect(.{ .rect = .{ .x = rx0, .y = ry0 + @as(f32, @floatFromInt(hdr.st_pos)), .w = span_w, .h = @max(@as(f32, @floatFromInt(hdr.st_th)), 1) }, .fill = fc, .clip = win });
                if (ov) self.addRect(.{ .rect = .{ .x = rx0, .y = ry0, .w = span_w, .h = th }, .fill = fc, .clip = win });
            }
        }

        if ((meta.flags & sgtg2.FLAG_CURSOR_VIS) != 0 and meta.cursor_w_px > 0 and meta.cursor_h_px > 0) {
            const cx0 = win.x + meta.cursor_x_px - scroll_x;
            const cy0 = win.y + meta.cursor_y_px - scroll_y;
            const cwid = meta.cursor_w_px;
            const chei = meta.cursor_h_px;
            const cc = Color.fromSgtg(meta.cursor_rgba, opacity);
            const th = @max(@as(f32, @floatFromInt(hdr.ul_th)), 1);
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
            const font_px: u16 = @max(hdr.base_font_px, 6);
            const asc: f32 = @floatFromInt(hdr.asc);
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
    /// each card a rounded rect with its border (its drop shadow and :blur
    /// glass are the GLES renderer's in gpu.zig, not here), then each text run
    /// on one baseline, clipped to its box. `atlas` null leaves the text out.
    pub fn addUiTree(self: *DrawList, tree: *const ui.UiTree, scale: f32, atlas: ?*font.FontAtlas) void {
        const out = self.output();
        for (tree.quads[0..tree.quads_len]) |q| {
            if (q.opacity <= 0.001) continue;
            const r: Rect = .{ .x = q.x * scale, .y = q.y * scale, .w = q.w * scale, .h = q.h * scale };
            self.addRect(.{
                .rect = r,
                .radius = q.radius * scale,
                .border_w = q.border_w * scale,
                .fill = .{ .r = q.fill.r, .g = q.fill.g, .b = q.fill.b, .a = q.fill.a * q.opacity },
                .border = .{ .r = q.border.r, .g = q.border.g, .b = q.border.b, .a = q.border.a * q.opacity },
                .clip = out,
            });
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
};

fn sdRoundBox(px: f32, py: f32, hx: f32, hy: f32, r: f32) f32 {
    const qx = @abs(px) - hx + r;
    const qy = @abs(py) - hy + r;
    const outside = @sqrt(@max(qx, 0) * @max(qx, 0) + @max(qy, 0) * @max(qy, 0));
    const inside = @min(@max(qx, qy), 0);
    return inside + outside - r;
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
    var stats: SoftStats = .{};
    const cl = list.clear;
    const clear_px: u32 = blk: {
        var p: u32 = 0;
        blend(&p, cl.r * cl.a, cl.g * cl.a, cl.b * cl.a, cl.a);
        break :blk p;
    };
    for (0..target.height) |y| @memset(target.pixels[y * target.stride_px ..][0..target.width], clear_px);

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
        }
    }
    return stats;
}
