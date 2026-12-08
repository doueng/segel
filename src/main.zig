//! segel: bespoke Wayland compositor for the M1 MacBook Air (Asahi Linux)
//! written in Zig 0.15 with snabb embedded in-process.
//!
//! Usage:
//!   segel                     bare-metal DRM/KMS (or Wayland if WAYLAND_DISPLAY set)
//!   segel --nested            explicit nested Wayland window (safe live dogfooding)
//!   segel --headless          2560x1600@1.6 headless session (CI & screenshot tests)
//!   segel --eval EXPR         evaluate Clojure inside segel (with all namespaces pre-loaded)
//!   segel --headless-eval EX  boot headless compositor, evaluate EXPR, and exit cleanly
//!   segel --drm-eval EXPR     the same on the DRM backend wlroots picks from the environment
//!                             (test/vkms_e2e.bb drives a vkms card with it)
//!   segel ctl EXPR            send EDN/Clojure expression to running $SEGEL_SOCKET
//!   segel --greeter CONFIG    the login screen greetd runs (segel.greeter); with
//!                             --headless or --nested for tests
const std = @import("std");
const sys = @import("sys.zig");
const snabb = @import("snabb");
const api = snabb.api;
const limits = @import("limits.zig");
const comp_mod = @import("hal/compositor.zig");
const natives = @import("bridge/natives.zig");
const ipc = @import("bridge/ipc.zig");
const db = @import("bridge/db.zig");

const libs = [_]snabb.Lib{
    .{ .name = "segel.layout", .src = @embedFile("clj/segel/layout.clj") },
    .{ .name = "segel.state", .src = @embedFile("clj/segel/state.clj") },
    .{ .name = "segel.clipboard", .src = @embedFile("clj/segel/clipboard.clj") },
    .{ .name = "segel.keys", .src = @embedFile("clj/segel/keys.clj") },
    .{ .name = "segel.ui", .src = @embedFile("clj/segel/ui.clj") },
    .{ .name = "segel.compat", .src = @embedFile("clj/segel/compat.clj") },
    .{ .name = "segel.levels", .src = @embedFile("clj/segel/levels.clj") },
    .{ .name = "segel.default", .src = @embedFile("clj/segel/default.clj") },
    .{ .name = "segel.main", .src = @embedFile("clj/segel/main.clj") },
    .{ .name = "segel.greeter", .src = @embedFile("clj/segel/greeter.clj") },
};

/// vela is segel's old name. When DIR (.../segel) is missing and its sibling
/// .../vela is a real folder, the folder moves to the new name and a vela link
/// stays behind for one cycle, so the log, segel.db and core files carry over.
fn migrateVelaDir(dir: []const u8) void {
    if (!std.mem.endsWith(u8, dir, "/segel")) return;
    if (std.Io.Dir.cwd().statFile(sys.io(), dir, .{})) |_| return else |_| {}
    var old_buf: [512]u8 = undefined;
    const old = std.fmt.bufPrint(&old_buf, "{s}/vela", .{dir[0 .. dir.len - "/segel".len]}) catch return;
    var link_buf: [8]u8 = undefined;
    if (std.Io.Dir.cwd().readLink(sys.io(), old, &link_buf)) |_| return else |_| {}
    std.Io.Dir.rename(.cwd(), old, .cwd(), dir, sys.io()) catch return;
    std.Io.Dir.cwd().symLink(sys.io(), "segel", old, .{ .is_directory = true }) catch {};
}

/// In a login session (backend auto, no outer compositor) sddm discards stderr,
/// so a crash leaves no trace. Point fd 2 at $XDG_STATE_HOME/segel/segel.log
/// (append; the previous log moves to segel.log.1 once it passes 4 MiB).
/// SEGEL_LOG=1 does the same in nested and headless runs.
fn openSessionLog() void {
    var dir_buf: [512]u8 = undefined;
    const dir = if (sys.getenv("XDG_STATE_HOME")) |s|
        std.fmt.bufPrint(&dir_buf, "{s}/segel", .{s}) catch return
    else if (sys.getenv("HOME")) |h|
        std.fmt.bufPrint(&dir_buf, "{s}/.local/state/segel", .{h}) catch return
    else
        return;
    migrateVelaDir(dir);
    std.Io.Dir.cwd().createDirPath(sys.io(), dir) catch return;
    var path_buf: [600]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/segel.log", .{dir}) catch return;
    var old_buf: [600]u8 = undefined;
    const old = std.fmt.bufPrint(&old_buf, "{s}/segel.log.1", .{dir}) catch return;
    if (std.Io.Dir.cwd().statFile(sys.io(), path, .{})) |st| {
        if (st.size > 4 * 1024 * 1024) std.Io.Dir.rename(.cwd(), path, .cwd(), old, sys.io()) catch {};
    } else |_| {}
    const file = std.Io.Dir.cwd().createFile(sys.io(), path, .{ .truncate = false }) catch return;
    defer file.close(sys.io());
    _ = std.os.linux.lseek(file.handle, 0, std.os.linux.SEEK.END);
    sys.dup2(file.handle, 2) catch return;
    std.debug.print("segel: session start pid {d} at {d}\n", .{ std.os.linux.getpid(), sys.timestamp() });
}

