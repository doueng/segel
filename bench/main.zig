//! segel's microbenchmarks: the frame path's pure Zig (render/scene.zig),
//! which promises no allocation at 60 Hz, on a P-core with counters
//! (virke's bench harness; docs/zig-perf-tooling.html in ~/guix).
//!
//!   zig build bench [-- --long]   zig build perf   zig build check-allocations
const std = @import("std");
const bench = @import("bench");
const api = @import("segel");
const scene = api.scene;

const n_windows = 24;

/// A desktop: a tiled grid of windows and a few floating on top.
fn layout(out: []scene.PlacedWindow, shift: i32) void {
    for (out, 0..) |*w, i| {
        const col: i32 = @intCast(i % 6);
        const row: i32 = @intCast(i / 6);
        w.* = .{ .win_id = i + 1, .x = col * 320 + shift, .y = row * 225, .w = 316, .h = 221, .floating = i >= 20 };
    }
}

const Frame = struct {
    s: scene.Scene = .{},
    wins: [n_windows]scene.PlacedWindow = undefined,
    barriers: [n_windows]scene.BarrierEntry = undefined,
    now: i64 = 1000,
    i: u32 = 0,

    /// A layout change: stage it, every client acks its serial, it commits.
    fn relayout(f: *Frame) void {
        f.i +%= 1;
        layout(&f.wins, @intCast(f.i % 7));
        for (&f.barriers, 0..) |*b, k| b.* = .{ .win_id = k + 1, .serial = f.i };
        f.s.stageLayout(&f.wins, &f.barriers, f.now);
        for (f.barriers) |b| bench.keep(f.s.onClientCommit(b.win_id, b.serial));
    }

    /// One frame's bookkeeping: damage from a few surfaces, the blur
    /// check, occlusion and scanout gates, then clearing.
    fn frame(f: *Frame) void {
        f.i +%= 1;
        const k: i32 = @intCast(f.i % 20);
        f.s.addDamage(.{ .x = k * 50, .y = 100, .w = 300, .h = 40 });
        f.s.addDamage(.{ .x = 900, .y = k * 30, .w = 20, .h = 20 });
        bench.keep(f.s.backdropChanged(.{ .x = 400, .y = 300, .w = 1216, .h = 480 }, 7));
        bench.keep(f.s.isBackgroundOccluded(1920, 1200));
        bench.keep(f.s.directScanoutCandidate(1920, 1200));
        f.s.clearDamage();
    }

    /// Pointer motion: which window is under the cursor.
    fn hit(f: *Frame) void {
        f.i +%= 1;
        const x: f32 = @floatFromInt((f.i * 37) % 1920);
        const y: f32 = @floatFromInt((f.i * 23) % 1200);
        bench.keep(f.s.windowAt(x, y));
    }

    fn percentile(f: *Frame) void {
        f.s.perf.recordFrame(@intCast(f.i % 16000), false);
        f.i +%= 1;
        bench.keep(f.s.perf.percentileUs(99));
    }
};

/// A keystroke into a client with the user's full table: 80 binds and
/// 20 app routes to search, press then release. Every key takes this path:
/// in the Malm router segel ships (input/router.malm, T513) and in the hand
/// Zig it replaced (-zig).
fn Keys(comptime R: type) type {
    return struct {
        r: R.Router = .{},
        i: u32 = 0,

        fn setup(k: *@This()) !void {
            for (0..80) |n| try k.r.addBinding(.{ .id = @intCast(n), .mods = 0x40, .keycode = @intCast(2 + n % 60) });
            for (0..20) |n| {
                var route: R.AppRoute = .{ .mods = 0x40, .keycode = @intCast(30 + n), .kind = .remap, .out_mods = 0x04, .out_keycode = @intCast(30 + n) };
                const class = "com.google.Chrome";
                @memcpy(route.class_buf[0..class.len], class);
                route.class_len = class.len;
                k.r.app_routes[k.r.app_routes_len] = route;
                k.r.app_routes_len += 1;
            }
        }

        fn key(k: *@This()) void {
            k.i +%= 1;
            const code: u32 = 16 + k.i % 30;
            bench.keep(k.r.process("com.mitchellh.ghostty", 0, code, true, false));
            bench.keep(k.r.process("com.mitchellh.ghostty", 0, code, false, false));
        }
    };
}

/// The bare wallpaper under opaque glass (render/gpu.zig cutOpaqueGlass):
/// a damaged region of the output minus PANELS glass panels, then a walk over
/// the boxes left, as the frame clears each, in the Malm module segel ships
/// (render/clip.malm) and the hand Zig it replaced.
fn Cut(comptime M: type, comptime panels: usize) type {
    return struct {
        i: u32 = 0,

        fn run(s: *@This()) void {
            s.i +%= 1;
            const k: i32 = @intCast(s.i % 16);
            var bare = M.Boxes.of(.{ .x = k * 10, .y = 0, .w = 2560 - k * 20, .h = 1600 });
            for (0..panels) |n| {
                const c: i32 = @intCast(n);
                bare.subtract(.{ .x = @mod(c * 397 + k * 13, 2300), .y = @mod(c * 211 + k * 7, 1400), .w = 180 + @mod(c * 31, 120), .h = 90 + @mod(c * 17, 80) });
            }
            const live = if (M == api.clip) M.live(&bare) else bare.slice();
            var px: i64 = 0;
            for (live) |b| px += @as(i64, b.w) * b.h;
            bench.keep(px);
        }
    };
}

