//! Standalone Native Zig + Malm Compositor Executable (`segel-native`, `-Dbackend=native`).
//!
//! Built with ZERO C libraries (`link_libc = false`, zero wlroots, zero
//! wayland-server, zero libinput, zero xkbcommon, zero pixman-1, zero libdrm,
//! zero wayland-scanner).
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys");
const native_comp = @import("hal/native_compositor.zig");
const wl_server = @import("native/wl_server.zig");
const keymap = @import("input/keymap_malm.zig");

var stop_requested: bool = false;

fn onSignal(_: linux.SIG) callconv(.c) void {
    @as(*volatile bool, &stop_requested).* = true;
}

fn installSignalHandlers() void {
    const sa: linux.Sigaction = .{
        .handler = .{ .handler = &onSignal },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    _ = linux.sigaction(.INT, &sa, null);
    _ = linux.sigaction(.TERM, &sa, null);
}

fn writeStdout(msg: []const u8) void {
    _ = linux.write(1, msg.ptr, msg.len);
}

fn runSelfTest() !void {
    const gpa = std.heap.page_allocator;
    const comp = try gpa.create(native_comp.NativeCompositor);
    defer gpa.destroy(comp);

    try comp.initHeadless(.{
        .output_w = 2560,
        .output_h = 1600,
        .output_scale = 2,
        .layout = .se,
    });
    defer comp.deinit();

    var sv: [2]i32 = undefined;
    if (linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0, &sv) != 0) {
        return error.SocketPairFailed;
    }
    defer _ = linux.close(sv[1]);

    _ = comp.wl.addClientFd(sv[0]) orelse return error.ClientAddFailed;

    var w: wl_server.WlWriter = .{};
    w.putU32(2);
    const msg = w.finish(1, 1); // wl_display.get_registry(2)
    _ = linux.write(sv[1], msg.ptr, msg.len);

    const st = comp.stepOnce(0);
    if (st.frame_number != 1) return error.UnexpectedFrameCount;

    var rx: [2048]u8 = undefined;
    const rn = linux.read(sv[1], &rx, rx.len);
    if (@as(isize, @bitCast(rn)) <= 32) return error.NoGlobalsReceived;

    writeStdout("segel-native self-test: OK (zero C libraries, pure Zig + Malm)\n");
}

pub fn main(init: std.process.Init.Minimal) !void {
    sys.setEnviron(init.environ);
    installSignalHandlers();

    const gpa = std.heap.page_allocator;
    const args = try init.args.toSlice(gpa);

    var headless = true;
    var self_test = false;
    var max_frames: u64 = 0;
    var sock_path: ?[]const u8 = null;
    var sgtg2_path: ?[]const u8 = null;
    var drm_card: []const u8 = "/dev/dri/card0";
    var layout: keymap.Layout = .us;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            writeStdout(
                "segel-native: pure Zig + Malm Wayland compositor (zero C libraries)\n" ++
                    "  --headless             headless mode (default)\n" ++
                    "  --drm [CARD]           bare-metal DRM/KMS + seatd + evdev\n" ++
                    "  --socket PATH          Wayland listening socket path\n" ++
                    "  --sgtg2-socket PATH    SGTG v2 socket path\n" ++
                    "  --layout us|se         keyboard layout\n" ++
                    "  --frames N             exit after N loop ticks (0 = run until SIGINT/SIGTERM)\n" ++
                    "  --self-test            verify Wayland wire + epoll stack and exit\n",
            );
            return;
        } else if (std.mem.eql(u8, a, "--self-test")) {
            self_test = true;
        } else if (std.mem.eql(u8, a, "--headless")) {
            headless = true;
        } else if (std.mem.eql(u8, a, "--drm")) {
            headless = false;
            if (i + 1 < args.len and !std.mem.startsWith(u8, args[i + 1], "-")) {
                i += 1;
                drm_card = args[i];
            }
        } else if (std.mem.eql(u8, a, "--socket") and i + 1 < args.len) {
            i += 1;
            sock_path = args[i];
        } else if (std.mem.eql(u8, a, "--sgtg2-socket") and i + 1 < args.len) {
            i += 1;
            sgtg2_path = args[i];
        } else if (std.mem.eql(u8, a, "--layout") and i + 1 < args.len) {
            i += 1;
            if (std.mem.eql(u8, args[i], "se")) layout = .se else layout = .us;
        } else if (std.mem.eql(u8, a, "--frames") and i + 1 < args.len) {
            i += 1;
            max_frames = std.fmt.parseInt(u64, args[i], 10) catch 0;
        }
    }

    if (self_test) return runSelfTest();

    var default_wl_buf: [108]u8 = undefined;
    var default_sgtg2_buf: [256]u8 = undefined;
    const xdg = sys.getenv("XDG_RUNTIME_DIR") orelse "/tmp";
    const pid = linux.getpid();
    const wl_path = sock_path orelse (std.fmt.bufPrint(&default_wl_buf, "{s}/segel-native-{d}", .{ xdg, pid }) catch "/tmp/segel-native.sock");
    const sg_path = sgtg2_path orelse (std.fmt.bufPrint(&default_sgtg2_buf, "{s}/segel-native-sgtg2-{d}.sock", .{ xdg, pid }) catch "/tmp/segel-native-sgtg2.sock");

    const comp = try gpa.create(native_comp.NativeCompositor);
    defer gpa.destroy(comp);

    const cfg: native_comp.Config = .{
        .wayland_sock_path = wl_path,
        .sgtg2_sock_path = sg_path,
        .drm_card_path = drm_card,
        .layout = layout,
    };

    if (headless) {
        try comp.initHeadless(cfg);
    } else {
        try comp.initDrm(cfg);
    }
    defer {
        comp.deinit();
        var wl_z: [108]u8 = @splat(0);
        if (wl_path.len < wl_z.len) {
            @memcpy(wl_z[0..wl_path.len], wl_path);
            _ = linux.unlink(@ptrCast(&wl_z));
        }
    }

    var ready_buf: [512]u8 = undefined;
    if (std.fmt.bufPrint(&ready_buf, "segel-native ready: WAYLAND_DISPLAY={s} SGTG2_SOCKET={s}\n", .{ wl_path, comp.sgtg2.socketPath() })) |line| {
        writeStdout(line);
    } else |_| {}

    while (!@as(*volatile bool, &stop_requested).*) {
        const st = comp.stepOnce(16);
        if (max_frames > 0 and st.frame_number >= max_frames) break;
    }
}
