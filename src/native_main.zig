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
const egl = @import("native/egl_gles.zig");
const smoke = @import("native/smoke.zig");
const drm_probe = @import("native/drm_probe.zig");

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

/// Render the smoke scene (native/smoke.zig) offscreen with `mode`, print
/// what came out, optionally write it as a binary PPM, and fail unless the
/// pixels show both the SHM window and the SGTG v2 frame.
fn runDrmProbe(card: []const u8, frames: u64) !void {
    if (!egl.enabled) {
        writeStdout("segel-native drm probe: needs a -Dnative_gpu=true build\n");
        return error.NoGpu;
    }
    const r = try drm_probe.run(card, if (frames == 0) 120 else frames);
    var buf: [1024]u8 = undefined;
    const line = std.fmt.bufPrint(&buf,
        "card={s} atomic={} connector={d} crtc={d} primary_plane={d} overlay_plane={d} mode={d}x{d}@{d}\n" ++
            "modeset_ok={} frames={d} submitted={d} completed={d} failed={d}\n" ++
            "in_fences={d} out_fences={d} out_fences_signaled={d} overlay_frames={d}\n" ++
            "flip_seq={d}..{d} elapsed_ms={d}\n",
        .{ card, r.atomic, r.connector_id, r.crtc_id, r.primary_plane, r.overlay_plane, r.width, r.height, r.refresh, r.modeset_ok, r.frames, r.submitted, r.completed, r.failed, r.in_fences, r.out_fences, r.out_fences_signaled, r.overlay_frames, r.first_seq, r.last_seq, r.elapsed_ms },
    ) catch "segel-native drm probe: report overflow\n";
    writeStdout(line);
    if (!r.ok()) {
        writeStdout("segel-native drm probe: FAIL\n");
        return error.ProbeFailed;
    }
    writeStdout("segel-native drm probe: OK\n");
}

fn runRenderSmoke(mode: native_comp.RenderMode, width: u32, height: u32, dump_path: ?[]const u8) !void {
    if (width < smoke.MIN_W or height < smoke.MIN_H or width > 8192 or height > 8192) {
        writeStdout("segel-native render smoke: --size must be between 200x100 and 8192x8192\n");
        return error.InvalidSize;
    }
    const gpa = std.heap.page_allocator;
    const comp = try gpa.create(native_comp.NativeCompositor);
    defer gpa.destroy(comp);
    comp.initHeadless(.{ .output_w = @intCast(width), .output_h = @intCast(height), .output_scale = 1, .render = mode }) catch |e| {
        var b: [256]u8 = undefined;
        writeStdout(std.fmt.bufPrint(&b, "segel-native render smoke: renderer init failed: {s}{s}\n", .{ @errorName(e), if (e == error.NativeGpuDisabled) " (build with -Dnative_gpu=true)" else "" }) catch "init failed\n");
        return e;
    };
    defer comp.deinit();

    const pixels = try gpa.alloc(u32, @as(usize, width) * height);
    defer gpa.free(pixels);
    const r = try smoke.run(comp, pixels);

    var b: [768]u8 = undefined;
    const renderer = if (mode == .gpu) comp.out.gpu.rendererName() else "SoftRaster (pure Zig)";
    const platform = if (mode == .gpu) @tagName(comp.out.gpu.platform) else "cpu";
    writeStdout(std.fmt.bufPrint(&b, "segel-native render smoke: renderer={s} platform={s} output={d}x{d} cmds={d} skipped={d} nonblack={d} shm=0x{X:0>8} sgtg_bg=0x{X:0>8} cell=0x{X:0>8} rect=0x{X:0>8} releases={d}\n", .{
        renderer, platform, r.width, r.height, r.frame.cmds, r.frame.skipped, r.nonblack, r.shm_px, r.sgtg_bg_px, r.cell_px, r.rect_px, r.buffer_releases,
    }) catch "\n");
    if (dump_path) |path| try writePpm(path, pixels, width, height);
    if (!r.ok()) {
        writeStdout("segel-native render smoke: FAIL (pixels do not match the scene)\n");
        return error.SmokeFailed;
    }
    const oracle = try gpa.alloc(u32, @as(usize, width) * height);
    defer gpa.free(oracle);
    const g = try smoke.runGlass(&comp.out, pixels, oracle);
    writeStdout(std.fmt.bufPrint(&b, "segel-native glass smoke: contrast_out={d} contrast_in={d} mid_in={d} rim_tl={d} rim_br={d} vs_soft max={d} mean={d:.2}\n", .{ g.contrast_out, g.contrast_in, g.mid_in, g.rim_tl, g.rim_br, g.max_diff, g.mean_diff }) catch "\n");
    if (dump_path) |path| {
        var gp: [512]u8 = undefined;
        try writePpm(std.fmt.bufPrint(&gp, "{s}.glass.ppm", .{path}) catch path, pixels, width, height);
    }
    if (!g.ok()) {
        writeStdout("segel-native glass smoke: FAIL (no blur, no rim, or far from SoftRaster)\n");
        return error.SmokeFailed;
    }
    writeStdout("segel-native render smoke: OK\n");
}

