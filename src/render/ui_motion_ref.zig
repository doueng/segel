//! The hand-written Zig that render/ui_motion.malm replaced (T503): the
//! pill's Rect, the spring and the easing, kept as the oracle of tests.zig's
//! differential test. Not imported by segel.

pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    pub fn lerp(a: Rect, b: Rect, k: f32) Rect {
        return .{ .x = a.x + (b.x - a.x) * k, .y = a.y + (b.y - a.y) * k, .w = @max(0, a.w + (b.w - a.w) * k), .h = @max(0, a.h + (b.h - a.h) * k) };
    }

    pub fn same(a: Rect, b: Rect) bool {
        return @abs(a.x - b.x) < 0.05 and @abs(a.y - b.y) < 0.05 and @abs(a.w - b.w) < 0.05 and @abs(a.h - b.h) < 0.05;
    }

    pub fn join(a: Rect, b: Rect) Rect {
        if (a.w <= 0 or a.h <= 0) return b;
        if (b.w <= 0 or b.h <= 0) return a;
        const x0 = @min(a.x, b.x);
        const y0 = @min(a.y, b.y);
        return .{ .x = x0, .y = y0, .w = @max(a.x + a.w, b.x + b.w) - x0, .h = @max(a.y + a.h, b.y + b.h) - y0 };
    }

    pub fn seed(r: Rect) Rect {
        const d = r.h * 0.5;
        return .{ .x = r.x + (r.w - d) / 2, .y = r.y + (r.h - d) / 2, .w = d, .h = d };
    }

    pub fn dot(r: Rect) Rect {
        return .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2, .w = 0, .h = 0 };
    }
};

pub fn spring(t: f32) f32 {
    if (t <= 0) return 0;
    if (t >= 1) return 1;
    const zeta: f32 = 0.68;
    const w: f32 = 10.0;
    const wd = w * @sqrt(1 - zeta * zeta);
    return 1 - @exp(-zeta * w * t) * (@cos(wd * t) + (zeta * w / wd) * @sin(wd * t));
}

pub const Kind = enum { move, enter, exit };

/// UiMotion.apply's k: a closed pill eases out, the others spring.
pub fn ease(kind: Kind, t: f32) f32 {
    return if (kind == .exit) 1 - (1 - t) * (1 - t) * (1 - t) else spring(t);
}
