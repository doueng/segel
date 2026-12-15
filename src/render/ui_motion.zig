//! Tab pills that bubble (T440): when a tab bar's pills change size or place
//! (a tab opens or closes, the others grow or shrink), each pill springs from
//! where it was drawn to its new rect, a little past it and back, over
//! set-visuals! :tab-ms; a new pill grows out of a small round one and a closed
//! one shrinks into its centre while its neighbours flow over its place.
//!
//! A UI node with :anim-id is one pill: UiTree records the quads and text runs
//! it emits (Group). Only the drawn copies move: hits and the next commit use
//! the solved rects. Nothing runs while nothing moves; a running motion damages
//! only the rects it covers and asks for the next frame until it settles.
const std = @import("std");
const ui = @import("ui.zig");

pub const max_groups = 32;
pub const max_parts = 4;

pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    fn lerp(a: Rect, b: Rect, k: f32) Rect {
        return .{ .x = a.x + (b.x - a.x) * k, .y = a.y + (b.y - a.y) * k, .w = @max(0, a.w + (b.w - a.w) * k), .h = @max(0, a.h + (b.h - a.h) * k) };
    }

    fn same(a: Rect, b: Rect) bool {
        return @abs(a.x - b.x) < 0.05 and @abs(a.y - b.y) < 0.05 and @abs(a.w - b.w) < 0.05 and @abs(a.h - b.h) < 0.05;
    }

    fn join(a: Rect, b: Rect) Rect {
        if (a.w <= 0 or a.h <= 0) return b;
        if (b.w <= 0 or b.h <= 0) return a;
        const x0 = @min(a.x, b.x);
        const y0 = @min(a.y, b.y);
        return .{ .x = x0, .y = y0, .w = @max(a.x + a.w, b.x + b.w) - x0, .h = @max(a.y + a.h, b.y + b.h) - y0 };
    }

    /// A small round pill at R's centre, what a new pill grows from.
    fn seed(r: Rect) Rect {
        const d = r.h * 0.5;
        return .{ .x = r.x + (r.w - d) / 2, .y = r.y + (r.h - d) / 2, .w = d, .h = d };
    }

    /// Nothing, at R's centre: where a closed pill shrinks to.
    fn dot(r: Rect) Rect {
        return .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2, .w = 0, .h = 0 };
    }
};

/// A damped spring from 0 to 1 over t in [0, 1]: past 1 by about 5 % near
/// t = 0.42, then settled (within 0.2 %) by t = 1.
pub fn spring(t: f32) f32 {
    if (t <= 0) return 0;
    if (t >= 1) return 1;
    const zeta: f32 = 0.68;
    const w: f32 = 10.0;
    const wd = w * @sqrt(1 - zeta * zeta);
    return 1 - @exp(-zeta * w * t) * (@cos(wd * t) + (zeta * w / wd) * @sin(wd * t));
}

const Kind = enum { move, enter, exit };

const Entry = struct {
    id: u32,
    kind: Kind,
    from: Rect,
    to: Rect,
    /// The rect its parts were laid out for: the solved one (move, enter) or
    /// the one it was drawn at when it went (exit).
    frame: Rect,
    /// 0 until the first frame that draws it.
    start_ms: i64 = 0,
    q0: usize = 0,
    r0: usize = 0,
    quads: [max_parts]ui.Quad = undefined,
    nq: usize = 0,
    runs: [max_parts]ui.TextRun = undefined,
    nr: usize = 0,
};

const Seen = struct {
    id: u32,
    drawn: Rect,
    quads: [max_parts]ui.Quad = undefined,
    nq: usize = 0,
};

