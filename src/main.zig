//! vela: bespoke Wayland compositor for the M1 MacBook Air (Asahi Linux)
//! written in Zig 0.15 with fastbb embedded in-process.
//!
//! Usage:
//!   vela                     bare-metal DRM/KMS (or Wayland if WAYLAND_DISPLAY set)
//!   vela --nested            explicit nested Wayland window (safe live dogfooding)
//!   vela --headless          2560x1600@1.6 headless session (CI & screenshot tests)
//!   vela --eval EXPR         evaluate Clojure inside vela (with all namespaces pre-loaded)
//!   vela --headless-eval EX  boot headless compositor, evaluate EXPR, and exit cleanly
//!   vela ctl EXPR            send EDN/Clojure expression to running $VELA_SOCKET
const std = @import("std");
const fastbb = @import("fastbb");
const api = fastbb.api;
const limits = @import("limits.zig");
const comp_mod = @import("hal/compositor.zig");
const natives = @import("bridge/natives.zig");
const ipc = @import("bridge/ipc.zig");
const db = @import("bridge/db.zig");

const libs = [_]fastbb.Lib{
    .{ .name = "vela.layout", .src = @embedFile("clj/vela/layout.clj") },
    .{ .name = "vela.state", .src = @embedFile("clj/vela/state.clj") },
    .{ .name = "vela.clipboard", .src = @embedFile("clj/vela/clipboard.clj") },
    .{ .name = "vela.keys", .src = @embedFile("clj/vela/keys.clj") },
    .{ .name = "vela.ui", .src = @embedFile("clj/vela/ui.clj") },
    .{ .name = "vela.compat", .src = @embedFile("clj/vela/compat.clj") },
    .{ .name = "vela.default", .src = @embedFile("clj/vela/default.clj") },
    .{ .name = "vela.main", .src = @embedFile("clj/vela/main.clj") },
};

fn evalStr(src: []const u8) !api.value.Value {
    return api.rt.loadString(src, .nil);
}

/// Runs once at build time (`--dump-image`): defines all Zig natives and
/// compiles every vela.* namespace directly into the appended core image.
fn initImage() anyerror!void {
    try natives.define();
    _ = try evalStr(
        \\(require 'vela.layout 'vela.state 'vela.clipboard 'vela.keys
        \\         'vela.ui 'vela.compat 'vela.default 'vela.main)
    );
}

fn entry(args: []const [:0]const u8) anyerror!void {
    // Subcommand: `vela ctl EXPR` (zero compositor boot, talks straight to socket)
    if (args.len >= 2 and std.mem.eql(u8, args[0], "ctl")) {
        const sock = std.posix.getenv("VELA_SOCKET") orelse "/tmp/vela.sock";
        return ipc.runCtlClient(sock, args[1]);
    }

    // Pure Clojure eval mode (unit tests & scripting without starting wlroots)
    if (args.len >= 2 and std.mem.eql(u8, args[0], "--eval")) {
        _ = try evalStr(args[1]);
        return;
    }

    // Headless E2E evaluation mode: boots real wlroots 0.20 headless compositor,
    // initializes vela.main, evaluates the test script, and tears down cleanly.
    if (args.len >= 2 and std.mem.eql(u8, args[0], "--headless-eval")) {
        try natives.comp.init(.headless, limits.m1_phys_width, limits.m1_phys_height, limits.m1_scale);
        defer {
            db.closeDb();
            natives.comp.deinit();
        }
        _ = try evalStr("(vela.main/init-runtime!)");
        _ = try evalStr(args[1]);
        return;
    }

    var mode: comp_mod.BackendMode = .auto;
    var startup_cmd: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--nested")) {
            mode = .nested;
        } else if (std.mem.eql(u8, a, "--headless")) {
            mode = .headless;
        } else if (std.mem.eql(u8, a, "--cmd") and i + 1 < args.len) {
            i += 1;
            startup_cmd = args[i];
        }
    }

    try natives.comp.init(mode, limits.m1_phys_width, limits.m1_phys_height, limits.m1_scale);
    defer {
        db.closeDb();
        natives.comp.deinit();
    }

    std.debug.print("vela ready: WAYLAND_DISPLAY={s} VELA_SOCKET={s}\n", .{
        natives.comp.socketName(),
        natives.comp.ipc.pathSlice(),
    });

    if (startup_cmd) |cmd| {
        var buf: [512]u8 = undefined;
        const form = std.fmt.bufPrint(&buf, "(vela.default/spawn! \"sh\" \"-c\" \"{s}\")", .{cmd}) catch "";
        if (form.len > 0) _ = evalStr(form) catch {};
    }

    _ = try evalStr("(vela.main/main)");
}

pub fn main() !void {
    if (std.posix.getenv("VELA_AS_FBB") != null) return fastbb.main();
    fastbb.embed = .{
        .init = initImage,
        .main = entry,
        .libs = &libs,
    };
    return fastbb.main();
}
