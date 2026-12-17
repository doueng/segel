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
}
const touchpad = @import("input/touchpad.zig");

const Router = router_mod.Router;
const Mod = router_mod.Mod;
const Key = router_mod.Key;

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
    try r.addAppRoute("dev.engstrand.RexPane", Mod.alt, 57, .leader, 0, 0, 1, 0);

    try std.testing.expectEqual(router_mod.Decision{ .leader_enter = 1 }, r.process("dev.engstrand.RexPane", Mod.alt, 57, true, false));
    try std.testing.expectEqual(router_mod.Decision.swallow, r.process("dev.engstrand.RexPane", Mod.shift, Key.lshift, true, false));
    try std.testing.expectEqual(@as(?u16, 1), r.active_leader);
    try std.testing.expectEqual(router_mod.Decision{ .leader_enter = 2 }, r.process("dev.engstrand.RexPane", Mod.alt, 17, true, false));
    try std.testing.expectEqual(router_mod.Decision{ .leader_fire = 99 }, r.process("dev.engstrand.RexPane", 0, 35, true, false));
    try std.testing.expectEqual(@as(?u16, null), r.active_leader);
}

test "app-scoped remap in chrome vs passthrough elsewhere" {
    var r = Router{};
    try r.addAppRoute("google-chrome", Mod.ctrl, 38, .remap, Mod.ctrl | Mod.shift, 35, 0, 0);
    try std.testing.expectEqual(
        router_mod.Decision{ .remap_send = .{ .mods = Mod.ctrl | Mod.shift, .keycode = 35 } },
        r.process("google-chrome", Mod.ctrl, 38, true, false),
    );
    try std.testing.expectEqual(router_mod.Decision.forward, r.process("dev.engstrand.RexPane", Mod.ctrl, 38, true, false));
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
    var prng = std.Random.DefaultPrng.init(0x7511);
    const rnd = prng.random();
    var reach = RingReach{};
    for (0..300) |_| {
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
    var prng = std.Random.DefaultPrng.init(403);
    const rnd = prng.random();
    const W = 64;
    const H = 40;
    for (0..300) |_| {
        const base = clip.Box{ .x = rnd.intRangeAtMost(i32, 0, 20), .y = rnd.intRangeAtMost(i32, 0, 10), .w = rnd.intRangeAtMost(i32, 0, 44), .h = rnd.intRangeAtMost(i32, 0, 30) };
        var bs = clip.Boxes.of(base);
        var want: [H][W]bool = undefined;
        for (0..H) |y| for (0..W) |x| {
            want[y][x] = !(clip.Box{ .x = @intCast(x), .y = @intCast(y), .w = 1, .h = 1 }).intersect(base).empty();
        };
        const n = rnd.intRangeAtMost(usize, 0, 5);
        for (0..n) |_| {
            const cut = clip.Box{ .x = rnd.intRangeAtMost(i32, -5, 60), .y = rnd.intRangeAtMost(i32, -5, 36), .w = rnd.intRangeAtMost(i32, 0, 30), .h = rnd.intRangeAtMost(i32, 0, 20) };
            bs.subtract(cut);
            for (0..H) |y| for (0..W) |x| {
                if (!(clip.Box{ .x = @intCast(x), .y = @intCast(y), .w = 1, .h = 1 }).intersect(cut).empty()) want[y][x] = false;
            };
        }
        // Every remaining pixel is in exactly one box, and no cut pixel is.
        for (0..H) |y| for (0..W) |x| {
            var hits: usize = 0;
            for (clip.live(&bs)) |b| {
                if (!(clip.Box{ .x = @intCast(x), .y = @intCast(y), .w = 1, .h = 1 }).intersect(b).empty()) hits += 1;
            }
            try std.testing.expectEqual(@as(usize, if (want[y][x]) 1 else 0), hits);
        };
    }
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
    var prng = std.Random.DefaultPrng.init(503);
    const rnd = prng.random();
    var full: usize = 0;
    for (0..2000) |_| {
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
// scale changes and hotplug, with compositor.zig's sync step applied to a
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

    /// compositor.zig's PresenceWalk.visit for every surface.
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
    var prng = std.Random.DefaultPrng.init(0x7399);
    const r = prng.random();
    for (0..300) |_| {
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
                    }
                },
                4 => w.outs[r.uintLessThan(usize, limits.outputs_max)] = SimWorld.randBox(r), // hotplug
                5 => {
                    // Unplug: wlroots forgets the output without a leave.
                    const i = r.uintLessThan(usize, limits.outputs_max);
                    w.outs[i] = null;
                    for (&w.surfs) |*s| {
                        s.entered &= ~presence.bit(i);
                        s.last[i] = 0;
                    }
                },
                else => {},
            }
            try w.sync();
            try w.check();
            // A second sync with nothing changed sends nothing.
            const before = w.events;
            try w.sync();
            try std.testing.expectEqual(before, w.events);
        }
    }
}

