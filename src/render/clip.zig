//! The frame's repaint region as a GL scissor. A composed frame repaints only
//! what changed (render/gpu.zig): every draw stays inside this rect, and a
//! draw that needs its own scissor (a clipped window, a glass edge strip)
//! narrows it and restores it after.
const c = @import("../c.zig").c;

pub const Box = struct {
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,

    pub fn empty(self: Box) bool {
        return self.w <= 0 or self.h <= 0;
    }

    pub fn intersect(a: Box, b: Box) Box {
        const x0 = @max(a.x, b.x);
        const y0 = @max(a.y, b.y);
        const x1 = @min(a.x + a.w, b.x + b.w);
        const y1 = @min(a.y + a.h, b.y + b.h);
        return .{ .x = x0, .y = y0, .w = @max(0, x1 - x0), .h = @max(0, y1 - y0) };
    }

    pub fn contains(a: Box, b: Box) bool {
        return b.empty() or (a.x <= b.x and a.y <= b.y and a.x + a.w >= b.x + b.w and a.y + a.h >= b.y + b.h);
    }

    /// The whole pixels a float rect touches.
    pub fn around(x: f32, y: f32, w: f32, h: f32) Box {
        const x0: i32 = @intFromFloat(@floor(x));
        const y0: i32 = @intFromFloat(@floor(y));
        const x1: i32 = @intFromFloat(@ceil(x + w));
        const y1: i32 = @intFromFloat(@ceil(y + h));
        return .{ .x = x0, .y = y0, .w = @max(0, x1 - x0), .h = @max(0, y1 - y0) };
    }
};

pub const Clip = struct {
    /// The repaint region, physical px (FBO row 0 is the top scanline).
    region: Box = .{},
    /// The output: a region covering it needs no scissor at all.
    output: Box = .{},

    pub fn whole(self: Clip) bool {
        return self.region.contains(self.output);
    }

    /// Scissor to the repaint region (or none when it is the whole output).
    pub fn apply(self: Clip) void {
        if (self.whole()) {
            c.glDisable(c.GL_SCISSOR_TEST);
        } else {
            c.glEnable(c.GL_SCISSOR_TEST);
            c.glScissor(self.region.x, self.region.y, self.region.w, self.region.h);
        }
    }

    /// Scissor to B inside the repaint region; false (and nothing to draw)
    /// when they do not meet. Call apply after.
    pub fn narrow(self: Clip, b: Box) bool {
        const r = b.intersect(self.region.intersect(self.output));
        if (r.empty()) return false;
        c.glEnable(c.GL_SCISSOR_TEST);
        c.glScissor(r.x, r.y, r.w, r.h);
        return true;
    }

    /// True when something drawn inside B would show this frame.
    pub fn meets(self: Clip, b: Box) bool {
        return !b.intersect(self.region.intersect(self.output)).empty();
    }
};

/// A region as disjoint boxes: what is left of a box after cutting others
/// out of it (the wallpaper not hidden under opaque glass). Past its capacity
/// it stops cutting, so it only ever errs towards covering too much.
pub const Boxes = struct {
    items: [32]Box = undefined,
    len: usize = 0,

    pub fn of(b: Box) Boxes {
        var r: Boxes = .{};
        if (!b.empty()) {
            r.items[0] = b;
            r.len = 1;
        }
        return r;
    }

    pub fn slice(self: *const Boxes) []const Box {
        return self.items[0..self.len];
    }

    /// Remove CUT: each box it meets splits into the bands above and below
    /// it and the pieces left and right of it.
    pub fn subtract(self: *Boxes, cut: Box) void {
        if (cut.empty()) return;
        var out: Boxes = .{};
        for (self.slice()) |a| {
            const i = a.intersect(cut);
            if (i.empty()) {
                if (!out.push(a)) return;
                continue;
            }
            const pieces = [4]Box{
                .{ .x = a.x, .y = a.y, .w = a.w, .h = i.y - a.y },
                .{ .x = a.x, .y = i.y + i.h, .w = a.w, .h = a.y + a.h - (i.y + i.h) },
                .{ .x = a.x, .y = i.y, .w = i.x - a.x, .h = i.h },
                .{ .x = i.x + i.w, .y = i.y, .w = a.x + a.w - (i.x + i.w), .h = i.h },
            };
            for (pieces) |p| {
                if (!p.empty() and !out.push(p)) return;
            }
        }
        self.* = out;
    }

    fn push(self: *Boxes, b: Box) bool {
        if (self.len == self.items.len) return false;
        self.items[self.len] = b;
        self.len += 1;
        return true;
    }

    pub fn area(self: *const Boxes) i64 {
        var n: i64 = 0;
        for (self.slice()) |b| n += @as(i64, b.w) * b.h;
        return n;
    }
};
