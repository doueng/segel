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
//!   segel reload [DIR]        load this binary's segel.* namespaces (or DIR/segel/*.clj)
//!                             into the running segel, live (docs/upgrade.html)
//!   segel restart             restart the running segel in place: the login stays
//!                             (segel-session starts the newest segel)
//!   segel --build-info        {:core ID :clj ID}: two builds with one :core differ
//!                             only in Clojure, which segel reload applies live;
//!                             a running segel answers (segel.main/build-info)
//!   segel --greeter CONFIG    the login screen greetd runs (segel.greeter); with
//!                             --headless or --nested for tests
const std = @import("std");
const sys = @import("sys");
const snabb = @import("snabb");
const api = snabb.api;
const limits = @import("limits.zig");
const comp_mod = @import("hal/backend.zig").comp_mod;
const natives = @import("bridge/natives.zig");
const ipc = @import("bridge/ipc.zig");
const db = @import("bridge/db.zig");
const build_info = @import("build_info");

const libs = [_]snabb.Lib{
    .{ .name = "segel.layout", .src = @embedFile("clj/segel/layout.clj") },
    .{ .name = "segel.state", .src = @embedFile("clj/segel/state.clj") },
    .{ .name = "segel.clipboard", .src = @embedFile("clj/segel/clipboard.clj") },
    .{ .name = "segel.keys", .src = @embedFile("clj/segel/keys.clj") },
    .{ .name = "segel.ui", .src = @embedFile("clj/segel/ui.clj") },
    .{ .name = "segel.compat", .src = @embedFile("clj/segel/compat.clj") },
    .{ .name = "segel.facts", .src = @embedFile("clj/segel/facts.clj") },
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
        \\         'segel.ui 'segel.compat 'segel.facts 'segel.levels 'segel.default 'segel.main
        \\         'segel.greeter)
    );
}

/// `segel reload [DIR]`: segel's own namespaces, in load order, into the
/// running segel: this binary's, or DIR/segel/NAME.clj for a checkout's
/// src/clj. Then segel re-reads init.clj and redraws. Zig changes need
/// `segel restart`.
fn runReload(args: []const [:0]const u8) !void {
    const sock = sys.getenv("SEGEL_SOCKET") orelse "/tmp/segel.sock";
    var reply: [4096]u8 = undefined;
    var failed = false;
    var form: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer form.deinit();
    var srcs: [libs.len]snabb.Lib = libs;
    if (args.len >= 2) for (&srcs) |*l| {
        var pbuf: [1024]u8 = undefined;
        const path = try std.fmt.bufPrint(&pbuf, "{s}/segel/{s}.clj", .{ args[1], l.name["segel.".len..] });
        l.src = std.Io.Dir.cwd().readFileAlloc(sys.io(), path, std.heap.page_allocator, .unlimited) catch |e| {
            std.debug.print("segel reload: cannot read {s}: {s}\n", .{ path, @errorName(e) });
            std.process.exit(1);
        };
    };
    for (srcs) |l| {
        form.clearRetainingCapacity();
        const w = &form.writer;
        try w.writeAll("(segel.main/reload-ns! ");
        try std.json.Stringify.encodeJsonString(l.name, .{}, w);
        try w.writeAll(" ");
        try std.json.Stringify.encodeJsonString(l.src, .{}, w);
        try w.writeAll(")");
        const r = ipc.ctlRequest(sock, form.written(), &reply) catch |e| {
            std.debug.print("segel reload: cannot reach segel at {s}: {s}\n", .{ sock, @errorName(e) });
            std.process.exit(1);
        };
        if (!std.mem.eql(u8, r, ":ok")) failed = true;
        std.debug.print("{s}: {s}\n", .{ l.name, r });
    }
    // A reload that failed part way runs a mix: its id matches no build.
    var id_buf: [32]u8 = undefined;
    var after_buf: [96]u8 = undefined;
    const after = try std.fmt.bufPrint(&after_buf, "(segel.main/after-reload! \"{s}{s}\")", .{
        if (failed) "partial-" else "",
        cljId(&srcs, &id_buf),
    });
    const r = try ipc.ctlRequest(sock, after, &reply);
    std.debug.print("config and scene: {s}\n", .{r});
    if (failed) std.process.exit(1);
}

/// The id of segel's Clojure sources LS: 16 hex digits of SHA-256 over each
/// namespace's name and source, in load order.
fn cljId(ls: []const snabb.Lib, out: *[32]u8) []const u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    for (ls) |l| {
        h.update(l.name);
        h.update(&.{0});
        h.update(l.src);
        h.update(&.{0});
    }
    var d: [32]u8 = undefined;
    h.final(&d);
    out[0..16].* = std.fmt.bytesToHex(d[0..8].*, .lower);
    return out[0..16];
}

/// {:core ID :clj ID} of this binary (segel --build-info).
fn buildInfo(out: []u8) []const u8 {
    var id_buf: [32]u8 = undefined;
    return std.fmt.bufPrint(out, "{{:core \"{s}\" :clj \"{s}\"}}", .{ build_info.core_id, cljId(&libs, &id_buf) }) catch unreachable;
}

/// Tells the Clojure side which build it runs: (segel.main/build-info).
fn setBuild() void {
    var info_buf: [96]u8 = undefined;
    var form_buf: [160]u8 = undefined;
    const form = std.fmt.bufPrint(&form_buf, "(reset! segel.main/build {s})", .{buildInfo(&info_buf)}) catch return;
    _ = evalStr(form) catch {};
}

fn entry(args: []const [:0]const u8) anyerror!void {
    // Subcommand: `segel ctl EXPR` (zero compositor boot, talks straight to socket)
    if (args.len >= 2 and std.mem.eql(u8, args[0], "ctl")) {
        const sock = sys.getenv("SEGEL_SOCKET") orelse "/tmp/segel.sock";
        return ipc.runCtlClient(sock, args[1]);
    }
    if (args.len >= 1 and std.mem.eql(u8, args[0], "reload")) return runReload(args);
    if (args.len >= 1 and std.mem.eql(u8, args[0], "--build-info")) {
        var buf: [96]u8 = undefined;
        std.debug.print("{s}\n", .{buildInfo(&buf)});
        return;
    }
    if (args.len >= 1 and std.mem.eql(u8, args[0], "restart")) {
        const sock = sys.getenv("SEGEL_SOCKET") orelse "/tmp/segel.sock";
        return ipc.runCtlClient(sock, "(segel.main/restart!)");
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
        setBuild();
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

    setBuild();
    if (login_session) _ = try evalStr("(segel.facts/live-session!)");
    _ = try evalStr("(segel.main/main)");
    // (segel.main/restart!): segel-session starts segel again, the login stays.
    if (try evalStr("@segel.main/restart-requested") == .true) {
        db.closeDb();
        natives.comp.deinit();
        std.debug.print("segel: restart requested, exiting {d}\n", .{restart_exit});
        std.process.exit(restart_exit);
    }
}

/// The exit status that asks segel-session to start segel again.
const restart_exit: u8 = 75;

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