pub const UiMotion = struct {
    /// How long a pill takes; 0 turns the motion off (the :reduce token).
    ms: u32 = 0,
    entries: [max_groups * 2]Entry = undefined,
    len: usize = 0,
    /// The tree's own quads; exit ghosts go before them (under the pills
    /// flowing over their place), which moves the tree's up by SHIFT.
    base_quads: usize = 0,
    shift: usize = 0,
    seen: [max_groups]Seen = undefined,
    seen_len: usize = 0,

    pub fn active(self: *const UiMotion) bool {
        return self.len > 0;
    }

    /// Before TREE is rebuilt: where each pill is drawn now.
    pub fn capture(self: *UiMotion, tree: *const ui.UiTree) void {
        self.seen_len = 0;
        for (tree.groups[0..tree.groups_len]) |g| {
            if (self.seen_len >= max_groups) break;
            var s = Seen{ .id = g.id, .drawn = .{ .x = g.x, .y = g.y, .w = g.w, .h = g.h } };
            // The pill's own quad is its first; mid-motion it holds the drawn rect.
            if (g.q1 > g.q0) {
                const q = tree.quads[g.q0 + self.shift];
                s.drawn = .{ .x = q.x, .y = q.y, .w = q.w, .h = q.h };
            }
            var i = g.q0 + self.shift;
            while (i < g.q1 + self.shift and s.nq < max_parts) : (i += 1) {
                s.quads[s.nq] = tree.quads[i];
                s.nq += 1;
            }
            self.seen[self.seen_len] = s;
            self.seen_len += 1;
        }
    }

    fn findSeen(self: *const UiMotion, id: u32) ?*const Seen {
        for (self.seen[0..self.seen_len]) |*s| if (s.id == id) return s;
        return null;
    }

    fn hasGroup(tree: *const ui.UiTree, id: u32) bool {
        for (tree.groups[0..tree.groups_len]) |g| if (g.id == id) return true;
        return false;
    }

    /// After TREE was solved: what moves from where it was drawn. Pills enter
    /// and leave only within a bar that stays (some pill in both), so a
    /// workspace switch or the first bar shows at once.
    pub fn start(self: *UiMotion, tree: *ui.UiTree) void {
        var carried: usize = 0;
        // Pills still shrinking out keep going.
        for (self.entries[0..self.len]) |e| {
            if (e.kind == .exit and !hasGroup(tree, e.id)) {
                self.entries[carried] = e;
                carried += 1;
            }
        }
        self.len = carried;
        self.base_quads = tree.quads_len;
        self.shift = 0;
        if (self.ms == 0) {
            self.len = 0;
            return;
        }
        var overlap = false;
        for (tree.groups[0..tree.groups_len]) |g| {
            if (self.findSeen(g.id) != null) overlap = true;
        }
        if (!overlap) return;
        for (tree.groups[0..tree.groups_len]) |g| {
            const to = Rect{ .x = g.x, .y = g.y, .w = g.w, .h = g.h };
            const prev = self.findSeen(g.id);
            const from = if (prev) |p| p.drawn else Rect.seed(to);
            if (prev != null and Rect.same(from, to)) continue;
            if (self.len >= self.entries.len) break;
            var e = Entry{ .id = g.id, .kind = if (prev == null) .enter else .move, .from = from, .to = to, .frame = to, .q0 = g.q0, .r0 = g.r0 };
            var i = g.q0;
            while (i < g.q1 and e.nq < max_parts) : (i += 1) {
                e.quads[e.nq] = tree.quads[i];
                e.nq += 1;
            }
            i = g.r0;
            while (i < g.r1 and e.nr < max_parts) : (i += 1) {
                e.runs[e.nr] = tree.runs[i];
                e.nr += 1;
            }
            self.entries[self.len] = e;
            self.len += 1;
        }
        for (self.seen[0..self.seen_len]) |s| {
            if (hasGroup(tree, s.id) or self.len >= self.entries.len) continue;
            var e = Entry{ .id = s.id, .kind = .exit, .from = s.drawn, .to = Rect.dot(s.drawn), .frame = s.drawn, .nq = s.nq };
            e.quads = s.quads;
            self.entries[self.len] = e;
            self.len += 1;
        }
        // The first frame after the commit already shows where they start.
        _ = self.apply(tree, 0);
    }

    fn place(q: ui.Quad, frame: Rect, r: Rect) ui.Quad {
        const sx = if (frame.w > 0) r.w / frame.w else 0;
        const sy = if (frame.h > 0) r.h / frame.h else 0;
        var o = q;
        o.x = r.x + (q.x - frame.x) * sx;
        o.y = r.y + (q.y - frame.y) * sy;
        o.w = q.w * sx;
        o.h = q.h * sy;
        o.radius = @min(q.radius, @min(o.w, o.h) / 2);
        return o;
    }

    /// Text keeps its size: it moves with the pill's centre, and while the
    /// pill is narrower than the label and its end padding (half its height
    /// each side) it ellipsises; a new pill's label fades in as it grows.
    fn placeRun(run: ui.TextRun, frame: Rect, r: Rect, alpha: f32) ui.TextRun {
        const sx = if (frame.w > 0) r.w / frame.w else 0;
        const sy = if (frame.h > 0) r.h / frame.h else 0;
        var o = run;
        const cx = r.x + (run.x + run.w / 2 - frame.x) * sx;
        const cy = r.y + (run.y + run.h / 2 - frame.y) * sy;
        o.w = @min(run.w, @max(0, r.w - r.h));
        o.x = cx - o.w / 2;
        o.y = cy - run.h / 2;
        o.color.a = run.color.a * std.math.clamp(alpha, 0, 1);
        return o;
    }

    /// Draw every running pill at NOW_MS (0: where it starts) into TREE. The
    /// logical rect that changed, or null when nothing moves.
    pub fn apply(self: *UiMotion, tree: *ui.UiTree, now_ms: i64) ?Rect {
        if (self.len == 0) return null;
        // The tree's quads back where they were laid out, ghosts gone.
        if (self.shift > 0) {
            std.mem.copyForwards(ui.Quad, tree.quads[0..self.base_quads], tree.quads[self.shift .. self.shift + self.base_quads]);
            self.shift = 0;
        }
        tree.quads_len = self.base_quads;
        var ghosts: [max_groups * max_parts]ui.Quad = undefined;
        var ng: usize = 0;
        var bounds = Rect{};
        var kept: usize = 0;
        const dur: f32 = @floatFromInt(@max(self.ms, 1));
        for (self.entries[0..self.len]) |*e| {
            if (now_ms != 0 and e.start_ms == 0) e.start_ms = now_ms;
            const t: f32 = if (e.start_ms == 0) 0 else std.math.clamp(@as(f32, @floatFromInt(now_ms - e.start_ms)) / dur, 0, 1);
            const k = if (e.kind == .exit) 1 - (1 - t) * (1 - t) * (1 - t) else spring(t);
            const r = Rect.lerp(e.from, e.to, k);
            bounds = bounds.join(Rect.join(e.from, e.frame)).join(r);
            switch (e.kind) {
                .move, .enter => {
                    for (e.quads[0..e.nq], 0..) |q, i| {
                        if (e.q0 + i < tree.quads_len) tree.quads[e.q0 + i] = place(q, e.frame, r);
                    }
                    const a: f32 = if (e.kind == .enter) std.math.clamp(t * 2.5, 0, 1) else 1;
                    for (e.runs[0..e.nr], 0..) |run, i| {
                        if (e.r0 + i < tree.runs_len) tree.runs[e.r0 + i] = placeRun(run, e.frame, r, a);
                    }
                },
                .exit => {
                    if (t < 1) {
                        for (e.quads[0..e.nq]) |q| {
                            if (ng >= ghosts.len) break;
                            var g = place(q, e.frame, r);
                            g.fill.a *= 1 - t;
                            g.border.a *= 1 - t;
                            ghosts[ng] = g;
                            ng += 1;
                        }
                    }
                },
            }
            if (t < 1) {
                self.entries[kept] = e.*;
                kept += 1;
            }
        }
        self.len = kept;
        if (ng > 0 and self.base_quads + ng <= tree.quads.len) {
            std.mem.copyBackwards(ui.Quad, tree.quads[ng .. ng + self.base_quads], tree.quads[0..self.base_quads]);
            @memcpy(tree.quads[0..ng], ghosts[0..ng]);
            self.shift = ng;
            tree.quads_len = self.base_quads + ng;
        }
        return bounds;
    }
};