fn evalStr(src: []const u8) !api.value.Value {
    return api.rt.loadString(src, .nil);
}

/// Runs once at build time (`--dump-image`): defines all Zig natives and
/// compiles every segel.* namespace directly into the appended core image.
fn initImage() anyerror!void {
    try natives.define();
    _ = try evalStr(
        \\(require 'segel.layout 'segel.state 'segel.clipboard 'segel.keys
        \\         'segel.ui 'segel.compat 'segel.levels 'segel.default 'segel.main
        \\         'segel.greeter)
    );
}

fn entry(args: []const [:0]const u8) anyerror!void {
    // Subcommand: `segel ctl EXPR` (zero compositor boot, talks straight to socket)
    if (args.len >= 2 and std.mem.eql(u8, args[0], "ctl")) {
        const sock = sys.getenv("SEGEL_SOCKET") orelse "/tmp/segel.sock";
        return ipc.runCtlClient(sock, args[1]);
    }

    // Pure Clojure eval mode (unit tests & scripting without starting wlroots)
    if (args.len >= 2 and std.mem.eql(u8, args[0], "--eval")) {
        _ = try evalStr(args[1]);
        return;
    }

    // Headless E2E evaluation mode: boots real wlroots 0.20 headless compositor,
    // initializes segel.main, evaluates the test script, and tears down cleanly.
    // --drm-eval does the same on the DRM backend (WLR_BACKENDS=drm, WLR_DRM_DEVICES),
    // so a test can assert direct scanout, dmabuf feedback and overlay planes.
    const headless_eval = args.len >= 1 and std.mem.eql(u8, args[0], "--headless-eval");
    if (args.len >= 2 and (headless_eval or std.mem.eql(u8, args[0], "--drm-eval"))) {
        try natives.comp.init(if (headless_eval) .headless else .auto, limits.m1_phys_width, limits.m1_phys_height, limits.m1_scale);
        defer {
            db.closeDb();
            natives.comp.deinit();
        }
        _ = try evalStr("(segel.main/init-runtime!)");
        _ = try evalStr(args[1]);
        return;
    }

    var mode: comp_mod.BackendMode = .auto;
    var startup_cmd: ?[]const u8 = null;
    var greeter_config: ?[]const u8 = null;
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
        } else if (std.mem.eql(u8, a, "--greeter") and i + 1 < args.len) {
            i += 1;
            greeter_config = args[i];
        }
    }

    const login_session = mode == .auto and sys.getenv("WAYLAND_DISPLAY") == null;
    if (greeter_config) |cfg| return runGreeter(mode, cfg);
    if (login_session or sys.getenv("SEGEL_LOG") != null) openSessionLog();

    try natives.comp.init(mode, limits.m1_phys_width, limits.m1_phys_height, limits.m1_scale);
    defer {
        db.closeDb();
        natives.comp.deinit();
    }

    std.debug.print("segel ready: WAYLAND_DISPLAY={s} SEGEL_SOCKET={s}\n", .{
        natives.comp.socketName(),
        natives.comp.ipc.pathSlice(),
    });

    if (startup_cmd) |cmd| {
        var buf: [512]u8 = undefined;
        const form = std.fmt.bufPrint(&buf, "(segel.default/spawn! \"sh\" \"-c\" \"{s}\")", .{cmd}) catch "";
        if (form.len > 0) _ = evalStr(form) catch {};
    }

    _ = try evalStr("(segel.main/main)");
}

/// The greeter: no control socket, D-Bus, user config or database; its
/// launcher keeps its stderr. segel.greeter/main returns when the session is
/// started (exit 0, greetd runs it next) or segel is told to quit.
fn runGreeter(mode: comp_mod.BackendMode, config: []const u8) anyerror!void {
    natives.comp.greeter = true;
    try natives.comp.init(mode, limits.m1_phys_width, limits.m1_phys_height, limits.m1_scale);
    defer natives.comp.deinit();
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.writeAll("(segel.greeter/main ");
    try std.json.Stringify.encodeJsonString(config, .{}, &w);
    try w.writeAll(")");
    _ = try evalStr(w.buffered());
}

pub fn main(init: std.process.Init.Minimal) !void {
    if (sys.getenv("SEGEL_AS_FBB") != null) return snabb.main(init);
    snabb.embed = .{
        .init = initImage,
        .main = entry,
        .libs = &libs,
    };
    return snabb.main(init);
}