pub fn main(init: std.process.Init) !u8 {
    var h = try bench.Harness.init(init);
    defer h.deinit();
    const f = try init.gpa.create(Frame);
    defer init.gpa.destroy(f);
    f.* = .{};
    f.relayout();
    try h.run("scene/relayout-24", .{ .max_allocs = 0 }, f, Frame.relayout);
    try h.run("scene/frame-damage", .{ .max_allocs = 0 }, f, Frame.frame);
    try h.run("scene/window-at", .{ .max_allocs = 0 }, f, Frame.hit);
    try h.run("scene/frame-p99", .{ .max_allocs = 0 }, f, Frame.percentile);
    inline for (.{ .{ api.router, "router/keystroke" }, .{ api.router_ref, "router/keystroke-zig" } }) |rk| {
        const K = Keys(rk[0]);
        const k = try init.gpa.create(K);
        defer init.gpa.destroy(k);
        k.* = .{};
        try k.setup();
        try h.run(rk[1], .{ .max_allocs = 0 }, k, K.key);
    }
    // 3 panels (a few glass windows: few, large boxes) and 12 (many, small).
    // Compare Malm with Zig on insn/op, which is exact run to run. Cycles are
    // not: glass-cut-12-zig runs at ~2063 or ~2170 cycles/op (692 or 727 ns at
    // 3 GHz), flipping between runs of one binary (within one under load),
    // with or without ASLR, so neither a rebuild's code alignment nor the
    // timer. The fast gate (zig build perf) fails only on instructions;
    // cycles warn past 10%, so this 5% step can't flake it (T515).
    inline for (.{ 3, 12 }) |panels| {
        const name = std.fmt.comptimePrint("clip/glass-cut-{d}", .{panels});
        var cut_malm: Cut(api.clip, panels) = .{};
        try h.run(name, .{ .max_allocs = 0 }, &cut_malm, Cut(api.clip, panels).run);
        var cut_ref: Cut(api.clip_ref, panels) = .{};
        try h.run(name ++ "-zig", .{ .max_allocs = 0 }, &cut_ref, Cut(api.clip_ref, panels).run);
    }
    // SGTG v2 frame scan: wait-free seqlock + incremental row_dirty + span audit = 0 allocs.
    {
        const sgtg2 = api.sgtg2;
        const sgtg2_core = api.sgtg2_core;
        const slab = try init.gpa.create(sgtg2.Sgtg2Slab);
        defer init.gpa.destroy(slab);
        var writer = sgtg2.SlabWriter.init(slab, 1);
        const slot = writer.beginFrame();
        slot.meta.flags = sgtg2.FLAG_READY | sgtg2.FLAG_FOCUSED | sgtg2.FLAG_OPAQUE;
        slot.meta.cols = 120;
        slot.meta.rows = 40;
        slot.meta.cell_count = 120 * 40;
        for (0..40) |y| {
            slot.meta.markRowDirty(y);
            for (0..120) |x| {
                slot.cells[y * 120 + x] = .{
                    .cp = 'a' + @as(u32, @intCast((x + y) % 26)),
                    .fg_rgba = 0xFFE5E9F0,
                    .bg_rgba = 0xFF1E222A,
                    .attrs = if ((x & 3) == 0) sgtg2.ATTR_BG_CUSTOM else 0,
                };
            }
        }
        const prose = "SGTG v2 proportional heading and prose body";
        @memcpy(slot.utf8_arena[0..prose.len], prose);
        slot.meta.utf8_len = prose.len;
        slot.meta.span_count = 16;
        for (0..16) |i| {
            slot.spans[i] = .{
                .x_px = 16,
                .y_px = @floatFromInt(32 + i * 28),
                .utf8_off = 0,
                .utf8_len = prose.len,
                .font_px = 22,
                .face_id = @intFromEnum(sgtg2.FontFaceId.prose_regular),
                .fg_rgba = 0xFFE5E9F0,
            };
        }
        _ = writer.commitFrame();
        const ScanCtx = struct {
            sl: *const sgtg2.Sgtg2Slab,
            fn run(ctx: *@This()) void {
                const res = sgtg2_core.scanFrameZeroAlloc(ctx.sl, 0);
                bench.keep(res.bg_runs + res.valid_spans);
            }
        };
        var sctx: ScanCtx = .{ .sl = slab };
        try h.run("sgtg2/frame-scan-120x40", .{ .max_allocs = 0 }, &sctx, ScanCtx.run);
    }
    return h.finish();
}
