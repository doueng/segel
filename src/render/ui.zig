//! Declarative Flexbox-lite UI layout engine (replaces Dusk/GPUI).
//! Pure Zig, fixed capacities from limits.zig, zero heap allocation per frame.
//!
//! Converts declarative UI trees (wallpaper, notification toasts, OSD pills,
//! Command Palette launcher, Which-Key leader panel, Window/Token Hints,
//! Region Select, and Rex Tab Group bars) into flat GPU quad/glyph batches
//! and clickable hit-test regions.
const std = @import("std");
const limits = @import("../limits.zig");
/// A card's own glass parameters (its :blur map), as a window rule's :glass.
const GlassOverride = @import("scene.zig").GlassOverride;

pub const Color = struct {
    r: f32 = 0,
    g: f32 = 0,
    b: f32 = 0,
    a: f32 = 0,

    pub fn fromRgbaU32(rgba: u32) Color {
        return .{
            .r = @as(f32, @floatFromInt((rgba >> 24) & 0xff)) / 255.0,
            .g = @as(f32, @floatFromInt((rgba >> 16) & 0xff)) / 255.0,
            .b = @as(f32, @floatFromInt((rgba >> 8) & 0xff)) / 255.0,
            .a = @as(f32, @floatFromInt(rgba & 0xff)) / 255.0,
        };
    }

    pub fn parseHex(s: []const u8, alpha_mul: f32) Color {
        const hex = if (s.len > 0 and s[0] == '#') s[1..] else s;
        if (hex.len == 6) {
            const v = std.fmt.parseInt(u32, hex, 16) catch return .{};
            return .{
                .r = @as(f32, @floatFromInt((v >> 16) & 0xff)) / 255.0,
                .g = @as(f32, @floatFromInt((v >> 8) & 0xff)) / 255.0,
                .b = @as(f32, @floatFromInt(v & 0xff)) / 255.0,
                .a = std.math.clamp(alpha_mul, 0.0, 1.0),
            };
        }
        if (hex.len == 8) {
            const v = std.fmt.parseInt(u32, hex, 16) catch return .{};
            return .{
                .r = @as(f32, @floatFromInt((v >> 24) & 0xff)) / 255.0,
                .g = @as(f32, @floatFromInt((v >> 16) & 0xff)) / 255.0,
                .b = @as(f32, @floatFromInt((v >> 8) & 0xff)) / 255.0,
                .a = (@as(f32, @floatFromInt(v & 0xff)) / 255.0) * std.math.clamp(alpha_mul, 0.0, 1.0),
            };
        }
        return .{};
    }
};

pub const NodeKind = enum(u8) {
    column,
    row,
    box,
    text,
    progress,
    input,
};

pub const Align = enum(u8) {
    start,
    center,
    end,
};

pub const SizeSpec = enum(u8) {
    auto,
    fixed,
    full,
};

pub const Node = struct {
    kind: NodeKind = .box,
    parent: i16 = -1,
    first_child: i16 = -1,
    next_sibling: i16 = -1,

    absolute: bool = false,
    left: f32 = 0,
    top: f32 = 0,

    w_spec: SizeSpec = .auto,
    h_spec: SizeSpec = .auto,
    w_val: f32 = 0,
    h_val: f32 = 0,
    grow: bool = false,

    pad_top: f32 = 0,
    pad_right: f32 = 0,
    pad_bottom: f32 = 0,
    pad_left: f32 = 0,
    gap: f32 = 0,

    align_items: Align = .start,
    justify: Align = .start,

    bg: Color = .{},
    border_w: f32 = 0,
    border_col: Color = .{},
    radius: f32 = 0,
    shadow_sigma: f32 = 0,
    blur: bool = false,
    glass: GlassOverride = .{},

    // Text / Input / Progress fields
    text_off: u32 = 0,
    text_len: u16 = 0,
    font_size: f32 = 13.0,
    text_col: Color = .{ .r = 0.80, .g = 0.84, .b = 0.96, .a = 1.0 },
    text_align: Align = .start,
    bold: bool = false,
    progress_val: f32 = 0.0,
    progress_fill: Color = .{},
    progress_track: Color = .{},
    caret_col: Color = .{},

    // Click callback ID (0 = non-interactive)
    click_id: u32 = 0,
    // A pill that springs when it moves (ui_motion.zig); 0 = none.
    anim_id: u32 = 0,

    // Computed logical layout rect
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,
};

