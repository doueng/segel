const std = @import("std");
const sys = @import("sys");
const limits = @import("limits.zig");
const router_mod = @import("input/router.zig");
const ui_mod = @import("render/ui.zig");
const scene_mod = @import("render/scene.zig");
const emoji_mod = @import("render/emoji.zig");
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
    var r = ring_mod.Ring(u32, 4, 64){};
    defer r.deinit();
    var i: u32 = 0;
    while (i < 3) : (i += 1) try std.testing.expect(r.push(i));
    try std.testing.expectEqual(@as(?u32, 0), r.pop());
    // Wrapped, then grown: 2 is at the head, 3..39 follow.
    i = 3;
    while (i < 40) : (i += 1) try std.testing.expect(r.push(i));
    i = 1;
    while (i < 40) : (i += 1) try std.testing.expectEqual(@as(?u32, i), r.pop());
    try std.testing.expectEqual(@as(?u32, null), r.pop());
    try std.testing.expectEqual(@as(u64, 0), r.dropped);
}

test "event ring at its max refuses and counts, never overwrites" {
    var r = ring_mod.Ring(u32, 2, 8){};
    defer r.deinit();
    var i: u32 = 0;
    while (i < 8) : (i += 1) try std.testing.expect(r.push(i));
    try std.testing.expect(!r.push(99));
    try std.testing.expectEqual(@as(u64, 1), r.dropped);
    i = 0;
    while (i < 8) : (i += 1) try std.testing.expectEqual(@as(?u32, i), r.pop());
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

test "scene partial damage tracking and blur damage gating" {
    var sc = scene_mod.Scene{};
    sc.full_damage = false;
    sc.clearDamage();
    try std.testing.expect(!sc.isPartialDamage());

    // Place a blur-enabled UI quad at logical (100, 100) 200x100 -> physical (160, 160) 320x160 at 1.6x.
    sc.ui_tree.quads[0] = .{
        .x = 100,
        .y = 100,
        .w = 200,
        .h = 100,
        .radius = 0,
        .border_w = 0,
        .fill = .{},
        .border = .{},
        .shadow_sigma = 0,
        .blur = true,
    };
    sc.ui_tree.quads_len = 1;

    // Damage outside the blur quad does NOT require re-blurring.
    sc.addDamage(.{ .x = 0, .y = 0, .w = 50, .h = 50 });
    try std.testing.expect(sc.isPartialDamage());
    try std.testing.expect(!sc.blurDamageNeeded(1.6));

    // Damage overlapping the blur quad DOES require re-blurring.
    sc.addDamage(.{ .x = 200, .y = 200, .w = 20, .h = 20 });
    try std.testing.expect(sc.isPartialDamage());
    try std.testing.expect(sc.blurDamageNeeded(1.6));

    // Full damage overrides partial damage.
    sc.markFullDamage();
    try std.testing.expect(!sc.isPartialDamage());
    try std.testing.expect(sc.blurDamageNeeded(1.6));

    sc.perf.recordDamageKind(true);
    sc.perf.recordDamageKind(true);
    sc.perf.recordDamageKind(false);
    try std.testing.expectEqual(@as(u64, 2), sc.perf.partial_damage_frames);
    try std.testing.expectEqual(@as(u64, 1), sc.perf.full_damage_frames);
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