fn writePpm(path: []const u8, pixels: []const u32, width: u32, height: u32) !void {
    var z: [256]u8 = @splat(0);
    if (path.len >= z.len) return error.NameTooLong;
    @memcpy(z[0..path.len], path);
    const rc = linux.open(@ptrCast(&z), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644);
    if (linux.errno(rc) != .SUCCESS) return error.OpenFailed;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    var hdr: [64]u8 = undefined;
    const h = try std.fmt.bufPrint(&hdr, "P6\n{d} {d}\n255\n", .{ width, height });
    _ = linux.write(fd, h.ptr, h.len);
    var row: [3 * 4096]u8 = undefined;
    if (width > 4096) return error.TooWide;
    for (0..height) |y| {
        for (0..width) |x| {
            const p = pixels[y * width + x];
            row[x * 3 + 0] = @truncate(p >> 16);
            row[x * 3 + 1] = @truncate(p >> 8);
            row[x * 3 + 2] = @truncate(p);
        }
        _ = linux.write(fd, &row, width * 3);
    }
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
    var drm_card: ?[]const u8 = null; // auto-detect a KMS card
    var layout: keymap.Layout = .us;
    var render_smoke: ?native_comp.RenderMode = null;
    var dump_path: ?[]const u8 = null;
    var smoke_w: u32 = 640;
    var smoke_h: u32 = 400;
    var drm_probe_card: ?[]const u8 = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            writeStdout(
                "segel-native: pure Zig + Malm Wayland compositor (zero C libraries)\n" ++
                    "  --headless             headless mode (default)\n" ++
                    "  --drm [CARD]           bare-metal DRM/KMS (default: first KMS card) + seatd or elogind + evdev\n" ++
                    "  --drm-probe [CARD]     modeset + N page flips with fences on CARD (default /dev/dri/card2), report, exit\n" ++
                    "  --socket PATH          Wayland listening socket path\n" ++
                    "  --sgtg2-socket PATH    SGTG v2 socket path\n" ++
                    "  --layout us|se         keyboard layout\n" ++
                    "  --frames N             exit after N loop ticks (0 = run until SIGINT/SIGTERM)\n" ++
                    "  --self-test            verify Wayland wire + epoll stack and exit\n" ++
                    "  --headless-egl         render an SHM + SGTG v2 frame with EGL/GLES2 offscreen, check pixels, exit\n" ++
                    "  --headless-soft        the same scene with the pure-Zig SoftRaster\n" ++
                    "  --size WxH             smoke output size (default 640x400)\n" ++
                    "  --dump PATH            write the smoke frame as a binary PPM\n",
            );
            return;
        } else if (std.mem.eql(u8, a, "--self-test")) {
            self_test = true;
        } else if (std.mem.eql(u8, a, "--headless-egl")) {
            render_smoke = .gpu;
        } else if (std.mem.eql(u8, a, "--headless-soft")) {
            render_smoke = .soft;
        } else if (std.mem.eql(u8, a, "--dump") and i + 1 < args.len) {
            i += 1;
            dump_path = args[i];
        } else if (std.mem.eql(u8, a, "--size") and i + 1 < args.len) {
            i += 1;
            var it = std.mem.splitScalar(u8, args[i], 'x');
            smoke_w = std.fmt.parseInt(u32, it.next() orelse "", 10) catch smoke_w;
            smoke_h = std.fmt.parseInt(u32, it.next() orelse "", 10) catch smoke_h;
        } else if (std.mem.eql(u8, a, "--drm-probe")) {
            drm_probe_card = "/dev/dri/card2";
            if (i + 1 < args.len and !std.mem.startsWith(u8, args[i + 1], "-")) {
                i += 1;
                drm_probe_card = args[i];
            }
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
    if (render_smoke) |m| return runRenderSmoke(m, smoke_w, smoke_h, dump_path);
    if (drm_probe_card) |c| return runDrmProbe(c, max_frames);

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
