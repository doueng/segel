const std = @import("std");
const limits = @import("limits.zig");
const router_mod = @import("input/router.zig");
const ui_mod = @import("render/ui.zig");
const scene_mod = @import("render/scene.zig");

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
    try std.testing.expectEqual(router_mod.Decision.forward, r.process("chrome", 0, 50, false, false));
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