pub const Quad = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    radius: f32,
    border_w: f32,
    fill: Color,
    border: Color,
    shadow_sigma: f32,
    blur: bool,
    glass: GlassOverride = .{},
};

pub const TextRun = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    text_off: u32,
    text_len: u16,
    font_size: f32,
    color: Color,
    align_h: Align,
    bold: bool,
};

/// The quads [q0, q1) and text runs [r0, r1) one :anim-id node emitted,
/// and its solved rect.
pub const Group = struct {
    id: u32,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    q0: usize,
    q1: usize,
    r0: usize,
    r1: usize,
};

pub const HitBox = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    click_id: u32,
};

/// How a run's glyphs fit in MAX_W: ENDS holds where each laid-out glyph
/// ends (its pen plus advance), MORE whether glyphs follow them. All of
/// them when they fit; else the first N that leave room for an ellipsis
/// ELL wide after them, and the ellipsis, when that fits at all.
pub fn fitRun(ends: []const f32, more: bool, max_w: f32, ell: f32) struct { n: usize, ellipsis: bool } {
    // Half a pixel of slack for the rounding between measure and draw.
    if (!more and (ends.len == 0 or ends[ends.len - 1] <= max_w + 0.5)) return .{ .n = ends.len, .ellipsis = false };
    if (ell > max_w) return .{ .n = 0, .ellipsis = false };
    var k = ends.len;
    while (k > 0 and ends[k - 1] + ell > max_w) k -= 1;
    return .{ .n = k, .ellipsis = true };
}

pub const text_arena_max: usize = 64 * 1024;

/// Measures a run of text with the real font, so text centres and rows space
/// as drawn (Alegreya, UTF-8). Without one, layout estimates 0.6 em a byte.
pub const Measure = struct {
    ctx: *anyopaque,
    width: *const fn (ctx: *anyopaque, text: []const u8, font_size: f32, bold: bool) f32,
};

