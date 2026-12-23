const std = @import("std");
const sys = @import("sys");
const limits = @import("limits.zig");
const router_mod = @import("input/router.zig");
const ui_mod = @import("render/ui.zig");
const scene_mod = @import("render/scene.zig");
const emoji_mod = @import("render/emoji.zig");

test {
    _ = @import("render/plane.zig");
    _ = @import("hotswap.zig");
    _ = @import("hal/sched_focus.zig");
    _ = @import("hal/frame_facts.zig");
    _ = @import("hal/roder.zig");
    _ = @import("native/session.zig");
    _ = @import("native/drm_dcp.zig");
    _ = @import("native/draw_list.zig");
    _ = @import("native/egl_gles.zig");
}
const touchpad = @import("input/touchpad.zig");

const Router = router_mod.Router;
const Mod = router_mod.Mod;
const Key = router_mod.Key;

/// Shared seed and scale configuration for Zig PBTs.
/// Seed: per-suite env var -> SEGEL_TEST_SEED -> default_seed (decimal or 0x hex).
/// Cases: per-suite env var -> base_cases * SEGEL_TEST_SCALE -> base_cases.
const TestCfg = struct {
    seed: u64,
    cases: usize,
    suite: []const u8,

    fn init(suite: []const u8, seed_env: ?[:0]const u8, default_seed: u64, cases_env: ?[:0]const u8, base_cases: usize) TestCfg {
        const seed = blk: {
            if (seed_env) |k| if (sys.getenv(k)) |v| if (std.fmt.parseInt(u64, v, 0) catch null) |n| break :blk n;
            if (sys.getenv("SEGEL_TEST_SEED")) |v| if (std.fmt.parseInt(u64, v, 0) catch null) |n| break :blk n;
            break :blk default_seed;
        };
        const cases = blk: {
            if (cases_env) |k| if (sys.getenv(k)) |v| if (std.fmt.parseInt(usize, v, 10) catch null) |n| break :blk @max(1, n);
            if (sys.getenv("SEGEL_TEST_SCALE")) |v| {
                if (std.fmt.parseInt(usize, v, 10) catch null) |m| break :blk @max(1, base_cases * @max(1, m));
            }
            break :blk base_cases;
        };
        return .{ .seed = seed, .cases = cases, .suite = suite };
    }

    fn noteFail(self: TestCfg, case: usize) void {
        std.debug.print("PBT FAIL [{s}]: SEGEL_TEST_SEED=0x{x} ({d}) case={d}\n", .{ self.suite, self.seed, self.seed, case });
    }
};

test "hold-to-talk releases exactly once on key or modifier up" {
    var r = Router{};
    try r.addBinding(.{ .id = 1, .mods = Mod.super | Mod.shift, .keycode = 50, .kind = .hold });
    try r.addBinding(.{ .id = 2, .mods = Mod.super, .keycode = 50, .kind = .hold });

    try std.testing.expectEqual(router_mod.Decision{ .hold_start = 1 }, r.process("chrome", Mod.super | Mod.shift, 50, true, false));
    try std.testing.expectEqual(@as(usize, 1), r.activeHoldCount());
    try std.testing.expectEqual(router_mod.Decision.swallow, r.process("chrome", Mod.super, 50, true, false));
    try std.testing.expectEqual(router_mod.Decision{ .hold_end = 1 }, r.process("chrome", Mod.shift, Key.lmeta, false, false));
    try std.testing.expectEqual(@as(usize, 0), r.activeHoldCount());
    // The held key's own release is segel's: the window never saw its press.
    try std.testing.expectEqual(router_mod.Decision.swallow, r.process("chrome", 0, 50, false, false));
}

test "shortcuts inhibited: bound keys reach the client, the escape hatch and hold releases still work" {
    var r = Router{};
    try r.addBinding(.{ .id = 7, .mods = Mod.alt, .keycode = 3 });
    try r.addBinding(.{ .id = 1, .mods = Mod.super, .keycode = 50, .kind = .hold });
    // A hold begun before the inhibitor ends on its release.
    try std.testing.expectEqual(router_mod.Decision{ .hold_start = 1 }, r.process("vm", Mod.super, 50, true, false));
    try std.testing.expectEqual(router_mod.Decision{ .hold_end = 1 }, r.processInhibited(0, 50, false));
    // Alt+2 goes to the remote desktop instead of switching workspace.
    try std.testing.expectEqual(router_mod.Decision.forward, r.processInhibited(Mod.alt, 3, true));
    try std.testing.expectEqual(router_mod.Decision.forward, r.processInhibited(Mod.alt, 3, false));
    try std.testing.expectEqual(router_mod.Decision.forward, r.processInhibited(Mod.super, 50, true));
    // Ctrl+Alt+F2 still switches VT.
    try std.testing.expectEqual(router_mod.Decision{ .vt_switch = 2 }, r.processInhibited(Mod.ctrl | Mod.alt, Key.f1 + 1, true));
}

test "a bound key's release never reaches the window that gains focus" {
    var r = Router{};
    try r.addBinding(.{ .id = 7, .mods = Mod.alt, .keycode = 3 });
    // Alt+2 switches workspace; its release, with or without Alt still held,
    // must not arrive as a stray key 2 release in the newly focused window.
    try std.testing.expectEqual(router_mod.Decision{ .bind_fire = 7 }, r.process("a", Mod.alt, 3, true, false));
    try std.testing.expectEqual(router_mod.Decision.swallow, r.process("b", 0, 3, false, false));
    // A second release (or one segel never saw pressed) still goes through.
    try std.testing.expectEqual(router_mod.Decision.forward, r.process("b", 0, 3, false, false));
    // Plain typing is untouched.
    try std.testing.expectEqual(router_mod.Decision.forward, r.process("b", 0, 30, true, false));
    try std.testing.expectEqual(router_mod.Decision.forward, r.process("b", 0, 30, false, false));
}

test "a typed key's release reaches its window even if an overlay opened meanwhile" {
    var r = Router{};
    try std.testing.expectEqual(router_mod.Decision.forward, r.process("a", 0, 30, true, false));
    r.overlay_grab = true;
    // Without this the window would keep the key down and repeat it forever.
    try std.testing.expectEqual(router_mod.Decision.forward, r.process("a", 0, 30, false, false));
    // Keys pressed inside the overlay stay the overlay's.
    try std.testing.expectEqual(router_mod.Decision{ .overlay_key = .{ .mods = 0, .keycode = 31, .pressed = true } }, r.process("a", 0, 31, true, false));
    r.overlay_grab = false;
    try std.testing.expectEqual(router_mod.Decision.swallow, r.process("a", 0, 31, false, false));
}

test "a remapped key sends its own release; the physical one is swallowed" {
    var r = Router{};
    try r.addAppRoute("google-chrome", Mod.ctrl, 38, .remap, Mod.ctrl | Mod.shift, 35, 0, 0);
    _ = r.process("google-chrome", Mod.ctrl, 38, true, false);
    try std.testing.expectEqual(router_mod.Decision.swallow, r.process("google-chrome", Mod.ctrl, 38, false, false));
}

test "leader trie never cancels on modifier presses and tolerates Alt held" {
    var r = Router{};
    try r.addLeaderNode(.{ .id = 1, .parent_id = 0, .kind = .root });
    try r.addLeaderNode(.{ .id = 2, .parent_id = 1, .keycode = 17, .mods = 0, .kind = .prefix });
    try r.addLeaderNode(.{ .id = 3, .parent_id = 2, .keycode = 35, .mods = 0, .kind = .leaf, .action_id = 99 });
    try r.addAppRoute("dev.engstrand.KajPane", Mod.alt, 57, .leader, 0, 0, 1, 0);

    try std.testing.expectEqual(router_mod.Decision{ .leader_enter = 1 }, r.process("dev.engstrand.KajPane", Mod.alt, 57, true, false));
    try std.testing.expectEqual(router_mod.Decision.swallow, r.process("dev.engstrand.KajPane", Mod.shift, Key.lshift, true, false));
    try std.testing.expectEqual(@as(?u16, 1), r.active_leader);
    try std.testing.expectEqual(router_mod.Decision{ .leader_enter = 2 }, r.process("dev.engstrand.KajPane", Mod.alt, 17, true, false));
    try std.testing.expectEqual(router_mod.Decision{ .leader_fire = 99 }, r.process("dev.engstrand.KajPane", 0, 35, true, false));
    try std.testing.expectEqual(@as(?u16, null), r.active_leader);
}

test "app-scoped remap in chrome vs passthrough elsewhere" {
    var r = Router{};
    try r.addAppRoute("google-chrome", Mod.ctrl, 38, .remap, Mod.ctrl | Mod.shift, 35, 0, 0);
    try std.testing.expectEqual(
        router_mod.Decision{ .remap_send = .{ .mods = Mod.ctrl | Mod.shift, .keycode = 35 } },
        r.process("google-chrome", Mod.ctrl, 38, true, false),
    );
    try std.testing.expectEqual(router_mod.Decision.forward, r.process("dev.engstrand.KajPane", Mod.ctrl, 38, true, false));
}

test "escape hatch bypasses overlay grab and session lock" {
    var r = Router{};
    r.overlay_grab = true;
    r.session_locked = true;
    try std.testing.expectEqual(router_mod.Decision{ .vt_switch = 2 }, r.process("", Mod.ctrl | Mod.alt, Key.f1 + 1, true, false));
    try std.testing.expectEqual(router_mod.Decision.emergency_exit, r.process("", Mod.ctrl | Mod.alt | Mod.shift, Key.backspace, true, false));
}

test "scene atomic configure-serial barrier holds visual swap until all clients ack" {
    var sc = scene_mod.Scene{};
    const w_old = [_]scene_mod.PlacedWindow{.{ .win_id = 1, .x = 9, .y = 9, .w = 1582, .h = 982 }};
    sc.stageLayout(&w_old, &.{}, 100);
    try std.testing.expectEqual(@as(usize, 1), sc.active_len);

    const w_new = [_]scene_mod.PlacedWindow{
        .{ .win_id = 1, .x = 9, .y = 9, .w = 788, .h = 982 },
        .{ .win_id = 2, .x = 802, .y = 9, .w = 789, .h = 982 },
    };
    const barriers = [_]scene_mod.BarrierEntry{
        .{ .win_id = 1, .serial = 10 },
        .{ .win_id = 2, .serial = 11 },
    };
    sc.stageLayout(&w_new, &barriers, 200);
    // Still shows old layout while waiting!
    try std.testing.expectEqual(@as(usize, 1), sc.active_len);
    try std.testing.expect(!sc.onClientCommit(1, 10));
    try std.testing.expectEqual(@as(usize, 1), sc.active_len);
    // Second ack triggers atomic swap!
    try std.testing.expect(sc.onClientCommit(2, 11));
    try std.testing.expectEqual(@as(usize, 2), sc.active_len);
    try std.testing.expectEqual(@as(u64, 1), sc.perf.barriers_committed);
    try std.testing.expectEqual(@as(u64, 0), sc.perf.barriers_timed_out);
}

test "a resize glides from where the window was drawn to its new slot, easing out" {
    var sc = scene_mod.Scene{};
    sc.motion_ms = 150;
    const w_old = [_]scene_mod.PlacedWindow{.{ .win_id = 1, .x = 9, .y = 9, .w = 1582, .h = 982 }};
    sc.stageLayout(&w_old, &.{}, 100);
    // The first layout has nothing to glide from.
    try std.testing.expect(!sc.moving);
    try std.testing.expectEqual(@as(f32, 1582), sc.active_wins[0].draw.w);

    const w_new = [_]scene_mod.PlacedWindow{
        .{ .win_id = 1, .x = 9, .y = 9, .w = 788, .h = 982 },
        .{ .win_id = 2, .x = 802, .y = 9, .w = 789, .h = 982 },
    };
    sc.stageLayout(&w_new, &.{.{ .win_id = 1, .serial = 10 }}, 200);
    // Nothing moves while the layout waits for its clients.
    try std.testing.expect(!sc.moving);
    try std.testing.expect(sc.onClientCommit(1, 10));
    try std.testing.expect(sc.moving);
    // The slot is the new one at once (input, configures); only the drawing glides.
    try std.testing.expectEqual(@as(i32, 788), sc.active_wins[0].w);
    try std.testing.expect(sc.tickMotion(1000));
    try std.testing.expectEqual(@as(f32, 1582), sc.active_wins[0].draw.w);
    // A new window shows in its slot at once.
    try std.testing.expectEqual(@as(f32, 789), sc.active_wins[1].draw.w);
    try std.testing.expect(sc.directScanoutCandidate(1600, 1000) == null);
    // Ease-out: past half the distance at half the time.
    try std.testing.expect(sc.tickMotion(1075));
    const mid = sc.active_wins[0].draw.w;
    try std.testing.expect(mid < 1582 - (1582 - 788) / 2 and mid > 788);
    // A new layout mid-glide starts from where the window is drawn now.
    const w_back = [_]scene_mod.PlacedWindow{.{ .win_id = 1, .x = 9, .y = 9, .w = 1582, .h = 982 }};
    sc.stageLayout(&w_back, &.{}, 1080);
    try std.testing.expectEqual(mid, sc.active_wins[0].from.w);
    try std.testing.expect(sc.tickMotion(2000));
    try std.testing.expect(!sc.tickMotion(2150));
    try std.testing.expectEqual(@as(f32, 1582), sc.active_wins[0].draw.w);
    try std.testing.expect(!sc.moving);

    // :resize-ms 0 (reduced motion) shows every layout at once.
    sc.motion_ms = 0;
    sc.stageLayout(&w_new, &.{}, 3000);
    try std.testing.expect(!sc.moving);
    try std.testing.expectEqual(@as(f32, 788), sc.active_wins[0].draw.w);
}

const motion_mod = @import("render/ui_motion.zig");

test "the tab spring goes a little past its end and settles there (T440)" {
    try std.testing.expectEqual(@as(f32, 0), motion_mod.spring(0));
    try std.testing.expectEqual(@as(f32, 1), motion_mod.spring(1));
    var peak: f32 = 0;
    var i: usize = 0;
    while (i <= 100) : (i += 1) peak = @max(peak, motion_mod.spring(@as(f32, @floatFromInt(i)) / 100));
    // A bubble: over by a few percent, never a wobble.
    try std.testing.expect(peak > 1.02 and peak < 1.09);
    try std.testing.expect(@abs(motion_mod.spring(0.95) - 1) < 0.01);
}

test "frame facts: every overrun frame is reported, other frames at most once a second, and no stretch of frames goes a second unreported" {
    const frame_facts = @import("hal/frame_facts.zig");
    const cfg = TestCfg.init("frame-facts", "SEGEL_FRAME_FACTS_SEED", 0x685, "SEGEL_FRAME_FACTS_CASES", 300);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const rnd = prng.random();
    const period = frame_facts.sample_period_us;
    // Reach: overruns, frames exactly at the budget, stalls past a second, and quiet frames held back.
    var misses: usize = 0;
    var at_budget: usize = 0;
    var stalls: usize = 0;
    var held: usize = 0;
    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        const budget = frame_facts.budgetUs(([_]u32{ 0, 30, 60, 120, 144 })[rnd.uintLessThan(usize, 5)]);
        // Swarm: per case, how often frames overrun and how often the loop stalls.
        const miss_pct = ([_]u32{ 0, 2, 20, 90 })[rnd.uintLessThan(usize, 4)];
        const stall_pct = ([_]u32{ 0, 1, 10 })[rnd.uintLessThan(usize, 3)];
        var s = frame_facts.FrameSampler{};
        var now: i64 = rnd.intRangeAtMost(i64, 0, 5 * period);
        var last_report: ?i64 = null;
        var last_quiet_report: ?i64 = null;
        const n = ([_]usize{ 1, 10, 200, 3000 })[rnd.uintLessThan(usize, 4)];
        for (0..n) |_| {
            const gap: i64 = if (rnd.uintLessThan(u32, 100) < stall_pct)
                rnd.intRangeAtMost(i64, period - 1, 3 * period)
            else
                rnd.intRangeAtMost(i64, 0, @as(i64, budget) * 2);
            now += gap;
            const draw: u32 = if (rnd.uintLessThan(u32, 100) < miss_pct)
                budget + ([_]u32{ 1, 2, budget, 100_000 })[rnd.uintLessThan(usize, 4)]
            else
                ([_]u32{ 0, 1, budget - 1, budget, rnd.uintAtMost(u32, budget) })[rnd.uintLessThan(usize, 5)];
            if (draw == budget) at_budget += 1;
            const out = s.observe(now, draw, budget);
            if (draw > budget) {
                misses += 1;
                const got = out orelse return error.MissNotReported;
                try std.testing.expect(got.miss);
                try std.testing.expectEqual(draw, got.draw_us);
            } else if (out) |got| {
                try std.testing.expect(!got.miss);
                try std.testing.expectEqual(draw, got.draw_us);
                // Rate bound: quiet reports come at least a second apart.
                if (last_quiet_report) |t| try std.testing.expect(now - t >= period);
                last_quiet_report = now;
            } else held += 1;
            // Liveness: a frame a second or more after the last report is reported.
            if (last_report) |t| {
                if (now - t >= period) {
                    stalls += 1;
                    try std.testing.expect(out != null);
                }
            } else try std.testing.expect(out != null);
            if (out != null) last_report = now;
        }
    }
    try std.testing.expect(misses > 0 and at_budget > 0 and stalls > 0 and held > 0);
}

test "present clock: each flip reports its frame's latency from the earliest damage it carries, once, and never for a commit without damage" {
    const frame_facts = @import("hal/frame_facts.zig");
    const cfg = TestCfg.init("present-clock", "SEGEL_PRESENT_CLOCK_SEED", 0x681, "SEGEL_PRESENT_CLOCK_CASES", 300);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const rnd = prng.random();
    // Reach: damage held over a busy flip, several damages in one frame, an undamaged commit, a reported latency.
    var held_over_flip: usize = 0;
    var merged: usize = 0;
    var undamaged: usize = 0;
    var reported: usize = 0;
    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        // Swarm: per case, how often steps see damage, commit and flip.
        const damage_pct = ([_]u32{ 5, 50, 100 })[rnd.uintLessThan(usize, 3)];
        const commit_pct = ([_]u32{ 10, 60, 100 })[rnd.uintLessThan(usize, 3)];
        const flip_pct = ([_]u32{ 20, 90 })[rnd.uintLessThan(usize, 2)];
        var clock = frame_facts.PresentClock{};
        var now: u64 = rnd.intRangeAtMost(u64, 1, 1 << 40);
        // The model: every damage time since the last commit, and the earliest one the flip in flight carries.
        var damages: [64]u64 = undefined;
        var n_dmg: usize = 0;
        var carried: ?u64 = null;
        var flip_busy = false;
        const steps = ([_]usize{ 1, 20, 500 })[rnd.uintLessThan(usize, 3)];
        for (0..steps) |_| {
            now += ([_]u64{ 0, 1, 999, 1000, rnd.uintAtMost(u64, 20_000_000), rnd.uintAtMost(u64, 5_000_000_000) })[rnd.uintLessThan(usize, 6)];
            if (rnd.uintLessThan(u32, 100) < damage_pct and n_dmg < damages.len) {
                if (flip_busy) held_over_flip += 1;
                damages[n_dmg] = now;
                n_dmg += 1;
                clock.damaged(now);
            }
            if (!flip_busy and rnd.uintLessThan(u32, 100) < commit_pct) {
                clock.committed();
                if (n_dmg > 1) merged += 1;
                if (n_dmg == 0) undamaged += 1;
                carried = if (n_dmg == 0) null else std.mem.min(u64, damages[0..n_dmg]);
                n_dmg = 0;
                flip_busy = true;
            } else if (flip_busy and rnd.uintLessThan(u32, 100) < flip_pct) {
                const got = clock.presented(now);
                if (carried) |t| {
                    reported += 1;
                    const want: u32 = @intCast(@min((now - t) / 1000, std.math.maxInt(u32)));
                    try std.testing.expectEqual(@as(?u32, want), got);
                } else try std.testing.expectEqual(@as(?u32, null), got);
                // One report per commit: a second flip without a commit reports nothing.
                try std.testing.expectEqual(@as(?u32, null), clock.presented(now));
                carried = null;
                flip_busy = false;
            }
        }
    }
    try std.testing.expect(held_over_flip > 0 and merged > 0 and undamaged > 0 and reported > 0);
}

/// What the drop-down property saw, so a run that never reached a case fails.
const DropReach = struct {
    downs_settled: usize = 0,
    ups_settled: usize = 0,
    reversed_mid_slide: usize = 0,
    overshoot_seen: usize = 0,
    at_once: usize = 0,
    others_beside: usize = 0,
};

test "the drop-down springs from above the screen to its top-half slot and back, turning mid-slide without a jump" {
    const cfg = TestCfg.init("drop-down", "SEGEL_DROP_SEED", 0x641, "SEGEL_DROP_CASES", 300);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const rnd = prng.random();
    var reach = DropReach{};

    // The curve's endpoints: FROM at t = 0, TARGET from t = 1 on, for any start.
    for (0..200) |_| {
        const from = rnd.float(f32) * 1.2 - 0.1;
        const target: f32 = if (rnd.boolean()) 1 else 0;
        try std.testing.expectEqual(from, scene_mod.dropProgress(from, target, 0));
        try std.testing.expect(@abs(scene_mod.dropProgress(from, target, 1) - target) < 1e-5);
    }

    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        var sc = scene_mod.Scene{};
        sc.motion_ms = 0;
        // The output and the drop-down's slot on it: top-aligned, half its height.
        const vw: i32 = rnd.intRangeAtMost(i32, 320, 2560);
        const vh: i32 = rnd.intRangeAtMost(i32, 240, 1600);
        const slot = scene_mod.PlacedWindow{ .win_id = 77, .x = 9, .y = 0, .w = vw - 18, .h = @divTrunc(vh, 2), .floating = true };
        const sf = scene_mod.FRect{ .x = 9, .y = 0, .w = @floatFromInt(vw - 18), .h = @floatFromInt(@divTrunc(vh, 2)) };
        const reduce = rnd.uintLessThan(u8, 6) == 0;
        sc.drop_ms = if (reduce) 0 else rnd.intRangeAtMost(u32, 120, 600);
        const others = rnd.uintLessThan(usize, 3);
        var now: i64 = 1000;
        var down = false;
        var slide_end: i64 = 0;
        var shown_any = false;
        for (0..rnd.intRangeAtMost(usize, 2, 14)) |_| {
            const before_k = sc.drop_k;
            const was_moving = sc.dropping;
            // Toggle (down <-> up) or just let time pass.
            if (!shown_any or rnd.boolean()) {
                down = if (!shown_any) true else !down;
                shown_any = true;
                var wins: [4]scene_mod.PlacedWindow = undefined;
                for (0..others) |i| wins[i] = .{ .win_id = 1 + i, .x = 9, .y = 9, .w = vw - 18, .h = vh - 18 };
                wins[others] = slot;
                wins[others].drop = if (down) scene_mod.drop_down else scene_mod.drop_up;
                sc.stageLayout(wins[0 .. others + 1], &.{}, now);
                if (others > 0) reach.others_beside += 1;
                const dw = sc.active_wins[others].draw;
                // A toggle starts from where the drop-down is drawn: no jump
                // (unless the slide takes no time at all).
                if (sc.drop_ms > 0) try std.testing.expectEqual(scene_mod.dropRect(sf, before_k).y, dw.y);
                if (was_moving) reach.reversed_mid_slide += 1;
                if (sc.drop_ms == 0) {
                    reach.at_once += 1;
                    try std.testing.expect(!sc.dropping);
                    try std.testing.expectEqual(scene_mod.dropRect(sf, if (down) 1 else 0).y, dw.y);
                }
                // The first frame after the toggle begins the slide where it was.
                _ = sc.tickMotion(now);
                if (sc.drop_ms > 0) try std.testing.expectEqual(scene_mod.dropRect(sf, before_k).y, sc.active_wins[others].draw.y);
                slide_end = now + sc.drop_ms;
            }
            now += rnd.intRangeAtMost(i64, 1, 450);
            const moving = sc.tickMotion(now);
            try std.testing.expect(!moving or sc.directScanoutCandidate(vw, vh) == null);
            const w = sc.active_wins[others];
            // Same size and column always; only its height on screen moves.
            try std.testing.expectEqual(sf.x, w.draw.x);
            try std.testing.expectEqual(sf.w, w.draw.w);
            try std.testing.expectEqual(sf.h, w.draw.h);
            // Never further than a bubble past either end.
            const span = sf.y + sf.h;
            try std.testing.expect(w.draw.y <= sf.y + 0.09 * span and w.draw.y >= -sf.h - 0.09 * span);
            if (w.draw.y > sf.y + 0.5) reach.overshoot_seen += 1;
            for (sc.active_wins[0..others]) |o| try std.testing.expectEqual(@as(f32, @floatFromInt(o.y)), o.draw.y);
            if (now >= slide_end) {
                try std.testing.expect(!moving);
                if (down) {
                    try std.testing.expectEqual(sf, w.draw);
                    reach.downs_settled += 1;
                } else {
                    // Out of sight: its bottom on the screen's top edge.
                    try std.testing.expectEqual(@as(f32, 0), w.draw.y + w.draw.h);
                    reach.ups_settled += 1;
                }
            }
        }
    }
    inline for (@typeInfo(DropReach).@"struct".field_names) |name| {
        if (@field(reach, name) == 0) {
            std.debug.print("drop-down reach: never {s}\n", .{name});
            return error.ReachMissed;
        }
    }
}

var motion_tree: ui_mod.UiTree = .{};

/// TREE holding one pill per (id, x, w): a quad and a label run each.
fn setPills(tree: *ui_mod.UiTree, ps: []const [3]f32) void {
    tree.reset();
    for (ps) |p| {
        const id: u32 = @intFromFloat(p[0]);
        tree.quads[tree.quads_len] = .{ .x = p[1], .y = 0, .w = p[2], .h = 18, .radius = 9, .border_w = 0, .fill = .{ .a = 1 }, .border = .{}, .shadow_sigma = 0, .blur = true };
        tree.runs[tree.runs_len] = .{ .x = p[1] + 9, .y = 0, .w = p[2] - 18, .h = 18, .text_off = 0, .text_len = 0, .font_size = 11, .color = .{ .a = 1 }, .align_h = .center, .bold = true };
        tree.groups[tree.groups_len] = .{ .id = id, .x = p[1], .y = 0, .w = p[2], .h = 18, .q0 = tree.quads_len, .q1 = tree.quads_len + 1, .r0 = tree.runs_len, .r1 = tree.runs_len + 1 };
        tree.quads_len += 1;
        tree.runs_len += 1;
        tree.groups_len += 1;
    }
}

test "tab pills spring to their new places, a new one grows in, a closed one shrinks out (T440)" {
    var m = motion_mod.UiMotion{ .ms = 200 };
    const t = &motion_tree;
    setPills(t, &.{ .{ 1, 0, 297 }, .{ 2, 303, 297 }, .{ 3, 606, 297 } });
    m.capture(t);
    m.start(t);
    try std.testing.expect(!m.active());
    // Tab 2 closes: 1 and 3 grow, 3 moves left.
    m.capture(t);
    setPills(t, &.{ .{ 1, 0, 447 }, .{ 3, 453, 447 } });
    m.start(t);
    try std.testing.expect(m.active());
    // The first frame still shows them where they were, and under them
    // tab 2's ghost (drawn first).
    try std.testing.expectEqual(@as(usize, 3), t.quads_len);
    try std.testing.expectEqual(@as(f32, 297), t.quads[1].w);
    try std.testing.expectEqual(@as(f32, 606), t.quads[2].x);
    try std.testing.expectEqual(@as(f32, 303), t.quads[0].x);
    _ = m.apply(t, 1000);
    _ = m.apply(t, 1080);
    try std.testing.expect(t.quads[1].w > 297 and t.quads[2].x < 606);
    // The ghost is smaller than it was, at the same centre.
    try std.testing.expect(t.quads[0].w < 297 and @abs(t.quads[0].x + t.quads[0].w / 2 - 451.5) < 0.5);
    // The label stays centred on its pill.
    try std.testing.expect(@abs(t.runs[1].x + t.runs[1].w / 2 - (t.quads[2].x + t.quads[2].w / 2)) < 0.5);
    _ = m.apply(t, 1200);
    try std.testing.expect(!m.active());
    try std.testing.expectEqual(@as(usize, 2), t.quads_len);
    try std.testing.expectEqual(@as(f32, 447), t.quads[0].w);
    try std.testing.expectEqual(@as(f32, 453), t.quads[1].x);
    // A new tab grows from a small round pill at its centre.
    m.capture(t);
    setPills(t, &.{ .{ 1, 0, 297 }, .{ 3, 303, 297 }, .{ 4, 606, 297 } });
    m.start(t);
    try std.testing.expectEqual(@as(f32, 9), t.quads[2].w);
    // Its label waits: a 9 px pill has no room for it.
    try std.testing.expectEqual(@as(f32, 0), t.runs[2].w);
    try std.testing.expectEqual(@as(f32, 0), t.runs[2].color.a);
    _ = m.apply(t, 2000);
    _ = m.apply(t, 2200);
    try std.testing.expectEqual(@as(f32, 297), t.quads[2].w);
    try std.testing.expect(!m.active());
}

var motion_tree_b: ui_mod.UiTree = .{};
var motion_tree_c: ui_mod.UiTree = .{};

test "tab pills ease through the ui-motion HotSlot: a swapped-in ease moves them, a faulting one is the static ease in the same frame (T693)" {
    // Promise: UiMotion.apply, the frame path, takes its ease from the
    // ui-motion slot. Three bars see the same tab changes and frames: A with
    // the static ease, B with a swapped-in ease that jumps (always 1), C with
    // a swapped-in ease that panics or segfaults on a drawn kind. B's pills
    // sit on their new places from the first frame (static would still show
    // the old ones); C's frames equal A's, its slot rolls back once.
    const hotswap = @import("hotswap.zig");
    const um = @import("render/ui_motion_malm.zig");
    const cfg = TestCfg.init("ui-motion-hotslot", "SEGEL_MOTION_SEED", 0x693e, "SEGEL_MOTION_CASES", 150);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const rnd = prng.random();
    hotswap.initDefaults();
    const slot = &hotswap.hot_slots[hotswap.slot_ui_motion];
    const saved = slot.*;
    defer slot.* = saved;
    const Eases = struct {
        fn jump(_: um.Kind, _: f32) callconv(.c) f32 {
            return 1;
        }
        fn panics(kind: um.Kind, t: f32) callconv(.c) f32 {
            if (kind != .exit) {
                const m = "planted ease trap";
                hotswap.malmHostTrapUnwind(m.ptr, m.len);
            }
            return um.ease(kind, t);
        }
        fn segv(kind: um.Kind, t: f32) callconv(.c) f32 {
            if (kind != .exit) {
                const bad: *volatile u8 = @ptrFromInt(0x10);
                bad.* = 1;
            }
            return um.ease(kind, t);
        }
    };
    var jump_vt = um.UiMotionVTable_default;
    jump_vt.ease = &Eases.jump;
    var fault_vts = [2]um.UiMotionVTable{ um.UiMotionVTable_default, um.UiMotionVTable_default };
    fault_vts[0].ease = &Eases.panics;
    fault_vts[1].ease = &Eases.segv;
    const Bar = struct {
        m: motion_mod.UiMotion = .{ .ms = 200 },
        t: *ui_mod.UiTree,
        vt: *const anyopaque,
        fn use(b: *@This(), s: *hotswap.HotSlot) void {
            s.active_vtable = b.vt;
            s.prev_vtable = s.static_vtable;
        }
    };
    var reach: [3]u32 = @splat(0); // jumped a moved pill, rolled back a panic, rolled back a SIGSEGV
    var case: usize = 0;
    while (case < cfg.cases) : (case += 1) {
        errdefer cfg.noteFail(case);
        const fault = rnd.uintLessThan(usize, 2);
        var a = Bar{ .t = &motion_tree, .vt = slot.static_vtable.? };
        var b = Bar{ .t = &motion_tree_b, .vt = @ptrCast(&jump_vt) };
        var c = Bar{ .t = &motion_tree_c, .vt = @ptrCast(&fault_vts[fault]) };
        const bars = [_]*Bar{ &a, &b, &c };
        // Before and after: 1..5 pills from ids 1..6, laid out left to right.
        var before: [5][3]f32 = undefined;
        var after: [5][3]f32 = undefined;
        const Layout = struct {
            fn draw(r: std.Random, out: *[5][3]f32) usize {
                var n: usize = 0;
                var x: f32 = 8;
                for (1..7) |id| {
                    if (n == out.len or r.uintLessThan(u8, 3) == 0) continue;
                    const w = 40 + r.float(f32) * 300;
                    out[n] = .{ @floatFromInt(id), x, w };
                    x += w + 6;
                    n += 1;
                }
                if (n == 0) {
                    out[0] = .{ 1, 8, 200 };
                    n = 1;
                }
                return n;
            }
        };
        const nb = Layout.draw(rnd, &before);
        const na = Layout.draw(rnd, &after);
        for (bars) |bar| {
            setPills(bar.t, before[0..nb]);
            bar.m.capture(bar.t);
            bar.m.start(bar.t);
            bar.m.capture(bar.t);
            setPills(bar.t, after[0..na]);
            bar.m.start(bar.t);
        }
        const rollbacks = slot.rollback_count;
        var now: i64 = 1000 + rnd.intRangeAtMost(i64, 0, 50);
        var frame: usize = 0;
        while (frame < 12 and a.m.active()) : (frame += 1) {
            var got: [3]?motion_mod.Rect = undefined;
            for (bars, 0..) |bar, i| {
                bar.use(slot);
                got[i] = bar.m.apply(bar.t, now);
            }
            if (frame == 0) {
                // B: every pill in the new bar is drawn where it goes.
                for (after[0..na], 0..) |p, g| {
                    const q = b.t.quads[b.t.groups[g].q0 + b.m.shift];
                    try std.testing.expectApproxEqAbs(p[1], q.x, 0.01);
                    try std.testing.expectApproxEqAbs(p[2], q.w, 0.01);
                    const qa = a.t.quads[a.t.groups[g].q0 + a.m.shift];
                    if (@abs(qa.x - p[1]) > 0.5 or @abs(qa.w - p[2]) > 0.5) reach[0] += 1;
                }
            }
            // C draws exactly what A draws.
            try std.testing.expectEqual(a.t.quads_len, c.t.quads_len);
            try std.testing.expectEqual(a.t.runs_len, c.t.runs_len);
            for (a.t.quads[0..a.t.quads_len], c.t.quads[0..c.t.quads_len]) |qa, qc| {
                try std.testing.expectEqual([4]f32{ qa.x, qa.y, qa.w, qa.h }, [4]f32{ qc.x, qc.y, qc.w, qc.h });
            }
            for (a.t.runs[0..a.t.runs_len], c.t.runs[0..c.t.runs_len]) |ra, rc| {
                try std.testing.expectEqual([5]f32{ ra.x, ra.y, ra.w, ra.h, ra.color.a }, [5]f32{ rc.x, rc.y, rc.w, rc.h, rc.color.a });
            }
            try std.testing.expectEqual(got[0], got[2]);
            now += rnd.intRangeAtMost(i64, 1, 40);
        }
        // Each faulting call rolls back; a frame never shows its garbage.
        if (slot.rollback_count > rollbacks) {
            reach[1 + fault] += 1;
            try std.testing.expectEqualStrings(if (fault == 0) "planted ease trap" else "SIGSEGV", slot.lastFaultSlice());
        }
    }
    for (reach, 0..) |n, i| {
        if (n == 0) std.debug.print("ui-motion hotslot: reach {d} never taken (seed {x})\n", .{ i, cfg.seed });
        try std.testing.expect(n > 0);
    }
}

test "tab pills do not move with :tab-ms 0 or when the bar is another (T440)" {
    var m = motion_mod.UiMotion{ .ms = 0 };
    const t = &motion_tree;
    setPills(t, &.{ .{ 1, 0, 297 }, .{ 2, 303, 297 } });
    m.capture(t);
    setPills(t, &.{ .{ 1, 0, 600 } });
    m.start(t);
    try std.testing.expect(!m.active());
    // Another workspace's bar: no pill in both, so it shows at once.
    m.ms = 200;
    m.capture(t);
    setPills(t, &.{ .{ 7, 0, 297 }, .{ 8, 303, 297 } });
    m.start(t);
    try std.testing.expect(!m.active());
}

test "sliding active tab indicator never leaks outside tab 1 (left) or last tab (right) and damage covers overshoot" {
    var m = motion_mod.UiMotion{ .ms = 200 };
    const t = &motion_tree;
    // Bar spans [8, 1590] with 4 tabs + sliding indicator (id=1) starting on tab 4 (x=1200, w=390)
    setPills(t, &.{ .{ 1, 1200, 390 }, .{ 101, 8, 390 }, .{ 102, 405, 390 }, .{ 103, 802, 390 }, .{ 104, 1200, 390 } });
    m.capture(t);
    m.start(t);

    // Move active indicator to tab 1 (x=8): at peak spring (t~0.42), unclamped x would be ~-56 px!
    m.capture(t);
    setPills(t, &.{ .{ 1, 8, 390 }, .{ 101, 8, 390 }, .{ 102, 405, 390 }, .{ 103, 802, 390 }, .{ 104, 1200, 390 } });
    m.start(t);
    try std.testing.expect(m.active());
    var ms: i64 = 1000;
    while (ms <= 1200) : (ms += 10) {
        _ = m.apply(t, ms);
        try std.testing.expect(t.quads[0].x >= 8.0);
        try std.testing.expect(t.quads[0].x + t.quads[0].w <= 1590.001);
    }
    try std.testing.expect(!m.active());

    // Move active indicator back to tab 4 (x=1200): must never leak right of 1590
    m.capture(t);
    setPills(t, &.{ .{ 1, 1200, 390 }, .{ 101, 8, 390 }, .{ 102, 405, 390 }, .{ 103, 802, 390 }, .{ 104, 1200, 390 } });
    m.start(t);
    ms = 2000;
    while (ms <= 2200) : (ms += 10) {
        _ = m.apply(t, ms);
        try std.testing.expect(t.quads[0].x >= 8.0);
        try std.testing.expect(t.quads[0].x + t.quads[0].w <= 1590.001);
    }

    // Move active indicator to middle tab 2 (x=405): spring bounces left of 405, and final damage must still cover peak min_x
    m.capture(t);
    setPills(t, &.{ .{ 1, 405, 390 }, .{ 101, 8, 390 }, .{ 102, 405, 390 }, .{ 103, 802, 390 }, .{ 104, 1200, 390 } });
    m.start(t);
    var min_x: f32 = 1e9;
    var final_bounds: ?motion_mod.Rect = null;
    ms = 3000;
    while (ms <= 3200) : (ms += 10) {
        if (m.apply(t, ms)) |b| final_bounds = b;
        min_x = @min(min_x, t.quads[0].x);
    }
    try std.testing.expect(min_x < 405.0);
    try std.testing.expect(final_bounds.?.x <= min_x + 0.01);
}

test "easeOut runs from 0 to 1, fast first" {
    try std.testing.expectEqual(@as(f32, 0), scene_mod.easeOut(0));
    try std.testing.expectEqual(@as(f32, 1), scene_mod.easeOut(1));
    try std.testing.expect(scene_mod.easeOut(0.5) > 0.8);
    try std.testing.expectEqual(@as(f32, 1), scene_mod.easeOut(2));
}

test "a restaged layout keeps waiting for windows that have not drawn their size" {
    var sc = scene_mod.Scene{};
    const w_old = [_]scene_mod.PlacedWindow{.{ .win_id = 1, .w = 1582, .h = 982 }};
    sc.stageLayout(&w_old, &.{}, 100);
    const w_new = [_]scene_mod.PlacedWindow{
        .{ .win_id = 1, .w = 788, .h = 982 },
        .{ .win_id = 2, .x = 802, .w = 789, .h = 982 },
    };
    sc.stageLayout(&w_new, &.{.{ .win_id = 1, .serial = 10 }}, 200);
    try std.testing.expect(sc.has_pending);
    // A title or focus change restages the same layout with no new waits:
    // the layout keeps waiting for window 1 instead of showing it stretched.
    sc.stageLayout(&w_new, &.{}, 210);
    try std.testing.expect(sc.has_pending);
    try std.testing.expectEqual(@as(usize, 1), sc.active_len);
    // The carried wait keeps its deadline (200 + timeout), not a fresh one.
    try std.testing.expect(!sc.checkBarrierTimeout(200 + sc.barrier_timeout_ms - 1));
    try std.testing.expect(sc.onClientCommit(1, 10));
    try std.testing.expectEqual(@as(usize, 2), sc.active_len);

    // A window that leaves the layout (another workspace) is not waited for.
    sc.stageLayout(&w_new, &.{.{ .win_id = 2, .serial = 11 }}, 300);
    try std.testing.expect(sc.has_pending);
    sc.stageLayout(&w_old, &.{}, 310);
    try std.testing.expect(!sc.has_pending);
    try std.testing.expectEqual(@as(usize, 1), sc.active_len);
}

test "a buffer is placed by its window geometry, clipped to its slot, never stretched" {
    // Exact: drawn in the slot.
    const a = scene_mod.placeBuffer(800, 600, 0, 0, 800, 600, 800, 600, 16, 16, 1280, 960, 1.6);
    try std.testing.expect(!a.clip);
    try std.testing.expectEqual(@as(f32, 1280), a.w);
    // A GTK window with a 20 px shadow: geometry at (20,20), buffer 40 px larger.
    // Its geometry's corner lands on the slot's corner, at its own size, clipped.
    const b = scene_mod.placeBuffer(840, 640, 20, 20, 800, 600, 800, 600, 16, 16, 1280, 960, 1.6);
    try std.testing.expect(b.clip and !b.backdrop);
    try std.testing.expectEqual(@as(f32, 16 - 32), b.x);
    try std.testing.expectEqual(@as(f32, 16 - 32), b.y);
    try std.testing.expectEqual(@as(f32, 1344), b.w);
    // Not drawn its new, larger size yet: own size, with the backdrop beside it.
    const c2 = scene_mod.placeBuffer(400, 600, 0, 0, 0, 0, 800, 600, 0, 0, 1280, 960, 1.6);
    try std.testing.expect(c2.clip and c2.backdrop);
    try std.testing.expectEqual(@as(f32, 640), c2.w);
}

test "a popup (menu) is placed from its window's buffer origin, at its own size, unclipped" {
    // A GTK window with a 20 px shadow (buffer origin 32 px physical above and
    // left of its slot at 16,16): its menu at 300,200 in buffer coords.
    const b = scene_mod.placeBuffer(840, 640, 20, 20, 800, 600, 800, 600, 16, 16, 1280, 960, 1.6);
    const m = scene_mod.popupRect(b.x, b.y, 300, 200, 200, 120, 1.6);
    try std.testing.expectEqual(@as(f32, -16 + 480), m.x);
    try std.testing.expectEqual(@as(f32, -16 + 320), m.y);
    try std.testing.expectEqual(@as(f32, 320), m.w);
    try std.testing.expectEqual(@as(f32, 192), m.h);
    // A menu hanging past the window's right edge keeps its full size.
    const e = scene_mod.popupRect(16, 16, 750, 10, 200, 120, 1.6);
    try std.testing.expect(e.x + e.w > 16 + 1280);
    try std.testing.expectEqual(@as(f32, 320), e.w);
}

test "a client's viewport source box picks its texture coordinates" {
    // Chrome at 1582x982 logical, 1.6: buffer 2532x1572, source 2531x1571.
    const uv = scene_mod.sourceUv(0, 0, 2531, 1571, 2532, 1572);
    try std.testing.expectApproxEqAbs(@as(f32, 2531.0 / 2532.0), uv[2], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1571.0 / 1572.0), uv[3], 1e-6);
    try std.testing.expectEqual(@as(f32, 0), uv[0]);
    // An offset crop starts where it says.
    const off = scene_mod.sourceUv(10, 20, 100, 50, 200, 100);
    try std.testing.expectEqual([4]f32{ 0.05, 0.2, 0.5, 0.5 }, off);
    // No buffer or no box: the whole texture.
    try std.testing.expectEqual([4]f32{ 0, 0, 1, 1 }, scene_mod.sourceUv(0, 0, 0, 0, 0, 0));
}

test "a layer surface sits where zwlr-layer-shell says: at an anchored side's margin, centred otherwise, stretched at size 0" {
    const wl_server = @import("native/wl_server.zig");
    const cfg = TestCfg.init("layer-box", "SEGEL_LAYER_SEED", 0x653, "SEGEL_LAYER_CASES", 2000);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const rnd = prng.random();
    // Per axis, how often each placement came up: low side, high side, centred, stretched.
    var reach = [4]usize{ 0, 0, 0, 0 };
    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        const out = [2]f32{ @floatFromInt(rnd.intRangeAtMost(u32, 320, 3840)), @floatFromInt(rnd.intRangeAtMost(u32, 240, 2400)) };
        const ls: wl_server.LayerSurface = .{
            .used = true,
            .anchor = rnd.int(u4),
            .width = if (rnd.uintLessThan(u8, 4) == 0) 0 else rnd.intRangeAtMost(u32, 1, 400),
            .height = if (rnd.uintLessThan(u8, 4) == 0) 0 else rnd.intRangeAtMost(u32, 1, 400),
            .margin_top = rnd.intRangeAtMost(i32, -20, 120),
            .margin_right = rnd.intRangeAtMost(i32, -20, 120),
            .margin_bottom = rnd.intRangeAtMost(i32, -20, 120),
            .margin_left = rnd.intRangeAtMost(i32, -20, 120),
        };
        const b = wl_server.layerBox(ls, out[0], out[1]);
        // The two axes: anchors low/high, size, margins low/high, extent; box start and size.
        const axes = [2]struct { lo: bool, hi: bool, size: u32, m_lo: i32, m_hi: i32, extent: f32, at: f32, len: f32 }{
            .{ .lo = ls.anchor & 4 != 0, .hi = ls.anchor & 8 != 0, .size = ls.width, .m_lo = ls.margin_left, .m_hi = ls.margin_right, .extent = out[0], .at = b[0], .len = b[2] },
            .{ .lo = ls.anchor & 1 != 0, .hi = ls.anchor & 2 != 0, .size = ls.height, .m_lo = ls.margin_top, .m_hi = ls.margin_bottom, .extent = out[1], .at = b[1], .len = b[3] },
        };
        for (axes) |a| {
            const m_lo: f32 = @floatFromInt(a.m_lo);
            const m_hi: f32 = @floatFromInt(a.m_hi);
            if (a.size == 0) {
                // Size 0: the client asks to span the axis between its margins.
                reach[3] += 1;
                try std.testing.expectEqual(m_lo, a.at);
                try std.testing.expectEqual(@max(a.extent - m_lo - m_hi, 0), a.len);
                continue;
            }
            try std.testing.expectEqual(@as(f32, @floatFromInt(a.size)), a.len);
            if (a.lo and !a.hi) {
                reach[0] += 1;
                try std.testing.expectEqual(m_lo, a.at);
            } else if (a.hi and !a.lo) {
                reach[1] += 1;
                try std.testing.expectApproxEqAbs(a.extent - m_hi, a.at + a.len, 1e-3);
            } else {
                reach[2] += 1;
                try std.testing.expectApproxEqAbs(a.extent / 2, a.at + a.len / 2, 1e-3);
            }
        }
    }
    for (reach) |n| try std.testing.expect(n * 20 > cfg.cases);
}

test "layer surfaces' exclusive zones take their zone plus margin off their edge, and the rest place in what is left" {
    const wl_server = @import("native/wl_server.zig");
    const cfg = TestCfg.init("layer-zones", "SEGEL_LAYER_SEED", 0x662, "SEGEL_LAYER_CASES", 2000);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const rnd = prng.random();
    const t = wl_server.layer_anchor_top;
    const b = wl_server.layer_anchor_bottom;
    const l = wl_server.layer_anchor_left;
    const r = wl_server.layer_anchor_right;
    // Anchors that name an edge (its zone counts) and ones that do not.
    const edge_anchors = [_]struct { a: u32, e: usize }{
        .{ .a = t, .e = 0 },     .{ .a = t | l | r, .e = 0 }, .{ .a = r, .e = 1 },     .{ .a = r | t | b, .e = 1 },
        .{ .a = b, .e = 2 },     .{ .a = b | l | r, .e = 2 }, .{ .a = l, .e = 3 },     .{ .a = l | t | b, .e = 3 },
    };
    const other_anchors = [_]u32{ 0, t | b, l | r, t | l, b | r, t | b | l | r };
    // Edges a zone was reserved on; surfaces of zone -1, of zone 0 placed in
    // a shrunk area, and of a zone with no edge to take it from.
    var reach: [7]usize = @splat(0);
    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        // Big enough that no edge's zones run out of room (no clamping).
        const out = [2]f32{ @floatFromInt(rnd.intRangeAtMost(u32, 1800, 3840)), @floatFromInt(rnd.intRangeAtMost(u32, 1800, 2400)) };
        var layers: [wl_server.MAX_LAYER_SURFACES]wl_server.LayerSurface = @splat(.{});
        const n = rnd.intRangeAtMost(usize, 1, 4);
        var want = [4]f32{ 0, 0, 0, 0 };
        var edge_of: [wl_server.MAX_LAYER_SURFACES]?usize = @splat(null);
        for (layers[0..n], 0..) |*ls, i| {
            const on_edge = rnd.boolean();
            const ea = edge_anchors[rnd.uintLessThan(usize, edge_anchors.len)];
            ls.* = .{
                .used = true,
                .configured = rnd.uintLessThan(u8, 8) != 0,
                .layer = rnd.uintLessThan(u32, 4),
                .anchor = if (on_edge) ea.a else other_anchors[rnd.uintLessThan(usize, other_anchors.len)],
                .exclusive_zone = switch (rnd.uintLessThan(u8, 4)) {
                    0 => -1,
                    1 => 0,
                    else => rnd.intRangeAtMost(i32, 1, 150),
                },
                .width = rnd.intRangeAtMost(u32, 0, 300),
                .height = rnd.intRangeAtMost(u32, 0, 300),
                .margin_top = rnd.intRangeAtMost(i32, -20, 60),
                .margin_right = rnd.intRangeAtMost(i32, -20, 60),
                .margin_bottom = rnd.intRangeAtMost(i32, -20, 60),
                .margin_left = rnd.intRangeAtMost(i32, -20, 60),
            };
            if (!ls.configured or ls.exclusive_zone <= 0) continue;
            if (!on_edge) {
                reach[6] += 1;
                continue;
            }
            const margin = switch (ea.e) {
                0 => ls.margin_top,
                1 => ls.margin_right,
                2 => ls.margin_bottom,
                else => ls.margin_left,
            };
            want[ea.e] += @floatFromInt(@max(0, ls.exclusive_zone + margin));
            edge_of[i] = ea.e;
            if (ls.exclusive_zone + margin > 0) reach[ea.e] += 1;
        }
        const arr = wl_server.arrangeLayers(&layers, out[0], out[1]);
        try std.testing.expectEqual(want, arr.reserved(out[0], out[1]));
        const u = arr.usable;
        try std.testing.expectEqual([4]f32{ want[3], want[0], out[0] - want[1] - want[3], out[1] - want[0] - want[2] }, u);
        for (layers[0..n], 0..) |ls, i| {
            if (!ls.configured) {
                try std.testing.expect(arr.boxes[i] == null);
                continue;
            }
            const box = arr.boxes[i].?;
            if (ls.exclusive_zone < 0) {
                // -1: the whole output, bars or not.
                reach[4] += 1;
                try std.testing.expectEqual(wl_server.layerBox(ls, out[0], out[1]), box);
            } else if (ls.exclusive_zone == 0) {
                // 0: within what every zone left.
                if (want[0] + want[1] + want[2] + want[3] > 0) reach[5] += 1;
                const lb = wl_server.layerBox(ls, u[2], u[3]);
                try std.testing.expectEqual([4]f32{ u[0] + lb[0], u[1] + lb[1], lb[2], lb[3] }, box);
            } else if (edge_of[i] == null) {
                // A zone with no edge reserves nothing but still places in
                // what zones before it left: inside the output.
                try std.testing.expect(box[2] >= 0 and box[3] >= 0);
            }
        }
    }
    for (reach) |k| try std.testing.expect(k * 50 > cfg.cases);
}

test "the layer surface hit at a point is the one drawn on top there, of the layers asked" {
    const wl_server = @import("native/wl_server.zig");
    const cfg = TestCfg.init("layer-hit", "SEGEL_LAYER_SEED", 0x663, "SEGEL_LAYER_CASES", 4000);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const rnd = prng.random();
    const out = [2]f32{ 400, 300 };
    // Hits per layer, a miss, and a hit where a later slot of a lower layer
    // overlapped (draw order across layers, not slot order, decides).
    var reach: [6]usize = @splat(0);
    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        var layers: [wl_server.MAX_LAYER_SURFACES]wl_server.LayerSurface = @splat(.{});
        var sizes: [wl_server.MAX_LAYER_SURFACES]?[2]f32 = @splat(null);
        const n = rnd.intRangeAtMost(usize, 1, @min(6, wl_server.MAX_LAYER_SURFACES));
        for (layers[0..n], 0..) |*ls, i| {
            ls.* = .{
                .used = rnd.uintLessThan(u8, 10) != 0,
                .configured = rnd.uintLessThan(u8, 10) != 0,
                .layer = rnd.uintLessThan(u32, 4),
                .anchor = rnd.int(u4),
                .width = rnd.intRangeAtMost(u32, 1, 300),
                .height = rnd.intRangeAtMost(u32, 1, 250),
                .margin_top = rnd.intRangeAtMost(i32, 0, 40),
                .margin_left = rnd.intRangeAtMost(i32, 0, 40),
                .margin_right = rnd.intRangeAtMost(i32, 0, 40),
                .margin_bottom = rnd.intRangeAtMost(i32, 0, 40),
            };
            if (rnd.uintLessThan(u8, 8) != 0) sizes[i] = .{ @floatFromInt(ls.width), @floatFromInt(ls.height) };
        }
        const arr = wl_server.arrangeLayers(&layers, out[0], out[1]);
        // Integral points, so box edges (inclusive start, exclusive end) come up.
        const x: f32 = @floatFromInt(rnd.uintLessThan(u32, 400));
        const y: f32 = @floatFromInt(rnd.uintLessThan(u32, 300));
        // The oracle: walk the surfaces in the order addLayers draws them
        // (background and bottom together, then top, then overlay; slot
        // order within each) and keep the last one covering the point.
        const draws = [_][]const u32{ &.{ 0, 1 }, &.{2}, &.{3} };
        var top_hi: ?usize = null;
        var top_lo: ?usize = null;
        for (draws) |band| for (0..n) |i| {
            const ls = layers[i];
            if (std.mem.indexOfScalar(u32, band, ls.layer) == null) continue;
            const box = arr.boxes[i] orelse continue;
            const sz = sizes[i] orelse continue;
            if (x < box[0] or y < box[1] or x >= box[0] + sz[0] or y >= box[1] + sz[1]) continue;
            if (ls.layer >= 2) top_hi = i else top_lo = i;
        };
        const hi = wl_server.layerAt(&layers, arr, &sizes, x, y, &.{ 3, 2 });
        const lo = wl_server.layerAt(&layers, arr, &sizes, x, y, &.{1});
        try std.testing.expectEqual(top_hi, hi);
        try std.testing.expectEqual(top_lo, lo);
        if (hi) |i| reach[layers[i].layer] += 1;
        if (lo) |i| reach[layers[i].layer] += 1;
        if (hi == null and lo == null) reach[4] += 1;
        if (hi) |i| if (layers[i].layer == 3) for (i + 1..n) |j| {
            if (layers[j].layer == 2 and arr.boxes[j] != null and sizes[j] != null) {
                const bj = arr.boxes[j].?;
                const sj = sizes[j].?;
                if (x >= bj[0] and y >= bj[1] and x < bj[0] + sj[0] and y < bj[1] + sj[1]) reach[5] += 1;
            }
        };
    }
    for (reach) |k| try std.testing.expect(k * 200 > cfg.cases);
}

test "a layout that opens a window drops the waits and shows at once" {
    var sc = scene_mod.Scene{};
    const w_old = [_]scene_mod.PlacedWindow{.{ .win_id = 1, .w = 1582, .h = 982 }};
    sc.stageLayout(&w_old, &.{}, 100);
    const w_new = [_]scene_mod.PlacedWindow{
        .{ .win_id = 1, .w = 788, .h = 982 },
        .{ .win_id = 2, .x = 802, .w = 789, .h = 982 },
    };
    // A resize of window 1 alone would wait for it to draw.
    sc.stageLayout(&w_new, &.{.{ .win_id = 1, .serial = 10 }}, 200);
    try std.testing.expect(sc.has_pending);
    // Window 2 opening shows now, window 1 clipped until it redraws.
    sc.cancelPending();
    sc.stageLayout(&w_new, &.{}, 201);
    try std.testing.expect(!sc.has_pending);
    try std.testing.expectEqual(@as(usize, 2), sc.active_len);
    try std.testing.expect(!sc.onClientCommit(1, 10));
    try std.testing.expect(!sc.checkBarrierTimeout(10_000));
    try std.testing.expectEqual(@as(u64, 0), sc.perf.barriers_timed_out);
}

test "a layout waits as long as the timeout, then shows anyway" {
    var sc = scene_mod.Scene{};
    const w = [_]scene_mod.PlacedWindow{.{ .win_id = 1, .w = 788, .h = 982 }};
    sc.stageLayout(&w, &.{.{ .win_id = 1, .serial = 3 }}, 1000);
    try std.testing.expect(!sc.checkBarrierTimeout(1000 + limits.barrier_timeout_ms - 1));
    try std.testing.expect(sc.checkBarrierTimeout(1000 + limits.barrier_timeout_ms));
    try std.testing.expectEqual(@as(u64, 1), sc.perf.barriers_timed_out);
    // Long enough for Ghostty and Chrome, short enough to never feel stuck.
    try std.testing.expect(limits.barrier_timeout_ms >= 50 and limits.barrier_timeout_ms <= 200);
}

test "scene direct scanout gate activates only on single opaque fullscreen window without UI" {
    var sc = scene_mod.Scene{};
    const w_fs = [_]scene_mod.PlacedWindow{.{
        .win_id = 7,
        .x = 0,
        .y = 0,
        .w = 1600,
        .h = 1000,
        .radius = 0,
        .fullscreen = true,
        .opaque_surface = true,
    }};
    sc.stageLayout(&w_fs, &.{}, 100);
    try std.testing.expectEqual(@as(?u64, 7), sc.directScanoutCandidate(1600, 1000));
    try std.testing.expect(sc.isBackgroundOccluded(1600, 1000));

    // Adding any UI quad disables direct scanout cleanly.
    const root = try sc.ui_tree.addNode(-1, .{ .kind = .box, .w_spec = .fixed, .h_spec = .fixed, .w_val = 200, .h_val = 40, .bg = ui_mod.Color.parseHex("#1e1e2e", 0.9) });
    _ = root;
    sc.ui_tree.solve(1600, 1000);
    try std.testing.expectEqual(@as(?u64, null), sc.directScanoutCandidate(1600, 1000));
}

test "flexbox-lite UI layout and click hit testing" {
    var tree = ui_mod.UiTree{};
    const root = try tree.addNode(-1, .{
        .kind = .column,
        .w_spec = .fixed,
        .h_spec = .fixed,
        .w_val = 400,
        .h_val = 200,
        .pad_top = 10,
        .pad_left = 10,
        .pad_right = 10,
        .gap = 8,
    });
    _ = try tree.addNode(root, .{
        .kind = .row,
        .w_spec = .full,
        .h_spec = .fixed,
        .h_val = 30,
        .bg = ui_mod.Color.parseHex("#cba6f7", 1.0),
        .click_id = 30001,
    });
    _ = try tree.addNode(root, .{
        .kind = .row,
        .w_spec = .full,
        .h_spec = .fixed,
        .h_val = 30,
        .bg = ui_mod.Color.parseHex("#313244", 0.8),
        .click_id = 30002,
    });
    tree.solve(1600, 1000);
    try std.testing.expectEqual(@as(usize, 2), tree.quads_len);
    // First row: y = 10..40, x = 10..390
    try std.testing.expectEqual(@as(?u32, 30001), tree.hitTest(50, 20));
    // Second row: y = 48..78, x = 10..390
    try std.testing.expectEqual(@as(?u32, 30002), tree.hitTest(50, 60));
    try std.testing.expectEqual(@as(?u32, null), tree.hitTest(500, 60));
}

test "a text node never lays out wider than its parent gives it (tab pills)" {
    // Three fixed-width pills in a row, as segel.ui draws a tab bar; the
    // middle title measures far wider than its pill.
    var tree = ui_mod.UiTree{};
    const bar = try tree.addNode(-1, .{ .kind = .row, .w_spec = .fixed, .h_spec = .fixed, .w_val = 604, .h_val = 26, .gap = 2 });
    const titles = [_][]const u8{ "1 shell", "3 jj ● guix  24 off-trunk · @ +87440 -0 · 7 extra ws 漢字のタイトル", "4 agy" };
    var pills: [3]i16 = undefined;
    for (titles, 0..) |t, i| {
        pills[i] = try tree.addNode(bar, .{ .kind = .row, .w_spec = .fixed, .h_spec = .fixed, .w_val = 200, .h_val = 26, .pad_left = 8, .pad_right = 8, .align_items = .center });
        const s = tree.internText(t);
        _ = try tree.addNode(pills[i], .{ .kind = .text, .text_off = s.off, .text_len = s.len, .font_size = 11 });
    }
    tree.solve(1600, 1000);
    try std.testing.expectEqual(@as(usize, 3), tree.runs_len);
    for (tree.runs[0..tree.runs_len], pills) |run, pi| {
        const pill = tree.nodes[@intCast(pi)];
        try std.testing.expect(run.x >= pill.x + pill.pad_left);
        try std.testing.expect(run.x + run.w <= pill.x + pill.w - pill.pad_right + 0.001);
    }
    // A short title keeps its own width.
    try std.testing.expect(tree.runs[2].w < 184);
}

test "a run that does not fit its width ends in an ellipsis inside it" {
    // Glyphs 10 px wide: three fit 30 px whole.
    const ends = [_]f32{ 10, 20, 30, 40, 50 };
    const all = ui_mod.fitRun(ends[0..3], false, 30, 8);
    try std.testing.expectEqual(@as(usize, 3), all.n);
    try std.testing.expect(!all.ellipsis);
    // Five in 30 px: two and the 8 px ellipsis (28 <= 30), not three.
    const cut = ui_mod.fitRun(ends[0..], false, 30, 8);
    try std.testing.expectEqual(@as(usize, 2), cut.n);
    try std.testing.expect(cut.ellipsis);
    // Glyphs that fit but more follow (not laid out) still get the ellipsis.
    const more = ui_mod.fitRun(ends[0..3], true, 30, 8);
    try std.testing.expectEqual(@as(usize, 2), more.n);
    try std.testing.expect(more.ellipsis);
    // No room even for the ellipsis: nothing.
    const none = ui_mod.fitRun(ends[0..], false, 5, 8);
    try std.testing.expectEqual(@as(usize, 0), none.n);
    try std.testing.expect(!none.ellipsis);
}

// ---------------------------- IPC queues ----------------------------

const ring_mod = @import("ring.zig");
const ipc_mod = @import("bridge/ipc.zig");

test "event ring grows past its first size and keeps FIFO order" {
    const a = std.testing.allocator;
    var r = ring_mod.Ring(u32, 4, 64){};
    defer r.deinit(a);
    var i: u32 = 0;
    while (i < 3) : (i += 1) try std.testing.expect(r.push(i, a));
    try std.testing.expectEqual(@as(?u32, 0), r.pop());
    // Wrapped, then grown: 2 is at the head, 3..39 follow.
    i = 3;
    while (i < 40) : (i += 1) try std.testing.expect(r.push(i, a));
    i = 1;
    while (i < 40) : (i += 1) try std.testing.expectEqual(@as(?u32, i), r.pop());
    try std.testing.expectEqual(@as(?u32, null), r.pop());
    try std.testing.expectEqual(@as(u64, 0), r.dropped);
}

test "event ring at its max refuses and counts, never overwrites" {
    const a = std.testing.allocator;
    var r = ring_mod.Ring(u32, 2, 8){};
    defer r.deinit(a);
    var i: u32 = 0;
    while (i < 8) : (i += 1) try std.testing.expect(r.push(i, a));
    try std.testing.expect(!r.push(99, a));
    try std.testing.expectEqual(@as(u64, 1), r.dropped);
    i = 0;
    while (i < 8) : (i += 1) try std.testing.expectEqual(@as(?u32, i), r.pop());
}

/// An allocator whose nth allocation fails when bit n % 64 of `fails` is
/// set: two rings given two of these with the same bits run out of memory
/// at the same steps.
const FlakyAlloc = struct {
    child: std.mem.Allocator,
    fails: u64,
    n: u32 = 0,

    fn allocator(self: *FlakyAlloc) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *FlakyAlloc = @ptrCast(@alignCast(ctx));
        defer self.n +%= 1;
        if ((self.fails >> @intCast(self.n % 64)) & 1 == 1) return null;
        return self.child.rawAlloc(len, alignment, ra);
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *FlakyAlloc = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ra);
    }
};

/// What a differential ring case reached, so a run that never got there
/// fails instead of passing on nothing.
const RingReach = struct { grew: usize = 0, full: usize = 0, oom: usize = 0, wrapped: usize = 0, drained: usize = 0 };

/// One case: a policy drawn for it, then the same steps on the hand Zig
/// ring R and the Malm one M, compared after every step.
fn ringCase(comptime R: type, comptime M: type, comptime max: usize, rnd: std.Random, reach: *RingReach) !void {
    // Swarm: per case, how often to push (5..95%), how long (2..2000
    // steps), and whether allocations fail (half the cases: none; else
    // each of the first 64 with a chance of 1/8 to all).
    const push_pct = rnd.intRangeAtMost(u8, 5, 95);
    const steps: usize = switch (rnd.uintLessThan(u8, 3)) {
        0 => rnd.intRangeAtMost(usize, 2, 9),
        1 => rnd.intRangeAtMost(usize, 10, 200),
        else => rnd.intRangeAtMost(usize, 201, 2000),
    };
    const fails: u64 = switch (rnd.uintLessThan(u8, 4)) {
        0, 1 => 0,
        2 => rnd.int(u64) & rnd.int(u64) & rnd.int(u64),
        else => rnd.int(u64),
    };
    errdefer std.debug.print("ring case {s}: push {d}%, {d} steps, fails 0x{x}\n", .{ @typeName(M), push_pct, steps, fails });
    var fr = FlakyAlloc{ .child = std.testing.allocator, .fails = fails };
    var fm = FlakyAlloc{ .child = std.testing.allocator, .fails = fails };
    var r = R{};
    var m = M{};
    defer r.deinit(fr.allocator());
    defer m.deinit(fm.allocator());
    var next: u32 = 0;
    for (0..steps) |_| {
        if (rnd.uintLessThan(u8, 100) < push_pct) {
            const cap = r.items.len;
            const dropped = r.dropped;
            const want = r.push(next, fr.allocator());
            try std.testing.expectEqual(want, m.push(next, fm.allocator()));
            if (r.items.len > cap and cap > 0) reach.grew += 1;
            if (!want and cap == max) reach.full += 1;
            if (!want and cap < max) reach.oom += 1;
            if (want and r.head + r.count > r.items.len) reach.wrapped += 1;
            try std.testing.expectEqual(dropped + @intFromBool(!want), r.dropped);
            next += 1;
        } else {
            const had = r.count;
            try std.testing.expectEqual(r.pop(), m.pop());
            if (had == 1) reach.drained += 1;
        }
        try std.testing.expectEqual(r.count, m.count);
        try std.testing.expectEqual(r.items.len, m.items.len);
        try std.testing.expectEqual(r.dropped, m.dropped);
        try std.testing.expect(m.items.len <= max);
    }
    // what is left comes out in the same order
    while (r.pop()) |v| try std.testing.expectEqual(@as(?u32, v), m.pop());
    try std.testing.expectEqual(@as(?u32, null), m.pop());
}

test "Malm-generated Ring behaves as the hand-written Zig it replaced" {
    // Differential (T511): ring.malm against ring_ref.zig, the hand Zig
    // with its allocator made a parameter. Each instance below runs 300
    // cases of pushes and pops with allocations that fail at the same
    // steps on both sides; results, count, capacity and dropped agree after
    // every step, and the rest drains in the same order. The instances span
    // the limits: one slot, initial = max, doubling that lands on max
    // exactly and one that is cut short of 2x by max, and segel's own.
    const ref = @import("ring_ref.zig");
    const cfg = TestCfg.init("ring-diff", "SEGEL_RING_SEED", 0x7511, "SEGEL_RING_CASES", 300);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const rnd = prng.random();
    var reach = RingReach{};
    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        try ringCase(ref.Ring(u32, 1, 1), ring_mod.Ring(u32, 1, 1), 1, rnd, &reach);
        try ringCase(ref.Ring(u32, 3, 3), ring_mod.Ring(u32, 3, 3), 3, rnd, &reach);
        try ringCase(ref.Ring(u32, 2, 16), ring_mod.Ring(u32, 2, 16), 16, rnd, &reach);
        try ringCase(ref.Ring(u32, 3, 10), ring_mod.Ring(u32, 3, 10), 10, rnd, &reach);
        try ringCase(ref.Ring(u32, limits.event_queue_initial, limits.event_queue_max), ring_mod.Ring(u32, limits.event_queue_initial, limits.event_queue_max), limits.event_queue_max, rnd, &reach);
    }
    try std.testing.expect(reach.grew > 0);
    try std.testing.expect(reach.full > 0);
    try std.testing.expect(reach.oom > 0);
    try std.testing.expect(reach.wrapped > 0);
    try std.testing.expect(reach.drained > 0);
}

test "ipc output queue takes a message whole or not at all" {
    var o = ipc_mod.OutBuf{};
    defer o.deinit();
    try o.append2("abc", "\n", 8);
    try std.testing.expectError(error.Full, o.append("12345", 8));
    try std.testing.expectEqual(@as(usize, 4), o.pending());
    try o.append("1234", 8);
    try std.testing.expectEqualStrings("abc\n1234", o.data[o.head..o.tail]);
    // A reply far larger than a socket buffer is held, not cut.
    var big = ipc_mod.OutBuf{};
    defer big.deinit();
    const chunk: [4096]u8 = @splat('y');
    var k: usize = 0;
    while (k < 100) : (k += 1) try big.append(&chunk, 1 << 20);
    try std.testing.expectEqual(@as(usize, 409600), big.pending());
}

test "ipc reply tickets carry the slot generation" {
    const t = ipc_mod.ticket(31, 7);
    try std.testing.expectEqual(@as(u64, 31), t & 0xff);
    try std.testing.expectEqual(@as(u64, 7), t >> 8);
    try std.testing.expect(ipc_mod.ticket(31, 8) != t);
}

test "ipc server writes a large reply whole to a late reader" {
    var fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(usize, 0), std.os.linux.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &fds));
    defer sys.close(fds[1]);
    var srv = ipc_mod.IpcServer{};
    srv.clients[3] = .{ .fd = fds[0], .gen = 5, .pending_replies = 1, .eof = true };
    const n: usize = 600_000;
    const payload = try std.testing.allocator.alloc(u8, n);
    defer std.testing.allocator.free(payload);
    @memset(payload, 'y');
    srv.reply(ipc_mod.ticket(3, 4), payload); // a stale ticket: ignored
    try std.testing.expectEqual(@as(usize, 0), srv.clients[3].out.pending());
    srv.reply(ipc_mod.ticket(3, 5), payload);
    var got: usize = 0;
    var buf: [65536]u8 = undefined;
    var spins: usize = 0;
    while (spins < 10_000) : (spins += 1) {
        const r = std.posix.read(fds[1], &buf) catch |e| switch (e) {
            error.WouldBlock => {
                srv.drainClients(@as(u8, 0), struct {
                    fn h(_: u8, _: u64, _: []const u8) bool {
                        return true;
                    }
                }.h, 0);
                continue;
            },
            else => return e,
        };
        if (r == 0) break;
        got += r;
    }
    // Whole, newline-terminated, then closed (eof and nothing pending).
    try std.testing.expectEqual(n + 1, got);
    try std.testing.expectEqual(@as(std.posix.fd_t, -1), srv.clients[3].fd);
}

test "a reply to a client that hung up closes it, without a SIGPIPE" {
    // segel does not ignore SIGPIPE, so a plain write here would kill this
    // test process, as it killed segel when `segel ctl` left early.
    // The test runner ignores SIGPIPE; segel does not, so restore the default.
    const dfl = std.posix.Sigaction{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
    var old: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.PIPE, &dfl, &old);
    defer std.posix.sigaction(std.posix.SIG.PIPE, &old, null);
    var fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(usize, 0), std.os.linux.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &fds));
    sys.close(fds[1]);
    var srv = ipc_mod.IpcServer{};
    srv.clients[3] = .{ .fd = fds[0], .gen = 5, .pending_replies = 1 };
    srv.reply(ipc_mod.ticket(3, 5), "(+ 1 2) is 3");
    try std.testing.expectEqual(@as(std.posix.fd_t, -1), srv.clients[3].fd);
}

test "the wallpaper covers the panel at one scale, as Dusk's :fit :cover does" {
    // The person's 1672x941 (16:9) wallpaper on the 2560x1600 (16:10) panel.
    const r = scene_mod.coverRect(1672, 941, 2560, 1600);
    // One factor for both axes: the image keeps its shape.
    try std.testing.expectApproxEqAbs(@as(f32, 1672.0 / 941.0), r.w / r.h, 0.0001);
    // It covers the panel: the taller fit (1600 / 941) wins, the sides overflow.
    try std.testing.expectApproxEqAbs(@as(f32, 1600), r.h, 0.01);
    try std.testing.expect(r.w >= 2560);
    try std.testing.expectApproxEqAbs(@as(f32, 0), r.y, 0.01);
    // Centred: the overflow is split evenly.
    try std.testing.expectApproxEqAbs(@as(f32, 2560), 2 * r.x + r.w, 0.01);
    // A tall image overflows top and bottom instead.
    const t = scene_mod.coverRect(1000, 2000, 2560, 1600);
    try std.testing.expectApproxEqAbs(@as(f32, 2560), t.w, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 5120), t.h, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 1600), 2 * t.y + t.h, 0.01);
}

/// Coverage like JetBrains Mono plus Noto Color Emoji: ASCII, λ, ❤ and ★ in
/// the text face; emoji, ❤, digits and # in the emoji face.
const FakeFaces = struct {
    pub fn primaryHas(_: FakeFaces, cp: u21) bool {
        return cp < 0x80 or cp == 0x3BB or cp == 0x2764 or cp == 0x2605;
    }
    pub fn emojiHas(_: FakeFaces, cp: u21) bool {
        return cp >= 0x1F000 or cp == 0x2764 or cp == 0x200D or cp == 0xFE0F or cp == 0x20E3 or
            (cp >= '0' and cp <= '9') or cp == '#';
    }
};

fn segments(text: []const u8, out: [][]const u8) usize {
    const ctx = FakeFaces{};
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const cp = emoji_mod.peek(text, i);
        if (emoji_mod.startsEmoji(cp, emoji_mod.peek(text, i + len), ctx)) {
            const end = emoji_mod.segmentEnd(text, i, ctx);
            out[n] = text[i..end];
            n += 1;
            i = end;
        } else i += len;
    }
    return n;
}

test "emoji segments keep ZWJ sequences, skin tones, flags and keycaps whole" {
    var out: [8][]const u8 = undefined;
    // family (man ZWJ woman ZWJ girl), thumbs up with a skin tone, a flag,
    // a keycap 1, a red heart with VS16; λ, plain ❤ and ★ stay text.
    const text = "hi 👨\u{200D}👩\u{200D}👧 λ 👍🏽! 🇸🇪 1\u{FE0F}\u{20E3} ❤\u{FE0F} ❤ ★ 3";
    const n = segments(text, &out);
    try std.testing.expectEqual(@as(usize, 5), n);
    try std.testing.expectEqualStrings("👨\u{200D}👩\u{200D}👧", out[0]);
    try std.testing.expectEqualStrings("👍🏽", out[1]);
    try std.testing.expectEqualStrings("🇸🇪", out[2]);
    try std.testing.expectEqualStrings("1\u{FE0F}\u{20E3}", out[3]);
    try std.testing.expectEqualStrings("❤\u{FE0F}", out[4]);
}

test "adjacent emoji share a segment; text after them does not" {
    var out: [4][]const u8 = undefined;
    const n = segments("🎉🚀done", &out);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqualStrings("🎉🚀", out[0]);
}

test "touchpad tap: one finger left, two right, three middle (lrm); lmr swaps; off sends none" {
    const d: touchpad.Config = .{};
    try std.testing.expect(d.tap and d.tap_drag and d.dwt and d.drag_lock == .off);
    try std.testing.expectEqual(@as(?u32, touchpad.BTN_LEFT), d.tapButton(1));
    try std.testing.expectEqual(@as(?u32, touchpad.BTN_RIGHT), d.tapButton(2));
    try std.testing.expectEqual(@as(?u32, touchpad.BTN_MIDDLE), d.tapButton(3));
    try std.testing.expectEqual(@as(?u32, null), d.tapButton(4));
    const lmr: touchpad.Config = .{ .tap_button_map = .lmr };
    try std.testing.expectEqual(@as(?u32, touchpad.BTN_MIDDLE), lmr.tapButton(2));
    try std.testing.expectEqual(@as(?u32, touchpad.BTN_RIGHT), lmr.tapButton(3));
    const off: touchpad.Config = .{ .tap = false };
    try std.testing.expectEqual(@as(?u32, null), off.tapButton(1));
    try std.testing.expectEqual(@as(?u32, null), off.tapButton(2));
}

test "scene partial damage tracking and the glass backdrop it changes" {
    var sc = scene_mod.Scene{};
    sc.full_damage = false;
    sc.clearDamage();
    try std.testing.expect(!sc.isPartialDamage());

    // A floating glass element's live-blur box, physical px.
    const box = scene_mod.Rect{ .x = 160, .y = 160, .w = 320, .h = 160 };
    try std.testing.expect(!sc.backdropChanged(box, 7));

    // Damage outside the box leaves its blur valid.
    sc.addDamage(.{ .x = 0, .y = 0, .w = 50, .h = 50 });
    try std.testing.expect(sc.isPartialDamage());
    try std.testing.expect(!sc.backdropChanged(box, 7));

    // The cursor draws over everything: never a backdrop change.
    sc.addTopDamage(.{ .x = 200, .y = 200, .w = 24, .h = 24 });
    try std.testing.expect(!sc.backdropChanged(box, 7));

    // A glass window's own commit changes everyone's backdrop but its own.
    sc.addOwnDamage(7, .{ .x = 200, .y = 200, .w = 20, .h = 20 });
    try std.testing.expect(!sc.backdropChanged(box, 7));
    try std.testing.expect(sc.backdropChanged(box, 8));

    // Damage overlapping the box from anything else does.
    sc.addDamage(.{ .x = 300, .y = 300, .w = 20, .h = 20 });
    try std.testing.expect(sc.backdropChanged(box, 7));

    // Every own-damage slot taken: the rest counts as backdrop damage.
    sc.clearDamage();
    for (0..limits.own_damage_max) |i| sc.addOwnDamage(100 + i, .{ .x = 0, .y = 0, .w = 4, .h = 4 });
    sc.addOwnDamage(7, .{ .x = 200, .y = 200, .w = 20, .h = 20 });
    try std.testing.expect(sc.backdropChanged(box, 7));

    // Full damage overrides partial damage.
    sc.markFullDamage();
    try std.testing.expect(!sc.isPartialDamage());
    try std.testing.expect(sc.backdropChanged(box, 7));

    sc.perf.recordDamageKind(true);
    sc.perf.recordDamageKind(true);
    sc.perf.recordDamageKind(false);
    try std.testing.expectEqual(@as(u64, 2), sc.perf.partial_damage_frames);
    try std.testing.expectEqual(@as(u64, 1), sc.perf.full_damage_frames);
}

test "resetVisuals gives zeroed memory the look's defaults (the compositor lives in zeroed bytes)" {
    var sc: scene_mod.Scene = std.mem.zeroes(scene_mod.Scene);
    sc.resetVisuals();
    const d = scene_mod.Scene{};
    try std.testing.expectEqual(d.glass, sc.glass);
    try std.testing.expectEqual(d.glass_enabled, sc.glass_enabled);
    try std.testing.expectEqual(d.glass_layers, sc.glass_layers);
    try std.testing.expectEqual(d.corner_radius, sc.corner_radius);
    try std.testing.expect(sc.full_damage and sc.backdrop_full);
    try std.testing.expect(sc.glass.bezel > 0 and sc.glass.levels > 0);
}

test "glass rule parameters override only what they name" {
    const base = scene_mod.GlassParams{};
    const none = scene_mod.GlassOverride{};
    try std.testing.expectEqual(base, none.apply(base));
    const some = scene_mod.GlassOverride{ .bezel = 30, .tint_a = 0.3 };
    const p = some.apply(base);
    try std.testing.expectEqual(@as(f32, 30), p.bezel);
    try std.testing.expectEqual(@as(f32, 0.3), p.tint[3]);
    try std.testing.expectEqual(base.refraction, p.refraction);
    try std.testing.expectEqual(base.tint[0], p.tint[0]);
}

test "a glass window is composed: never scanned out, never hides the wallpaper, never glassed fullscreen" {
    var sc = scene_mod.Scene{};
    const solo = [_]scene_mod.PlacedWindow{.{ .win_id = 1, .x = 0, .y = 0, .w = 1600, .h = 1000, .radius = 0.0, .opaque_surface = true, .opacity = 1.0, .glass = true }};
    sc.stageLayout(&solo, &.{}, 0);
    try std.testing.expectEqual(@as(?u64, null), sc.directScanoutCandidate(1600, 1000));
    try std.testing.expect(!sc.isBackgroundOccluded(1600, 1000));
    // set-visuals! :glass false: the same window scans out again.
    sc.glass_enabled = false;
    try std.testing.expectEqual(@as(?u64, 1), sc.directScanoutCandidate(1600, 1000));
    sc.glass_enabled = true;
    // Fullscreen keeps scanout even with a :glass rule.
    const fs = [_]scene_mod.PlacedWindow{.{ .win_id = 1, .x = 0, .y = 0, .w = 1600, .h = 1000, .radius = 11.0, .fullscreen = true, .opaque_surface = true, .opacity = 1.0, .glass = true }};
    sc.stageLayout(&fs, &.{}, 0);
    try std.testing.expect(!sc.glassy(fs[0]));
    try std.testing.expectEqual(@as(?u64, 1), sc.directScanoutCandidate(1600, 1000));
}

test "repaint clip boxes intersect and contain" {
    const clip = @import("render/clip.zig");
    const out = clip.Box{ .w = 2560, .h = 1600 };
    const a = clip.Box{ .x = -10, .y = 100, .w = 50, .h = 50 };
    try std.testing.expectEqual(clip.Box{ .x = 0, .y = 100, .w = 40, .h = 50 }, a.intersect(out));
    try std.testing.expect(clip.Box.around(10.2, 10.7, 5.0, 5.0).contains(.{ .x = 10, .y = 10, .w = 6, .h = 6 }));
    try std.testing.expect(out.contains(.{ .x = 0, .y = 0, .w = 2560, .h = 1600 }));
    try std.testing.expect((clip.Box{ .x = 3000, .y = 0, .w = 5, .h = 5 }).intersect(out).empty());
    const whole = clip.Clip{ .region = out, .output = out };
    try std.testing.expect(whole.whole());
    const part = clip.Clip{ .region = a.intersect(out), .output = out };
    try std.testing.expect(!part.whole() and part.meets(.{ .x = 30, .y = 120, .w = 100, .h = 4 }));
    try std.testing.expect(!part.meets(.{ .x = 500, .y = 120, .w = 100, .h = 4 }));
}

test "Boxes.subtract leaves exactly the pixels no cut covers, as disjoint boxes" {
    const clip = @import("render/clip.zig");
    const cfg = TestCfg.init("boxes-subtract", "SEGEL_CLIP_SEED", 403, "SEGEL_CLIP_CASES", 300);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const rnd = prng.random();
    const W = 64;
    const H = 40;
    var reach_exact: usize = 0;
    var reach_empty: usize = 0;
    var reach_cap: usize = 0;
    var reach_overflow_superset: usize = 0;
    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        const stress = (case % 4 == 0);
        const base = if (stress)
            clip.Box{ .x = 0, .y = 0, .w = W, .h = H }
        else
            clip.Box{ .x = rnd.intRangeAtMost(i32, 0, 20), .y = rnd.intRangeAtMost(i32, 0, 10), .w = rnd.intRangeAtMost(i32, 0, 44), .h = rnd.intRangeAtMost(i32, 0, 30) };
        var bs = clip.Boxes.of(base);
        var want: [H][W]bool = undefined;
        for (0..H) |y| for (0..W) |x| {
            want[y][x] = !(clip.Box{ .x = @intCast(x), .y = @intCast(y), .w = 1, .h = 1 }).intersect(base).empty();
        };
        const n = if (stress) rnd.intRangeAtMost(usize, 15, 45) else rnd.intRangeAtMost(usize, 0, 10);
        var gave_up = false;
        for (0..n) |_| {
            const cut = if (stress and rnd.boolean())
                clip.Box{ .x = rnd.intRangeAtMost(i32, 0, W - 2), .y = rnd.intRangeAtMost(i32, 0, H - 2), .w = rnd.intRangeAtMost(i32, 1, 5), .h = rnd.intRangeAtMost(i32, 1, 5) }
            else
                clip.Box{ .x = rnd.intRangeAtMost(i32, -5, 60), .y = rnd.intRangeAtMost(i32, -5, 36), .w = rnd.intRangeAtMost(i32, 0, 30), .h = rnd.intRangeAtMost(i32, 0, 20) };
            const before_area = bs.area();
            var cut_hits_live = false;
            for (clip.live(&bs)) |b| {
                if (!b.intersect(cut).empty()) {
                    cut_hits_live = true;
                    break;
                }
            }
            bs.subtract(cut);
            if (cut_hits_live and bs.area() == before_area) gave_up = true;
            if (bs.len == 32) reach_cap += 1;
            for (0..H) |y| for (0..W) |x| {
                if (!(clip.Box{ .x = @intCast(x), .y = @intCast(y), .w = 1, .h = 1 }).intersect(cut).empty()) want[y][x] = false;
            };
        }
        if (bs.len == 0) reach_empty += 1;
        if (gave_up) reach_overflow_superset += 1 else reach_exact += 1;
        // Every remaining pixel is in at most one box (disjoint), every uncut pixel is covered (superset),
        // and when the 32-slot cap was not exceeded, the covered pixels are exact.
        for (0..H) |y| for (0..W) |x| {
            var hits: usize = 0;
            for (clip.live(&bs)) |b| {
                if (!(clip.Box{ .x = @intCast(x), .y = @intCast(y), .w = 1, .h = 1 }).intersect(b).empty()) hits += 1;
            }
            try std.testing.expect(hits <= 1);
            if (want[y][x]) {
                try std.testing.expectEqual(@as(usize, 1), hits);
            } else if (!gave_up) {
                try std.testing.expectEqual(@as(usize, 0), hits);
            }
        };
    }
    try std.testing.expect(reach_exact > 0);
    try std.testing.expect(reach_empty > 0);
    try std.testing.expect(reach_cap > 0);
    try std.testing.expect(reach_overflow_superset > 0);
}

test "Malm-generated Box and Boxes behave as the hand-written Zig they replaced" {
    // Differential (T503): render/clip.malm against render/clip_ref.zig on
    // random boxes, cut sequences long enough to fill Boxes past its 32
    // slots (where both stop cutting), and float rects for Box.around.
    const clip = @import("render/clip.zig");
    const ref = @import("render/clip_ref.zig");
    const S = struct {
        fn box(r: std.Random) clip.Box {
            return .{ .x = r.intRangeAtMost(i32, -50, 300), .y = r.intRangeAtMost(i32, -50, 300), .w = r.intRangeAtMost(i32, -5, 200), .h = r.intRangeAtMost(i32, -5, 200) };
        }
        // Small cuts inside a box fragment it into many pieces.
        fn small(r: std.Random) clip.Box {
            return .{ .x = r.intRangeAtMost(i32, -10, 300), .y = r.intRangeAtMost(i32, -10, 300), .w = r.intRangeAtMost(i32, 1, 12), .h = r.intRangeAtMost(i32, 1, 12) };
        }
        fn toRef(b: clip.Box) ref.Box {
            return .{ .x = b.x, .y = b.y, .w = b.w, .h = b.h };
        }
        fn same(r: ref.Box, b: clip.Box) !void {
            try std.testing.expectEqual(toRef(b), r);
        }
    };
    const cfg = TestCfg.init("clip-diff", "SEGEL_CLIP_DIFF_SEED", 503, "SEGEL_CLIP_DIFF_CASES", 2000);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const rnd = prng.random();
    var full: usize = 0;
    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        const a = S.box(rnd);
        const b = S.box(rnd);
        try S.same(S.toRef(a).intersect(S.toRef(b)), a.intersect(b));
        try std.testing.expectEqual(S.toRef(a).contains(S.toRef(b)), a.contains(b));
        try std.testing.expectEqual(S.toRef(a).empty(), a.empty());
        const fx = (rnd.float(f32) - 0.2) * 3000;
        const fy = (rnd.float(f32) - 0.2) * 2000;
        const fw = rnd.float(f32) * 500;
        const fh = rnd.float(f32) * 500;
        try S.same(ref.Box.around(fx, fy, fw, fh), clip.Box.around(fx, fy, fw, fh));

        var mine = clip.Boxes.of(a);
        var theirs = ref.Boxes.of(S.toRef(a));
        for (0..rnd.intRangeAtMost(usize, 0, 40)) |_| {
            const cut = if (rnd.boolean()) S.box(rnd) else S.small(rnd);
            mine.subtract(cut);
            theirs.subtract(S.toRef(cut));
            try std.testing.expectEqual(theirs.len, mine.len);
            for (theirs.slice(), clip.live(&mine)) |r, m| try S.same(r, m);
            try std.testing.expectEqual(theirs.area(), mine.area());
            if (theirs.len == 32) full += 1;
        }
    }
    // The cuts reach the capacity edge, where subtract gives up.
    try std.testing.expect(full > 0);

    // Exactly at capacity: each full-height slit splits a box in two, so
    // the 31st fills all 32 slots and the 32nd does not fit.
    var mine = clip.Boxes.of(.{ .w = 1000, .h = 10 });
    var theirs = ref.Boxes.of(.{ .w = 1000, .h = 10 });
    for (1..33) |k| {
        const slit = clip.Box{ .x = @intCast(k * 30), .y = -1, .w = 1, .h = 12 };
        mine.subtract(slit);
        theirs.subtract(S.toRef(slit));
        try std.testing.expectEqual(theirs.len, mine.len);
        for (theirs.slice(), clip.live(&mine)) |r, m| try S.same(r, m);
    }
    try std.testing.expectEqual(@as(usize, 32), theirs.len);
}

test "directScanoutCandidate accepts smart-gaps solo window (radius 0) and rejects gapped/rounded or UI overlay" {
    var sc = scene_mod.Scene{};
    // Gapped/rounded solo window (normal default): rejected.
    const gapped = [_]scene_mod.PlacedWindow{.{ .win_id = 1, .x = 9, .y = 9, .w = 1582, .h = 982, .radius = 11.0, .opaque_surface = true, .opacity = 1.0 }};
    sc.stageLayout(&gapped, &.{}, 0);
    try std.testing.expectEqual(@as(?u64, null), sc.directScanoutCandidate(1600, 1000));

    // Smart-gaps solo window (full bounds, radius 0, opaque): accepted even without fullscreen flag.
    const solo = [_]scene_mod.PlacedWindow{.{ .win_id = 1, .x = 0, .y = 0, .w = 1600, .h = 1000, .radius = 0.0, .fullscreen = false, .opaque_surface = true, .opacity = 1.0 }};
    sc.stageLayout(&solo, &.{}, 0);
    try std.testing.expectEqual(@as(?u64, 1), sc.directScanoutCandidate(1600, 1000));

    // Active UI quad on top blocks direct scanout.
    sc.ui_tree.quads_len = 1;
    try std.testing.expectEqual(@as(?u64, null), sc.directScanoutCandidate(1600, 1000));
    sc.ui_tree.quads_len = 0;

    // Translucent window blocks direct scanout.
    const trans = [_]scene_mod.PlacedWindow{.{ .win_id = 1, .x = 0, .y = 0, .w = 1600, .h = 1000, .radius = 0.0, .opaque_surface = true, .opacity = 0.9 }};
    sc.stageLayout(&trans, &.{}, 0);
    try std.testing.expectEqual(@as(?u64, null), sc.directScanoutCandidate(1600, 1000));
}

test {
    _ = @import("bridge/greetd.zig");
}

// ------------------------------------------------------------ presence (T399)
// wl_surface.enter/leave and idle inhibition (src/hal/presence.zig), as
// generative properties: random moves, resizes, shows and hides, output
// scale changes and hotplug, with native_adapter.zig's syncPresence step applied to a
// simulated wlroots surface (entered outputs, destroyed outputs forgotten).

const presence = @import("hal/presence.zig");

const SimSurface = struct {
    box: presence.Box = .{ .x = 0, .y = 0, .w = 1, .h = 1 },
    shown: bool = false,
    entered: presence.Mask = 0,
    /// Last event per output: 0 none, 1 enter, 2 leave.
    last: [limits.outputs_max]u8 = @splat(0),
};

const SimWorld = struct {
    outs: [limits.outputs_max]?presence.Box = @splat(null),
    surfs: [6]SimSurface = @splat(.{}),
    events: usize = 0,

    fn randBox(r: std.Random) presence.Box {
        return .{
            .x = r.intRangeAtMost(i32, -3000, 3000),
            .y = r.intRangeAtMost(i32, -2000, 2000),
            .w = r.intRangeAtMost(i32, 0, 3000),
            .h = r.intRangeAtMost(i32, 0, 2000),
        };
    }

    /// What native_adapter.zig's syncPresence does for every surface.
    fn sync(self: *SimWorld) !void {
        for (&self.surfs) |*s| {
            const want = presence.outputsOf(if (s.shown) s.box else null, &self.outs);
            const ch = presence.change(s.entered, want);
            try std.testing.expectEqual(@as(presence.Mask, 0), ch.enter & ch.leave);
            for (0..limits.outputs_max) |i| {
                if (ch.enter & presence.bit(i) != 0) {
                    try std.testing.expect(s.last[i] != 1); // never enter twice
                    s.last[i] = 1;
                    s.entered |= presence.bit(i);
                    self.events += 1;
                }
                if (ch.leave & presence.bit(i) != 0) {
                    try std.testing.expectEqual(@as(u8, 1), s.last[i]); // leave only after enter
                    s.last[i] = 2;
                    s.entered &= ~presence.bit(i);
                    self.events += 1;
                }
            }
        }
    }

    fn check(self: *const SimWorld) !void {
        var present: presence.Mask = 0;
        for (self.outs, 0..) |o, i| {
            if (o != null) present |= presence.bit(i);
        }
        for (self.surfs) |s| {
            // Entered exactly the outputs the surface overlaps while shown.
            try std.testing.expectEqual(presence.outputsOf(if (s.shown) s.box else null, &self.outs), s.entered);
            try std.testing.expectEqual(@as(presence.Mask, 0), s.entered & ~present);
            if (!s.shown) try std.testing.expectEqual(@as(presence.Mask, 0), s.entered);
            for (s.last, 0..) |l, i| {
                try std.testing.expectEqual(l == 1, s.entered & presence.bit(i) != 0);
            }
        }
    }
};

test "enter and leave match geometry after random moves, resizes, scales and hotplug" {
    const cfg = TestCfg.init("presence-sim", "SEGEL_PRESENCE_SEED", 0x7399, "SEGEL_PRESENCE_CASES", 300);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const r = prng.random();
    var reach_enter: usize = 0;
    var reach_leave: usize = 0;
    var reach_multi: usize = 0;
    var reach_unplug: usize = 0;
    var reach_scale: usize = 0;
    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        var w = SimWorld{};
        w.outs[0] = .{ .x = 0, .y = 0, .w = 1600, .h = 1000 };
        for (0..80) |_| {
            switch (r.uintLessThan(u8, 7)) {
                0 => w.surfs[r.uintLessThan(usize, w.surfs.len)].box = SimWorld.randBox(r),
                1 => {
                    const s = &w.surfs[r.uintLessThan(usize, w.surfs.len)];
                    s.box.w = r.intRangeAtMost(i32, 0, 3000);
                    s.box.h = r.intRangeAtMost(i32, 0, 2000);
                },
                2 => {
                    const s = &w.surfs[r.uintLessThan(usize, w.surfs.len)];
                    s.shown = !s.shown;
                },
                3 => {
                    // A scale change resizes the output's logical box.
                    const i = r.uintLessThan(usize, limits.outputs_max);
                    if (w.outs[i]) |*o| {
                        const scale = @as(f32, @floatFromInt(r.intRangeAtMost(i32, 60, 400))) / 120.0;
                        o.w = @intFromFloat(2560.0 / scale);
                        o.h = @intFromFloat(1600.0 / scale);
                        reach_scale += 1;
                    }
                },
                4 => w.outs[r.uintLessThan(usize, limits.outputs_max)] = SimWorld.randBox(r), // hotplug
                5 => {
                    // Unplug: wlroots forgets the output without a leave.
                    const i = r.uintLessThan(usize, limits.outputs_max);
                    if (w.outs[i] != null) reach_unplug += 1;
                    w.outs[i] = null;
                    for (&w.surfs) |*s| {
                        s.entered &= ~presence.bit(i);
                        s.last[i] = 0;
                    }
                },
                else => {},
            }
            const ev_before = w.events;
            var entered_before: [6]presence.Mask = undefined;
            for (w.surfs, 0..) |s, si| entered_before[si] = s.entered;
            try w.sync();
            try w.check();
            if (w.events > ev_before) {
                for (w.surfs, 0..) |s, si| {
                    if ((s.entered & ~entered_before[si]) != 0) reach_enter += 1;
                    if ((entered_before[si] & ~s.entered) != 0) reach_leave += 1;
                    if (@popCount(s.entered) >= 2) reach_multi += 1;
                }
            }
            // A second sync with nothing changed sends nothing.
            const before = w.events;
            try w.sync();
            try std.testing.expectEqual(before, w.events);
        }
    }
    try std.testing.expect(reach_enter > 0);
    try std.testing.expect(reach_leave > 0);
    try std.testing.expect(reach_multi > 0);
    try std.testing.expect(reach_unplug > 0);
    try std.testing.expect(reach_scale > 0);
}

fn indepOverlaps(a: presence.Box, b: presence.Box) bool {
    if (a.w <= 0 or a.h <= 0 or b.w <= 0 or b.h <= 0) return false;
    const ax0: i64 = a.x;
    const ay0: i64 = a.y;
    const ax1: i64 = ax0 + @as(i64, a.w);
    const ay1: i64 = ay0 + @as(i64, a.h);
    const bx0: i64 = b.x;
    const by0: i64 = b.y;
    const bx1: i64 = bx0 + @as(i64, b.w);
    const by1: i64 = by0 + @as(i64, b.h);
    return @max(ax0, bx0) < @min(ax1, bx1) and @max(ay0, by0) < @min(ay1, by1);
}

test "outputsOf: only overlapping, present outputs; a hidden surface is on none" {
    const cfg = TestCfg.init("outputs-of", "SEGEL_PRESENCE_SEED", 0x7400, "SEGEL_PRESENCE_CASES", 5000);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const r = prng.random();
    var reach_on: usize = 0;
    var reach_off: usize = 0;
    var reach_multi: usize = 0;
    var reach_empty: usize = 0;
    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        var outs: [limits.outputs_max]?presence.Box = @splat(null);
        for (&outs) |*o| {
            if (r.boolean()) o.* = SimWorld.randBox(r);
        }
        const b = SimWorld.randBox(r);
        if (b.w <= 0 or b.h <= 0) reach_empty += 1;
        const m = presence.outputsOf(b, &outs);
        if (@popCount(m) >= 2) reach_multi += 1;
        try std.testing.expectEqual(@as(presence.Mask, 0), presence.outputsOf(null, &outs));
        for (outs, 0..) |o, i| {
            const on = m & presence.bit(i) != 0;
            if (o) |ob| {
                const want = indepOverlaps(b, ob);
                try std.testing.expectEqual(want, on);
                try std.testing.expectEqual(want, b.overlaps(ob));
                try std.testing.expectEqual(want, ob.overlaps(b));
                if (on) reach_on += 1 else reach_off += 1;
                // A surface inside an output (with area) is on it.
                if (b.w > 0 and b.h > 0 and ob.x <= b.x and ob.y <= b.y and
                    @as(i64, b.x) + b.w <= @as(i64, ob.x) + ob.w and @as(i64, b.y) + b.h <= @as(i64, ob.y) + ob.h)
                    try std.testing.expect(on);
            } else try std.testing.expect(!on);
        }
    }
    try std.testing.expect(reach_on > 0);
    try std.testing.expect(reach_off > 0);
    try std.testing.expect(reach_multi > 0);
    try std.testing.expect(reach_empty > 0);
    // Touching edges is not overlap.
    const a = presence.Box{ .x = 0, .y = 0, .w = 10, .h = 10 };
    try std.testing.expect(!a.overlaps(.{ .x = 10, .y = 0, .w = 10, .h = 10 }));
    try std.testing.expect(a.overlaps(.{ .x = 9, .y = 9, .w = 10, .h = 10 }));
}

test "idle inhibition: only mapped, shown inhibitors count, and only lock surfaces while locked" {
    const cfg = TestCfg.init("idle-inhibited", "SEGEL_IDLE_SEED", 0x7401, "SEGEL_IDLE_CASES", 5000);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const r = prng.random();
    var reach: [4]usize = @splat(0); // [unlocked_false, unlocked_true, locked_false, locked_true]
    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        var inh: [8]presence.Inhibitor = undefined;
        const n = r.uintAtMost(usize, inh.len);
        for (inh[0..n]) |*i| i.* = .{ .mapped = r.boolean(), .shown = r.boolean(), .lock_surface = r.boolean() };
        const locked = r.boolean();
        const got = presence.idleInhibited(inh[0..n], locked);
        reach[@as(usize, @intFromBool(locked)) * 2 + @as(usize, @intFromBool(got))] += 1;
        var want = false;
        for (inh[0..n]) |i| {
            if (i.mapped and (if (locked) i.lock_surface else i.shown)) want = true;
        }
        try std.testing.expectEqual(want, got);
        // Hiding or unmapping every surface ends inhibition when unlocked.
        var hidden = inh;
        for (hidden[0..n]) |*i| i.shown = false;
        if (!locked) try std.testing.expect(!presence.idleInhibited(hidden[0..n], false));
        // One more inhibitor never ends inhibition.
        if (n < inh.len) {
            inh[n] = .{ .mapped = r.boolean(), .shown = r.boolean(), .lock_surface = r.boolean() };
            if (got) try std.testing.expect(presence.idleInhibited(inh[0 .. n + 1], locked));
        }
    }
    for (reach) |c| try std.testing.expect(c > 0);
}


test "xdg-activation: only an input token from the keyboard's window focuses" {
    for ([_]bool{ false, true }) |seat| {
        for ([_]bool{ false, true }) |from_focused| {
            const want: presence.Activation = if (seat and from_focused) .focus else .urgent;
            try std.testing.expectEqual(want, presence.activation(.{ .seat = seat, .from_focused = from_focused }));
        }
    }
}

test "Malm-generated touchpad Config behaves as the hand-written Zig it replaced" {
    // Differential (T505): input/touchpad.malm against input/touchpad_ref.zig
    // on every config (2 x 2 x 2 x 3 x 2) and finger counts 0 to 6, from
    // the defaults up.
    const ref = @import("input/touchpad_ref.zig");
    try std.testing.expectEqual(ref.BTN_LEFT, touchpad.BTN_LEFT);
    try std.testing.expectEqual(ref.BTN_RIGHT, touchpad.BTN_RIGHT);
    try std.testing.expectEqual(ref.BTN_MIDDLE, touchpad.BTN_MIDDLE);
    const d: touchpad.Config = .{};
    const rd: ref.Config = .{};
    try std.testing.expect(d.tap == rd.tap and d.tap_drag == rd.tap_drag and d.dwt == rd.dwt);
    try std.testing.expectEqualStrings(@tagName(rd.tap_button_map), @tagName(d.tap_button_map));
    try std.testing.expectEqualStrings(@tagName(rd.drag_lock), @tagName(d.drag_lock));
    var n: usize = 0;
    for ([_]bool{ false, true }) |tap| {
        for (std.enums.values(ref.TapButtonMap)) |map| {
            for ([_]bool{ false, true }) |drag| {
                for (std.enums.values(ref.DragLock)) |lock| {
                    for ([_]bool{ false, true }) |dwt| {
                        const r: ref.Config = .{ .tap = tap, .tap_button_map = map, .tap_drag = drag, .drag_lock = lock, .dwt = dwt };
                        const m: touchpad.Config = .{
                            .tap = tap,
                            .tap_button_map = std.meta.stringToEnum(touchpad.TapButtonMap, @tagName(map)).?,
                            .tap_drag = drag,
                            .drag_lock = std.meta.stringToEnum(touchpad.DragLock, @tagName(lock)).?,
                            .dwt = dwt,
                        };
                        for (0..7) |f| {
                            try std.testing.expectEqual(r.tapButton(@intCast(f)), m.tapButton(@intCast(f)));
                            n += 1;
                        }
                    }
                }
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 2 * 2 * 2 * 3 * 2 * 7), n);
}

test "Malm-generated presence rules behave as the hand-written Zig they replaced" {
    // Differential (T505): hal/presence.malm against hal/presence_ref.zig.
    // Boxes are small and near each other, so they often overlap or touch,
    // or at the i32 extremes, where the far edges need i64; output lists
    // are 0 to 8 slots with empty ones; change and the inhibitor rule over
    // every input.
    const ref = @import("hal/presence_ref.zig");
    const S = struct {
        fn coord(r: std.Random) i32 {
            return switch (r.uintLessThan(u8, 8)) {
                0 => std.math.maxInt(i32) - r.intRangeAtMost(i32, 0, 5),
                1 => std.math.minInt(i32) + r.intRangeAtMost(i32, 0, 5),
                else => r.intRangeAtMost(i32, -20, 20),
            };
        }
        fn size(r: std.Random) i32 {
            return switch (r.uintLessThan(u8, 8)) {
                0 => std.math.maxInt(i32),
                1 => std.math.minInt(i32),
                else => r.intRangeAtMost(i32, -2, 20),
            };
        }
        fn box(r: std.Random) presence.Box {
            return .{ .x = coord(r), .y = coord(r), .w = size(r), .h = size(r) };
        }
        fn toRef(b: presence.Box) ref.Box {
            return .{ .x = b.x, .y = b.y, .w = b.w, .h = b.h };
        }
    };
    const cfg = TestCfg.init("presence-diff", "SEGEL_PRESENCE_DIFF_SEED", 505, "SEGEL_PRESENCE_DIFF_CASES", 20000);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const r = prng.random();
    var hits: usize = 0;
    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        const a = S.box(r);
        const b = S.box(r);
        const want = S.toRef(a).overlaps(S.toRef(b));
        try std.testing.expectEqual(want, a.overlaps(b));
        if (want) hits += 1;

        var outs: [8]?presence.Box = undefined;
        var routs: [8]?ref.Box = undefined;
        const n = r.uintAtMost(usize, outs.len);
        for (0..n) |i| {
            outs[i] = if (r.uintLessThan(u8, 4) == 0) null else S.box(r);
            routs[i] = if (outs[i]) |o| S.toRef(o) else null;
        }
        try std.testing.expectEqual(ref.outputsOf(S.toRef(a), routs[0..n]), presence.outputsOf(a, outs[0..n]));
        try std.testing.expectEqual(ref.outputsOf(null, routs[0..n]), presence.outputsOf(null, outs[0..n]));

        var inh: [8]presence.Inhibitor = undefined;
        var rinh: [8]ref.Inhibitor = undefined;
        for (0..n) |i| {
            inh[i] = .{ .mapped = r.boolean(), .shown = r.boolean(), .lock_surface = r.boolean() };
            rinh[i] = .{ .mapped = inh[i].mapped, .shown = inh[i].shown, .lock_surface = inh[i].lock_surface };
        }
        const locked = r.boolean();
        try std.testing.expectEqual(ref.idleInhibited(rinh[0..n], locked), presence.idleInhibited(inh[0..n], locked));
    }
    // Both outcomes of overlaps are exercised.
    if (hits < 200 or hits > 19800) std.debug.print("overlaps hits: {d}\n", .{hits});
    try std.testing.expect(hits >= 200 and hits <= 19800);

    for (0..8) |i| try std.testing.expectEqual(ref.bit(i), presence.bit(i));
    for (0..256) |e| {
        for (0..256) |w| {
            const rc = ref.change(@intCast(e), @intCast(w));
            const mc = presence.change(@intCast(e), @intCast(w));
            try std.testing.expect(rc.enter == mc.enter and rc.leave == mc.leave and rc.none() == mc.none());
        }
    }
    for ([_]bool{ false, true }) |seat| {
        for ([_]bool{ false, true }) |ff| {
            try std.testing.expectEqualStrings(
                @tagName(ref.activation(.{ .seat = seat, .from_focused = ff })),
                @tagName(presence.activation(.{ .seat = seat, .from_focused = ff })),
            );
        }
    }
    for (0..16) |k| {
        const i: presence.Inhibitor = .{ .mapped = k & 1 != 0, .shown = k & 2 != 0, .lock_surface = k & 4 != 0 };
        const ri: ref.Inhibitor = .{ .mapped = i.mapped, .shown = i.shown, .lock_surface = i.lock_surface };
        try std.testing.expectEqual(ref.inhibitorActive(ri, k & 8 != 0), presence.inhibitorActive(i, k & 8 != 0));
    }
    // A default Inhibitor is no lock surface in both.
    const di: presence.Inhibitor = .{ .mapped = true, .shown = true };
    try std.testing.expect(!di.lock_surface);
}

test "Malm-generated limits are the hand-written Zig's, name for name, type for type" {
    // Differential (T503): limits.malm (generated to limits.zig) against
    // limits_ref.zig: the same public constants, each of the same value and
    // type, except ipc_listen_backlog, a u31 in the hand Zig (what listen
    // takes; Malm has none), a u32 whose value a u31 holds.
    const ref = @import("limits_ref.zig");
    const ref_names = comptime std.meta.declarations(ref);
    try std.testing.expectEqual(ref_names.len, comptime std.meta.declarations(limits).len);
    inline for (ref_names) |name| {
        try std.testing.expect(@hasDecl(limits, name));
        const want = @field(ref, name);
        const got = @field(limits, name);
        if (comptime std.mem.eql(u8, name, "ipc_listen_backlog")) {
            try std.testing.expect(@TypeOf(want) == u31 and @TypeOf(got) == u32);
            try std.testing.expectEqual(@as(u32, want), got);
        } else {
            try std.testing.expect(@TypeOf(want) == @TypeOf(got));
            try std.testing.expectEqual(want, got);
        }
    }
}

test "Malm-generated pill motion (Rect, spring, ease) is the hand-written Zig's, bit for bit" {
    // Differential (T503): render/ui_motion.malm against
    // render/ui_motion_ref.zig. Each case draws a policy: values from a
    // boundary menu (zeros of both signs, the 0.05 same() line and its
    // neighbours, pixel coordinates, huge, tiny, NaN, infinities) or a wide
    // range, and t from its menu (0, 1, just inside and outside them, the
    // overshoot near 0.42) or [-0.5, 1.5]. Every result is compared by its
    // bits; the reach counts show both sides of each branch were taken.
    const ref = @import("render/ui_motion_ref.zig");
    const got = @import("render/ui_motion_malm.zig");
    const cfg = TestCfg.init("ui-motion-diff", "SEGEL_MOTION_SEED", 0x5e9e1503, "SEGEL_MOTION_CASES", 4000);
    const seed: u64 = cfg.seed;
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    const menu = [_]f32{ 0, -0.0, 0.05, -0.05, 0.049999997, 0.050000004, 1, -1, 0.5, 2, 120.25, 1600, -37.5, 1e-7, 3.0e38, -3.0e38, std.math.inf(f32), -std.math.inf(f32), std.math.nan(f32) };
    const t_menu = [_]f32{ 0, -0.0, 1, 0.99999994, 1.0000001, 1e-7, -1e-7, 0.42, 0.5, 0.25 };
    var reach: [8]u32 = @splat(0); // same t/f, join a-empty/b-empty/both, spring <=0/>=1/inside
    var case: usize = 0;
    while (case < cfg.cases) : (case += 1) {
        errdefer cfg.noteFail(case);
        const menu_share = rnd.uintLessThan(u32, 4); // 0: wide only .. 3: mostly menu
        const near = rnd.boolean(); // b drawn close to a, so same() goes both ways
        const Draw = struct {
            fn f(r: std.Random, share: u32) f32 {
                if (r.uintLessThan(u32, 4) < share) return menu[r.uintLessThan(usize, menu.len)];
                return (r.float(f32) - 0.5) * 4000;
            }
        };
        var a: [4]f32 = undefined;
        var b: [4]f32 = undefined;
        for (&a, &b) |*x, *y| {
            x.* = Draw.f(rnd, menu_share);
            y.* = if (near) x.* + menu[rnd.uintLessThan(usize, 6)] else Draw.f(rnd, menu_share);
        }
        const ra = ref.Rect{ .x = a[0], .y = a[1], .w = a[2], .h = a[3] };
        const rb = ref.Rect{ .x = b[0], .y = b[1], .w = b[2], .h = b[3] };
        const ga = got.Rect{ .x = a[0], .y = a[1], .w = a[2], .h = a[3] };
        const gb = got.Rect{ .x = b[0], .y = b[1], .w = b[2], .h = b[3] };
        const t = if (rnd.boolean()) t_menu[rnd.uintLessThan(usize, t_menu.len)] else rnd.float(f32) * 2 - 0.5;
        const Bits = struct {
            fn r(x: anytype) [4]u32 {
                return .{ @bitCast(x.x), @bitCast(x.y), @bitCast(x.w), @bitCast(x.h) };
            }
            fn f(x: f32) u32 {
                return @bitCast(x);
            }
        };
        try std.testing.expectEqual(Bits.r(ref.Rect.lerp(ra, rb, t)), Bits.r(got.Rect.lerp(ga, gb, t)));
        try std.testing.expectEqual(ref.Rect.same(ra, rb), got.Rect.same(ga, gb));
        try std.testing.expectEqual(Bits.r(ref.Rect.join(ra, rb)), Bits.r(got.Rect.join(ga, gb)));
        try std.testing.expectEqual(Bits.r(ref.Rect.seed(ra)), Bits.r(got.Rect.seed(ga)));
        try std.testing.expectEqual(Bits.r(ref.Rect.dot(ra)), Bits.r(got.Rect.dot(ga)));
        try std.testing.expectEqual(Bits.f(ref.spring(t)), Bits.f(got.spring(t)));
        inline for (.{ .move, .enter, .exit }) |k| {
            try std.testing.expectEqual(Bits.f(ref.ease(k, t)), Bits.f(got.ease(k, t)));
        }
        reach[if (ref.Rect.same(ra, rb)) 0 else 1] += 1;
        const a_empty = !(ra.w > 0 and ra.h > 0);
        const b_empty = !(rb.w > 0 and rb.h > 0);
        if (a_empty) reach[2] += 1;
        if (!a_empty and b_empty) reach[3] += 1;
        if (!a_empty and !b_empty) reach[4] += 1;
        reach[if (t <= 0) 5 else if (t >= 1) 6 else 7] += 1;
    }
    for (reach, 0..) |n, i| {
        if (n == 0) std.debug.print("ui_motion differential: reach {d} never taken (seed {x})\n", .{ i, seed });
        try std.testing.expect(n > 0);
    }
}

test "Malm-generated scene geometry is the hand-written Zig's, bit for bit" {
    // Differential (T503): render/scene.malm against render/scene_ref.zig.
    // Integers come from a boundary menu (0, +-1, a slot's size and its
    // neighbours, i32 extremes) or a desktop's range, floats from theirs
    // (zeros, halves that round away, the 1.6 and 2.0 scales, NaN,
    // infinities, huge) or a wide range; each case draws how much of each.
    // Inputs whose hand Zig would trap (an i32 sum that overflows, a float too
    // big for i32) are skipped by a guard, the same on both sides. Every
    // float result is compared by its bits.
    const ref = @import("render/scene_ref.zig");
    const got = @import("render/scene_malm.zig");
    const cfg = TestCfg.init("scene-diff", "SEGEL_SCENE_SEED", 0x5ce7e503, "SEGEL_SCENE_CASES", 20000);
    const seed: u64 = cfg.seed;
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    const imenu = [_]i32{ 0, 1, -1, 2, 1600, 1599, 1601, 2560, -40, 32767, std.math.maxInt(i32), std.math.minInt(i32), std.math.maxInt(i32) - 1 };
    const fmenu = [_]f32{ 0, -0.0, 0.5, -0.5, 1.5, 2.5, 1.6, 2.0, 0.3125, 1e-8, 1e9, -1e9, std.math.inf(f32), std.math.nan(f32), 1601.25 };
    const S = struct {
        share: u32,
        r: std.Random,
        fn int(s: @This()) i32 {
            if (s.r.uintLessThan(u32, 4) < s.share) return imenu[s.r.uintLessThan(usize, imenu.len)];
            return s.r.intRangeAtMost(i32, -100, 3000);
        }
        fn flt(s: @This()) f32 {
            if (s.r.uintLessThan(u32, 4) < s.share) return fmenu[s.r.uintLessThan(usize, fmenu.len)];
            return (s.r.float(f32) - 0.25) * 4000;
        }
        fn bits(x: anytype) [4]u32 {
            return .{ @bitCast(x.x), @bitCast(x.y), @bitCast(x.w), @bitCast(x.h) };
        }
        /// Whether to_physical(v * scale) stays inside i32 (else both trap).
        fn phys_ok(v: f32, scale: f32) bool {
            const p = @round(v * scale);
            return !std.math.isNan(p) and p > -2147483648.0 and p < 2147483520.0;
        }
        fn sum_ok(a: i32, b: i32) bool {
            return @addWithOverflow(a, b)[1] == 0;
        }
    };
    var reach: [12]u32 = @splat(0); // intersects t/f, union a-empty/b-empty/both, place none/exact/placed, uv default/scaled, same t/f
    var case: usize = 0;
    while (case < cfg.cases) : (case += 1) {
        errdefer cfg.noteFail(case);
        const s = S{ .share = rnd.uintLessThan(u32, 4), .r = rnd };
        // Rect: intersects, covers, unionWith, on rects whose sums fit i32.
        const a = ref.Rect{ .x = s.int(), .y = s.int(), .w = s.int(), .h = s.int() };
        const b = ref.Rect{ .x = s.int(), .y = s.int(), .w = s.int(), .h = s.int() };
        if (S.sum_ok(a.x, a.w) and S.sum_ok(a.y, a.h) and S.sum_ok(b.x, b.w) and S.sum_ok(b.y, b.h)) {
            const ga = got.Rect{ .x = a.x, .y = a.y, .w = a.w, .h = a.h };
            const gb = got.Rect{ .x = b.x, .y = b.y, .w = b.w, .h = b.h };
            try std.testing.expectEqual(ref.Rect.intersects(a, b), got.Rect.intersects(ga, gb));
            try std.testing.expectEqual(ref.Rect.covers(a, b), got.Rect.covers(ga, gb));
            const sub_ok = blk: {
                // unionWith subtracts its corners: skip when that overflows
                const x1 = @min(a.x, b.x);
                const x2 = @max(a.x + a.w, b.x + b.w);
                const y1 = @min(a.y, b.y);
                const y2 = @max(a.y + a.h, b.y + b.h);
                break :blk @subWithOverflow(x2, x1)[1] == 0 and @subWithOverflow(y2, y1)[1] == 0;
            };
            if (sub_ok or a.w <= 0 or a.h <= 0 or b.w <= 0 or b.h <= 0) {
                const ru = ref.Rect.unionWith(a, b);
                const gu = got.Rect.unionWith(ga, gb);
                try std.testing.expectEqual([4]i32{ ru.x, ru.y, ru.w, ru.h }, [4]i32{ gu.x, gu.y, gu.w, gu.h });
            }
            reach[if (ref.Rect.intersects(a, b)) 0 else 1] += 1;
            reach[if (a.w <= 0 or a.h <= 0) 2 else if (b.w <= 0 or b.h <= 0) 3 else 4] += 1;
        }
        // placeBuffer and popupRect, where every snap fits i32 and slot - 1 does not overflow.
        const scale = s.flt();
        // A quarter of the cases aim at a buffer that is its slot (within a
        // pixel) with no offset, the exact case, or a pixel away from it.
        const aim = rnd.uintLessThan(u32, 4) == 0;
        const gw = s.int();
        const gh = s.int();
        const sw = if (aim) gw else s.int();
        const sh = if (aim) gh else s.int();
        const gx = if (aim) rnd.intRangeAtMost(i32, 0, 1) else s.int();
        const gy = if (aim) rnd.intRangeAtMost(i32, 0, 1) else s.int();
        const slot_w = if (aim) gw +| rnd.intRangeAtMost(i32, -2, 2) else s.int();
        const slot_h = if (aim) gh +| rnd.intRangeAtMost(i32, -2, 2) else s.int();
        const px = s.flt();
        const py = s.flt();
        const pw = s.flt();
        const ph = s.flt();
        const fits = S.phys_ok(@floatFromInt(gx), scale) and S.phys_ok(@floatFromInt(gy), scale) and
            S.phys_ok(@floatFromInt(sw), scale) and S.phys_ok(@floatFromInt(sh), scale) and
            S.phys_ok(0, scale) and @subWithOverflow(slot_w, 1)[1] == 0 and @subWithOverflow(slot_h, 1)[1] == 0;
        const geo_w = if (gw > 0) gw else sw;
        const geo_h = if (gh > 0) gh else sh;
        const diffs = @subWithOverflow(geo_w, slot_w)[1] == 0 and @subWithOverflow(geo_h, slot_h)[1] == 0;
        if (fits and diffs) {
            const rp = ref.placeBuffer(sw, sh, gx, gy, gw, gh, slot_w, slot_h, px, py, pw, ph, scale);
            const gp = got.place_buffer(sw, sh, gx, gy, gw, gh, slot_w, slot_h, px, py, pw, ph, scale);
            try std.testing.expectEqual(S.bits(rp), S.bits(gp));
            try std.testing.expectEqual(rp.clip, gp.clip);
            try std.testing.expectEqual(rp.backdrop, gp.backdrop);
            reach[if (sw <= 0 or sh <= 0) 5 else if (!rp.clip) 6 else 7] += 1;
            const ox = s.flt();
            const oy = s.flt();
            if (S.phys_ok(@floatFromInt(@max(slot_w, 0)), scale) and S.phys_ok(@floatFromInt(@max(slot_h, 0)), scale)) {
                try std.testing.expectEqual(S.bits(ref.popupRect(ox, oy, gx, gy, slot_w, slot_h, scale)), S.bits(got.popup_rect(ox, oy, gx, gy, slot_w, slot_h, scale)));
            }
        }
        // sourceUv: f64 source boxes, any buffer size.
        const sx: f64 = @floatCast(s.flt());
        const sy: f64 = @floatCast(s.flt());
        const ssw: f64 = @floatCast(s.flt());
        const ssh: f64 = @floatCast(s.flt());
        const bw = s.int();
        const bh = s.int();
        const ruv = ref.sourceUv(sx, sy, ssw, ssh, bw, bh);
        const guv = got.source_uv(sx, sy, ssw, ssh, bw, bh);
        try std.testing.expectEqual(@as([4]u32, @bitCast(ruv)), @as([4]u32, @bitCast(guv)));
        reach[if (bw <= 0 or bh <= 0 or ssw <= 0 or ssh <= 0) 8 else 9] += 1;
        // coverRect, easeOut, lerpRect, sameRect.
        const ow = s.flt();
        const oh = s.flt();
        try std.testing.expectEqual(S.bits(ref.coverRect(bw, bh, ow, oh)), S.bits(got.cover_rect(bw, bh, ow, oh)));
        const t = if (rnd.boolean()) s.flt() else rnd.float(f32) * 1.4 - 0.2;
        try std.testing.expectEqual(@as(u32, @bitCast(ref.easeOut(t))), @as(u32, @bitCast(got.ease_out(t))));
        const fa = ref.FRect{ .x = px, .y = py, .w = pw, .h = ph };
        // Half the cases put B within about a hundredth of A on each side,
        // so sameRect's 0.01 line is crossed both ways.
        const near = rnd.boolean();
        const fb = ref.FRect{ .x = near_or(s, near, px), .y = near_or(s, near, py), .w = near_or(s, near, pw), .h = near_or(s, near, ph) };
        const gfa = got.FRect{ .x = fa.x, .y = fa.y, .w = fa.w, .h = fa.h };
        const gfb = got.FRect{ .x = fb.x, .y = fb.y, .w = fb.w, .h = fb.h };
        try std.testing.expectEqual(S.bits(ref.lerpRect(fa, fb, t)), S.bits(got.lerp_rect(gfa, gfb, t)));
        try std.testing.expectEqual(ref.sameRect(fa, fb), got.same_rect(gfa, gfb));
        reach[if (ref.sameRect(fa, fb)) 10 else 11] += 1;
    }
    for (reach, 0..) |n, i| {
        if (n == 0) std.debug.print("scene differential: reach {d} never taken (seed {x})\n", .{ i, seed });
        try std.testing.expect(n > 0);
    }
}

/// Near: x moved by a delta around sameRect's 0.01 line; else a fresh value.
fn near_or(s: anytype, near: bool, x: f32) f32 {
    const deltas = [_]f32{ 0, 0.005, -0.005, 0.0099, 0.01, -0.01, 0.0101, 0.0105, -0.0105, 0.012 };
    if (!near) return s.flt();
    return x + deltas[s.r.uintLessThan(usize, deltas.len)];
}

test "Malm-generated router routes as the hand-written Zig it replaced" {
    // Differential (T513): input/router.malm against input/router_ref.zig.
    // Each case draws a policy (which commands, their weights, a length from
    // 0 to 400), then gives both routers the same commands and checks after
    // every step that the decision or table result and the router's state
    // agree. Keys, mods and class names come from menus of the router's own
    // edges (modifier keys, F1..F6 and their neighbours, the 768 tracked
    // keycodes, 64-byte class names); a fill command runs a table to its
    // limit. Reach: every Decision tag and each table-full error happen.
    // SEGEL_ROUTER_SEED=n replays a run, SEGEL_ROUTER_CASES=n soaks (the gate
    // runs 300 cases).
    const ref = @import("input/router_ref.zig");
    const D = router_mod.Decision;
    const Cmd = enum { add_binding, add_leader, add_route, clear, overlay, poke_leader, lock, press, release, repeat, hit, inhibited, drain, fill };
    const n_cmds = comptime std.meta.fieldNames(Cmd).len;
    const S = struct {
        const classes = [_][]const u8{
            "",                                                                   "a",
            "google-chrome",                                                      "dev.engstrand.KajPane",
            "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
            "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
            "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccx",
            "google-chromf",
        };
        fn keycode(r: std.Random) u32 {
            const menu = [_]u32{ 1, 14, 19, 29, 42, 54, 56, 58, 59, 60, 64, 65, 97, 100, 125, 126, 30, 31, 32, 33, 50, 767, 768, 769, std.math.maxInt(u32) };
            return switch (r.uintLessThan(u8, 8)) {
                0 => r.uintLessThan(u32, 1000),
                1, 2, 3 => 30 + r.uintLessThan(u32, 4),
                else => menu[r.uintLessThan(usize, menu.len)],
            };
        }
        fn mods(r: std.Random) u8 {
            const menu = [_]u8{ 0, Mod.shift, Mod.ctrl, Mod.alt, Mod.super, Mod.super | Mod.shift, Mod.ctrl | Mod.alt, Mod.ctrl | Mod.alt | Mod.shift, Mod.alt | Mod.super };
            return if (r.uintLessThan(u8, 10) == 0) r.int(u8) else menu[r.uintLessThan(usize, menu.len)];
        }
        fn class(r: std.Random) []const u8 {
            return classes[r.uintLessThan(usize, classes.len)];
        }
        fn sameDecision(want: ref.Decision, got: D) !void {
            try std.testing.expectEqualStrings(@tagName(want), @tagName(got));
            switch (want) {
                .vt_switch => |v| try std.testing.expectEqual(v, got.vt_switch),
                .overlay_key => |o| try std.testing.expect(o.mods == got.overlay_key.mods and o.keycode == got.overlay_key.keycode and o.pressed == got.overlay_key.pressed),
                .bind_fire => |v| try std.testing.expectEqual(v, got.bind_fire),
                .hold_start => |v| try std.testing.expectEqual(v, got.hold_start),
                .hold_end => |v| try std.testing.expectEqual(v, got.hold_end),
                .leader_enter => |v| try std.testing.expectEqual(v, got.leader_enter),
                .leader_fire => |v| try std.testing.expectEqual(v, got.leader_fire),
                .remap_send => |s| try std.testing.expect(s.mods == got.remap_send.mods and s.keycode == got.remap_send.keycode),
                .forward, .swallow, .emergency_exit, .emergency_reload, .leader_cancel => {},
            }
        }
        /// One key event to both routers. paths counts the preconditions
        /// of three rare rules: a release paired with its press, a hold
        /// ended by releasing one of its modifiers, and a route whose class
        /// fills ClassBuf matched by the window class.
        fn step(a: *Router, b: *ref.Router, cls: []const u8, md: u8, kc: u32, p: bool, rep: bool, tags: []usize, paths: []usize) !void {
            if (!p and kc < 768 and (b.consumed.isSet(kc) or b.forwarded.isSet(kc))) paths[0] += 1;
            if (p and cls.len == 64) {
                for (b.app_routes[0..b.app_routes_len]) |*x| {
                    if (x.keycode == kc and x.mods == md and std.mem.eql(u8, x.classSlice(), cls)) paths[2] += 1;
                }
            }
            const want = b.process(cls, md, kc, p, rep);
            try sameDecision(want, a.process(cls, md, kc, p, rep));
            tags[@intFromEnum(want)] += 1;
            if (want == .hold_end and router_mod.isModifierKeycode(kc)) paths[1] += 1;
        }
        fn sameResult(want: anyerror!void, got: router_mod.RouterError!void) !void {
            if (want) |_| {
                try got;
            } else |we| {
                if (got) |_| return error.TestExpectedError else |ge| try std.testing.expectEqualStrings(@errorName(we), @errorName(ge));
            }
        }
        fn sameState(a: *const Router, b: *const ref.Router, tables: bool) !void {
            try std.testing.expectEqual(b.bindings_len, a.bindings_len);
            try std.testing.expectEqual(b.leader_nodes_len, a.leader_nodes_len);
            try std.testing.expectEqual(b.app_routes_len, a.app_routes_len);
            try std.testing.expectEqual(b.active_leader, a.active_leader);
            try std.testing.expectEqual(b.overlay_grab, a.overlay_grab);
            try std.testing.expectEqual(b.session_locked, a.session_locked);
            try std.testing.expectEqual(b.activeHoldCount(), a.activeHoldCount());
            for (b.holds, a.holds) |h, g| {
                try std.testing.expect(h.active == g.active and h.binding_id == g.binding_id and
                    h.trigger_keycode == g.trigger_keycode and h.trigger_mods == g.trigger_mods);
            }
            for (b.consumed.masks, a.consumed, b.forwarded.masks, a.forwarded) |bc, ac, bf, af| {
                try std.testing.expectEqual(@as(u64, bc), ac);
                try std.testing.expectEqual(@as(u64, bf), af);
            }
            if (!tables) return;
            for (b.bindings[0..b.bindings_len], a.bindings[0..a.bindings_len]) |x, y| {
                try std.testing.expect(x.id == y.id and x.mods == y.mods and x.keycode == y.keycode and
                    std.mem.eql(u8, @tagName(x.kind), @tagName(y.kind)) and x.locked == y.locked and x.repeating == y.repeating);
            }
            for (b.leader_nodes[0..b.leader_nodes_len], a.leader_nodes[0..a.leader_nodes_len]) |x, y| {
                try std.testing.expect(x.id == y.id and x.parent_id == y.parent_id and x.mods == y.mods and x.keycode == y.keycode and
                    x.allow_alt_held == y.allow_alt_held and std.mem.eql(u8, @tagName(x.kind), @tagName(y.kind)) and x.action_id == y.action_id);
            }
            for (b.app_routes[0..b.app_routes_len], a.app_routes[0..a.app_routes_len]) |x, y| {
                try std.testing.expectEqualStrings(x.classSlice(), y.class_buf[0..y.class_len]);
                try std.testing.expect(x.mods == y.mods and x.keycode == y.keycode and std.mem.eql(u8, @tagName(x.kind), @tagName(y.kind)) and
                    x.out_mods == y.out_mods and x.out_keycode == y.out_keycode and x.leader_root == y.leader_root and x.action_id == y.action_id);
            }
        }
    };
    const cfg = TestCfg.init("router-diff", "SEGEL_ROUTER_SEED", 513, "SEGEL_ROUTER_CASES", 300);
    const env_seed = cfg.seed;
    const cases = cfg.cases;
    var master = std.Random.DefaultPrng.init(env_seed);
    // How often each Decision tag and each table error happened.
    var tags: [std.meta.fieldNames(ref.Decision).len]usize = @splat(0);
    var fulls: [3]usize = @splat(0);
    var paths: [3]usize = @splat(0);
    const a = try std.testing.allocator.create(Router);
    defer std.testing.allocator.destroy(a);
    const b = try std.testing.allocator.create(ref.Router);
    defer std.testing.allocator.destroy(b);
    for (0..cases) |case| {
        const seed = master.random().int(u64);
        var prng = std.Random.DefaultPrng.init(seed);
        const r = prng.random();
        a.* = .{};
        b.* = .{};
        // The policy: a non-empty subset of commands, each with a weight.
        var weights: [n_cmds]u32 = @splat(0);
        var total: u32 = 0;
        while (total == 0) {
            for (&weights) |*w| w.* = if (r.boolean()) r.intRangeAtMost(u32, 1, 10) else 0;
            for (weights) |w| total += w;
        }
        const steps: usize = switch (r.uintLessThan(u8, 6)) {
            0, 1 => r.uintAtMost(usize, 8),
            2, 3 => r.intRangeAtMost(usize, 9, 60),
            else => r.intRangeAtMost(usize, 61, 400),
        };
        for (0..steps) |step| {
            var pick = r.uintLessThan(u32, total);
            const cmd: Cmd = for (weights, 0..) |w, i| {
                if (pick < w) break @enumFromInt(i);
                pick -= w;
            } else unreachable;
            errdefer std.debug.print("router differential: SEGEL_ROUTER_SEED={d}, case {d} (seed {d}), step {d}: {s}\n", .{ env_seed, case, seed, step, @tagName(cmd) });
            var tables = false;
            switch (cmd) {
                .add_binding => {
                    const bd: router_mod.Binding = .{ .id = r.uintLessThan(u32, 50), .mods = S.mods(r), .keycode = S.keycode(r), .kind = if (r.boolean()) .hold else .press, .locked = r.boolean(), .repeating = r.boolean() };
                    try S.sameResult(b.addBinding(.{ .id = bd.id, .mods = bd.mods, .keycode = bd.keycode, .kind = if (bd.kind == .hold) .hold else .press, .locked = bd.locked, .repeating = bd.repeating }), a.addBinding(bd));
                    tables = true;
                },
                .add_leader => {
                    const kinds = [_]router_mod.LeaderNodeKind{ .root, .prefix, .leaf };
                    const k = r.uintLessThan(usize, 3);
                    const n: router_mod.LeaderNode = .{ .id = r.uintLessThan(u16, 6), .parent_id = r.uintLessThan(u16, 6), .mods = S.mods(r), .keycode = S.keycode(r), .allow_alt_held = r.boolean(), .kind = kinds[k], .action_id = r.uintLessThan(u32, 50) };
                    const rkinds = [_]ref.LeaderNodeKind{ .root, .prefix, .leaf };
                    try S.sameResult(b.addLeaderNode(.{ .id = n.id, .parent_id = n.parent_id, .mods = n.mods, .keycode = n.keycode, .allow_alt_held = n.allow_alt_held, .kind = rkinds[k], .action_id = n.action_id }), a.addLeaderNode(n));
                    tables = true;
                },
                .add_route => {
                    const kinds = [_]router_mod.AppRouteKind{ .pass, .remap, .leader, .action };
                    const rkinds = [_]ref.AppRouteKind{ .pass, .remap, .leader, .action };
                    const k = r.uintLessThan(usize, 4);
                    const cls = S.class(r);
                    const md = S.mods(r);
                    const kc = S.keycode(r);
                    const om = S.mods(r);
                    const ok = S.keycode(r);
                    const lr = r.uintLessThan(u16, 6);
                    const ai = r.uintLessThan(u32, 50);
                    try S.sameResult(b.addAppRoute(cls, md, kc, rkinds[k], om, ok, lr, ai), a.addAppRoute(cls, md, kc, kinds[k], om, ok, lr, ai));
                    tables = true;
                },
                .clear => {
                    a.clearBindings();
                    b.clearBindings();
                    tables = true;
                },
                .overlay => {
                    const g = r.boolean();
                    a.overlay_grab = g;
                    b.overlay_grab = g;
                },
                .poke_leader => {
                    const l: ?u16 = if (r.uintLessThan(u8, 4) == 0) null else r.uintLessThan(u16, 6);
                    a.active_leader = l;
                    b.active_leader = l;
                },
                .lock => {
                    const l = r.boolean();
                    a.session_locked = l;
                    b.session_locked = l;
                },
                .press, .release, .repeat => {
                    const cls = S.class(r);
                    const md = S.mods(r);
                    const kc = S.keycode(r);
                    try S.step(a, b, cls, md, kc, cmd != .release, cmd == .repeat, &tags, &paths);
                },
                .hit => {
                    // Press (or release) the key of an entry in a table, so
                    // bindings, routes and leader children match.
                    var md = S.mods(r);
                    var kc = S.keycode(r);
                    var cls = S.class(r);
                    var p = r.uintLessThan(u8, 4) != 0;
                    switch (r.uintLessThan(u8, 4)) {
                        0 => if (b.bindings_len > 0) {
                            const x = b.bindings[r.uintLessThan(usize, b.bindings_len)];
                            md = x.mods;
                            kc = x.keycode;
                        },
                        1 => if (b.app_routes_len > 0) {
                            const x = &b.app_routes[r.uintLessThan(usize, b.app_routes_len)];
                            md = x.mods;
                            kc = x.keycode;
                            if (x.class_len > 0 and r.uintLessThan(u8, 4) != 0) cls = x.classSlice();
                        },
                        2 => if (b.leader_nodes_len > 0) {
                            const x = b.leader_nodes[r.uintLessThan(usize, b.leader_nodes_len)];
                            // Often with its parent active, as set-leader-active! does.
                            if (r.boolean()) {
                                a.active_leader = x.parent_id;
                                b.active_leader = x.parent_id;
                            }
                            md = if (r.boolean()) x.mods else x.mods | Mod.alt;
                            kc = x.keycode;
                        },
                        // Release the key or a modifier of an active hold.
                        else => for (b.holds) |h| {
                            if (!h.active) continue;
                            const mod_keys = [_]u32{ Key.lshift, Key.rctrl, Key.lalt, Key.rmeta };
                            const k = mod_keys[r.uintLessThan(usize, mod_keys.len)];
                            kc = if (r.boolean()) h.trigger_keycode else k;
                            p = false;
                            break;
                        },
                    }
                    try S.step(a, b, cls, md, kc, p, false, &tags, &paths);
                },
                .inhibited => {
                    const md = S.mods(r);
                    const kc = S.keycode(r);
                    const p = r.boolean();
                    const want = b.processInhibited(md, kc, p);
                    try S.sameDecision(want, a.processInhibited(md, kc, p));
                    tags[@intFromEnum(want)] += 1;
                },
                .drain => try std.testing.expectEqual(b.drainActiveHold(), a.drainActiveHold()),
                .fill => {
                    // Run one table to its limit and a little past.
                    const which = r.uintLessThan(u8, 3);
                    for (0..limits.bindings_max + 2) |i| {
                        const id: u32 = @intCast(i);
                        const kc = 30 + r.uintLessThan(u32, 4);
                        const cls = S.class(r);
                        const want: anyerror!void = switch (which) {
                            0 => b.addBinding(.{ .id = id, .keycode = kc, .mods = Mod.super }),
                            1 => b.addLeaderNode(.{ .id = @intCast(i % 6), .parent_id = @intCast(i % 5), .keycode = kc }),
                            else => b.addAppRoute(cls, 0, kc, .action, 0, 0, 0, id),
                        };
                        const got: router_mod.RouterError!void = switch (which) {
                            0 => a.addBinding(.{ .id = id, .keycode = kc, .mods = Mod.super }),
                            1 => a.addLeaderNode(.{ .id = @intCast(i % 6), .parent_id = @intCast(i % 5), .keycode = kc }),
                            else => a.addAppRoute(cls, 0, kc, .action, 0, 0, 0, id),
                        };
                        try S.sameResult(want, got);
                        if (want) |_| {} else |_| {
                            fulls[which] += 1;
                            break;
                        }
                    }
                    tables = true;
                },
            }
            try S.sameState(a, b, tables);
        }
    }
    // Reach: every Decision and every table-full error happened.
    for (tags, 0..) |n, i| {
        if (n == 0) std.debug.print("router differential never decided {s}\n", .{std.meta.fieldNames(ref.Decision)[i]});
        try std.testing.expect(n > 0);
    }
    for (fulls) |n| try std.testing.expect(n > 0);
    for (paths) |n| try std.testing.expect(n > 0);
    if (sys.getenv("SEGEL_ROUTER_REPORT") != null) {
        std.debug.print("router differential, seed {d}, {d} cases\n", .{ env_seed, cases });
        for (tags, 0..) |n, i| std.debug.print("  {s}: {d}\n", .{ std.meta.fieldNames(ref.Decision)[i], n });
        std.debug.print("  bindings, leader nodes, app routes full: {any}\n  paired release, hold ended by a modifier, 64-byte class route: {any}\n", .{ fulls, paths });
    }
}

test "SGTG v1 TermGrid ABI layout, double-buffered snapshot read, and row bg coalescing" {
    const tg = @import("render/termgrid.zig");
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(tg.TermCell));
    try std.testing.expectEqual(@as(usize, 128), @sizeOf(tg.TermGridHeader));
    try std.testing.expectEqual(@as(usize, 128), @offsetOf(tg.TermGridShm, "buf"));

    try std.testing.expectEqualStrings("slot-42", tg.parseSlotName("brygga-slot slot-42").?);
    try std.testing.expectEqual(@as(?[]const u8, null), tg.parseSlotName("other title"));
    try std.testing.expectEqual(@as(?[]const u8, null), tg.parseSlotName("brygga-slot ../escape"));

    // Allocate TermGridShm on page_allocator so we don't blow test stack (~1 MiB).
    const shm = try std.heap.page_allocator.create(tg.TermGridShm);
    defer std.heap.page_allocator.destroy(shm);
    @memset(std.mem.asBytes(shm), 0);

    // Uninitialized header returns null.
    try std.testing.expect(tg.readSnapshot(shm) == null);

    shm.hdr.magic = tg.MAGIC;
    shm.hdr.version = tg.VERSION;
    shm.hdr.cell_w = 10;
    shm.hdr.cell_h = 20;
    shm.hdr.font_px = 15;
    shm.hdr.buf_cols[1] = 4;
    shm.hdr.buf_rows[1] = 2;
    shm.hdr.buf_flags[1] = tg.FLAG_READY | tg.FLAG_OPAQUE | tg.FLAG_CURSOR_VIS;
    shm.hdr.buf_cursor_x[1] = 2;
    shm.hdr.buf_cursor_y[1] = 1;
    shm.buf[1][0] = .{ .cp = 'H', .fg_rgba = 0xFFFFFFFF, .bg_rgba = 0x112233FF, .attrs = tg.ATTR_BG_CUSTOM };
    shm.buf[1][1] = .{ .cp = 'i', .fg_rgba = 0xFFFFFFFF, .bg_rgba = 0x112233FF, .attrs = tg.ATTR_BG_CUSTOM };
    shm.buf[1][2] = .{ .cp = '!', .fg_rgba = 0xFFFFFFFF, .bg_rgba = 0x445566FF, .attrs = tg.ATTR_BG_CUSTOM };
    shm.buf[1][3] = .{ .cp = ' ', .fg_rgba = 0xFFFFFFFF, .bg_rgba = 0x000000FF, .attrs = 0 };
    @atomicStore(u32, &shm.hdr.active_buf, 1, .release);
    @atomicStore(u64, &shm.hdr.gen, 1, .release);

    const snap = tg.readSnapshot(shm).?;
    try std.testing.expect(snap.isReady());
    try std.testing.expect(snap.isOpaque());
    try std.testing.expect(snap.cursorVisible());
    try std.testing.expectEqual(@as(u16, 4), snap.cols);
    try std.testing.expectEqual(@as(u16, 2), snap.rows);
    try std.testing.expectEqual(@as(u32, 'H'), snap.cells[0].cp);

    var runs: [8]tg.BgRun = undefined;
    const nruns = tg.coalesceRowBg(snap.cells[0..4], &runs);
    try std.testing.expectEqual(@as(usize, 2), nruns);
    try std.testing.expectEqual(@as(u16, 0), runs[0].x0);
    try std.testing.expectEqual(@as(u16, 2), runs[0].x1);
    try std.testing.expectEqual(@as(u32, 0x112233FF), runs[0].rgba);
    try std.testing.expectEqual(@as(u16, 2), runs[1].x0);
    try std.testing.expectEqual(@as(u16, 3), runs[1].x1);
    try std.testing.expectEqual(@as(u32, 0x445566FF), runs[1].rgba);

    // FLAG_HAS_IMAGES forces graceful fallback to Wayland surface.
    shm.hdr.buf_flags[1] |= tg.FLAG_HAS_IMAGES;
    const img_snap = tg.readSnapshot(shm).?;
    try std.testing.expect(!img_snap.isReady());
}

test "FrameAudit detects ui-desync, wallpaper hole, and A->B->A reversals and stays zero when clean" {
    const audit_mod = @import("render/audit.zig");
    var audit = audit_mod.FrameAudit{ .enabled = true };
    var sc = scene_mod.Scene{};

    // Clean 2-window tiled layout with aligned active indicator on win 1.
    const two = [_]scene_mod.PlacedWindow{
        .{ .win_id = 1, .x = 0, .y = 20, .w = 800, .h = 980 },
        .{ .win_id = 2, .x = 800, .y = 20, .w = 800, .h = 980 },
    };
    sc.stageLayout(&two, &.{}, 0);
    const q_base = std.mem.zeroes(ui_mod.Quad);
    sc.ui_tree.quads[0] = q_base;
    sc.ui_tree.quads[0].x = 10;
    sc.ui_tree.quads[0].w = 100;
    sc.ui_tree.quads[0].h = 18;
    sc.ui_tree.quads[0].anim_id = 1;
    sc.ui_tree.quads[0].opacity = 1.0;
    sc.ui_tree.quads[1] = q_base;
    sc.ui_tree.quads[1].x = 10;
    sc.ui_tree.quads[1].w = 100;
    sc.ui_tree.quads[1].h = 18;
    sc.ui_tree.quads[1].anim_id = 101;
    sc.ui_tree.quads[1].opacity = 1.0;
    sc.ui_tree.quads[2] = q_base;
    sc.ui_tree.quads[2].x = 115;
    sc.ui_tree.quads[2].w = 100;
    sc.ui_tree.quads[2].h = 18;
    sc.ui_tree.quads[2].anim_id = 102;
    sc.ui_tree.quads[2].opacity = 1.0;
    sc.ui_tree.quads_len = 3;
    audit.recordSceneFrame(&sc, 0, 1600, 1000, 1000);
    try std.testing.expectEqual(@as(u64, 0), audit.ui_desync_frames);
    try std.testing.expectEqual(@as(u64, 0), audit.hole_frames);
    try std.testing.expectEqual(@as(u64, 0), audit.reversal_frames);

    // Move indicator onto win 99 (not in active_wins) -> ui_desync_frames increments.
    sc.ui_tree.quads[2].anim_id = 199;
    sc.ui_tree.quads[0].x = 115;
    audit.recordSceneFrame(&sc, 0, 1600, 1000, 1016);
    try std.testing.expectEqual(@as(u64, 1), audit.ui_desync_frames);

    // Fix indicator back to win 1.
    sc.ui_tree.quads[0].x = 10;
    // Close win 2 WITHOUT a close-ghost and without expanding win 1 -> wallpaper hole detected!
    const hole_one = [_]scene_mod.PlacedWindow{
        .{ .win_id = 1, .x = 0, .y = 20, .w = 800, .h = 980 },
    };
    sc.stageLayout(&hole_one, &.{}, 0);
    audit.recordSceneFrame(&sc, 0, 1600, 1000, 1032);
    try std.testing.expectEqual(@as(u64, 1), audit.hole_frames);

    // Rapid bounce back to two within 250ms (A -> B -> A) -> reversal detected!
    sc.stageLayout(&two, &.{}, 0);
    audit.recordSceneFrame(&sc, 0, 1600, 1000, 1048);
    try std.testing.expectEqual(@as(u64, 1), audit.reversal_frames);

    // Close win 2 WITH a close-ghost covering its old rect (800*980) -> zero hole!
    sc.stageLayout(&hole_one, &.{}, 0);
    audit.recordSceneFrame(&sc, 800 * 980, 1600, 1000, 1500);
    try std.testing.expectEqual(@as(u64, 1), audit.hole_frames);
}

test "SGTG v2 triple-buffer scan, incremental row_dirty, fuzz bounds, and LRU image budget" {
    const sgtg2 = @import("sgtg2");
    const core = @import("render/sgtg2_core.zig");

    const slab = try std.heap.page_allocator.create(sgtg2.Sgtg2Slab);
    defer std.heap.page_allocator.destroy(slab);
    var writer = sgtg2.SlabWriter.init(slab, 7);

    // Frame 1: full damage with 2 valid spans + 1 intentionally out-of-bounds span
    {
        const slot = writer.beginFrame();
        slot.meta.flags = sgtg2.FLAG_READY | sgtg2.FLAG_FULL_DAMAGE;
        slot.meta.cols = 4;
        slot.meta.rows = 3;
        slot.meta.cell_count = 12;
        slot.cells[0] = .{ .cp = 'K', .fg_rgba = 0xFFFFFFFF, .bg_rgba = 0xFF112233, .attrs = sgtg2.ATTR_BG_CUSTOM };
        slot.cells[1] = .{ .cp = 'a', .fg_rgba = 0xFFFFFFFF, .bg_rgba = 0xFF112233, .attrs = sgtg2.ATTR_BG_CUSTOM };
        const txt = "Inbox";
        @memcpy(slot.utf8_arena[0..txt.len], txt);
        slot.meta.utf8_len = txt.len;
        slot.meta.span_count = 3;
        slot.spans[0] = .{ .utf8_off = 0, .utf8_len = 5 };
        slot.spans[1] = .{ .utf8_off = 2, .utf8_len = 3 };
        slot.spans[2] = .{ .utf8_off = 4, .utf8_len = 99 }; // OOB! Must be counted, never crash
        _ = writer.commitFrame();
    }
    const s1 = core.scanFrameZeroAlloc(slab, 0);
    try std.testing.expect(s1.valid);
    try std.testing.expectEqual(@as(u64, 1), s1.frame_gen);
    try std.testing.expectEqual(@as(u32, 3), s1.dirty_rows);
    try std.testing.expectEqual(@as(u32, 1), s1.bg_runs);
    try std.testing.expectEqual(@as(u32, 2), s1.valid_spans);
    try std.testing.expectEqual(@as(u32, 1), s1.invalid_spans);

    // Frame 2: incremental single dirty row (row 2 only)
    {
        const slot = writer.beginFrame();
        slot.meta.flags = sgtg2.FLAG_READY;
        slot.meta.cols = 4;
        slot.meta.rows = 3;
        slot.meta.cell_count = 12;
        slot.meta.row_dirty = @splat(0);
        slot.meta.markRowDirty(2);
        slot.meta.span_count = 0;
        slot.meta.utf8_len = 0;
        _ = writer.commitFrame();
    }
    const s2 = core.scanFrameZeroAlloc(slab, 1);
    try std.testing.expect(s2.valid);
    try std.testing.expectEqual(@as(u64, 2), s2.frame_gen);
    try std.testing.expectEqual(@as(u32, 1), s2.dirty_rows);

    // Mutated bad magic -> safely rejected
    slab.hdr.magic = 0xDEADBEEF;
    try std.testing.expect(!core.scanFrameZeroAlloc(slab, 2).valid);

    // LRU ImageBudget enforces 320 MiB global cap
    var budget: core.ImageBudget = .{};
    var ev: [16]usize = undefined;
    const a1 = budget.acquire(1, 10, 120 * 1024 * 1024, 1, &ev).?;
    try std.testing.expectEqual(@as(usize, 0), a1.evicted_len);
    const a2 = budget.acquire(1, 11, 120 * 1024 * 1024, 2, &ev).?;
    try std.testing.expectEqual(@as(usize, 0), a2.evicted_len);
    const a3 = budget.acquire(1, 12, 120 * 1024 * 1024, 3, &ev).?;
    try std.testing.expectEqual(@as(usize, 1), a3.evicted_len);
    try std.testing.expect(budget.find(1, 10) == null);
    try std.testing.expect(budget.find(1, 11) != null);
    try std.testing.expect(budget.find(1, 12) != null);
    try std.testing.expectEqual(@as(usize, 240 * 1024 * 1024), budget.total_bytes);
}

test "stage2 unified shaders: CPU sd_round_box and typed GLSL output" {
    const sh = @import("render/shaders.zig");
    // CPU execution of ^:dual sd_round_box matches analytic signed distance
    const center = sh.sd_round_box(.{ 0.0, 0.0 }, .{ 50.0, 25.0 }, 8.0);
    const outside_x = sh.sd_round_box(.{ 60.0, 0.0 }, .{ 50.0, 25.0 }, 8.0);
    const corner = sh.sd_round_box(.{ 50.0, 25.0 }, .{ 50.0, 25.0 }, 8.0);
    try std.testing.expectApproxEqAbs(@as(f32, -25.0), center, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), outside_x, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 8.0 * (@sqrt(2.0) - 1.0)), corner, 1e-4);
    // All emitted shaders carry valid GLSL ES 1.00 headers and sd_round_box
    try std.testing.expect(std.mem.indexOf(u8, sh.window_2d_frag, "#version 100") != null);
    try std.testing.expect(std.mem.indexOf(u8, sh.window_2d_frag, "float sd_round_box(") != null);
    try std.testing.expect(std.mem.indexOf(u8, sh.window_ext_frag, "GL_OES_EGL_image_external") != null);
    try std.testing.expect(std.mem.indexOf(u8, sh.ui_sdf_frag, "gl_FragColor =") != null);
    try std.testing.expect(std.mem.indexOf(u8, sh.quad_vert, "gl_Position =") != null);
}

// ------------------------------------------------------------ New Zig PBTs

test "PBT: SGTG2 ImageBudget stateful invariants and >16 simultaneous evictions" {
    const core = @import("render/sgtg2_core.zig");
    const cfg = TestCfg.init("sgtg2-budget", "SEGEL_SGTG2_SEED", 0x5672_0001, "SEGEL_SGTG2_CASES", 80);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const rnd = prng.random();

    var reach_evict_gt_16: usize = 0;
    var reach_replace: usize = 0;
    var reach_oversized: usize = 0;
    var reach_release: usize = 0;
    var reach_touch: usize = 0;

    // Deterministic >16 simultaneous eviction check: fill 32 x 8 MiB (256 MiB),
    // then acquire 200 MiB -> must evict 17+ slots and report ALL of them in evicted_out.
    {
        var b: core.ImageBudget = .{};
        var pool_used: [limits.sgtg2_images_max]bool = @splat(false);
        var ev_full: [limits.sgtg2_images_max]usize = undefined;
        for (0..32) |i| {
            const acq = b.acquire(1, @intCast(i + 1), 8 * 1024 * 1024, @intCast(i + 1), &ev_full).?;
            try std.testing.expectEqual(@as(usize, 0), acq.evicted_len);
            pool_used[acq.idx] = true;
        }
        const ev_before = b.evictions;
        const acq = b.acquire(2, 999, 200 * 1024 * 1024, 100, &ev_full).?;
        const actual_evicted = b.evictions - ev_before;
        try std.testing.expect(actual_evicted > 16);
        try std.testing.expectEqual(@as(usize, @intCast(actual_evicted)), acq.evicted_len);
        for (ev_full[0..acq.evicted_len]) |ei| {
            try std.testing.expect(pool_used[ei]);
            pool_used[ei] = false;
        }
        pool_used[acq.idx] = true;
        for (b.slots, pool_used) |s, pu| try std.testing.expectEqual(s.used, pu);
        // Oldest 17 (image_id 1..17) were evicted first by LRU; image_id 32 remains.
        try std.testing.expect(b.find(1, 1) == null);
        try std.testing.expect(b.find(1, 32) != null);
        reach_evict_gt_16 += 1;
    }

    // Stateful random model checking
    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        var b: core.ImageBudget = .{};
        var pool_used: [limits.sgtg2_images_max]bool = @splat(false);
        var ev: [limits.sgtg2_images_max]usize = undefined;
        var frame: u64 = 1;
        const steps = rnd.intRangeAtMost(usize, 20, 120);
        for (0..steps) |_| {
            frame += 1;
            const op = rnd.uintLessThan(u8, 10);
            if (op < 6) {
                const sid: u64 = rnd.intRangeAtMost(u64, 1, 4);
                const iid: u32 = rnd.intRangeAtMost(u32, 1, 48);
                const bytes: usize = switch (rnd.uintLessThan(u8, 10)) {
                    0 => limits.sgtg2_image_bytes_max + 4096, // oversized
                    1, 2 => rnd.intRangeAtMost(usize, 100, 260) * 1024 * 1024, // huge: triggers multi-evict
                    else => rnd.intRangeAtMost(usize, 1, 16) * 1024 * 1024, // small
                };
                const existed = b.find(sid, iid) != null;
                const ev_before = b.evictions;
                if (b.acquire(sid, iid, bytes, frame, &ev)) |acq| {
                    const expected_ev_len = @as(usize, @intCast(b.evictions - ev_before)) + @intFromBool(existed);
                    try std.testing.expectEqual(expected_ev_len, acq.evicted_len);
                    if (existed) reach_replace += 1;
                    if (acq.evicted_len > 16) reach_evict_gt_16 += 1;
                    for (ev[0..acq.evicted_len]) |ei| {
                        try std.testing.expect(pool_used[ei]);
                        pool_used[ei] = false;
                    }
                    try std.testing.expect(!pool_used[acq.idx]);
                    pool_used[acq.idx] = true;
                } else {
                    try std.testing.expect(bytes > limits.sgtg2_image_bytes_max);
                    reach_oversized += 1;
                }
            } else if (op < 8) {
                const idx = rnd.uintLessThan(usize, limits.sgtg2_images_max);
                if (b.slots[idx].used) reach_touch += 1;
                b.touch(idx, frame);
            } else {
                const idx = rnd.uintLessThan(usize, limits.sgtg2_images_max);
                if (b.slots[idx].used) {
                    reach_release += 1;
                    pool_used[idx] = false;
                }
                b.releaseSlot(idx);
            }

            // Invariants after every step
            var count_used: usize = 0;
            var sum_bytes: usize = 0;
            for (b.slots, 0..) |s, i| {
                try std.testing.expectEqual(s.used, pool_used[i]);
                if (s.used) {
                    count_used += 1;
                    sum_bytes += s.bytes;
                    // Uniqueness of (surface_id, image_id)
                    try std.testing.expectEqual(@as(?usize, i), b.find(s.surface_id, s.image_id));
                }
            }
            try std.testing.expectEqual(count_used, b.used_count);
            try std.testing.expectEqual(sum_bytes, b.total_bytes);
            try std.testing.expect(b.total_bytes <= limits.sgtg2_image_bytes_max);
            try std.testing.expect(b.used_count <= limits.sgtg2_images_max);
        }
    }
    try std.testing.expect(reach_evict_gt_16 > 0);
    try std.testing.expect(reach_replace > 0);
    try std.testing.expect(reach_oversized > 0);
    try std.testing.expect(reach_release > 0);
    try std.testing.expect(reach_touch > 0);
}

test "PBT: SGTG2 coalesceRowBg vs scalar reference and >65535 cell safety" {
    const sgtg2 = @import("sgtg2");
    const core = @import("render/sgtg2_core.zig");
    const cfg = TestCfg.init("sgtg2-coalesce", "SEGEL_SGTG2_SEED", 0x5672_0002, "SEGEL_SGTG2_CASES", 400);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const rnd = prng.random();

    const palette = [_]u32{ 0xFF112233, 0xFF445566, 0xFF778899, 0x00000000 };
    var cells: [512]sgtg2.TermCell = undefined;
    var out_buf: [512]core.BgRun = undefined;
    var reach_truncated: usize = 0;
    var reach_merged: usize = 0;
    var reach_empty: usize = 0;

    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        const len = rnd.uintAtMost(usize, cells.len);
        const density = rnd.intRangeAtMost(u8, 0, 100);
        const pal_n = rnd.intRangeAtMost(usize, 1, palette.len);
        for (0..len) |x| {
            const custom = rnd.uintLessThan(u8, 100) < density;
            cells[x] = .{
                .cp = 'A',
                .fg_rgba = 0xFFFFFFFF,
                .bg_rgba = palette[rnd.uintLessThan(usize, pal_n)],
                .attrs = if (custom) sgtg2.ATTR_BG_CUSTOM else 0,
            };
        }
        const out_cap = switch (rnd.uintLessThan(u8, 4)) {
            0 => 0,
            1 => rnd.uintAtMost(usize, 8),
            else => out_buf.len,
        };
        const nr = core.coalesceRowBg(cells[0..len], out_buf[0..out_cap]);
        try std.testing.expect(nr <= out_cap);
        if (nr == 0) reach_empty += 1;

        // Independent scalar oracle
        var ref_runs: [512]core.BgRun = undefined;
        var ref_n: usize = 0;
        for (0..len) |x| {
            if ((cells[x].attrs & sgtg2.ATTR_BG_CUSTOM) == 0) continue;
            if (ref_n > 0 and ref_runs[ref_n - 1].x1 == x and ref_runs[ref_n - 1].rgba == cells[x].bg_rgba) {
                ref_runs[ref_n - 1].x1 += 1;
                reach_merged += 1;
            } else {
                ref_runs[ref_n] = .{ .x0 = @intCast(x), .x1 = @intCast(x + 1), .rgba = cells[x].bg_rgba };
                ref_n += 1;
            }
        }
        const want_n = @min(ref_n, out_cap);
        if (ref_n > out_cap) reach_truncated += 1;
        try std.testing.expectEqual(want_n, nr);
        for (0..nr) |i| {
            try std.testing.expectEqual(ref_runs[i], out_buf[i]);
        }
    }
    try std.testing.expect(reach_truncated > 0);
    try std.testing.expect(reach_merged > 0);
    try std.testing.expect(reach_empty > 0);

    // >65535 cell safety: must not panic on @intCast(x)
    const huge = try std.testing.allocator.alloc(sgtg2.TermCell, 70000);
    defer std.testing.allocator.free(huge);
    @memset(huge, .{});
    huge[0] = .{ .bg_rgba = 0xFF112233, .attrs = sgtg2.ATTR_BG_CUSTOM };
    huge[65536] = .{ .bg_rgba = 0xFF445566, .attrs = sgtg2.ATTR_BG_CUSTOM };
    var small_out: [4]core.BgRun = undefined;
    const n_huge = core.coalesceRowBg(huge, &small_out);
    try std.testing.expect(n_huge >= 1 and n_huge <= 4);
}

test "PBT: SGTG2 scanFrameZeroAlloc resists hostile SHM headers and seqlock races" {
    const sgtg2 = @import("sgtg2");
    const core = @import("render/sgtg2_core.zig");
    const cfg = TestCfg.init("sgtg2-scan", "SEGEL_SGTG2_SEED", 0x5672_0003, "SEGEL_SGTG2_CASES", 300);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const rnd = prng.random();

    const slab = try std.heap.page_allocator.create(sgtg2.Sgtg2Slab);
    defer std.heap.page_allocator.destroy(slab);

    // 1. Direct regression probes: prev_gen == maxInt(u64) and cols == 0 with rows > 0
    {
        @memset(std.mem.asBytes(slab), 0);
        var w = sgtg2.SlabWriter.init(slab, 1);
        const slot = w.beginFrame();
        slot.meta.flags = sgtg2.FLAG_READY;
        slot.meta.cols = 0;
        slot.meta.rows = 512; // passes validateMeta (0 * 512 == 0 <= MAX_CELLS, rows <= MAX_ROWS)
        slot.meta.cell_count = 0;
        _ = w.commitFrame();
        const s_max = core.scanFrameZeroAlloc(slab, std.math.maxInt(u64));
        try std.testing.expect(s_max.valid);
        try std.testing.expectEqual(@as(u32, 0), s_max.dirty_rows);
        try std.testing.expectEqual(@as(u32, 0), s_max.bg_runs);

        // cols = 0, rows = 65535 -> rejected by validateMeta
        slab.slots[slab.hdr.published_slot].meta.rows = 65535;
        try std.testing.expect(!core.scanFrameZeroAlloc(slab, 0).valid);
    }

    // 2. Odd seqlock on published slot falls back to previous valid slot
    {
        @memset(std.mem.asBytes(slab), 0);
        var w = sgtg2.SlabWriter.init(slab, 2);
        {
            const sl = w.beginFrame();
            sl.meta.flags = sgtg2.FLAG_READY | sgtg2.FLAG_FULL_DAMAGE;
            sl.meta.cols = 2;
            sl.meta.rows = 2;
            sl.meta.cell_count = 4;
            _ = w.commitFrame();
        }
        {
            const sl = w.beginFrame();
            sl.meta.flags = sgtg2.FLAG_READY | sgtg2.FLAG_FULL_DAMAGE;
            sl.meta.cols = 3;
            sl.meta.rows = 2;
            sl.meta.cell_count = 6;
            _ = w.commitFrame();
        }
        // Mark current published slot mid-write (odd seq): reader should fall back to previous slot
        const pub_s = slab.hdr.published_slot;
        slab.hdr.slot_seq[pub_s] |= 1;
        const fb = core.scanFrameZeroAlloc(slab, 0);
        try std.testing.expect(fb.valid);
        try std.testing.expectEqual(@as(u64, 1), fb.frame_gen);
    }

    // 3. Randomized hostile header fuzz
    var reach_valid: usize = 0;
    var reach_invalid: usize = 0;
    var reach_oob_span: usize = 0;
    var reach_incremental: usize = 0;

    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        @memset(std.mem.asBytes(slab), 0);
        slab.hdr.magic = if (rnd.uintLessThan(u8, 10) == 0) rnd.int(u32) else sgtg2.MAGIC;
        slab.hdr.version = if (rnd.uintLessThan(u8, 10) == 0) rnd.int(u32) else sgtg2.VERSION;
        slab.hdr.slot_stride = if (rnd.uintLessThan(u8, 10) == 0) rnd.int(u32) else @sizeOf(sgtg2.FrameSlot);
        slab.hdr.published_slot = rnd.uintLessThan(u32, 6); // includes >= SLOTS (mod SLOTS)
        const si = slab.hdr.published_slot % sgtg2.SLOTS;
        slab.hdr.slot_seq[si] = switch (rnd.uintLessThan(u8, 5)) {
            0 => 0,
            1 => 3, // odd
            else => 2,
        };
        const slot = &slab.slots[si];
        slot.meta.frame_gen = switch (rnd.uintLessThan(u8, 4)) {
            0 => 0,
            1 => 2,
            2 => std.math.maxInt(u64),
            else => rnd.intRangeAtMost(u64, 1, 100),
        };
        slot.meta.flags = if (rnd.uintLessThan(u8, 5) == 0) 0 else (sgtg2.FLAG_READY | (if (rnd.boolean()) sgtg2.FLAG_FULL_DAMAGE else 0));
        slot.meta.cols = switch (rnd.uintLessThan(u8, 6)) {
            0 => 0,
            1 => 65535,
            else => rnd.intRangeAtMost(u16, 1, 80),
        };
        slot.meta.rows = switch (rnd.uintLessThan(u8, 6)) {
            0 => 0,
            1 => 65535,
            2 => sgtg2.MAX_ROWS,
            else => rnd.intRangeAtMost(u16, 1, 40),
        };
        slot.meta.cell_count = switch (rnd.uintLessThan(u8, 5)) {
            0 => 0,
            1 => sgtg2.MAX_CELLS + 1,
            else => @intCast(@min(@as(usize, slot.meta.cols) * @as(usize, slot.meta.rows), sgtg2.MAX_CELLS)),
        };
        slot.meta.utf8_len = switch (rnd.uintLessThan(u8, 5)) {
            0 => 0,
            1 => sgtg2.MAX_UTF8_BYTES + 1,
            else => rnd.intRangeAtMost(u32, 1, 1024),
        };
        slot.meta.span_count = switch (rnd.uintLessThan(u8, 5)) {
            0 => 0,
            1 => sgtg2.MAX_SPANS + 1,
            else => rnd.intRangeAtMost(u32, 1, 32),
        };
        for (0..@min(slot.meta.span_count, sgtg2.MAX_SPANS)) |k| {
            slot.spans[k] = .{
                .utf8_off = if (rnd.boolean()) std.math.maxInt(u32) else rnd.uintAtMost(u32, 2048),
                .utf8_len = rnd.uintAtMost(u16, 256),
            };
        }
        slot.meta.row_dirty = @splat(0);
        if (slot.meta.rows > 0 and slot.meta.rows <= sgtg2.MAX_ROWS) {
            slot.meta.markRowDirty(rnd.uintLessThan(usize, slot.meta.rows));
        }

        const prev_gen: u64 = switch (rnd.uintLessThan(u8, 4)) {
            0 => 0,
            1 => std.math.maxInt(u64),
            2 => if (slot.meta.frame_gen > 0) slot.meta.frame_gen - 1 else 0,
            else => rnd.int(u64),
        };

        const res = core.scanFrameZeroAlloc(slab, prev_gen);
        if (res.valid) {
            reach_valid += 1;
            try std.testing.expectEqual(slot.meta.span_count, res.valid_spans + res.invalid_spans);
            if (res.invalid_spans > 0) reach_oob_span += 1;
            if (slot.meta.cols == 0) try std.testing.expectEqual(@as(u32, 0), res.dirty_rows);
            try std.testing.expect(res.dirty_rows <= slot.meta.rows);
            if (prev_gen > 0 and prev_gen < std.math.maxInt(u64) and slot.meta.frame_gen == prev_gen + 1 and (slot.meta.flags & sgtg2.FLAG_FULL_DAMAGE) == 0 and slot.meta.cols > 0 and slot.meta.rows > 1) {
                reach_incremental += 1;
                try std.testing.expect(res.dirty_rows <= 1);
            }
        } else {
            reach_invalid += 1;
        }
    }
    try std.testing.expect(reach_valid > 0);
    try std.testing.expect(reach_invalid > 0);
    try std.testing.expect(reach_oob_span > 0);
    try std.testing.expect(reach_incremental > 0);
}

test "PBT: IPC OutBuf append/flush/compact/realloc and Full atomicity" {
    const cfg = TestCfg.init("ipc-outbuf", "SEGEL_IPC_SEED", 0x1bc0_0001, "SEGEL_IPC_CASES", 100);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const rnd = prng.random();

    var reach_full: usize = 0;
    var reach_compact: usize = 0;
    var reach_grow: usize = 0;
    var reach_shrink: usize = 0;
    var reach_partial: usize = 0;

    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        var fds: [2]std.posix.fd_t = undefined;
        try std.testing.expectEqual(@as(usize, 0), std.os.linux.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &fds));
        defer sys.close(fds[0]);
        defer sys.close(fds[1]);

        // Small socket buffers so partial flushes happen reliably.
        const sz: c_int = 4096;
        _ = std.os.linux.setsockopt(fds[0], std.posix.SOL.SOCKET, std.posix.SO.SNDBUF, std.mem.asBytes(&sz), @sizeOf(c_int));
        _ = std.os.linux.setsockopt(fds[1], std.posix.SOL.SOCKET, std.posix.SO.RCVBUF, std.mem.asBytes(&sz), @sizeOf(c_int));

        var o = ipc_mod.OutBuf{};
        defer o.deinit();
        var model = std.ArrayList(u8).empty;
        defer model.deinit(std.testing.allocator);
        var received = std.ArrayList(u8).empty;
        defer received.deinit(std.testing.allocator);

        const cap: usize = switch (rnd.uintLessThan(u8, 3)) {
            0 => 2048,
            1 => 20_000,
            else => limits.ipc_out_keep_bytes * 2,
        };
        var seq: u8 = 1;
        const tmp = try std.testing.allocator.alloc(u8, limits.ipc_out_keep_bytes + 4096);
        defer std.testing.allocator.free(tmp);
        var rbuf: [8192]u8 = undefined;

        const steps = rnd.intRangeAtMost(usize, 20, 80);
        for (0..steps) |_| {
            switch (rnd.uintLessThan(u8, 4)) {
                0, 1 => {
                    const n1 = rnd.intRangeAtMost(usize, 1, @min(tmp.len - 16, cap));
                    const n2 = if (rnd.boolean()) rnd.intRangeAtMost(usize, 0, 16) else 0;
                    for (0..n1 + n2) |k| {
                        tmp[k] = seq;
                        seq +%= 1;
                    }
                    const before_pending = o.pending();
                    const before_cap = o.data.len;
                    const before_head = o.head;
                    const res = if (n2 > 0) o.append2(tmp[0..n1], tmp[n1 .. n1 + n2], cap) else o.append(tmp[0..n1], cap);
                    if (before_pending + n1 + n2 > cap) {
                        try std.testing.expectError(error.Full, res);
                        try std.testing.expectEqual(before_pending, o.pending());
                        reach_full += 1;
                    } else {
                        try res;
                        try model.appendSlice(std.testing.allocator, tmp[0 .. n1 + n2]);
                        try std.testing.expectEqual(before_pending + n1 + n2, o.pending());
                        if (o.data.len > before_cap and before_cap > 0) reach_grow += 1;
                        if (before_head > 0 and o.head == 0) reach_compact += 1;
                    }
                },
                2 => {
                    const had_big = o.data.len > limits.ipc_out_keep_bytes;
                    const before_p = o.pending();
                    const wrote = try o.flush(fds[0]);
                    if (wrote > 0 and o.pending() > 0) reach_partial += 1;
                    try std.testing.expectEqual(before_p - wrote, o.pending());
                    if (had_big and o.pending() == 0) {
                        try std.testing.expectEqual(@as(usize, 0), o.data.len);
                        reach_shrink += 1;
                    }
                },
                else => {
                    const want = rnd.intRangeAtMost(usize, 1, rbuf.len);
                    if (std.posix.read(fds[1], rbuf[0..want])) |n| {
                        try received.appendSlice(std.testing.allocator, rbuf[0..n]);
                    } else |_| {}
                },
            }
        }
        // Drain everything and verify exact FIFO equality
        var guard: usize = 0;
        while ((o.pending() > 0 or received.items.len < model.items.len) and guard < 10000) : (guard += 1) {
            const had_big = o.data.len > limits.ipc_out_keep_bytes;
            _ = try o.flush(fds[0]);
            if (had_big and o.pending() == 0) {
                try std.testing.expectEqual(@as(usize, 0), o.data.len);
                reach_shrink += 1;
            }
            if (std.posix.read(fds[1], &rbuf)) |n| {
                if (n == 0) break;
                try received.appendSlice(std.testing.allocator, rbuf[0..n]);
            } else |_| {}
        }
        try std.testing.expectEqual(@as(usize, 0), o.pending());
        try std.testing.expectEqualSlices(u8, model.items, received.items);
    }
    try std.testing.expect(reach_full > 0);
    try std.testing.expect(reach_compact > 0);
    try std.testing.expect(reach_grow > 0);
    try std.testing.expect(reach_shrink > 0);
    try std.testing.expect(reach_partial > 0);
}

test "PBT: IPC framing around 64KB boundary, EOF half-close, backpressure, subscriber overflow, ticket wrap" {
    const cfg = TestCfg.init("ipc-framing", "SEGEL_IPC_SEED", 0x1bc0_0002, "SEGEL_IPC_CASES", 40);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const rnd = prng.random();

    // 1. Exact 65536 (Client.buf.len) boundary probe
    const boundary_lens = [_]usize{ 65533, 65534, 65535, 65536, 65537, 65538 };
    const line_buf = try std.testing.allocator.alloc(u8, 65540);
    defer std.testing.allocator.free(line_buf);
    @memset(line_buf, 'a');

    for (boundary_lens) |blen| {
        var fds: [2]std.posix.fd_t = undefined;
        try std.testing.expectEqual(@as(usize, 0), std.os.linux.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &fds));
        defer sys.close(fds[1]);
        var srv = ipc_mod.IpcServer{};
        defer srv.stop();
        srv.clients[0] = .{ .fd = fds[0], .gen = 1 };

        line_buf[blen] = '\n';
        defer line_buf[blen] = 'a';
        const wire_len = blen + 1;
        const Cap = struct {
            got_len: ?usize = null,
            fn onLine(self: *@This(), _: u64, line: []const u8) bool {
                self.got_len = line.len;
                return true;
            }
        };
        var cap = Cap{};
        var sent: usize = 0;
        var reply_buf: [256]u8 = undefined;
        var reply_len: usize = 0;
        var spins: usize = 0;
        while (spins < 5000) : (spins += 1) {
            if (sent < wire_len) {
                const chunk = @min(wire_len - sent, rnd.intRangeAtMost(usize, 1, 4096));
                if (sys.send(fds[1], line_buf[sent .. sent + chunk])) |w| {
                    sent += w;
                } else |_| {}
            } else if (spins == 200) {
                _ = sys.shutdown(fds[1], .send) catch {};
            }
            srv.drainClients(&cap, Cap.onLine, 0);
            if (std.posix.read(fds[1], reply_buf[reply_len..])) |n| {
                if (n > 0) reply_len += n else break;
            } else |_| {}
            if (cap.got_len != null or srv.clients[0].fd < 0) break;
        }
        // Client.buf is 65536 bytes: a line of <=65535 + '\n' fits in buf; >=65536 bytes before '\n' fills buf -> error!
        if (blen <= 65535) {
            try std.testing.expectEqual(@as(?usize, blen), cap.got_len);
            try std.testing.expectEqual(@as(usize, 0), reply_len);
        } else {
            // Drain any remaining error reply
            var g: usize = 0;
            while (g < 200) : (g += 1) {
                srv.drainClients(&cap, Cap.onLine, 0);
                const r = std.posix.read(fds[1], reply_buf[reply_len..]) catch break;
                if (r == 0) break;
                reply_len += r;
            }
            try std.testing.expectEqual(@as(?usize, null), cap.got_len);
            try std.testing.expect(std.mem.indexOf(u8, reply_buf[0..reply_len], "longer than 64 KB") != null);
            try std.testing.expectEqual(@as(std.posix.fd_t, -1), srv.clients[0].fd);
        }
    }

    // 2. Random chunked multi-line framing + EOF half-close + backpressure
    var reach_backpressure: usize = 0;
    var reach_eof_no_nl: usize = 0;
    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        var fds: [2]std.posix.fd_t = undefined;
        try std.testing.expectEqual(@as(usize, 0), std.os.linux.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &fds));
        defer sys.close(fds[1]);
        var srv = ipc_mod.IpcServer{};
        defer srv.stop();
        srv.clients[1] = .{ .fd = fds[0], .gen = 10 };

        const n_lines = rnd.intRangeAtMost(usize, 1, 15);
        const trailing_nl = rnd.boolean();
        if (!trailing_nl) reach_eof_no_nl += 1;

        var payload = std.ArrayList(u8).empty;
        defer payload.deinit(std.testing.allocator);
        var expected = std.ArrayList([]u8).empty;
        defer {
            for (expected.items) |s| std.testing.allocator.free(s);
            expected.deinit(std.testing.allocator);
        }
        for (0..n_lines) |li| {
            const s = try std.fmt.allocPrint(std.testing.allocator, "(line-{d}-{d})", .{ case, li });
            try expected.append(std.testing.allocator, s);
            try payload.appendSlice(std.testing.allocator, s);
            if (li + 1 < n_lines or trailing_nl) try payload.append(std.testing.allocator, '\n');
        }

        const Recv = struct {
            got: std.ArrayList([]u8) = .empty,
            r: std.Random,
            bp: *usize,
            fn onLine(self: *@This(), _: u64, line: []const u8) bool {
                if (self.r.uintLessThan(u8, 4) == 0) {
                    self.bp.* += 1;
                    return false;
                }
                const dup = std.testing.allocator.dupe(u8, line) catch unreachable;
                self.got.append(std.testing.allocator, dup) catch unreachable;
                return true;
            }
        };
        var recv = Recv{ .r = rnd, .bp = &reach_backpressure };
        defer {
            for (recv.got.items) |s| std.testing.allocator.free(s);
            recv.got.deinit(std.testing.allocator);
        }

        var off: usize = 0;
        var shut = false;
        var spins: usize = 0;
        while (spins < 5000 and recv.got.items.len < expected.items.len) : (spins += 1) {
            if (off < payload.items.len) {
                const ch = @min(payload.items.len - off, rnd.intRangeAtMost(usize, 1, 17));
                if (sys.send(fds[1], payload.items[off .. off + ch])) |w| off += w else |_| {}
            } else if (!shut) {
                try sys.shutdown(fds[1], .send);
                shut = true;
            }
            srv.drainClients(&recv, Recv.onLine, 0);
        }
        try std.testing.expectEqual(expected.items.len, recv.got.items.len);
        for (expected.items, recv.got.items) |w, g| try std.testing.expectEqualStrings(w, g);
    }
    try std.testing.expect(reach_backpressure > 0);
    try std.testing.expect(reach_eof_no_nl > 0);

    // 3. Subscriber overflow accounting: seen + dropped == total_broadcast
    {
        var fds: [2]std.posix.fd_t = undefined;
        try std.testing.expectEqual(@as(usize, 0), std.os.linux.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &fds));
        defer sys.close(fds[1]);
        const sz: c_int = 1024;
        _ = std.os.linux.setsockopt(fds[0], std.posix.SOL.SOCKET, std.posix.SO.SNDBUF, std.mem.asBytes(&sz), @sizeOf(c_int));
        _ = std.os.linux.setsockopt(fds[1], std.posix.SOL.SOCKET, std.posix.SO.RCVBUF, std.mem.asBytes(&sz), @sizeOf(c_int));
        var srv = ipc_mod.IpcServer{};
        defer srv.stop();
        srv.clients[2] = .{ .fd = fds[0], .gen = 1, .subscriber = true };

        const total_events: usize = 25000;
        var eb: [64]u8 = undefined;
        for (0..total_events) |i| {
            const line = std.fmt.bufPrint(&eb, "{{:event :t :i {d}}}\n", .{i}) catch unreachable;
            srv.broadcastEvent(line);
        }
        // Now drain reader while pumping drainClients so overflow notice flushes
        var acc = std.ArrayList(u8).empty;
        defer acc.deinit(std.testing.allocator);
        var rbuf: [8192]u8 = undefined;
        const Dummy = struct {
            fn h(_: u8, _: u64, _: []const u8) bool {
                return true;
            }
        };
        for (0..2000) |_| {
            srv.drainClients(@as(u8, 0), Dummy.h, 0);
            if (std.posix.read(fds[1], &rbuf)) |n| {
                if (n == 0) break;
                try acc.appendSlice(std.testing.allocator, rbuf[0..n]);
            } else |_| {
                if (srv.clients[2].out.pending() == 0 and srv.clients[2].dropped_events == 0) break;
            }
        }
        var seen: usize = 0;
        var dropped: usize = 0;
        var last_i: i64 = -1;
        var it = std.mem.splitScalar(u8, acc.items, '\n');
        while (it.next()) |ln| {
            if (ln.len == 0) continue;
            if (std.mem.startsWith(u8, ln, "{:event :t :i ")) {
                const end = std.mem.indexOfScalar(u8, ln, '}') orelse unreachable;
                const val = try std.fmt.parseInt(i64, ln["{:event :t :i ".len..end], 10);
                try std.testing.expect(val > last_i);
                last_i = val;
                seen += 1;
            } else if (std.mem.startsWith(u8, ln, "{:event :overflow :dropped ")) {
                const end = std.mem.indexOfScalar(u8, ln, '}') orelse unreachable;
                dropped += try std.fmt.parseInt(usize, ln["{:event :overflow :dropped ".len..end], 10);
            }
        }
        try std.testing.expect(dropped > 0);
        try std.testing.expectEqual(total_events, seen + dropped);
    }

    // 4. ticket generation wrap around maxInt(u32) -> 0
    {
        const max_g: u32 = std.math.maxInt(u32);
        const next_g: u32 = max_g +% 1;
        try std.testing.expectEqual(@as(u32, 0), next_g);
        const t1 = ipc_mod.ticket(5, max_g);
        const t2 = ipc_mod.ticket(5, next_g);
        try std.testing.expect(t1 != t2);
        try std.testing.expectEqual(@as(u64, 5), t1 & 0xff);
        try std.testing.expectEqual(@as(u32, max_g), @as(u32, @truncate(t1 >> 8)));
        try std.testing.expectEqual(@as(u32, 0), @as(u32, @truncate(t2 >> 8)));
    }
}

test "PBT: greetd.parse accept+reject and Client.next socketpair framing" {
    const greetd = @import("bridge/greetd.zig");
    const cfg = TestCfg.init("greetd", "SEGEL_GREETD_SEED", 0x67ee_0001, "SEGEL_GREETD_CASES", 200);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const rnd = prng.random();

    // 1. greetd.parse accept + reject PBT
    var scratch: [8192]u8 = undefined;
    var json_buf: [2048]u8 = undefined;
    var reach_ok: [4]usize = @splat(0); // success, auth_message, error, bad-json
    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        switch (rnd.uintLessThan(u8, 4)) {
            0 => {
                const r = greetd.parse("{\"type\":\"success\",\"extra\":123}", &scratch);
                try std.testing.expectEqual(greetd.Reply.Kind.success, r.kind);
                reach_ok[0] += 1;
            },
            1 => {
                const subs = [_][]const u8{ "secret", "visible", "info", "error" };
                const st = subs[rnd.uintLessThan(usize, subs.len)];
                const msg = try std.fmt.bufPrint(&json_buf, "{{\"type\":\"auth_message\",\"auth_message_type\":\"{s}\",\"auth_message\":\"Prompt {d}\"}}", .{ st, case });
                const r = greetd.parse(msg, &scratch);
                try std.testing.expectEqual(greetd.Reply.Kind.auth_message, r.kind);
                try std.testing.expectEqualStrings(st, r.subtype);
                reach_ok[1] += 1;
            },
            2 => {
                const subs = [_][]const u8{ "auth_error", "error" };
                const st = subs[rnd.uintLessThan(usize, subs.len)];
                const msg = try std.fmt.bufPrint(&json_buf, "{{\"type\":\"error\",\"error_type\":\"{s}\",\"description\":\"err {d}\"}}", .{ st, case });
                const r = greetd.parse(msg, &scratch);
                try std.testing.expectEqual(greetd.Reply.Kind.@"error", r.kind);
                try std.testing.expectEqualStrings(st, r.subtype);
                reach_ok[2] += 1;
            },
            else => {
                const n = rnd.uintAtMost(usize, 256);
                for (0..n) |i| json_buf[i] = rnd.int(u8);
                // Random garbage must never panic; if invalid JSON, returns .error
                const r = greetd.parse(json_buf[0..n], &scratch);
                try std.testing.expect(r.kind == .@"error" or r.kind == .success or r.kind == .auth_message);
                reach_ok[3] += 1;
            },
        }
    }
    for (reach_ok) |c| try std.testing.expect(c > 0);

    // 2. Client.next framing over Unix socketpair: fragmented & coalesced valid frames
    for (0..@min(cfg.cases, 60)) |case| {
        errdefer cfg.noteFail(case);
        var fds: [2]std.posix.fd_t = undefined;
        try std.testing.expectEqual(@as(usize, 0), std.os.linux.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &fds));
        defer sys.close(fds[1]);
        var cl = greetd.Client{ .fd = fds[0] };
        defer cl.close();

        const n_frames = rnd.intRangeAtMost(usize, 1, 5);
        var stream = std.ArrayList(u8).empty;
        defer stream.deinit(std.testing.allocator);
        var kinds: [5]greetd.Reply.Kind = undefined;
        for (0..n_frames) |fi| {
            const k = rnd.uintLessThan(u8, 3);
            const body: []const u8 = switch (k) {
                0 => blk: {
                    kinds[fi] = .success;
                    break :blk "{\"type\":\"success\"}";
                },
                1 => blk: {
                    kinds[fi] = .auth_message;
                    break :blk "{\"type\":\"auth_message\",\"auth_message_type\":\"secret\",\"auth_message\":\"pw\"}";
                },
                else => blk: {
                    kinds[fi] = .@"error";
                    break :blk "{\"type\":\"error\",\"error_type\":\"auth_error\",\"description\":\"no\"}";
                },
            };
            var hdr: [4]u8 = undefined;
            std.mem.writeInt(u32, &hdr, @intCast(body.len), .native);
            try stream.appendSlice(std.testing.allocator, &hdr);
            try stream.appendSlice(std.testing.allocator, body);
        }
        // Write either coalesced (all at once) or fragmented (1..7 byte chunks)
        const coalesced = (case % 2 == 0);
        var off: usize = 0;
        var got_n: usize = 0;
        var spins: usize = 0;
        while (got_n < n_frames and spins < 5000) : (spins += 1) {
            if (off < stream.items.len) {
                const ch = if (coalesced) stream.items.len - off else @min(stream.items.len - off, rnd.intRangeAtMost(usize, 1, 7));
                if (sys.send(fds[1], stream.items[off .. off + ch])) |w| off += w else |_| {}
            }
            while (cl.next(&scratch)) |rep| {
                try std.testing.expectEqual(kinds[got_n], rep.kind);
                got_n += 1;
            }
        }
        try std.testing.expectEqual(n_frames, got_n);
    }

    // 3. Immediate flen > frame_max rejection (both standalone AND coalesced right after a valid frame!)
    {
        var fds: [2]std.posix.fd_t = undefined;
        try std.testing.expectEqual(@as(usize, 0), std.os.linux.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &fds));
        defer sys.close(fds[1]);
        var cl = greetd.Client{ .fd = fds[0] };
        defer cl.close();

        const ok_body = "{\"type\":\"success\"}";
        var pkt: [4 + ok_body.len + 4]u8 = undefined;
        std.mem.writeInt(u32, pkt[0..4], @intCast(ok_body.len), .native);
        @memcpy(pkt[4 .. 4 + ok_body.len], ok_body);
        // Second frame header declares flen > frame_max with NO body bytes following!
        std.mem.writeInt(u32, pkt[4 + ok_body.len ..][0..4], greetd.frame_max + 1, .native);
        _ = try sys.send(fds[1], &pkt);

        const r1 = cl.next(&scratch).?;
        try std.testing.expectEqual(greetd.Reply.Kind.success, r1.kind);
        // Next call MUST reject immediately with .lost without waiting for more bytes!
        const r2 = cl.next(&scratch);
        try std.testing.expect(r2 != null);
        try std.testing.expectEqual(greetd.Reply.Kind.lost, r2.?.kind);
        try std.testing.expect(!cl.connected());
    }

    // 4. EOF mid-frame -> .lost
    {
        var fds: [2]std.posix.fd_t = undefined;
        try std.testing.expectEqual(@as(usize, 0), std.os.linux.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &fds));
        var cl = greetd.Client{ .fd = fds[0] };
        defer cl.close();
        var hdr: [4]u8 = undefined;
        std.mem.writeInt(u32, &hdr, 20, .native);
        _ = try sys.send(fds[1], &hdr);
        _ = try sys.send(fds[1], "{\"type\":");
        sys.close(fds[1]);
        // First read gets partial bytes -> null; second read sees EOF -> .lost
        var saw_lost = false;
        for (0..4) |_| {
            if (cl.next(&scratch)) |r| {
                try std.testing.expectEqual(greetd.Reply.Kind.lost, r.kind);
                saw_lost = true;
                break;
            }
        }
        try std.testing.expect(saw_lost);
    }
}

test "PBT: Router behavioral invariants (multi-hold release, repeat app-routes, press/release conservation)" {
    const cfg = TestCfg.init("router-behav", "SEGEL_ROUTER_SEED", 0x7007_0001, "SEGEL_ROUTER_CASES", 200);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const rnd = prng.random();

    // 1. Multi-hold modifier release: SUPER+M and SUPER+D both held -> releasing SUPER ends BOTH!
    {
        var r = Router{};
        try r.addBinding(.{ .id = 1, .mods = Mod.super, .keycode = 50, .kind = .hold }); // SUPER+M
        try r.addBinding(.{ .id = 2, .mods = Mod.super, .keycode = 32, .kind = .hold }); // SUPER+D
        try std.testing.expectEqual(router_mod.Decision.forward, r.process("app", Mod.super, Key.lmeta, true, false));
        try std.testing.expectEqual(router_mod.Decision{ .hold_start = 1 }, r.process("app", Mod.super, 50, true, false));
        try std.testing.expectEqual(router_mod.Decision{ .hold_start = 2 }, r.process("app", Mod.super, 32, true, false));
        try std.testing.expectEqual(@as(usize, 2), r.activeHoldCount());

        var ended: [8]u32 = undefined;
        var n_ended: usize = 0;
        const d = r.process("app", 0, Key.lmeta, false, false);
        try std.testing.expect(d == .hold_end);
        ended[n_ended] = d.hold_end;
        n_ended += 1;
        while (r.drainHoldRelease(Key.lmeta)) |hid| {
            ended[n_ended] = hid;
            n_ended += 1;
        }
        try std.testing.expectEqual(@as(usize, 2), n_ended);
        try std.testing.expectEqual(@as(usize, 0), r.activeHoldCount());
    }

    // 2. Key repeat respects app-routes
    {
        var r = Router{};
        try r.addAppRoute("google-chrome", Mod.ctrl, 38, .remap, Mod.ctrl | Mod.shift, 35, 0, 0);
        try r.addAppRoute("dev.engstrand.Kaj", Mod.alt, 57, .pass, 0, 0, 0, 0);
        try r.addAppRoute("", Mod.alt, 57, .action, 0, 0, 0, 77);
        // Global repeating binding on Alt+Space (should NOT hijack :pass route on repeat!)
        try r.addBinding(.{ .id = 88, .mods = Mod.alt, .keycode = 57, .repeating = true });

        // Chrome remap press -> remap_send; repeat -> swallow (NOT raw forward!)
        try std.testing.expectEqual(router_mod.Decision{ .remap_send = .{ .mods = Mod.ctrl | Mod.shift, .keycode = 35 } }, r.process("google-chrome", Mod.ctrl, 38, true, false));
        try std.testing.expectEqual(router_mod.Decision.swallow, r.process("google-chrome", Mod.ctrl, 38, true, true));

        // Kaj :pass route press -> forward; repeat -> forward (NOT global bind 88!)
        try std.testing.expectEqual(router_mod.Decision.forward, r.process("dev.engstrand.Kaj", Mod.alt, 57, true, false));
        try std.testing.expectEqual(router_mod.Decision.forward, r.process("dev.engstrand.Kaj", Mod.alt, 57, true, true));

        // Catch-all :action route press -> bind_fire 77; repeat -> swallow (NOT global bind 88!)
        try std.testing.expectEqual(router_mod.Decision{ .bind_fire = 77 }, r.process("other", Mod.alt, 57, true, false));
        try std.testing.expectEqual(router_mod.Decision.swallow, r.process("other", Mod.alt, 57, true, true));
    }

    // 3. Randomized press/release conservation & escape hatch immunity
    var reach_fwd_rel: usize = 0;
    var reach_con_rel: usize = 0;
    var reach_escape: usize = 0;
    const classes = [_][]const u8{ "google-chrome", "dev.engstrand.Kaj", "foot" };
    const r = try std.testing.allocator.create(Router);
    defer std.testing.allocator.destroy(r);

    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        r.* = .{};
        try r.addBinding(.{ .id = 1, .mods = Mod.super, .keycode = 50, .kind = .hold });
        try r.addBinding(.{ .id = 2, .mods = Mod.super, .keycode = 32, .kind = .hold });
        try r.addBinding(.{ .id = 3, .mods = Mod.alt, .keycode = 3, .kind = .press });
        try r.addAppRoute("google-chrome", Mod.ctrl, 38, .remap, Mod.ctrl | Mod.shift, 35, 0, 0);
        try r.addAppRoute("dev.engstrand.Kaj", Mod.alt, 57, .pass, 0, 0, 0, 0);

        // Track what the client actually saw pressed for keycodes 0..127
        var client_down: [128]bool = @splat(false);
        var segel_down: [128]bool = @splat(false);

        for (0..80) |_| {
            switch (rnd.uintLessThan(u8, 6)) {
                0 => r.overlay_grab = rnd.boolean(),
                1 => r.session_locked = rnd.boolean(),
                2 => {
                    // Escape hatch must ALWAYS work regardless of overlay/lock
                    const vt = rnd.intRangeAtMost(u32, 0, 5);
                    const d = r.process("foot", Mod.ctrl | Mod.alt, Key.f1 + vt, true, false);
                    try std.testing.expectEqual(router_mod.Decision{ .vt_switch = @intCast(vt + 1) }, d);
                    segel_down[Key.f1 + vt] = true;
                    client_down[Key.f1 + vt] = false;
                    reach_escape += 1;
                },
                else => {
                    const pool = [_]u32{ 3, 30, 31, 32, 38, 50, 57, Key.lmeta };
                    const kc = pool[rnd.uintLessThan(usize, pool.len)];
                    const cls = classes[rnd.uintLessThan(usize, classes.len)];
                    const md_pool = [_]u8{ 0, Mod.alt, Mod.ctrl, Mod.super };
                    const md = md_pool[rnd.uintLessThan(usize, md_pool.len)];
                    const pressed = !(client_down[kc] or segel_down[kc]);
                    const d = r.process(cls, md, kc, pressed, false);
                    if (pressed) {
                        if (d == .forward) {
                            client_down[kc] = true;
                            segel_down[kc] = false;
                        } else {
                            segel_down[kc] = true;
                            client_down[kc] = false;
                        }
                    } else {
                        if (client_down[kc]) {
                            // Release of a forwarded press MUST be forward or hold_end (never silently swallowed!)
                            try std.testing.expect(d == .forward or d == .hold_end);
                            client_down[kc] = false;
                            reach_fwd_rel += 1;
                        } else if (segel_down[kc]) {
                            // Release of a consumed press MUST NEVER leak as .forward to client!
                            try std.testing.expect(d != .forward);
                            segel_down[kc] = false;
                            reach_con_rel += 1;
                        }
                        if (d == .hold_end) {
                            while (r.drainHoldRelease(kc) != null) {}
                        }
                    }
                },
            }
        }
    }
    try std.testing.expect(reach_fwd_rel > 0);
    try std.testing.expect(reach_con_rel > 0);
    try std.testing.expect(reach_escape > 0);
}

test "PBT: Presence (>8 outputs), Plane (insideRim negative scale, cropToOutput, configKey), extreme coords" {
    const plane = @import("render/plane.zig");
    const clip = @import("render/clip.zig");
    const cfg = TestCfg.init("bounds", "SEGEL_BOUNDS_SEED", 0xB000_0001, "SEGEL_BOUNDS_CASES", 1000);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const rnd = prng.random();

    // 1. presence.outputsOf with >8 outputs must not panic (ignores slots >= 8)
    {
        var outs: [12]?presence.Box = @splat(.{ .x = 0, .y = 0, .w = 100, .h = 100 });
        const b = presence.Box{ .x = 10, .y = 10, .w = 20, .h = 20 };
        const m = presence.outputsOf(b, &outs);
        try std.testing.expectEqual(@as(presence.Mask, 0xff), m);
    }

    // 2. plane.insideRim with negative, zero, NaN, inf, and huge scales must stay contained inside r
    {
        const r = clip.Box{ .x = 10, .y = 20, .w = 1000, .h = 800 };
        const bad_scales = [_]f32{ -10.0, -1.0, -0.001, 0.0, -0.0, std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), 1e12 };
        for (bad_scales) |sc| {
            const inner = plane.insideRim(r, sc);
            try std.testing.expect(r.contains(inner));
            try std.testing.expect(inner.w >= 0 and inner.h >= 0);
        }
    }

    // 3. plane.cropToOutput and configKey PBTs
    var reach_cropped: usize = 0;
    var reach_culled: usize = 0;
    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        const out = clip.Box{ .x = 0, .y = 0, .w = rnd.intRangeAtMost(i32, 100, 3840), .h = rnd.intRangeAtMost(i32, 100, 2160) };
        const dst = clip.Box{
            .x = rnd.intRangeAtMost(i32, -500, 4000),
            .y = rnd.intRangeAtMost(i32, -500, 2500),
            .w = rnd.intRangeAtMost(i32, -10, 2000),
            .h = rnd.intRangeAtMost(i32, -10, 1500),
        };
        const src = plane.FBox{
            .x = 0,
            .y = 0,
            .w = @floatFromInt(rnd.intRangeAtMost(i32, 1, 3840)),
            .h = @floatFromInt(rnd.intRangeAtMost(i32, 1, 2160)),
        };
        if (plane.cropToOutput(dst, src, out)) |res| {
            reach_cropped += 1;
            try std.testing.expect(!res.dst.empty());
            try std.testing.expect(out.contains(res.dst));
            try std.testing.expect(dst.contains(res.dst));
            try std.testing.expect(res.src.x >= -1e-6 and res.src.y >= -1e-6);
            try std.testing.expect(res.src.w > 0 and res.src.h > 0);
            try std.testing.expect(res.src.x + res.src.w <= src.w + 1e-4);
            try std.testing.expect(res.src.y + res.src.h <= src.h + 1e-4);
        } else {
            reach_culled += 1;
        }

        // configKey differentiation: flipping each field produces a different key
        const bw = rnd.intRangeAtMost(i32, 1, 4096);
        const bh = rnd.intRangeAtMost(i32, 1, 4096);
        const fourcc = if (rnd.boolean()) plane.fourcc_nv12 else plane.fourcc_p010;
        const mod = rnd.int(u64);
        const kbox = clip.Box{ .x = 0, .y = 0, .w = rnd.intRangeAtMost(i32, 1, 4096), .h = rnd.intRangeAtMost(i32, 1, 4096) };
        const base_k = plane.configKey(bw, bh, fourcc, mod, kbox);
        try std.testing.expect(base_k != plane.configKey(bw + 1, bh, fourcc, mod, kbox));
        try std.testing.expect(base_k != plane.configKey(bw, bh + 1, fourcc, mod, kbox));
        try std.testing.expect(base_k != plane.configKey(bw, bh, fourcc ^ 1, mod, kbox));
        try std.testing.expect(base_k != plane.configKey(bw, bh, fourcc, mod ^ 1, kbox));
        try std.testing.expect(base_k != plane.configKey(bw, bh, fourcc, mod, .{ .x = 0, .y = 0, .w = kbox.w + 1, .h = kbox.h }));
        try std.testing.expect(base_k != plane.configKey(bw, bh, fourcc, mod, .{ .x = 0, .y = 0, .w = kbox.w, .h = kbox.h + 1 }));
    }
    try std.testing.expect(reach_cropped > 0);
    try std.testing.expect(reach_culled > 0);
}

test "Pure Zig/Malm D-Bus wire framing bounds and alignment" {
    const dw = @import("bridge/dbus_wire_malm.zig");
    try std.testing.expectEqual(@as(usize, 0), dw.align4(0));
    try std.testing.expectEqual(@as(usize, 4), dw.align4(1));
    try std.testing.expectEqual(@as(usize, 8), dw.align8(5));
    const fb = dw.frame_bounds('l', 1, 20, 12, 48);
    try std.testing.expect(fb.valid);
    try std.testing.expect(!fb.complete);
    try std.testing.expectEqual(@as(usize, 36), fb.fields_end);
    try std.testing.expectEqual(@as(usize, 40), fb.body_start);
    try std.testing.expectEqual(@as(usize, 52), fb.total_len);
    try std.testing.expect(dw.frame_bounds('l', 1, 20, 12, 52).complete);
    try std.testing.expect(!dw.frame_bounds('B', 1, 20, 12, 64).valid);
}

test "Pure Zig image decoder: valid PNG + corrupt JPEG/PNG rejection" {
    const img = @import("render/image.zig");
    // Minimal 1x1 red RGBA PNG (67 bytes)
    const png_1x1_red = [_]u8{
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
        0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
        0x89, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x44, 0x41,
        0x54, 0x78, 0x9C, 0x63, 0xF8, 0xCF, 0xC0, 0xF0,
        0x1F, 0x00, 0x05, 0x00, 0x01, 0xFF, 0x89, 0x99,
        0x3D, 0x1D, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45,
        0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
    };
    var dec = try img.decodeRgba(std.testing.allocator, &png_1x1_red);
    defer dec.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 1), dec.width);
    try std.testing.expectEqual(@as(u32, 1), dec.height);
    try std.testing.expectEqual(@as(u8, 255), dec.pixels[0]); // R
    try std.testing.expectEqual(@as(u8, 0), dec.pixels[1]); // G
    try std.testing.expectEqual(@as(u8, 0), dec.pixels[2]); // B
    try std.testing.expectEqual(@as(u8, 255), dec.pixels[3]); // A

    // Corrupt inputs must return an error, never abort/exit
    try std.testing.expectError(error.InvalidHeader, img.decodeRgb(std.testing.allocator, "not-an-image"));
    try std.testing.expectError(error.InvalidHeader, img.decodeJpegRgb(std.testing.allocator, &.{ 0xFF, 0xD8, 0xFF, 0xD9 }));
}

test "font fallback scan finds a face for a glyph the primary font lacks in symlinked Guix font dirs" {
    const scan = @import("render/font_scan.zig");
    const paths = @import("paths.zig");
    // Guix profiles expose fonts only as symlinks into /gnu/store; the scanner must follow them.
    const dir = paths.system_fonts_truetype;
    const probe = paths.system_fonts_truetype ++ "/DejaVuSansMono.ttf";
    const pf = scan.loadFontFile(probe) orelse return; // host without DejaVu: nothing to check
    defer scan.destroy(pf);
    if (!pf.hasChar(0x25D0)) return;
    // U+25D0 ◐ is varv's working spinner; JetBrains Mono has no glyph for it.
    const f = scan.findFontInDirs(&.{dir}, 0x25D0, false) orelse return error.TestUnexpectedResult;
    defer scan.destroy(f);
    try std.testing.expect(f.hasChar(0x25D0));
}

test "Pure Zig/Malm TrueType rasterizer, GSUB emoji shaper, and CBDT PNG colour strikes" {
    const ttf = @import("render/ttf.zig");
    const paths = @import("paths.zig");
    const gpa = std.testing.allocator;

    // Test real JetBrainsMono-Regular.ttf if present on host
    if (sys.open(paths.system_fonts_truetype ++ "/JetBrainsMono-Regular.ttf", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0)) |fd| {
        defer sys.close(fd);
        const st = try sys.fstat(fd);
        const bytes = try gpa.alloc(u8, @intCast(st.size));
        defer gpa.free(bytes);
        var off: usize = 0;
        while (off < bytes.len) {
            const n = try sys.pread(fd, bytes[off..], off);
            if (n == 0) break;
            off += n;
        }
        var face = ttf.FontFace.initFromBytes(bytes, false) orelse return error.TestUnexpectedResult;
        try std.testing.expect(face.is_scalable);
        const gid_a = face.glyphIndex('A');
        try std.testing.expect(gid_a != 0);
        const ag = face.rasterizeAlpha(gpa, gid_a, 24) orelse return error.TestUnexpectedResult;
        defer gpa.free(ag.pixels);
        try std.testing.expect(ag.width >= 8 and ag.height >= 12);
        try std.testing.expect(ag.advance_x > 8.0);
        var nonzero: usize = 0;
        for (ag.pixels) |p| if (p > 128) {
            nonzero += 1;
        };
        try std.testing.expect(nonzero > 20);
    } else |_| {}

    // Test real NotoColorEmoji.ttf GSUB ZWJ/flag/keycap shaping + CBDT PNG decode
    if (sys.open(paths.system_fonts_truetype ++ "/NotoColorEmoji.ttf", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0)) |fd| {
        defer sys.close(fd);
        const st = try sys.fstat(fd);
        const bytes = try gpa.alloc(u8, @intCast(st.size));
        defer gpa.free(bytes);
        var off: usize = 0;
        while (off < bytes.len) {
            const n = try sys.pread(fd, bytes[off..], off);
            if (n == 0) break;
            off += n;
        }
        var ef = ttf.FontFace.initFromBytes(bytes, false) orelse return error.TestUnexpectedResult;
        try std.testing.expect(ef.is_color);
        try std.testing.expect(ef.best_strike_ppem >= 64);

        // Flag sequence: Swedish flag 🇸🇪 (U+1F1F8 U+1F1EA) shapes via GSUB to 1 glyph
        var flag_gids = [_]u16{ ef.glyphIndex(0x1F1F8), ef.glyphIndex(0x1F1EA) };
        const n_flag = ef.shapeGsub(&flag_gids, 2);
        try std.testing.expectEqual(@as(usize, 1), n_flag);

        const cg = ef.loadColorBitmap(gpa, flag_gids[0]) orelse return error.TestUnexpectedResult;
        defer gpa.free(cg.pixels);
        try std.testing.expect(cg.width >= 64 and cg.height >= 64);
    } else |_| {}
}

test "Direct M1 evdev Force Touch trackpad, palm rejection, gestures, and Malm keymap" {
    const evdev = @import("input/evdev.zig");
    const km = @import("input/keymap_malm.zig");
    const tp_mod = @import("input/touchpad.zig");

    var dev: evdev.EvdevDevice = .{
        .kind = .touchpad,
        .cal_x = .{ .min = 0, .max = 10260, .res_per_mm = 90.0 },
        .cal_y = .{ .min = 0, .max = 6750, .res_per_mm = 90.0 },
    };
    dev.tp.width_mm = dev.cal_x.spanMm();
    dev.tp.height_mm = dev.cal_y.spanMm();
    const cfg: tp_mod.Config = .{};
    var out: [8]evdev.EmittedEvent = undefined;

    // 1. Single finger pointer motion + Apple Force Touch deep click with hysteresis
    const evs1 = [_]evdev.InputEvent{
        .{ .tv_sec = 1, .tv_usec = 0, .type = evdev.EV_ABS, .code = evdev.ABS_MT_SLOT, .value = 0 },
        .{ .tv_sec = 1, .tv_usec = 0, .type = evdev.EV_ABS, .code = evdev.ABS_MT_TRACKING_ID, .value = 10 },
        .{ .tv_sec = 1, .tv_usec = 0, .type = evdev.EV_ABS, .code = evdev.ABS_MT_POSITION_X, .value = 4500 },
        .{ .tv_sec = 1, .tv_usec = 0, .type = evdev.EV_ABS, .code = evdev.ABS_MT_POSITION_Y, .value = 3000 },
        .{ .tv_sec = 1, .tv_usec = 0, .type = evdev.EV_ABS, .code = evdev.ABS_MT_PRESSURE, .value = 50 },
        .{ .tv_sec = 1, .tv_usec = 0, .type = evdev.EV_SYN, .code = evdev.SYN_REPORT, .value = 0 },
        // Move +10 mm X and press deep (Force Touch pressure = 210 >= 180)
        .{ .tv_sec = 1, .tv_usec = 16000, .type = evdev.EV_ABS, .code = evdev.ABS_MT_POSITION_X, .value = 5400 },
        .{ .tv_sec = 1, .tv_usec = 16000, .type = evdev.EV_ABS, .code = evdev.ABS_MT_PRESSURE, .value = 210 },
        .{ .tv_sec = 1, .tv_usec = 16000, .type = evdev.EV_SYN, .code = evdev.SYN_REPORT, .value = 0 },
    };
    var saw_motion = false;
    var saw_force = false;
    for (evs1) |e| {
        const n = dev.processEvent(e, cfg, 0.0, true, &out);
        for (out[0..n]) |em| switch (em) {
            .pointer_motion => |m| if (m.dx > 10.0) {
                saw_motion = true;
            },
            .force_click => |fc| if (fc.fingers == 1) {
                saw_force = true;
            },
            else => {},
        };
    }
    try std.testing.expect(saw_motion);
    try std.testing.expect(saw_force);

    // 2. Lift finger, then palm contact (major = 25mm > 18mm) must be rejected
    _ = dev.processEvent(.{ .tv_sec = 2, .tv_usec = 0, .type = evdev.EV_ABS, .code = evdev.ABS_MT_TRACKING_ID, .value = -1 }, cfg, 0, true, &out);
    _ = dev.processEvent(.{ .tv_sec = 2, .tv_usec = 0, .type = evdev.EV_SYN, .code = evdev.SYN_REPORT, .value = 0 }, cfg, 0, true, &out);

    _ = dev.processEvent(.{ .tv_sec = 2, .tv_usec = 10000, .type = evdev.EV_ABS, .code = evdev.ABS_MT_TRACKING_ID, .value = 11 }, cfg, 0, true, &out);
    _ = dev.processEvent(.{ .tv_sec = 2, .tv_usec = 10000, .type = evdev.EV_ABS, .code = evdev.ABS_MT_POSITION_X, .value = 4500 }, cfg, 0, true, &out);
    _ = dev.processEvent(.{ .tv_sec = 2, .tv_usec = 10000, .type = evdev.EV_ABS, .code = evdev.ABS_MT_TOUCH_MAJOR, .value = 2250 }, cfg, 0, true, &out); // 25mm
    const n_palm = dev.processEvent(.{ .tv_sec = 2, .tv_usec = 10000, .type = evdev.EV_SYN, .code = evdev.SYN_REPORT, .value = 0 }, cfg, 0, true, &out);
    try std.testing.expectEqual(@as(usize, 0), n_palm);

    // 3. Verified Malm keymap: US + SE layouts + zero stuck-modifier invariant
    var mst: km.ModState = .{ .layout = .se };
    _ = km.mod_update(&mst, 42, true); // LShift down
    _ = km.mod_update(&mst, 54, true); // RShift down
    _ = km.mod_update(&mst, 42, false); // LShift up -> Shift MUST still be active!
    try std.testing.expect(km.is_shift(km.mod_mask(&mst)));
    try std.testing.expectEqual(@as(u32, 0xC5), km.translate_key(&mst, 26).codepoint); // 'Å' in SE
    _ = km.mod_update(&mst, 54, false); // RShift up -> Shift cleared
    try std.testing.expect(!km.is_shift(km.mod_mask(&mst)));
    try std.testing.expectEqual(@as(u32, 0xE5), km.translate_key(&mst, 26).codepoint); // 'å' in SE
    try std.testing.expect(std.mem.indexOf(u8, evdev.minimalXkbKeymapText(.us), "xkb_keymap") != null);
}

test "Native Wayland XML scanner, live socketpair Wayland server + SCM_RIGHTS, Apple DCP 2-plane + EDID, and netlink hotplug" {
    const wl_scanner = @import("native/wl_scanner.zig");
    const wl_server = @import("native/wl_server.zig");
    const drm_dcp = @import("native/drm_dcp.zig");
    const session = @import("native/session.zig");
    const plane = @import("render/plane.zig");
    const clip = @import("render/clip_malm.zig");
    const linux = std.os.linux;

    // 1. Parse real wlr-layer-shell XML protocol and emit Zig bindings
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const xfd = try sys.open("protocols/wlr-layer-shell-unstable-v1.xml", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    defer sys.close(xfd);
    const xst = try sys.fstat(xfd);
    const xml = try arena.allocator().alloc(u8, @intCast(xst.size));
    var xoff: usize = 0;
    while (xoff < xml.len) {
        const n = try sys.pread(xfd, xml[xoff..], xoff);
        if (n == 0) break;
        xoff += n;
    }
    const proto = try wl_scanner.parseProtocolXml(arena.allocator(), xml[0..xoff]);
    try std.testing.expectEqualStrings("wlr_layer_shell_unstable_v1", proto.name);
    try std.testing.expect(proto.interfaces.len >= 2);
    const emitted = try wl_scanner.emitZigProtocol(std.testing.allocator, proto);
    defer std.testing.allocator.free(emitted);
    try std.testing.expect(std.mem.indexOf(u8, emitted, "pub const zwlr_layer_shell_v1 = struct") != null);

    // 2. End-to-end binary Wayland server over real AF_UNIX socketpair
    var sv: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0, &sv));
    defer _ = linux.close(sv[1]);

    const srv = try std.testing.allocator.create(wl_server.NativeWaylandServer);
    defer std.testing.allocator.destroy(srv);
    srv.* = .{};
    defer srv.deinit();
    _ = srv.addClientFd(sv[0]) orelse return error.TestUnexpectedResult;

    // Client sends: get_registry(2), bind compositor(3), bind xdg_wm_base(4), bind seat(5),
    // create_surface(6), get_xdg_surface(7, 6), get_toplevel(8), set_title("tern"), commit(6), get_keyboard(9)
    const sendWl = struct {
        fn f(fd: i32, bytes: []const u8) void {
            _ = linux.write(fd, bytes.ptr, bytes.len);
        }
    }.f;

    var w: wl_server.WlWriter = .{};
    w.putU32(2);
    sendWl(sv[1], w.finish(1, 1)); // wl_display.get_registry(2)
    srv.step();

    // Drain globals announced by server
    var rx: [4096]u8 = undefined;
    const rn1 = linux.read(sv[1], &rx, rx.len);
    try std.testing.expect(@as(isize, @bitCast(rn1)) > 32);

    // Bind compositor=3, xdg_wm_base=4, seat=5
    w = .{};
    w.putU32(wl_server.GlobalId.compositor);
    w.putString("wl_compositor");
    w.putU32(6);
    w.putU32(3);
    sendWl(sv[1], w.finish(2, 0));

    w = .{};
    w.putU32(wl_server.GlobalId.xdg_wm_base);
    w.putString("xdg_wm_base");
    w.putU32(6);
    w.putU32(4);
    sendWl(sv[1], w.finish(2, 0));

    w = .{};
    w.putU32(wl_server.GlobalId.seat);
    w.putString("wl_seat");
    w.putU32(9);
    w.putU32(5);
    sendWl(sv[1], w.finish(2, 0));

    // create_surface(6) -> get_xdg_surface(7, 6) -> get_toplevel(8) -> set_title("tern") -> commit(6)
    w = .{};
    w.putU32(6);
    sendWl(sv[1], w.finish(3, 0));

    w = .{};
    w.putU32(7);
    w.putU32(6);
    sendWl(sv[1], w.finish(4, 2));

    w = .{};
    w.putU32(8);
    sendWl(sv[1], w.finish(7, 1));

    w = .{};
    w.putString("tern");
    sendWl(sv[1], w.finish(8, 2));

    w = .{};
    sendWl(sv[1], w.finish(6, 6)); // wl_surface.commit -> triggers xdg configure

    srv.step();
    try std.testing.expect(srv.toplevels[0].used);
    try std.testing.expectEqualStrings("tern", srv.toplevels[0].title());
    try std.testing.expect(srv.toplevels[0].configured);
    try std.testing.expectEqual(@as(u64, 1), srv.surfaces[0].commit_count);

    // Phoenix zero-disconnect upgrade snapshot preserves live client fd
    const phx = srv.exportPhoenix(42);
    try std.testing.expectEqual(@as(u32, 1), phx.client_count);
    try std.testing.expectEqual(sv[0], phx.client_fds[0]);

    // 3. Apple M1 DCP 2-plane planner + EDID 1.4 parser + Hardware Night-Shift Gamma LUT
    var above: plane.Above = .{};
    const out_box = clip.Box{ .x = 0, .y = 0, .w = 2560, .h = 1600 };
    const vid_dst = clip.Box{ .x = 100, .y = 100, .w = 1920, .h = 1080 };
    const vid_src = plane.FBox{ .x = 0, .y = 0, .w = 1920, .h = 1080 };
    const p_ok = drm_dcp.planAppleDcpPlanes(10, out_box, 20, plane.fourcc_nv12, 2, 2, vid_dst, vid_src, &above);
    try std.testing.expect(p_ok.overlay_active);
    try std.testing.expectEqual(@as(u32, 20), p_ok.overlay_fb_id);
    above.add(.{ .x = 200, .y = 200, .w = 100, .h = 100 });
    const p_blocked = drm_dcp.planAppleDcpPlanes(10, out_box, 20, plane.fourcc_nv12, 2, 2, vid_dst, vid_src, &above);
    try std.testing.expect(!p_blocked.overlay_active);

    // Valid synthetic 128-byte Apple Retina 2560x1600 EDID block
    var edid: [128]u8 = @splat(0);
    @memcpy(edid[0..8], &[_]u8{ 0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00 });
    std.mem.writeInt(u16, edid[8..10], ((('A' - 'A' + 1) << 10) | (('P' - 'A' + 1) << 5) | ('P' - 'A' + 1)), .big);
    std.mem.writeInt(u16, edid[54..56], 25600, .little); // 256 MHz
    edid[56] = 2560 & 0xFF;
    edid[58] = (2560 >> 8) << 4;
    edid[59] = 1600 & 0xFF;
    edid[61] = (1600 >> 8) << 4;
    var csum: u8 = 0;
    for (edid[0..127]) |b| csum +%= b;
    edid[127] = 0 -% csum;
    const ei = drm_dcp.parseEdid(&edid);
    try std.testing.expect(ei.valid);
    try std.testing.expectEqualStrings("APP", &ei.manufacturer);
    try std.testing.expectEqual(@as(u32, 2560), ei.pref_w);
    try std.testing.expectEqual(@as(u32, 1600), ei.pref_h);

    var lut: [256]drm_dcp.DrmColorLut = undefined;
    drm_dcp.buildHardwareGammaLut(&lut, 0.8, 1.0);
    try std.testing.expect(lut[255].red == 65535);
    try std.testing.expect(lut[255].blue < lut[255].green and lut[255].green < lut[255].red);

    // 4. Netlink hotplug parser
    const uev = session.parseUevent("change@/devices/card0\x00ACTION=change\x00SUBSYSTEM=drm\x00DEVNAME=dri/card0\x00");
    try std.testing.expectEqual(session.UeventAction.change, uev.action);
    try std.testing.expectEqualStrings("drm", uev.subsystem());
    try std.testing.expectEqualStrings("dri/card0", uev.devname());
}

test "wl_scanner emits typed RequestArgs/EventArgs structs and enums for layer-shell and output-power XML" {
    const wl_scanner = @import("native/wl_scanner.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const files = [_]struct {
        path: []const u8,
        proto_name: []const u8,
        must_have: []const []const u8,
    }{
        .{
            .path = "protocols/wlr-layer-shell-unstable-v1.xml",
            .proto_name = "wlr_layer_shell_unstable_v1",
            .must_have = &.{
                "pub const zwlr_layer_shell_v1 = struct",
                "pub const RequestArgs = struct",
                "pub const @\"get_layer_surface\" = struct",
                "@\"namespace\": []const u8",
                "pub const EventArgs = struct",
                "pub const @\"configure\" = struct",
                "pub const Enums = struct",
                "pub const @\"layer\" = enum(u32)",
                "pub const @\"anchor\" = struct",
            },
        },
        .{
            .path = "protocols/wlr-output-power-management-unstable-v1.xml",
            .proto_name = "wlr_output_power_management_unstable_v1",
            .must_have = &.{
                "pub const zwlr_output_power_manager_v1 = struct",
                "pub const zwlr_output_power_v1 = struct",
                "pub const @\"set_mode\" = struct",
                "pub const @\"mode\" = enum(u32)",
                "@\"off\" = 0",
                "@\"on\" = 1",
                "pub const @\"failed\" = struct",
            },
        },
    };

    for (files) |f| {
        const xfd = try sys.open(f.path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        defer sys.close(xfd);
        const xst = try sys.fstat(xfd);
        const xml = try arena.allocator().alloc(u8, @intCast(xst.size));
        var off: usize = 0;
        while (off < xml.len) {
            const n = try sys.pread(xfd, xml[off..], off);
            if (n == 0) break;
            off += n;
        }
        const proto = try wl_scanner.parseProtocolXml(arena.allocator(), xml[0..off]);
        try std.testing.expectEqualStrings(f.proto_name, proto.name);
        const emitted = try wl_scanner.emitZigProtocol(std.testing.allocator, proto);
        defer std.testing.allocator.free(emitted);
        for (f.must_have) |needle| {
            try std.testing.expect(std.mem.indexOf(u8, emitted, needle) != null);
        }
    }
}

test "evdev SE keymap completeness and multi-device EvdevManager epoll + hotplug hooks" {
    const evdev = @import("input/evdev.zig");
    const tp_mod = @import("input/touchpad.zig");
    const linux = std.os.linux;

    // 1. SE keymap must include full ASCII letters, digits, symbols, Swedish å/ä/ö, and modifiers
    const se_map = evdev.minimalXkbKeymapText(.se);
    for ([_][]const u8{
        "key <AD01> { [ q, Q ] }",
        "key <AC01> { [ a, A ] }",
        "key <AB01> { [ z, Z ] }",
        "key <AE01> { [ 1, exclam ] }",
        "key <AE10>",
        "key <AD11> { [ aring, Aring ] }",
        "key <AC10> { [ odiaeresis, Odiaeresis ] }",
        "key <AC11> { [ adiaeresis, Adiaeresis ] }",
        "modifier_map Shift",
        "modifier_map Control",
        "modifier_map Mod1",
        "modifier_map Mod4",
        "modifier_map Mod5",
    }) |needle| {
        try std.testing.expect(std.mem.indexOf(u8, se_map, needle) != null);
    }

    // 2. EvdevManager epoll multi-device polling + hotplug add/remove callbacks
    var mgr = try evdev.EvdevManager.init();
    defer mgr.deinit();

    const HookState = struct { added: usize = 0, removed: usize = 0 };
    var hs: HookState = .{};
    mgr.setHotplugHooks(
        &hs,
        struct {
            fn onAdd(ctx: ?*anyopaque, _: usize, _: evdev.DeviceKind, _: []const u8) void {
                const s: *HookState = @ptrCast(@alignCast(ctx.?));
                s.added += 1;
            }
        }.onAdd,
        &hs,
        struct {
            fn onRem(ctx: ?*anyopaque, _: usize, _: evdev.DeviceKind, _: []const u8) void {
                const s: *HookState = @ptrCast(@alignCast(ctx.?));
                s.removed += 1;
            }
        }.onRem,
    );

    var kbd_pipe: [2]i32 = undefined;
    var mse_pipe: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.pipe2(&kbd_pipe, .{ .NONBLOCK = true, .CLOEXEC = true }));
    defer _ = linux.close(kbd_pipe[1]);
    try std.testing.expectEqual(@as(usize, 0), linux.pipe2(&mse_pipe, .{ .NONBLOCK = true, .CLOEXEC = true }));
    defer _ = linux.close(mse_pipe[1]);

    var kdev: evdev.EvdevDevice = .{ .fd = kbd_pipe[0], .kind = .keyboard };
    kdev.km.layout = .se;
    const mdev: evdev.EvdevDevice = .{ .fd = mse_pipe[0], .kind = .mouse };
    try std.testing.expect(mgr.addDevice(kdev, 1, "/dev/input/event0") != null);
    try std.testing.expect(mgr.addDevice(mdev, 2, "/dev/input/event1") != null);
    try std.testing.expectEqual(@as(usize, 2), mgr.activeCount());
    try std.testing.expectEqual(@as(usize, 2), hs.added);

    // Feed 'å' key press on keyboard + REL_X on mouse
    const kev: evdev.InputEvent = .{ .tv_sec = 1, .tv_usec = 0, .type = evdev.EV_KEY, .code = 26, .value = 1 };
    const mev: evdev.InputEvent = .{ .tv_sec = 1, .tv_usec = 0, .type = evdev.EV_REL, .code = evdev.REL_X, .value = 12 };
    _ = linux.write(kbd_pipe[1], std.mem.asBytes(&kev).ptr, @sizeOf(evdev.InputEvent));
    _ = linux.write(mse_pipe[1], std.mem.asBytes(&mev).ptr, @sizeOf(evdev.InputEvent));

    var out: [8]evdev.EmittedEvent = undefined;
    const n = mgr.pollEvents(0, tp_mod.Config{}, 0.0, true, &out);
    try std.testing.expectEqual(@as(usize, 2), n);
    var saw_aring = false;
    var saw_rel = false;
    for (out[0..n]) |em| switch (em) {
        .key => |k| if (k.codepoint == 0xE5 and k.pressed) {
            saw_aring = true;
        },
        .pointer_motion => |m| if (m.dx == 12.0) {
            saw_rel = true;
        },
        else => {},
    };
    try std.testing.expect(saw_aring);
    try std.testing.expect(saw_rel);

    try std.testing.expect(mgr.removeDeviceByPath("/dev/input/event1"));
    try std.testing.expectEqual(@as(usize, 1), mgr.activeCount());
    try std.testing.expectEqual(@as(usize, 1), hs.removed);
}

test "E2E NativeCompositor: Wayland SHM/xdg/popup/layer/clipboard/dmabuf/screencopy, evdev, SGTG v2 FdWatcher, seatd VT switch, Phoenix roundtrip" {
    const native_comp = @import("hal/native_compositor.zig");
    const wl_server = @import("native/wl_server.zig");
    const wl_wire = @import("native/wl_wire_malm.zig");
    const session = @import("native/session.zig");
    const evdev = @import("input/evdev.zig");
    const sgtg2 = @import("sgtg2");
    const linux = std.os.linux;

    const gpa = std.testing.allocator;
    const comp = try gpa.create(native_comp.NativeCompositor);
    defer gpa.destroy(comp);

    var sg_path_buf: [128]u8 = undefined;
    const sg_path = try std.fmt.bufPrint(&sg_path_buf, "/tmp/segel-native-e2e-sgtg2-{d}.sock", .{linux.getpid()});
    try comp.initHeadless(.{
        .output_w = 2560,
        .output_h = 1600,
        .output_scale = 2,
        .output_scale_120 = 240,
        .sgtg2_sock_path = sg_path,
        .layout = .se,
    });
    defer comp.deinit();

    // Helper: parse outgoing Wayland wire messages + SCM_RIGHTS fds from a client socket
    const WireMsg = struct { obj_id: u32, opcode: u16, body: [256]u8 = @splat(0), body_len: usize = 0 };
    const drainWire = struct {
        fn f(fd: i32, out_msgs: []WireMsg, out_fds: []i32, out_fd_count: *usize) usize {
            var raw: [16384]u8 = undefined;
            var raw_len: usize = 0;
            const CmsgHdr = extern struct { len: usize, level: i32, type: i32 };
            while (raw_len < raw.len) {
                var ctrl: [256]u8 align(@alignOf(usize)) = @splat(0);
                var iov = [_]std.posix.iovec{.{ .base = raw[raw_len..].ptr, .len = raw.len - raw_len }};
                var msg: linux.msghdr = .{
                    .name = null,
                    .namelen = 0,
                    .iov = &iov,
                    .iovlen = 1,
                    .control = &ctrl,
                    .controllen = ctrl.len,
                    .flags = 0,
                };
                const rc = linux.recvmsg(fd, &msg, linux.MSG.DONTWAIT | linux.MSG.CMSG_CLOEXEC);
                if (linux.errno(rc) != .SUCCESS or rc == 0) break;
                raw_len += rc;
                var off: usize = 0;
                const clen: usize = msg.controllen;
                while (off + @sizeOf(CmsgHdr) <= clen) {
                    const chdr: *const CmsgHdr = @ptrCast(@alignCast(&ctrl[off]));
                    if (chdr.len < @sizeOf(CmsgHdr) or off + chdr.len > clen) break;
                    const data_off = off + ((@sizeOf(CmsgHdr) + @sizeOf(usize) - 1) & ~@as(usize, @sizeOf(usize) - 1));
                    if (chdr.level == linux.SOL.SOCKET and chdr.type == 1) {
                        var p = data_off;
                        while (p + 4 <= off + chdr.len) : (p += 4) {
                            const rfd = std.mem.readInt(i32, ctrl[p..][0..4], .little);
                            if (out_fd_count.* < out_fds.len) {
                                out_fds[out_fd_count.*] = rfd;
                                out_fd_count.* += 1;
                            } else {
                                _ = linux.close(rfd);
                            }
                        }
                    }
                    off += (chdr.len + @sizeOf(usize) - 1) & ~@as(usize, @sizeOf(usize) - 1);
                }
            }
            var pos: usize = 0;
            var n: usize = 0;
            while (pos + 8 <= raw_len and n < out_msgs.len) {
                const oid = std.mem.readInt(u32, raw[pos..][0..4], .little);
                const sop = std.mem.readInt(u32, raw[pos + 4 ..][0..4], .little);
                const hdr = wl_wire.parse_header(oid, sop, raw_len - pos);
                if (!hdr.valid or !hdr.complete) break;
                var m: WireMsg = .{ .obj_id = oid, .opcode = hdr.opcode };
                const blen = @min(hdr.msg_bytes - 8, m.body.len);
                @memcpy(m.body[0..blen], raw[pos + 8 .. pos + 8 + blen]);
                m.body_len = blen;
                out_msgs[n] = m;
                n += 1;
                pos += hdr.msg_bytes;
            }
            return n;
        }
    }.f;

    const sendWl = struct {
        fn f(fd: i32, bytes: []const u8) void {
            _ = linux.write(fd, bytes.ptr, bytes.len);
        }
    }.f;

    // Connect Client A (main app + clipboard source) & Client B (clipboard receiver)
    var svA: [2]i32 = undefined;
    var svB: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0, &svA));
    defer _ = linux.close(svA[1]);
    try std.testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0, &svB));
    defer _ = linux.close(svB[1]);

    const ciA = comp.wl.addClientFd(svA[0]) orelse return error.TestUnexpectedResult;
    _ = comp.wl.addClientFd(svB[0]) orelse return error.TestUnexpectedResult;

    // Client A: get_registry(2) and bind all protocols
    var w: wl_server.WlWriter = .{};
    w.putU32(2);
    sendWl(svA[1], w.finish(1, 1));
    _ = comp.stepOnce(0);

    var msgs: [128]WireMsg = undefined;
    var rx_fds: [16]i32 = @splat(-1);
    var rx_fd_n: usize = 0;
    const n_reg = drainWire(svA[1], &msgs, &rx_fds, &rx_fd_n);
    try std.testing.expect(n_reg >= 13); // all 13 globals announced

    const bindGlobal = struct {
        fn f(fd: i32, reg_id: u32, gname: u32, iface: []const u8, ver: u32, new_id: u32) void {
            var bw: wl_server.WlWriter = .{};
            bw.putU32(gname);
            bw.putString(iface);
            bw.putU32(ver);
            bw.putU32(new_id);
            _ = linux.write(fd, bw.finish(reg_id, 0).ptr, bw.pos);
        }
    }.f;

    bindGlobal(svA[1], 2, wl_server.GlobalId.compositor, "wl_compositor", 6, 3);
    bindGlobal(svA[1], 2, wl_server.GlobalId.subcompositor, "wl_subcompositor", 1, 4);
    bindGlobal(svA[1], 2, wl_server.GlobalId.shm, "wl_shm", 1, 5);
    bindGlobal(svA[1], 2, wl_server.GlobalId.xdg_wm_base, "xdg_wm_base", 6, 6);
    bindGlobal(svA[1], 2, wl_server.GlobalId.seat, "wl_seat", 9, 7);
    bindGlobal(svA[1], 2, wl_server.GlobalId.output, "wl_output", 4, 8);
    bindGlobal(svA[1], 2, wl_server.GlobalId.viewporter, "wp_viewporter", 1, 9);
    bindGlobal(svA[1], 2, wl_server.GlobalId.fractional_scale_manager, "wp_fractional_scale_manager_v1", 1, 10);
    bindGlobal(svA[1], 2, wl_server.GlobalId.xdg_decoration_manager, "zxdg_decoration_manager_v1", 1, 11);
    bindGlobal(svA[1], 2, wl_server.GlobalId.layer_shell, "zwlr_layer_shell_v1", 4, 12);
    bindGlobal(svA[1], 2, wl_server.GlobalId.data_device_manager, "wl_data_device_manager", 3, 13);
    bindGlobal(svA[1], 2, wl_server.GlobalId.linux_dmabuf, "zwp_linux_dmabuf_v1", 4, 14);
    bindGlobal(svA[1], 2, wl_server.GlobalId.screencopy_manager, "zwlr_screencopy_manager_v1", 3, 15);
    _ = comp.stepOnce(0);
    _ = drainWire(svA[1], &msgs, &rx_fds, &rx_fd_n);

    // 1. SHM pool + buffer attach + commit + wl_buffer.release + wl_surface.enter + xdg_toplevel
    w = .{};
    w.putU32(20); // wl_surface = 20
    sendWl(svA[1], w.finish(3, 0));

    w = .{};
    w.putU32(21); // xdg_surface = 21
    w.putU32(20);
    sendWl(svA[1], w.finish(6, 2));

    w = .{};
    w.putU32(22); // xdg_toplevel = 22
    sendWl(svA[1], w.finish(21, 1));

    w = .{};
    w.putString("kaj");
    sendWl(svA[1], w.finish(22, 2)); // set_title("kaj")

    w = .{};
    w.putU32(23); // wp_fractional_scale_v1 = 23
    w.putU32(20);
    sendWl(svA[1], w.finish(10, 1));

    w = .{};
    w.putU32(24); // zxdg_toplevel_decoration_v1 = 24
    w.putU32(22);
    sendWl(svA[1], w.finish(11, 1));

    // Create real SHM memfd and pass via SCM_RIGHTS to wl_shm.create_pool(25, fd, 4096)
    const shm_fd = try sgtg2.createSealedMemfd("test-shm", 4096);
    defer _ = linux.close(shm_fd);
    w = .{};
    w.putU32(25); // shm_pool = 25
    w.putI32(4096);
    try std.testing.expect(session.sendWithOptionalFd(svA[1], w.finish(5, 0), shm_fd));

    w = .{};
    w.putU32(26); // wl_buffer = 26
    w.putI32(0);
    w.putI32(32);
    w.putI32(32);
    w.putI32(128);
    w.putU32(0);
    sendWl(svA[1], w.finish(25, 0));

    w = .{};
    w.putU32(26); // attach(buffer=26, 0, 0)
    w.putI32(0);
    w.putI32(0);
    sendWl(svA[1], w.finish(20, 1));

    w = .{};
    sendWl(svA[1], w.finish(20, 6)); // commit(20)
    _ = comp.stepOnce(0);

    rx_fd_n = 0;
    const n_c1 = drainWire(svA[1], &msgs, &rx_fds, &rx_fd_n);
    var saw_buf_release = false;
    var saw_surf_enter = false;
    var saw_xdg_cfg = false;
    var saw_frac_scale = false;
    var saw_ssd = false;
    for (msgs[0..n_c1]) |m| {
        if (m.obj_id == 26 and m.opcode == 0) saw_buf_release = true;
        if (m.obj_id == 20 and m.opcode == 0) saw_surf_enter = true;
        if (m.obj_id == 21 and m.opcode == 0) saw_xdg_cfg = true;
        if (m.obj_id == 23 and m.opcode == 0 and std.mem.readInt(u32, m.body[0..4], .little) == 240) saw_frac_scale = true;
        if (m.obj_id == 24 and m.opcode == 0 and std.mem.readInt(u32, m.body[0..4], .little) == 2) saw_ssd = true;
    }
    try std.testing.expect(saw_buf_release);
    try std.testing.expect(saw_surf_enter);
    try std.testing.expect(saw_xdg_cfg);
    try std.testing.expect(saw_frac_scale);
    try std.testing.expect(saw_ssd);
    try std.testing.expectEqual(@as(usize, 1), comp.scene.active_len);

    // ack_configure + set_maximized + unset_maximized + set_fullscreen + ping/pong + close
    const cfg_ser = comp.wl.toplevels[0].last_configure_serial;
    w = .{};
    w.putU32(cfg_ser);
    sendWl(svA[1], w.finish(21, 4));
    w = .{};
    sendWl(svA[1], w.finish(22, 9)); // set_maximized
    w = .{};
    sendWl(svA[1], w.finish(22, 11)); // set_fullscreen
    const ping_ser = comp.wl.sendXdgPing(ciA).?;
    w = .{};
    w.putU32(ping_ser);
    sendWl(svA[1], w.finish(6, 3)); // pong
    _ = comp.stepOnce(0);
    try std.testing.expectEqual(cfg_ser, comp.wl.toplevels[0].acked_serial);
    try std.testing.expect(comp.wl.toplevels[0].maximized);
    try std.testing.expect(comp.wl.toplevels[0].fullscreen);
    try std.testing.expectEqual(ping_ser, comp.wl.clients[ciA].last_pong_serial);
    _ = drainWire(svA[1], &msgs, &rx_fds, &rx_fd_n);

    comp.wl.sendToplevelClose(0);
    const n_close = drainWire(svA[1], &msgs, &rx_fds, &rx_fd_n);
    try std.testing.expect(n_close >= 1 and msgs[0].obj_id == 22 and msgs[0].opcode == 1);

    // 2. xdg_popup + xdg_positioner + zwlr_layer_shell_v1 + wl_subsurface + screencopy + dmabuf
    w = .{};
    w.putU32(30); // positioner = 30
    sendWl(svA[1], w.finish(6, 1));
    w = .{};
    w.putI32(220);
    w.putI32(140);
    sendWl(svA[1], w.finish(30, 1)); // set_size
    w = .{};
    w.putI32(10);
    w.putI32(20);
    w.putI32(40);
    w.putI32(20);
    sendWl(svA[1], w.finish(30, 2)); // set_anchor_rect
    w = .{};
    w.putI32(5);
    w.putI32(5);
    sendWl(svA[1], w.finish(30, 6)); // set_offset

    w = .{};
    w.putU32(31); // popup wl_surface = 31
    sendWl(svA[1], w.finish(3, 0));
    w = .{};
    w.putU32(32); // popup xdg_surface = 32
    w.putU32(31);
    sendWl(svA[1], w.finish(6, 2));
    w = .{};
    w.putU32(33); // xdg_popup = 33
    w.putU32(21); // parent = 21
    w.putU32(30); // positioner = 30
    sendWl(svA[1], w.finish(32, 2));
    w = .{};
    sendWl(svA[1], w.finish(31, 6)); // commit popup surface

    // Layer surface
    w = .{};
    w.putU32(34); // layer wl_surface = 34
    sendWl(svA[1], w.finish(3, 0));
    w = .{};
    w.putU32(35); // zwlr_layer_surface_v1 = 35
    w.putU32(34);
    w.putU32(8); // output
    w.putU32(2); // top layer
    w.putString("segel-bar");
    sendWl(svA[1], w.finish(12, 0));
    w = .{};
    w.putU32(1280);
    w.putU32(28);
    sendWl(svA[1], w.finish(35, 0)); // set_size
    w = .{};
    sendWl(svA[1], w.finish(34, 6)); // commit layer surface

    // Subsurface + Viewporter + Linux DMABUF (SCM_RIGHTS) + Screencopy
    w = .{};
    w.putU32(37); // child wl_surface = 37
    sendWl(svA[1], w.finish(3, 0));
    w = .{};
    w.putU32(38); // wl_subsurface = 38
    w.putU32(37);
    w.putU32(20); // parent = 20
    sendWl(svA[1], w.finish(4, 1));
    w = .{};
    w.putI32(12);
    w.putI32(24);
    sendWl(svA[1], w.finish(38, 1)); // set_position(12, 24)

    w = .{};
    w.putU32(39); // wp_viewport = 39
    w.putU32(20);
    sendWl(svA[1], w.finish(9, 1));
    w = .{};
    w.putI32(640);
    w.putI32(480);
    sendWl(svA[1], w.finish(39, 2)); // set_destination(640, 480)

    const dma_fd = try sgtg2.createSealedMemfd("test-dmabuf", 4096);
    defer _ = linux.close(dma_fd);
    w = .{};
    w.putU32(42); // zwp_linux_buffer_params_v1 = 42
    sendWl(svA[1], w.finish(14, 1));
    w = .{};
    w.putU32(0); // plane_idx
    w.putU32(0); // offset
    w.putU32(512); // stride
    w.putU32(0); // mod_hi
    w.putU32(0); // mod_lo
    try std.testing.expect(session.sendWithOptionalFd(svA[1], w.finish(42, 1), dma_fd));
    w = .{};
    w.putU32(43); // dmabuf wl_buffer = 43
    w.putI32(128);
    w.putI32(128);
    w.putU32(0x34325258); // XRGB8888
    w.putU32(0);
    sendWl(svA[1], w.finish(42, 3)); // create_immed

    // Screencopy capture_output(36) -> copy(26)
    w = .{};
    w.putU32(36);
    w.putI32(1);
    w.putU32(8);
    sendWl(svA[1], w.finish(15, 0));
    w = .{};
    w.putU32(26);
    sendWl(svA[1], w.finish(36, 0));

    _ = comp.stepOnce(0);
    try std.testing.expect(comp.wl.popups[0].used and comp.wl.popups[0].configured);
    // No anchor or gravity: centred on the anchor rect's middle (10 + 40/2 = 30),
    // 220 wide (30 - 110 = -80), then the offset 5.
    try std.testing.expectEqual(@as(i32, -75), comp.wl.popups[0].x);
    try std.testing.expectEqual(@as(i32, 220), comp.wl.popups[0].width);
    try std.testing.expect(comp.wl.layer_surfaces[0].used and comp.wl.layer_surfaces[0].configured);
    try std.testing.expectEqualStrings("segel-bar", comp.wl.layer_surfaces[0].namespace());
    try std.testing.expect(comp.wl.subsurfaces[0].used and comp.wl.subsurfaces[0].x == 12 and comp.wl.subsurfaces[0].y == 24);
    try std.testing.expectEqual(@as(i32, 640), comp.wl.surfaces[0].pending.viewport_dst_w);
    try std.testing.expect(comp.wl.buffers[1].used and comp.wl.buffers[1].kind == .dmabuf and comp.wl.buffers[1].dmabuf_plane_count == 1);
    // The compositor's step answers the copy (failed: 26 is not a buffer of the output's size).
    try std.testing.expect(comp.wl.screencopy_frames[0].ready_sent or comp.wl.screencopy_frames[0].failed_sent);
    try std.testing.expect(!comp.wl.screencopyPending());
    _ = drainWire(svA[1], &msgs, &rx_fds, &rx_fd_n);

    // Destroy popup & verify wl_display.delete_id emitted
    w = .{};
    sendWl(svA[1], w.finish(33, 0));
    _ = comp.stepOnce(0);
    try std.testing.expect(!comp.wl.popups[0].used);
    const n_del = drainWire(svA[1], &msgs, &rx_fds, &rx_fd_n);
    var saw_del33 = false;
    for (msgs[0..n_del]) |m| {
        if (m.obj_id == 1 and m.opcode == 1 and std.mem.readInt(u32, m.body[0..4], .little) == 33) saw_del33 = true;
    }
    try std.testing.expect(saw_del33);

    // 3. Keyboard & pointer events via EvdevManager + keymap_malm -> wl_keyboard/wl_pointer wire events
    w = .{};
    w.putU32(40); // wl_pointer = 40
    sendWl(svA[1], w.finish(7, 0));
    w = .{};
    w.putU32(41); // wl_keyboard = 41 (receives keymap SCM_RIGHTS fd + repeat_info)
    sendWl(svA[1], w.finish(7, 1));
    _ = comp.stepOnce(0);
    rx_fd_n = 0;
    const n_seat = drainWire(svA[1], &msgs, &rx_fds, &rx_fd_n);
    try std.testing.expect(rx_fd_n >= 1); // XKB keymap memfd received via SCM_RIGHTS!
    for (rx_fds[0..rx_fd_n]) |rfd| _ = linux.close(rfd);
    var saw_repeat_info = false;
    for (msgs[0..n_seat]) |m| if (m.obj_id == 41 and m.opcode == 5) {
        saw_repeat_info = true;
    };
    try std.testing.expect(saw_repeat_info);

    var kp: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.pipe2(&kp, .{ .NONBLOCK = true, .CLOEXEC = true }));
    defer _ = linux.close(kp[1]);
    var kdev: evdev.EvdevDevice = .{ .fd = kp[0], .kind = .keyboard };
    kdev.km.layout = .se;
    try std.testing.expect(comp.evdev_mgr.addDevice(kdev, 10, "/dev/input/event9") != null);
    const key_press: evdev.InputEvent = .{ .tv_sec = 2, .tv_usec = 0, .type = evdev.EV_KEY, .code = 26, .value = 1 };
    const btn_press: evdev.InputEvent = .{ .tv_sec = 2, .tv_usec = 0, .type = evdev.EV_KEY, .code = 0x110, .value = 1 };
    _ = linux.write(kp[1], std.mem.asBytes(&key_press).ptr, @sizeOf(evdev.InputEvent));
    _ = linux.write(kp[1], std.mem.asBytes(&btn_press).ptr, @sizeOf(evdev.InputEvent));
    const st_in = comp.stepOnce(0);
    try std.testing.expectEqual(@as(usize, 2), st_in.input_events);

    rx_fd_n = 0;
    const n_in_wire = drainWire(svA[1], &msgs, &rx_fds, &rx_fd_n);
    var saw_wl_key = false;
    var saw_wl_btn = false;
    for (msgs[0..n_in_wire]) |m| {
        if (m.obj_id == 41 and m.opcode == 3) saw_wl_key = true;
        if (m.obj_id == 40 and m.opcode == 3) saw_wl_btn = true;
    }
    try std.testing.expect(saw_wl_key);
    try std.testing.expect(saw_wl_btn);

    // 4. Clipboard transfer (wl_data_device_manager): Client A sets selection -> Client B receives via SCM_RIGHTS pipe!
    w = .{};
    w.putU32(2);
    sendWl(svB[1], w.finish(1, 1)); // Client B get_registry(2)
    _ = comp.stepOnce(0);
    _ = drainWire(svB[1], &msgs, &rx_fds, &rx_fd_n);
    bindGlobal(svB[1], 2, wl_server.GlobalId.seat, "wl_seat", 9, 3);
    bindGlobal(svB[1], 2, wl_server.GlobalId.data_device_manager, "wl_data_device_manager", 3, 4);
    w = .{};
    w.putU32(5); // Client B wl_data_device = 5
    w.putU32(3); // seat
    sendWl(svB[1], w.finish(4, 1));

    w = .{};
    w.putU32(50); // Client A wl_data_source = 50
    sendWl(svA[1], w.finish(13, 0));
    w = .{};
    w.putString("text/plain;charset=utf-8");
    sendWl(svA[1], w.finish(50, 0)); // offer
    w = .{};
    w.putU32(51); // Client A wl_data_device = 51
    w.putU32(7);
    sendWl(svA[1], w.finish(13, 1));
    w = .{};
    w.putU32(50); // set_selection(50, serial)
    w.putU32(1);
    sendWl(svA[1], w.finish(51, 1));
    _ = comp.stepOnce(0);

    rx_fd_n = 0;
    const n_clip_b = drainWire(svB[1], &msgs, &rx_fds, &rx_fd_n);
    var offer_id_b: u32 = 0;
    for (msgs[0..n_clip_b]) |m| {
        if (m.obj_id == 5 and m.opcode == 5) { // wl_data_device.selection
            offer_id_b = std.mem.readInt(u32, m.body[0..4], .little);
        }
    }
    try std.testing.expect(offer_id_b >= wl_wire.wl_server_id_min);
    _ = drainWire(svA[1], &msgs, &rx_fds, &rx_fd_n);

    var cpipe: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.pipe2(&cpipe, .{ .NONBLOCK = true, .CLOEXEC = true }));
    defer _ = linux.close(cpipe[0]);
    defer _ = linux.close(cpipe[1]);
    w = .{};
    w.putString("text/plain;charset=utf-8");
    try std.testing.expect(session.sendWithOptionalFd(svB[1], w.finish(offer_id_b, 1), cpipe[1])); // receive(mime, write_fd)
    _ = comp.stepOnce(0);

    rx_fd_n = 0;
    const n_send_a = drainWire(svA[1], &msgs, &rx_fds, &rx_fd_n);
    try std.testing.expect(n_send_a >= 1 and rx_fd_n == 1);
    const clip_text = "hej åäö";
    _ = linux.write(rx_fds[0], clip_text.ptr, clip_text.len);
    _ = linux.close(rx_fds[0]);
    var clip_out: [32]u8 = @splat(0);
    const cn = linux.read(cpipe[0], &clip_out, clip_out.len);
    try std.testing.expectEqualStrings(clip_text, clip_out[0..cn]);

    // 5. SGTG v2 slab attach via EpollFdWatcher (zero wayland-server!)
    const sg_sock = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    try std.testing.expect(@as(isize, @bitCast(sg_sock)) >= 0);
    const sg_cfd: i32 = @intCast(sg_sock);
    defer _ = linux.close(sg_cfd);
    var sg_addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    @memcpy(sg_addr.path[0..sg_path.len], sg_path);
    try std.testing.expectEqual(@as(usize, 0), linux.connect(sg_cfd, @ptrCast(&sg_addr), @sizeOf(linux.sockaddr.un)));

    const slab_fd = try sgtg2.createSealedMemfd("e2e-slab", @sizeOf(sgtg2.Sgtg2Slab));
    defer _ = linux.close(slab_fd);
    const wake_efd = try sgtg2.createWakeEventfd();
    defer _ = linux.close(wake_efd);
    const slab_rw = try sgtg2.mmapSlabReadWrite(slab_fd);
    defer sgtg2.munmapSlab(slab_rw);
    var writer = sgtg2.SlabWriter.init(slab_rw, 99);
    const frame_slot = writer.beginFrame();
    frame_slot.meta.cols = 80;
    frame_slot.meta.rows = 24;
    frame_slot.meta.cell_count = 0;
    frame_slot.meta.flags = sgtg2.FLAG_READY | sgtg2.FLAG_FULL_DAMAGE;
    const committed_gen = writer.commitFrame();
    sgtg2.signalWake(wake_efd);

    var ap: sgtg2.AttachSurfacePayload = .{ .surface_id = 99, .wl_surface_id = 20 };
    @memcpy(ap.tag[0..3], "kaj");
    try sgtg2.sendMsgWithFds(sg_cfd, .{ .opcode = @intFromEnum(sgtg2.KajOp.attach_surface) }, std.mem.asBytes(&ap), &.{ slab_fd, wake_efd });
    const st_sg = comp.stepOnce(0);
    try std.testing.expect(st_sg.sgtg2_woke);
    try std.testing.expect(comp.sgtg2_watcher.registered_count >= 3); // listen + client + wake_efd
    const snap_v2 = comp.sgtg2.snapshotFor(1) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(committed_gen, snap_v2.res.meta.frame_gen);

    // 6. seatd VT-switch suspend/resume wired into NativeCompositor epoll loop
    var seat_sv: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &seat_sv));
    defer _ = linux.close(seat_sv[1]);
    comp.attachSeatFd(seat_sv[0]);
    const dis_hdr: session.SeatMsgHdr = .{ .opcode = @intFromEnum(session.SeatOpcode.server_disable_seat), .size = 0 };
    try std.testing.expect(session.sendWithOptionalFd(seat_sv[1], std.mem.asBytes(&dis_hdr), null));
    const st_dis = comp.stepOnce(0);
    try std.testing.expect(st_dis.session_changed and !comp.session_active);
    const en_hdr: session.SeatMsgHdr = .{ .opcode = @intFromEnum(session.SeatOpcode.server_enable_seat), .size = 0 };
    try std.testing.expect(session.sendWithOptionalFd(seat_sv[1], std.mem.asBytes(&en_hdr), null));
    const st_en = comp.stepOnce(0);
    try std.testing.expect(st_en.session_changed and comp.session_active);

    // 7. PhoenixSnapshot export + import roundtrip preserves live client fds without disconnect!
    const phx = comp.exportPhoenix();
    try std.testing.expectEqual(@as(u32, 2), phx.client_count);
    comp.wl.detachFdsWithoutClosing();

    const comp2 = try gpa.create(native_comp.NativeCompositor);
    defer gpa.destroy(comp2);
    try comp2.importPhoenix(phx);
    defer comp2.deinit();

    // Send wl_display.sync(99) on original Client A socket -> comp2 answers wl_callback.done!
    _ = drainWire(svA[1], &msgs, &rx_fds, &rx_fd_n);
    w = .{};
    w.putU32(99);
    sendWl(svA[1], w.finish(1, 0));
    _ = comp2.stepOnce(0);
    rx_fd_n = 0;
    const n_sync = drainWire(svA[1], &msgs, &rx_fds, &rx_fd_n);
    var saw_cb99 = false;
    for (msgs[0..n_sync]) |m| if (m.obj_id == 99 and m.opcode == 0) {
        saw_cb99 = true;
    };
    try std.testing.expect(saw_cb99);
}


// ===========================================================================
// Native GPU path: EGL/dma-buf metadata, DRM atomic state machine, and the
// SGTG v2 + SHM render pipeline (SoftRaster; the GLES2 executor runs the same
// DrawList in `segel-native --headless-egl` with -Dnative_gpu=true).
// ===========================================================================

test "egl_gles: dma-buf EGLImage attributes for NV12 with a modifier, and refusals" {
    const egl = @import("native/egl_gles.zig");
    const modifier: u64 = 0x0100_0000_0000_0002; // vendor + layout bits in both halves
    var desc: egl.DmabufDesc = .{ .width = 1920, .height = 1080, .format = egl.DRM_FORMAT_NV12, .plane_count = 2 };
    desc.planes[0] = .{ .fd = 7, .offset = 0, .pitch = 2048, .modifier = modifier };
    desc.planes[1] = .{ .fd = 7, .offset = 2048 * 1088, .pitch = 2048, .modifier = modifier };
    var buf: [egl.DMABUF_ATTRIBS_MAX]i32 = undefined;
    const a = try egl.buildDmabufAttribs(&desc, &buf);
    // width, height, fourcc, 2 planes x (fd, offset, pitch, mod lo, mod hi), preserved, EGL_NONE
    try std.testing.expectEqual(@as(usize, 2 * 3 + 2 * 10 + 2 + 1), a.len);
    try std.testing.expectEqualSlices(i32, &.{ egl.EGL_WIDTH, 1920, egl.EGL_HEIGHT, 1080, egl.EGL_LINUX_DRM_FOURCC_EXT, @bitCast(egl.DRM_FORMAT_NV12) }, a[0..6]);
    try std.testing.expectEqualSlices(i32, &.{ 0x3275, 7, 0x3276, 2048 * 1088, 0x3277, 2048, 0x3445, 2, 0x3446, 0x0100_0000 }, a[16..26]);
    try std.testing.expectEqual(egl.EGL_NONE, a[a.len - 1]);

    // The implicit modifier writes no modifier attributes.
    desc.planes[0].modifier = egl.DRM_FORMAT_MOD_INVALID;
    desc.planes[1].modifier = egl.DRM_FORMAT_MOD_INVALID;
    try std.testing.expectEqual(@as(usize, 2 * 3 + 2 * 6 + 2 + 1), (try egl.buildDmabufAttribs(&desc, &buf)).len);

    desc.planes[1].modifier = modifier;
    try std.testing.expectError(error.MixedModifiers, egl.buildDmabufAttribs(&desc, &buf));
    desc.plane_count = 1;
    try std.testing.expectError(error.PlaneCountMismatch, egl.buildDmabufAttribs(&desc, &buf));
    desc.format = egl.fourcc("Y210");
    try std.testing.expectError(error.UnsupportedFormat, egl.buildDmabufAttribs(&desc, &buf));
    desc = .{ .width = 0, .height = 4, .format = egl.DRM_FORMAT_XRGB8888, .plane_count = 1 };
    try std.testing.expectError(error.EmptySize, egl.buildDmabufAttribs(&desc, &buf));
    desc = .{ .width = 4, .height = 4, .format = egl.DRM_FORMAT_XRGB8888, .plane_count = 1 };
    try std.testing.expectError(error.BadPlane, egl.buildDmabufAttribs(&desc, &buf)); // fd -1
}

test "egl_gles: SHM upload plans, format conversion and extension matching" {
    const egl = @import("native/egl_gles.zig");
    // Packed ARGB8888 with BGRA support: one upload, no swizzle.
    const p = egl.planShmUpload(0, 64, 32, 256, 8192, 0, true, false).?;
    try std.testing.expectEqual(egl.GL_BGRA_EXT, p.gl_format);
    try std.testing.expect(!p.swizzle and !p.per_row and p.has_alpha);
    try std.testing.expectEqual(@as(usize, 8192), p.bytes);
    // Padded XRGB rows: ROW_LENGTH when available, else row by row; no BGRA: swizzle.
    const q = egl.planShmUpload(1, 60, 32, 256, 8192, 0, false, true).?;
    try std.testing.expect(q.swizzle and !q.has_alpha and q.row_length_px == 64 and !q.per_row);
    try std.testing.expect(egl.planShmUpload(1, 60, 32, 256, 8192, 0, true, false).?.per_row);
    // The last row need not be padded; one byte past the pool is refused.
    try std.testing.expect(egl.planShmUpload(1, 60, 32, 256, 256 * 31 + 240, 0, true, true) != null);
    try std.testing.expect(egl.planShmUpload(1, 60, 32, 256, 256 * 31 + 239, 0, true, true) == null);
    try std.testing.expect(egl.planShmUpload(1, 65, 32, 256, 1 << 20, 0, true, true) == null); // stride < width
    try std.testing.expect(egl.planShmUpload(egl.DRM_FORMAT_NV12, 64, 32, 256, 1 << 20, 0, true, true) == null);

    // ABGR -> ARGB swaps R and B; XRGB forces opaque.
    var out: [2]u32 = undefined;
    const src = [_]u8{ 0x11, 0x22, 0x33, 0x80, 0x11, 0x22, 0x33, 0x00 };
    try std.testing.expect(egl.copyShmToArgb(&src, egl.DRM_FORMAT_ABGR8888, 2, 1, 8, &out));
    try std.testing.expectEqual(@as(u32, 0x80112233), out[0]);
    try std.testing.expect(egl.copyShmToArgb(&src, 1, 2, 1, 8, &out));
    try std.testing.expectEqual(@as(u32, 0xFF332211), out[1]);

    try std.testing.expect(egl.hasExtension("EGL_KHR_image_base EGL_EXT_image_dma_buf_import", "EGL_EXT_image_dma_buf_import"));
    try std.testing.expect(!egl.hasExtension("EGL_EXT_image_dma_buf_import_modifiers", "EGL_EXT_image_dma_buf_import"));
    // Without -Dnative_gpu the GPU refuses to start instead of linking EGL.
    if (!egl.enabled) {
        var g: egl.Gpu = .{};
        try std.testing.expectError(error.NativeGpuDisabled, g.init(.{}));
    }
}

fn testTopology() @import("native/drm_dcp.zig").DrmTopology {
    const drm = @import("native/drm_dcp.zig");
    var t: drm.DrmTopology = .{};
    t.connectors[0] = .{ .connector_id = 50, .connected = false, .prop_crtc_id = 51 };
    t.connectors[1] = .{ .connector_id = 60, .connected = true, .prop_crtc_id = 61, .pref_mode = .{ .hdisplay = 2560, .vdisplay = 1600, .vrefresh = 60 } };
    t.connector_count = 2;
    t.crtcs[0] = .{ .crtc_id = 30, .prop_active = 31, .prop_mode_id = 32, .prop_out_fence_ptr = 33 };
    t.crtc_count = 1;
    const plane_props = struct {
        fn f(id: u32, kind: u64, base: u32) drm.DrmPlaneInfo {
            return .{ .plane_id = id, .possible_crtcs = 1, .plane_type = kind, .prop_fb_id = base, .prop_crtc_id = base + 1, .prop_src_x = base + 2, .prop_src_y = base + 3, .prop_src_w = base + 4, .prop_src_h = base + 5, .prop_crtc_x = base + 6, .prop_crtc_y = base + 7, .prop_crtc_w = base + 8, .prop_crtc_h = base + 9, .prop_in_fence_fd = base + 10 };
        }
    }.f;
    t.planes[0] = plane_props(40, drm.DRM_PLANE_TYPE_CURSOR, 300);
    t.planes[1] = plane_props(41, drm.DRM_PLANE_TYPE_PRIMARY, 100);
    t.planes[2] = plane_props(42, drm.DRM_PLANE_TYPE_OVERLAY, 200);
    t.plane_count = 3;
    return t;
}

/// The value `batch` sets for `prop` on object `obj`, or null.
fn batchValue(batch: *const @import("native/drm_dcp.zig").AtomicBatch, obj: u32, prop: u32) ?u64 {
    var p: usize = 0;
    for (batch.objs[0..batch.obj_len], batch.prop_counts[0..batch.obj_len]) |o, n| {
        for (p..p + n) |i| if (o == obj and batch.props[i] == prop) return batch.values[i];
        p += n;
    }
    return null;
}

test "drm_dcp: output pipe selection, atomic modeset and 2-plane page flip with fences" {
    const drm = @import("native/drm_dcp.zig");
    var topo = testTopology();
    const pipe = drm.selectOutputPipe(&topo).?;
    try std.testing.expectEqual(@as(u32, 60), pipe.connector_id); // the connected one
    try std.testing.expectEqual(@as(u32, 41), pipe.primary.plane_id); // not the cursor plane
    try std.testing.expectEqual(@as(u32, 42), pipe.overlay.?.plane_id);
    try std.testing.expectEqual(@as(u32, 2560), pipe.width());

    var out_fence: i32 = 99;
    var batch: drm.AtomicBatch = .{};
    try std.testing.expect(drm.buildModeset(&batch, &pipe, 77, .{ .primary_fb_id = 500, .in_fence_fd = 9, .out_fence = &out_fence }));
    try std.testing.expectEqual(@as(?u64, 30), batchValue(&batch, 60, 61)); // connector -> CRTC
    try std.testing.expectEqual(@as(?u64, 77), batchValue(&batch, 30, 32)); // MODE_ID blob
    try std.testing.expectEqual(@as(?u64, 1), batchValue(&batch, 30, 31)); // ACTIVE
    try std.testing.expectEqual(@as(?u64, @intFromPtr(&out_fence)), batchValue(&batch, 30, 33)); // OUT_FENCE_PTR
    try std.testing.expectEqual(@as(i32, -1), out_fence); // reset for the kernel to fill
    try std.testing.expectEqual(@as(?u64, 500), batchValue(&batch, 41, 100)); // primary FB_ID
    try std.testing.expectEqual(@as(?u64, 2560 << 16), batchValue(&batch, 41, 104)); // SRC_W 16.16
    try std.testing.expectEqual(@as(?u64, 1600), batchValue(&batch, 41, 109)); // CRTC_H
    try std.testing.expectEqual(@as(?u64, 9), batchValue(&batch, 41, 110)); // IN_FENCE_FD
    try std.testing.expectEqual(@as(?u64, 0), batchValue(&batch, 42, 200)); // overlay off
    // Each object appears once (the CRTC carries MODE_ID, ACTIVE and OUT_FENCE_PTR together).
    try std.testing.expectEqual(@as(usize, 4), batch.obj_len);
    try std.testing.expect(!drm.buildModeset(&batch, &pipe, 0, .{ .primary_fb_id = 500 })); // no mode blob

    // A flip with a video buffer on the overlay plane (planAppleDcpPlanes's plan).
    const plan: drm.DcpPlanePlan = .{ .primary_fb_id = 501, .overlay_active = true, .overlay_fb_id = 600, .overlay_dst = .{ .x = 100, .y = 50, .w = 1280, .h = 720 }, .overlay_src = .{ .x = 0, .y = 0, .w = 1920, .h = 1080 } };
    try std.testing.expect(drm.buildPageFlip(&batch, &pipe, .{ .primary_fb_id = 501, .plan = plan }));
    try std.testing.expectEqual(@as(?u64, null), batchValue(&batch, 60, 61)); // no connector routing
    try std.testing.expectEqual(@as(?u64, null), batchValue(&batch, 30, 32)); // no modeset
    try std.testing.expectEqual(@as(?u64, null), batchValue(&batch, 41, 110)); // no in-fence given
    try std.testing.expectEqual(@as(?u64, 501), batchValue(&batch, 41, 100));
    try std.testing.expectEqual(@as(?u64, 600), batchValue(&batch, 42, 200));
    try std.testing.expectEqual(@as(?u64, 30), batchValue(&batch, 42, 201));
    try std.testing.expectEqual(@as(?u64, 1920 << 16), batchValue(&batch, 42, 204));
    try std.testing.expectEqual(@as(?u64, 100), batchValue(&batch, 42, 206));
    try std.testing.expectEqual(@as(?u64, 720), batchValue(&batch, 42, 209));

    // Without an overlay plane, an overlay plan cannot be honoured.
    topo.planes[2].plane_type = drm.DRM_PLANE_TYPE_CURSOR;
    const solo = drm.selectOutputPipe(&topo).?;
    try std.testing.expect(solo.overlay == null);
    try std.testing.expect(!drm.buildPageFlip(&batch, &solo, .{ .primary_fb_id = 501, .plan = plan }));
    // No connected connector: no pipe.
    topo.connectors[1].connected = false;
    try std.testing.expect(drm.selectOutputPipe(&topo) == null);

    // fenceSignaled: -1 is signalled; a pipe with data is readable, an empty one is not.
    try std.testing.expect(drm.fenceSignaled(-1));
    const linux = std.os.linux;
    var pfd: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.pipe2(&pfd, .{ .NONBLOCK = true, .CLOEXEC = true }));
    defer _ = linux.close(pfd[0]);
    defer _ = linux.close(pfd[1]);
    try std.testing.expect(!drm.fenceSignaled(pfd[0]));
    _ = linux.write(pfd[1], "x", 1);
    try std.testing.expect(drm.fenceSignaled(pfd[0]));
    // Syncobj import/export fail cleanly on a non-DRM fd.
    const dev: drm.DrmDevice = .{ .fd = pfd[0] };
    try std.testing.expect(!dev.syncobjImportSyncFile(1, pfd[1]));
    try std.testing.expectEqual(@as(?i32, null), dev.syncobjExportSyncFile(1));
    try std.testing.expectEqual(@as(?u32, null), dev.createModeBlob(&pipe.mode));
}

test "drm_dcp: ScanoutState page-flip state machine (modeset, one flip in flight, VT switch)" {
    const drm = @import("native/drm_dcp.zig");
    var s: drm.ScanoutState = .{ .slot_count = 2 };
    try std.testing.expect(s.needs_modeset);
    try std.testing.expect((s.commitFlags() & drm.DRM_MODE_ATOMIC_ALLOW_MODESET) != 0);
    try std.testing.expectEqual(@as(?u8, 0), s.acquire());

    s.committed(0); // the modeset
    try std.testing.expect(!s.needs_modeset);
    try std.testing.expectEqual(@as(?u8, null), s.acquire()); // one flip in flight
    try std.testing.expectEqual(@as(u32, drm.DRM_MODE_ATOMIC_NONBLOCK | drm.DRM_MODE_PAGE_FLIP_EVENT), s.commitFlags());
    try std.testing.expectEqual(@as(?u8, null), s.flipComplete(1)); // nothing left the screen yet
    try std.testing.expectEqual(@as(?u8, 0), s.front);

    // Double buffering alternates and never hands out the front buffer.
    var expect_slot: u8 = 1;
    for (2..10) |seq| {
        const slot = s.acquire().?;
        try std.testing.expectEqual(expect_slot, slot);
        try std.testing.expect(slot != s.front.?);
        s.committed(slot);
        const freed = s.flipComplete(@intCast(seq)).?;
        try std.testing.expectEqual(1 - slot, freed);
        try std.testing.expectEqual(@as(u32, @intCast(seq)), s.last_sequence);
        expect_slot = 1 - slot;
    }
    try std.testing.expectEqual(@as(u64, 9), s.submitted);
    try std.testing.expectEqual(@as(u64, 9), s.completed);

    // A refused commit changes nothing on screen.
    const before = s;
    s.commitFailed();
    try std.testing.expectEqual(before.front, s.front);
    try std.testing.expectEqual(before.acquire(), s.acquire());
    try std.testing.expectEqual(@as(u64, 1), s.failed);

    // VT switch away with a flip queued: no buffers until resume, then a modeset.
    s.committed(s.acquire().?);
    s.pause();
    try std.testing.expectEqual(@as(?u8, null), s.acquire());
    s.resumeSeat();
    try std.testing.expect(s.needs_modeset and s.pending == null);
    try std.testing.expect(s.acquire() != null);
    try std.testing.expectEqual(@as(?u8, null), s.flipComplete(99)); // a stale event is ignored

    // Triple buffering offers a slot that is neither front nor pending.
    var t: drm.ScanoutState = .{ .slot_count = 3, .front = 0 };
    try std.testing.expectEqual(@as(?u8, 1), t.acquire());
    t.front = 1;
    try std.testing.expectEqual(@as(?u8, 0), t.acquire());
}

test "native render: DrawList clipping, capacity and SoftRaster coverage" {
    const dl = @import("native/draw_list.zig");
    var buf: [2]dl.Cmd = undefined;
    var list = dl.DrawList.init(&buf, 8, 8, .{ .a = 1 });
    const red: dl.Color = .{ .r = 1, .a = 1 };
    list.addRect(.{ .rect = .{ .x = 20, .y = 0, .w = 4, .h = 4 }, .fill = red, .clip = list.output() }); // off screen
    list.addRect(.{ .rect = .{ .x = 0, .y = 0, .w = 4, .h = 4 }, .fill = .{}, .clip = list.output() }); // invisible
    try std.testing.expectEqual(@as(usize, 0), list.len);
    list.addRect(.{ .rect = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .fill = red, .clip = .{ .x = 0, .y = 0, .w = 4, .h = 8 } });
    list.addRect(.{ .rect = .{ .x = 4, .y = 4, .w = 4, .h = 4 }, .radius = 2, .fill = .{ .g = 1, .a = 1 }, .clip = list.output() });
    list.addRect(.{ .rect = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .fill = red, .clip = list.output() });
    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expectEqual(@as(usize, 1), list.dropped);

    var px: [64]u32 = undefined;
    const t: dl.SoftTarget = .{ .pixels = &px, .width = 8, .height = 8, .stride_px = 8 };
    const st = dl.rasterize(&list, &t, .{}, null);
    try std.testing.expectEqual(@as(usize, 2), st.cmds);
    try std.testing.expectEqual(@as(u32, 0xFFFF0000), t.at(3, 0)); // inside the clip
    try std.testing.expectEqual(@as(u32, 0xFF000000), t.at(4, 0)); // clipped away: clear colour
    try std.testing.expectEqual(@as(u32, 0xFF00FF00), t.at(6, 6)); // rounded rect centre
    try std.testing.expectEqual(@as(u32, 0xFF000000), t.at(7, 7) & 0xFFFF00FF); // its rounded-off corner keeps no red
    try std.testing.expect((t.at(7, 7) >> 8 & 0xFF) < 0x80);

    // A texture command whose texture is missing is skipped, not drawn.
    list.reset(8, 8, .{ .a = 1 });
    list.addSurface(3, .{ .w = 8, .h = 8 }, .{ 0, 0, 1, 1 }, false, 0);
    try std.testing.expectEqual(@as(usize, 1), dl.rasterize(&list, &t, .{}, null).skipped);
}

test "native render: SoftRaster damage-limited frame with a kept glass blur equals a full redraw; a stale blur does not" {
    const dl = @import("native/draw_list.zig");
    const W = 160;
    const H = 120;
    const Scene = struct {
        /// Stripes, a glass pane (key 7) and a window's text on it. `under`
        /// colours one stripe beneath the pane; `ink` the text.
        fn build(list: *dl.DrawList, under: dl.Color, ink: dl.Color, rebuild: bool) void {
            list.reset(W, H, .{ .r = 0.1, .g = 0.1, .b = 0.2, .a = 1 });
            const o = list.output();
            for (0..8) |i| {
                const f: f32 = @floatFromInt(i);
                list.addRect(.{ .rect = .{ .x = f * 20, .y = 0, .w = 10, .h = H }, .fill = .{ .r = f / 8, .g = 1 - f / 8, .b = 0.5, .a = 1 }, .clip = o });
            }
            list.addRect(.{ .rect = .{ .x = 36, .y = 30, .w = 6, .h = 60 }, .fill = under, .clip = o });
            const gi = list.addGlassKeyed(.{ .x = 30, .y = 20, .w = 100, .h = 80 }, 12, 1, .{}, o, 7, false).?;
            list.cmds[gi].glass.rebuild = rebuild;
            std.debug.assert(gi == 9);
            list.addRect(.{ .rect = .{ .x = 60, .y = 50, .w = 30, .h = 10 }, .fill = ink, .clip = o });
        }
    };
    var buf: [32]dl.Cmd = undefined;
    var list = dl.DrawList.init(&buf, W, H, .{});
    var fb: [W * H]u32 = undefined;
    var ref: [W * H]u32 = undefined;
    const t: dl.SoftTarget = .{ .pixels = &fb, .width = W, .height = H, .stride_px = W };
    const rt: dl.SoftTarget = .{ .pixels = &ref, .width = W, .height = H, .stride_px = W };
    var cache: dl.SoftGlassCache = .{};
    defer cache.deinit();
    const white: dl.Color = .{ .r = 1, .g = 1, .b = 1, .a = 1 };
    const blue: dl.Color = .{ .b = 1, .a = 1 };
    const red: dl.Color = .{ .r = 1, .a = 1 };
    // The text and the glass around it.
    const typed: dl.Rect = .{ .x = 52, .y = 42, .w = 46, .h = 26 };

    // Frame 1: a full redraw keeps the pane's blur.
    Scene.build(&list, white, blue, true);
    _ = dl.rasterizeCached(&list, &t, .{}, null, &cache);
    const box = list.cmds[9].glass.blurBox(W, H).?;
    try std.testing.expect(cache.has(7, box));

    // Frame 2: only the text changed. Reusing the blur and repainting just
    // the text gives exactly the full redraw that rebuilds the blur.
    Scene.build(&list, white, red, true);
    _ = dl.rasterizeCached(&list, &rt, .{}, null, null);
    Scene.build(&list, white, red, false);
    list.limitTo(typed);
    _ = dl.rasterizeCached(&list, &t, .{}, null, &cache);
    try std.testing.expectEqualSlices(u32, &ref, &fb);

    // The oracle can fail: a stripe under the pane, outside the damage,
    // changed but the stale blur is reused, so inside the damage the partial
    // frame differs from the full redraw (whose fresh blur spreads it there).
    Scene.build(&list, blue, red, true);
    _ = dl.rasterizeCached(&list, &rt, .{}, null, null);
    Scene.build(&list, blue, red, false);
    list.limitTo(typed);
    _ = dl.rasterizeCached(&list, &t, .{}, null, &cache);
    var differ: usize = 0;
    for (42..68) |y| for (52..98) |x| {
        if (ref[y * W + x] != fb[y * W + x]) differ += 1;
    };
    try std.testing.expect(differ > 0);
}

test "native render: SHM client + SGTG v2 frame composed by NativeCompositor (SoftRaster)" {
    const native_comp = @import("hal/native_compositor.zig");
    const smoke = @import("native/smoke.zig");
    const gpa = std.heap.page_allocator;
    const comp = try gpa.create(native_comp.NativeCompositor);
    defer gpa.destroy(comp);
    try comp.initHeadless(.{ .output_w = 256, .output_h = 160, .output_scale = 1, .render = .soft, .text = false });
    defer comp.deinit();
    const pixels = try gpa.alloc(u32, 256 * 160);
    defer gpa.free(pixels);
    const r = try smoke.run(comp, pixels);
    try std.testing.expect(r.ok());
    try std.testing.expectEqual(@as(u32, smoke.shm_argb), r.shm_px); // the client's bytes, exactly
    try std.testing.expectEqual(@as(usize, 1), r.buffer_releases);
    try std.testing.expectEqual(@as(usize, 0), r.frame.skipped);
    try std.testing.expectEqual(@as(usize, 0), r.frame.dropped);
    // SHM window + SGTG bg + one coalesced cell-bg run + the LayerRect (no fonts: no glyphs).
    try std.testing.expectEqual(@as(usize, 4), r.frame.cmds);
    // Opaque output everywhere: every pixel was composed.
    try std.testing.expectEqual(@as(usize, 256 * 160), r.nonblack);

    // The compositor's own loop composes on commit: a destroyed surface drops its texture.
    try std.testing.expect(comp.out.soft_surfaces[comp.wl.toplevels[0].surface_idx].pixels.len > 0);
    comp.out.dirty = false;
    _ = comp.stepOnce(0);
    try std.testing.expect(!comp.out.dirty); // nothing changed: no re-render
}

test "native render: GPU mode without -Dnative_gpu fails cleanly and leaves nothing open" {
    const native_comp = @import("hal/native_compositor.zig");
    const egl = @import("native/egl_gles.zig");
    if (egl.enabled) return error.SkipZigTest;
    const gpa = std.heap.page_allocator;
    const comp = try gpa.create(native_comp.NativeCompositor);
    defer gpa.destroy(comp);
    try std.testing.expectError(error.NativeGpuDisabled, comp.initHeadless(.{ .output_w = 64, .output_h = 64, .render = .gpu, .text = false }));
}


// ---- Daily-driver Wayland protocols on the native server, at the wire ----

test "a Wayland client's pid is the process that connected, and the focused client's is what j313_sched boosts" {
    // A kernel contract (SO_PEERCRED across processes), so a forked client:
    // a socketpair would report this test's own pid on both ends.
    const wl_server = @import("native/wl_server.zig");
    const linux = std.os.linux;
    var name: [32]u8 = @splat(0);
    const label = try std.fmt.bufPrint(name[1..], "segel-peercred-{d}", .{linux.getpid()});
    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    @memcpy(addr.path[0 .. label.len + 1], name[0 .. label.len + 1]);
    const alen: linux.socklen_t = @intCast(@offsetOf(linux.sockaddr.un, "path") + label.len + 1);
    const lfd: i32 = @intCast(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0));
    defer _ = linux.close(lfd);
    try std.testing.expectEqual(@as(usize, 0), linux.bind(lfd, @ptrCast(&addr), alen));
    try std.testing.expectEqual(@as(usize, 0), linux.listen(lfd, 1));

    const child: i32 = @intCast(@as(isize, @bitCast(linux.fork())));
    try std.testing.expect(child >= 0);
    if (child == 0) {
        const cfd: i32 = @intCast(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM, 0));
        if (linux.connect(cfd, @ptrCast(&addr), alen) != 0) linux.exit(1);
        var b: [1]u8 = undefined;
        // Stay connected until the server hangs up, so the pid is still this one's.
        _ = linux.read(cfd, &b, 1);
        linux.exit(0);
    }
    const afd: i32 = @intCast(linux.accept(lfd, null, null));
    try std.testing.expect(afd >= 0);

    const srv = try std.testing.allocator.create(wl_server.NativeWaylandServer);
    defer std.testing.allocator.destroy(srv);
    srv.* = .{};
    const ci = srv.addClientFd(afd) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, @intCast(child)), srv.clients[ci].pid);
    try std.testing.expectEqual(@as(u32, 0), srv.focusedClientPid());
    srv.surfaces[0] = .{ .used = true, .gen = 1, .client_idx = @intCast(ci) };
    srv.claimKeyboard(.window, srv.surfaceHandle(0));
    try std.testing.expectEqual(@as(u32, @intCast(child)), srv.focusedClientPid());
    srv.deinit(); // closes afd: the child reads EOF and exits
    try std.testing.expectEqual(@as(u32, 0), srv.focusedClientPid());
    var status: i32 = 0;
    _ = linux.waitpid(child, &status, 0);
    const st: u32 = @bitCast(status);
    try std.testing.expect(linux.W.IFEXITED(st) and linux.W.EXITSTATUS(st) == 0);
}

const WlT = struct {
    const wl_server = @import("native/wl_server.zig");
    const wl_wire = @import("native/wl_wire_malm.zig");
    const linux = std.os.linux;
    const W = wl_server.WlWriter;

    const Msg = struct { obj: u32, op: u16, body: [512]u8 = @splat(0), len: usize = 0, fd: i32 = -1 };

    srv: *wl_server.NativeWaylandServer,
    /// init's server (freed by deinit), not wrap's (a NativeCompositor's).
    owned: bool = true,
    fds: [8]i32 = @splat(-1),
    cis: [8]usize = @splat(0),
    n: usize = 0,

    fn init() !WlT {
        const srv = try std.testing.allocator.create(wl_server.NativeWaylandServer);
        srv.* = .{};
        srv.output_w = 1600;
        srv.output_h = 1000;
        srv.output_scale = 1;
        return .{ .srv = srv };
    }

    /// Clients of `srv`, which stays the caller's.
    fn wrap(srv: *wl_server.NativeWaylandServer) WlT {
        return .{ .srv = srv, .owned = false };
    }

    fn deinit(t: *WlT) void {
        if (t.owned) t.srv.deinit();
        for (t.fds[0..t.n]) |fd| if (fd >= 0) {
            _ = linux.close(fd);
        };
        if (t.owned) std.testing.allocator.destroy(t.srv);
    }

    /// A new client with wl_registry 2 (its globals drained). Returns its index here.
    fn connect(t: *WlT) !usize {
        var sv: [2]i32 = undefined;
        if (linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0, &sv) != 0) return error.Socketpair;
        const ci = t.srv.addClientFd(sv[0]) orelse return error.NoSlot;
        const k = t.n;
        t.fds[k] = sv[1];
        t.cis[k] = ci;
        t.n += 1;
        var w: W = .{};
        w.putU32(2);
        t.send(k, w.finish(1, 1));
        t.srv.step();
        var msgs: [64]Msg = undefined;
        _ = t.drain(k, &msgs);
        return k;
    }

    /// Client `k` hangs up (the server sees EOF on its next step).
    fn hangup(t: *WlT, k: usize) void {
        _ = linux.close(t.fds[k]);
        t.fds[k] = -1;
    }

    fn send(t: *WlT, k: usize, bytes: []const u8) void {
        _ = linux.write(t.fds[k], bytes.ptr, bytes.len);
    }

    /// Send a request carrying `fd` via SCM_RIGHTS.
    fn sendFd(t: *WlT, k: usize, bytes: []const u8, fd: i32) void {
        const CmsgHdr = extern struct { len: usize, level: i32, type: i32 };
        const hdr = (@sizeOf(CmsgHdr) + @sizeOf(usize) - 1) & ~@as(usize, @sizeOf(usize) - 1);
        var ctrl: [64]u8 align(@alignOf(usize)) = @splat(0);
        const ch: *CmsgHdr = @ptrCast(&ctrl);
        ch.* = .{ .len = hdr + 4, .level = linux.SOL.SOCKET, .type = 1 };
        std.mem.writeInt(i32, ctrl[hdr..][0..4], fd, .little);
        var iov = [_]std.posix.iovec_const{.{ .base = bytes.ptr, .len = bytes.len }};
        const m: linux.msghdr_const = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &ctrl, .controllen = (hdr + 4 + 7) & ~@as(usize, 7), .flags = 0 };
        _ = linux.sendmsg(t.fds[k], &m, linux.MSG.NOSIGNAL);
    }

    fn req(t: *WlT, k: usize, obj: u32, op: u16, args: []const u32) void {
        var w: W = .{};
        for (args) |a| w.putU32(a);
        t.send(k, w.finish(obj, op));
    }

    fn bind(t: *WlT, k: usize, name: u32, iface: []const u8, ver: u32, id: u32) void {
        var w: W = .{};
        w.putU32(name);
        w.putString(iface);
        w.putU32(ver);
        w.putU32(id);
        t.send(k, w.finish(2, 0));
    }

    /// Every event waiting for client `k`; an fd that came with the bytes
    /// goes on the first message (tests close it).
    fn drain(t: *WlT, k: usize, out: []Msg) usize {
        var raw: [32768]u8 = undefined;
        var raw_len: usize = 0;
        var fds: [16]i32 = @splat(-1);
        var nfd: usize = 0;
        const CmsgHdr = extern struct { len: usize, level: i32, type: i32 };
        while (raw_len < raw.len) {
            var ctrl: [256]u8 align(@alignOf(usize)) = @splat(0);
            var iov = [_]std.posix.iovec{.{ .base = raw[raw_len..].ptr, .len = raw.len - raw_len }};
            var m: linux.msghdr = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &ctrl, .controllen = ctrl.len, .flags = 0 };
            const rc = linux.recvmsg(t.fds[k], &m, linux.MSG.DONTWAIT | linux.MSG.CMSG_CLOEXEC);
            if (linux.errno(rc) != .SUCCESS or rc == 0) break;
            raw_len += rc;
            if (m.controllen >= @sizeOf(CmsgHdr)) {
                const ch: *const CmsgHdr = @ptrCast(@alignCast(&ctrl));
                const data = (@sizeOf(CmsgHdr) + @sizeOf(usize) - 1) & ~@as(usize, @sizeOf(usize) - 1);
                var p = data;
                while (p + 4 <= ch.len and nfd < fds.len) : (p += 4) {
                    fds[nfd] = std.mem.readInt(i32, ctrl[p..][0..4], .little);
                    nfd += 1;
                }
            }
        }
        var pos: usize = 0;
        var n: usize = 0;
        var fi: usize = 0;
        while (pos + 8 <= raw_len and n < out.len) {
            const oid = std.mem.readInt(u32, raw[pos..][0..4], .little);
            const sop = std.mem.readInt(u32, raw[pos + 4 ..][0..4], .little);
            const h = wl_wire.parse_header(oid, sop, raw_len - pos);
            if (!h.valid or !h.complete) break;
            var m: Msg = .{ .obj = oid, .op = h.opcode };
            m.len = @min(h.msg_bytes - 8, m.body.len);
            @memcpy(m.body[0..m.len], raw[pos + 8 .. pos + 8 + m.len]);
            out[n] = m;
            n += 1;
            pos += h.msg_bytes;
        }
        // Attach fds to the events that carry them: keymap, send, receive.
        for (out[0..n]) |*m| {
            if (fi >= nfd) break;
            if (carriesFd(t, k, m.*)) {
                m.fd = fds[fi];
                fi += 1;
            }
        }
        while (fi < nfd) : (fi += 1) _ = linux.close(fds[fi]);
        return n;
    }

    fn carriesFd(t: *WlT, k: usize, m: Msg) bool {
        const cl = &t.srv.clients[t.cis[k]];
        const o = cl.findObj(m.obj) orelse return false;
        return switch (o.kind) {
            .keyboard => m.op == 0,
            .data_source => m.op == 1,
            .primary_selection_source, .data_control_source, .ext_data_control_source => m.op == 0,
            else => false,
        };
    }

    fn step(t: *WlT) void {
        t.srv.step();
    }

    fn u32At(m: *const Msg, i: usize) u32 {
        return std.mem.readInt(u32, m.body[i * 4 ..][0..4], .little);
    }

    fn str(m: *const Msg, at: usize) []const u8 {
        const l = std.mem.readInt(u32, m.body[at..][0..4], .little);
        return m.body[at + 4 .. at + 4 + l - 1];
    }

    fn find(msgs: []const Msg, obj: u32, op: u16) ?*const Msg {
        for (msgs) |*m| if (m.obj == obj and m.op == op) return m;
        return null;
    }

    fn count(msgs: []const Msg, obj: u32, op: u16) usize {
        var c: usize = 0;
        for (msgs) |m| if (m.obj == obj and m.op == op) {
            c += 1;
        };
        return c;
    }

    fn closeFds(msgs: []const Msg) void {
        for (msgs) |m| if (m.fd >= 0) {
            _ = linux.close(m.fd);
        };
    }

    /// wl_compositor 3, xdg_wm_base 4; surface `sid`, xdg_surface sid+1, toplevel sid+2.
    fn toplevel(t: *WlT, k: usize, sid: u32) void {
        t.bind(k, wl_server.GlobalId.compositor, "wl_compositor", 6, 3);
        t.bind(k, wl_server.GlobalId.xdg_wm_base, "xdg_wm_base", 6, 4);
        t.req(k, 3, 0, &.{sid}); // create_surface
        t.req(k, 4, 2, &.{ sid + 1, sid }); // get_xdg_surface
        t.req(k, sid + 1, 1, &.{sid + 2}); // get_toplevel
        t.step();
    }
};

test "wl_server: registry announces every daily-driver global (syncobj only with ops)" {
    var t = try WlT.init();
    defer t.deinit();
    const want = [_][]const u8{
        "xdg_toplevel_tag_manager_v1",      "wp_presentation",              "zwp_pointer_gestures_v1",
        "wp_cursor_shape_manager_v1",       "zwlr_data_control_manager_v1", "ext_data_control_manager_v1",
        "zwp_primary_selection_device_manager_v1", "zwp_virtual_keyboard_manager_v1", "zwlr_virtual_pointer_manager_v1",
        "ext_session_lock_manager_v1",      "ext_idle_notifier_v1",         "zwp_idle_inhibit_manager_v1",
        "zwlr_output_power_manager_v1",     "xdg_activation_v1",            "zwp_relative_pointer_manager_v1",
        "zwp_pointer_constraints_v1",       "zwp_keyboard_shortcuts_inhibit_manager_v1", "xdg_system_bell_v1",
        "zwlr_foreign_toplevel_manager_v1", "ext_foreign_toplevel_list_v1",
    };
    var msgs: [64]WlT.Msg = undefined;
    for (0..2) |round| {
        if (round == 1) t.srv.syncobj_ops = .{ .import_timeline = struct {
            fn f(_: ?*anyopaque, _: i32) ?u32 {
                return 7;
            }
        }.f };
        var sv: [2]i32 = undefined;
        try std.testing.expectEqual(@as(usize, 0), std.os.linux.socketpair(std.os.linux.AF.UNIX, std.os.linux.SOCK.STREAM | std.os.linux.SOCK.NONBLOCK, 0, &sv));
        _ = t.srv.addClientFd(sv[0]) orelse return error.NoSlot;
        t.fds[t.n] = sv[1];
        const k = t.n;
        t.n += 1;
        t.req(k, 1, 1, &.{2});
        t.step();
        const n = t.drain(k, &msgs);
        var seen_sync = false;
        for (want) |iface| {
            var found = false;
            for (msgs[0..n]) |*m| if (m.obj == 2 and m.op == 0 and std.mem.eql(u8, WlT.str(m, 4), iface)) {
                found = true;
            };
            if (!found) {
                std.debug.print("missing global {s}; got {d}:\n", .{ iface, n });
                for (msgs[0..n]) |*m| std.debug.print("  {d}.{d} {s}\n", .{ m.obj, m.op, if (m.obj == 2) WlT.str(m, 4) else "" });
            }
            try std.testing.expect(found);
        }
        for (msgs[0..n]) |*m| if (m.obj == 2 and std.mem.eql(u8, WlT.str(m, 4), "wp_linux_drm_syncobj_manager_v1")) {
            seen_sync = true;
        };
        try std.testing.expectEqual(round == 1, seen_sync);
    }
}

test "wl_server: hotplugged wl_output globals come and go; surfaces enter and leave them; layer surfaces fill theirs" {
    const wl_server = WlT.wl_server;
    const W = WlT.W;
    var t = try WlT.init();
    defer t.deinit();
    const k = try t.connect();
    var msgs: [64]WlT.Msg = undefined;
    // The primary: geometry, mode, scale, name and done.
    t.bind(k, wl_server.GlobalId.output, "wl_output", 4, 10);
    t.step();
    var n = t.drain(k, &msgs);
    try std.testing.expect(WlT.find(msgs[0..n], 10, 0) != null);
    try std.testing.expectEqual(@as(u32, 1600), WlT.u32At(WlT.find(msgs[0..n], 10, 1).?, 1));
    try std.testing.expectEqualStrings("HEADLESS-1", WlT.str(WlT.find(msgs[0..n], 10, 4).?, 0));
    try std.testing.expect(WlT.find(msgs[0..n], 10, 2) != null);
    // A surface's first commit enters the bound output.
    t.bind(k, wl_server.GlobalId.compositor, "wl_compositor", 6, 3);
    t.req(k, 3, 0, &.{20});
    t.req(k, 20, 6, &.{});
    t.step();
    n = t.drain(k, &msgs);
    try std.testing.expectEqual(@as(u32, 10), WlT.u32At(WlT.find(msgs[0..n], 20, 0).?, 0));

    // Hotplug: a new wl_output global on the registry, with its own name.
    const slot = t.srv.addOutput(1920, 1080, 1, "HEADLESS-2").?;
    try std.testing.expectEqual(@as(usize, 2), t.srv.outputCount());
    t.step();
    n = t.drain(k, &msgs);
    const g = WlT.find(msgs[0..n], 2, 0).?;
    try std.testing.expectEqualStrings("wl_output", WlT.str(g, 4));
    const name = WlT.u32At(g, 0);
    try std.testing.expect(name != wl_server.GlobalId.output);
    // Binding it describes it and enters the surface already shown.
    t.bind(k, name, "wl_output", 4, 11);
    t.step();
    n = t.drain(k, &msgs);
    try std.testing.expectEqual(@as(u32, 1920), WlT.u32At(WlT.find(msgs[0..n], 11, 1).?, 1));
    try std.testing.expectEqualStrings("HEADLESS-2", WlT.str(WlT.find(msgs[0..n], 11, 4).?, 0));
    try std.testing.expectEqual(@as(u32, 11), WlT.u32At(WlT.find(msgs[0..n], 20, 0).?, 0));
    // A layer surface on it is sized to it, not to the primary.
    t.bind(k, wl_server.GlobalId.layer_shell, "zwlr_layer_shell_v1", 4, 12);
    t.req(k, 3, 0, &.{21});
    var lw: W = .{};
    lw.putU32(30);
    lw.putU32(21);
    lw.putU32(11);
    lw.putU32(2);
    lw.putString("bar");
    t.send(k, lw.finish(12, 0));
    t.req(k, 21, 6, &.{});
    t.step();
    n = t.drain(k, &msgs);
    const cfg = WlT.find(msgs[0..n], 30, 0).?;
    try std.testing.expectEqual(@as(u32, 1920), WlT.u32At(cfg, 1));
    try std.testing.expectEqual(@as(u32, 1080), WlT.u32At(cfg, 2));

    // Unplug: global_remove, leave for what showed on it, its layer surface closed.
    try std.testing.expect(t.srv.removeOutput(slot));
    try std.testing.expect(!t.srv.removeOutput(slot));
    try std.testing.expect(!t.srv.removeOutput(0));
    try std.testing.expectEqual(@as(usize, 1), t.srv.outputCount());
    t.step();
    n = t.drain(k, &msgs);
    try std.testing.expectEqual(name, WlT.u32At(WlT.find(msgs[0..n], 2, 1).?, 0));
    try std.testing.expectEqual(@as(u32, 11), WlT.u32At(WlT.find(msgs[0..n], 20, 1).?, 0));
    try std.testing.expect(WlT.find(msgs[0..n], 30, 1) != null);
    // Every leave names the unplugged output, never the primary.
    for (msgs[0..n]) |*m| if ((m.obj == 20 or m.obj == 21) and m.op == 1) try std.testing.expectEqual(@as(u32, 11), WlT.u32At(m, 0));
    // A bind racing the removal makes an inert object; the next output gets a fresh name.
    t.bind(k, name, "wl_output", 4, 13);
    const slot2 = t.srv.addOutput(800, 600, 1, "HEADLESS-3").?;
    t.step();
    n = t.drain(k, &msgs);
    try std.testing.expectEqual(@as(usize, 0), WlT.count(msgs[0..n], 13, 1));
    try std.testing.expect(WlT.u32At(WlT.find(msgs[0..n], 2, 0).?, 0) != name);
    try std.testing.expect(t.srv.removeOutput(slot2));
}

test "wl_server: zwp_linux_dmabuf_v1 is v4, and a v3 bind only gets its format(0) and modifier(1) events" {
    // A wrong event opcode makes libwayland drop the connection: GTK (ghostty) failed to open the display.
    // v4 clients ask for feedback instead (get_default_feedback); format and modifier stop at v3.
    var t = try WlT.init();
    defer t.deinit();
    const k = try t.connect();
    var msgs: [64]WlT.Msg = undefined;
    t.req(k, 1, 1, &.{3}); // a second wl_registry lists the globals again
    t.step();
    var n = t.drain(k, &msgs);
    var announced: ?u32 = null;
    for (msgs[0..n]) |*m| if (m.obj == 3 and m.op == 0 and std.mem.eql(u8, WlT.str(m, 4), "zwp_linux_dmabuf_v1")) {
        const l = std.mem.readInt(u32, m.body[4..8], .little);
        const at = 8 + ((l + 3) & ~@as(usize, 3));
        announced = std.mem.readInt(u32, m.body[at..][0..4], .little);
    };
    try std.testing.expectEqual(@as(?u32, 4), announced);
    t.bind(k, WlT.wl_server.GlobalId.linux_dmabuf, "zwp_linux_dmabuf_v1", 3, 10);
    t.step();
    n = t.drain(k, &msgs);
    try std.testing.expectEqual(@as(usize, 3), WlT.count(msgs[0..n], 10, 0));
    try std.testing.expectEqual(@as(usize, 3), WlT.count(msgs[0..n], 10, 1));
    for (msgs[0..n]) |m| if (m.obj == 10) try std.testing.expect(m.op <= 1);
}

test "wl_server: xdg_toplevel_tag sets kaj's pane tag and description on the toplevel" {
    var t = try WlT.init();
    defer t.deinit();
    const a = try t.connect();
    t.toplevel(a, 10);
    t.bind(a, WlT.wl_server.GlobalId.toplevel_tag_manager, "xdg_toplevel_tag_manager_v1", 1, 20);
    var w: WlT.W = .{};
    w.putU32(12);
    w.putString("kaj-pane-42");
    t.send(a, w.finish(20, 1));
    w = .{};
    w.putU32(12);
    w.putString("kaj: build log");
    t.send(a, w.finish(20, 2));
    t.step();
    const tl = t.srv.findToplevelByTag("kaj-pane-42") orelse return error.TagNotSet;
    try std.testing.expectEqualStrings("kaj: build log", tl.description());
    try std.testing.expect(t.srv.findToplevelByTag("kaj-pane-1") == null);
    // A tag aimed at a non-toplevel object is ignored.
    w = .{};
    w.putU32(10);
    w.putString("bogus");
    t.send(a, w.finish(20, 1));
    t.step();
    try std.testing.expect(t.srv.findToplevelByTag("bogus") == null);
}

test "wl_server: virtual keyboard types into the focused client with its own keymap, then the seat's returns" {
    var t = try WlT.init();
    defer t.deinit();
    const linux = std.os.linux;
    const target = try t.connect();
    const typer = try t.connect();
    t.toplevel(target, 10);
    t.bind(target, WlT.wl_server.GlobalId.seat, "wl_seat", 9, 30);
    t.req(target, 30, 1, &.{31}); // get_keyboard
    t.step();
    var msgs: [64]WlT.Msg = undefined;
    WlT.closeFds(msgs[0..t.drain(target, &msgs)]);
    t.srv.claimKeyboard(.window, t.srv.surfaceOf(t.cis[target], 10));
    WlT.closeFds(msgs[0..t.drain(target, &msgs)]);

    t.bind(typer, WlT.wl_server.GlobalId.virtual_keyboard_manager, "zwp_virtual_keyboard_manager_v1", 1, 40);
    t.req(typer, 40, 0, &.{ 0, 41 }); // create_virtual_keyboard(seat, id)
    t.req(typer, 41, 1, &.{ 5, 30, 1 }); // key before keymap: protocol error
    t.step();
    var n = t.drain(typer, &msgs);
    const err = WlT.find(msgs[0..n], 1, 0) orelse return error.NoError;
    try std.testing.expectEqual(@as(u32, 41), WlT.u32At(err, 0));
    try std.testing.expectEqual(@as(u32, 0), WlT.u32At(err, 1)); // no_keymap

    // keymap(format, fd, size): a memfd with a distinct map.
    const km = "xkb_keymap { virtual }";
    const mfd: i32 = @intCast(linux.memfd_create("vk", 0));
    defer _ = linux.close(mfd);
    _ = linux.write(mfd, km.ptr, km.len);
    var w: WlT.W = .{};
    w.putU32(1);
    w.putU32(km.len);
    t.sendFd(typer, w.finish(41, 0), mfd);
    t.req(typer, 41, 1, &.{ 6, 30, 1 }); // key(time, KEY_A, pressed)
    t.req(typer, 41, 2, &.{ 1, 0, 0, 0 }); // modifiers(shift)
    t.step();
    n = t.drain(target, &msgs);
    defer WlT.closeFds(msgs[0..n]);
    const keymap = WlT.find(msgs[0..n], 31, 0) orelse return error.NoKeymap;
    try std.testing.expectEqual(@as(u32, km.len), WlT.u32At(keymap, 1));
    try std.testing.expect(keymap.fd >= 0);
    var buf: [64]u8 = undefined;
    const got = linux.pread(keymap.fd, &buf, buf.len, 0);
    try std.testing.expectEqualStrings(km, buf[0..got]);
    const key = WlT.find(msgs[0..n], 31, 3) orelse return error.NoKey;
    try std.testing.expectEqual(@as(u32, 30), WlT.u32At(key, 2));
    try std.testing.expectEqual(@as(u32, 1), WlT.u32At(key, 3));
    try std.testing.expectEqual(@as(u32, 1), WlT.u32At(WlT.find(msgs[0..n], 31, 4) orelse return error.NoMods, 1));
    // The keymap goes before the key.
    var ki: usize = 0;
    var kk: usize = 0;
    for (msgs[0..n], 0..) |m, i| if (m.obj == 31) {
        if (m.op == 0) ki = i;
        if (m.op == 3) kk = i;
    };
    try std.testing.expect(ki < kk);

    // A second virtual key reuses the map; a real key brings the seat's back.
    t.req(typer, 41, 1, &.{ 7, 30, 0 });
    t.step();
    var m2: [64]WlT.Msg = undefined;
    var n2 = t.drain(target, &m2);
    try std.testing.expectEqual(@as(usize, 0), WlT.count(m2[0..n2], 31, 0));
    try std.testing.expectEqual(@as(usize, 1), WlT.count(m2[0..n2], 31, 3));
    t.srv.sendKeyboardKey(t.cis[target], 8, 31, true);
    n2 = t.drain(target, &m2);
    defer WlT.closeFds(m2[0..n2]);
    const seat_km = WlT.find(m2[0..n2], 31, 0) orelse return error.NoSeatKeymap;
    try std.testing.expect(WlT.u32At(seat_km, 1) != km.len);
}

test "wl_server: virtual pointer motion, absolute motion, button, axis and frame queue for the compositor" {
    var t = try WlT.init();
    defer t.deinit();
    const a = try t.connect();
    t.bind(a, WlT.wl_server.GlobalId.virtual_pointer_manager, "zwlr_virtual_pointer_manager_v1", 2, 50);
    t.req(a, 50, 0, &.{ 0, 51 });
    t.req(a, 51, 0, &.{ 1, 10 * 256, @bitCast(@as(i32, -5 * 256)) });
    t.req(a, 51, 1, &.{ 2, 300, 200, 1600, 1000 });
    t.req(a, 51, 2, &.{ 3, 0x110, 1 });
    t.req(a, 51, 3, &.{ 4, 0, 15 * 256 });
    t.req(a, 51, 4, &.{});
    t.step();
    const ev1 = t.srv.popVirtualInput() orelse return error.NoMotion;
    try std.testing.expectEqual(@as(f32, 10), ev1.motion.dx);
    try std.testing.expectEqual(@as(f32, -5), ev1.motion.dy);
    const ev2 = t.srv.popVirtualInput() orelse return error.NoAbs;
    try std.testing.expectEqual(@as(u32, 300), ev2.motion_absolute.x);
    try std.testing.expectEqual(@as(u32, 1000), ev2.motion_absolute.y_extent);
    const ev3 = t.srv.popVirtualInput() orelse return error.NoButton;
    try std.testing.expectEqual(@as(u32, 0x110), ev3.button.button);
    try std.testing.expect(ev3.button.pressed);
    const ev4 = t.srv.popVirtualInput() orelse return error.NoAxis;
    try std.testing.expectEqual(@as(f32, 15), ev4.axis.value);
    try std.testing.expect((t.srv.popVirtualInput() orelse return error.NoFrame) == .frame);
    try std.testing.expect(t.srv.popVirtualInput() == null);
}

test "wl_server: clipboard and primary selection cross wl_data_device, primary-selection, wlr and ext data-control" {
    var t = try WlT.init();
    defer t.deinit();
    const linux = std.os.linux;
    const G = WlT.wl_server.GlobalId;
    const app = try t.connect(); // wl_data_device + primary selection
    const ctl = try t.connect(); // wlr data-control v2 (a clipboard manager)
    const ext = try t.connect(); // ext data-control
    var msgs: [64]WlT.Msg = undefined;

    t.bind(app, G.seat, "wl_seat", 9, 3);
    t.bind(app, G.data_device_manager, "wl_data_device_manager", 3, 4);
    t.req(app, 4, 1, &.{ 5, 3 }); // get_data_device
    t.bind(app, G.primary_selection_manager, "zwp_primary_selection_device_manager_v1", 1, 6);
    t.req(app, 6, 1, &.{ 7, 3 }); // get_device
    t.bind(ctl, G.data_control_manager, "zwlr_data_control_manager_v1", 2, 4);
    t.req(ctl, 4, 1, &.{ 5, 0 });
    t.bind(ext, G.ext_data_control_manager, "ext_data_control_manager_v1", 1, 4);
    t.req(ext, 4, 1, &.{ 5, 0 });
    t.step();
    for ([_]usize{ app, ctl, ext }) |k| _ = t.drain(k, &msgs);

    // The app copies: the data-control devices see the clipboard offer.
    t.req(app, 4, 0, &.{20}); // create_data_source
    var w: WlT.W = .{};
    w.putString("text/plain");
    t.send(app, w.finish(20, 0));
    t.req(app, 5, 1, &.{ 20, 1 }); // set_selection
    t.step();
    var n = t.drain(ctl, &msgs);
    const sel = WlT.find(msgs[0..n], 5, 1) orelse return error.NoCtlSelection;
    const offer = WlT.u32At(sel, 0);
    try std.testing.expect(offer != 0);
    try std.testing.expectEqualStrings("text/plain", WlT.str(WlT.find(msgs[0..n], offer, 0) orelse return error.NoMime, 0));
    n = t.drain(ext, &msgs);
    try std.testing.expect(WlT.u32At(WlT.find(msgs[0..n], 5, 1) orelse return error.NoExtSelection, 0) != 0);

    // The manager pastes through its offer: the app's source gets send(mime, fd).
    var pipe: [2]i32 = undefined;
    _ = linux.pipe2(&pipe, .{ .CLOEXEC = true });
    defer _ = linux.close(pipe[0]);
    w = .{};
    w.putString("text/plain");
    t.sendFd(ctl, w.finish(offer, 0), pipe[1]);
    _ = linux.close(pipe[1]);
    t.step();
    n = t.drain(app, &msgs);
    const send = WlT.find(msgs[0..n], 20, 1) orelse return error.NoSend;
    try std.testing.expect(send.fd >= 0);
    _ = linux.write(send.fd, "hi", 2);
    WlT.closeFds(msgs[0..n]);
    var rb: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 2), linux.read(pipe[0], &rb, rb.len));

    // The manager takes over the clipboard: the app's source is cancelled,
    // its wl_data_device gets the manager's offer.
    t.req(ctl, 4, 0, &.{30});
    w = .{};
    w.putString("text/html");
    t.send(ctl, w.finish(30, 0));
    t.req(ctl, 5, 0, &.{30}); // set_selection
    t.step();
    n = t.drain(app, &msgs);
    try std.testing.expect(WlT.find(msgs[0..n], 20, 2) != null); // cancelled
    const app_sel = WlT.find(msgs[0..n], 5, 5) orelse return error.NoAppSelection;
    try std.testing.expectEqualStrings("text/html", WlT.str(WlT.find(msgs[0..n], WlT.u32At(app_sel, 0), 0) orelse return error.NoHtml, 0));

    // Primary selection: the app's primary device and the v2 manager both see it.
    t.req(app, 6, 0, &.{40}); // create_source
    w = .{};
    w.putString("UTF8_STRING");
    t.send(app, w.finish(40, 0));
    t.req(app, 7, 0, &.{ 40, 2 }); // set_selection(source, serial)
    t.step();
    n = t.drain(ctl, &msgs);
    try std.testing.expect(WlT.u32At(WlT.find(msgs[0..n], 5, 3) orelse return error.NoPrimary, 0) != 0);
    n = t.drain(ext, &msgs);
    try std.testing.expect(WlT.u32At(WlT.find(msgs[0..n], 5, 3) orelse return error.NoExtPrimary, 0) != 0);
    try std.testing.expect(t.srv.primary_source_idx != null);

    // The manager disconnects: its clipboard source goes, every device sees an empty selection.
    t.hangup(ctl);
    t.step();
    try std.testing.expect(t.srv.selection_source_idx == null);
    n = t.drain(app, &msgs);
    const cleared = WlT.find(msgs[0..n], 5, 5) orelse return error.NoClear;
    try std.testing.expectEqual(@as(u32, 0), WlT.u32At(cleared, 0));
}

/// The four selection families a device can speak, as the tests drive them.
const SelFam = enum(u2) { core, primary, wlr, ext };

const SelDev = struct {
    used: bool = false,
    ver: u32 = 1,
    id: u32 = 0,
    /// Per selection (0 clipboard, 1 primary): got any selection event, the
    /// offer it named (0 = empty), and that offer's mime set.
    seen: [2]bool = .{ false, false },
    offer: [2]u32 = .{ 0, 0 },
    mask: [2]u8 = .{ 0, 0 },
};

const SelSrc = struct { used: bool = false, id: u32 = 0, fam: SelFam = .core, mask: u8 = 0 };
const SelOwner = struct { k: usize, src: u32, mask: u8, fam: SelFam };

const SelClient = struct {
    k: usize = 0,
    /// Never destroys a superseded offer (the leak that filled segel's table).
    hoards: bool = false,
    next_id: u32 = 10,
    mgr: [4]u32 = @splat(0),
    mgr_ver: [4]u32 = @splat(0),
    devs: [4]SelDev = @splat(.{}),
    /// Offers being announced: id -> mimes seen so far (a small ring).
    pend_id: [32]u32 = @splat(0),
    pend_mask: [32]u8 = @splat(0),
    pend_n: usize = 0,
    /// Superseded offers this client kept (hoarders only).
    stale: [64]u32 = @splat(0),
    stale_fam: [64]SelFam = @splat(.core),
    stale_n: usize = 0,
    srcs: [8]SelSrc = @splat(.{}),

    fn id(c: *SelClient) u32 {
        c.next_id += 1;
        return c.next_id;
    }
};

const sel_mimes = [_][]const u8{ "text/plain", "text/plain;charset=utf-8", "UTF8_STRING", "image/png", "text/html" };

/// Which selection events a device of `fam` at `ver` gets (wlr v1 has no primary).
fn selApplies(fam: SelFam, ver: u32, w: usize) bool {
    return switch (fam) {
        .core => w == 0,
        .primary => w == 1,
        .wlr => w == 0 or ver >= 2,
        .ext => true,
    };
}

fn selEventOp(fam: SelFam, w: usize) u16 {
    return switch (fam) {
        .core => 5,
        .primary => 1,
        .wlr, .ext => if (w == 0) 1 else 3,
    };
}

const SelReach = struct { overflow: usize = 0, fresh_after_overflow: usize = 0, pasted: usize = 0, stale_receive: usize = 0, cleared: usize = 0, hoarders: usize = 0 };

const SelCase = struct {
    t: *WlT,
    cl: [6]SelClient = @splat(.{}),
    n: usize = 0,
    model: [2]?SelOwner = .{ null, null },
    offers_issued: usize = 0,
    msgs: []WlT.Msg,
    counts: [6]usize = @splat(0),

    const G = WlT.wl_server.GlobalId;

    fn bindMgr(s: *SelCase, c: *SelClient, fam: SelFam, r: std.Random) void {
        const f = @intFromEnum(fam);
        if (c.mgr[f] != 0) return;
        const mid = c.id();
        const ver: u32 = switch (fam) {
            .core => 3,
            .primary, .ext => 1,
            .wlr => r.intRangeAtMost(u32, 1, 2),
        };
        switch (fam) {
            .core => s.t.bind(c.k, G.data_device_manager, "wl_data_device_manager", ver, mid),
            .primary => s.t.bind(c.k, G.primary_selection_manager, "zwp_primary_selection_device_manager_v1", ver, mid),
            .wlr => s.t.bind(c.k, G.data_control_manager, "zwlr_data_control_manager_v1", ver, mid),
            .ext => s.t.bind(c.k, G.ext_data_control_manager, "ext_data_control_manager_v1", ver, mid),
        }
        c.mgr[f] = mid;
        c.mgr_ver[f] = ver;
    }

    /// Step the server, then read every client's events into its state:
    /// offers and their mimes, selection events (a non-hoarder destroys the
    /// offer each one supersedes). Returns how many source send events came.
    fn pump(s: *SelCase) !usize {
        s.t.step();
        var sends: usize = 0;
        for (s.cl[0..s.n], 0..) |*c, ci| {
            const msgs = s.msgs[ci * 256 ..][0..256];
            const n = s.t.drain(c.k, msgs);
            s.counts[ci] = n;
            try std.testing.expect(n < msgs.len); // nothing lost to the test's own buffer
            for (msgs[0..n]) |*m| {
                if (m.obj >= 0xff000000 and m.op == 0) { // offer(mime) on an announced offer
                    for (c.pend_id[0..@min(c.pend_n, 32)], 0..) |pid, pi| if (pid == m.obj) {
                        const mime = WlT.str(m, 0);
                        for (sel_mimes, 0..) |sm, bi| if (std.mem.eql(u8, sm, mime)) {
                            c.pend_mask[pi] |= @as(u8, 1) << @intCast(bi);
                        };
                    };
                    continue;
                }
                for (&c.devs, 0..) |*d, fi| {
                    if (!d.used or d.id != m.obj) continue;
                    const fam: SelFam = @enumFromInt(fi);
                    if (m.op == 0) { // data_offer(new id)
                        c.pend_id[c.pend_n % 32] = WlT.u32At(m, 0);
                        c.pend_mask[c.pend_n % 32] = 0;
                        c.pend_n += 1;
                        s.offers_issued += 1;
                        continue;
                    }
                    for (0..2) |w| {
                        if (!selApplies(fam, d.ver, w) or m.op != selEventOp(fam, w)) continue;
                        const new = WlT.u32At(m, 0);
                        const old = d.offer[w];
                        if (old != 0 and old != new) {
                            if (c.hoards) {
                                if (c.stale_n < c.stale.len) {
                                    c.stale[c.stale_n] = old;
                                    c.stale_fam[c.stale_n] = fam;
                                    c.stale_n += 1;
                                }
                            } else s.t.req(c.k, old, if (fam == .core) 2 else 1, &.{}); // destroy
                        }
                        d.seen[w] = true;
                        d.offer[w] = new;
                        d.mask[w] = 0;
                        if (new != 0) {
                            for (c.pend_id[0..@min(c.pend_n, 32)], 0..) |pid, pi| if (pid == new) {
                                d.mask[w] = c.pend_mask[pi];
                            };
                        }
                    }
                }
                // a source's send(mime, fd)
                for (c.srcs) |src| if (src.used and src.id == m.obj and m.op == (if (src.fam == .core) @as(u16, 1) else 0)) {
                    sends += 1;
                };
            }
        }
        return sends;
    }

    /// Safety, after every step: every device agrees with the model, and the
    /// server holds no more offers than live (device, selection) pairs.
    fn check(s: *SelCase) !void {
        var pairs: usize = 0;
        for (s.cl[0..s.n]) |*c| for (c.devs, 0..) |d, fi| {
            if (!d.used) continue;
            const fam: SelFam = @enumFromInt(fi);
            for (0..2) |w| {
                if (!selApplies(fam, d.ver, w)) continue;
                pairs += 1;
                const want = s.model[w];
                // A data-control or primary device hears its selection as soon as
                // it exists; a wl_data_device at the latest when there is one.
                if (fam != .core or want != null) try std.testing.expect(d.seen[w]);
                if (!d.seen[w]) continue;
                try std.testing.expectEqual(want != null, d.offer[w] != 0);
                if (want) |o| try std.testing.expectEqual(o.mask, d.mask[w]);
            }
        };
        var live: usize = 0;
        for (s.t.srv.data_offers) |o| live += @intFromBool(o.used);
        try std.testing.expect(live <= pairs);
    }

    fn setModel(s: *SelCase, w: usize, o: ?SelOwner) void {
        s.model[w] = o;
    }
};

test "wl_server: selections reach every device whatever the clients keep (T617: a full offer table hung wl-paste)" {
    // Promise: every data-control or primary device hears the current
    // selection when it is made and whenever it changes, and pasting from
    // the offer it holds reaches the owner, however many offers other
    // clients never destroyed. Model: who owns each selection and its
    // mimes. Swarm per case: 2..6 clients, a share of hoarders (none, some,
    // all), action weights, and run length from a handful to 300 steps.
    // On the old server a hoarder filled the 32-slot offer table and every
    // later device got no selection event at all.
    const cfg = TestCfg.init("selection-model", "SEGEL_SEL_SEED", 0x7617, "SEGEL_SEL_CASES", 120);
    var master = std.Random.DefaultPrng.init(cfg.seed);
    var reach = SelReach{};
    const msgs = try std.testing.allocator.alloc(WlT.Msg, 6 * 256);
    defer std.testing.allocator.free(msgs);
    const linux = std.os.linux;
    const Act = enum { device, copy, clear, drop_src, paste, stale_paste };
    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        var prng = std.Random.DefaultPrng.init(master.random().int(u64));
        const r = prng.random();
        var t = try WlT.init();
        defer t.deinit();
        var s = SelCase{ .t = &t, .msgs = msgs };
        s.n = r.intRangeAtMost(usize, 2, 6);
        const hoard_pct: u8 = switch (r.uintLessThan(u8, 3)) {
            0 => 0,
            1 => 50,
            else => 100,
        };
        var hoarders: usize = 0;
        for (s.cl[0..s.n]) |*c| {
            c.* = .{ .k = try t.connect(), .hoards = r.uintLessThan(u8, 100) < hoard_pct };
            hoarders += @intFromBool(c.hoards);
        }
        reach.hoarders += hoarders;
        var weights: [std.meta.fieldNames(Act).len]u32 = undefined;
        var total: u32 = 0;
        while (total == 0) {
            for (&weights) |*w| w.* = if (r.uintLessThan(u8, 4) != 0) r.intRangeAtMost(u32, 1, 10) else 0;
            total = 0;
            for (weights) |w| total += w;
        }
        weights[@intFromEnum(Act.device)] += 1; // every case can make a device
        total += 1;
        const steps: usize = switch (r.uintLessThan(u8, 6)) {
            0, 1 => r.uintAtMost(usize, 8),
            2, 3 => r.intRangeAtMost(usize, 9, 60),
            else => r.intRangeAtMost(usize, 61, 300),
        };
        var overflowed = false;
        for (0..steps) |step| {
            errdefer std.debug.print("selection model: case {d} step {d}\n", .{ case, step });
            var pick = r.uintLessThan(u32, total);
            const act: Act = for (weights, 0..) |w, i| {
                if (pick < w) break @enumFromInt(i);
                pick -= w;
            } else unreachable;
            const c = &s.cl[r.uintLessThan(usize, s.n)];
            const fam = r.enumValue(SelFam);
            const f = @intFromEnum(fam);
            switch (act) {
                .device => {
                    if (c.devs[f].used) continue;
                    s.bindMgr(c, fam, r);
                    const did = c.id();
                    c.devs[f] = .{ .used = true, .id = did, .ver = c.mgr_ver[f] };
                    s.t.req(c.k, c.mgr[f], 1, &.{ did, 0 }); // get_(data_)device(id, seat)
                    _ = try s.pump();
                    const fresh = &c.devs[f];
                    if (s.offers_issued > 32 and hoarders > 0) {
                        for (0..2) |w| if (selApplies(fam, fresh.ver, w) and s.model[w] != null and fresh.offer[w] != 0) {
                            reach.fresh_after_overflow += 1;
                        };
                    }
                },
                .copy => {
                    if (!c.devs[f].used) continue;
                    const d = c.devs[f];
                    var w: usize = if (fam == .primary) 1 else 0;
                    if ((fam == .ext or (fam == .wlr and d.ver >= 2)) and r.boolean()) w = 1;
                    // The server keeps MAX_DATA_SOURCES live sources; clients
                    // here destroy theirs only by drop_src, so stay under it.
                    var live_srcs: usize = 0;
                    for (s.cl[0..s.n]) |*x| for (x.srcs) |sx| {
                        live_srcs += @intFromBool(sx.used);
                    };
                    if (live_srcs >= WlT.wl_server.MAX_DATA_SOURCES) continue;
                    const slot = for (&c.srcs) |*sl| {
                        if (!sl.used) break sl;
                    } else continue;
                    const sid = c.id();
                    s.t.req(c.k, c.mgr[f], 0, &.{sid}); // create_(data_)source
                    const mask: u8 = r.intRangeAtMost(u8, 1, 31);
                    for (sel_mimes, 0..) |mime, bi| if (mask & (@as(u8, 1) << @intCast(bi)) != 0) {
                        var ww: WlT.W = .{};
                        ww.putString(mime);
                        s.t.send(c.k, ww.finish(sid, 0));
                    };
                    slot.* = .{ .used = true, .id = sid, .fam = fam, .mask = mask };
                    switch (fam) {
                        .core => s.t.req(c.k, d.id, 1, &.{ sid, 1 }),
                        .primary => s.t.req(c.k, d.id, 0, &.{ sid, 1 }),
                        .wlr, .ext => s.t.req(c.k, d.id, if (w == 0) 0 else 2, &.{sid}),
                    }
                    s.setModel(w, .{ .k = c.k, .src = sid, .mask = mask, .fam = fam });
                    _ = try s.pump();
                },
                .clear => {
                    if (!c.devs[f].used or fam == .core or fam == .primary) continue;
                    const d = c.devs[f];
                    const w: usize = if ((fam == .ext or d.ver >= 2) and r.boolean()) 1 else 0;
                    s.t.req(c.k, d.id, if (w == 0) 0 else 2, &.{0});
                    if (s.model[w] != null) reach.cleared += 1;
                    s.setModel(w, null);
                    _ = try s.pump();
                },
                .drop_src => {
                    const si = r.uintLessThan(usize, c.srcs.len);
                    const src = c.srcs[si];
                    if (!src.used) continue;
                    s.t.req(c.k, src.id, 1, &.{}); // destroy
                    c.srcs[si] = .{};
                    for (0..2) |w| if (s.model[w]) |o| if (o.k == c.k and o.src == src.id) {
                        s.setModel(w, null);
                        reach.cleared += 1;
                    };
                    _ = try s.pump();
                },
                .paste, .stale_paste => {
                    // A stale receive first (when asked and kept), then a paste
                    // from the current offer: the stale one must reach nobody
                    // and must not take the paste's fd.
                    var stale_pipe: [2]i32 = .{ -1, -1 };
                    if (act == .stale_paste and c.stale_n > 0) {
                        const si = r.uintLessThan(usize, c.stale_n);
                        _ = linux.pipe2(&stale_pipe, .{ .CLOEXEC = true });
                        var ww: WlT.W = .{};
                        ww.putString("text/plain");
                        s.t.sendFd(c.k, ww.finish(c.stale[si], if (c.stale_fam[si] == .core) 1 else 0), stale_pipe[1]);
                        _ = linux.close(stale_pipe[1]);
                        reach.stale_receive += 1;
                    }
                    defer if (stale_pipe[0] >= 0) {
                        _ = linux.close(stale_pipe[0]);
                    };
                    const d = c.devs[f];
                    var w: usize = 2;
                    if (d.used) for (0..2) |ww| if (selApplies(fam, d.ver, ww) and d.offer[ww] != 0) {
                        w = ww;
                    };
                    var pipe: [2]i32 = .{ -1, -1 };
                    var mime_i: usize = 0;
                    if (w < 2) {
                        const mask = d.mask[w];
                        if (mask == 0) return error.OfferWithoutMimes;
                        while (mask & (@as(u8, 1) << @intCast(mime_i)) == 0) mime_i += 1;
                        _ = linux.pipe2(&pipe, .{ .CLOEXEC = true });
                        var ww: WlT.W = .{};
                        ww.putString(sel_mimes[mime_i]);
                        s.t.sendFd(c.k, ww.finish(d.offer[w], if (fam == .core) 1 else 0), pipe[1]);
                        _ = linux.close(pipe[1]);
                    }
                    defer if (pipe[0] >= 0) {
                        _ = linux.close(pipe[0]);
                    };
                    const sends = try s.pump();
                    try std.testing.expectEqual(@as(usize, @intFromBool(w < 2)), sends);
                    if (stale_pipe[0] >= 0) { // the server dropped its end: EOF, nothing written
                        var b: [1]u8 = undefined;
                        try std.testing.expectEqual(@as(usize, 0), linux.read(stale_pipe[0], &b, 1));
                    }
                    if (w < 2) {
                        const o = s.model[w].?;
                        const oc = for (s.cl[0..s.n], 0..) |*x, xi| {
                            if (x.k == o.k) break xi;
                        } else unreachable;
                        const om = s.msgs[oc * 256 ..][0..s.counts[oc]];
                        const send = WlT.find(om, o.src, if (o.fam == .core) 1 else 0) orelse return error.NoSend;
                        try std.testing.expectEqualStrings(sel_mimes[mime_i], WlT.str(send, 0));
                        try std.testing.expect(send.fd >= 0);
                        _ = linux.write(send.fd, "p", 1);
                        WlT.closeFds(om);
                        var b: [2]u8 = undefined;
                        try std.testing.expectEqual(@as(usize, 1), linux.read(pipe[0], &b, 2));
                        reach.pasted += 1;
                    }
                },
            }
            try s.check();
            if (!overflowed and s.offers_issued > 32 and hoarders > 0) {
                overflowed = true;
                reach.overflow += 1;
            }
        }
    }
    errdefer std.debug.print("selection model reach: {any}\n", .{reach});
    // Reach: hoarding past the old table, a device made after it, pastes
    // (fresh and through a superseded offer), selections emptied.
    try std.testing.expect(reach.overflow > 0);
    try std.testing.expect(reach.fresh_after_overflow > 0);
    try std.testing.expect(reach.pasted > 0);
    try std.testing.expect(reach.stale_receive > 0);
    try std.testing.expect(reach.cleared > 0);
}

const ScReach = struct { ready_v1: usize = 0, ready_v3: usize = 0, failed: usize = 0, clipped: usize = 0, scaled: usize = 0 };

test "wl_server: screencopy speaks the bound version and copies the composed pixels (T617: grim aborted on event 6)" {
    // Promise: a screencopy client gets only the events its bound version
    // has (buffer_done from v3; grim binds v1 and libwayland aborts on
    // anything else), and a copy into a matching wl_shm buffer holds the
    // output's pixels over the asked region (opaque; outside the output,
    // black), or else failed. Model: the region scaled to physical px and
    // cropped from a random frame. Swarm per case: version, output size and
    // scale, full or region (boundary menu: 0, edges, past the edge), and a
    // buffer that matches or is off in size, format, stride or pool length.
    const linux = std.os.linux;
    const G = WlT.wl_server.GlobalId;
    const cfg = TestCfg.init("screencopy-model", "SEGEL_SC_SEED", 0x617c, "SEGEL_SC_CASES", 150);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const r = prng.random();
    var reach = ScReach{};
    var msgs: [64]WlT.Msg = undefined;
    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        var t = try WlT.init();
        defer t.deinit();
        const ow = r.intRangeAtMost(i32, 1, 48);
        const oh = r.intRangeAtMost(i32, 1, 48);
        t.srv.output_w = ow;
        t.srv.output_h = oh;
        const s120 = ([_]i32{ 120, 150, 192, 240 })[r.uintLessThan(usize, 4)];
        t.srv.output_scale_120 = @intCast(s120);
        const px = try std.testing.allocator.alloc(u32, @intCast(ow * oh));
        defer std.testing.allocator.free(px);
        for (px) |*p| p.* = r.int(u32);
        const ver = r.intRangeAtMost(u32, 1, 3);
        const a = try t.connect();
        t.bind(a, G.screencopy_manager, "zwlr_screencopy_manager_v1", ver, 4);
        t.bind(a, G.shm, "wl_shm", 1, 5);
        // full output, or a region (logical px) from a boundary menu
        const region = r.boolean();
        const edge = [_]i32{ 0, 1, -3, ow - 1, ow, oh, @divTrunc(ow, 2) };
        var lx: i32 = 0;
        var ly: i32 = 0;
        var lw: i32 = ow;
        var lh: i32 = oh;
        if (region) {
            lx = edge[r.uintLessThan(usize, edge.len)];
            ly = edge[r.uintLessThan(usize, edge.len)];
            lw = r.intRangeAtMost(i32, 1, 40);
            lh = r.intRangeAtMost(i32, 1, 40);
            t.req(a, 4, 1, &.{ 10, 0, 0, @bitCast(lx), @bitCast(ly), @bitCast(lw), @bitCast(lh) });
        } else t.req(a, 4, 0, &.{ 10, 1, 0 });
        t.step();
        var n = t.drain(a, &msgs);
        // model of the frame in physical px
        const fx: i32 = if (region) @divTrunc(lx * s120, 120) else 0;
        const fy: i32 = if (region) @divTrunc(ly * s120, 120) else 0;
        const fw: i32 = @max(if (region) @divTrunc(lw * s120, 120) else ow, 1);
        const fh: i32 = @max(if (region) @divTrunc(lh * s120, 120) else oh, 1);
        errdefer std.debug.print("screencopy case {d}: v{d} out {d}x{d}@{d} frame {d},{d} {d}x{d}\n", .{ case, ver, ow, oh, s120, fx, fy, fw, fh });
        const buf_ev = WlT.find(msgs[0..n], 10, 0) orelse return error.NoBufferEvent;
        try std.testing.expectEqual(@as(u32, @intCast(fw)), WlT.u32At(buf_ev, 1));
        try std.testing.expectEqual(@as(u32, @intCast(fh)), WlT.u32At(buf_ev, 2));
        try std.testing.expectEqual(@as(u32, @intCast(fw * 4)), WlT.u32At(buf_ev, 3));
        const fmt = WlT.u32At(buf_ev, 0);
        try std.testing.expect(fmt == 0 or fmt == 1);
        // Only events this version has: buffer 0, flags 1, ready 2, failed 3;
        // damage 4 from v2; linux_dmabuf 5 and buffer_done 6 from v3.
        for (msgs[0..n]) |m| if (m.obj == 10) try std.testing.expect(m.op <= 3 or (ver >= 2 and m.op == 4) or (ver >= 3 and m.op <= 6));
        try std.testing.expectEqual(@as(usize, @intFromBool(ver >= 3)), WlT.count(msgs[0..n], 10, 6));
        if (region and (fx < 0 or fy < 0 or fx + fw > ow or fy + fh > oh)) reach.clipped += 1;
        if (region and s120 != 120) reach.scaled += 1;

        // The client's buffer: matching, or off in one way.
        const fault = r.uintLessThan(u8, 6); // 0..2 match, 3 size, 4 format, 5 pool shorter than its claim
        const bw: i32 = if (fault == 3) fw + 1 else fw;
        const stride: i32 = bw * 4 + @as(i32, if (r.boolean()) 0 else 8);
        const bfmt: u32 = if (fault == 4) 0x34325258 else ([_]u32{ 0, 1 })[r.uintLessThan(usize, 2)];
        const off: i32 = if (r.boolean()) 0 else 64;
        const size: i32 = off + stride * fh;
        const mfd: i32 = @intCast(linux.memfd_create("sc", 0));
        defer _ = linux.close(mfd);
        _ = linux.ftruncate(mfd, if (fault == 5) @divTrunc(size, 2) else size);
        var w: WlT.W = .{};
        w.putU32(11);
        w.putI32(size);
        t.sendFd(a, w.finish(5, 0), mfd); // create_pool(11, fd, size)
        t.req(a, 11, 0, &.{ 12, @bitCast(off), @bitCast(bw), @bitCast(fh), @bitCast(stride), bfmt });
        const with_damage = ver >= 2 and r.boolean();
        t.req(a, 10, if (with_damage) 2 else 0, &.{12});
        t.req(a, 10, 0, &.{12}); // a second copy of the same frame is ignored
        t.step();
        n = t.drain(a, &msgs);
        try std.testing.expectEqual(@as(usize, 0), WlT.count(msgs[0..n], 10, 2)); // not ready before the pixels
        try std.testing.expect(t.srv.screencopyPending());
        const give = r.uintLessThan(u8, 8) != 0;
        t.srv.completeScreencopy(if (give) px else null, @intCast(ow), @intCast(oh), 5 * std.time.ns_per_s + 7);
        n = t.drain(a, &msgs);
        try std.testing.expect(!t.srv.screencopyPending());
        const ok = give and fault <= 2;
        try std.testing.expectEqual(@as(usize, @intFromBool(ok)), WlT.count(msgs[0..n], 10, 2));
        try std.testing.expectEqual(@as(usize, @intFromBool(!ok)), WlT.count(msgs[0..n], 10, 3));
        for (msgs[0..n]) |m| if (m.obj == 10) try std.testing.expect(m.op <= 3 or (ver >= 2 and m.op == 4) or (ver >= 3 and m.op <= 6));
        if (!ok) {
            reach.failed += 1;
            continue;
        }
        const ready = WlT.find(msgs[0..n], 10, 2).?;
        try std.testing.expectEqual(@as(u32, 5), WlT.u32At(ready, 1));
        if (ver == 1) reach.ready_v1 += 1 else if (ver == 3) reach.ready_v3 += 1;
        const got = try std.testing.allocator.alloc(u8, @intCast(size));
        defer std.testing.allocator.free(got);
        try std.testing.expectEqual(got.len, linux.pread(mfd, got.ptr, got.len, 0));
        for (0..@intCast(fh)) |y| for (0..@intCast(fw)) |x| {
            const sx = fx + @as(i32, @intCast(x));
            const sy = fy + @as(i32, @intCast(y));
            const inside = sx >= 0 and sy >= 0 and sx < ow and sy < oh;
            const want: u32 = (if (inside) px[@intCast(sy * ow + sx)] else 0) | 0xff000000;
            const at: usize = @intCast(off + @as(i32, @intCast(y)) * stride + @as(i32, @intCast(x)) * 4);
            try std.testing.expectEqual(want, std.mem.readInt(u32, got[at..][0..4], .little));
        };
    }
    errdefer std.debug.print("screencopy reach: {any}\n", .{reach});
    try std.testing.expect(reach.ready_v1 > 0);
    try std.testing.expect(reach.ready_v3 > 0);
    try std.testing.expect(reach.failed > 0);
    try std.testing.expect(reach.clipped > 0);
    try std.testing.expect(reach.scaled > 0);
}

test "wl_server: xdg-output gives grim and slurp the output's logical box before their roundtrip ends (T617: grim wrote a 0x0 PNG)" {
    // Promise: zxdg_output_manager_v1 is on every registry, and a client that
    // asks for an output's xdg_output then syncs (grim's and slurp's start)
    // has, before the callback, a nonzero logical size equal to what a
    // layer surface on that output is configured to (slurp draws there and
    // grim crops in that space), at 0,0; the name at v2+; and the batch
    // closed by wl_output.done at v3 (xdg_output.done before), with only
    // the events the bound versions have. Swarm per case: primary size and
    // scale (integer or fractional, in 120ths), an optional hotplugged output picked instead, the
    // wl_output version 1..4 and the manager version 1..3.
    const G = WlT.wl_server.GlobalId;
    const W = WlT.W;
    const cfg = TestCfg.init("xdg-output-model", "SEGEL_XO_SEED", 0x617d, "SEGEL_XO_CASES", 120);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const r = prng.random();
    var reach = struct { v1: usize = 0, v3: usize = 0, hotplug: usize = 0, scaled: usize = 0, fractional: usize = 0, old_output: usize = 0 }{};
    var msgs: [96]WlT.Msg = undefined;
    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        var t = try WlT.init();
        defer t.deinit();
        t.srv.output_w = r.intRangeAtMost(i32, 1, 4000);
        t.srv.output_h = r.intRangeAtMost(i32, 1, 3000);
        // The primary's scale as segel sets it: fractional (1.6 on the M1
        // Air) in 120ths, wl_output's integer one its ceiling.
        const s120: u32 = if (r.boolean()) 120 * r.intRangeAtMost(u32, 1, 3) else r.intRangeAtMost(u32, 121, 359);
        t.srv.output_scale_120 = s120;
        t.srv.output_scale = @intCast((s120 + 119) / 120);
        const hot = r.boolean();
        var hw: i32 = 0;
        var hh: i32 = 0;
        var hs: i32 = 0;
        if (hot) {
            hw = r.intRangeAtMost(i32, 1, 4000);
            hh = r.intRangeAtMost(i32, 1, 3000);
            hs = r.intRangeAtMost(i32, 1, 3);
            _ = t.srv.addOutput(hw, hh, hs, "HEADLESS-2").?;
        }
        const a = try t.connect();
        // A second registry: what a fresh client sees.
        t.req(a, 1, 1, &.{3});
        t.srv.step();
        var n = t.drain(a, &msgs);
        var announced: u32 = 0;
        var head_name: u32 = G.output;
        for (msgs[0..n]) |*m| if (m.obj == 3 and m.op == 0) {
            const iface = WlT.str(m, 4);
            if (std.mem.eql(u8, iface, "zxdg_output_manager_v1")) {
                try std.testing.expectEqual(G.xdg_output_manager, WlT.u32At(m, 0));
                announced = WlT.u32At(m, (8 + ((iface.len + 1 + 3) & ~@as(usize, 3))) / 4);
            }
            if (std.mem.eql(u8, iface, "wl_output") and WlT.u32At(m, 0) != G.output) head_name = WlT.u32At(m, 0);
        };
        try std.testing.expect(announced >= 3);
        const pick_hot = hot and r.boolean();
        const name = if (pick_hot) head_name else G.output;
        const pw: i32 = if (pick_hot) hw else t.srv.output_w;
        const ph: i32 = if (pick_hot) hh else t.srv.output_h;
        const ps: i32 = if (pick_hot) hs else t.srv.output_scale;
        // The primary's logical box is at its fractional scale, rounded.
        const want_w: u32 = if (pick_hot) @intCast(@max(@divTrunc(pw, ps), 1)) else @max(@as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(pw)) * 120 / @as(f64, @floatFromInt(s120))))), 1);
        const want_h: u32 = if (pick_hot) @intCast(@max(@divTrunc(ph, ps), 1)) else @max(@as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(ph)) * 120 / @as(f64, @floatFromInt(s120))))), 1);
        const ov = r.intRangeAtMost(u32, 1, 4);
        const mv = r.intRangeAtMost(u32, 1, 3);
        errdefer std.debug.print("xdg-output case {d}: out {d}x{d}@{d} hot={} wl_output v{d} manager v{d}\n", .{ case, pw, ph, ps, pick_hot, ov, mv });
        // grim: bind, get_xdg_output, roundtrip.
        t.bind(a, name, "wl_output", ov, 10);
        t.bind(a, G.xdg_output_manager, "zxdg_output_manager_v1", mv, 11);
        t.req(a, 11, 1, &.{ 12, 10 });
        t.req(a, 1, 0, &.{13}); // wl_display.sync
        t.srv.step();
        n = t.drain(a, &msgs);
        var cb_at: ?usize = null;
        for (msgs[0..n], 0..) |m, i| if (m.obj == 13 and m.op == 0) {
            cb_at = i;
        };
        const before = msgs[0..(cb_at orelse return error.NoSyncDone)];
        const pos = WlT.find(before, 12, 0) orelse return error.NoLogicalPosition;
        try std.testing.expectEqual(@as(u32, 0), WlT.u32At(pos, 0));
        try std.testing.expectEqual(@as(u32, 0), WlT.u32At(pos, 1));
        const size = WlT.find(before, 12, 1) orelse return error.NoLogicalSize;
        try std.testing.expectEqual(want_w, WlT.u32At(size, 0));
        try std.testing.expectEqual(want_h, WlT.u32At(size, 1));
        // Only events the versions have: xdg_output name/description from v2,
        // done (2) only below v3; wl_output.done (2) from wl_output v2.
        for (before) |m| if (m.obj == 12) try std.testing.expect(m.op <= 2 or (mv >= 2 and m.op <= 4));
        try std.testing.expectEqual(@as(usize, @intFromBool(mv < 3)), WlT.count(before, 12, 2));
        if (mv >= 2) try std.testing.expectEqualStrings(if (pick_hot) "HEADLESS-2" else "HEADLESS-1", WlT.str(WlT.find(before, 12, 3).?, 0));
        // wl_output.done: one from the bind (v2+), one more closing the xdg batch at v3.
        const want_done: usize = if (ov >= 2) 1 + @as(usize, @intFromBool(mv >= 3)) else 0;
        try std.testing.expectEqual(want_done, WlT.count(before, 10, 2));
        // slurp's space: a layer surface on that output is configured to the same box.
        t.bind(a, G.compositor, "wl_compositor", 6, 20);
        t.bind(a, G.layer_shell, "zwlr_layer_shell_v1", 4, 21);
        t.req(a, 20, 0, &.{22});
        var lw: W = .{};
        lw.putU32(23);
        lw.putU32(22);
        lw.putU32(10);
        lw.putU32(3);
        lw.putString("selection");
        t.send(a, lw.finish(21, 0));
        t.req(a, 22, 6, &.{});
        t.srv.step();
        n = t.drain(a, &msgs);
        const conf = WlT.find(msgs[0..n], 23, 0) orelse return error.NoLayerConfigure;
        try std.testing.expectEqual(want_w, WlT.u32At(conf, 1));
        try std.testing.expectEqual(want_h, WlT.u32At(conf, 2));
        // destroy both; the server forgets them.
        t.req(a, 12, 0, &.{});
        t.req(a, 11, 0, &.{});
        t.srv.step();
        try std.testing.expect(t.srv.clients[t.cis[a]].findObj(12) == null);
        try std.testing.expect(t.srv.clients[t.cis[a]].findObj(11) == null);
        if (mv == 1) reach.v1 += 1;
        if (mv == 3) reach.v3 += 1;
        if (pick_hot) reach.hotplug += 1;
        if (ps > 1) reach.scaled += 1;
        if (!pick_hot and s120 % 120 != 0) reach.fractional += 1;
        if (ov == 1) reach.old_output += 1;
    }
    errdefer std.debug.print("xdg-output reach: {any}\n", .{reach});
    try std.testing.expect(reach.v1 > 0);
    try std.testing.expect(reach.v3 > 0);
    try std.testing.expect(reach.hotplug > 0);
    try std.testing.expect(reach.scaled > 0);
    try std.testing.expect(reach.fractional > 0);
    try std.testing.expect(reach.old_output > 0);
}

test "wl_server: every event speaks its object's bound version (slurp aborted on wl_seat.name, so Cmd+Shift+I did nothing)" {
    // Promise: a client only gets the events that exist at the version it
    // bound (libwayland-client aborts the whole client on any other:
    // slurp binds wl_seat v1 and died on wl_seat.name, from v2), and a
    // child object speaks its parent's version (wl_surface its
    // wl_compositor's, xdg_toplevel its xdg_wm_base's). Oracle: each
    // interface's event `since` list, copied by hand from the protocol XML
    // (wl_event_since.zig is generated from it).
    // Swarm per case: the bound versions of wl_seat, wl_compositor,
    // xdg_wm_base, wl_output, wl_data_device_manager and
    // zwp_pointer_gestures_v1; then a random run of keyboard and pointer
    // traffic (enter, keys, modifiers, motion, buttons, axis bundles and
    // stops, frames); and one queueTx batch of random events to those
    // objects, which must come out as exactly the speakable ones in order.
    const G = WlT.wl_server.GlobalId;
    const W = WlT.W;
    const cfg = TestCfg.init("event-since", "SEGEL_SINCE_SEED", 0x646a, "SEGEL_SINCE_CASES", 200);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const r = prng.random();
    // Event `since` per opcode (wayland.xml 1.23, xdg-shell.xml 6).
    const seat_since = [_]u32{ 1, 2 };
    const pointer_since = [_]u32{ 1, 1, 1, 1, 1, 5, 5, 5, 5, 8, 9 };
    const keyboard_since = [_]u32{ 1, 1, 1, 1, 1, 4 };
    const surface_since = [_]u32{ 1, 1, 6, 6 };
    const output_since = [_]u32{ 1, 1, 2, 2, 4, 4 };
    const toplevel_since = [_]u32{ 1, 1, 4, 5 };
    const xdg_surface_since = [_]u32{1};
    const source_since = [_]u32{ 1, 1, 1, 3, 3, 3 };
    const hold_since = [_]u32{ 3, 3 };
    const Obj = struct { id: u32, ver: u32, since: []const u32 };
    var reach = struct { name_sent: usize = 0, name_withheld: usize = 0, dropped_live: usize = 0, frames_v5: usize = 0, batch_dropped: usize = 0 }{};
    var msgs: [256]WlT.Msg = undefined;
    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        var t = try WlT.init();
        defer t.deinit();
        const sv = r.intRangeAtMost(u32, 1, 9);
        const cv = r.intRangeAtMost(u32, 1, 6);
        const wv = r.intRangeAtMost(u32, 1, 6);
        const ov = r.intRangeAtMost(u32, 1, 4);
        const dv = r.intRangeAtMost(u32, 1, 3);
        const gv = r.intRangeAtMost(u32, 1, 3);
        errdefer std.debug.print("event-since case {d}: seat v{d} compositor v{d} wm_base v{d} output v{d} data v{d} gestures v{d}\n", .{ case, sv, cv, wv, ov, dv, gv });
        const a = try t.connect();
        const ci = t.cis[a];
        t.bind(a, G.seat, "wl_seat", sv, 4);
        t.bind(a, G.compositor, "wl_compositor", cv, 5);
        t.bind(a, G.xdg_wm_base, "xdg_wm_base", wv, 6);
        t.bind(a, G.output, "wl_output", ov, 7);
        t.bind(a, G.data_device_manager, "wl_data_device_manager", dv, 13);
        t.bind(a, G.pointer_gestures, "zwp_pointer_gestures_v1", gv, 14);
        t.req(a, 4, 0, &.{8}); // get_pointer
        t.req(a, 4, 1, &.{9}); // get_keyboard
        t.req(a, 13, 0, &.{15}); // create_data_source
        t.req(a, 14, 3, &.{ 16, 8 }); // get_hold_gesture
        t.req(a, 5, 0, &.{10}); // create_surface
        t.req(a, 6, 2, &.{ 11, 10 }); // get_xdg_surface
        t.req(a, 11, 1, &.{12}); // get_toplevel
        t.req(a, 10, 6, &.{}); // commit
        t.step();
        const objs = [_]Obj{
            .{ .id = 4, .ver = sv, .since = &seat_since },
            .{ .id = 7, .ver = ov, .since = &output_since },
            .{ .id = 8, .ver = sv, .since = &pointer_since },
            .{ .id = 9, .ver = sv, .since = &keyboard_since },
            .{ .id = 10, .ver = cv, .since = &surface_since },
            .{ .id = 11, .ver = wv, .since = &xdg_surface_since },
            .{ .id = 12, .ver = wv, .since = &toplevel_since },
            .{ .id = 15, .ver = dv, .since = &source_since },
            .{ .id = 16, .ver = gv, .since = &hold_since },
        };
        // Children speak their parent's version.
        const cl = &t.srv.clients[ci];
        for (objs) |o| try std.testing.expectEqual(o.ver, (cl.findObj(o.id) orelse return error.NoObject).version);
        const n = t.drain(a, &msgs);
        if (WlT.find(msgs[0..n], 4, 1) != null) reach.name_sent += 1 else reach.name_withheld += 1;
        try std.testing.expectEqual(sv >= 2, WlT.find(msgs[0..n], 4, 1) != null);
        // Random input traffic to the surface.
        var total = n;
        for (0..r.intRangeAtMost(usize, 1, 24)) |_| {
            const tm = r.int(u32);
            switch (r.uintLessThan(u8, 8)) {
                0 => t.srv.claimKeyboard(.window, if (r.boolean()) t.srv.surfaceOf(ci, 10) else null),
                1 => t.srv.sendKeyboardKey(ci, tm, r.intRangeAtMost(u32, 1, 120), r.boolean()),
                2 => t.srv.sendKeyboardModifiers(ci, r.int(u4), 0, r.int(u2), 0),
                3 => t.srv.movePointerFocus(if (r.boolean()) t.srv.surfaceOf(ci, 10) else null, 5, 5),
                4 => t.srv.sendPointerMotion(ci, tm, r.float(f32) * 100, r.float(f32) * 100),
                5 => t.srv.sendPointerButton(ci, tm, 0x110 + r.uintLessThan(u32, 3), r.boolean()),
                6 => t.srv.sendPointerAxisBundle(ci, tm, r.uintLessThan(u32, 4), r.boolean(), r.float(f32) * 10 - 5, r.float(f32) * 10 - 5, r.intRangeAtMost(i32, -240, 240), r.intRangeAtMost(i32, -240, 240)),
                else => {
                    t.srv.sendPointerAxisStopBundle(ci, tm, r.uintLessThan(u32, 4), r.boolean(), r.boolean());
                    t.srv.sendPointerFrame(ci);
                },
            }
            _ = cl.flushTx();
            total += t.drain(a, msgs[total..]);
            if (total > msgs.len - 64) {
                for (msgs[0..total]) |*m| try speaks(&objs, m);
                WlT.closeFds(msgs[0..total]);
                total = 0;
            }
        }
        for (msgs[0..total]) |*m| try speaks(&objs, m);
        WlT.closeFds(msgs[0..total]);
        if (sv >= 5) reach.frames_v5 += 1;
        // One batch of random events through queueTx.
        var batch: [4096]u8 = undefined;
        var want: [4096]u8 = undefined;
        var blen: usize = 0;
        var wlen: usize = 0;
        for (0..r.intRangeAtMost(usize, 1, 40)) |_| {
            const o = objs[r.uintLessThan(usize, objs.len)];
            const op: u16 = @intCast(r.uintLessThan(usize, o.since.len));
            var w: W = .{};
            for (0..r.uintLessThan(usize, 4)) |_| w.putU32(r.int(u32));
            const bytes = w.finish(o.id, op);
            @memcpy(batch[blen .. blen + bytes.len], bytes);
            blen += bytes.len;
            if (o.ver >= o.since[op]) {
                @memcpy(want[wlen .. wlen + bytes.len], bytes);
                wlen += bytes.len;
            } else reach.batch_dropped += 1;
        }
        _ = cl.flushTx();
        const before = cl.tx_len;
        cl.queueTx(batch[0..blen]);
        try std.testing.expectEqualSlices(u8, want[0..wlen], cl.tx_buf[before..cl.tx_len]);
        if (sv < 5) reach.dropped_live += 1;
    }
    errdefer std.debug.print("event-since reach: {any}\n", .{reach});
    try std.testing.expect(reach.name_sent > 0);
    try std.testing.expect(reach.name_withheld > 0);
    try std.testing.expect(reach.frames_v5 > 0);
    try std.testing.expect(reach.dropped_live > 0);
    try std.testing.expect(reach.batch_dropped > 0);
}

fn speaks(objs: anytype, m: *const WlT.Msg) !void {
    for (objs) |o| if (o.id == m.obj) {
        if (m.op >= o.since.len or o.ver < o.since[m.op]) {
            std.debug.print("event {d}.{d} sent to a v{d} object\n", .{ m.obj, m.op, o.ver });
            return error.EventNewerThanBoundVersion;
        }
    };
}

test "wl_server: session lock locks, refuses a second locker, survives the locker's death, unlocks" {
    var t = try WlT.init();
    defer t.deinit();

    const G = WlT.wl_server.GlobalId;
    var msgs: [64]WlT.Msg = undefined;
    const locker = try t.connect();
    const rival = try t.connect();
    t.toplevel(locker, 10);
    t.bind(locker, G.session_lock_manager, "ext_session_lock_manager_v1", 1, 20);
    t.req(locker, 20, 1, &.{21}); // lock
    t.req(locker, 21, 1, &.{ 22, 10, 0 }); // get_lock_surface
    t.step();
    var n = t.drain(locker, &msgs);
    try std.testing.expect(WlT.find(msgs[0..n], 21, 0) != null); // locked
    const cfg = WlT.find(msgs[0..n], 22, 0) orelse return error.NoConfigure;
    try std.testing.expectEqual(@as(u32, 1600), WlT.u32At(cfg, 1));
    try std.testing.expectEqual(@as(u32, 1000), WlT.u32At(cfg, 2));
    try std.testing.expect(t.srv.seat.locked);
    try std.testing.expectEqual(@as(?usize, t.cis[locker]), t.srv.keyboardClient());

    t.bind(rival, G.session_lock_manager, "ext_session_lock_manager_v1", 1, 20);
    t.req(rival, 20, 1, &.{21});
    t.step();
    n = t.drain(rival, &msgs);
    try std.testing.expect(WlT.find(msgs[0..n], 21, 1) != null); // finished

    // The locker crashes: fail closed.
    t.hangup(locker);
    t.step();
    try std.testing.expect(t.srv.seat.locked);
    try std.testing.expect(t.srv.keyboardClient() == null);

    // A new locker may take over, and only it unlocks.
    t.req(rival, 20, 1, &.{23});
    t.step();
    n = t.drain(rival, &msgs);
    try std.testing.expect(WlT.find(msgs[0..n], 23, 0) != null);
    t.req(rival, 23, 2, &.{}); // unlock_and_destroy
    t.step();
    try std.testing.expect(!t.srv.seat.locked);
}

test "wl_server: output power reports and switches DPMS mode, rejects bad modes" {
    var t = try WlT.init();
    defer t.deinit();
    const G = WlT.wl_server.GlobalId;
    var msgs: [64]WlT.Msg = undefined;
    const a = try t.connect();
    const b = try t.connect();
    for ([_]usize{ a, b }) |k| {
        t.bind(k, G.output, "wl_output", 4, 3);
        t.bind(k, G.output_power_manager, "zwlr_output_power_manager_v1", 1, 4);
        t.req(k, 4, 0, &.{ 5, 3 });
    }
    t.step();
    var n = t.drain(b, &msgs);
    try std.testing.expectEqual(@as(u32, 1), WlT.u32At(WlT.find(msgs[0..n], 5, 0) orelse return error.NoMode, 0));
    _ = t.drain(a, &msgs);
    t.req(a, 5, 0, &.{0}); // off
    t.step();
    try std.testing.expectEqual(@as(u32, 0), t.srv.outputPowerMode(0));
    n = t.drain(b, &msgs);
    try std.testing.expectEqual(@as(u32, 0), WlT.u32At(WlT.find(msgs[0..n], 5, 0) orelse return error.NoBroadcast, 0));
    t.req(a, 5, 0, &.{7});
    t.step();
    n = t.drain(a, &msgs);
    try std.testing.expect(WlT.find(msgs[0..n], 1, 0) != null); // invalid_mode
    try std.testing.expectEqual(@as(u32, 0), t.srv.outputPowerMode(0));
}

test "wl_server: pointer gestures deliver swipe, pinch and hold begin/update/end" {
    var t = try WlT.init();
    defer t.deinit();
    var msgs: [64]WlT.Msg = undefined;
    const a = try t.connect();
    t.bind(a, WlT.wl_server.GlobalId.pointer_gestures, "zwp_pointer_gestures_v1", 3, 20);
    t.req(a, 20, 0, &.{ 21, 0 });
    t.req(a, 20, 1, &.{ 22, 0 });
    t.req(a, 20, 3, &.{ 23, 0 });
    t.step();
    const ci = t.cis[a];
    t.srv.sendGestureBegin(ci, .swipe, 100, 10, 3);
    t.srv.sendGestureUpdate(ci, .swipe, 101, 4, -2, 1, 0);
    t.srv.sendGestureEnd(ci, .swipe, 102, false);
    t.srv.sendGestureBegin(ci, .pinch, 200, 10, 2);
    t.srv.sendGestureUpdate(ci, .pinch, 201, 0, 0, 1.5, 90);
    t.srv.sendGestureEnd(ci, .pinch, 202, true);
    t.srv.sendGestureBegin(ci, .hold, 300, 10, 1);
    t.srv.sendGestureEnd(ci, .hold, 301, false);
    const n = t.drain(a, &msgs);
    const sb = WlT.find(msgs[0..n], 21, 0) orelse return error.NoSwipeBegin;
    try std.testing.expectEqual(@as(u32, 3), WlT.u32At(sb, 3));
    const su = WlT.find(msgs[0..n], 21, 1) orelse return error.NoSwipeUpdate;
    try std.testing.expectEqual(@as(u32, 4 * 256), WlT.u32At(su, 1));
    try std.testing.expectEqual(@as(u32, 12), su.len);
    try std.testing.expect(WlT.find(msgs[0..n], 21, 2) != null);
    const pu = WlT.find(msgs[0..n], 22, 1) orelse return error.NoPinchUpdate;
    try std.testing.expectEqual(@as(u32, 384), WlT.u32At(pu, 3)); // scale 1.5
    try std.testing.expectEqual(@as(u32, 1), WlT.u32At(WlT.find(msgs[0..n], 22, 2) orelse return error.NoPinchEnd, 2)); // cancelled
    try std.testing.expect(WlT.find(msgs[0..n], 23, 0) != null);
    try std.testing.expect(WlT.find(msgs[0..n], 23, 1) != null); // hold end is opcode 1
    try std.testing.expectEqual(@as(usize, 0), WlT.count(msgs[0..n], 23, 2));
}

test "wl_server: xdg_activation focuses only with a token from input in the focused client" {
    var t = try WlT.init();
    defer t.deinit();
    const G = WlT.wl_server.GlobalId;
    var msgs: [64]WlT.Msg = undefined;
    const launcher = try t.connect();
    const app = try t.connect();
    t.toplevel(launcher, 10);
    t.toplevel(app, 10);
    t.srv.claimKeyboard(.window, t.srv.surfaceOf(t.cis[launcher], 10));
    for ([_]usize{ launcher, app }) |k| t.bind(k, G.activation, "xdg_activation_v1", 1, 20);

    // The focused launcher asks with a seat serial from its focused surface
    // (presence.activation, as wlroots): done(token).
    t.req(launcher, 20, 1, &.{21});
    t.req(launcher, 21, 0, &.{ 9, 0 }); // set_serial
    t.req(launcher, 21, 2, &.{10}); // set_surface
    t.req(launcher, 21, 3, &.{}); // commit
    t.step();
    var n = t.drain(launcher, &msgs);
    const done = WlT.find(msgs[0..n], 21, 0) orelse return error.NoToken;
    var tok_buf: [64]u8 = undefined;
    const tok = tok_buf[0..WlT.str(done, 0).len];
    @memcpy(tok, WlT.str(done, 0));
    t.req(launcher, 21, 4, &.{}); // the token object goes, the token stays valid
    t.step();
    t.hangup(launcher); // and so does the launcher, as launchers do
    t.step();

    // The app activates with it: focus may move.
    var w: WlT.W = .{};
    w.putString(tok);
    w.putU32(10);
    t.send(app, w.finish(20, 2));
    t.step();
    const r = t.srv.takeActivation() orelse return error.NoActivation;
    try std.testing.expectEqual(t.cis[app], r.client_idx);
    try std.testing.expect(r.focus);
    try std.testing.expectEqual(@as(u32, 10), r.surface_obj_id);
    // One use only.
    t.send(app, w.finish(20, 2));
    t.step();
    try std.testing.expect(t.srv.takeActivation() == null);

    // An unfocused client's token (or one without a serial) only marks urgent.
    const editor = try t.connect();
    t.toplevel(editor, 10);
    t.srv.claimKeyboard(.window, t.srv.surfaceOf(t.cis[editor], 10));
    t.req(app, 20, 1, &.{22});
    t.req(app, 22, 0, &.{ 9, 0 });
    t.req(app, 22, 3, &.{});
    t.step();
    n = t.drain(app, &msgs);
    const d2 = WlT.find(msgs[0..n], 22, 0) orelse return error.NoToken2;
    w = .{};
    w.putString(WlT.str(d2, 0));
    w.putU32(10);
    t.send(app, w.finish(20, 2));
    t.step();
    try std.testing.expect(!(t.srv.takeActivation() orelse return error.NoActivation2).focus);
    // An unknown token does nothing.
    w = .{};
    w.putString("segel-forged");
    w.putU32(10);
    t.send(app, w.finish(20, 2));
    t.step();
    try std.testing.expect(t.srv.takeActivation() == null);
}

test "wl_server: presentation feedback is presented after the frame, discarded when superseded" {
    var t = try WlT.init();
    defer t.deinit();
    const G = WlT.wl_server.GlobalId;
    var msgs: [64]WlT.Msg = undefined;
    const a = try t.connect();
    t.toplevel(a, 10);
    t.bind(a, G.output, "wl_output", 4, 5);
    t.bind(a, G.presentation, "wp_presentation", 1, 20);
    t.step();
    var n = t.drain(a, &msgs);
    try std.testing.expectEqual(@as(u32, 1), WlT.u32At(WlT.find(msgs[0..n], 20, 0) orelse return error.NoClock, 0));

    t.req(a, 20, 1, &.{ 10, 21 }); // feedback for commit 1
    t.req(a, 10, 6, &.{}); // commit
    t.req(a, 20, 1, &.{ 10, 22 }); // feedback for commit 2 supersedes 1
    t.req(a, 10, 6, &.{});
    t.req(a, 20, 1, &.{ 10, 23 }); // not committed yet: waits
    t.step();
    try std.testing.expectEqual(@as(usize, 1), t.srv.presentFeedback(5 * std.time.ns_per_s + 123, 16_666_666, 77, 0x1));
    n = t.drain(a, &msgs);
    try std.testing.expect(WlT.find(msgs[0..n], 21, 2) != null); // discarded
    try std.testing.expectEqual(@as(u32, 5), WlT.u32At(WlT.find(msgs[0..n], 22, 0) orelse return error.NoSyncOutput, 0));
    const p = WlT.find(msgs[0..n], 22, 1) orelse return error.NoPresented;
    try std.testing.expectEqual(@as(u32, 5), WlT.u32At(p, 1));
    try std.testing.expectEqual(@as(u32, 123), WlT.u32At(p, 2));
    try std.testing.expectEqual(@as(u32, 77), WlT.u32At(p, 5));
    try std.testing.expectEqual(@as(usize, 0), WlT.count(msgs[0..n], 23, 1));
    t.req(a, 10, 6, &.{});
    t.step();
    try std.testing.expectEqual(@as(usize, 1), t.srv.presentFeedback(6 * std.time.ns_per_s, 0, 78, 0));
}

/// Timelines whose acquire points count as signalled up to `reached`.
const FakeSync = struct {
    next: u32 = 100,
    reached: u64 = 0,
    watches: usize = 0,
    unwatches: usize = 0,
    signals: [8][2]u64 = undefined,
    n_signals: usize = 0,
    destroyed: usize = 0,

    fn ops(self: *FakeSync) @import("native/wl_server.zig").SyncobjOps {
        return .{ .ctx = self, .import_timeline = imp, .ready = ready, .watch = watch, .unwatch = unwatch, .signal = signal, .destroy_timeline = destroy };
    }
    fn imp(ctx: ?*anyopaque, fd: i32) ?u32 {
        const s: *FakeSync = @ptrCast(@alignCast(ctx));
        if (fd < 0) return null;
        s.next += 1;
        return s.next;
    }
    fn ready(ctx: ?*anyopaque, _: u32, point: u64) bool {
        const s: *FakeSync = @ptrCast(@alignCast(ctx));
        return point <= s.reached;
    }
    fn watch(ctx: ?*anyopaque, _: u32, _: u64) i32 {
        const s: *FakeSync = @ptrCast(@alignCast(ctx));
        s.watches += 1;
        return 1000 + @as(i32, @intCast(s.watches)); // never polled: the fake has no epoll
    }
    fn unwatch(ctx: ?*anyopaque, _: i32) void {
        const s: *FakeSync = @ptrCast(@alignCast(ctx));
        s.unwatches += 1;
    }
    fn signal(ctx: ?*anyopaque, h: u32, point: u64) void {
        const s: *FakeSync = @ptrCast(@alignCast(ctx));
        s.signals[s.n_signals] = .{ h, point };
        s.n_signals += 1;
    }
    fn destroy(ctx: ?*anyopaque, _: u32) void {
        const s: *FakeSync = @ptrCast(@alignCast(ctx));
        s.destroyed += 1;
    }
};

fn monoNsT() u64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// The buffer currently shown on client `k`'s surface `sid` (0: none).
fn currentBuffer(t: *WlT, k: usize, sid: u32) u32 {
    for (t.srv.surfaces) |s| {
        if (s.used and s.client_idx == t.cis[k] and s.obj_id == sid) return s.current.buffer_obj_id;
    }
    return 0;
}

test "wl_server: linux-drm-syncobj imports a timeline, holds commits until their acquire point, signals the replaced buffer's release" {
    var t = try WlT.init();
    defer t.deinit();
    const linux = std.os.linux;
    var fake: FakeSync = .{};
    t.srv.syncobj_ops = fake.ops();
    var msgs: [64]WlT.Msg = undefined;
    const a = try t.connect();
    t.toplevel(a, 10);
    t.bind(a, WlT.wl_server.GlobalId.syncobj_manager, "wp_linux_drm_syncobj_manager_v1", 1, 20);
    const efd: i32 = @intCast(linux.eventfd(0, linux.EFD.CLOEXEC));
    defer _ = linux.close(efd);
    var w: WlT.W = .{};
    w.putU32(21);
    t.sendFd(a, w.finish(20, 2), efd); // import_timeline(21, fd)
    t.req(a, 20, 1, &.{ 22, 10 }); // get_surface(22, surface 10)
    t.req(a, 20, 1, &.{ 23, 10 }); // again: surface_exists
    t.step();
    var n = t.drain(a, &msgs);
    const dup = WlT.find(msgs[0..n], 1, 0) orelse return error.NoSurfaceExists;
    try std.testing.expectEqual(@as(u32, 20), WlT.u32At(dup, 0));
    try std.testing.expectEqual(@as(u32, 0), WlT.u32At(dup, 1));

    // A buffer without points is a protocol error (no_acquire_point).
    t.req(a, 10, 1, &.{ 500, 0, 0 }); // attach
    t.req(a, 10, 6, &.{});
    t.step();
    n = t.drain(a, &msgs);
    try std.testing.expectEqual(@as(u32, 4), WlT.u32At(WlT.find(msgs[0..n], 1, 0) orelse return error.NoAcquireErr, 1));

    // acquire 1 / release 2, commit: point 1 has not signalled, so the commit
    // is held (watched), not applied, and nothing waits.
    t.req(a, 10, 1, &.{ 500, 0, 0 });
    t.req(a, 22, 1, &.{ 21, 0, 1 });
    t.req(a, 22, 2, &.{ 21, 0, 2 });
    t.req(a, 10, 3, &.{70}); // frame callback
    t.req(a, 10, 6, &.{});
    t.step();
    try std.testing.expectEqual(@as(usize, 1), t.srv.heldCommits(false));
    try std.testing.expectEqual(@as(usize, 1), fake.watches);
    try std.testing.expectEqual(@as(u32, 0), currentBuffer(&t, a, 10));
    n = t.drain(a, &msgs);
    try std.testing.expectEqual(@as(usize, 0), WlT.count(msgs[0..n], 70, 0)); // no frame done yet
    // A commit with no buffer queues behind it rather than overtaking it.
    t.req(a, 10, 6, &.{});
    t.step();
    try std.testing.expectEqual(@as(u32, 0), currentBuffer(&t, a, 10));
    // The point signals: the next step applies the commit.
    fake.reached = 1;
    t.step();
    try std.testing.expectEqual(@as(usize, 0), t.srv.heldCommits(false));
    try std.testing.expectEqual(@as(usize, 1), fake.unwatches);
    try std.testing.expectEqual(@as(u32, 500), currentBuffer(&t, a, 10));
    n = t.drain(a, &msgs);
    try std.testing.expectEqual(@as(usize, 1), WlT.count(msgs[0..n], 70, 0));
    try std.testing.expectEqual(@as(usize, 0), fake.n_signals);

    // Buffer 502 (acquire 5) is held; buffer 503 (acquire 7) supersedes it
    // before it signals, so 502 is never shown: its release 6 is signalled at once.
    t.req(a, 10, 1, &.{ 502, 0, 0 });
    t.req(a, 22, 1, &.{ 21, 0, 5 });
    t.req(a, 22, 2, &.{ 21, 0, 6 });
    t.req(a, 10, 6, &.{});
    t.req(a, 10, 1, &.{ 503, 0, 0 });
    t.req(a, 22, 1, &.{ 21, 0, 7 });
    t.req(a, 22, 2, &.{ 21, 0, 8 });
    t.req(a, 10, 6, &.{});
    t.step();
    try std.testing.expectEqual(@as(usize, 1), fake.n_signals);
    try std.testing.expectEqual(@as(u64, 6), fake.signals[0][1]);
    try std.testing.expectEqual(@as(u64, 101), fake.signals[0][0]);
    try std.testing.expectEqual(@as(u32, 500), currentBuffer(&t, a, 10));
    // 503's point signals: it replaces 500, whose release 2 is signalled.
    fake.reached = 7;
    t.step();
    try std.testing.expectEqual(@as(u32, 503), currentBuffer(&t, a, 10));
    try std.testing.expectEqual(@as(usize, 2), fake.n_signals);
    try std.testing.expectEqual(@as(u64, 2), fake.signals[1][1]);
    // An already-signalled point is applied in the same step, unwatched.
    fake.reached = 9;
    t.req(a, 10, 1, &.{ 501, 0, 0 });
    t.req(a, 22, 1, &.{ 21, 0, 9 });
    t.req(a, 22, 2, &.{ 21, 0, 10 });
    t.req(a, 10, 6, &.{});
    t.step();
    try std.testing.expectEqual(@as(u32, 501), currentBuffer(&t, a, 10));
    try std.testing.expectEqual(@as(usize, 3), fake.watches); // 502 and 503 were watched, 501 not
    try std.testing.expectEqual(@as(usize, 3), fake.n_signals);
    try std.testing.expectEqual(@as(u64, 8), fake.signals[2][1]); // 503's release
    // A commit with no new buffer and no points is fine.
    t.req(a, 10, 6, &.{});
    t.step();
    n = t.drain(a, &msgs);
    try std.testing.expectEqual(@as(usize, 0), WlT.count(msgs[0..n], 1, 0));
    // Destroying the syncobj surface releases the held buffer.
    t.req(a, 22, 0, &.{});
    t.step();
    try std.testing.expectEqual(@as(usize, 4), fake.n_signals);
    try std.testing.expectEqual(@as(u64, 10), fake.signals[3][1]);
}

test "wl_server: idle notifications idle after their timeout, resume on input, respect inhibitors" {
    var t = try WlT.init();
    defer t.deinit();
    const G = WlT.wl_server.GlobalId;
    var msgs: [64]WlT.Msg = undefined;
    const a = try t.connect();
    t.toplevel(a, 10);
    t.bind(a, G.idle_notifier, "ext_idle_notifier_v1", 2, 20);
    t.req(a, 20, 1, &.{ 21, 1000, 0 }); // idle notification, 1 s
    t.req(a, 20, 2, &.{ 22, 1000, 0 }); // input-idle notification, 1 s
    t.step();
    try std.testing.expectEqual(@as(usize, 0), t.srv.tickIdle(500));
    try std.testing.expectEqual(@as(usize, 2), t.srv.tickIdle(1000));
    var n = t.drain(a, &msgs);
    try std.testing.expect(WlT.find(msgs[0..n], 21, 0) != null);
    try std.testing.expect(WlT.find(msgs[0..n], 22, 0) != null);
    t.srv.notifyActivity(1500);
    n = t.drain(a, &msgs);
    try std.testing.expect(WlT.find(msgs[0..n], 21, 1) != null); // resumed
    try std.testing.expect(WlT.find(msgs[0..n], 22, 1) != null);

    // An inhibitor (a playing video) holds back all but the input-idle one.
    // It counts only on a mapped surface (presence.inhibitorActive); this
    // harness commits no shm, so the toplevel gets a buffer's size and is
    // shown on every output directly.
    for (&t.srv.surfaces) |*s| if (s.used) {
        s.buf_w = 64;
        s.buf_h = 64;
        s.out_mask = 0xff;
    };
    t.bind(a, G.idle_inhibit_manager, "zwp_idle_inhibit_manager_v1", 1, 30);
    t.req(a, 30, 1, &.{ 31, 10 });
    t.step();
    try std.testing.expect(t.srv.idleInhibited());
    try std.testing.expectEqual(@as(usize, 1), t.srv.tickIdle(3000));
    n = t.drain(a, &msgs);
    try std.testing.expectEqual(@as(usize, 0), WlT.count(msgs[0..n], 21, 0));
    try std.testing.expect(WlT.find(msgs[0..n], 22, 0) != null);
    t.req(a, 31, 0, &.{}); // destroy inhibitor
    t.step();
    try std.testing.expect(!t.srv.idleInhibited());
    // The inhibitor held the timer until it went (seen at 9000, after a long
    // sleep): a full timeout from then.
    try std.testing.expectEqual(@as(usize, 0), t.srv.tickIdle(9000));
    try std.testing.expectEqual(@as(usize, 0), t.srv.tickIdle(9999));
    try std.testing.expectEqual(@as(usize, 1), t.srv.tickIdle(10000));
}

test "wl_server: cursor shape sets the pointer's shape and rejects unknown shapes" {
    var t = try WlT.init();
    defer t.deinit();
    var msgs: [64]WlT.Msg = undefined;
    const a = try t.connect();
    t.bind(a, WlT.wl_server.GlobalId.cursor_shape_manager, "wp_cursor_shape_manager_v1", 1, 20);
    t.req(a, 20, 1, &.{ 21, 0 });
    t.req(a, 21, 1, &.{ 1, 9 }); // text
    t.step();
    try std.testing.expectEqual(@as(u32, 9), t.srv.cursor_shape);
    try std.testing.expectEqual(@as(?u16, @intCast(t.cis[a])), t.srv.cursor_shape_client);
    t.req(a, 21, 1, &.{ 2, 99 });
    t.step();
    const n = t.drain(a, &msgs);
    try std.testing.expectEqual(@as(u32, 1), WlT.u32At(WlT.find(msgs[0..n], 1, 0) orelse return error.NoErr, 1));
    try std.testing.expectEqual(@as(u32, 9), t.srv.cursor_shape);
}

test "wl_server: wl_pointer.set_cursor with no surface hides the pointer for its client until it sets one (T593)" {
    var t = try WlT.init();
    defer t.deinit();
    const a = try t.connect();
    const b = try t.connect();
    t.bind(a, WlT.wl_server.GlobalId.compositor, "wl_compositor", 6, 3);
    t.req(a, 3, 0, &.{10}); // create_surface(10)
    t.bind(a, WlT.wl_server.GlobalId.seat, "wl_seat", 7, 15);
    t.req(a, 15, 0, &.{16}); // get_pointer(16)
    t.bind(b, WlT.wl_server.GlobalId.seat, "wl_seat", 7, 15);
    t.req(b, 15, 0, &.{16});
    t.step();
    const ca: usize = t.cis[a];
    const cb: usize = t.cis[b];
    try std.testing.expect(!t.srv.cursorHiddenBy(ca));
    t.req(a, 16, 0, &.{ 1, 0, 0, 0 }); // set_cursor(serial, null, 0, 0)
    t.step();
    try std.testing.expect(t.srv.cursorHiddenBy(ca));
    try std.testing.expect(!t.srv.cursorHiddenBy(cb)); // only while a's surface has the pointer
    try std.testing.expect(!t.srv.cursorHiddenBy(null));
    t.req(a, 16, 0, &.{ 2, 10, 4, 4 }); // set_cursor(serial, surface 10, 4, 4)
    t.step();
    try std.testing.expect(!t.srv.cursorHiddenBy(ca));
    t.req(a, 16, 0, &.{ 3, 0, 0, 0 });
    t.step();
    try std.testing.expect(t.srv.cursorHiddenBy(ca));
    t.srv.movePointerFocus(null, 0, 0);
    t.srv.movePointerFocus(t.srv.surfaceOf(ca, 10), 1, 1); // a client sets its cursor anew on enter
    try std.testing.expect(!t.srv.cursorHiddenBy(ca));
}

// ---------------------------------------------------------------------------
// T561: session-lock isolation, CRTC DPMS, touchpad gestures, DRM syncobj
// ---------------------------------------------------------------------------

/// A memfd wl_shm pool of one solid `argb` w x h buffer for client `k`:
/// wl_shm `shm_id` (bound here), pool `shm_id + 1`, buffer `buf_id`.
fn shmSolid(t: *WlT, k: usize, shm_id: u32, buf_id: u32, w: i32, h: i32, argb: u32) !void {
    const sgtg2 = @import("sgtg2");
    const linux = std.os.linux;
    t.bind(k, WlT.wl_server.GlobalId.shm, "wl_shm", 1, shm_id);
    const size: usize = @intCast(w * h * 4);
    const fd = try sgtg2.createSealedMemfd("t561-shm", size);
    defer _ = linux.close(fd);
    const px = try std.testing.allocator.alloc(u32, @intCast(w * h));
    defer std.testing.allocator.free(px);
    @memset(px, argb);
    _ = linux.pwrite(fd, std.mem.sliceAsBytes(px).ptr, size, 0);
    var wr: WlT.W = .{};
    wr.putU32(shm_id + 1);
    wr.putI32(@intCast(size));
    t.sendFd(k, wr.finish(shm_id, 0), fd); // create_pool
    wr = .{};
    wr.putU32(buf_id);
    wr.putI32(0);
    wr.putI32(w);
    wr.putI32(h);
    wr.putI32(w * 4);
    wr.putU32(0); // ARGB8888
    t.send(k, wr.finish(shm_id + 1, 0)); // create_buffer
}

fn countPx(px: []const u32, argb: u32) usize {
    var c: usize = 0;
    for (px) |p| {
        if ((p & 0x00FFFFFF) == (argb & 0x00FFFFFF)) c += 1;
    }
    return c;
}

test "native render: a locked session shows only the lock surface or black, never a window (SoftRaster)" {
    const native_comp = @import("hal/native_compositor.zig");
    const gpa = std.heap.page_allocator;
    const W = 256;
    const H = 160;
    const comp = try gpa.create(native_comp.NativeCompositor);
    defer gpa.destroy(comp);
    try comp.initHeadless(.{ .output_w = W, .output_h = H, .output_scale = 1, .render = .soft, .text = false });
    defer comp.deinit();
    const px = try gpa.alloc(u32, W * H);
    defer gpa.free(px);

    const frame = struct {
        fn of(c: *native_comp.NativeCompositor, out: []u32) !void {
            c.out.dirty = true;
            const st = c.stepOnce(0);
            try std.testing.expect(st.frame.rendered);
            try std.testing.expect(c.out.readback(out));
        }
    }.of;
    // A real SHM window covering the output, composed by the compositor's own loop.
    var t = WlT.wrap(&comp.wl);
    defer t.deinit();
    var msgs: [64]WlT.Msg = undefined;
    const win_argb: u32 = 0xFFE04030;
    const kw = try t.connect();
    t.toplevel(kw, 10);
    try shmSolid(&t, kw, 30, 40, 64, 64, win_argb);
    t.req(kw, 10, 1, &.{ 40, 0, 0 }); // attach
    t.req(kw, 10, 6, &.{}); // commit
    _ = comp.stepOnce(0);
    try frame(comp, px);
    try std.testing.expectEqual(@as(usize, W * H), countPx(px, win_argb));

    // A locker locks; its lock surface has no buffer yet: black, no window pixel.
    const k = try t.connect();
    t.bind(k, WlT.wl_server.GlobalId.compositor, "wl_compositor", 6, 3);
    t.bind(k, WlT.wl_server.GlobalId.session_lock_manager, "ext_session_lock_manager_v1", 1, 20);
    t.req(k, 3, 0, &.{10}); // create_surface(10)
    t.req(k, 20, 1, &.{21}); // lock(21)
    t.req(k, 21, 1, &.{ 22, 10, 0 }); // get_lock_surface(22, 10, output)
    _ = comp.stepOnce(0);
    try std.testing.expect(comp.wl.seat.locked);
    try frame(comp, px); // (the lock repaints without being asked, too)
    try std.testing.expectEqual(@as(usize, 0), countPx(px, win_argb));
    try std.testing.expectEqual(@as(usize, W * H), countPx(px, 0xFF000000));

    // The lock surface commits a buffer: only its colour is on screen.
    const lock_argb: u32 = 0xFF2050C0;
    const n = t.drain(k, &msgs);
    const cfg = WlT.find(msgs[0..n], 22, 0) orelse return error.NoLockConfigure;
    t.req(k, 22, 1, &.{WlT.u32At(cfg, 0)}); // ack_configure
    try shmSolid(&t, k, 30, 40, 32, 20, lock_argb);
    t.req(k, 10, 1, &.{ 40, 0, 0 }); // attach
    t.req(k, 10, 6, &.{}); // commit
    _ = comp.stepOnce(0);
    try frame(comp, px);
    try std.testing.expectEqual(@as(usize, 0), countPx(px, win_argb));
    try std.testing.expectEqual(@as(usize, W * H), countPx(px, lock_argb));

    // The locker dies: still locked, back to black (fail closed).
    t.hangup(k);
    _ = comp.stepOnce(0);
    try std.testing.expect(comp.wl.seat.locked);
    try frame(comp, px);
    try std.testing.expectEqual(@as(usize, 0), countPx(px, win_argb));
    try std.testing.expectEqual(@as(usize, 0), countPx(px, lock_argb));

    // A new locker takes over and unlocks: the window's pixels return.
    const k2 = try t.connect();
    t.bind(k2, WlT.wl_server.GlobalId.session_lock_manager, "ext_session_lock_manager_v1", 1, 20);
    t.req(k2, 20, 1, &.{21});
    _ = comp.stepOnce(0);
    t.req(k2, 21, 2, &.{}); // unlock_and_destroy
    _ = comp.stepOnce(0);
    try std.testing.expect(!comp.wl.seat.locked);
    try frame(comp, px);
    try std.testing.expectEqual(@as(usize, W * H), countPx(px, win_argb));
}

test "drm_dcp: DPMS off commits CRTC ACTIVE=0, on commits ACTIVE=1 with the mode, frames wait while off" {
    const drm = @import("native/drm_dcp.zig");
    var topo = testTopology();
    const pipe = drm.selectOutputPipe(&topo).?;
    var batch: drm.AtomicBatch = .{};

    try std.testing.expect(drm.buildCrtcPower(&batch, &pipe, false, 77));
    try std.testing.expectEqual(@as(?u64, 0), batchValue(&batch, 30, 31)); // ACTIVE=0
    try std.testing.expectEqual(@as(?u64, null), batchValue(&batch, 30, 32)); // the mode stays
    try std.testing.expectEqual(@as(?u64, null), batchValue(&batch, 41, 100)); // planes untouched
    try std.testing.expectEqual(@as(usize, 1), batch.obj_len);

    try std.testing.expect(drm.buildCrtcPower(&batch, &pipe, true, 77));
    try std.testing.expectEqual(@as(?u64, 1), batchValue(&batch, 30, 31)); // ACTIVE=1
    try std.testing.expectEqual(@as(?u64, 77), batchValue(&batch, 30, 32)); // MODE_ID
    try std.testing.expectEqual(@as(usize, 1), batch.obj_len);
    try std.testing.expect(!drm.buildCrtcPower(&batch, &pipe, true, 0)); // no mode blob
    var no_active = pipe;
    no_active.crtc.prop_active = 0;
    try std.testing.expect(!drm.buildCrtcPower(&batch, &no_active, false, 77));
    try std.testing.expectEqual(drm.DRM_MODE_ATOMIC_ALLOW_MODESET, drm.ScanoutState.power_flags);

    // The state: off stops frames; on restores them; repeats commit nothing.
    var s: drm.ScanoutState = .{ .slot_count = 2 };
    try std.testing.expectEqual(@as(?bool, null), s.powerCommit(true)); // before the modeset: nothing
    s.committed(0);
    _ = s.flipComplete(1);
    try std.testing.expectEqual(@as(?bool, false), s.powerCommit(false));
    s.powered(false);
    try std.testing.expect(s.dpms_off);
    try std.testing.expectEqual(@as(?u8, null), s.acquire()); // no frames while off
    try std.testing.expectEqual(@as(?bool, null), s.powerCommit(false)); // already off
    try std.testing.expectEqual(@as(?bool, true), s.powerCommit(true));
    s.powered(true);
    try std.testing.expectEqual(@as(?u8, 1), s.acquire());
    // A VT switch forgets the power state, which the compositor re-applies.
    s.powered(false);
    s.pause();
    s.resumeSeat();
    try std.testing.expect(!s.dpms_off);
    try std.testing.expectEqual(@as(?bool, false), s.powerCommit(false));
}

test "native: OutputRenderer.setPower turns the scanout CRTC off and on, and survives a refused commit" {
    const native_comp = @import("hal/native_compositor.zig");
    const drm = @import("native/drm_dcp.zig");
    var topo = testTopology();
    var out: native_comp.OutputRenderer = .{ .pipe = drm.selectOutputPipe(&topo).?, .mode_blob = 77 };
    out.state.committed(0);
    _ = out.state.flipComplete(1);
    // A non-DRM fd: the kernel refuses, nothing changes.
    const dev: drm.DrmDevice = .{ .fd = -1 };
    try std.testing.expect(!out.setPower(&dev, false));
    try std.testing.expect(!out.state.dpms_off);
    try std.testing.expectEqual(@as(u64, 1), out.state.failed);
    // A flip still pending: put off (the modeset would be EBUSY), not attempted.
    out.state.committed(1);
    try std.testing.expect(!out.setPower(&dev, false));
    try std.testing.expectEqual(@as(u64, 1), out.state.failed);
    try std.testing.expect(!out.state.dpms_off);
    _ = out.state.flipComplete(2);
    // Paused: nothing to commit until resume.
    out.state.pause();
    try std.testing.expect(out.setPower(&dev, false));
    try std.testing.expect(!out.state.dpms_off);
    // Headless (no pipe): nothing to do.
    var headless: native_comp.OutputRenderer = .{};
    try std.testing.expect(headless.setPower(&dev, false));
}

/// Touchpad frames: each contact (slot, x, y) or a lift (x < 0), then SYN_REPORT at `ms`.
fn tpFrame(dev: anytype, comptime contacts: []const [3]i32, ms: i64, out: []@import("input/evdev.zig").EmittedEvent) usize {
    const evdev = @import("input/evdev.zig");
    const sec = @divTrunc(ms, 1000);
    const usec = @mod(ms, 1000) * 1000;
    var n: usize = 0;
    var scratch: [8]evdev.EmittedEvent = undefined;
    inline for (contacts) |c| {
        const evs = [_]evdev.InputEvent{
            .{ .tv_sec = sec, .tv_usec = usec, .type = evdev.EV_ABS, .code = evdev.ABS_MT_SLOT, .value = c[0] },
            .{ .tv_sec = sec, .tv_usec = usec, .type = evdev.EV_ABS, .code = evdev.ABS_MT_TRACKING_ID, .value = if (c[1] < 0) -1 else 100 + c[0] },
            .{ .tv_sec = sec, .tv_usec = usec, .type = evdev.EV_ABS, .code = evdev.ABS_MT_POSITION_X, .value = @max(c[1], 0) },
            .{ .tv_sec = sec, .tv_usec = usec, .type = evdev.EV_ABS, .code = evdev.ABS_MT_POSITION_Y, .value = c[2] },
        };
        for (evs, 0..) |e, i| {
            if (c[1] < 0 and i > 1) break;
            _ = dev.processEvent(e, .{}, 0.0, true, &scratch);
        }
    }
    const syn: evdev.InputEvent = .{ .tv_sec = sec, .tv_usec = usec, .type = evdev.EV_SYN, .code = evdev.SYN_REPORT, .value = 0 };
    n += dev.processEvent(syn, .{}, 0.0, true, out[n..]);
    return n;
}

test "xcursor: the theme image of the nominal size nearest XCURSOR_SIZE x scale, hotspot and premultiplied pixels (T596)" {
    const xcursor = @import("native/xcursor.zig");
    const gpa = std.testing.allocator;
    // An XCursor file with 24 and 32 px images (each w=h=size, hotspot (3,1),
    // every pixel 0xAA000000 + size), as Adwaita's `default` holds them.
    const sizes = [_]u32{ 24, 32 };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const put = struct {
        fn u(l: *std.ArrayList(u8), a: std.mem.Allocator, v: u32) !void {
            var b: [4]u8 = undefined;
            std.mem.writeInt(u32, &b, v, .little);
            try l.appendSlice(a, &b);
        }
    }.u;
    try buf.appendSlice(gpa, "Xcur");
    try put(&buf, gpa, 16);
    try put(&buf, gpa, 0x10000);
    try put(&buf, gpa, sizes.len);
    var pos: u32 = 16 + 12 * sizes.len;
    for (sizes) |s| {
        try put(&buf, gpa, 0xfffd0002);
        try put(&buf, gpa, s);
        try put(&buf, gpa, pos);
        pos += 36 + s * s * 4;
    }
    for (sizes) |s| {
        for ([_]u32{ 36, 0xfffd0002, s, 1, s, s, 3, 1, 0 }) |v| try put(&buf, gpa, v);
        for (0..s * s) |_| try put(&buf, gpa, 0xAA000000 + s);
    }
    // XCURSOR_SIZE 20 at 1.6 asks for 32 px: the 32 image, drawn 1:1.
    try std.testing.expectEqual(@as(u32, 32), xcursor.targetPx(20, 1.6));
    var big = xcursor.parseBest(gpa, buf.items, xcursor.targetPx(20, 1.6)) orelse return error.NoImage;
    defer big.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 32), big.width);
    try std.testing.expectEqual(@as(u32, 32), big.height);
    try std.testing.expectEqual(@as(u32, 3), big.xhot);
    try std.testing.expectEqual(@as(u32, 1), big.yhot);
    try std.testing.expectEqual(@as(u32, 0xAA000000 + 32), big.pixels[0]);
    // At scale 1, 20 px is nearest the 24 image; a tie (28) takes the first.
    var small = xcursor.parseBest(gpa, buf.items, 20) orelse return error.NoImage;
    defer small.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 24), small.width);
    var tie = xcursor.parseBest(gpa, buf.items, 28) orelse return error.NoImage;
    defer tie.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 24), tie.width);
    // A file cut short, or not an XCursor file, loads nothing.
    try std.testing.expect(xcursor.parseBest(gpa, buf.items[0 .. buf.items.len - 4], 32) == null);
    try std.testing.expect(xcursor.parseBest(gpa, "P6 not a cursor", 32) == null);
}

test "touchpad: a finger landing or lifting mid-gesture moves neither the pointer nor the page (T596)" {
    // The centroid of the fingers jumps by half their spacing when one lands
    // or lifts; that jump is not finger motion. Before T596 lifting one of two
    // scrolling fingers threw the pointer ~10 mm x the flick gain across the
    // screen, and a second finger landing scrolled the page by the jump x 8.
    const evdev = @import("input/evdev.zig");
    var dev: evdev.EvdevDevice = .{
        .kind = .touchpad,
        .cal_x = .{ .min = 0, .max = 10260, .res_per_mm = 90.0 },
        .cal_y = .{ .min = 0, .max = 6750, .res_per_mm = 90.0 },
    };
    dev.tp.width_mm = dev.cal_x.spanMm();
    dev.tp.height_mm = dev.cal_y.spanMm();
    var evs: [16]evdev.EmittedEvent = undefined;
    const Sum = struct {
        motion: f32 = 0,
        scroll: f32 = 0,
        fn of(es: []const evdev.EmittedEvent) @This() {
            var s: @This() = .{};
            for (es) |e| switch (e) {
                .pointer_motion => |m| s.motion += @abs(m.dx) + @abs(m.dy),
                .scroll => |sc| s.scroll += @abs(sc.dx) + @abs(sc.dy),
                else => {},
            };
            return s;
        }
    };
    // One finger moving 1 mm a frame: the pointer follows it.
    _ = tpFrame(&dev, &.{.{ 0, 4000, 3000 }}, 1000, &evs);
    const moved = Sum.of(evs[0..tpFrame(&dev, &.{.{ 0, 4090, 3000 }}, 1016, &evs)]);
    try std.testing.expect(moved.motion > 0);
    // A second finger lands 20 mm to the right: no scroll from the centroid's 10 mm jump.
    const landed = Sum.of(evs[0..tpFrame(&dev, &.{.{ 1, 5890, 3000 }}, 1032, &evs)]);
    try std.testing.expectEqual(@as(f32, 0), landed.motion);
    try std.testing.expect(landed.scroll < 2 * 8); // at most 1 mm of scroll (8 per mm)
    // Both scroll down 2 mm (crossing the 1.5 mm scroll slop): the page scrolls smoothly.
    const scrolled = Sum.of(evs[0..tpFrame(&dev, &.{ .{ 0, 4090, 3180 }, .{ 1, 5890, 3180 } }, 1048, &evs)]);
    try std.testing.expect(scrolled.scroll > 6.0 and scrolled.scroll < 60.0);
    _ = tpFrame(&dev, &.{ .{ 0, 4090, 3270 }, .{ 1, 5890, 3270 } }, 1064, &evs);
    // One finger lifts: the pointer stays where it is (no centroid jump, post-scroll guard active).
    const lifted = Sum.of(evs[0..tpFrame(&dev, &.{.{ 1, -1, 0 }}, 1080, &evs)]);
    try std.testing.expectEqual(@as(f32, 0), lifted.motion);
    try std.testing.expectEqual(@as(f32, 0), lifted.scroll);
    // After the 120 ms post-scroll guard expires, the remaining finger moves the pointer normally again.
    const after = Sum.of(evs[0..tpFrame(&dev, &.{.{ 0, 4180, 3270 }}, 1220, &evs)]);
    try std.testing.expect(after.motion > 0 and after.motion < moved.motion * 3);
}

test "native: touchpad swipe and pinch reach the focused client as zwp_pointer_gestures_v1 begin/update/end" {
    const native_comp = @import("hal/native_compositor.zig");
    const evdev = @import("input/evdev.zig");
    const gpa = std.heap.page_allocator;
    const comp = try gpa.create(native_comp.NativeCompositor);
    defer gpa.destroy(comp);
    try comp.initHeadless(.{ .output_w = 1600, .output_h = 1000, .output_scale = 1 });
    defer comp.deinit();
    var t = WlT.wrap(&comp.wl);
    defer t.deinit();
    var msgs: [64]WlT.Msg = undefined;
    const a = try t.connect();
    t.toplevel(a, 10);
    t.bind(a, WlT.wl_server.GlobalId.seat, "wl_seat", 7, 15);
    t.req(a, 15, 0, &.{16}); // get_pointer(16)
    t.req(a, 15, 1, &.{17}); // get_keyboard(17)
    t.bind(a, WlT.wl_server.GlobalId.pointer_gestures, "zwp_pointer_gestures_v1", 3, 20);
    t.req(a, 20, 0, &.{ 21, 16 }); // get_swipe_gesture(21, pointer)
    t.req(a, 20, 1, &.{ 22, 16 }); // get_pinch_gesture(22, pointer)
    _ = comp.stepOnce(0);
    WlT.closeFds(msgs[0..t.drain(a, &msgs)]);

    var dev: evdev.EvdevDevice = .{
        .kind = .touchpad,
        .cal_x = .{ .min = 0, .max = 10260, .res_per_mm = 90.0 },
        .cal_y = .{ .min = 0, .max = 6750, .res_per_mm = 90.0 },
    };
    dev.tp.width_mm = dev.cal_x.spanMm();
    dev.tp.height_mm = dev.cal_y.spanMm();
    var evs: [64]evdev.EmittedEvent = undefined;
    var n: usize = 0;
    // Three fingers down, then two frames moving right 5 mm each, then lifted.
    n += tpFrame(&dev, &.{ .{ 0, 3000, 3000 }, .{ 1, 4500, 3000 }, .{ 2, 6000, 3000 } }, 1000, evs[n..]);
    n += tpFrame(&dev, &.{ .{ 0, 3450, 3000 }, .{ 1, 4950, 3000 }, .{ 2, 6450, 3000 } }, 1100, evs[n..]);
    n += tpFrame(&dev, &.{ .{ 0, 3900, 3000 }, .{ 1, 5400, 3000 }, .{ 2, 6900, 3000 } }, 1200, evs[n..]);
    n += tpFrame(&dev, &.{ .{ 0, -1, 0 }, .{ 1, -1, 0 }, .{ 2, -1, 0 } }, 1300, evs[n..]);
    // Two fingers spreading: span 22 mm -> 33 mm -> 44 mm (x1.5, x1.333), then lifted.
    n += tpFrame(&dev, &.{ .{ 0, 4000, 3000 }, .{ 1, 6000, 3000 } }, 2000, evs[n..]);
    n += tpFrame(&dev, &.{ .{ 0, 3500, 3000 }, .{ 1, 6500, 3000 } }, 2100, evs[n..]);
    n += tpFrame(&dev, &.{ .{ 0, 3000, 3000 }, .{ 1, 7000, 3000 } }, 2200, evs[n..]);
    n += tpFrame(&dev, &.{ .{ 0, -1, 0 }, .{ 1, -1, 0 } }, 2300, evs[n..]);
    comp.routeInputEvents(evs[0..n]);

    const m = t.drain(a, &msgs);
    defer WlT.closeFds(msgs[0..m]);
    const sb = WlT.find(msgs[0..m], 21, 0) orelse return error.NoSwipeBegin;
    try std.testing.expectEqual(@as(u32, 10), WlT.u32At(sb, 2)); // the focused surface
    try std.testing.expectEqual(@as(u32, 3), WlT.u32At(sb, 3)); // fingers
    try std.testing.expectEqual(@as(usize, 1), WlT.count(msgs[0..m], 21, 0));
    try std.testing.expectEqual(@as(usize, 2), WlT.count(msgs[0..m], 21, 1));
    const su = WlT.find(msgs[0..m], 21, 1).?;
    const dx: f32 = @as(f32, @floatFromInt(@as(i32, @bitCast(WlT.u32At(su, 1))))) / 256.0;
    try std.testing.expectApproxEqAbs(5.0 * native_comp.GestureTracker.mm_to_px, dx, 0.5); // 5 mm right
    const se = WlT.find(msgs[0..m], 21, 2) orelse return error.NoSwipeEnd;
    try std.testing.expectEqual(@as(u32, 0), WlT.u32At(se, 2)); // not cancelled

    const pb = WlT.find(msgs[0..m], 22, 0) orelse return error.NoPinchBegin;
    try std.testing.expectEqual(@as(u32, 2), WlT.u32At(pb, 3));
    var last_scale: f32 = 0;
    for (msgs[0..m]) |*msg| if (msg.obj == 22 and msg.op == 1) {
        last_scale = @as(f32, @floatFromInt(WlT.u32At(msg, 3))) / 256.0;
    };
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), last_scale, 0.02); // relative to the begin
    const pe = WlT.find(msgs[0..m], 22, 2) orelse return error.NoPinchEnd;
    try std.testing.expectEqual(@as(u32, 0), WlT.u32At(pe, 2));
    // Order on the wire: swipe begin < update < end < pinch begin.
    const idx = struct {
        fn of(ms: []const WlT.Msg, obj: u32, op: u16) usize {
            for (ms, 0..) |x, i| if (x.obj == obj and x.op == op) return i;
            return ms.len;
        }
    }.of;
    try std.testing.expect(idx(msgs[0..m], 21, 0) < idx(msgs[0..m], 21, 1));
    try std.testing.expect(idx(msgs[0..m], 21, 1) < idx(msgs[0..m], 21, 2));
    try std.testing.expect(idx(msgs[0..m], 21, 2) < idx(msgs[0..m], 22, 0));

    // Three fingers becoming four cancel the 3-finger swipe and begin a 4-finger one.
    comp.routeInputEvents(&.{
        .{ .swipe = .{ .dx_mm = 1, .dy_mm = 0, .fingers = 3 } },
        .{ .swipe = .{ .dx_mm = 1, .dy_mm = 0, .fingers = 4 } },
        .{ .gesture_end = .{} },
    });
    const m2 = t.drain(a, &msgs);
    defer WlT.closeFds(msgs[0..m2]);
    try std.testing.expectEqual(@as(usize, 2), WlT.count(msgs[0..m2], 21, 0));
    try std.testing.expectEqual(@as(usize, 2), WlT.count(msgs[0..m2], 21, 2));
    var cancelled: usize = 0;
    for (msgs[0..m2]) |*msg| if (msg.obj == 21 and msg.op == 2 and WlT.u32At(msg, 2) == 1) {
        cancelled += 1;
    };
    try std.testing.expectEqual(@as(usize, 1), cancelled);
    try std.testing.expect(comp.gestures.active == null);
}

/// The first DRM render node, or null (no GPU, or not allowed).
fn openRenderNode() ?i32 {
    const linux = std.os.linux;
    var path: [32]u8 = undefined;
    for (128..136) |minor| {
        const s = std.fmt.bufPrint(&path, "/dev/dri/renderD{d}\x00", .{minor}) catch return null;
        const p: [*:0]const u8 = @ptrCast(s.ptr);
        const rc = linux.open(p, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
        if (linux.errno(rc) == .SUCCESS) return @intCast(rc);
    }
    return null;
}

test "drm_dcp: timeline syncobj ioctls (import, signal, query, wait, transfer, destroy) on a real render node" {
    const drm = @import("native/drm_dcp.zig");
    const linux = std.os.linux;
    const fd = openRenderNode() orelse return error.SkipZigTest;
    defer _ = linux.close(fd);
    const dev: drm.DrmDevice = .{ .fd = fd };
    if (!dev.supportsSyncobjTimeline()) return error.SkipZigTest;

    // A client's timeline, shared by fd, imported as the compositor's own handle.
    const client = dev.syncobjCreate(0) orelse return error.NoSyncobj;
    const shared = dev.syncobjHandleToFd(client, 0) orelse return error.NoExport;
    defer _ = linux.close(shared);
    const ours = dev.syncobjFdToHandle(shared, 0) orelse return error.NoImport;
    try std.testing.expect(ours != client);
    try std.testing.expectEqual(@as(?u64, 0), dev.syncobjQuery(ours));

    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    const soon: i64 = ts.sec * std.time.ns_per_s + ts.nsec + 5 * std.time.ns_per_ms;
    // Point 5 is not signalled yet: a bounded wait times out.
    try std.testing.expect(!dev.syncobjTimelineWait(ours, 5, soon, drm.DRM_SYNCOBJ_WAIT_FLAGS_WAIT_FOR_SUBMIT));
    // The client signals 5 on its handle; our import sees it.
    try std.testing.expect(dev.syncobjTimelineSignal(client, 5));
    try std.testing.expectEqual(@as(?u64, 5), dev.syncobjQuery(ours));
    try std.testing.expect(dev.syncobjTimelineWait(ours, 5, soon, 0));
    try std.testing.expect(dev.syncobjTimelineWait(ours, 3, soon, 0)); // earlier points too
    // Transfer point 5 into a binary syncobj, then onto point 9.
    const bin = dev.syncobjCreate(0) orelse return error.NoSyncobj;
    try std.testing.expect(dev.syncobjTransfer(ours, 5, bin, 0));
    try std.testing.expect(dev.syncobjTransfer(bin, 0, ours, 9));
    try std.testing.expectEqual(@as(?u64, 9), dev.syncobjQuery(client));

    try std.testing.expect(dev.syncobjDestroy(bin));
    try std.testing.expect(dev.syncobjDestroy(ours));
    try std.testing.expect(!dev.syncobjDestroy(ours)); // gone
    try std.testing.expect(dev.syncobjDestroy(client));
    // A non-DRM fd fails every call cleanly.
    const bogus: drm.DrmDevice = .{ .fd = shared };
    try std.testing.expect(!bogus.supportsSyncobjTimeline());
    try std.testing.expect(!bogus.syncobjTimelineSignal(1, 1));
    try std.testing.expectEqual(@as(?u64, null), bogus.syncobjQuery(1));
}

test "wl_server: linux-drm-syncobj over the kernel's timeline syncobjs: advertised, commits held until acquire signals (eventfd), release signalled" {
    const native_comp = @import("hal/native_compositor.zig");
    const drm = @import("native/drm_dcp.zig");
    const linux = std.os.linux;
    const fd = openRenderNode() orelse return error.SkipZigTest;
    defer _ = linux.close(fd);
    const dev: drm.DrmDevice = .{ .fd = fd };
    if (!dev.supportsSyncobjTimeline()) return error.SkipZigTest;

    var t = try WlT.init();
    defer t.deinit();
    const ep_rc = linux.epoll_create1(linux.EPOLL.CLOEXEC);
    try std.testing.expect(@as(isize, @bitCast(ep_rc)) >= 0);
    const ep: i32 = @intCast(ep_rc);
    defer _ = linux.close(ep);
    const ctx: native_comp.DrmSyncobj = .{ .drm = &dev, .epoll_fd = ep };
    t.srv.syncobj_ops = native_comp.drmSyncobjOps(&ctx);
    var msgs: [128]WlT.Msg = undefined;
    // The global is announced with the kernel ops.
    var sv: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0, &sv));
    t.cis[t.n] = t.srv.addClientFd(sv[0]) orelse return error.NoSlot;
    t.fds[t.n] = sv[1];
    const a = t.n;
    t.n += 1;
    t.req(a, 1, 1, &.{2});
    t.step();
    var n = t.drain(a, &msgs);
    var advertised = false;
    for (msgs[0..n]) |*m| if (m.obj == 2 and m.op == 0 and std.mem.eql(u8, WlT.str(m, 4), "wp_linux_drm_syncobj_manager_v1")) {
        advertised = true;
    };
    try std.testing.expect(advertised);

    // The client's timelines: acquire points on `tl`, release points on `rl`
    // (separate, so a release point shows only what the compositor signalled).
    const tl = dev.syncobjCreate(0) orelse return error.NoSyncobj;
    defer _ = dev.syncobjDestroy(tl);
    const tl_fd = dev.syncobjHandleToFd(tl, 0) orelse return error.NoExport;
    defer _ = linux.close(tl_fd);
    const rl = dev.syncobjCreate(0) orelse return error.NoSyncobj;
    defer _ = dev.syncobjDestroy(rl);
    const rl_fd = dev.syncobjHandleToFd(rl, 0) orelse return error.NoExport;
    defer _ = linux.close(rl_fd);

    t.toplevel(a, 10);
    t.bind(a, WlT.wl_server.GlobalId.syncobj_manager, "wp_linux_drm_syncobj_manager_v1", 1, 20);
    var w: WlT.W = .{};
    w.putU32(21);
    t.sendFd(a, w.finish(20, 2), tl_fd); // import_timeline(21, fd)
    w = .{};
    w.putU32(23);
    t.sendFd(a, w.finish(20, 2), rl_fd); // import_timeline(23, fd)
    t.req(a, 20, 1, &.{ 22, 10 }); // get_surface(22, 10)
    try shmSolid(&t, a, 30, 40, 4, 4, 0xFF00FF00);
    try shmSolid(&t, a, 50, 60, 4, 4, 0xFF0000FF);
    // Ten commits (buffers 40, 60, 40, ...; acquire and release point k on
    // commit k) whose acquire points nothing has signalled, or even
    // submitted: the step neither blocks nor applies them.
    const t0 = monoNsT();
    for (1..11) |k| {
        const p: u32 = @intCast(k);
        t.req(a, 10, 1, &.{ if (k % 2 == 1) 40 else 60, 0, 0 });
        t.req(a, 22, 1, &.{ 21, 0, p });
        t.req(a, 22, 2, &.{ 23, 0, p });
        t.req(a, 10, 6, &.{});
    }
    t.step();
    try std.testing.expect(monoNsT() - t0 < 20 * std.time.ns_per_ms);
    n = t.drain(a, &msgs);
    WlT.closeFds(msgs[0..n]);
    try std.testing.expectEqual(@as(usize, 0), WlT.count(msgs[0..n], 1, 0)); // no protocol error
    try std.testing.expectEqual(@as(u32, 0), currentBuffer(&t, a, 10));
    try std.testing.expectEqual(@as(usize, 1), t.srv.heldCommits(false));
    try std.testing.expectEqual(@as(usize, 0), t.srv.heldCommits(true)); // watched by an eventfd
    // The nine superseded commits released their buffers: release points 1..9.
    try std.testing.expectEqual(@as(?u64, 9), dev.syncobjQuery(rl));
    var evs: [4]linux.epoll_event = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.epoll_wait(ep, &evs, evs.len, 0));

    // The client's GPU signals acquire 10: the eventfd wakes epoll, the step applies it.
    try std.testing.expect(dev.syncobjTimelineSignal(tl, 10));
    try std.testing.expectEqual(@as(usize, 1), linux.epoll_wait(ep, &evs, evs.len, 1000));
    t.step();
    try std.testing.expectEqual(@as(u32, 60), currentBuffer(&t, a, 10));
    try std.testing.expectEqual(@as(usize, 0), t.srv.heldCommits(false));
    try std.testing.expectEqual(@as(usize, 0), linux.epoll_wait(ep, &evs, evs.len, 0)); // unwatched
    try std.testing.expectEqual(@as(?u64, 9), dev.syncobjQuery(rl)); // 60 is shown: release 10 waits

    // Buffer 40 (acquire 11 already signalled) is applied in the same step and
    // replaces 60, which only now gets release point 10.
    try std.testing.expect(dev.syncobjTimelineSignal(tl, 11));
    t.req(a, 10, 1, &.{ 40, 0, 0 });
    t.req(a, 22, 1, &.{ 21, 0, 11 });
    t.req(a, 22, 2, &.{ 23, 0, 11 });
    t.req(a, 10, 6, &.{});
    t.step();
    try std.testing.expectEqual(@as(u32, 40), currentBuffer(&t, a, 10));
    try std.testing.expectEqual(@as(?u64, 10), dev.syncobjQuery(rl));
    // Destroying the syncobj surface releases buffer 40: point 11.
    t.req(a, 22, 0, &.{});
    t.step();
    try std.testing.expectEqual(@as(?u64, 11), dev.syncobjQuery(rl));
}

test "SAO blocks screencopy, Wayland virtual keyboard, and invokes sao.zig unit/pixel tests" {
    const sao = @import("native/sao.zig");
    _ = sao;

    const linux = std.os.linux;
    const G = WlT.wl_server.GlobalId;
    var t = try WlT.init();
    defer t.deinit();

    const target = try t.connect();
    const a = try t.connect();
    t.toplevel(target, 10);
    t.bind(target, G.seat, "wl_seat", 9, 30);
    t.req(target, 30, 1, &.{31}); // get_keyboard
    t.step();
    var drain_buf: [64]WlT.Msg = undefined;
    WlT.closeFds(drain_buf[0..t.drain(target, &drain_buf)]);
    t.srv.claimKeyboard(.window, t.srv.surfaceOf(t.cis[target], 10));
    t.step();
    WlT.closeFds(drain_buf[0..t.drain(target, &drain_buf)]);

    t.bind(a, G.screencopy_manager, "zwlr_screencopy_manager_v1", 3, 20);
    t.bind(a, G.virtual_keyboard_manager, "zwp_virtual_keyboard_manager_v1", 1, 21);
    t.req(a, 21, 0, &.{ 0, 22 }); // create_virtual_keyboard(seat=0, id=22)
    const km = "xkb_keymap { virtual }";
    const mfd: i32 = @intCast(linux.memfd_create("vk-sao", 0));
    defer _ = linux.close(mfd);
    _ = linux.write(mfd, km.ptr, km.len);
    var kw: WlT.W = .{};
    kw.putU32(1);
    kw.putU32(km.len);
    t.sendFd(a, kw.finish(22, 0), mfd);
    t.step();
    WlT.closeFds(drain_buf[0..t.drain(a, &drain_buf)]);

    // Activate SAO on the Wayland server.
    t.srv.setSao(true);

    // 1. Screencopy capture_output(frame=30, overlay_cursor=0, output=0) MUST fail (opcode 4) immediately!
    t.req(a, 20, 0, &.{ 30, 0, 0 });
    t.step();
    var msgs: [32]WlT.Msg = undefined;
    const n = t.drain(a, &msgs);
    defer WlT.closeFds(msgs[0..n]);
    try std.testing.expectEqual(@as(usize, 1), WlT.count(msgs[0..n], 30, 3)); // failed (event 3; 4 is v2's damage)
    try std.testing.expectEqual(@as(usize, 0), WlT.count(msgs[0..n], 30, 4));
    try std.testing.expectEqual(@as(usize, 0), WlT.count(msgs[0..n], 30, 0)); // no buffer offered

    // 2. Virtual keyboard key(time=1, key=28 [Enter], state=1) MUST be dropped while SAO is active!
    t.req(a, 22, 1, &.{ 1, 28, 1 });
    t.step();
    var tmsgs: [32]WlT.Msg = undefined;
    const tn1 = t.drain(target, &tmsgs);
    defer WlT.closeFds(tmsgs[0..tn1]);
    try std.testing.expectEqual(@as(usize, 0), WlT.count(tmsgs[0..tn1], 31, 3)); // zero wl_keyboard.key

    // 3. Returning to idle restores virtual keyboard delivery.
    t.srv.setSao(false);
    t.req(a, 22, 1, &.{ 2, 28, 1 });
    t.step();
    var tmsgs2: [32]WlT.Msg = undefined;
    const tn2 = t.drain(target, &tmsgs2);
    defer WlT.closeFds(tmsgs2[0..tn2]);
    try std.testing.expectEqual(@as(usize, 1), WlT.count(tmsgs2[0..tn2], 31, 3));
}

fn wlFixed(v: f64) u32 {
    return @bitCast(@as(i32, @intFromFloat(v * 256.0)));
}

test "wl_server: lock_pointer locks and unlocks, hint waits for commit, oneshot spends, persistent relocks" {
    var t = try WlT.init();
    defer t.deinit();
    const G = WlT.wl_server.GlobalId;
    var msgs: [64]WlT.Msg = undefined;
    const a = try t.connect();
    t.toplevel(a, 10);
    t.bind(a, G.pointer_constraints, "zwp_pointer_constraints_v1", 1, 20);
    t.req(a, 20, 1, &.{ 30, 10, 0, 0, 1 }); // lock_pointer(30, surface 10, pointer, no region, oneshot)
    t.step();
    const si = t.srv.surfaceIdxFor(t.cis[a], 10) orelse return error.NoSurface;
    const idx = t.srv.constraintFor(si) orelse return error.NoConstraint;
    try std.testing.expectEqual(WlT.wl_server.ConstraintKind.lock, t.srv.constraints[idx].kind);
    try std.testing.expect(!t.srv.constraints[idx].has_region);
    _ = t.drain(a, &msgs);
    t.srv.setConstraintActive(idx, true);
    var n = t.drain(a, &msgs);
    try std.testing.expect(WlT.find(msgs[0..n], 30, 0) != null); // locked
    try std.testing.expectEqual(@as(?u16, idx), t.srv.activeConstraint());
    // set_cursor_position_hint is double-buffered: it lands on wl_surface.commit.
    t.req(a, 30, 1, &.{ wlFixed(5.5), wlFixed(7.25) });
    t.step();
    try std.testing.expect(!t.srv.constraints[idx].hint_set);
    t.req(a, 10, 6, &.{}); // commit
    t.step();
    try std.testing.expect(t.srv.constraints[idx].hint_set);
    try std.testing.expectEqual(@as(f32, 5.5), t.srv.constraints[idx].hint_x);
    try std.testing.expectEqual(@as(f32, 7.25), t.srv.constraints[idx].hint_y);
    // A second constraint on the surface is a protocol error.
    t.req(a, 20, 1, &.{ 31, 10, 0, 0, 2 });
    t.step();
    n = t.drain(a, &msgs);
    const err = WlT.find(msgs[0..n], 1, 0) orelse return error.NoAlreadyConstrained;
    try std.testing.expectEqual(@as(u32, 1), WlT.u32At(err, 1));
}

test "wl_server: a oneshot lock is spent once unlocked; a persistent one locks again" {
    var t = try WlT.init();
    defer t.deinit();
    const G = WlT.wl_server.GlobalId;
    var msgs: [64]WlT.Msg = undefined;
    const a = try t.connect();
    t.toplevel(a, 10);
    t.bind(a, G.pointer_constraints, "zwp_pointer_constraints_v1", 1, 20);
    t.req(a, 20, 1, &.{ 30, 10, 0, 0, 1 }); // oneshot
    t.step();
    const si = t.srv.surfaceIdxFor(t.cis[a], 10) orelse return error.NoSurface;
    const idx = t.srv.constraintFor(si) orelse return error.NoConstraint;
    t.srv.setConstraintActive(idx, true);
    t.srv.setConstraintActive(idx, false);
    var n = t.drain(a, &msgs);
    try std.testing.expectEqual(@as(usize, 1), WlT.count(msgs[0..n], 30, 0));
    try std.testing.expectEqual(@as(usize, 1), WlT.count(msgs[0..n], 30, 1)); // unlocked
    try std.testing.expectEqual(@as(?u16, null), t.srv.constraintFor(si)); // spent
    t.srv.setConstraintActive(idx, true);
    n = t.drain(a, &msgs);
    try std.testing.expectEqual(@as(usize, 0), WlT.count(msgs[0..n], 30, 0));
    // destroy frees the surface for a persistent lock, which relocks.
    t.req(a, 30, 0, &.{});
    t.step();
    try std.testing.expectEqual(@as(?u16, null), t.srv.constraintOn(si));
    t.req(a, 20, 1, &.{ 31, 10, 0, 0, 2 }); // persistent
    t.step();
    const p = t.srv.constraintFor(si) orelse return error.NoConstraint;
    t.srv.setConstraintActive(p, true);
    t.srv.setConstraintActive(p, false);
    t.srv.setConstraintActive(p, true);
    n = t.drain(a, &msgs);
    try std.testing.expectEqual(@as(usize, 2), WlT.count(msgs[0..n], 31, 0)); // locked twice
    try std.testing.expectEqual(@as(usize, 1), WlT.count(msgs[0..n], 31, 1));
    // The surface going away takes its constraint with it.
    t.req(a, 12, 0, &.{}); // xdg_toplevel.destroy
    t.req(a, 11, 0, &.{}); // xdg_surface.destroy
    t.req(a, 10, 0, &.{}); // wl_surface.destroy
    t.step();
    try std.testing.expectEqual(@as(?u16, null), t.srv.activeConstraint());
}

test "wl_server: confine_pointer keeps its wl_region, set_region lands on commit, confined/unconfined" {
    var t = try WlT.init();
    defer t.deinit();
    const G = WlT.wl_server.GlobalId;
    var msgs: [64]WlT.Msg = undefined;
    const a = try t.connect();
    t.toplevel(a, 10);
    t.bind(a, G.pointer_constraints, "zwp_pointer_constraints_v1", 1, 20);
    t.req(a, 3, 1, &.{40}); // wl_compositor.create_region(40)
    t.req(a, 40, 1, &.{ 0, 0, 100, 100 }); // add
    t.req(a, 40, 2, &.{ 50, 0, 50, 100 }); // subtract: 0..50 x 0..100 is left
    t.req(a, 20, 2, &.{ 32, 10, 0, 40, 2 }); // confine_pointer(32, 10, pointer, region 40, persistent)
    t.req(a, 40, 0, &.{}); // the region may go: the constraint keeps a copy
    t.step();
    const si = t.srv.surfaceIdxFor(t.cis[a], 10) orelse return error.NoSurface;
    const idx = t.srv.constraintFor(si) orelse return error.NoConstraint;
    const pc = &t.srv.constraints[idx];
    try std.testing.expectEqual(WlT.wl_server.ConstraintKind.confine, pc.kind);
    try std.testing.expect(pc.has_region);
    try std.testing.expect(pc.contains(200, 200, 10, 10));
    try std.testing.expect(!pc.contains(200, 200, 60, 10));
    // Motion out of the region stops at its edge (wlr_region_confine).
    const eff = pc.effectiveRegion(200, 200);
    const end = WlT.wl_server.regionConfine(&eff, 10, 10, 80, 10) orelse return error.Outside;
    try std.testing.expectEqual(@as(f64, 49), end[0]);
    try std.testing.expectEqual(@as(f64, 10), end[1]);
    _ = t.drain(a, &msgs);
    t.srv.setConstraintActive(idx, true);
    t.srv.setConstraintActive(idx, false);
    var n = t.drain(a, &msgs);
    try std.testing.expect(WlT.find(msgs[0..n], 32, 0) != null); // confined
    try std.testing.expect(WlT.find(msgs[0..n], 32, 1) != null); // unconfined
    // set_region(41) waits for the surface's commit; set_region(null) is the whole surface.
    t.req(a, 3, 1, &.{41});
    t.req(a, 41, 1, &.{ 100, 100, 20, 20 });
    t.req(a, 32, 1, &.{41});
    t.step();
    try std.testing.expect(pc.contains(200, 200, 10, 10));
    t.req(a, 10, 6, &.{});
    t.step();
    try std.testing.expect(!pc.contains(200, 200, 10, 10));
    try std.testing.expect(pc.contains(200, 200, 110, 110));
    t.req(a, 32, 1, &.{0});
    t.req(a, 10, 6, &.{});
    t.step();
    try std.testing.expect(!pc.has_region);
    try std.testing.expect(pc.contains(200, 200, 10, 10));
    n = t.drain(a, &msgs);
    try std.testing.expect(WlT.find(msgs[0..n], 1, 0) == null);
}

test "wl_server: regionConfine slides along edges into a neighbouring box" {
    const W = WlT.wl_server;
    var r: W.Region = .{};
    const boxes = &r.boxes;
    // An L: a 100x20 bar and a 20x100 post under its left end.
    r.add(.{ .x = 0, .y = 0, .w = 100, .h = 20 });
    r.add(.{ .x = 0, .y = 20, .w = 20, .h = 80 });
    // Straight down the post: inside all the way.
    const down = W.regionConfine(boxes, 10, 10, 10, 90) orelse return error.Outside;
    try std.testing.expectEqual(@as(f64, 90), down[1]);
    // Diagonally from the bar's far end: stops on the bar's bottom edge.
    const diag = W.regionConfine(boxes, 90, 10, 95, 60) orelse return error.Outside;
    try std.testing.expectEqual(@as(f64, 19), diag[1]);
    try std.testing.expect(diag[0] >= 90 and diag[0] <= 95);
    // Outside the region: no confinement.
    try std.testing.expect(W.regionConfine(boxes, 60, 60, 61, 61) == null);
}

test "wl_server: relative_motion carries utime hi/lo, dx, dy and unaccelerated deltas" {
    var t = try WlT.init();
    defer t.deinit();
    const G = WlT.wl_server.GlobalId;
    var msgs: [64]WlT.Msg = undefined;
    const a = try t.connect();
    t.bind(a, G.seat, "wl_seat", 7, 3);
    t.req(a, 3, 0, &.{4}); // get_pointer(4)
    t.bind(a, G.relative_pointer_manager, "zwp_relative_pointer_manager_v1", 1, 5);
    t.req(a, 5, 1, &.{ 6, 4 }); // get_relative_pointer(6, pointer 4)
    t.step();
    _ = t.drain(a, &msgs);
    t.srv.sendRelativeMotion(t.cis[a], (@as(u64, 1) << 32) | 2, 1.5, -2.0, 3.0, -4.0);
    var n = t.drain(a, &msgs);
    const m = WlT.find(msgs[0..n], 6, 0) orelse return error.NoRelativeMotion;
    try std.testing.expectEqual(@as(u32, 1), WlT.u32At(m, 0));
    try std.testing.expectEqual(@as(u32, 2), WlT.u32At(m, 1));
    try std.testing.expectEqual(wlFixed(1.5), WlT.u32At(m, 2));
    try std.testing.expectEqual(wlFixed(-2.0), WlT.u32At(m, 3));
    try std.testing.expectEqual(wlFixed(3.0), WlT.u32At(m, 4));
    try std.testing.expectEqual(wlFixed(-4.0), WlT.u32At(m, 5));
    // Destroyed: no more motion.
    t.req(a, 6, 0, &.{});
    t.step();
    t.srv.sendRelativeMotion(t.cis[a], 1, 1, 1, 1, 1);
    n = t.drain(a, &msgs);
    try std.testing.expect(WlT.find(msgs[0..n], 6, 0) == null);
}

test "wl_server: a hidden window's frame callbacks wait until it shows, unless it has a configure to draw" {
    var t = try WlT.init();
    defer t.deinit();
    var msgs: [64]WlT.Msg = undefined;
    t.srv.presence_managed = true;
    const a = try t.connect();
    t.toplevel(a, 10);
    t.req(a, 10, 6, &.{}); // initial commit
    t.step();
    var n = t.drain(a, &msgs);
    const cfg = WlT.find(msgs[0..n], 11, 0) orelse return error.NoConfigure;
    t.req(a, 11, 4, &.{WlT.u32At(cfg, 0)}); // ack_configure
    t.req(a, 10, 3, &.{50}); // frame(50)
    t.req(a, 10, 6, &.{});
    t.step();
    n = t.drain(a, &msgs);
    try std.testing.expect(WlT.find(msgs[0..n], 50, 0) == null); // hidden: held
    const si = t.srv.surfaceIdxFor(t.cis[a], 10) orelse return error.NoSurface;
    t.srv.setShown(si, true);
    n = t.drain(a, &msgs);
    try std.testing.expect(WlT.find(msgs[0..n], 50, 0) != null); // shown: done
    // Shown: callbacks flow at once.
    t.req(a, 10, 3, &.{51});
    t.req(a, 10, 6, &.{});
    t.step();
    n = t.drain(a, &msgs);
    try std.testing.expect(WlT.find(msgs[0..n], 51, 0) != null);
    // Hidden with a new size to draw: it gets them until it has acked.
    t.srv.setShown(si, false);
    const tl_idx = for (t.srv.toplevels, 0..) |tl, i| {
        if (tl.used and tl.surface_idx == si) break i;
    } else return error.NoToplevel;
    _ = t.srv.configureToplevel(tl_idx, 300, 200);
    t.req(a, 10, 3, &.{52});
    t.req(a, 10, 6, &.{});
    t.step();
    n = t.drain(a, &msgs);
    try std.testing.expect(WlT.find(msgs[0..n], 52, 0) != null);
    // A callback held before a new size comes is released by that configure:
    // the client waits on it to draw, so a size given ahead (Cmd+I's stashed
    // popup) was drawn only once the window showed, a frame late.
    t.req(a, 11, 4, &.{t.srv.toplevels[tl_idx].last_configure_serial}); // ack
    t.req(a, 10, 3, &.{53});
    t.req(a, 10, 6, &.{});
    t.step();
    n = t.drain(a, &msgs);
    try std.testing.expect(WlT.find(msgs[0..n], 53, 0) == null); // drawn its size: held
    _ = t.srv.configureToplevel(tl_idx, 400, 250);
    t.step();
    n = t.drain(a, &msgs);
    try std.testing.expect(WlT.find(msgs[0..n], 53, 0) != null);
}

test "NativeCompositor: evdev O_NONBLOCK, startup scan, netlink add/remove hotplug, and elogind ResumeDevice fd swap" {
    const native_comp = @import("hal/native_compositor.zig");
    const evdev = @import("input/evdev.zig");
    const session = @import("native/session.zig");
    const dbus_wire = @import("bridge/dbus_wire_malm.zig");
    const linux = std.os.linux;
    const gpa = std.testing.allocator;

    const nb_flag: usize = @as(u32, @bitCast(linux.O{ .NONBLOCK = true }));

    // 1. O_NONBLOCK forced on blocking pipe passed into EvdevManager.addDeviceFd
    {
        var mgr = try evdev.EvdevManager.init();
        defer mgr.deinit();
        var bp: [2]i32 = undefined;
        try std.testing.expectEqual(@as(usize, 0), linux.pipe2(&bp, .{ .CLOEXEC = true })); // deliberately blocking
        defer _ = linux.close(bp[1]);
        const idx = mgr.addDeviceFd(bp[0], 1, "/dev/input/event0") orelse return error.AddFailed;
        const fl = linux.fcntl(mgr.slots[idx].dev.fd, linux.F.GETFL, 0);
        try std.testing.expect((fl & nb_flag) != 0);
        var buf: [4]evdev.InputEvent = undefined;
        try std.testing.expectEqual(@as(usize, 0), mgr.slots[idx].dev.readEvents(&buf));
    }

    // 2. Startup scanInputDevices + netlink .add / .remove hotplug through mock seatd
    {
        const comp = try gpa.create(native_comp.NativeCompositor);
        defer gpa.destroy(comp);
        try comp.initHeadless(.{ .output_w = 1280, .output_h = 800, .output_scale = 1, .layout = .us });
        defer comp.deinit();

        var seat_sv: [2]i32 = undefined;
        try std.testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &seat_sv));
        defer _ = linux.close(seat_sv[1]);
        comp.attachSeatFd(seat_sv[0]);

        var hp_sv: [2]i32 = undefined;
        try std.testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.DGRAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0, &hp_sv));
        defer _ = linux.close(hp_sv[1]);
        comp.attachHotplugFd(hp_sv[0]);

        // Create a temporary input dir with event0, event2, and non-event files.
        var dir_buf: [128]u8 = @splat(0);
        const dir_slice = try std.fmt.bufPrint(dir_buf[0 .. dir_buf.len - 1], "/tmp/segel-scan-nc-{d}", .{linux.getpid()});
        const dir_s: [*:0]const u8 = @ptrCast(dir_buf[0..dir_slice.len :0].ptr);
        _ = linux.mkdir(dir_s, 0o700);
        defer {
            for ([_][]const u8{ "event0", "event2", "mice" }) |name| {
                var pb: [160]u8 = @splat(0);
                if (std.fmt.bufPrint(pb[0 .. pb.len - 1], "{s}/{s}", .{ dir_slice, name })) |p| {
                    _ = linux.unlink(@ptrCast(pb[0..p.len :0].ptr));
                } else |_| {}
            }
            _ = linux.rmdir(dir_s);
        }
        for ([_][]const u8{ "event0", "event2", "mice" }) |name| {
            var pb: [160]u8 = @splat(0);
            const p = try std.fmt.bufPrint(pb[0 .. pb.len - 1], "{s}/{s}", .{ dir_slice, name });
            const fd = linux.open(@ptrCast(pb[0..p.len :0].ptr), .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true }, 0o600);
            if (@as(isize, @bitCast(fd)) >= 0) _ = linux.close(@intCast(fd));
        }

        const OpenedReply = extern struct { hdr: session.SeatMsgHdr, device_id: i32 };
        var p0: [2]i32 = undefined;
        var p2: [2]i32 = undefined;
        var p7: [2]i32 = undefined;
        try std.testing.expectEqual(@as(usize, 0), linux.pipe2(&p0, .{ .CLOEXEC = true }));
        defer _ = linux.close(p0[1]);
        try std.testing.expectEqual(@as(usize, 0), linux.pipe2(&p2, .{ .CLOEXEC = true }));
        defer _ = linux.close(p2[1]);
        try std.testing.expectEqual(@as(usize, 0), linux.pipe2(&p7, .{ .CLOEXEC = true }));
        defer _ = linux.close(p7[1]);

        // Run a minimal mock seatd responder thread on seat_sv[1] so synchronous
        // openDevice/closeDevice calls from scanInputDevices, hotplug, and deinit
        // follow the real request-response ordering.
        const MockSeatd = struct {
            srv_fd: i32,
            open_fds: [3]i32,
            open_ids: [3]i32,
            opened: usize = 0,
            closed: usize = 0,

            fn run(self: *@This()) void {
                while (true) {
                    var rh: session.SeatMsgHdr = undefined;
                    var got: usize = 0;
                    const hb = std.mem.asBytes(&rh);
                    while (got < hb.len) {
                        const rc = linux.read(self.srv_fd, hb[got..].ptr, hb.len - got);
                        if (linux.errno(rc) != .SUCCESS or rc == 0) return;
                        got += rc;
                    }
                    var body: [256]u8 = undefined;
                    var bgot: usize = 0;
                    while (bgot < rh.size and bgot < body.len) {
                        const rc = linux.read(self.srv_fd, body[bgot..].ptr, rh.size - bgot);
                        if (linux.errno(rc) != .SUCCESS or rc == 0) return;
                        bgot += rc;
                    }
                    const op = std.enums.fromInt(session.SeatOpcode, rh.opcode) orelse return;
                    switch (op) {
                        .client_open_device => {
                            if (self.opened < self.open_fds.len) {
                                const idx = self.opened;
                                self.opened += 1;
                                const rep: OpenedReply = .{
                                    .hdr = .{ .opcode = @intFromEnum(session.SeatOpcode.server_device_opened), .size = 4 },
                                    .device_id = self.open_ids[idx],
                                };
                                _ = session.sendWithOptionalFd(self.srv_fd, std.mem.asBytes(&rep), self.open_fds[idx]);
                            }
                        },
                        .client_close_device => {
                            self.closed += 1;
                            const rep: session.SeatMsgHdr = .{
                                .opcode = @intFromEnum(session.SeatOpcode.server_device_closed),
                                .size = 0,
                            };
                            _ = session.sendWithOptionalFd(self.srv_fd, std.mem.asBytes(&rep), null);
                        },
                        else => {},
                    }
                }
            }
        };

        var mock: MockSeatd = .{
            .srv_fd = seat_sv[1],
            .open_fds = .{ p0[0], p2[0], p7[0] },
            .open_ids = .{ 100, 102, 107 },
        };
        const th = try std.Thread.spawn(.{}, MockSeatd.run, .{&mock});
        defer {
            _ = linux.close(p0[0]);
            _ = linux.close(p2[0]);
            _ = linux.close(p7[0]);
        }

        try std.testing.expectEqual(@as(usize, 2), comp.scanInputDevices(dir_s));
        try std.testing.expectEqual(@as(usize, 2), comp.evdev_mgr.activeCount());

        // Netlink .add hotplug for /dev/input/event7
        const add_pkt = "add@/devices/virtual/input/input7/event7\x00ACTION=add\x00SUBSYSTEM=input\x00DEVNAME=input/event7\x00";
        _ = linux.write(hp_sv[1], add_pkt.ptr, add_pkt.len);
        _ = comp.stepOnce(0);
        try std.testing.expectEqual(@as(usize, 3), comp.evdev_mgr.activeCount());
        const idx7 = comp.evdev_mgr.findByPath("/dev/input/event7") orelse return error.MissingHotpluggedDevice;
        try std.testing.expect((linux.fcntl(comp.evdev_mgr.slots[idx7].dev.fd, linux.F.GETFL, 0) & nb_flag) != 0);

        // Key written to hotplugged event7 flows through stepOnce
        const kev: evdev.InputEvent = .{ .tv_sec = 1, .tv_usec = 0, .type = evdev.EV_KEY, .code = 30, .value = 1 };
        _ = linux.write(p7[1], std.mem.asBytes(&kev).ptr, @sizeOf(evdev.InputEvent));
        const st_k = comp.stepOnce(0);
        try std.testing.expectEqual(@as(usize, 1), st_k.input_events);

        // Netlink .remove hotplug removes event7 and calls seat.closeDevice(107)
        const rem_pkt = "remove@/devices/virtual/input/input7/event7\x00ACTION=remove\x00SUBSYSTEM=input\x00DEVNAME=input/event7\x00";
        _ = linux.write(hp_sv[1], rem_pkt.ptr, rem_pkt.len);
        _ = comp.stepOnce(0);
        try std.testing.expect(comp.evdev_mgr.findByPath("/dev/input/event7") == null);
        try std.testing.expectEqual(@as(usize, 2), comp.evdev_mgr.activeCount());

        // Tear down compositor cleanly while mock seatd answers remaining closeDevice calls, then join thread.
        comp.deinit();
        th.join();
        try std.testing.expectEqual(@as(usize, 3), mock.opened);
        try std.testing.expectEqual(@as(usize, 3), mock.closed);
    }

    // 3. elogind VT switch: EVIOCREVOKE (EPOLLHUP) + PauseDevice + ResumeDevice fd swap
    {
        const comp = try gpa.create(native_comp.NativeCompositor);
        defer gpa.destroy(comp);
        try comp.initHeadless(.{ .output_w = 1280, .output_h = 800, .output_scale = 1, .layout = .us });
        defer comp.deinit();

        var bus_sv: [2]i32 = undefined;
        try std.testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &bus_sv));
        defer _ = linux.close(bus_sv[1]);
        comp.attachElogindFd(bus_sv[0]);
        const session_path = "/org/freedesktop/login1/session/c2";
        const sp_len = session_path.len;
        @memcpy(comp.seat.elogind.session_path_buf[0..sp_len], session_path);
        comp.seat.elogind.session_path_len = sp_len;

        const dev_id = session.encodeLogindDevId(session.INPUT_MAJOR, 65);
        var old_p: [2]i32 = undefined;
        try std.testing.expectEqual(@as(usize, 0), linux.pipe2(&old_p, .{ .CLOEXEC = true }));
        const slot = comp.evdev_mgr.addDeviceFd(old_p[0], dev_id, "/dev/input/event1") orelse return error.AddFailed;
        comp.evdev_mgr.slots[slot].session_owned = true;

        // Key works on original fd
        const k1: evdev.InputEvent = .{ .tv_sec = 1, .tv_usec = 0, .type = evdev.EV_KEY, .code = 30, .value = 1 };
        _ = linux.write(old_p[1], std.mem.asBytes(&k1).ptr, @sizeOf(evdev.InputEvent));
        try std.testing.expectEqual(@as(usize, 1), comp.stepOnce(0).input_events);

        // Simulate EVIOCREVOKE (EPOLLHUP on old pipe) BEFORE PauseDevice arrives
        _ = linux.close(old_p[1]);
        _ = comp.stepOnce(0);
        // Slot must be suspended (fd closed, slot kept for ResumeDevice)
        try std.testing.expect(comp.evdev_mgr.slots[slot].used);
        try std.testing.expect(comp.evdev_mgr.slots[slot].paused);
        try std.testing.expectEqual(@as(i32, -1), comp.evdev_mgr.slots[slot].dev.fd);

        // Send elogind PauseDevice(13, 65, "pause") + PauseDevice(226, 2, "pause")
        const sendSig = struct {
            fn send(fd: i32, serial: u32, member: []const u8, sig: []const u8, body: []const u8, pass_fd: ?i32) !void {
                var buf: [512]u8 = undefined;
                const bytes = session.encodeDbusMessage(&buf, dbus_wire.dbus_msg_signal, 0, serial, .{
                    .path = "/org/freedesktop/login1/session/c2",
                    .iface = "org.freedesktop.login1.Session",
                    .member = member,
                    .sender = "org.freedesktop.login1",
                    .sig = sig,
                    .unix_fds = if (pass_fd != null) 1 else 0,
                }, body) orelse return error.EncodeFailed;
                try std.testing.expect(session.sendWithOptionalFd(fd, bytes, pass_fd));
            }
        }.send;

        var pb: [32]u8 = undefined;
        var pw: session.DbusWriter = .{ .buf = &pb };
        pw.putU32(session.INPUT_MAJOR);
        pw.putU32(65);
        pw.putString("pause");
        try sendSig(bus_sv[1], 101, "PauseDevice", "uus", pw.written(), null);
        pw = .{ .buf = &pb };
        pw.putU32(session.DRM_MAJOR);
        pw.putU32(2);
        pw.putString("pause");
        try sendSig(bus_sv[1], 102, "PauseDevice", "uus", pw.written(), null);

        const st_pause = comp.stepOnce(0);
        try std.testing.expect(st_pause.session_changed and !comp.session_active);
        try std.testing.expect(comp.evdev_mgr.slots[slot].paused);

        // VT switch back: ResumeDevice(13, 65, new_p[0]) + ResumeDevice(226, 2, drm_dup)
        var new_p: [2]i32 = undefined;
        try std.testing.expectEqual(@as(usize, 0), linux.pipe2(&new_p, .{ .CLOEXEC = true })); // deliberately blocking
        defer _ = linux.close(new_p[1]);
        var drm_p: [2]i32 = undefined;
        try std.testing.expectEqual(@as(usize, 0), linux.pipe2(&drm_p, .{ .CLOEXEC = true }));
        defer _ = linux.close(drm_p[0]);

        var rb: [16]u8 = undefined;
        var rw: session.DbusWriter = .{ .buf = &rb };
        rw.putU32(session.INPUT_MAJOR);
        rw.putU32(65);
        rw.putU32(0);
        try sendSig(bus_sv[1], 103, "ResumeDevice", "uuh", rw.written(), new_p[0]);
        _ = linux.close(new_p[0]);

        rw = .{ .buf = &rb };
        rw.putU32(session.DRM_MAJOR);
        rw.putU32(2);
        rw.putU32(0);
        try sendSig(bus_sv[1], 104, "ResumeDevice", "uuh", rw.written(), drm_p[1]);
        _ = linux.close(drm_p[1]);

        const st_res = comp.stepOnce(0);
        try std.testing.expect(st_res.session_changed and comp.session_active);
        try std.testing.expect(!comp.evdev_mgr.slots[slot].paused);
        try std.testing.expect(comp.evdev_mgr.slots[slot].dev.fd >= 0);
        try std.testing.expect((linux.fcntl(comp.evdev_mgr.slots[slot].dev.fd, linux.F.GETFL, 0) & nb_flag) != 0);
        // DRM dup fd was closed by Session.pollEvent -> EOF on drm_p[0]
        var eof: [1]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 0), linux.read(drm_p[0], &eof, 1));

        // Keys flow again on the swapped-in fd!
        const k2: evdev.InputEvent = .{ .tv_sec = 2, .tv_usec = 0, .type = evdev.EV_KEY, .code = 31, .value = 1 };
        _ = linux.write(new_p[1], std.mem.asBytes(&k2).ptr, @sizeOf(evdev.InputEvent));
        try std.testing.expectEqual(@as(usize, 1), comp.stepOnce(0).input_events);

        // PauseDevice("gone") removes the slot completely
        pw = .{ .buf = &pb };
        pw.putU32(session.INPUT_MAJOR);
        pw.putU32(65);
        pw.putString("gone");
        try sendSig(bus_sv[1], 105, "PauseDevice", "uus", pw.written(), null);
        _ = comp.stepOnce(0);
        try std.testing.expect(!comp.evdev_mgr.slots[slot].used);
    }
}

test "macOS touchpad Phase 1: clickfinger, thumb exclusion, cross-device DWT, cumulative tap, post-scroll guard, atomic wl_pointer v9 scroll + hold" {
    const native_comp = @import("hal/native_compositor.zig");
    const evdev = @import("input/evdev.zig");
    const tp_mod = @import("input/touchpad.zig");
    const linux = std.os.linux;

    var dev: evdev.EvdevDevice = .{
        .kind = .touchpad,
        .cal_x = .{ .min = 0, .max = 10260, .res_per_mm = 90.0 }, // 114 mm
        .cal_y = .{ .min = 0, .max = 6750, .res_per_mm = 90.0 },  // 75 mm
    };
    dev.tp.width_mm = dev.cal_x.spanMm();
    dev.tp.height_mm = dev.cal_y.spanMm();
    const cfg: tp_mod.Config = .{};
    var out: [32]evdev.EmittedEvent = undefined;

    // 1. Clickfinger: 2 fingers down + physical BTN_LEFT press -> BTN_RIGHT;
    //    lifting one finger before release still releases BTN_RIGHT (never stuck, no phantom tap).
    _ = tpFrame(&dev, &.{ .{ 0, 4500, 3000 }, .{ 1, 5850, 3000 } }, 1000, &out);
    const np = dev.processEvent(.{ .tv_sec = 1, .tv_usec = 20000, .type = evdev.EV_KEY, .code = tp_mod.BTN_LEFT, .value = 1 }, cfg, 0, true, &out);
    try std.testing.expectEqual(@as(usize, 1), np);
    try std.testing.expectEqual(tp_mod.BTN_RIGHT, out[0].pointer_button.button);
    try std.testing.expect(out[0].pointer_button.pressed);
    // Lift finger 1 while button still held, then release BTN_LEFT -> MUST release BTN_RIGHT
    _ = tpFrame(&dev, &.{ .{ 1, -1, 0 } }, 1050, &out);
    const nr = dev.processEvent(.{ .tv_sec = 1, .tv_usec = 60000, .type = evdev.EV_KEY, .code = tp_mod.BTN_LEFT, .value = 0 }, cfg, 0, true, &out);
    try std.testing.expectEqual(@as(usize, 1), nr);
    try std.testing.expectEqual(tp_mod.BTN_RIGHT, out[0].pointer_button.button);
    try std.testing.expect(!out[0].pointer_button.pressed);
    // Lift final finger -> tap was cancelled by physical click (no phantom tap)
    const nl = tpFrame(&dev, &.{ .{ 0, -1, 0 } }, 1080, &out);
    for (out[0..nl]) |e| try std.testing.expect(e != .pointer_button);

    // 2. Resting-thumb exclusion: thumb in bottom 18mm (y=68mm -> 6120) + index at y=30mm (2700)
    //    + physical BTN_LEFT press -> BTN_LEFT (1f), NOT BTN_RIGHT!
    _ = tpFrame(&dev, &.{ .{ 0, 4500, 2700 }, .{ 1, 5000, 6120 } }, 2000, &out);
    const nt = dev.processEvent(.{ .tv_sec = 2, .tv_usec = 20000, .type = evdev.EV_KEY, .code = tp_mod.BTN_LEFT, .value = 1 }, cfg, 0, true, &out);
    try std.testing.expectEqual(@as(usize, 1), nt);
    try std.testing.expectEqual(tp_mod.BTN_LEFT, out[0].pointer_button.button);
    _ = dev.processEvent(.{ .tv_sec = 2, .tv_usec = 50000, .type = evdev.EV_KEY, .code = tp_mod.BTN_LEFT, .value = 0 }, cfg, 0, true, &out);
    _ = tpFrame(&dev, &.{ .{ 0, -1, 0 }, .{ 1, -1, 0 } }, 2080, &out);

    // 3. Cumulative tap_moved: slow 0.6mm/frame drag across 6 frames (3.6mm > 2.5mm) must NOT tap on lift.
    var x_raw: i32 = 4500;
    _ = tpFrame(&dev, &.{ .{ 0, 4500, 3000 } }, 3000, &out);
    var fi: i64 = 1;
    while (fi <= 6) : (fi += 1) {
        x_raw += 54; // 0.6 mm/frame
        const e_x: evdev.InputEvent = .{ .tv_sec = 3, .tv_usec = fi * 10000, .type = evdev.EV_ABS, .code = evdev.ABS_MT_POSITION_X, .value = x_raw };
        const e_s: evdev.InputEvent = .{ .tv_sec = 3, .tv_usec = fi * 10000, .type = evdev.EV_SYN, .code = evdev.SYN_REPORT, .value = 0 };
        _ = dev.processEvent(e_x, cfg, 0, true, &out);
        _ = dev.processEvent(e_s, cfg, 0, true, &out);
    }
    const n_drag_lift = tpFrame(&dev, &.{ .{ 0, -1, 0 } }, 3090, &out);
    for (out[0..n_drag_lift]) |e| try std.testing.expect(e != .pointer_button);

    // 4. Post-scroll pointer suppression + scroll_stop + hold_begin/hold_end:
    //    2 fingers land -> hold_begin; move 3mm -> hold_end(cancelled) + scroll; lift 1 finger -> scroll_stop + NO stray pointer jump!
    var evs: [32]evdev.EmittedEvent = undefined;
    var ne: usize = 0;
    ne += tpFrame(&dev, &.{ .{ 0, 4000, 3000 }, .{ 1, 5500, 3000 } }, 4000, evs[ne..]);
    ne += tpFrame(&dev, &.{ .{ 0, 4000, 3270 }, .{ 1, 5500, 3270 } }, 4016, evs[ne..]); // +3 mm Y
    ne += tpFrame(&dev, &.{ .{ 0, 4090, 3360 }, .{ 1, -1, 0 } }, 4032, evs[ne..]);       // finger 1 lifts while finger 0 shifts 1mm
    ne += tpFrame(&dev, &.{ .{ 0, -1, 0 } }, 4048, evs[ne..]);
    var saw_hold_b = false;
    var saw_hold_e_cancel = false;
    var saw_scroll = false;
    var saw_stop = false;
    for (evs[0..ne]) |e| switch (e) {
        .hold_begin => |h| if (h.fingers == 2) {
            saw_hold_b = true;
        },
        .hold_end => |h| if (h.cancelled) {
            saw_hold_e_cancel = true;
        },
        .scroll => |s| if (s.source == .finger and s.dy < 0) {
            saw_scroll = true;
        },
        .scroll_stop => |st| if (st.vertical) {
            saw_stop = true;
        },
        .pointer_motion => return error.UnexpectedPostScrollCursorJump,
        else => {},
    };
    try std.testing.expect(saw_hold_b and saw_hold_e_cancel and saw_scroll and saw_stop);

    // 5. Cross-device DWT in EvdevManager: non-modifier key on keyboard pipe blocks touchpad touch,
    //    while modifier-only key (KEY_LEFTMETA=125) does NOT block touchpad.
    var mgr = try evdev.EvdevManager.init();
    defer mgr.deinit();
    var kp: [2]i32 = undefined;
    var tp_pipe: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.pipe2(&kp, .{ .NONBLOCK = true, .CLOEXEC = true }));
    defer _ = linux.close(kp[1]);
    try std.testing.expectEqual(@as(usize, 0), linux.pipe2(&tp_pipe, .{ .NONBLOCK = true, .CLOEXEC = true }));
    defer _ = linux.close(tp_pipe[1]);
    _ = mgr.addDevice(.{ .fd = kp[0], .kind = .keyboard }, -1, "/dev/input/kbd_dwt") orelse return error.TestUnexpectedResult;
    const tp_slot = mgr.addDevice(.{
        .fd = tp_pipe[0],
        .kind = .touchpad,
        .cal_x = .{ .min = 0, .max = 10260, .res_per_mm = 90.0 },
        .cal_y = .{ .min = 0, .max = 6750, .res_per_mm = 90.0 },
    }, -1, "/dev/input/tp_dwt") orelse return error.TestUnexpectedResult;
    mgr.slots[tp_slot].dev.tp.width_mm = 114.0;
    mgr.slots[tp_slot].dev.tp.height_mm = 75.0;

    // Modifier key at t=5000ms must NOT update last_typing_key_ms
    const mod_ev: evdev.InputEvent = .{ .tv_sec = 5, .tv_usec = 0, .type = evdev.EV_KEY, .code = 125, .value = 1 };
    _ = linux.write(kp[1], std.mem.asBytes(&mod_ev).ptr, @sizeOf(evdev.InputEvent));
    _ = mgr.pollEvents(5, cfg, 0, true, &out);
    try std.testing.expectEqual(@as(i64, 0), mgr.slots[tp_slot].dev.tp.last_key_ms);

    // Typing key ('a' = 30) at t=6000ms MUST propagate to touchpad slot
    const key_ev: evdev.InputEvent = .{ .tv_sec = 6, .tv_usec = 0, .type = evdev.EV_KEY, .code = 30, .value = 1 };
    _ = linux.write(kp[1], std.mem.asBytes(&key_ev).ptr, @sizeOf(evdev.InputEvent));
    _ = mgr.pollEvents(5, cfg, 0, true, &out);
    try std.testing.expectEqual(@as(i64, 6000), mgr.slots[tp_slot].dev.tp.last_key_ms);

    // Touchpad contact landing 50ms later in center of pad is rejected by full-pad DWT
    const dwt_tp = [_]evdev.InputEvent{
        .{ .tv_sec = 6, .tv_usec = 50000, .type = evdev.EV_ABS, .code = evdev.ABS_MT_SLOT, .value = 0 },
        .{ .tv_sec = 6, .tv_usec = 50000, .type = evdev.EV_ABS, .code = evdev.ABS_MT_TRACKING_ID, .value = 50 },
        .{ .tv_sec = 6, .tv_usec = 50000, .type = evdev.EV_ABS, .code = evdev.ABS_MT_POSITION_X, .value = 4500 },
        .{ .tv_sec = 6, .tv_usec = 50000, .type = evdev.EV_ABS, .code = evdev.ABS_MT_POSITION_Y, .value = 3000 },
        .{ .tv_sec = 6, .tv_usec = 50000, .type = evdev.EV_SYN, .code = evdev.SYN_REPORT, .value = 0 },
        .{ .tv_sec = 6, .tv_usec = 66000, .type = evdev.EV_ABS, .code = evdev.ABS_MT_POSITION_X, .value = 5400 },
        .{ .tv_sec = 6, .tv_usec = 66000, .type = evdev.EV_SYN, .code = evdev.SYN_REPORT, .value = 0 },
    };
    _ = linux.write(tp_pipe[1], std.mem.sliceAsBytes(&dwt_tp).ptr, std.mem.sliceAsBytes(&dwt_tp).len);
    const n_dwt = mgr.pollEvents(5, cfg, 0, true, &out);
    try std.testing.expectEqual(@as(usize, 0), n_dwt);

    // 6. Atomic wl_pointer v9 scroll bundle + axis_stop + hold gesture on the wire
    const gpa = std.heap.page_allocator;
    const comp = try gpa.create(native_comp.NativeCompositor);
    defer gpa.destroy(comp);
    try comp.initHeadless(.{ .output_w = 1600, .output_h = 1000, .output_scale = 1 });
    defer comp.deinit();
    var t = WlT.wrap(&comp.wl);
    defer t.deinit();
    var msgs: [64]WlT.Msg = undefined;
    const a = try t.connect();
    t.toplevel(a, 10);
    t.bind(a, WlT.wl_server.GlobalId.seat, "wl_seat", 9, 15);
    t.req(a, 15, 0, &.{16}); // get_pointer(16) v9
    t.req(a, 15, 1, &.{17}); // get_keyboard(17)
    t.bind(a, WlT.wl_server.GlobalId.pointer_gestures, "zwp_pointer_gestures_v1", 3, 20);
    t.req(a, 20, 3, &.{ 23, 16 }); // get_hold_gesture(23, pointer)
    _ = comp.stepOnce(0);
    WlT.closeFds(msgs[0..t.drain(a, &msgs)]);

    comp.routeInputEvents(&.{
        .{ .hold_begin = .{ .fingers = 2 } },
        .{ .hold_end = .{ .cancelled = true } },
        .{ .scroll = .{ .dx = -4.0, .dy = -8.0, .source = .finger, .natural = true } },
        .{ .scroll_stop = .{ .vertical = true, .horizontal = true, .source = .finger } },
    });
    const m = t.drain(a, &msgs);
    defer WlT.closeFds(msgs[0..m]);
    // Hold begin (op 0) & end (op 1, cancelled=1) on obj 23
    try std.testing.expectEqual(@as(usize, 1), WlT.count(msgs[0..m], 23, 0));
    const he = WlT.find(msgs[0..m], 23, 1) orelse return error.NoHoldEnd;
    try std.testing.expectEqual(@as(u32, 1), WlT.u32At(he, 2)); // cancelled
    // ensureFocus (enter) + atomic diagonal scroll + atomic stop = 3 wl_pointer.frame (op 5) total
    try std.testing.expectEqual(@as(usize, 3), WlT.count(msgs[0..m], 16, 5));
    // Two axis_source (op 6) with value 1 (finger), two axis_relative_direction (op 10) with inverted=1,
    // two axis (op 4), and two axis_stop (op 7)
    try std.testing.expectEqual(@as(usize, 2), WlT.count(msgs[0..m], 16, 6));
    try std.testing.expectEqual(@as(usize, 2), WlT.count(msgs[0..m], 16, 10));
    try std.testing.expectEqual(@as(usize, 2), WlT.count(msgs[0..m], 16, 4));
    try std.testing.expectEqual(@as(usize, 2), WlT.count(msgs[0..m], 16, 7));
    const asrc = WlT.find(msgs[0..m], 16, 6).?;
    try std.testing.expectEqual(@as(u32, 1), WlT.u32At(asrc, 0)); // finger
    const rdir = WlT.find(msgs[0..m], 16, 10).?;
    try std.testing.expectEqual(@as(u32, 1), WlT.u32At(rdir, 1)); // inverted (natural)
}

test "macOS cursor Phase 2: Retina SDF atlas polarity/shadow, all 34 shapes, SoftRaster draw, and wl_pointer.set_cursor surface" {
    const dl = @import("native/draw_list.zig");
    const ca = dl.cursor_atlas;

    // 1. Atlas builds and all 34 wp_cursor_shape_v1 shapes map cleanly inside atlas bounds.
    const px = ca.sharedPixels();
    try std.testing.expectEqual(@as(usize, ca.ATLAS_W * ca.ATLAS_H), px.len);
    for (1..35) |s| {
        const sp = ca.specForShape(@intCast(s));
        try std.testing.expect(sp.glyph < ca.COLS * ca.ROWS);
        const uv = ca.glyphUv(sp.glyph);
        try std.testing.expect(uv[0] >= 0 and uv[2] <= 1 and uv[2] > uv[0]);
        try std.testing.expect(uv[1] >= 0 and uv[3] <= 1 and uv[3] > uv[1]);
    }

    // 2. macOS polarity check on default arrow (glyph 0, cell 0,0 -> 64x64 for 24x24 pt):
    //    - Interior body around (6.5, 11.0) pt must be opaque black (R=G=B=0, A=255)
    //    - Left white outline around (3.3, 10.0) pt must be bright white (R,G,B > 200)
    //    - Drop shadow slightly below tail around (12.0, 21.8) pt must have translucent shadow (0 < A < 150)
    const samplePt = struct {
        fn at(buf: []const u32, glyph: u8, lx: f32, ly: f32) u32 {
            const cx0: u32 = (@as(u32, glyph) % ca.COLS) * ca.CELL_PX;
            const cy0: u32 = (@as(u32, glyph) / ca.COLS) * ca.CELL_PX;
            const px_x: u32 = @intFromFloat(@floor(lx / ca.LOGICAL_CANVAS * @as(f32, @floatFromInt(ca.CELL_PX))));
            const px_y: u32 = @intFromFloat(@floor(ly / ca.LOGICAL_CANVAS * @as(f32, @floatFromInt(ca.CELL_PX))));
            return buf[(cy0 + px_y) * ca.ATLAS_W + (cx0 + px_x)];
        }
    }.at;

    const body = samplePt(px, 0, 6.5, 11.0);
    try std.testing.expectEqual(@as(u32, 0xFF000000), body); // solid black core

    const outline = samplePt(px, 0, 3.3, 10.0);
    const out_a = (outline >> 24) & 0xFF;
    const out_r = (outline >> 16) & 0xFF;
    try std.testing.expect(out_a >= 200 and out_r >= 200); // crisp white outline

    const shadow = samplePt(px, 0, 12.0, 21.6);
    const sh_a = (shadow >> 24) & 0xFF;
    const sh_r = (shadow >> 16) & 0xFF;
    try std.testing.expect(sh_a > 5 and sh_a < 160 and sh_r == 0); // soft dark shadow

    // 3. Gloved pointing hand (glyph 3) has bright white palm core at (12.0, 14.5)
    const hand_core = samplePt(px, 3, 12.0, 14.5);
    try std.testing.expect(((hand_core >> 24) & 0xFF) == 255 and ((hand_core >> 16) & 0xFF) >= 240);

    // 4. Copy cursor (glyph 11) badge at (17.5, 17.5) contains green badge tint around offset
    const copy_green = samplePt(px, 11, 19.0, 16.0);
    try std.testing.expect(((copy_green >> 8) & 0xFF) > ((copy_green >> 16) & 0xFF));

    // 5. SoftRaster renders default (1) and text I-beam (9) via TexSource.cursor_atlas with distinct pixels
    var cmds: [16]dl.Cmd = undefined;
    var fb1: [64 * 64]u32 = undefined;
    var fb2: [64 * 64]u32 = undefined;
    const lookup = struct {
        fn get(_: ?*anyopaque, src: dl.TexSource) ?dl.SoftImage {
            return switch (src) {
                .cursor_atlas => .{ .pixels = ca.sharedPixels(), .width = ca.ATLAS_W, .height = ca.ATLAS_H, .stride_px = ca.ATLAS_W, .has_alpha = true },
                else => null,
            };
        }
    }.get;
    const soft_tex: dl.SoftTextures = .{ .lookup = lookup };
    var list = dl.DrawList.init(&cmds, 64, 64, .{ .r = 0.5, .g = 0.5, .b = 0.5, .a = 1.0 });
    list.addCursorShape(1, 20.0, 20.0, 20.0, 1.6);
    const st1 = dl.rasterize(&list, &.{ .pixels = &fb1, .width = 64, .height = 64, .stride_px = 64 }, soft_tex, null);
    try std.testing.expectEqual(@as(usize, 1), st1.cmds);
    try std.testing.expectEqual(@as(usize, 0), st1.skipped);

    list.reset(64, 64, .{ .r = 0.5, .g = 0.5, .b = 0.5, .a = 1.0 });
    list.addCursorShape(9, 20.0, 20.0, 20.0, 1.6);
    const st2 = dl.rasterize(&list, &.{ .pixels = &fb2, .width = 64, .height = 64, .stride_px = 64 }, soft_tex, null);
    try std.testing.expectEqual(@as(usize, 1), st2.cmds);
    try std.testing.expect(!std.mem.eql(u32, &fb1, &fb2));

    // 6. wl_server activeCursor tracks wp_cursor_shape_v1, wl_pointer.set_cursor surface+hotspot, and hidden
    var t = try WlT.init();
    defer t.deinit();
    const a = try t.connect();
    t.toplevel(a, 10);
    t.bind(a, WlT.wl_server.GlobalId.seat, "wl_seat", 9, 15);
    t.req(a, 15, 0, &.{16}); // get_pointer
    t.bind(a, WlT.wl_server.GlobalId.cursor_shape_manager, "wp_cursor_shape_manager_v1", 1, 20);
    t.req(a, 20, 1, &.{ 21, 16 }); // get_pointer
    t.req(a, 21, 1, &.{ 1, 9 }); // set_shape(serial=1, text=9)
    t.step();
    const ci = t.cis[a];
    try std.testing.expectEqual(@as(u32, 9), t.srv.activeCursor(ci).shape);

    // Client attaches a custom cursor surface (obj 30) with hotspot (5, 7)
    t.req(a, 3, 0, &.{30}); // wl_compositor.create_surface(30)
    t.req(a, 16, 0, &.{ 2, 30, 5, 7 }); // wl_pointer.set_cursor(serial=2, surf=30, hx=5, hy=7)
    t.step();
    // Simulate a committed 32x32 buffer at buffer_scale=2 -> 16x16 logical px on cursor surface slot
    const sidx = t.srv.cursor_surface_idx.?;
    t.srv.surfaces[sidx].buf_w = 32;
    t.srv.surfaces[sidx].buf_h = 32;
    t.srv.surfaces[sidx].current.buffer_scale = 2;
    const ac_surf = t.srv.activeCursor(ci).surface;
    try std.testing.expectEqual(sidx, ac_surf.surface_idx);
    try std.testing.expectEqual(@as(i32, 5), ac_surf.hotspot_x);
    try std.testing.expectEqual(@as(i32, 7), ac_surf.hotspot_y);
    try std.testing.expectApproxEqAbs(@as(f32, 16.0), ac_surf.logical_w, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 16.0), ac_surf.logical_h, 0.01);

    // Setting null surface hides cursor
    t.req(a, 16, 0, &.{ 3, 0, 0, 0 });
    t.step();
    try std.testing.expect(t.srv.activeCursor(ci) == .hidden);
}

test "macOS physics Phase 3: C-inf S-curve pointer accel, velocity smoother, scroll accel, dominant-axis rail + breakout, pinch rotation" {
    const gesture = @import("input/gesture_malm.zig");
    const evdev = @import("input/evdev.zig");

    // 1. Pointer accel curve: strictly monotonic, precise at low speed, fast ballistic flick at high speed
    const g_low = gesture.accel_gain(5.0, 0.55);
    const g_mid = gesture.accel_gain(80.0, 0.55);
    const g_high = gesture.accel_gain(350.0, 0.55);
    try std.testing.expect(g_low > 2.0 and g_low < 4.5);
    try std.testing.expect(g_mid > g_low * 2.0);
    try std.testing.expect(g_high > g_mid * 2.0 and g_high < 40.0);

    // 2. Scroll accel curve: fine precision at low speed (~4 px/mm), strong flick boost at high speed
    const s_low = gesture.scroll_gain(10.0);
    const s_high = gesture.scroll_gain(260.0);
    try std.testing.expect(s_low > 3.5 and s_low < 5.0);
    try std.testing.expect(s_high > 16.0 and s_high < 25.0);

    // 3. Dominant-axis vertical scroll rail suppresses slight horizontal wobble, then unlocks past 7mm drift
    var dev: evdev.EvdevDevice = .{
        .kind = .touchpad,
        .cal_x = .{ .min = 0, .max = 10260, .res_per_mm = 90.0 },
        .cal_y = .{ .min = 0, .max = 6750, .res_per_mm = 90.0 },
    };
    dev.tp.width_mm = 114.0;
    dev.tp.height_mm = 75.0;
    var out: [16]evdev.EmittedEvent = undefined;

    _ = tpFrame(&dev, &.{ .{ 0, 4000, 2000 }, .{ 1, 5500, 2000 } }, 1000, &out);
    // Nearly vertical move: +0.5mm X (45), +4.0mm Y (360) -> locks vertical rail (dx == 0, dy < 0 natural)
    const n1 = tpFrame(&dev, &.{ .{ 0, 4045, 2360 }, .{ 1, 5545, 2360 } }, 1016, &out);
    var saw_locked_v = false;
    for (out[0..n1]) |e| switch (e) {
        .scroll => |s| {
            try std.testing.expectEqual(@as(f32, 0.0), s.dx);
            try std.testing.expect(s.dy < 0.0);
            saw_locked_v = true;
        },
        else => {},
    };
    try std.testing.expect(saw_locked_v);

    // Deliberate 8mm horizontal drift (+720 units X) breaks out of vertical rail -> dx != 0
    const n2 = tpFrame(&dev, &.{ .{ 0, 4765, 2450 }, .{ 1, 6265, 2450 } }, 1032, &out);
    var saw_unlocked_h = false;
    for (out[0..n2]) |e| switch (e) {
        .scroll => |s| if (s.dx != 0.0) {
            saw_unlocked_h = true;
        },
        else => {},
    };
    try std.testing.expect(saw_unlocked_h);
    _ = tpFrame(&dev, &.{ .{ 0, -1, 0 }, .{ 1, -1, 0 } }, 1048, &out);

    // 4. Pinch rotation angle computed across 2-finger spread+rotate
    _ = tpFrame(&dev, &.{ .{ 0, 4000, 3000 }, .{ 1, 6000, 3000 } }, 2000, &out); // 22.2mm horizontal
    _ = tpFrame(&dev, &.{ .{ 0, 3500, 3000 }, .{ 1, 6500, 3000 } }, 2020, &out); // 33.3mm -> enters pinch_2f
    const n_rot = tpFrame(&dev, &.{ .{ 0, 3500, 2600 }, .{ 1, 6500, 3400 } }, 2040, &out); // rotated clockwise
    var saw_rot = false;
    for (out[0..n_rot]) |e| switch (e) {
        .pinch => |p| if (@abs(p.rotation_deg) > 5.0) {
            saw_rot = true;
        },
        else => {},
    };
    try std.testing.expect(saw_rot);
}

test "macOS Phase 4: 3-finger drag + 300ms clutch continuation & release, external mouse accel, and CursorConfig defaults" {
    const evdev = @import("input/evdev.zig");
    const tp_mod = @import("input/touchpad.zig");

    // 1. CursorConfig defaults match locked-in macOS settings (size=20, hide-on-type=true, hide-idle-ms=0)
    const cc: tp_mod.CursorConfig = .{};
    try std.testing.expectEqual(@as(f32, 20.0), cc.size);
    try std.testing.expect(cc.hide_on_type);
    try std.testing.expectEqual(@as(i32, 0), cc.hide_idle_ms);

    // 2. 3-finger drag: 3 fingers move > 2mm -> BTN_LEFT press + pointer_motion;
    //    lift all 3 -> enters 300ms clutch (BTN_LEFT stays down!);
    //    re-land 3 fingers within 150ms & drag -> continues moving without re-pressing BTN_LEFT;
    //    lift all 3 & wait 300ms -> tickDeadlines emits BTN_LEFT release!
    var dev: evdev.EvdevDevice = .{
        .kind = .touchpad,
        .cal_x = .{ .min = 0, .max = 10260, .res_per_mm = 90.0 },
        .cal_y = .{ .min = 0, .max = 6750, .res_per_mm = 90.0 },
    };
    dev.tp.width_mm = 114.0;
    dev.tp.height_mm = 75.0;
    const cfg3: tp_mod.Config = .{ .three_finger_drag = true, .tap_drag = false };
    var out: [16]evdev.EmittedEvent = undefined;

    const send3 = struct {
        fn frame(d: *evdev.EvdevDevice, c: tp_mod.Config, pts: []const [3]i32, ms: i64, buf: []evdev.EmittedEvent) usize {
            const sec = @divTrunc(ms, 1000);
            const usec = @mod(ms, 1000) * 1000;
            var scratch: [8]evdev.EmittedEvent = undefined;
            for (pts) |pt| {
                const evs = [_]evdev.InputEvent{
                    .{ .tv_sec = sec, .tv_usec = usec, .type = evdev.EV_ABS, .code = evdev.ABS_MT_SLOT, .value = pt[0] },
                    .{ .tv_sec = sec, .tv_usec = usec, .type = evdev.EV_ABS, .code = evdev.ABS_MT_TRACKING_ID, .value = if (pt[1] < 0) -1 else 200 + pt[0] },
                    .{ .tv_sec = sec, .tv_usec = usec, .type = evdev.EV_ABS, .code = evdev.ABS_MT_POSITION_X, .value = @max(pt[1], 0) },
                    .{ .tv_sec = sec, .tv_usec = usec, .type = evdev.EV_ABS, .code = evdev.ABS_MT_POSITION_Y, .value = pt[2] },
                };
                for (evs, 0..) |e, i| {
                    if (pt[1] < 0 and i > 1) break;
                    _ = d.processEvent(e, c, 0.55, true, &scratch);
                }
            }
            return d.processEvent(.{ .tv_sec = sec, .tv_usec = usec, .type = evdev.EV_SYN, .code = evdev.SYN_REPORT, .value = 0 }, c, 0.55, true, buf);
        }
    }.frame;

    // Land 3 fingers at t=1000ms, then slide +4mm X at t=1016ms -> press BTN_LEFT + pointer_motion
    _ = send3(&dev, cfg3, &.{ .{ 0, 3000, 3000 }, .{ 1, 4500, 3000 }, .{ 2, 6000, 3000 } }, 1000, &out);
    const n_start = send3(&dev, cfg3, &.{ .{ 0, 3360, 3000 }, .{ 1, 4860, 3000 }, .{ 2, 6360, 3000 } }, 1016, &out);
    var saw_press = false;
    var saw_move = false;
    for (out[0..n_start]) |e| switch (e) {
        .pointer_button => |b| if (b.button == tp_mod.BTN_LEFT and b.pressed) {
            saw_press = true;
        },
        .pointer_motion => |m| if (m.dx > 0) {
            saw_move = true;
        },
        else => {},
    };
    try std.testing.expect(saw_press and saw_move);
    try std.testing.expect(dev.drag3_down);

    // Lift all 3 fingers at t=1040ms -> enters 300ms clutch (NO release yet, deadline=1340ms)
    const n_lift = send3(&dev, cfg3, &.{ .{ 0, -1, 0 }, .{ 1, -1, 0 }, .{ 2, -1, 0 } }, 1040, &out);
    for (out[0..n_lift]) |e| try std.testing.expect(e != .pointer_button);
    try std.testing.expect(dev.drag3_down);
    try std.testing.expectEqual(@as(?i32, 200), dev.nextDeadlineMs(1140));

    // Re-land 3 fingers at t=1150ms and slide +4mm -> continues dragging without a second BTN_LEFT press
    _ = send3(&dev, cfg3, &.{ .{ 0, 3000, 3000 }, .{ 1, 4500, 3000 }, .{ 2, 6000, 3000 } }, 1150, &out);
    const n_cont = send3(&dev, cfg3, &.{ .{ 0, 3360, 3000 }, .{ 1, 4860, 3000 }, .{ 2, 6360, 3000 } }, 1166, &out);
    var saw_cont_move = false;
    for (out[0..n_cont]) |e| switch (e) {
        .pointer_button => return error.UnexpectedDuplicateDragPress,
        .pointer_motion => |m| if (m.dx > 0) {
            saw_cont_move = true;
        },
        else => {},
    };
    try std.testing.expect(saw_cont_move);

    // Lift at t=1200ms and expire clutch at t=1500ms -> tickDeadlines emits BTN_LEFT release!
    _ = send3(&dev, cfg3, &.{ .{ 0, -1, 0 }, .{ 1, -1, 0 }, .{ 2, -1, 0 } }, 1200, &out);
    try std.testing.expectEqual(@as(usize, 0), dev.tickDeadlines(1450, &out));
    const n_rel = dev.tickDeadlines(1500, &out);
    try std.testing.expectEqual(@as(usize, 1), n_rel);
    try std.testing.expectEqual(tp_mod.BTN_LEFT, out[0].pointer_button.button);
    try std.testing.expect(!out[0].pointer_button.pressed);
    try std.testing.expect(!dev.drag3_down);

    // 3. External mouse accel: user_speed=0.55 accelerates fast mouse flick more than slow mouse step
    var mouse: evdev.EvdevDevice = .{ .kind = .mouse };
    _ = mouse.processEvent(.{ .tv_sec = 5, .tv_usec = 0, .type = evdev.EV_REL, .code = evdev.REL_X, .value = 2 }, cfg3, 0.55, true, &out);
    const slow_ratio = out[0].pointer_motion.dx / 2.0;
    _ = mouse.processEvent(.{ .tv_sec = 5, .tv_usec = 8000, .type = evdev.EV_REL, .code = evdev.REL_X, .value = 40 }, cfg3, 0.55, true, &out);
    const fast_ratio = out[0].pointer_motion.dx / 40.0;
    try std.testing.expect(fast_ratio > slow_ratio * 2.0);
}

test "native SGTG v2 cells use the frame's metrics, not the slab header's initial defaults (T601)" {
    // Promise: segel-native lays a kaj pane's grid out with the cell size the
    // producer publishes for *this* frame (FrameMeta, seqlock-protected), as
    // draw_list.zig does; the slab header only holds the producer's
    // initial defaults (kaj leaves it at 2x: font 25, cell 15x34). Reading the
    // header drew a 1.6x Kaj 1.25x too large and pushed the pane past its window.
    // Swarm: random per-frame metrics (and a legacy producer that sets none, so
    // the header holds the truth), random stale header, grid size and padding.
    // Oracle: every custom-background cell is one rect at pad + index * cell,
    // one cell big, each underline sits at that frame's ul_pos with its ul_th,
    // and the grid fits the window sized for those metrics.
    const dl = @import("native/draw_list.zig");
    const sgtg2 = @import("sgtg2");
    const cfg = TestCfg.init("sgtg2-frame-metrics", "SEGEL_SGTG2_METRICS_SEED", 0x7601, "SEGEL_SGTG2_METRICS_CASES", 300);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const rnd = prng.random();
    const slab = try std.heap.page_allocator.create(sgtg2.Sgtg2Slab);
    defer std.heap.page_allocator.destroy(slab);
    var cmds: [2048]dl.Cmd = undefined;
    const col_a: u32 = 0xFF2040C0;
    const col_b: u32 = 0xFFC04020;
    var reach = struct { legacy: usize = 0, header_bigger: usize = 0, header_smaller: usize = 0 }{};
    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        slab.* = .{};
        var w = sgtg2.SlabWriter.init(slab, 7);
        const rand_metrics = struct {
            fn f(r: std.Random) sgtg2.FrameMetrics {
                const font = r.intRangeAtMost(u16, 8, 40);
                const cw = r.intRangeAtMost(u16, 4, 30);
                const chh = r.intRangeAtMost(u16, 8, 48);
                return .{ .scale_num = r.intRangeAtMost(u16, 60, 600), .scale_den = 120, .base_font_px = font, .cell_w = cw, .cell_h = chh, .asc = chh * 3 / 4, .ul_pos = chh - r.intRangeAtMost(u16, 1, 4), .ul_th = r.intRangeAtMost(u16, 1, 3), .st_pos = chh / 2, .st_th = 1 };
            }
        }.f;
        const stale = rand_metrics(rnd);
        slab.hdr.cell_w = stale.cell_w;
        slab.hdr.cell_h = stale.cell_h;
        slab.hdr.base_font_px = stale.base_font_px;
        slab.hdr.asc = stale.asc;
        slab.hdr.ul_pos = stale.ul_pos;
        slab.hdr.ul_th = stale.ul_th;
        const legacy = rnd.uintLessThan(u8, 5) == 0;
        const want = if (legacy) stale else rand_metrics(rnd);
        if (legacy) reach.legacy += 1 else {
            w.setMetrics(want);
            if (stale.cell_w > want.cell_w or stale.cell_h > want.cell_h) reach.header_bigger += 1;
            if (stale.cell_w < want.cell_w or stale.cell_h < want.cell_h) reach.header_smaller += 1;
        }
        const cols = rnd.intRangeAtMost(u16, 1, 40);
        const rows = rnd.intRangeAtMost(u16, 1, 12);
        const pad_x = rnd.uintAtMost(u16, 24);
        const pad_y = rnd.uintAtMost(u16, 24);
        const slot = w.beginFrame();
        slot.meta.flags = sgtg2.FLAG_READY;
        slot.meta.cols = cols;
        slot.meta.rows = rows;
        slot.meta.pad_x = pad_x;
        slot.meta.pad_y = pad_y;
        slot.meta.cell_count = @as(u32, cols) * rows;
        for (0..rows) |y| for (0..cols) |x| {
            slot.cells[y * cols + x] = .{ .cp = 'x', .fg_rgba = 0xFFFFFFFF, .bg_rgba = if ((x + y) % 2 == 0) col_a else col_b, .attrs = sgtg2.ATTR_BG_CUSTOM | (@as(u32, 1) << sgtg2.ATTR_UNDERLINE_SHIFT) };
        };
        _ = w.commitFrame();
        const res = sgtg2.beginRead(slab) orelse return error.SlabUnreadable;

        // The window kaj sized for this frame's metrics: padding on both sides.
        const cwf: f32 = @floatFromInt(want.cell_w);
        const chf: f32 = @floatFromInt(want.cell_h);
        const win: dl.Rect = .{ .x = 5, .y = 3, .w = @as(f32, @floatFromInt(2 * @as(u32, pad_x))) + cwf * @as(f32, @floatFromInt(cols)), .h = @as(f32, @floatFromInt(2 * @as(u32, pad_y))) + chf * @as(f32, @floatFromInt(rows)) };
        var list = dl.DrawList.init(&cmds, 4096, 4096, .{});
        list.addSgtg2(.{ .surface_id = 7, .hdr = &slab.hdr, .meta = res.meta, .slot = res.slot }, win, 1.0, null, .{});

        const ca = dl.Color.fromSgtg(col_a, 1.0);
        const cb = dl.Color.fromSgtg(col_b, 1.0);
        const white = dl.Color.fromSgtg(0xFFFFFFFF, 1.0);
        var i: usize = 0;
        var u: usize = 0;
        for (list.items()) |cmd| {
            const rc = switch (cmd) {
                .rect => |r| r,
                else => continue,
            };
            if (std.meta.eql(rc.fill, white)) {
                const uy = u / cols;
                try std.testing.expect(uy < rows);
                try std.testing.expectEqual(win.y + @as(f32, @floatFromInt(pad_y)) + chf * @as(f32, @floatFromInt(uy)) + @as(f32, @floatFromInt(want.ul_pos)), rc.rect.y);
                try std.testing.expectEqual(@as(f32, @floatFromInt(@max(want.ul_th, 1))), rc.rect.h);
                u += 1;
                continue;
            }
            if (!std.meta.eql(rc.fill, ca) and !std.meta.eql(rc.fill, cb)) continue;
            const x = i % cols;
            const y = i / cols;
            try std.testing.expect(y < rows);
            try std.testing.expectEqual(win.x + @as(f32, @floatFromInt(pad_x)) + cwf * @as(f32, @floatFromInt(x)), rc.rect.x);
            try std.testing.expectEqual(win.y + @as(f32, @floatFromInt(pad_y)) + chf * @as(f32, @floatFromInt(y)), rc.rect.y);
            try std.testing.expectEqual(cwf, rc.rect.w);
            try std.testing.expectEqual(chf, rc.rect.h);
            try std.testing.expect(rc.rect.x + rc.rect.w <= win.x + win.w and rc.rect.y + rc.rect.h <= win.y + win.h);
            i += 1;
        }
        try std.testing.expectEqual(@as(usize, cols) * rows, i);
        try std.testing.expectEqual(@as(usize, cols) * rows, u);
    }
    try std.testing.expect(reach.legacy > 0 and reach.header_bigger > 0 and reach.header_smaller > 0);
}

test "regression: Apple SPI Trackpad ABS_MT_TOUCH_MAJOR calibration and DWT center breakout" {
    const evdev = @import("input/evdev.zig");
    const cfg: touchpad.Config = .{ .dwt = true, .dwt_ms = 180 };

    // Apple SPI Trackpad (hid-magicmouse MTP): position res=95, touch major/minor max=5000 res=0.
    const spi_res = evdev.touchSizeResPerMm(.{ .minimum = 0, .maximum = 5000, .resolution = 0 }, 95.0);
    var dev: evdev.EvdevDevice = .{
        .kind = .touchpad,
        .cal_x = .{ .min = -5600, .max = 5705, .res_per_mm = 95.0 },
        .cal_y = .{ .min = -7400, .max = 200, .res_per_mm = 95.0 },
        .cal_major_res = spi_res,
        .cal_minor_res = spi_res,
    };
    dev.tp.width_mm = dev.cal_x.spanMm();
    dev.tp.height_mm = dev.cal_y.spanMm();

    var out: [16]evdev.EmittedEvent = undefined;
    // Frame 1: fingertip touches down lightly, then flattens to normal Apple SPI size (1450x1250).
    _ = dev.processEvent(.{ .tv_sec = 1, .tv_usec = 0, .type = evdev.EV_ABS, .code = evdev.ABS_MT_TRACKING_ID, .value = 1 }, cfg, 0.55, true, &out);
    _ = dev.processEvent(.{ .tv_sec = 1, .tv_usec = 0, .type = evdev.EV_ABS, .code = evdev.ABS_MT_POSITION_X, .value = 0 }, cfg, 0.55, true, &out);
    _ = dev.processEvent(.{ .tv_sec = 1, .tv_usec = 0, .type = evdev.EV_ABS, .code = evdev.ABS_MT_POSITION_Y, .value = -3600 }, cfg, 0.55, true, &out);
    _ = dev.processEvent(.{ .tv_sec = 1, .tv_usec = 0, .type = evdev.EV_ABS, .code = evdev.ABS_MT_TOUCH_MAJOR, .value = 600 }, cfg, 0.55, true, &out);
    _ = dev.processEvent(.{ .tv_sec = 1, .tv_usec = 0, .type = evdev.EV_ABS, .code = evdev.ABS_MT_TOUCH_MINOR, .value = 500 }, cfg, 0.55, true, &out);
    _ = dev.processEvent(.{ .tv_sec = 1, .tv_usec = 0, .type = evdev.EV_SYN, .code = evdev.SYN_REPORT, .value = 0 }, cfg, 0.55, true, &out);

    var moved_px: f32 = 0;
    for (1..6) |step| {
        const usec: i64 = @intCast(step * 8000);
        const raw_x: i32 = @intCast(step * 190); // 2mm per frame
        _ = dev.processEvent(.{ .tv_sec = 1, .tv_usec = usec, .type = evdev.EV_ABS, .code = evdev.ABS_MT_POSITION_X, .value = raw_x }, cfg, 0.55, true, &out);
        _ = dev.processEvent(.{ .tv_sec = 1, .tv_usec = usec, .type = evdev.EV_ABS, .code = evdev.ABS_MT_TOUCH_MAJOR, .value = 1450 }, cfg, 0.55, true, &out);
        _ = dev.processEvent(.{ .tv_sec = 1, .tv_usec = usec, .type = evdev.EV_ABS, .code = evdev.ABS_MT_TOUCH_MINOR, .value = 1250 }, cfg, 0.55, true, &out);
        const n = dev.processEvent(.{ .tv_sec = 1, .tv_usec = usec, .type = evdev.EV_SYN, .code = evdev.SYN_REPORT, .value = 0 }, cfg, 0.55, true, &out);
        for (out[0..n]) |ev| switch (ev) {
            .pointer_motion => |m| moved_px += m.dx,
            else => {},
        };
    }
    try std.testing.expect(moved_px > 20.0);

    // Lift finger; real palm (> libinput AttrPalmSizeThreshold=1600) must be rejected.
    _ = dev.processEvent(.{ .tv_sec = 2, .tv_usec = 0, .type = evdev.EV_ABS, .code = evdev.ABS_MT_TRACKING_ID, .value = -1 }, cfg, 0.55, true, &out);
    _ = dev.processEvent(.{ .tv_sec = 2, .tv_usec = 0, .type = evdev.EV_SYN, .code = evdev.SYN_REPORT, .value = 0 }, cfg, 0.55, true, &out);

    _ = dev.processEvent(.{ .tv_sec = 2, .tv_usec = 10000, .type = evdev.EV_ABS, .code = evdev.ABS_MT_TRACKING_ID, .value = 2 }, cfg, 0.55, true, &out);
    _ = dev.processEvent(.{ .tv_sec = 2, .tv_usec = 10000, .type = evdev.EV_ABS, .code = evdev.ABS_MT_POSITION_X, .value = 0 }, cfg, 0.55, true, &out);
    _ = dev.processEvent(.{ .tv_sec = 2, .tv_usec = 10000, .type = evdev.EV_ABS, .code = evdev.ABS_MT_POSITION_Y, .value = -3600 }, cfg, 0.55, true, &out);
    _ = dev.processEvent(.{ .tv_sec = 2, .tv_usec = 10000, .type = evdev.EV_ABS, .code = evdev.ABS_MT_TOUCH_MAJOR, .value = 1700 }, cfg, 0.55, true, &out);
    _ = dev.processEvent(.{ .tv_sec = 2, .tv_usec = 10000, .type = evdev.EV_ABS, .code = evdev.ABS_MT_TOUCH_MINOR, .value = 1500 }, cfg, 0.55, true, &out);
    _ = dev.processEvent(.{ .tv_sec = 2, .tv_usec = 10000, .type = evdev.EV_SYN, .code = evdev.SYN_REPORT, .value = 0 }, cfg, 0.55, true, &out);
    _ = dev.processEvent(.{ .tv_sec = 2, .tv_usec = 20000, .type = evdev.EV_ABS, .code = evdev.ABS_MT_POSITION_X, .value = 500 }, cfg, 0.55, true, &out);
    const n_palm = dev.processEvent(.{ .tv_sec = 2, .tv_usec = 20000, .type = evdev.EV_SYN, .code = evdev.SYN_REPORT, .value = 0 }, cfg, 0.55, true, &out);
    try std.testing.expectEqual(@as(usize, 0), n_palm);

    // Lift palm; touch down during DWT window in center of pad, stay suppressed during DWT,
    // then break out cleanly once DWT expires and finger deliberately glides > 6mm.
    _ = dev.processEvent(.{ .tv_sec = 3, .tv_usec = 0, .type = evdev.EV_ABS, .code = evdev.ABS_MT_TRACKING_ID, .value = -1 }, cfg, 0.55, true, &out);
    _ = dev.processEvent(.{ .tv_sec = 3, .tv_usec = 0, .type = evdev.EV_SYN, .code = evdev.SYN_REPORT, .value = 0 }, cfg, 0.55, true, &out);

    dev.tp.last_key_ms = 3000;
    _ = dev.processEvent(.{ .tv_sec = 3, .tv_usec = 100000, .type = evdev.EV_ABS, .code = evdev.ABS_MT_TRACKING_ID, .value = 3 }, cfg, 0.55, true, &out);
    _ = dev.processEvent(.{ .tv_sec = 3, .tv_usec = 100000, .type = evdev.EV_ABS, .code = evdev.ABS_MT_POSITION_X, .value = 0 }, cfg, 0.55, true, &out);
    _ = dev.processEvent(.{ .tv_sec = 3, .tv_usec = 100000, .type = evdev.EV_ABS, .code = evdev.ABS_MT_POSITION_Y, .value = -3600 }, cfg, 0.55, true, &out);
    _ = dev.processEvent(.{ .tv_sec = 3, .tv_usec = 100000, .type = evdev.EV_ABS, .code = evdev.ABS_MT_TOUCH_MAJOR, .value = 900 }, cfg, 0.55, true, &out);
    _ = dev.processEvent(.{ .tv_sec = 3, .tv_usec = 100000, .type = evdev.EV_ABS, .code = evdev.ABS_MT_TOUCH_MINOR, .value = 800 }, cfg, 0.55, true, &out);
    _ = dev.processEvent(.{ .tv_sec = 3, .tv_usec = 100000, .type = evdev.EV_SYN, .code = evdev.SYN_REPORT, .value = 0 }, cfg, 0.55, true, &out);
    // Still inside 180ms DWT: suppressed even on slight nudge.
    _ = dev.processEvent(.{ .tv_sec = 3, .tv_usec = 140000, .type = evdev.EV_ABS, .code = evdev.ABS_MT_POSITION_X, .value = 200 }, cfg, 0.55, true, &out);
    const n_dwt = dev.processEvent(.{ .tv_sec = 3, .tv_usec = 140000, .type = evdev.EV_SYN, .code = evdev.SYN_REPORT, .value = 0 }, cfg, 0.55, true, &out);
    try std.testing.expectEqual(@as(usize, 0), n_dwt);
    // After DWT expires (3220ms) and finger glides > 6mm (800 units ~ 8.4mm), breakout succeeds cleanly.
    _ = dev.processEvent(.{ .tv_sec = 3, .tv_usec = 220000, .type = evdev.EV_ABS, .code = evdev.ABS_MT_POSITION_X, .value = 800 }, cfg, 0.55, true, &out);
    _ = dev.processEvent(.{ .tv_sec = 3, .tv_usec = 220000, .type = evdev.EV_SYN, .code = evdev.SYN_REPORT, .value = 0 }, cfg, 0.55, true, &out);
    _ = dev.processEvent(.{ .tv_sec = 3, .tv_usec = 236000, .type = evdev.EV_ABS, .code = evdev.ABS_MT_POSITION_X, .value = 1000 }, cfg, 0.55, true, &out);
    const n_after = dev.processEvent(.{ .tv_sec = 3, .tv_usec = 236000, .type = evdev.EV_SYN, .code = evdev.SYN_REPORT, .value = 0 }, cfg, 0.55, true, &out);
    var breakout_dx: f32 = 0;
    for (out[0..n_after]) |ev| switch (ev) {
        .pointer_motion => |m| breakout_dx += m.dx,
        else => {},
    };
    try std.testing.expect(breakout_dx > 5.0);
}

test "pbt: touchpad scroll onset, decaying signed rail, finger transitions, atomic 2f DWT, and trace replay" {
    // Promise: across randomized Apple SPI Trackpad trajectories, (1) slow 2f scroll onset
    // never spikes from slop accumulation, (2) zero-mean lateral tremor never unlocks the
    // vertical axis rail while deliberate signed drift (>7mm) does, (3) finger-count drops
    // never teleport pointer/scroll, (4) 2f scrolling right after typing breaks out of DWT
    // atomically with zero 1f pointer jump, and (5) flight-recorder dump/replay anonymizes
    // keycodes and reproduces identical scroll deltas.
    const evdev = @import("input/evdev.zig");
    const cfg = TestCfg.init("touchpad-scroll-pbt", "SEGEL_TOUCHPAD_SEED", 0x5C011, "SEGEL_TOUCHPAD_CASES", 200);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const rnd = prng.random();

    const makeSpiDev = struct {
        fn init() evdev.EvdevDevice {
            const spi_res = evdev.touchSizeResPerMm(.{ .minimum = 0, .maximum = 5000, .resolution = 0 }, 95.0);
            var d: evdev.EvdevDevice = .{
                .kind = .touchpad,
                .cal_x = .{ .min = -5600, .max = 5705, .res_per_mm = 95.0 },
                .cal_y = .{ .min = -7400, .max = 200, .res_per_mm = 95.0 },
                .cal_major_res = spi_res,
                .cal_minor_res = spi_res,
            };
            d.tp.width_mm = d.cal_x.spanMm();
            d.tp.height_mm = d.cal_y.spanMm();
            return d;
        }
    }.init;

    const pushMt = struct {
        fn frame(
            mgr: *evdev.EvdevManager,
            slot_idx: usize,
            tp_cfg: touchpad.Config,
            natural: bool,
            t_ms: i64,
            f0: ?[2]i32,
            f1: ?[2]i32,
            out: []evdev.EmittedEvent,
        ) usize {
            var raw: [20]evdev.InputEvent = undefined;
            var k: usize = 0;
            const sec = @divTrunc(t_ms, 1000);
            const usec = @mod(t_ms, 1000) * 1000;
            const add = struct {
                fn a(buf: *[20]evdev.InputEvent, idx: *usize, s: i64, u: i64, ty: u16, co: u16, va: i32) void {
                    buf[idx.*] = .{ .tv_sec = s, .tv_usec = u, .type = ty, .code = co, .value = va };
                    idx.* += 1;
                }
            }.a;
            add(&raw, &k, sec, usec, evdev.EV_ABS, evdev.ABS_MT_SLOT, 0);
            if (f0) |p| {
                add(&raw, &k, sec, usec, evdev.EV_ABS, evdev.ABS_MT_TRACKING_ID, 10);
                add(&raw, &k, sec, usec, evdev.EV_ABS, evdev.ABS_MT_POSITION_X, p[0]);
                add(&raw, &k, sec, usec, evdev.EV_ABS, evdev.ABS_MT_POSITION_Y, p[1]);
                add(&raw, &k, sec, usec, evdev.EV_ABS, evdev.ABS_MT_TOUCH_MAJOR, 950);
                add(&raw, &k, sec, usec, evdev.EV_ABS, evdev.ABS_MT_TOUCH_MINOR, 820);
            } else {
                add(&raw, &k, sec, usec, evdev.EV_ABS, evdev.ABS_MT_TRACKING_ID, -1);
            }
            add(&raw, &k, sec, usec, evdev.EV_ABS, evdev.ABS_MT_SLOT, 1);
            if (f1) |p| {
                add(&raw, &k, sec, usec, evdev.EV_ABS, evdev.ABS_MT_TRACKING_ID, 11);
                add(&raw, &k, sec, usec, evdev.EV_ABS, evdev.ABS_MT_POSITION_X, p[0]);
                add(&raw, &k, sec, usec, evdev.EV_ABS, evdev.ABS_MT_POSITION_Y, p[1]);
                add(&raw, &k, sec, usec, evdev.EV_ABS, evdev.ABS_MT_TOUCH_MAJOR, 950);
                add(&raw, &k, sec, usec, evdev.EV_ABS, evdev.ABS_MT_TOUCH_MINOR, 820);
            } else {
                add(&raw, &k, sec, usec, evdev.EV_ABS, evdev.ABS_MT_TRACKING_ID, -1);
            }
            // Emit real Linux MT Protocol B EV_KEY tool state on every frame.
            const n_down: u8 = @as(u8, @intFromBool(f0 != null)) + @as(u8, @intFromBool(f1 != null));
            add(&raw, &k, sec, usec, evdev.EV_KEY, evdev.BTN_TOUCH, if (n_down > 0) 1 else 0);
            add(&raw, &k, sec, usec, evdev.EV_KEY, evdev.BTN_TOOL_FINGER, if (n_down == 1) 1 else 0);
            add(&raw, &k, sec, usec, evdev.EV_KEY, evdev.BTN_TOOL_DOUBLETAP, if (n_down == 2) 1 else 0);
            add(&raw, &k, sec, usec, evdev.EV_SYN, evdev.SYN_REPORT, 0);
            const emitted = mgr.feedDeviceEvents(slot_idx, raw[0..k], tp_cfg, 0.55, natural, out);
            for (out[0..emitted]) |ev| std.debug.assert(ev != .key);
            return emitted;
        }
    }.frame;

    var reach = struct {
        slow_tremor: usize = 0,
        natural_false: usize = 0,
        rail_breakout: usize = 0,
        finger_drop: usize = 0,
        dwt_2f: usize = 0,
        trace_roundtrip: usize = 0,
    }{};

    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        const mode = case % 5;
        const natural = rnd.boolean();
        if (!natural) reach.natural_false += 1;
        const scroll_speed: f32 = 0.5 + rnd.float(f32) * 1.5;
        const tp_cfg: touchpad.Config = .{
            .dwt = true,
            .dwt_ms = 180,
            .natural_scroll = natural,
            .scroll_speed = scroll_speed,
            .scroll_axis_lock = true,
        };

        var mgr: evdev.EvdevManager = .{};
        defer mgr.deinit();
        const tp_slot = mgr.addVirtualDevice(makeSpiDev(), "virtual:tp").?;
        const kb_slot = mgr.addVirtualDevice(.{ .kind = .keyboard }, "virtual:kb").?;
        var out: [32]evdev.EmittedEvent = undefined;

        switch (mode) {
            0 => {
                // Slow gradual 2f vertical scroll with alternating lateral tremor (> 10mm unsigned)
                reach.slow_tremor += 1;
                const dir: i32 = if (rnd.boolean()) 1 else -1;
                const step_y: i32 = dir * rnd.intRangeAtMost(i32, 12, 26); // 0.13..0.27 mm/frame
                const wobble: i32 = rnd.intRangeAtMost(i32, 18, 45); // +/-0.19..0.47 mm tremor
                const n_frames: usize = rnd.intRangeAtMost(usize, 45, 85);
                var y: i32 = -3600;
                _ = pushMt(&mgr, tp_slot, tp_cfg, natural, 1000, .{ -800, y }, .{ 800, y }, &out);
                var first_dy: ?f32 = null;
                var scroll_cnt: usize = 0;
                for (1..n_frames + 1) |i| {
                    y += step_y;
                    const wx: i32 = if (i % 2 == 0) wobble else -wobble;
                    const n = pushMt(&mgr, tp_slot, tp_cfg, natural, 1000 + @as(i64, @intCast(i * 8)), .{ -800 + wx, y }, .{ 800 + wx, y }, &out);
                    for (out[0..n]) |ev| switch (ev) {
                        .scroll => |s| {
                            if (first_dy == null) first_dy = s.dy;
                            scroll_cnt += 1;
                            // Zero-mean tremor must never break vertical axis rail.
                            try std.testing.expectEqual(@as(f32, 0.0), s.dx);
                            // Exact sign invariant under natural_scroll & finger direction.
                            const expected_pos = (dir > 0) != natural;
                            if (expected_pos) try std.testing.expect(s.dy > 0.0) else try std.testing.expect(s.dy < 0.0);
                        },
                        else => {},
                    };
                }
                try std.testing.expect(scroll_cnt >= 20);
                // Smooth onset: first scroll frame delta must not spike from slop accumulation.
                try std.testing.expect(@abs(first_dy.?) <= 12.0 * scroll_speed);
                // Lift emits scroll_stop(vertical=true).
                const n_lift = pushMt(&mgr, tp_slot, tp_cfg, natural, 1000 + @as(i64, @intCast((n_frames + 1) * 8)), null, null, &out);
                var saw_stop = false;
                for (out[0..n_lift]) |ev| switch (ev) {
                    .scroll_stop => |st| if (st.vertical) {
                        saw_stop = true;
                    },
                    else => {},
                };
                try std.testing.expect(saw_stop);
            },
            1 => {
                // Vertical lock then deliberate signed horizontal drift (> 8mm) breaks rail
                reach.rail_breakout += 1;
                const hdir: i32 = if (rnd.boolean()) 1 else -1;
                _ = pushMt(&mgr, tp_slot, tp_cfg, natural, 2000, .{ -800, -3600 }, .{ 800, -3600 }, &out);
                _ = pushMt(&mgr, tp_slot, tp_cfg, natural, 2016, .{ -800, -3300 }, .{ 800, -3300 }, &out);
                var saw_h = false;
                var x: i32 = 0;
                for (1..12) |i| {
                    x += hdir * 100; // ~1.05mm/frame -> > 11mm total
                    const n = pushMt(&mgr, tp_slot, tp_cfg, natural, 2016 + @as(i64, @intCast(i * 16)), .{ -800 + x, -3280 }, .{ 800 + x, -3280 }, &out);
                    for (out[0..n]) |ev| switch (ev) {
                        .scroll => |s| if (s.dx != 0.0) {
                            saw_h = true;
                        },
                        else => {},
                    };
                }
                try std.testing.expect(saw_h);
            },
            2 => {
                // Finger-count drop (2 -> 1) mid-scroll never teleports pointer or emits reverse scroll
                reach.finger_drop += 1;
                _ = pushMt(&mgr, tp_slot, tp_cfg, natural, 3000, .{ -900, -3600 }, .{ 900, -3600 }, &out);
                _ = pushMt(&mgr, tp_slot, tp_cfg, natural, 3016, .{ -900, -3300 }, .{ 900, -3300 }, &out);
                // Lift finger 1 while finger 0 stays near (-900, -3300): centroid shifts by ~9.5mm!
                const n_drop = pushMt(&mgr, tp_slot, tp_cfg, natural, 3032, .{ -900, -3300 }, null, &out);
                for (out[0..n_drop]) |ev| switch (ev) {
                    .pointer_motion, .scroll => return error.TeleportOnFingerDrop,
                    else => {},
                };
                // Small 1f drift inside post_gesture_ms (120ms) stays suppressed
                const jitter = rnd.intRangeAtMost(i32, 10, 120);
                const n_post = pushMt(&mgr, tp_slot, tp_cfg, natural, 3060, .{ -900 + jitter, -3300 }, null, &out);
                for (out[0..n_post]) |ev| switch (ev) {
                    .pointer_motion => return error.PostScrollPointerLeak,
                    else => {},
                };
            },
            3 => {
                // Typing + immediate 2f scroll inside DWT with staggered finger speeds:
                // zero output during DWT, then atomic 2f breakout with zero 1f pointer jump!
                reach.dwt_2f += 1;
                const key_code: u16 = rnd.intRangeAtMost(u16, 16, 50);
                const k_evs = [_]evdev.InputEvent{
                    .{ .tv_sec = 4, .tv_usec = 0, .type = evdev.EV_KEY, .code = if (evdev.isModifierKey(key_code)) 30 else key_code, .value = 1 },
                    .{ .tv_sec = 4, .tv_usec = 20000, .type = evdev.EV_KEY, .code = if (evdev.isModifierKey(key_code)) 30 else key_code, .value = 0 },
                };
                _ = mgr.feedDeviceEvents(kb_slot, &k_evs, tp_cfg, 0.55, natural, &out);
                // Land 2 fingers 60ms after typing
                _ = pushMt(&mgr, tp_slot, tp_cfg, natural, 4060, .{ -800, -4000 }, .{ 800, -4000 }, &out);
                // Nudge during DWT (t=4120ms < 4180ms): must emit zero motion/scroll
                const n_in = pushMt(&mgr, tp_slot, tp_cfg, natural, 4120, .{ -800, -3880 }, .{ 800, -3910 }, &out);
                for (out[0..n_in]) |ev| switch (ev) {
                    .pointer_motion, .scroll => return error.DwtLeakedMotion,
                    else => {},
                };
                // Glide past DWT expiry (t=4220..4300ms) with finger 0 moving slightly faster than finger 1
                var saw_scroll = false;
                var y0: i32 = -3880;
                var y1: i32 = -3910;
                for (0..8) |i| {
                    y0 += 95;
                    y1 += 75;
                    const n = pushMt(&mgr, tp_slot, tp_cfg, natural, 4220 + @as(i64, @intCast(i * 12)), .{ -800, y0 }, .{ 800, y1 }, &out);
                    for (out[0..n]) |ev| switch (ev) {
                        .pointer_motion => return error.DwtSplitIntoOneFingerJump,
                        .scroll => saw_scroll = true,
                        else => {},
                    };
                }
                try std.testing.expect(saw_scroll);
            },
            4 => {
                // Flight-recorder dump/load/replay reproduces bit-exact scroll totals & anonymizes keys
                reach.trace_roundtrip += 1;
                const secret_key: u16 = 25; // KEY_P (must be anonymized to 30)
                const k_evs = [_]evdev.InputEvent{
                    .{ .tv_sec = 0, .tv_usec = 100000, .type = evdev.EV_KEY, .code = secret_key, .value = 1 },
                    .{ .tv_sec = 0, .tv_usec = 120000, .type = evdev.EV_KEY, .code = secret_key, .value = 0 },
                    .{ .tv_sec = 0, .tv_usec = 130000, .type = evdev.EV_KEY, .code = 56, .value = 1 }, // KEY_LEFTALT -> 42
                    .{ .tv_sec = 0, .tv_usec = 140000, .type = evdev.EV_KEY, .code = 56, .value = 0 },
                };
                _ = mgr.feedDeviceEvents(kb_slot, &k_evs, tp_cfg, 0.55, natural, &out);

                var sum_dy_orig: f32 = 0;
                var stops_orig: usize = 0;
                _ = pushMt(&mgr, tp_slot, tp_cfg, natural, 1000, .{ -800, -3600 }, .{ 800, -3600 }, &out);
                for (1..12) |i| {
                    const n = pushMt(&mgr, tp_slot, tp_cfg, natural, 1000 + @as(i64, @intCast(i * 10)), .{ -800, -3600 + @as(i32, @intCast(i * 40)) }, .{ 800, -3600 + @as(i32, @intCast(i * 40)) }, &out);
                    for (out[0..n]) |ev| switch (ev) {
                        .scroll => |s| sum_dy_orig += s.dy,
                        .scroll_stop => stops_orig += 1,
                        else => {},
                    };
                }
                const nl = pushMt(&mgr, tp_slot, tp_cfg, natural, 1200, null, null, &out);
                for (out[0..nl]) |ev| if (ev == .scroll_stop) {
                    stops_orig += 1;
                };

                var pbuf: [128]u8 = undefined;
                const path = std.fmt.bufPrint(&pbuf, "/tmp/segel-pbt-trace-{d}.evtrace", .{case}) catch unreachable;
                var zpath: [129]u8 = @splat(0);
                @memcpy(zpath[0..path.len], path);
                defer _ = std.os.linux.unlink(@ptrCast(&zpath));

                const written = try mgr.dumpTrace(path);
                try std.testing.expect(written > 20);
                var hdr: evdev.TraceHeader = .{};
                var recs: [1024]evdev.TraceRecord = undefined;
                const loaded = try evdev.EvdevManager.loadTraceFile(path, &hdr, &recs);
                try std.testing.expectEqual(written, loaded);

                var mgr2: evdev.EvdevManager = .{};
                defer mgr2.deinit();
                var d2 = makeSpiDev();
                d2.cal_x = .{ .min = hdr.cal_x_min, .max = hdr.cal_x_max, .res_per_mm = hdr.cal_x_res };
                d2.cal_y = .{ .min = hdr.cal_y_min, .max = hdr.cal_y_max, .res_per_mm = hdr.cal_y_res };
                d2.cal_major_res = hdr.cal_major_res;
                d2.cal_minor_res = hdr.cal_minor_res;
                const tp2 = mgr2.addVirtualDevice(d2, "virtual:tp").?;
                const kb2 = mgr2.addVirtualDevice(.{ .kind = .keyboard }, "virtual:kb").?;

                var sum_dy_rep: f32 = 0;
                var stops_rep: usize = 0;
                for (recs[0..loaded]) |rec| {
                    if (rec.dev_kind == @intFromEnum(evdev.DeviceKind.keyboard)) {
                        try std.testing.expect(rec.code == 30 or rec.code == 42);
                        const ie = [1]evdev.InputEvent{rec.toInputEvent()};
                        _ = mgr2.feedDeviceEvents(kb2, &ie, tp_cfg, 0.55, natural, &out);
                    } else if (rec.dev_kind == @intFromEnum(evdev.DeviceKind.touchpad)) {
                        const ie = [1]evdev.InputEvent{rec.toInputEvent()};
                        const n = mgr2.feedDeviceEvents(tp2, &ie, tp_cfg, 0.55, natural, &out);
                        for (out[0..n]) |ev| switch (ev) {
                            .scroll => |s| sum_dy_rep += s.dy,
                            .scroll_stop => stops_rep += 1,
                            else => {},
                        };
                    }
                }
                try std.testing.expectEqual(stops_orig, stops_rep);
                try std.testing.expectApproxEqAbs(sum_dy_orig, sum_dy_rep, 0.001);
            },
            else => unreachable,
        }
    }
    try std.testing.expect(reach.slow_tremor > 0 and reach.natural_false > 0 and reach.rail_breakout > 0 and reach.finger_drop > 0 and reach.dwt_2f > 0 and reach.trace_roundtrip > 0);
}

test "a click lands on the surface pixel drawn under the pointer (xdg geometry, viewport source and size, fractional scale)" {
    // T615: windowed Chrome's clicks landed up to 10 px up-left of what it
    // drew, since segel-native stretched its whole buffer (shadow too) into
    // the tile and mapped the pointer to the buffer's corner. Oracle: the
    // SoftRaster draws a surface whose every pixel encodes its own buffer
    // coordinates through the window's WindowView uv; the pixel under each
    // pointer point must decode to where WindowView.toSurface sends that point.
    const wl_server = @import("native/wl_server.zig");
    const dl = @import("native/draw_list.zig");
    const cfg = TestCfg.init("click-on-drawn", "SEGEL_CLICK_SEED", 615, "SEGEL_CLICK_CASES", 400);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const rnd = prng.random();
    const S = struct {
        // Boundary menu: no inset, 1 px, Chrome's 10, GTK's 16-30, odd sizes.
        fn inset(r: std.Random) i32 {
            const menu = [_]i32{ 0, 0, 1, 10, 10, 16, 23, 30 };
            return if (r.boolean()) menu[r.uintLessThan(usize, menu.len)] else r.intRangeAtMost(i32, 0, 40);
        }
    };
    const scales = [_]f32{ 1.0, 1.25, 1.5, 1.6, 2.0 };
    var buf_px: [256 * 256]u32 = undefined;
    var out_px: [320 * 320]u32 = undefined;
    var cmds: [4]dl.Cmd = undefined;
    var offset_cases: usize = 0;
    var viewport_cases: usize = 0;
    var source_cases: usize = 0;
    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        const out_scale = scales[rnd.uintLessThan(usize, scales.len)];
        // The window (logical), its inset in the surface, so the surface size.
        const gw = rnd.intRangeAtMost(i32, 8, 120);
        const gh = rnd.intRangeAtMost(i32, 8, 120);
        const gx = S.inset(rnd);
        const gy = S.inset(rnd);
        const sw = gx + gw + S.inset(rnd);
        const sh = gy + gh + S.inset(rnd);
        // The buffer: integer buffer_scale, or a viewport at the output's scale (Chrome).
        var st: wl_server.SurfaceState = .{};
        var bw: i32 = undefined;
        var bh: i32 = undefined;
        // The buffer box the surface shows (wp_viewport source), buffer px:
        // all of it, or (viewport) a box of a larger buffer, as Chrome
        // rounds its buffer up and keeps the old one while it resizes.
        var src_x: f32 = 0;
        var src_y: f32 = 0;
        var src_w: f32 = undefined;
        var src_h: f32 = undefined;
        if (rnd.boolean()) {
            st.buffer_scale = rnd.intRangeAtMost(i32, 1, 2);
            bw = sw * st.buffer_scale;
            bh = sh * st.buffer_scale;
        } else {
            st.viewport_dst_w = sw;
            st.viewport_dst_h = sh;
            bw = @intFromFloat(@round(@as(f32, @floatFromInt(sw)) * out_scale));
            bh = @intFromFloat(@round(@as(f32, @floatFromInt(sh)) * out_scale));
            viewport_cases += 1;
            if (rnd.boolean()) {
                // A source box (24.8 fixed, so exact in quarters) in a larger buffer.
                src_x = @as(f32, @floatFromInt(rnd.intRangeAtMost(i32, 0, 12))) / 4.0;
                src_y = @as(f32, @floatFromInt(rnd.intRangeAtMost(i32, 0, 12))) / 4.0;
                src_w = @floatFromInt(bw);
                src_h = @floatFromInt(bh);
                bw += @as(i32, @intFromFloat(@ceil(src_x))) + rnd.intRangeAtMost(i32, 0, @divTrunc(bw, 2));
                bh += @as(i32, @intFromFloat(@ceil(src_y))) + rnd.intRangeAtMost(i32, 0, @divTrunc(bh, 2));
                st.viewport_src = .{ @intFromFloat(src_x * 256), @intFromFloat(src_y * 256), @intFromFloat(src_w * 256), @intFromFloat(src_h * 256) };
            }
        }
        if (st.viewport_src[2] < 0) {
            src_w = @floatFromInt(bw);
            src_h = @floatFromInt(bh);
        }
        if (bw > 256 or bh > 256) continue;
        const geom = rnd.uintLessThan(u8, 5) != 0;
        if (geom) {
            st.has_window_geom = true;
            st.window_geom = .{ .x = gx, .y = gy, .w = gw, .h = gh };
            if (gx > 0 or gy > 0) offset_cases += 1;
        }
        const ubw: u32 = @intCast(bw);
        const ubh: u32 = @intCast(bh);
        for (0..ubh) |y| for (0..ubw) |x| {
            buf_px[y * ubw + x] = 0xFF000000 | (@as(u32, @intCast(y)) << 12) | @as(u32, @intCast(x));
        };
        const view = wl_server.windowView(st, bw, bh).?;
        // The slot is the window's size (a settled tile), at a random place.
        const slot_w: f32 = view.w;
        const slot_h: f32 = view.h;
        const slot_x: f32 = @floatFromInt(rnd.intRangeAtMost(i32, 0, 20));
        const slot_y: f32 = @floatFromInt(rnd.intRangeAtMost(i32, 0, 20));
        const rect: dl.Rect = .{ .x = slot_x * out_scale, .y = slot_y * out_scale, .w = slot_w * out_scale, .h = slot_h * out_scale };
        if (rect.x + rect.w > 320 or rect.y + rect.h > 320) continue;
        if (st.viewport_src[2] > 0) source_cases += 1;
        var list = dl.DrawList.init(&cmds, 320, 320, .{ .r = 0, .g = 0, .b = 0, .a = 1 });
        list.addTexture(.{ .src = .{ .surface = 1 }, .rect = rect, .uv = view.uv(), .has_alpha = false, .clip = rect });
        const Ctx = struct {
            img: dl.SoftImage,
            fn lookup(ctx: ?*anyopaque, src: dl.TexSource) ?dl.SoftImage {
                _ = src;
                const self: *@This() = @ptrCast(@alignCast(ctx.?));
                return self.img;
            }
        };
        var ctx: Ctx = .{ .img = .{ .pixels = buf_px[0 .. ubw * ubh], .width = ubw, .height = ubh, .stride_px = ubw, .has_alpha = false } };
        const target: dl.SoftTarget = .{ .pixels = &out_px, .width = 320, .height = 320, .stride_px = 320 };
        _ = dl.rasterize(&list, &target, .{ .ctx = @ptrCast(&ctx), .lookup = Ctx.lookup }, null);
        // One buffer pixel, logical: the sampling grain either side may land on.
        const grain_x = @as(f32, @floatFromInt(sw)) / src_w;
        const grain_y = @as(f32, @floatFromInt(sh)) / src_h;
        for (0..12) |_| {
            const px: u32 = @intFromFloat(@floor(rect.x + 1 + rnd.float(f32) * (rect.w - 2)));
            const py: u32 = @intFromFloat(@floor(rect.y + 1 + rnd.float(f32) * (rect.h - 2)));
            const c = target.at(px, py);
            const bx: f32 = @floatFromInt(c & 0xFFF);
            const by: f32 = @floatFromInt((c >> 12) & 0xFFF);
            // The pointer at that pixel's centre, logical from the slot.
            const dx = (@as(f32, @floatFromInt(px)) + 0.5) / out_scale - slot_x;
            const dy = (@as(f32, @floatFromInt(py)) + 0.5) / out_scale - slot_y;
            const s = view.toSurface(dx, dy, slot_w, slot_h);
            // Drawn: buffer pixel bx spans [bx, bx+1) - src_x, x grain, logical in the surface.
            try std.testing.expect(s[0] >= (bx - src_x) * grain_x - 0.01 and s[0] <= (bx + 1 - src_x) * grain_x + 0.01);
            try std.testing.expect(s[1] >= (by - src_y) * grain_y - 0.01 and s[1] <= (by + 1 - src_y) * grain_y + 0.01);
            // And back: fromSurface undoes toSurface.
            const back = view.fromSurface(s[0], s[1], slot_w, slot_h);
            try std.testing.expectApproxEqAbs(dx, back[0], 0.01);
            try std.testing.expectApproxEqAbs(dy, back[1], 0.01);
        }
    }
    // Reach: insets (Chrome's shadow), viewports (fractional scale) and
    // source boxes in a larger buffer (Chrome mid-resize) all ran.
    try std.testing.expect(offset_cases > cfg.cases / 10);
    try std.testing.expect(viewport_cases > cfg.cases / 10);
    try std.testing.expect(source_cases > cfg.cases / 20);
}

test "every subsurface and popup shows its viewport source box, at its destination size, wherever it hangs" {
    // Chrome's omnibox dropdown is a subsurface that shows a box of a taller
    // buffer (wp_viewport set_source) while its list grows and shrinks; a
    // draw path that ignores the box squeezes the whole buffer into the
    // destination. Oracle: a model of wp_viewport and wl_surface.set_buffer_scale
    // (not wl_server.surfaceView): each surface's pixels encode which surface
    // and which buffer pixel they are, OutputRenderer.composeWith draws a
    // toplevel with a random tree of subsurfaces and popups, and every pixel
    // sampled inside a child's box must decode to that child (or one drawn
    // above it) at the buffer pixel the model maps the point to.
    const wl_server = @import("native/wl_server.zig");
    const dl = @import("native/draw_list.zig");
    const native_comp = @import("hal/native_compositor.zig");
    const sgtg2_pool = @import("render/sgtg2_pool.zig");
    const cfg = TestCfg.init("tree-viewport", "SEGEL_TREE_VIEWPORT_SEED", 647, "SEGEL_TREE_VIEWPORT_CASES", 300);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const rnd = prng.random();
    const gpa = std.testing.allocator;
    const wl = try gpa.create(wl_server.NativeWaylandServer);
    defer gpa.destroy(wl);
    wl.* = .{};
    const pool = try gpa.create(sgtg2_pool.Sgtg2Pool);
    defer gpa.destroy(pool);
    pool.* = .{};
    const r = try gpa.create(native_comp.OutputRenderer);
    defer gpa.destroy(r);
    r.* = .{};
    const OUT = 320;
    var cmds: [24]dl.Cmd = undefined;
    const out_px = try gpa.alloc(u32, OUT * OUT);
    defer gpa.free(out_px);
    const MAXC = 4;
    const MAXB = 400;
    var bufs: [MAXC + 1][]u32 = undefined;
    for (&bufs) |*b| b.* = try gpa.alloc(u32, MAXB * MAXB);
    defer for (bufs) |b| gpa.free(b);
    const Mode = enum { whole, viewport, source_box, source_only };
    // The model's child: its box in the toplevel surface (logical), and how
    // a point dx, dy into it maps to its buffer: u = u0 + dx * ku.
    const Child = struct { x: i32, y: i32, w: i32, h: i32, popup: bool, parent: u16, mode: Mode, u0: f32, v0: f32, ku: f32, kv: f32, bw: i32, bh: i32 };
    const scales = [_]f32{ 1.0, 1.25, 1.5, 1.6, 2.0 };
    var reach: struct { checked: [4]usize = .{ 0, 0, 0, 0 }, popup: usize = 0, nested: usize = 0 } = .{};
    const TL: u16 = MAXC; // the toplevel's surface slot
    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        for (wl.surfaces[0 .. MAXC + 1]) |*s| s.* = .{};
        for (wl.subsurfaces[0..MAXC]) |*s| s.* = .{};
        for (wl.popups[0..MAXC]) |*p| p.* = .{};
        wl.toplevels[0] = .{ .used = true, .surface_idx = TL };
        const s = scales[rnd.uintLessThan(usize, scales.len)];
        const lout: i32 = @intFromFloat(@floor(@as(f32, OUT) / s));
        // The toplevel: a window inside its surface (a shadow inset, as Chrome's 10).
        const insets = [_]i32{ 0, 0, 1, 10 };
        const gx = insets[rnd.uintLessThan(usize, insets.len)];
        const gy = insets[rnd.uintLessThan(usize, insets.len)];
        const slot_x = rnd.intRangeAtMost(i32, 0, 10);
        const slot_y = rnd.intRangeAtMost(i32, 0, 10);
        const gw = rnd.intRangeAtMost(i32, 30, @min(lout - slot_x - 1, MAXB - 2 * gx));
        const gh = rnd.intRangeAtMost(i32, 30, @min(lout - slot_y - 1, MAXB - 2 * gy));
        const tw = gw + 2 * gx;
        const th = gh + 2 * gy;
        wl.surfaces[TL] = .{ .used = true, .buf_w = tw, .buf_h = th, .current = .{ .has_window_geom = true, .window_geom = .{ .x = gx, .y = gy, .w = gw, .h = gh } } };
        for (0..@intCast(tw * th)) |i| bufs[TL][i] = 0xFF000000 | (@as(u32, TL) << 21);
        // Children: subsurfaces of the toplevel or of each other, and popups
        // of the toplevel or of a popup, each inside the window.
        const n = rnd.intRangeAtMost(usize, 1, MAXC);
        var kids: [MAXC]Child = undefined;
        for (0..n) |ci| {
            const cw = rnd.intRangeAtMost(i32, 4, @min(80, gw));
            const ch = rnd.intRangeAtMost(i32, 4, @min(80, gh));
            const ax = gx + rnd.intRangeAtMost(i32, 0, gw - cw);
            const ay = gy + rnd.intRangeAtMost(i32, 0, gh - ch);
            const popup = rnd.uintLessThan(u8, 3) == 0;
            // A parent among earlier children of the same kind, else the toplevel.
            var parent: u16 = TL;
            if (ci > 0 and rnd.boolean()) {
                const pi = rnd.uintLessThan(usize, ci);
                if (kids[pi].popup == popup) parent = @intCast(pi);
            }
            if (parent != TL) reach.nested += 1;
            if (popup) reach.popup += 1;
            const mode = rnd.enumValue(Mode);
            var st: wl_server.SurfaceState = .{};
            var c: Child = .{ .x = ax, .y = ay, .w = cw, .h = ch, .popup = popup, .parent = parent, .mode = mode, .u0 = 0, .v0 = 0, .ku = 1, .kv = 1, .bw = cw, .bh = ch };
            switch (mode) {
                .whole => {
                    st.buffer_scale = rnd.intRangeAtMost(i32, 1, 2);
                    c.bw = cw * st.buffer_scale;
                    c.bh = ch * st.buffer_scale;
                    c.ku = @floatFromInt(st.buffer_scale);
                    c.kv = c.ku;
                },
                .viewport, .source_box => {
                    // Buffer pixels at the output's scale, as Chrome draws.
                    const sw: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(cw)) * s));
                    const sh: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(ch)) * s));
                    st.viewport_dst_w = cw;
                    st.viewport_dst_h = ch;
                    c.ku = @as(f32, @floatFromInt(sw)) / @as(f32, @floatFromInt(cw));
                    c.kv = @as(f32, @floatFromInt(sh)) / @as(f32, @floatFromInt(ch));
                    c.bw = sw;
                    c.bh = sh;
                    if (mode == .source_box) {
                        // A box of a larger buffer, from its corner or inside it (24.8 fixed: quarters).
                        const qx = if (rnd.boolean()) 0 else rnd.intRangeAtMost(i32, 1, 40);
                        const qy = if (rnd.boolean()) 0 else rnd.intRangeAtMost(i32, 1, 40);
                        c.u0 = @as(f32, @floatFromInt(qx)) / 4.0;
                        c.v0 = @as(f32, @floatFromInt(qy)) / 4.0;
                        c.bw = sw + @divTrunc(qx + 3, 4) + rnd.intRangeAtMost(i32, 0, sw);
                        c.bh = sh + @divTrunc(qy + 3, 4) + rnd.intRangeAtMost(i32, 0, sh);
                        st.viewport_src = .{ qx * 64, qy * 64, sw * 256, sh * 256 };
                    }
                },
                .source_only => {
                    // No destination: the surface is the source box's size.
                    const qx = rnd.intRangeAtMost(i32, 0, 40);
                    const qy = rnd.intRangeAtMost(i32, 0, 40);
                    c.u0 = @as(f32, @floatFromInt(qx)) / 4.0;
                    c.v0 = @as(f32, @floatFromInt(qy)) / 4.0;
                    c.bw = cw + @divTrunc(qx + 3, 4) + rnd.intRangeAtMost(i32, 0, cw);
                    c.bh = ch + @divTrunc(qy + 3, 4) + rnd.intRangeAtMost(i32, 0, ch);
                    st.viewport_src = .{ qx * 64, qy * 64, cw * 256, ch * 256 };
                },
            }
            if (c.bw > MAXB or c.bh > MAXB) {
                // Too big for the pixel code: draw it whole instead.
                st = .{};
                c = .{ .x = ax, .y = ay, .w = cw, .h = ch, .popup = popup, .parent = parent, .mode = .whole, .u0 = 0, .v0 = 0, .ku = 1, .kv = 1, .bw = cw, .bh = ch };
            }
            kids[ci] = c;
            const idx: u16 = @intCast(ci);
            wl.surfaces[idx] = .{ .used = true, .buf_w = c.bw, .buf_h = c.bh, .current = st };
            const ubw: u32 = @intCast(c.bw);
            for (0..@intCast(c.bh)) |y| for (0..ubw) |x| {
                bufs[idx][y * ubw + x] = 0xFF000000 | (@as(u32, idx) << 21) | (@as(u32, @intCast(y)) << 10) | @as(u32, @intCast(x));
            };
            // The protocol's offsets: a subsurface from its parent surface's
            // corner; a popup from its parent's window geometry (the toplevel's).
            const px: i32 = if (parent == TL) (if (popup) gx else 0) else kids[parent].x;
            const py: i32 = if (parent == TL) (if (popup) gy else 0) else kids[parent].y;
            if (popup) {
                wl.popups[ci] = .{ .used = true, .configured = true, .surface_idx = idx, .parent_surface_idx = parent, .x = ax - px, .y = ay - py };
            } else {
                wl.subsurfaces[ci] = .{ .used = true, .surface_idx = idx, .parent_surface_idx = parent, .x = ax - px, .y = ay - py };
            }
        }
        r.width = OUT;
        r.height = OUT;
        r.list = dl.DrawList.init(&cmds, OUT, OUT, .{ .a = 1 });
        const win: scene_mod.PlacedWindow = .{ .win_id = 1, .x = slot_x, .y = slot_y, .w = gw, .h = gh };
        r.composeWith(wl, pool, &.{win}, s, 0, .{}, null, .{});
        const Ctx = struct {
            bufs: *const [MAXC + 1][]u32,
            wl: *const wl_server.NativeWaylandServer,
            fn lookup(ctx: ?*anyopaque, src: dl.TexSource) ?dl.SoftImage {
                const self: *@This() = @ptrCast(@alignCast(ctx.?));
                const idx = switch (src) {
                    .surface => |i| i,
                    else => return null,
                };
                if (idx > MAXC) return null;
                const sf = self.wl.surfaces[idx];
                const w: u32 = @intCast(sf.buf_w);
                const h: u32 = @intCast(sf.buf_h);
                return .{ .pixels = self.bufs[idx][0 .. w * h], .width = w, .height = h, .stride_px = w, .has_alpha = false };
            }
        };
        var ctx: Ctx = .{ .bufs = &bufs, .wl = wl };
        const target: dl.SoftTarget = .{ .pixels = out_px, .width = OUT, .height = OUT, .stride_px = OUT };
        _ = dl.rasterize(&r.list, &target, .{ .ctx = @ptrCast(&ctx), .lookup = Ctx.lookup }, null);
        // The toplevel surface's corner on the output, logical.
        const ox: f32 = @floatFromInt(slot_x - gx);
        const oy: f32 = @floatFromInt(slot_y - gy);
        for (kids[0..n], 0..) |c, ci| {
            const x0 = (ox + @as(f32, @floatFromInt(c.x))) * s;
            const y0 = (oy + @as(f32, @floatFromInt(c.y))) * s;
            const pw = @as(f32, @floatFromInt(c.w)) * s;
            const ph = @as(f32, @floatFromInt(c.h)) * s;
            if (pw < 3 or ph < 3) continue;
            for (0..8) |_| {
                const qx: u32 = @intFromFloat(@floor(x0 + 1 + rnd.float(f32) * (pw - 2)));
                const qy: u32 = @intFromFloat(@floor(y0 + 1 + rnd.float(f32) * (ph - 2)));
                if (qx >= OUT or qy >= OUT) continue;
                const got = target.at(qx, qy);
                const sid = (got >> 21) & 7;
                // A child is drawn over its toplevel: never the toplevel inside its box.
                try std.testing.expect(sid != TL);
                if (sid != ci) continue; // another child drawn above it
                const bx: f32 = @floatFromInt(got & 0x3FF);
                const by: f32 = @floatFromInt((got >> 10) & 0x7FF);
                // The model: the pixel's centre, logical from the child's corner, to the buffer.
                const dx = (@as(f32, @floatFromInt(qx)) + 0.5) / s - ox - @as(f32, @floatFromInt(c.x));
                const dy = (@as(f32, @floatFromInt(qy)) + 0.5) / s - oy - @as(f32, @floatFromInt(c.y));
                const u = c.u0 + dx * c.ku;
                const v = c.v0 + dy * c.kv;
                if (@abs(bx + 0.5 - u) > 1.01 or @abs(by + 0.5 - v) > 1.01) {
                    std.debug.print("case {d} child {d} {s} popup={} scale {d}: pixel ({d},{d}) shows buffer ({d},{d}), model ({d:.2},{d:.2})\n", .{ case, ci, @tagName(c.mode), c.popup, s, qx, qy, bx, by, u, v });
                    return error.TestUnexpectedResult;
                }
                reach.checked[@intFromEnum(c.mode)] += 1;
            }
        }
    }
    // Reach: every way a surface sizes its buffer was checked, a box of a
    // larger buffer (Chrome's dropdown) most of all, in popups and nested trees.
    for (reach.checked) |k| try std.testing.expect(k > cfg.cases);
    try std.testing.expect(reach.popup > cfg.cases / 4);
    try std.testing.expect(reach.nested > cfg.cases / 4);
}

test "xdg popup placement: slide keeps a fitting menu on the output, flip mirrors it about its anchor, no adjustment keeps the asked box" {
    const wl_server = @import("native/wl_server.zig");
    // Swarm: random anchor rects, sizes, anchors, gravities, offsets and
    // adjustments against random output boxes. SEGEL_POPUP_SEED (or
    // SEGEL_TEST_SEED) replays a failure; SEGEL_POPUP_CASES sets the count.
    const cfg = TestCfg.init("popup-place", "SEGEL_POPUP_SEED", 610, "SEGEL_POPUP_CASES", 12800);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const r = prng.random();
    var reach: struct { slid: usize = 0, flipped: usize = 0, flip_refused: usize = 0, resized: usize = 0 } = .{};
    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        const bw = r.intRangeAtMost(i32, 200, 3000);
        const bh = r.intRangeAtMost(i32, 200, 2000);
        const bounds: wl_server.PopupBox = .{ .x = r.intRangeAtMost(i32, -2000, 500), .y = r.intRangeAtMost(i32, -2000, 500), .w = bw, .h = bh };
        const ps: wl_server.XdgPositioner = .{
            .width = r.intRangeAtMost(i32, 1, bw),
            .height = r.intRangeAtMost(i32, 1, bh),
            .anchor_x = r.intRangeAtMost(i32, -3000, 3000),
            .anchor_y = r.intRangeAtMost(i32, -3000, 3000),
            .anchor_w = r.intRangeAtMost(i32, 0, 400),
            .anchor_h = r.intRangeAtMost(i32, 0, 400),
            .anchor = r.intRangeAtMost(u32, 0, 8),
            .gravity = r.intRangeAtMost(u32, 0, 8),
            .constraint_adjustment = r.intRangeAtMost(u32, 0, 63),
            .offset_x = r.intRangeAtMost(i32, -50, 50),
            .offset_y = r.intRangeAtMost(i32, -50, 50),
        };
        const adj = ps.constraint_adjustment;
        const free = wl_server.placePopup(ps, null);
        const b = wl_server.placePopup(ps, bounds);
        // Without bounds or adjustments the asked box stands.
        var none = ps;
        none.constraint_adjustment = 0;
        try std.testing.expectEqual(free, wl_server.placePopup(none, bounds));
        // Size changes only by resize, and never grows.
        if (adj & 16 == 0) try std.testing.expectEqual(free.w, b.w);
        if (adj & 32 == 0) try std.testing.expectEqual(free.h, b.h);
        try std.testing.expect(b.w <= free.w and b.h <= free.h);
        if (b.w < free.w or b.h < free.h) reach.resized += 1;
        // Slide puts a menu that fits on the output wholly on it.
        if (adj & 1 != 0) try std.testing.expect(b.x >= bounds.x and b.x + b.w <= bounds.x + bounds.w);
        if (adj & 2 != 0) try std.testing.expect(b.y >= bounds.y and b.y + b.h <= bounds.y + bounds.h);
        if (adj & 3 != 0 and adj & 12 == 0 and (b.x != free.x or b.y != free.y)) reach.slid += 1;
        // A box already on the output is never moved.
        const in_x = free.x >= bounds.x and free.x + free.w <= bounds.x + bounds.w;
        const in_y = free.y >= bounds.y and free.y + free.h <= bounds.y + bounds.h;
        if (in_x) try std.testing.expectEqual(free.x, b.x);
        if (in_y) try std.testing.expectEqual(free.y, b.y);
        // Flip alone (x): an overflowing box goes to its mirror image about
        // the anchor rect's centre line, offset kept (xdg-shell flips anchor
        // and gravity only), when that fits (within the 1 px a centred
        // gravity's halving can shift it), and stays put when not.
        if (adj & (1 | 4 | 16) == 4 and !in_x) {
            const mirror = 2 * ps.anchor_x + ps.anchor_w - (free.x - ps.offset_x + free.w) + ps.offset_x;
            if (mirror >= bounds.x + 1 and mirror + free.w <= bounds.x + bounds.w - 1) {
                try std.testing.expect(@abs(b.x - mirror) <= 1);
                reach.flipped += 1;
            } else if (mirror < bounds.x - 1 or mirror + free.w > bounds.x + bounds.w + 1) {
                try std.testing.expectEqual(free.x, b.x);
                reach.flip_refused += 1;
            }
        }
    }
    // Reach: every adjustment acted, and flip both took and refused a mirror.
    try std.testing.expect(reach.slid > cfg.cases / 50);
    try std.testing.expect(reach.flipped > cfg.cases / 200);
    try std.testing.expect(reach.flip_refused > cfg.cases / 200);
    try std.testing.expect(reach.resized > cfg.cases / 50);
    // A menu anchored at the bottom-right corner flips up and left (Chrome's corner case).
    const corner: wl_server.XdgPositioner = .{ .width = 300, .height = 400, .anchor_x = 1590, .anchor_y = 990, .anchor_w = 1, .anchor_h = 1, .anchor = 8, .gravity = 8, .constraint_adjustment = 4 | 8 | 1 | 2 };
    const cb = wl_server.placePopup(corner, .{ .x = 0, .y = 0, .w = 1600, .h = 1000 });
    try std.testing.expectEqual(wl_server.PopupBox{ .x = 1290, .y = 590, .w = 300, .h = 400 }, cb);
}

test "pbt: touchpad corpus — real ChromiumOS touchpad logs on the M1 pad, mutated, leave segel clean" {
    // Oracle for inputs nobody scripted (T622, answer.html section 3c): 60 human
    // evdev logs from ChromiumOS touchpad-tests (palm, thumb, pinch, scroll, swipe,
    // fling, click, tap, drag), rescaled onto the M1 Apple SPI trackpad by
    // test/touch_corpus.bb into .evtrace (SGLEVTR1). Each case replays one log
    // through EvdevManager under a random touchpad Config, either as recorded or
    // after random mutations: time warp, position jitter, a dropped or duplicated
    // SYN_REPORT, reversed slot order inside a frame. The logs come from other
    // pads and stacks, so nothing gates on their gestures; the properties are the
    // ones any touchpad stack owes after real input:
    //   bounded   every pointer/scroll delta is finite and no larger than the
    //             largest gain times the pad's diagonal
    //   released  every button pressed is released once, after all fingers lift
    //   closed    a finger scroll ends in scroll_stop, a hold in hold_end and a
    //             pinch or swipe in gesture_end
    //   reset     a plain one-finger slide afterwards moves the pointer the way
    //             the finger went, and does nothing else
    // check.sh builds the corpus into SEGEL_TOUCH_CORPUS; without it this skips.
    const evdev = @import("input/evdev.zig");
    const dir = sys.getenv("SEGEL_TOUCH_CORPUS") orelse return error.SkipZigTest;
    const cfg = TestCfg.init("touchpad-corpus", "SEGEL_CORPUS_SEED", 0x622, "SEGEL_CORPUS_CASES", 240);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const rnd = prng.random();
    const alloc = std.heap.page_allocator;

    const cap = evdev.EvdevManager.TRACE_CAP;
    const recs = try alloc.alloc(evdev.TraceRecord, cap);
    defer alloc.free(recs);
    const evs = try alloc.alloc(evdev.InputEvent, cap * 2);
    defer alloc.free(evs);
    const tmp = try alloc.alloc(evdev.InputEvent, cap * 2);
    defer alloc.free(tmp);

    // Load every NN.evtrace (written in order by touch_corpus.bb build).
    var traces: [100]struct { start: usize, len: usize, hdr: evdev.TraceHeader } = undefined;
    var n_traces: usize = 0;
    const store = try alloc.alloc(evdev.TraceRecord, 100 * 2600);
    defer alloc.free(store);
    var used: usize = 0;
    while (n_traces < traces.len) : (n_traces += 1) {
        var pbuf: [600]u8 = undefined;
        const path = std.fmt.bufPrint(&pbuf, "{s}/{d:0>2}.evtrace", .{ dir, n_traces }) catch break;
        var hdr: evdev.TraceHeader = .{};
        const n = evdev.EvdevManager.loadTraceFile(path, &hdr, recs) catch break;
        if (used + n > store.len) break;
        @memcpy(store[used .. used + n], recs[0..n]);
        traces[n_traces] = .{ .start = used, .len = n, .hdr = hdr };
        used += n;
    }
    // The corpus is the oracle's input: an empty or short one is a broken check, not a pass.
    try std.testing.expect(n_traces >= 50);

    const S = struct {
        fn isSyn(e: evdev.InputEvent) bool {
            return e.type == evdev.EV_SYN and e.code == 0;
        }
        fn finite(x: f32) bool {
            return std.math.isFinite(x);
        }
        /// Reverse the order of the slot blocks (ABS_MT_SLOT + its ABS events) of the
        /// frame ending at SYN index `end` in buf[0..n.*], then reselect the frame's
        /// last slot so later frames' implicit-slot events keep their meaning; other
        /// events of the frame follow in their order. Grows n by one when it reorders.
        fn reverseSlots(buf: []evdev.InputEvent, n: *usize, scratch: []evdev.InputEvent, begin: usize, end: usize) bool {
            var starts: [32]usize = undefined;
            var ends: [32]usize = undefined;
            var ns: usize = 0;
            var i = begin;
            while (i < end and ns < starts.len) : (i += 1) {
                if (buf[i].type != evdev.EV_ABS or buf[i].code != evdev.ABS_MT_SLOT) continue;
                starts[ns] = i;
                var j = i + 1;
                while (j < end and buf[j].type == evdev.EV_ABS and buf[j].code != evdev.ABS_MT_SLOT) : (j += 1) {}
                ends[ns] = j;
                ns += 1;
            }
            if (ns < 2 or n.* + 1 > buf.len) return false;
            var k_out: usize = 0;
            var k = ns;
            while (k > 0) {
                k -= 1;
                for (buf[starts[k]..ends[k]]) |e| {
                    scratch[k_out] = e;
                    k_out += 1;
                }
            }
            scratch[k_out] = buf[starts[ns - 1]];
            k_out += 1;
            for (0..ns) |b| {
                const lim = if (b + 1 < ns) starts[b + 1] else end;
                for (buf[ends[b]..lim]) |e| {
                    scratch[k_out] = e;
                    k_out += 1;
                }
            }
            std.debug.assert(k_out == end - starts[0] + 1);
            std.mem.copyBackwards(evdev.InputEvent, buf[end + 1 .. n.* + 1], buf[end..n.*]);
            @memcpy(buf[starts[0] .. starts[0] + k_out], scratch[0..k_out]);
            n.* += 1;
            return true;
        }
    };

    var reach = struct {
        mutated: usize = 0,
        warp: usize = 0,
        jitter: usize = 0,
        syn_drop: usize = 0,
        syn_dup: usize = 0,
        slot_rev: usize = 0,
        motion: usize = 0,
        scroll: usize = 0,
        pinch: usize = 0,
        swipe: usize = 0,
        hold: usize = 0,
        button: usize = 0,
    }{};

    var out: [64]evdev.EmittedEvent = undefined;
    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        const ti = case % n_traces;
        const tr = traces[ti];
        var n: usize = tr.len;
        for (store[tr.start .. tr.start + n], 0..) |r, i| evs[i] = r.toInputEvent();

        // Mutations (the first pass over the corpus replays it as recorded).
        if (case >= n_traces) {
            reach.mutated += 1;
            const ops = rnd.intRangeAtMost(u8, 1, 4);
            for (0..ops) |_| switch (rnd.uintLessThan(u8, 5)) {
                0 => { // time warp: every gap scaled by 1/4 .. 4
                    reach.warp += 1;
                    const f: f64 = std.math.pow(f64, 4.0, rnd.float(f64) * 2.0 - 1.0);
                    const t0: f64 = @floatFromInt(evs[0].tv_sec * 1_000_000 + evs[0].tv_usec);
                    for (evs[0..n]) |*e| {
                        const t: f64 = @floatFromInt(e.tv_sec * 1_000_000 + e.tv_usec);
                        const w: i64 = @intFromFloat(t0 + (t - t0) * f);
                        e.tv_sec = @divTrunc(w, 1_000_000);
                        e.tv_usec = @mod(w, 1_000_000);
                    }
                },
                1 => { // position jitter up to ~0.6 mm
                    reach.jitter += 1;
                    const j = rnd.intRangeAtMost(i32, 1, 60);
                    for (evs[0..n]) |*e| if (e.type == evdev.EV_ABS and (e.code == evdev.ABS_MT_POSITION_X or e.code == evdev.ABS_MT_POSITION_Y)) {
                        e.value += rnd.intRangeAtMost(i32, -j, j);
                    };
                },
                2 => { // drop one SYN_REPORT (not the last): two frames merge
                    const at = rnd.uintLessThan(usize, n - 1);
                    var i = at;
                    while (i < n - 1 and !S.isSyn(evs[i])) : (i += 1) {}
                    if (i < n - 1) {
                        reach.syn_drop += 1;
                        std.mem.copyForwards(evdev.InputEvent, evs[i .. n - 1], evs[i + 1 .. n]);
                        n -= 1;
                    }
                },
                3 => { // duplicate one SYN_REPORT: an empty frame
                    if (n + 1 < evs.len) {
                        var i = rnd.uintLessThan(usize, n);
                        while (i < n and !S.isSyn(evs[i])) : (i += 1) {}
                        if (i < n) {
                            reach.syn_dup += 1;
                            std.mem.copyBackwards(evdev.InputEvent, evs[i + 1 .. n + 1], evs[i..n]);
                            n += 1;
                        }
                    }
                },
                else => { // reverse the slot order inside one multi-finger frame
                    var end = rnd.uintLessThan(usize, n);
                    while (end < n and !S.isSyn(evs[end])) : (end += 1) {}
                    if (end < n) {
                        var begin = end;
                        while (begin > 0 and !S.isSyn(evs[begin - 1])) : (begin -= 1) {}
                        if (S.reverseSlots(evs, &n, tmp, begin, end)) reach.slot_rev += 1;
                    }
                },
            };
        }

        const tp_cfg: touchpad.Config = .{
            .tap = rnd.boolean(),
            .tap_button_map = if (rnd.boolean()) .lrm else .lmr,
            .tap_drag = rnd.boolean(),
            .drag_lock = switch (rnd.uintLessThan(u8, 3)) {
                0 => .off,
                1 => .timeout,
                else => .sticky,
            },
            .dwt = true,
            .three_finger_drag = rnd.boolean(),
            .natural_scroll = rnd.boolean(),
            .scroll_speed = 0.2 + rnd.float(f32) * 3.8,
            .scroll_axis_lock = rnd.boolean(),
        };
        const speed = rnd.float(f32);

        var mgr: evdev.EvdevManager = .{};
        defer mgr.deinit();
        var dev: evdev.EvdevDevice = .{
            .kind = .touchpad,
            .cal_x = .{ .min = tr.hdr.cal_x_min, .max = tr.hdr.cal_x_max, .res_per_mm = tr.hdr.cal_x_res },
            .cal_y = .{ .min = tr.hdr.cal_y_min, .max = tr.hdr.cal_y_max, .res_per_mm = tr.hdr.cal_y_res },
            .cal_major_res = tr.hdr.cal_major_res,
            .cal_minor_res = tr.hdr.cal_minor_res,
        };
        dev.tp.width_mm = dev.cal_x.spanMm();
        dev.tp.height_mm = dev.cal_y.spanMm();
        const tp = mgr.addVirtualDevice(dev, "virtual:corpus").?;

        // Largest gain (accel-gain's 30 px/mm times its 2.2 speed cap; scroll-gain's
        // 23.8 px/mm times the top scroll speed, 4) over the pad's diagonal.
        const diag_mm = std.math.hypot(dev.tp.width_mm, dev.tp.height_mm);
        const bound: f32 = @max(30.0 * 2.2, 23.8 * 4.0) * diag_mm;

        var held: [16]u32 = undefined;
        var n_held: usize = 0;
        var scrolling = false;
        var holding = false;
        var gesturing = false;
        const Check = struct {
            fn one(ev: evdev.EmittedEvent, b: f32, hd: *[16]u32, nh: *usize, sc: *bool, ho: *bool, ge: *bool, r: anytype) !void {
                switch (ev) {
                    .pointer_motion => |m| {
                        r.motion += 1;
                        try std.testing.expect(S.finite(m.dx) and S.finite(m.dy) and @abs(m.dx) <= b and @abs(m.dy) <= b);
                    },
                    .scroll => |s| {
                        r.scroll += 1;
                        try std.testing.expect(S.finite(s.dx) and S.finite(s.dy) and @abs(s.dx) <= b and @abs(s.dy) <= b);
                        if (s.source == .finger and (s.dx != 0 or s.dy != 0)) sc.* = true;
                    },
                    .scroll_stop => sc.* = false,
                    .hold_begin => {
                        r.hold += 1;
                        ho.* = true;
                    },
                    .hold_end => ho.* = false,
                    .pinch => |p| {
                        r.pinch += 1;
                        try std.testing.expect(S.finite(p.scale_delta) and p.scale_delta > 0 and S.finite(p.dx_mm) and S.finite(p.dy_mm) and S.finite(p.rotation_deg));
                        ge.* = true;
                    },
                    .swipe => |s| {
                        r.swipe += 1;
                        try std.testing.expect(S.finite(s.dx_mm) and S.finite(s.dy_mm));
                        ge.* = true;
                    },
                    .gesture_end => ge.* = false,
                    .pointer_button => |pb| {
                        r.button += 1;
                        const i = std.mem.indexOfScalar(u32, hd[0..nh.*], pb.button);
                        if (pb.pressed) {
                            // No double press of a held button.
                            try std.testing.expect(i == null);
                            hd[nh.*] = pb.button;
                            nh.* += 1;
                        } else {
                            // No release of a button that is not down.
                            const at = i orelse return error.ReleaseWithoutPress;
                            hd[at] = hd[nh.* - 1];
                            nh.* -= 1;
                        }
                    },
                    else => {},
                }
            }
        };

        var t_end: i64 = 0;
        for (evs[0..n]) |ie| {
            const now = ie.timeMs();
            const nd = mgr.tickDeadlines(now, &out);
            for (out[0..nd]) |ev| try Check.one(ev, bound, &held, &n_held, &scrolling, &holding, &gesturing, &reach);
            const k = mgr.feedDeviceEvents(tp, &[1]evdev.InputEvent{ie}, tp_cfg, speed, tp_cfg.natural_scroll, &out);
            for (out[0..k]) |ev| try Check.one(ev, bound, &held, &n_held, &scrolling, &holding, &gesturing, &reach);
            t_end = @max(t_end, now);
        }
        // Every finger and button is up (touch_corpus.bb ends each trace so); let timers run out.
        for ([_]i64{ 50, 400, 1500, 5000 }) |dt| {
            const nd = mgr.tickDeadlines(t_end + dt, &out);
            for (out[0..nd]) |ev| try Check.one(ev, bound, &held, &n_held, &scrolling, &holding, &gesturing, &reach);
        }
        if (n_held != 0) {
            std.debug.print("corpus trace {d}: buttons still down: {any}\n", .{ ti, held[0..n_held] });
            return error.ButtonStuckDown;
        }
        if (scrolling) return error.ScrollNeverStopped;
        if (holding) return error.HoldNeverEnded;
        if (gesturing) return error.GestureNeverEnded;

        // reset: one finger slides 20 mm right (or left) in the pad's middle.
        const dir_x: i32 = if (rnd.boolean()) 1 else -1;
        const t0 = t_end + 6000;
        const cx = @divTrunc(dev.cal_x.min + dev.cal_x.max, 2);
        const cy = @divTrunc(dev.cal_y.min + dev.cal_y.max, 2);
        var sum_dx: f32 = 0;
        var sum_dy: f32 = 0;
        for (0..22) |i| {
            const t = t0 + @as(i64, @intCast(i)) * 10;
            const sec = @divTrunc(t, 1000);
            const usec = @mod(t, 1000) * 1000;
            const lift = i == 21;
            const x = cx + dir_x * @as(i32, @intCast(@min(i, 20))) * 95;
            var raw: [9]evdev.InputEvent = undefined;
            var m: usize = 0;
            raw[m] = .{ .tv_sec = sec, .tv_usec = usec, .type = evdev.EV_ABS, .code = evdev.ABS_MT_SLOT, .value = 0 };
            m += 1;
            raw[m] = .{ .tv_sec = sec, .tv_usec = usec, .type = evdev.EV_ABS, .code = evdev.ABS_MT_TRACKING_ID, .value = if (lift) -1 else 9000 };
            m += 1;
            if (!lift) {
                raw[m] = .{ .tv_sec = sec, .tv_usec = usec, .type = evdev.EV_ABS, .code = evdev.ABS_MT_POSITION_X, .value = x };
                m += 1;
                raw[m] = .{ .tv_sec = sec, .tv_usec = usec, .type = evdev.EV_ABS, .code = evdev.ABS_MT_POSITION_Y, .value = cy };
                m += 1;
                raw[m] = .{ .tv_sec = sec, .tv_usec = usec, .type = evdev.EV_ABS, .code = evdev.ABS_MT_TOUCH_MAJOR, .value = 700 };
                m += 1;
                raw[m] = .{ .tv_sec = sec, .tv_usec = usec, .type = evdev.EV_ABS, .code = evdev.ABS_MT_TOUCH_MINOR, .value = 600 };
                m += 1;
            }
            raw[m] = .{ .tv_sec = sec, .tv_usec = usec, .type = evdev.EV_KEY, .code = evdev.BTN_TOUCH, .value = if (lift) 0 else 1 };
            m += 1;
            raw[m] = .{ .tv_sec = sec, .tv_usec = usec, .type = evdev.EV_KEY, .code = evdev.BTN_TOOL_FINGER, .value = if (lift) 0 else 1 };
            m += 1;
            raw[m] = .{ .tv_sec = sec, .tv_usec = usec, .type = evdev.EV_SYN, .code = 0, .value = 0 };
            m += 1;
            const nd = mgr.tickDeadlines(t, &out);
            const k = mgr.feedDeviceEvents(tp, raw[0..m], tp_cfg, speed, tp_cfg.natural_scroll, out[nd..]);
            for (out[0 .. nd + k]) |ev| switch (ev) {
                .pointer_motion => |mo| {
                    sum_dx += mo.dx;
                    sum_dy += mo.dy;
                },
                else => {
                    std.debug.print("corpus trace {d}: a plain slide afterwards emitted {any}\n", .{ ti, ev });
                    return error.StateLeakedPastLift;
                },
            };
        }
        // The pointer went the finger's way, mostly sideways.
        if (!(sum_dx * @as(f32, @floatFromInt(dir_x)) > 20.0 and @abs(sum_dy) < @abs(sum_dx) * 0.25)) {
            std.debug.print("corpus trace {d}: slide {d} moved ({d:.1},{d:.1})\n", .{ ti, dir_x, sum_dx, sum_dy });
            return error.SlideAfterLiftWrong;
        }
    }
    // Reach: the corpus exercised every output kind and every mutation.
    if (sys.getenv("SEGEL_CORPUS_REPORT") != null) std.debug.print("touchpad corpus reach: {any}\n", .{reach});
    try std.testing.expect(reach.motion > 0 and reach.scroll > 0 and reach.pinch > 0 and reach.swipe > 0 and reach.hold > 0 and reach.button > 0);
    try std.testing.expect(reach.warp > 0 and reach.jitter > 0 and reach.syn_drop > 0 and reach.syn_dup > 0 and reach.slot_rev > 0);
}

const WlSockReach = struct { reused_dead: usize = 0, skipped_live: usize = 0, skipped_locked: usize = 0, exhausted: usize = 0, second_claims: usize = 0, preferred_taken: usize = 0, preferred_busy: usize = 0, preferred_bogus: usize = 0, records_kept: usize = 0, records_refused: usize = 0 };

test "wayland-N claim: dead sockets and stale locks are reused, live or locked names never taken (real fs PBT)" {
    // Regression: killed test segels left 61 dead wayland-N sockets in
    // /run/user/1000 and the session segel exited NoFreeSocket. Each case fills
    // a scratch runtime dir with real sockets and flocks and checks claim
    // against the model: the lowest name that is neither locked nor accepting.
    const linux = std.os.linux;
    const ws = @import("native/wayland_socket.zig");
    const cfg = TestCfg.init("wl-socket-claim", "SEGEL_WLSOCK_SEED", 0x5ec7, "SEGEL_WLSOCK_CASES", 40);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const rnd = prng.random();
    const State = enum { absent, dead_socket, dead_lock, dead_both, live_unlocked, locked, locked_live };
    const free_states = [_]State{ .absent, .dead_socket, .dead_lock, .dead_both };
    const busy_states = [_]State{ .live_unlocked, .locked, .locked_live };
    const P = struct {
        fn at(buf: *[108]u8, dir: []const u8, n: u32, lock: bool) [*:0]const u8 {
            buf.* = @splat(0);
            _ = std.fmt.bufPrint(buf[0..107], "{s}/wayland-{d}{s}", .{ dir, n, if (lock) ".lock" else "" }) catch unreachable;
            return @ptrCast(buf);
        }
        fn bound(path: [*:0]const u8, live: bool) !i32 {
            const fd: i32 = @intCast(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0));
            var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
            const s = std.mem.span(path);
            @memcpy(addr.path[0..s.len], s);
            try std.testing.expectEqual(@as(usize, 0), linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un)));
            if (!live) {
                _ = linux.close(fd); // the socket file stays, nobody accepts: a dead socket
                return -1;
            }
            try std.testing.expectEqual(@as(usize, 0), linux.listen(fd, 64));
            return fd;
        }
        fn lockFile(path: [*:0]const u8, hold: bool) i32 {
            const fd: i32 = @intCast(linux.open(path, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, 0o600));
            if (!hold) {
                _ = linux.close(fd);
                return -1;
            }
            _ = linux.flock(fd, ws.LOCK_EX);
            return fd;
        }
        fn exists(path: [*:0]const u8) bool {
            return linux.access(path, 0) == 0;
        }
        fn lockedByOther(path: [*:0]const u8) bool {
            const fd: i32 = @intCast(linux.open(path, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0));
            defer _ = linux.close(fd);
            return linux.errno(linux.flock(fd, ws.LOCK_EX | ws.LOCK_NB)) != .SUCCESS;
        }
        fn accepts(path: [*:0]const u8) bool {
            const fd: i32 = @intCast(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0));
            defer _ = linux.close(fd);
            var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
            const s = std.mem.span(path);
            @memcpy(addr.path[0..s.len], s);
            return linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un)) == 0;
        }
    };

    var dir_buf: [64]u8 = @splat(0);
    const dir = try std.fmt.bufPrint(dir_buf[0..63], "/tmp/segel-wlsock-{d}", .{linux.getpid()});
    _ = linux.mkdir(@ptrCast(&dir_buf), 0o700);
    defer _ = linux.rmdir(@ptrCast(&dir_buf));
    var pb: [108]u8 = undefined;
    var lb: [108]u8 = undefined;
    var reach = WlSockReach{};

    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        var states: [ws.limit]State = @splat(.absent);
        var sock_fds: [ws.limit]i32 = @splat(-1);
        var lock_fds: [ws.limit]i32 = @splat(-1);
        defer for (ws.first..ws.limit) |i| {
            const n: u32 = @intCast(i);
            if (sock_fds[i] >= 0) _ = linux.close(sock_fds[i]);
            if (lock_fds[i] >= 0) _ = linux.close(lock_fds[i]);
            _ = linux.unlink(P.at(&pb, dir, n, false));
            _ = linux.unlink(P.at(&lb, dir, n, true));
        };
        const busy_pct = ([_]u32{ 0, 30, 90, 100 })[rnd.uintLessThan(usize, 4)];
        var expected: ?u32 = null;
        for (ws.first..ws.limit) |i| {
            const n: u32 = @intCast(i);
            const st = if (rnd.uintLessThan(u32, 100) < busy_pct) busy_states[rnd.uintLessThan(usize, busy_states.len)] else free_states[rnd.uintLessThan(usize, free_states.len)];
            states[i] = st;
            const sp = P.at(&pb, dir, n, false);
            const lp = P.at(&lb, dir, n, true);
            switch (st) {
                .absent => {},
                .dead_socket => _ = try P.bound(sp, false),
                .dead_lock => _ = P.lockFile(lp, false),
                .dead_both => {
                    _ = try P.bound(sp, false);
                    _ = P.lockFile(lp, false);
                },
                .live_unlocked => sock_fds[i] = try P.bound(sp, true),
                .locked => lock_fds[i] = P.lockFile(lp, true),
                .locked_live => {
                    sock_fds[i] = try P.bound(sp, true);
                    lock_fds[i] = P.lockFile(lp, true);
                },
            }
            if (expected == null and std.mem.indexOfScalar(State, &free_states, st) != null) expected = n;
        }

        // A restarted segel asks for its predecessor's name: it gets that name while it
        // is free, else the same name a fresh claim would.
        var pref_buf: [16]u8 = undefined;
        const pref_n = rnd.intRangeLessThan(u32, ws.first, ws.limit);
        const pick = rnd.uintLessThan(u32, 3);
        const pref: ?[]const u8 = switch (pick) {
            0 => null,
            1 => try std.fmt.bufPrint(&pref_buf, "wayland-{d}", .{pref_n}),
            else => ([_][]const u8{ "wayland-", "wayland-x", "wayland-999", "../wayland-1" })[rnd.uintLessThan(usize, 4)],
        };
        const pref_valid = pick == 1;
        const pref_free = pref_valid and std.mem.indexOfScalar(State, &free_states, states[pref_n]) != null;
        if (pref_free) expected = pref_n;
        if (pref != null) {
            if (!pref_valid) reach.preferred_bogus += 1 else if (pref_free) reach.preferred_taken += 1 else reach.preferred_busy += 1;
        }

        const want = expected orelse {
            try std.testing.expectError(error.NoFreeSocket, ws.claimPreferring(dir, pref));
            reach.exhausted += 1;
            continue;
        };
        var c = try ws.claimPreferring(dir, pref);
        defer c.release();
        try std.testing.expectEqual(want, c.n);
        var name_buf: [16]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&name_buf, "wayland-{d}", .{want}), c.name());
        try std.testing.expectEqualStrings(std.mem.span(P.at(&pb, dir, want, false)), c.path());
        // The dead socket is gone so bind can take the name, and the lock is ours.
        try std.testing.expect(!P.exists(P.at(&pb, dir, want, false)));
        try std.testing.expect(P.lockedByOther(P.at(&lb, dir, want, true)));
        if (states[want] == .dead_socket or states[want] == .dead_both) reach.reused_dead += 1;
        for (ws.first..want) |i| switch (states[i]) {
            .live_unlocked => reach.skipped_live += 1,
            .locked, .locked_live => reach.skipped_locked += 1,
            else => {},
        };
        // No live display was touched.
        for (ws.first..ws.limit) |i| if (sock_fds[i] >= 0) try std.testing.expect(P.accepts(P.at(&pb, dir, @intCast(i), false)));

        // A second segel while the first holds its name gets the lowest other free one.
        var next: ?u32 = null;
        for (ws.first..ws.limit) |i| if (i != want and std.mem.indexOfScalar(State, &free_states, states[i]) != null) {
            next = @intCast(i);
            break;
        };
        if (next) |nx| {
            var c2 = try ws.claim(dir);
            try std.testing.expectEqual(nx, c2.n);
            c2.release();
            reach.second_claims += 1;
        } else try std.testing.expectError(error.NoFreeSocket, ws.claim(dir));

        // Release leaves nothing behind, and the name is claimable again.
        c.release();
        try std.testing.expect(!P.exists(P.at(&pb, dir, want, false)));
        try std.testing.expect(!P.exists(P.at(&lb, dir, want, true)));
        var again = try ws.claimPreferring(dir, pref);
        try std.testing.expectEqual(want, again.n);
        again.release();
    }

    // The record a segel leaves for its successor reads back only as a bare name.
    for (0..cfg.cases) |_| {
        var name_buf: [40]u8 = undefined;
        const n = rnd.uintLessThan(usize, name_buf.len);
        const alphabet = "wayland-0123456789_./ \n";
        for (name_buf[0..n]) |*ch| ch.* = alphabet[rnd.uintLessThan(usize, alphabet.len)];
        const name = std.mem.trimEnd(u8, name_buf[0..n], "\n");
        ws.record(dir, "test", name_buf[0..n]);
        var out: [64]u8 = undefined;
        const bare = name.len > 0 and for (name) |ch| {
            if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.')) break false;
        } else true;
        if (ws.recorded(dir, "test", &out)) |got| {
            try std.testing.expect(bare);
            try std.testing.expectEqualStrings(name, got);
            reach.records_kept += 1;
        } else {
            try std.testing.expect(!bare);
            reach.records_refused += 1;
        }
    }
    {
        var pb2: [108]u8 = @splat(0);
        _ = std.fmt.bufPrint(pb2[0..107], "{s}/segel-test.display", .{dir}) catch unreachable;
        _ = linux.unlink(@ptrCast(&pb2));
    }
    try std.testing.expect(reach.reused_dead > 0);
    try std.testing.expect(reach.skipped_live > 0);
    try std.testing.expect(reach.skipped_locked > 0);
    try std.testing.expect(reach.exhausted > 0);
    try std.testing.expect(reach.second_claims > 0);
    try std.testing.expect(reach.preferred_taken > 0);
    try std.testing.expect(reach.preferred_busy > 0);
    try std.testing.expect(reach.preferred_bogus > 0);
    try std.testing.expect(reach.records_kept > 0);
    try std.testing.expect(reach.records_refused > 0);
}

test "property: an attached SGTG v2 surface stays on its own window, at its latest size, while other apps' windows open, retitle and close (T733)" {
    // Promise: a Kaj pane keeps showing its program's surface through resizes,
    // whatever other windows do; no other window ever shows it. Oracle (model):
    // which window each surface belongs to, and the size last published on it.
    // Wayland ids are per connection, so other processes' windows here reuse
    // the panes' wl_surface ids, as a second Kaj's or Chrome's do.
    const linux = std.os.linux;
    const sgtg2 = @import("sgtg2");
    const sgtg2_pool = @import("render/sgtg2_pool.zig");
    const cfg = TestCfg.init("sgtg2-bind", "SEGEL_SGTG2_BIND_SEED", 0x733, "SEGEL_SGTG2_BIND_CASES", 200);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const rnd = prng.random();
    const gpa = std.testing.allocator;
    const pool = try gpa.create(sgtg2_pool.Sgtg2Pool);
    defer gpa.destroy(pool);
    const me: u32 = @intCast(linux.getpid());
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/segel-sgtg2-bind-{d}.sock", .{me});

    const PANES = 3;
    const WINS = 7; // the panes' windows, then other processes'
    var slab_fds: [PANES]i32 = undefined;
    var wakes: [PANES]i32 = undefined;
    var slabs: [PANES]*sgtg2.Sgtg2Slab = undefined;
    for (0..PANES) |i| {
        slab_fds[i] = try sgtg2.createSealedMemfd("bind-slab", @sizeOf(sgtg2.Sgtg2Slab));
        wakes[i] = try sgtg2.createWakeEventfd();
        slabs[i] = try sgtg2.mmapSlabReadWrite(slab_fds[i]);
    }
    defer for (0..PANES) |i| {
        sgtg2.munmapSlab(slabs[i]);
        _ = linux.close(slab_fds[i]);
        _ = linux.close(wakes[i]);
    };

    // TAG is null for a window that set none: only its surface id binds it.
    const Win = struct {
        id: u64 = 0,
        key: u64 = 0,
        tag: ?[]const u8 = null,
        title: []const u8 = "",
        fn bind(w: @This(), p: *sgtg2_pool.Sgtg2Pool) void {
            if (w.id == 0) return;
            p.bindWindow(w.id, w.key, w.tag orelse "");
            p.bindWindow(w.id, w.key, w.title);
        }
    };
    const tags = [PANES][]const u8{ "kaj-pane-1", "kaj-pane-2", "kaj-pane-3" };
    // Includes a live pane's tag: a browser tab titled "kaj-pane-1" from another
    // PID must not hijack a Kaj pane's SGTG v2 surface.
    const titles = [_][]const u8{ "", "tern", "kaj-pane-", "kaj-pane-1", "kaj-pane-1048576", "\u{e5}\u{e4}\u{f6}" };
    const other_pids = [_]u32{ 0, 1, me - 1, me + 1 }; // 0: the kernel gave none
    const sizes = [_]u16{ 1, 2, 39, 80, 208, sgtg2.MAX_CELLS / 80 };
    const Op = enum { open_pane, open_other, retitle, close, attach, detach, resize };
    var reach: struct { stolen_id: usize = 0, stolen_title: usize = 0, resized: usize = 0, by_id: usize = 0, late_window: usize = 0 } = .{};
    var next_id: u64 = 1;
    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        pool.* = .{};
        pool.initAtPath(path, null, null);
        defer pool.deinit();
        const sock: i32 = @intCast(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0));
        defer _ = linux.close(sock);
        var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
        @memcpy(addr.path[0..path.len], path);
        try std.testing.expectEqual(@as(usize, 0), linux.connect(sock, @ptrCast(&addr), @sizeOf(linux.sockaddr.un)));
        var writers: [PANES]sgtg2.SlabWriter = undefined;
        for (&writers, slabs, 1..) |*w, s, sid| w.* = sgtg2.SlabWriter.init(s, sid);
        var wins: [WINS]Win = @splat(.{});
        var attached: [PANES]bool = @splat(false);
        var size: [PANES]?[2]u16 = @splat(null);
        const tagged = rnd.boolean();
        // Swarm: each case draws its ops' weights, some of them 0.
        var weights: [std.enums.values(Op).len]u32 = undefined;
        for (&weights) |*w| w.* = if (rnd.uintLessThan(u8, 4) == 0) 0 else rnd.intRangeAtMost(u32, 1, 10);
        weights[@intFromEnum(Op.open_pane)] |= 1;
        weights[@intFromEnum(Op.attach)] |= 1;
        const steps = ([_]usize{ 4, 20, 100 })[rnd.uintLessThan(usize, 3)];
        for (0..steps) |_| {
            const k = rnd.uintLessThan(usize, PANES);
            const any = rnd.uintLessThan(usize, WINS);
            switch (@as(Op, @enumFromInt(rnd.weightedIndex(u32, &weights)))) {
                .open_pane => if (wins[k].id == 0) {
                    if (attached[k]) reach.late_window += 1;
                    wins[k] = .{ .id = next_id, .key = sgtg2_pool.surfaceKey(me, @intCast(11 + k)), .tag = if (tagged) tags[k] else null, .title = titles[rnd.uintLessThan(usize, titles.len)] };
                    next_id += 1;
                    wins[k].bind(pool);
                },
                .open_other => {
                    const o = rnd.intRangeLessThan(usize, PANES, WINS);
                    if (wins[o].id == 0) {
                        const obj = rnd.uintLessThan(usize, PANES);
                        if (attached[obj] and wins[obj].id != 0) reach.stolen_id += 1;
                        wins[o] = .{ .id = next_id, .key = sgtg2_pool.surfaceKey(other_pids[rnd.uintLessThan(usize, other_pids.len)], @intCast(11 + obj)), .title = titles[rnd.uintLessThan(usize, titles.len)] };
                        next_id += 1;
                        wins[o].bind(pool);
                    }
                },
                .retitle => {
                    wins[any].title = titles[rnd.uintLessThan(usize, titles.len)];
                    if (any >= PANES and std.mem.eql(u8, wins[any].title, tags[0]) and attached[0] and wins[0].id != 0) reach.stolen_title += 1;
                    wins[any].bind(pool);
                },
                .close => {
                    if (wins[any].id != 0) pool.removeWindow(wins[any].id);
                    wins[any] = .{};
                },
                .attach => { // again, too: Kaj re-attaches a pane when its window maps
                    var p: sgtg2.AttachSurfacePayload = .{ .surface_id = k + 1, .wl_surface_id = @intCast(11 + k) };
                    @memcpy(p.tag[0..tags[k].len], tags[k]);
                    try sgtg2.sendMsgWithFds(sock, .{ .opcode = @intFromEnum(sgtg2.KajOp.attach_surface) }, std.mem.asBytes(&p), &.{ slab_fds[k], wakes[k] });
                    attached[k] = true;
                },
                .detach => {
                    const p: sgtg2.DetachSurfacePayload = .{ .surface_id = k + 1 };
                    try sgtg2.sendMsgWithFds(sock, .{ .opcode = @intFromEnum(sgtg2.KajOp.detach_surface) }, std.mem.asBytes(&p), &.{});
                    attached[k] = false;
                },
                .resize => {
                    const rows = sizes[rnd.uintLessThan(usize, sizes.len)];
                    const cols: u16 = @min(sizes[rnd.uintLessThan(usize, sizes.len)], sgtg2.MAX_CELLS / rows);
                    const slot = writers[k].beginFrame();
                    slot.meta.rows = rows;
                    slot.meta.cols = cols;
                    slot.meta.flags = sgtg2.FLAG_READY | sgtg2.FLAG_FULL_DAMAGE;
                    _ = writers[k].commitFrame();
                    sgtg2.signalWake(wakes[k]);
                    if (attached[k] and wins[k].id != 0 and size[k] != null) reach.resized += 1;
                    size[k] = .{ rows, cols };
                },
            }
            // The compositor's step: a new or unbound surface looks at every window.
            _ = pool.step();
            if (pool.takeTopologyChanged() or pool.hasUnboundSurface()) for (wins) |w| w.bind(pool);

            for (wins, 0..) |w, i| {
                if (w.id == 0) continue;
                const got = pool.snapshotFor(w.id);
                if (i < PANES and attached[i] and size[i] != null) {
                    const g = got orelse return error.PaneLostItsSurface;
                    try std.testing.expectEqual(@as(u64, i + 1), g.surface_id);
                    try std.testing.expectEqual(size[i].?, [2]u16{ g.res.meta.rows, g.res.meta.cols });
                    if (!tagged) reach.by_id += 1;
                } else if (got != null) return error.WindowShowsAnothersSurface;
            }
        }
    }
    // Reach: another process's window reused a live pane's id, a live pane
    // resized, an untagged pane bound by id, a window came after its surface.
    try std.testing.expect(reach.stolen_id > cfg.cases / 4);
    try std.testing.expect(reach.stolen_title > cfg.cases / 10);
    try std.testing.expect(reach.resized > cfg.cases / 4);
    try std.testing.expect(reach.by_id > cfg.cases / 4);
    try std.testing.expect(reach.late_window > cfg.cases / 20);
}

test "virtual keyboard keymaps: every key a wtype-style keymap names reads back as its keysym, and typed characters as their own codepoint" {
    const xkb_text = @import("native/xkb_text.zig");
    const cfg = TestCfg.init("xkb-text", "SEGEL_XKB_TEXT_SEED", 0x714, "SEGEL_XKB_TEXT_CASES", 200);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const rnd = prng.random();
    // Reach: named keysyms, single ASCII characters, U<hex> ones (Latin-1 and beyond the BMP too), keymaps of 1 and of 100+ keys.
    var reach_named: usize = 0;
    var reach_char: usize = 0;
    var reach_unicode: usize = 0;
    var reach_latin1: usize = 0;
    var reach_astral: usize = 0;
    var reach_big: usize = 0;
    var buf: [64 * 1024]u8 = undefined;
    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        // Swarm: per case, the key count and how much whitespace the writer puts between tokens.
        const n = ([_]usize{ 1, 3, 30, 200 })[rnd.uintLessThan(usize, 4)];
        const ws = ([_][]const u8{ "", " ", "\n\t " })[rnd.uintLessThan(usize, 3)];
        var want: [256]u32 = @splat(0);
        var cps: [256]u32 = @splat(0);
        var w = std.Io.Writer.fixed(&buf);
        try w.print("xkb_keymap {{\nxkb_keycodes \"(unnamed)\" {{\nminimum = 8;\nmaximum = {d};\n", .{n + 9});
        for (0..n) |i| try w.print("<K{d}>{s}={s}{d};\n", .{ i + 1, ws, ws, i + 9 });
        try w.print("}};\nxkb_types \"(unnamed)\" {{ include \"complete\" }};\nxkb_compat \"(unnamed)\" {{ include \"complete\" }};\nxkb_symbols \"(unnamed)\" {{\n", .{});
        for (0..n) |i| {
            const code = i + 9;
            switch (rnd.uintLessThan(u8, 3)) {
                0 => {
                    const e = xkb_text.named[rnd.uintLessThan(usize, xkb_text.named.len)];
                    want[code] = e[1];
                    try w.print("key <K{d}>{s}{{{s}[{s}{s}{s}]{s}}};\n", .{ i + 1, ws, ws, ws, e[0], ws, ws });
                    reach_named += 1;
                },
                1 => {
                    // xkb names only letters and digits by themselves (`[` is bracketleft).
                    const alnum = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
                    const ch: u8 = alnum[rnd.uintLessThan(usize, alnum.len)];
                    want[code] = ch;
                    cps[code] = ch;
                    try w.print("key <K{d}> {{[{c}]}};\n", .{ i + 1, ch });
                    reach_char += 1;
                },
                else => {
                    // X11 gives ASCII and Latin-1 characters their own code as keysym, the rest 0x1000000 + theirs.
                    const range = ([_][2]u32{ .{ 0x20, 0x7e }, .{ 0xa0, 0xff }, .{ 0x100, 0x2fff }, .{ 0x1f300, 0x1faff } })[rnd.uintLessThan(usize, 4)];
                    const cp = rnd.intRangeAtMost(u32, range[0], range[1]);
                    cps[code] = cp;
                    want[code] = if (cp < 0x100) cp else 0x1000000 + cp;
                    if (cp >= 0xa0 and cp < 0x100) reach_latin1 += 1;
                    if (cp > 0xffff) reach_astral += 1;
                    try w.print("key <K{d}> {{[U{X:0>4}]}};\n", .{ i + 1, cp });
                    reach_unicode += 1;
                },
            }
        }
        try w.print("}};\n}};\n", .{});
        if (n >= 100) reach_big += 1;
        const got = xkb_text.parse(w.buffered());
        for (0..256) |code| {
            try std.testing.expectEqual(want[code], got[code]);
            if (cps[code] != 0) try std.testing.expectEqual(cps[code], xkb_text.codepointOf(got[code]));
        }
    }
    try std.testing.expect(reach_named > 0 and reach_char > 0 and reach_unicode > 0 and reach_latin1 > 0 and reach_astral > 0 and reach_big > 0);
}

test "wl_buffer: each attached buffer is released once, and a reused id never stands for the buffer it named before" {
    const cfg = TestCfg.init("buffer-release", "SEGEL_BUFFER_RELEASE_SEED", 0x719, "SEGEL_BUFFER_RELEASE_CASES", 150);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const rnd = prng.random();
    // A buffer is known by its width: every one a client makes has its own.
    const Buf = struct { live: bool = false, w: i32 = 0, dmabuf: bool = false };
    const Surf = struct { pending: ?i32 = null, shown: i32 = 0, held: i32 = 0 };
    const buf_id0: u32 = 50;
    var reach_reused: usize = 0;
    var reach_bare: usize = 0;
    var reach_bare_reused: usize = 0;
    var reach_held: usize = 0;
    var reach_destroyed_pending: usize = 0;
    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        var t = try WlT.init();
        defer t.deinit();
        const k = try t.connect();
        t.bind(k, WlT.wl_server.GlobalId.compositor, "wl_compositor", 6, 3);
        try shmSolid(&t, k, 40, 49, 1000, 1, 0xff00ff00); // pool 41
        t.req(k, 3, 0, &.{10});
        t.req(k, 3, 0, &.{11});
        t.step();
        var msgs: [128]WlT.Msg = undefined;
        _ = t.drain(k, &msgs);
        var bufs: [4]Buf = @splat(.{});
        var surfs: [2]Surf = @splat(.{});
        var last_shown_id: [2]?usize = @splat(null);
        var next_w: i32 = 1;
        // Swarm: per case, how often each command comes, how many ids there are and how many commands.
        var weight: [5]u32 = undefined;
        for (&weight) |*x| x.* = ([_]u32{ 0, 1, 3, 9 })[rnd.uintLessThan(usize, 4)];
        weight[0] += 1;
        const n_ids = 1 + rnd.uintLessThan(usize, bufs.len);
        for (0..([_]usize{ 5, 40, 300 })[rnd.uintLessThan(usize, 3)]) |_| {
            const si = rnd.uintLessThan(usize, 2);
            const bi = rnd.uintLessThan(usize, n_ids);
            const sid: u32 = 10 + @as(u32, @intCast(si));
            const bid: u32 = buf_id0 + @as(u32, @intCast(bi));
            const s = &surfs[si];
            const b = &bufs[bi];
            var want: [4]usize = @splat(0); // releases by id
            const release = struct {
                fn f(all: []const Buf, out: *[4]usize, w: i32) void {
                    if (w != 0) for (all, 0..) |x, i| if (x.live and x.w == w) {
                        out[i] += 1;
                    };
                }
            }.f;
            switch (rnd.weightedIndex(u32, &weight)) {
                0 => if (!b.live) { // create_buffer
                    if (b.w != 0) reach_reused += 1;
                    b.* = .{ .live = true, .w = next_w, .dmabuf = rnd.boolean() };
                    next_w += 1;
                    t.req(k, 41, 0, &.{ bid, 0, @intCast(b.w), 1, 4000, 0 });
                    t.step();
                    // A dmabuf needs a GPU to make: its lifetime is all that matters here.
                    if (b.dmabuf) for (&t.srv.buffers) |*x| if (x.used and x.width == b.w) {
                        x.kind = .dmabuf;
                    };
                },
                1 => { // attach (sometimes nothing, which hides the surface)
                    const none = !b.live or rnd.uintLessThan(u8, 8) == 0;
                    s.pending = if (none) 0 else b.w;
                    t.req(k, sid, 1, &.{ if (none) 0 else bid, 0, 0 });
                },
                2 => { // commit, damaged or not
                    if (rnd.boolean()) t.req(k, sid, 2, &.{ 0, 0, 1, 1 });
                    t.req(k, sid, 6, &.{});
                    if (s.pending) |w| {
                        if (s.held != w) release(&bufs, &want, s.held);
                        s.held = 0;
                        s.shown = w;
                        for (bufs, 0..) |x, i| if (x.live and x.w == w) {
                            last_shown_id[si] = i;
                            if (x.dmabuf) {
                                s.held = w;
                                reach_held += 1;
                            } else release(&bufs, &want, w);
                        };
                    } else if (s.shown != 0) {
                        reach_bare += 1;
                        if (last_shown_id[si]) |i| if (bufs[i].live and bufs[i].w != s.shown) {
                            reach_bare_reused += 1;
                        };
                    }
                    s.pending = null;
                },
                3 => if (b.live) { // wl_buffer.destroy
                    for (&surfs) |*x| {
                        if (x.pending == b.w) {
                            x.pending = null;
                            reach_destroyed_pending += 1;
                        }
                        if (x.held == b.w) x.held = 0;
                    }
                    b.live = false;
                    t.req(k, bid, 0, &.{});
                },
                else => { // the surface goes and another takes its id
                    release(&bufs, &want, s.held);
                    s.* = .{};
                    last_shown_id[si] = null;
                    t.req(k, sid, 0, &.{});
                    t.req(k, 3, 0, &.{sid});
                },
            }
            t.step();
            const n = t.drain(k, &msgs);
            for (0..bufs.len) |i| try std.testing.expectEqual(want[i], WlT.count(msgs[0..n], buf_id0 + @as(u32, @intCast(i)), 0));
            for (t.srv.surfaces) |x| if (x.used and x.obj_id >= 10 and x.obj_id <= 11) {
                try std.testing.expectEqual(surfs[x.obj_id - 10].shown, x.buf_w);
            };
        }
    }
    try std.testing.expect(reach_reused > 0 and reach_bare > 0 and reach_bare_reused > 0 and reach_held > 0 and reach_destroyed_pending > 0);
}

test "wl_subsurface: place_above and place_below move a subsurface next to the sibling (or parent) named, and nothing else" {
    const cfg = TestCfg.init("subsurface-stack", "SEGEL_SUBSTACK_SEED", 0x71a, "SEGEL_SUBSTACK_CASES", 150);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const rnd = prng.random();
    var reach_below: usize = 0;
    var reach_above_below_side: usize = 0;
    var reach_parent_ref: usize = 0;
    for (0..cfg.cases) |case| {
        errdefer cfg.noteFail(case);
        var t = try WlT.init();
        defer t.deinit();
        const k = try t.connect();
        t.toplevel(k, 10);
        t.bind(k, WlT.wl_server.GlobalId.subcompositor, "wl_subcompositor", 1, 5);
        // The model: surface ids bottom to top, the parent (10) among them.
        var stack: [7]u32 = undefined;
        stack[0] = 10;
        var len: usize = 1;
        const n_subs = 1 + rnd.uintLessThan(u32, 6);
        for (0..n_subs) |i| {
            const sid: u32 = 20 + @as(u32, @intCast(i));
            t.req(k, 3, 0, &.{sid});
            t.req(k, 5, 1, &.{ sid + 20, sid, 10 });
            stack[len] = sid;
            len += 1;
        }
        t.step();
        for (&t.srv.surfaces) |*s| if (s.used) {
            s.buf_w = 8;
            s.buf_h = 8;
        };
        for (0..([_]usize{ 1, 6, 40 })[rnd.uintLessThan(usize, 3)]) |_| {
            const sid: u32 = 20 + rnd.uintLessThan(u32, n_subs);
            const from = std.mem.indexOfScalar(u32, stack[0..len], sid).?;
            std.mem.copyForwards(u32, stack[from .. len - 1], stack[from + 1 .. len]);
            const at = rnd.uintLessThan(usize, len - 1);
            const above = rnd.boolean();
            const ref = stack[at];
            const parent_at = std.mem.indexOfScalar(u32, stack[0 .. len - 1], 10).?;
            if (ref == 10) reach_parent_ref += 1;
            if (above and at < parent_at) reach_above_below_side += 1;
            const to = if (above) at + 1 else at;
            std.mem.copyBackwards(u32, stack[to + 1 .. len], stack[to .. len - 1]);
            stack[to] = sid;
            t.req(k, sid + 20, if (above) 2 else 3, &.{ref});
            t.step();
            var root: u16 = 0;
            for (t.srv.surfaces, 0..) |s, i| if (s.used and s.obj_id == 10) {
                root = @intCast(i);
            };
            var tree: [16]WlT.wl_server.TreeSurface = undefined;
            const n = t.srv.surfaceTree(root, &tree);
            try std.testing.expectEqual(len - 1, n);
            const p = std.mem.indexOfScalar(u32, stack[0..len], 10).?;
            reach_below += p;
            for (tree[0..n], 0..) |x, i| {
                try std.testing.expectEqual(stack[if (i < p) i else i + 1], t.srv.surfaces[x.surface_idx].obj_id);
                try std.testing.expectEqual(i < p, x.below);
            }
        }
    }
    try std.testing.expect(reach_below > 0 and reach_above_below_side > 0 and reach_parent_ref > 0);
}

test "wl_server: cleanupClient frees surfaces via commit_hook and closes cross-client/slot-reuse identity holes" {
    const wl_server = @import("native/wl_server.zig");
    const sgtg2_pool = @import("render/sgtg2_pool.zig");
    const linux = std.os.linux;

    // 1. Disconnecting client invokes commit_hook(.none) for each owned surface (no GPU/CPU leak).
    {
        var t = try WlT.init();
        defer t.deinit();
        const HookLog = struct {
            freed_mask: u128 = 0,
            calls: usize = 0,
            fn onCommit(ctx: ?*anyopaque, si: u16, buf: wl_server.CommittedBuffer) void {
                const self: *@This() = @ptrCast(@alignCast(ctx.?));
                if (buf == .none and si < 128) {
                    self.freed_mask |= @as(u128, 1) << @intCast(si);
                    self.calls += 1;
                }
            }
        };
        var log: HookLog = .{};
        t.srv.commit_hook = .{ .ctx = @ptrCast(&log), .func = HookLog.onCommit };
        const a = try t.connect();
        t.bind(a, wl_server.GlobalId.compositor, "wl_compositor", 4, 3);
        t.req(a, 3, 0, &.{10}); // create_surface(10)
        t.req(a, 3, 0, &.{11}); // create_surface(11)
        t.step();
        const s0 = t.srv.surfaceIdxFor(t.cis[a], 10) orelse return error.NoSurface;
        const s1 = t.srv.surfaceIdxFor(t.cis[a], 11) orelse return error.NoSurface;
        _ = linux.close(t.fds[a]);
        t.fds[a] = -1;
        t.step();
        try std.testing.expectEqual(@as(usize, 2), log.calls);
        try std.testing.expect((log.freed_mask & (@as(u128, 1) << @intCast(s0))) != 0);
        try std.testing.expect((log.freed_mask & (@as(u128, 1) << @intCast(s1))) != 0);
        try std.testing.expect(!t.srv.surfaces[s0].used and !t.srv.surfaces[s1].used);
    }

    // 2. Inert xdg_surface / viewport / xdg_toplevel_decoration cannot mutate a reused slot of another client.
    {
        var t = try WlT.init();
        defer t.deinit();
        const a = try t.connect();
        const b = try t.connect();
        t.bind(a, wl_server.GlobalId.compositor, "wl_compositor", 4, 3);
        t.bind(a, wl_server.GlobalId.xdg_wm_base, "xdg_wm_base", 2, 4);
        t.bind(a, wl_server.GlobalId.viewporter, "wp_viewporter", 1, 5);
        t.bind(a, wl_server.GlobalId.xdg_decoration_manager, "zxdg_decoration_manager_v1", 1, 6);
        t.req(a, 3, 0, &.{10}); // wl_surface(10) -> slot 0
        t.req(a, 4, 2, &.{ 11, 10 }); // xdg_surface(11)
        t.req(a, 11, 1, &.{12}); // xdg_toplevel(12)
        t.req(a, 5, 1, &.{ 13, 10 }); // wp_viewport(13)
        t.req(a, 6, 1, &.{ 14, 12 }); // xdg_toplevel_decoration(14)
        t.step();
        const sa = t.srv.surfaceIdxFor(t.cis[a], 10) orelse return error.NoSurface;
        // Client A destroys wl_surface and xdg_toplevel, retaining inert xdg_surface(11), viewport(13), decoration(14).
        t.req(a, 12, 0, &.{}); // xdg_toplevel.destroy
        t.req(a, 10, 0, &.{}); // wl_surface.destroy -> frees slot `sa`
        t.step();
        // Client B allocates a new surface and toplevel, reusing slot `sa`.
        t.bind(b, wl_server.GlobalId.compositor, "wl_compositor", 4, 3);
        t.bind(b, wl_server.GlobalId.xdg_wm_base, "xdg_wm_base", 2, 4);
        t.req(b, 3, 0, &.{20});
        t.req(b, 4, 2, &.{ 21, 20 });
        t.req(b, 21, 1, &.{22});
        t.step();
        const sb = t.srv.surfaceIdxFor(t.cis[b], 20) orelse return error.NoSurface;
        try std.testing.expectEqual(sa, sb);
        var msgs: [32]WlT.Msg = undefined;
        _ = t.drain(a, &msgs);
        // Client A attempts to mutate slot `sb` through inert xdg_surface(11), viewport(13), decoration(14).
        t.req(a, 11, 3, &.{ 7, 8, 99, 88 }); // set_window_geometry
        t.req(a, 11, 1, &.{30}); // get_toplevel on inert xdg_surface
        t.req(a, 13, 1, &.{ 256, 256, 2560, 2560 }); // viewport.set_source
        t.req(a, 13, 2, &.{ 321, 654 }); // viewport.set_destination
        t.req(a, 14, 1, &.{1}); // decoration.set_mode on inert toplevel
        t.step();
        const s = &t.srv.surfaces[sb];
        try std.testing.expect(!s.pending.has_window_geom);
        try std.testing.expectEqual(@as(i32, -1), s.pending.viewport_dst_w);
        try std.testing.expectEqual(@as(i32, -1), s.pending.viewport_dst_h);
        try std.testing.expectEqual(@as(i32, -256), s.pending.viewport_src[2]);
        // Inert xdg_surface must not have spawned a toplevel pointing at B's surface.
        var tl_count: usize = 0;
        for (t.srv.toplevels) |tl| if (tl.used and tl.surface_idx == sb) {
            tl_count += 1;
            try std.testing.expectEqual(@as(u16, @intCast(t.cis[b])), tl.client_idx);
        };
        try std.testing.expectEqual(@as(usize, 1), tl_count);
        // Inert decoration must not emit configure.
        const n = t.drain(a, &msgs);
        try std.testing.expect(WlT.find(msgs[0..n], 14, 0) == null);
    }

    // 3. shortcuts_inhibitor destroy checks client_idx (inert inhibitor cannot destroy another client's).
    {
        var t = try WlT.init();
        defer t.deinit();
        const a = try t.connect();
        const b = try t.connect();
        t.bind(a, wl_server.GlobalId.compositor, "wl_compositor", 4, 3);
        t.bind(a, wl_server.GlobalId.seat, "wl_seat", 5, 4);
        t.bind(a, wl_server.GlobalId.shortcuts_inhibit_manager, "zwp_keyboard_shortcuts_inhibit_manager_v1", 1, 5);
        t.req(a, 3, 0, &.{10});
        t.req(a, 5, 1, &.{ 42, 10, 4 }); // inhibit_shortcuts(id=42)
        t.step();
        // A destroys its surface (clearing slot 0 in shortcut_inhibitors), keeping inhibitor obj 42 inert.
        t.req(a, 10, 0, &.{});
        t.step();
        // B creates an inhibitor with the SAME obj_id=42 -> reuses slot 0.
        t.bind(b, wl_server.GlobalId.compositor, "wl_compositor", 4, 3);
        t.bind(b, wl_server.GlobalId.seat, "wl_seat", 5, 4);
        t.bind(b, wl_server.GlobalId.shortcuts_inhibit_manager, "zwp_keyboard_shortcuts_inhibit_manager_v1", 1, 5);
        t.req(b, 3, 0, &.{10});
        t.req(b, 5, 1, &.{ 42, 10, 4 });
        t.step();
        try std.testing.expect(t.srv.shortcut_inhibitors[0].used);
        try std.testing.expectEqual(@as(u16, @intCast(t.cis[b])), t.srv.shortcut_inhibitors[0].client_idx);
        // A destroys its inert inhibitor 42 -> B's slot 0 must survive!
        t.req(a, 42, 0, &.{});
        t.step();
        try std.testing.expect(t.srv.shortcut_inhibitors[0].used);
        try std.testing.expectEqual(@as(u16, @intCast(t.cis[b])), t.srv.shortcut_inhibitors[0].client_idx);
    }

    // 4. FtlRequest captures ToplevelHandle (slot+gen) at queue time, not consume time.
    {
        var t = try WlT.init();
        defer t.deinit();
        const app = try t.connect();
        const bar = try t.connect();
        t.toplevel(app, 10);
        t.bind(bar, wl_server.GlobalId.ftl_manager, "zwlr_foreign_toplevel_manager_v1", 3, 5);
        t.step();
        const tl_h1 = t.srv.toplevelHandle(0) orelse return error.NoToplevel;
        t.srv.ftlSync(0, true, false, 1);
        var msgs: [32]WlT.Msg = undefined;
        const n = t.drain(bar, &msgs);
        const hmsg = WlT.find(msgs[0..n], 5, 0) orelse return error.NoFtlHandle;
        const hid = WlT.u32At(hmsg, 0);
        // Bar requests close on tl_h1.
        t.req(bar, hid, 5, &.{});
        t.step();
        // Before consumer drains FtlRequest, app closes tl_h1 and opens a new toplevel in slot 0!
        t.req(app, 12, 0, &.{}); // destroy toplevel
        t.req(app, 11, 0, &.{});
        t.req(app, 10, 0, &.{});
        t.toplevel(app, 20);
        t.step();
        const tl_h2 = t.srv.toplevelHandle(0) orelse return error.NoToplevel;
        try std.testing.expect(tl_h1.gen != tl_h2.gen);
        const req = t.srv.takeFtlRequest() orelse return error.NoFtlRequest;
        try std.testing.expect(wl_server.ToplevelHandle.eql(req.tl, tl_h1));
        try std.testing.expect(t.srv.toplevel(req.tl) == null);
    }

    // 5. SGTG v2 bindWindow: an already-bound surface (even with wl_surface_id == 0) cannot be
    //    rebound by a different PID's title match.
    {
        const gpa = std.testing.allocator;
        const pool = try gpa.create(sgtg2_pool.Sgtg2Pool);
        defer gpa.destroy(pool);
        pool.* = .{};
        pool.surfaces[0] = .{
            .used = true,
            .surface_id = 77,
            .owner_client = 0,
            .tag_len = 10,
        };
        @memcpy(pool.surfaces[0].tag[0..10], "kaj-pane-1");
        pool.clients[0] = .{ .used = true, .pid = 1001 };
        // Initial bind by window 10 (pid 1001) via tag.
        pool.bindWindow(10, sgtg2_pool.surfaceKey(1001, 5), "kaj-pane-1");
        try std.testing.expectEqual(@as(u64, 10), pool.surfaces[0].win_id);
        // Browser window 20 (pid 2002) sets title "kaj-pane-1" -> must NOT hijack!
        pool.bindWindow(20, sgtg2_pool.surfaceKey(2002, 9), "kaj-pane-1");
        try std.testing.expectEqual(@as(u64, 10), pool.surfaces[0].win_id);
        // Unknown-pid window 30 (key 0) sets title "kaj-pane-1" -> must NOT hijack!
        pool.bindWindow(30, 0, "kaj-pane-1");
        try std.testing.expectEqual(@as(u64, 10), pool.surfaces[0].win_id);
    }
}

comptime {
    _ = @import("input/seat.zig");
}

test "wl_server: batched syncKeyboardClaims, nested grabbing popup surface-first destroy, and multi-wl_keyboard" {
    const wl_server = @import("native/wl_server.zig");
    var msgs: [64]WlT.Msg = undefined;

    // 1. Batched syncKeyboardClaims emits at most ONE leave + ONE enter when multiple claims change.
    {
        var t = try WlT.init();
        defer t.deinit();
        const a = try t.connect();
        const b = try t.connect();
        t.bind(a, wl_server.GlobalId.compositor, "wl_compositor", 4, 3);
        t.bind(a, wl_server.GlobalId.seat, "wl_seat", 5, 4);
        t.req(a, 4, 1, &.{5}); // wl_keyboard(5)
        t.req(a, 3, 0, &.{10}); // surface(10)
        t.req(a, 3, 0, &.{11}); // surface(11)
        t.bind(b, wl_server.GlobalId.compositor, "wl_compositor", 4, 3);
        t.bind(b, wl_server.GlobalId.seat, "wl_seat", 5, 4);
        t.req(b, 4, 1, &.{5}); // wl_keyboard(5)
        t.req(b, 3, 0, &.{20}); // surface(20)
        t.step();
        const ha10 = t.srv.surfaceOf(t.cis[a], 10) orelse return error.NoSurface;
        const ha11 = t.srv.surfaceOf(t.cis[a], 11) orelse return error.NoSurface;
        const hb20 = t.srv.surfaceOf(t.cis[b], 20) orelse return error.NoSurface;
        // Start with exclusive = ha10, on_demand = ha11, window = hb20.
        t.srv.syncKeyboardClaims(ha10, ha11, hb20);
        _ = t.drain(a, &msgs);
        _ = t.drain(b, &msgs);
        // Drop exclusive AND on_demand while switching window -> single leave on A, single enter on B (no intermediate enter on ha11!).
        t.srv.syncKeyboardClaims(null, null, hb20);
        const na = t.drain(a, &msgs);
        var a_enters: usize = 0;
        var a_leaves: usize = 0;
        for (msgs[0..na]) |m| if (m.obj == 5) {
            if (m.op == 1) a_enters += 1;
            if (m.op == 2) a_leaves += 1;
        };
        try std.testing.expectEqual(@as(usize, 0), a_enters);
        try std.testing.expectEqual(@as(usize, 1), a_leaves);
        const nb = t.drain(b, &msgs);
        var b_enters: usize = 0;
        for (msgs[0..nb]) |m| if (m.obj == 5 and m.op == 1) {
            b_enters += 1;
        };
        try std.testing.expectEqual(@as(usize, 1), b_enters);
    }

    // 2. Nested grabbing popup destroyed surface-first hands keyboard back to parent grabbing popup.
    {
        var t = try WlT.init();
        defer t.deinit();
        const a = try t.connect();
        t.toplevel(a, 10);
        t.bind(a, wl_server.GlobalId.seat, "wl_seat", 5, 6);
        t.req(a, 6, 1, &.{7}); // wl_keyboard(7)
        // Parent grabbing popup P1 (surface 20, xdg_surface 21, xdg_popup 22).
        t.req(a, 4, 1, &.{30}); // create_positioner(30)
        t.req(a, 30, 1, &.{ 100, 100 }); // set_size
        t.req(a, 30, 2, &.{ 0, 0, 10, 10 }); // set_anchor_rect
        t.req(a, 3, 0, &.{20}); // surface(20)
        t.req(a, 4, 2, &.{ 21, 20 }); // xdg_surface(21)
        t.req(a, 21, 2, &.{ 22, 11, 30 }); // get_popup(22, parent=11, pos=30)
        // Child grabbing popup P2 (surface 40, xdg_surface 41, xdg_popup 42) parented to P1 (21).
        t.req(a, 3, 0, &.{40}); // surface(40)
        t.req(a, 4, 2, &.{ 41, 40 }); // xdg_surface(41)
        t.req(a, 41, 2, &.{ 42, 21, 30 }); // get_popup(42, parent=21, pos=30)
        t.step();
        const win_h = t.srv.surfaceOf(t.cis[a], 10) orelse return error.NoSurface;
        const p1_h = t.srv.surfaceOf(t.cis[a], 20) orelse return error.NoSurface;
        const p2_h = t.srv.surfaceOf(t.cis[a], 40) orelse return error.NoSurface;
        t.srv.claimKeyboard(.window, win_h);
        // Grab P1, then grab P2.
        t.req(a, 22, 1, &.{ 6, 1 });
        t.req(a, 42, 1, &.{ 6, 2 });
        t.step();
        try std.testing.expect(wl_server.SurfaceHandle.eql(t.srv.keyboardFocus(), p2_h));
        _ = t.drain(a, &msgs);
        // Destroy P2's wl_surface BEFORE P2's xdg_popup!
        t.req(a, 40, 0, &.{}); // wl_surface.destroy(40)
        t.step();
        try std.testing.expect(wl_server.SurfaceHandle.eql(t.srv.keyboardFocus(), p1_h));
        const n = t.drain(a, &msgs);
        const ent = WlT.find(msgs[0..n], 7, 1) orelse return error.NoEnterForParentPopup;
        try std.testing.expectEqual(@as(u32, 20), WlT.u32At(ent, 1));
    }

    // 3. Multi-wl_keyboard client: secondary wl_keyboard receives enter (+ modifiers) without
    //    re-entering primary, and subsequent leave goes to both.
    {
        var t = try WlT.init();
        defer t.deinit();
        const a = try t.connect();
        t.bind(a, wl_server.GlobalId.compositor, "wl_compositor", 4, 3);
        t.bind(a, wl_server.GlobalId.seat, "wl_seat", 5, 4);
        t.req(a, 4, 1, &.{5}); // primary wl_keyboard(5)
        t.req(a, 3, 0, &.{10}); // surface(10)
        t.step();
        const h10 = t.srv.surfaceOf(t.cis[a], 10) orelse return error.NoSurface;
        t.srv.claimKeyboard(.window, h10);
        _ = t.drain(a, &msgs);
        // Bind secondary wl_keyboard(6) while surface 10 already has keyboard focus.
        t.req(a, 4, 1, &.{6});
        t.step();
        const n1 = t.drain(a, &msgs);
        try std.testing.expect(WlT.find(msgs[0..n1], 6, 1) != null); // secondary got enter
        try std.testing.expect(WlT.find(msgs[0..n1], 6, 4) != null); // secondary got modifiers
        try std.testing.expect(WlT.find(msgs[0..n1], 5, 1) == null); // primary did NOT get duplicate enter
        // Leave goes to BOTH wl_keyboard objects.
        t.srv.claimKeyboard(.window, null);
        const n2 = t.drain(a, &msgs);
        try std.testing.expect(WlT.find(msgs[0..n2], 5, 2) != null);
        try std.testing.expect(WlT.find(msgs[0..n2], 6, 2) != null);
    }
}

comptime {
    _ = @import("paths.zig");
}

test "annotations: however many marks show, the biogate prompt over them is drawn whole" {
    const dl = @import("native/draw_list.zig");
    const sao = @import("native/sao.zig");
    const font = @import("render/font.zig");
    const marks_mod = @import("render/annotations.zig");
    const cap = @import("hal/native_compositor.zig").MAX_DRAW_CMDS;
    const gpa = std.heap.page_allocator;
    const cmds = try gpa.alloc(dl.Cmd, cap);
    defer gpa.free(cmds);
    const alone_cmds = try gpa.alloc(dl.Cmd, cap);
    defer gpa.free(alone_cmds);
    const atlas = try gpa.create(font.FontAtlas);
    defer gpa.destroy(atlas);
    atlas.* = .{};
    atlas.init();
    defer atlas.deinit();
    const text: ?*font.FontAtlas = if (atlas.isReady()) atlas else null;

    var cut: usize = 0;
    var whole: usize = 0;
    for (0..200) |seed| {
        errdefer std.debug.print("annotations over a prompt: seed {d}\n", .{seed});
        var prng = std.Random.DefaultPrng.init(seed);
        const rnd = prng.random();
        const scale: f32 = if (rnd.boolean()) 1.6 else 1.0;
        var list = dl.DrawList.init(cmds, 2560, 1600, .{});
        const content = if (rnd.boolean()) 0 else rnd.uintAtMost(usize, cap - dl.annotation_reserve);
        for (0..content) |_| list.addRect(.{ .rect = .{ .x = 0, .y = 0, .w = 9, .h = 9 }, .fill = .{ .a = 1 }, .clip = list.output() });

        var marks: [limits.annotations_max]marks_mod.Annotation = @splat(.{});
        const n = rnd.uintAtMost(usize, marks.len);
        const arrows_only = rnd.boolean();
        for (marks[0..n]) |*m| {
            m.kind = if (arrows_only) .arrow else rnd.enumValue(marks_mod.Kind);
            for (&m.p) |*v| v.* = 1 + rnd.float(f32) * 1500;
            const label: [limits.annotation_label_bytes_max]u8 = @splat('m');
            if (m.kind == .label or rnd.boolean()) try m.setLabel(label[0..rnd.intRangeAtMost(usize, 1, label.len)]);
            try std.testing.expect(m.valid());
        }
        try std.testing.expectEqual(content, list.len);
        list.addAnnotations(marks[0..n], scale, text);
        if (list.dropped > 0) cut += 1 else if (n > 0) whole += 1;

        var ctrl: sao.SaoController = .{};
        // Longer than every field it is clamped to.
        const long: [200]u8 = @splat('w');
        ctrl.handleLine("SHOW 42 " ++ long ++ " danger deadbeef " ++ long ++ " " ++ long ++ long);
        try std.testing.expect(ctrl.blocksUntrustedIo());
        const before = list.len;
        const lost = list.dropped;
        ctrl.renderIntoDrawListEx(&list, text, null, scale);
        var alone = dl.DrawList.init(alone_cmds, 2560, 1600, .{});
        ctrl.renderIntoDrawListEx(&alone, text, null, scale);
        try std.testing.expectEqual(lost, list.dropped);
        try std.testing.expectEqual(alone.len, list.len - before);
        for (alone.items(), list.items()[before..]) |want, got| try std.testing.expect(std.meta.eql(want, got));
    }
    try std.testing.expect(cut > 0 and whole > 0);
}
