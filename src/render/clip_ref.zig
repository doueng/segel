//! The hand-written Zig that render/clip.malm replaced (T503), kept as the
//! oracle of tests.zig's differential test against the Malm-generated module.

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