pub const UiTree = struct {
    nodes: [limits.ui_nodes_max]Node = undefined,
    nodes_len: usize = 0,
    measure: ?Measure = null,

    text_arena: [text_arena_max]u8 = undefined,
    text_len: usize = 0,

    quads: [limits.ui_quads_max]Quad = undefined,
    quads_len: usize = 0,

    runs: [limits.ui_nodes_max]TextRun = undefined,
    runs_len: usize = 0,

    hits: [limits.ui_nodes_max]HitBox = undefined,
    hits_len: usize = 0,

    groups: [32]Group = undefined,
    groups_len: usize = 0,

    pub fn reset(self: *UiTree) void {
        self.nodes_len = 0;
        self.text_len = 0;
        self.quads_len = 0;
        self.runs_len = 0;
        self.hits_len = 0;
        self.groups_len = 0;
    }

    pub fn internText(self: *UiTree, s: []const u8) struct { off: u32, len: u16 } {
        const avail = text_arena_max - self.text_len;
        const n: usize = @min(s.len, @min(avail, std.math.maxInt(u16)));
        const off: u32 = @intCast(self.text_len);
        @memcpy(self.text_arena[self.text_len .. self.text_len + n], s[0..n]);
        self.text_len += n;
        return .{ .off = off, .len = @intCast(n) };
    }

    pub fn textSlice(self: *const UiTree, off: u32, len: u16) []const u8 {
        const start: usize = off;
        const end: usize = @min(start + len, self.text_len);
        return self.text_arena[start..end];
    }

    pub fn addNode(self: *UiTree, parent: i16, node_in: Node) !i16 {
        if (self.nodes_len >= limits.ui_nodes_max) return error.UiNodesFull;
        const idx: i16 = @intCast(self.nodes_len);
        var n = node_in;
        n.parent = parent;
        n.first_child = -1;
        n.next_sibling = -1;
        self.nodes[self.nodes_len] = n;
        self.nodes_len += 1;

        if (parent >= 0) {
            const p = &self.nodes[@intCast(parent)];
            if (p.first_child < 0) {
                p.first_child = idx;
            } else {
                var cur = p.first_child;
                var guard: usize = 0;
                while (self.nodes[@intCast(cur)].next_sibling >= 0 and guard < limits.ui_nodes_max) : (guard += 1) {
                    cur = self.nodes[@intCast(cur)].next_sibling;
                }
                self.nodes[@intCast(cur)].next_sibling = idx;
            }
        }
        return idx;
    }

    fn approxTextWidth(text_len: u16, font_size: f32) f32 {
        return @as(f32, @floatFromInt(text_len)) * font_size * 0.60;
    }

    fn measureNode(self: *UiTree, idx: i16, avail_w: f32, avail_h: f32, depth: usize) void {
        if (idx < 0 or depth > 32) return;
        const n = &self.nodes[@intCast(idx)];
        const pad_x = n.pad_left + n.pad_right;
        const pad_y = n.pad_top + n.pad_bottom;

        const inner_avail_w = switch (n.w_spec) {
            .fixed => @max(0.0, n.w_val - pad_x),
            .full => @max(0.0, avail_w - pad_x),
            .auto => @max(0.0, avail_w - pad_x),
        };
        const inner_avail_h = switch (n.h_spec) {
            .fixed => @max(0.0, n.h_val - pad_y),
            .full => @max(0.0, avail_h - pad_y),
            .auto => @max(0.0, avail_h - pad_y),
        };

        var child_w_sum: f32 = 0;
        var child_h_sum: f32 = 0;
        var child_w_max: f32 = 0;
        var child_h_max: f32 = 0;
        var flow_count: usize = 0;

        var ch = n.first_child;
        var guard: usize = 0;
        while (ch >= 0 and guard < limits.ui_nodes_max) : (guard += 1) {
            const cn = &self.nodes[@intCast(ch)];
            self.measureNode(ch, inner_avail_w, inner_avail_h, depth + 1);
            if (!cn.absolute) {
                child_w_sum += cn.w;
                child_h_sum += cn.h;
                child_w_max = @max(child_w_max, cn.w);
                child_h_max = @max(child_h_max, cn.h);
                flow_count += 1;
            }
            ch = cn.next_sibling;
        }

        const gaps: f32 = if (flow_count > 1) n.gap * @as(f32, @floatFromInt(flow_count - 1)) else 0;
        const content_w: f32 = switch (n.kind) {
            .row => child_w_sum + gaps,
            .column, .box => child_w_max,
            .text, .input => if (self.measure) |m| m.width(m.ctx, self.textSlice(n.text_off, n.text_len), n.font_size, n.bold) else approxTextWidth(n.text_len, n.font_size),
            .progress => 100.0,
        };
        const content_h: f32 = switch (n.kind) {
            .column => child_h_sum + gaps,
            .row, .box => child_h_max,
            .text => n.font_size * 1.35,
            .input => @max(28.0, n.font_size * 1.8),
            .progress => 6.0,
        };

        n.w = switch (n.w_spec) {
            .fixed => n.w_val,
            .full => avail_w,
            // Text takes no more than its parent gives it: a title longer
            // than its tab ends in an ellipsis there (gpu.zig), never over
            // the next tab.
            .auto => if (n.kind == .text or n.kind == .input) @min(content_w + pad_x, avail_w) else content_w + pad_x,
        };
        n.h = switch (n.h_spec) {
            .fixed => n.h_val,
            .full => avail_h,
            .auto => content_h + pad_y,
        };
    }

    fn placeNode(self: *UiTree, idx: i16, x: f32, y: f32, depth: usize) void {
        if (idx < 0 or depth > 32) return;
        const n = &self.nodes[@intCast(idx)];
        n.x = x;
        n.y = y;

        const inner_x = x + n.pad_left;
        const inner_y = y + n.pad_top;
        const inner_w = @max(0.0, n.w - n.pad_left - n.pad_right);
        const inner_h = @max(0.0, n.h - n.pad_top - n.pad_bottom);

        // First pass: count flow children, fixed main size, and grow children.
        var fixed_main: f32 = 0;
        var flow_count: usize = 0;
        var grow_count: usize = 0;
        var ch = n.first_child;
        var guard: usize = 0;
        while (ch >= 0 and guard < limits.ui_nodes_max) : (guard += 1) {
            const cn = &self.nodes[@intCast(ch)];
            if (!cn.absolute) {
                flow_count += 1;
                if (cn.grow) {
                    grow_count += 1;
                } else {
                    fixed_main += if (n.kind == .row) cn.w else cn.h;
                }
            }
            ch = cn.next_sibling;
        }

        const gaps: f32 = if (flow_count > 1) n.gap * @as(f32, @floatFromInt(flow_count - 1)) else 0;
        const main_avail = if (n.kind == .row) inner_w else inner_h;
        const rem_main = @max(0.0, main_avail - fixed_main - gaps);
        const grow_share = if (grow_count > 0) rem_main / @as(f32, @floatFromInt(grow_count)) else 0;
        const total_main = fixed_main + gaps + (if (grow_count > 0) rem_main else 0);

        var cursor: f32 = switch (n.justify) {
            .start => 0,
            .center => @max(0.0, (main_avail - total_main) * 0.5),
            .end => @max(0.0, main_avail - total_main),
        };

        ch = n.first_child;
        guard = 0;
        while (ch >= 0 and guard < limits.ui_nodes_max) : (guard += 1) {
            const cn = &self.nodes[@intCast(ch)];
            if (cn.absolute) {
                if (cn.w_spec == .full) cn.w = n.w;
                if (cn.h_spec == .full) cn.h = n.h;
                self.placeNode(ch, x + cn.left, y + cn.top, depth + 1);
            } else if (n.kind == .row) {
                if (cn.grow) cn.w = grow_share;
                if (cn.h_spec == .full) cn.h = inner_h;
                const cy = inner_y + switch (n.align_items) {
                    .start => @as(f32, 0),
                    .center => (inner_h - cn.h) * 0.5,
                    .end => inner_h - cn.h,
                };
                self.placeNode(ch, inner_x + cursor, cy, depth + 1);
                cursor += cn.w + n.gap;
            } else {
                if (cn.grow) cn.h = grow_share;
                if (cn.w_spec == .full) cn.w = inner_w;
                const cx = inner_x + switch (n.align_items) {
                    .start => @as(f32, 0),
                    .center => (inner_w - cn.w) * 0.5,
                    .end => inner_w - cn.w,
                };
                self.placeNode(ch, cx, inner_y + cursor, depth + 1);
                cursor += cn.h + n.gap;
            }
            ch = cn.next_sibling;
        }
    }

    fn emitNode(self: *UiTree, idx: i16, depth: usize) void {
        if (idx < 0 or depth > 32) return;
        const n = &self.nodes[@intCast(idx)];
        const q0 = self.quads_len;
        const r0 = self.runs_len;
        defer if (n.anim_id != 0 and self.groups_len < self.groups.len) {
            self.groups[self.groups_len] = .{ .id = n.anim_id, .x = n.x, .y = n.y, .w = n.w, .h = n.h, .q0 = q0, .q1 = self.quads_len, .r0 = r0, .r1 = self.runs_len };
            self.groups_len += 1;
        };

        if (n.bg.a > 0.001 or n.border_w > 0.0 or n.shadow_sigma > 0.5 or n.blur) {
            if (self.quads_len < limits.ui_quads_max) {
                self.quads[self.quads_len] = .{
                    .x = n.x,
                    .y = n.y,
                    .w = n.w,
                    .h = n.h,
                    .radius = n.radius,
                    .border_w = n.border_w,
                    .fill = n.bg,
                    .border = n.border_col,
                    .shadow_sigma = n.shadow_sigma,
                    .blur = n.blur,
                    .glass = n.glass,
                };
                self.quads_len += 1;
            }
        }

        if (n.kind == .progress) {
            const track_h = n.h;
            if (self.quads_len < limits.ui_quads_max) {
                self.quads[self.quads_len] = .{
                    .x = n.x,
                    .y = n.y,
                    .w = n.w,
                    .h = track_h,
                    .radius = track_h * 0.5,
                    .border_w = 0,
                    .fill = n.progress_track,
                    .border = .{},
                    .shadow_sigma = 0,
                    .blur = false,
                };
                self.quads_len += 1;
            }
            const fw = n.w * std.math.clamp(n.progress_val, 0.0, 1.0);
            if (fw > 0.5 and self.quads_len < limits.ui_quads_max) {
                self.quads[self.quads_len] = .{
                    .x = n.x,
                    .y = n.y,
                    .w = fw,
                    .h = track_h,
                    .radius = track_h * 0.5,
                    .border_w = 0,
                    .fill = n.progress_fill,
                    .border = .{},
                    .shadow_sigma = 0,
                    .blur = false,
                };
                self.quads_len += 1;
            }
        }

        if ((n.kind == .text or n.kind == .input) and n.text_len > 0) {
            if (self.runs_len < limits.ui_nodes_max) {
                self.runs[self.runs_len] = .{
                    .x = n.x + n.pad_left,
                    .y = n.y + n.pad_top,
                    .w = @max(0.0, n.w - n.pad_left - n.pad_right),
                    .h = @max(0.0, n.h - n.pad_top - n.pad_bottom),
                    .text_off = n.text_off,
                    .text_len = n.text_len,
                    .font_size = n.font_size,
                    .color = n.text_col,
                    .align_h = n.text_align,
                    .bold = n.bold,
                };
                self.runs_len += 1;
            }
        }

        if (n.click_id != 0 and self.hits_len < limits.ui_nodes_max) {
            self.hits[self.hits_len] = .{
                .x = n.x,
                .y = n.y,
                .w = n.w,
                .h = n.h,
                .click_id = n.click_id,
            };
            self.hits_len += 1;
        }

        var ch = n.first_child;
        var guard: usize = 0;
        while (ch >= 0 and guard < limits.ui_nodes_max) : (guard += 1) {
            self.emitNode(ch, depth + 1);
            ch = self.nodes[@intCast(ch)].next_sibling;
        }
    }

    /// Solve layout for root 0 within logical viewport (vw, vh) and emit GPU draw lists.
    pub fn solve(self: *UiTree, vw: f32, vh: f32) void {
        self.quads_len = 0;
        self.runs_len = 0;
        self.hits_len = 0;
        self.groups_len = 0;
        if (self.nodes_len == 0) return;
        self.measureNode(0, vw, vh, 0);
        self.placeNode(0, 0, 0, 0);
        self.emitNode(0, 0);
    }

    /// Top-most hit test for pointer click at logical (lx, ly).
    pub fn hitTest(self: *const UiTree, lx: f32, ly: f32) ?u32 {
        var i: usize = self.hits_len;
        while (i > 0) {
            i -= 1;
            const h = self.hits[i];
            if (lx >= h.x and lx <= h.x + h.w and ly >= h.y and ly <= h.y + h.h) {
                return h.click_id;
            }
        }
        return null;
    }
};