test "outputsOf: only overlapping, present outputs; a hidden surface is on none" {
    var prng = std.Random.DefaultPrng.init(0x7400);
    const r = prng.random();
    for (0..5000) |_| {
        var outs: [limits.outputs_max]?presence.Box = @splat(null);
        for (&outs) |*o| {
            if (r.boolean()) o.* = SimWorld.randBox(r);
        }
        const b = SimWorld.randBox(r);
        const m = presence.outputsOf(b, &outs);
        try std.testing.expectEqual(@as(presence.Mask, 0), presence.outputsOf(null, &outs));
        for (outs, 0..) |o, i| {
            const on = m & presence.bit(i) != 0;
            if (o) |ob| {
                try std.testing.expectEqual(b.overlaps(ob), on);
                try std.testing.expectEqual(b.overlaps(ob), ob.overlaps(b));
                // A surface inside an output (with area) is on it.
                if (b.w > 0 and b.h > 0 and ob.x <= b.x and ob.y <= b.y and
                    @as(i64, b.x) + b.w <= @as(i64, ob.x) + ob.w and @as(i64, b.y) + b.h <= @as(i64, ob.y) + ob.h)
                    try std.testing.expect(on);
            } else try std.testing.expect(!on);
        }
    }
    // Touching edges is not overlap.
    const a = presence.Box{ .x = 0, .y = 0, .w = 10, .h = 10 };
    try std.testing.expect(!a.overlaps(.{ .x = 10, .y = 0, .w = 10, .h = 10 }));
    try std.testing.expect(a.overlaps(.{ .x = 9, .y = 9, .w = 10, .h = 10 }));
}

test "idle inhibition: only mapped, shown inhibitors count, and only lock surfaces while locked" {
    var prng = std.Random.DefaultPrng.init(0x7401);
    const r = prng.random();
    for (0..5000) |_| {
        var inh: [8]presence.Inhibitor = undefined;
        const n = r.uintAtMost(usize, inh.len);
        for (inh[0..n]) |*i| i.* = .{ .mapped = r.boolean(), .shown = r.boolean(), .lock_surface = r.boolean() };
        const locked = r.boolean();
        const got = presence.idleInhibited(inh[0..n], locked);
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
    var prng = std.Random.DefaultPrng.init(505);
    const r = prng.random();
    var hits: usize = 0;
    for (0..20000) |_| {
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
    const seed: u64 = 0x5e9e1503;
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    const menu = [_]f32{ 0, -0.0, 0.05, -0.05, 0.049999997, 0.050000004, 1, -1, 0.5, 2, 120.25, 1600, -37.5, 1e-7, 3.0e38, -3.0e38, std.math.inf(f32), -std.math.inf(f32), std.math.nan(f32) };
    const t_menu = [_]f32{ 0, -0.0, 1, 0.99999994, 1.0000001, 1e-7, -1e-7, 0.42, 0.5, 0.25 };
    var reach: [8]u32 = @splat(0); // same t/f, join a-empty/b-empty/both, spring <=0/>=1/inside
    var case: u32 = 0;
    while (case < 4000) : (case += 1) {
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
    const seed: u64 = 0x5ce7e503;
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
    var case: u32 = 0;
    while (case < 20000) : (case += 1) {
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
            "google-chrome",                                                      "dev.engstrand.RexPane",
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
    const env_seed = if (sys.getenv("SEGEL_ROUTER_SEED")) |s| std.fmt.parseInt(u64, s, 10) catch 513 else 513;
    const cases = if (sys.getenv("SEGEL_ROUTER_CASES")) |s| std.fmt.parseInt(usize, s, 10) catch 300 else 300;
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
