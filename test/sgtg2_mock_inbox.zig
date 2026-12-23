//! Stage 0 Standalone SGTG v2 Mock *varv inbox* Client.
//!
//! Connects to `$SGTG2_SOCKET`, allocates a sealed memfd slab + wake eventfd +
//! 2 sealed RGBA8888 image memfds, attaches them via SCM_RIGHTS, and animates
//! 60 Hz fractional smooth scroll across proportional headings, monospace code,
//! a structured TableDesc, and 2 GPU-composited images.
//!
//! SGTG2_FRAMES (60) frames, SGTG2_INTERVAL_MS (0) apart, tagged SGTG2_TAG
//! (sgtg2-mock-inbox). With SGTG2_HOLD=1 it waits for a line on stdin after
//! the first frame, so a test starts the burst when it is ready to count it,
//! and stays attached after the last until stdin closes, so the test can watch
//! an idle attached surface and then a detach.
const std = @import("std");
const linux = std.os.linux;
const sgtg2 = @import("sgtg2");
const sys = @import("sys");

fn createGradientImage(w: u32, h: u32, r_bias: u8, g_bias: u8, b_bias: u8) !i32 {
    const bytes = @as(usize, w) * @as(usize, h) * 4;
    const fd = try sgtg2.createSealedMemfd("sgtg2-img", bytes);
    errdefer _ = linux.close(fd);
    const rc = linux.mmap(null, bytes, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
    if (@as(isize, @bitCast(rc)) < 0) return error.MmapFailed;
    const ptr: [*]u8 = @ptrFromInt(rc);
    defer _ = linux.munmap(ptr, bytes);
    for (0..h) |y| {
        for (0..w) |x| {
            const o = (y * w + x) * 4;
            ptr[o + 0] = r_bias +% @as(u8, @truncate((x * 255) / w));
            ptr[o + 1] = g_bias +% @as(u8, @truncate((y * 255) / h));
            ptr[o + 2] = b_bias;
            ptr[o + 3] = 255;
        }
    }
    return fd;
}

pub fn main() !void {
    const sock_path = sys.getenv("SGTG2_SOCKET") orelse {
        std.debug.print("SGTG2_SOCKET not set\n", .{});
        return;
    };
    const sfd_rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (@as(isize, @bitCast(sfd_rc)) < 0) return error.SocketFailed;
    const sfd: i32 = @intCast(sfd_rc);
    defer _ = linux.close(sfd);

    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    if (sock_path.len >= addr.path.len) return error.PathTooLong;
    @memcpy(addr.path[0..sock_path.len], sock_path);
    if (@as(isize, @bitCast(linux.connect(sfd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un)))) < 0) {
        return error.ConnectFailed;
    }

    const slab_fd = try sgtg2.createSealedMemfd("sgtg2-mock-inbox", @sizeOf(sgtg2.Sgtg2Slab));
    defer _ = linux.close(slab_fd);
    const wake_fd = try sgtg2.createWakeEventfd();
    defer _ = linux.close(wake_fd);
    const slab = try sgtg2.mmapSlabReadWrite(slab_fd);
    defer sgtg2.munmapSlab(slab);

    var attach: sgtg2.AttachSurfacePayload = .{ .surface_id = 0x56415256, .wl_surface_id = 0, .flags = 0 };
    const tag = sys.getenv("SGTG2_TAG") orelse "sgtg2-mock-inbox";
    if (tag.len > attach.tag.len) return error.TagTooLong;
    @memcpy(attach.tag[0..tag.len], tag);
    try sgtg2.sendMsgWithFds(sfd, .{ .opcode = @intFromEnum(sgtg2.KajOp.attach_surface), .req_id = 1 }, std.mem.asBytes(&attach), &.{ slab_fd, wake_fd });

    // Attach 2 inline 256x256 RGBA images (simulating varv-images PNG decode)
    const img1 = try createGradientImage(256, 256, 40, 80, 180);
    defer _ = linux.close(img1);
    const img2 = try createGradientImage(256, 256, 180, 90, 60);
    defer _ = linux.close(img2);
    for ([_]struct { id: u32, fd: i32 }{ .{ .id = 1, .fd = img1 }, .{ .id = 2, .fd = img2 } }) |im| {
        const ip = sgtg2.AttachImagePayload{
            .surface_id = attach.surface_id,
            .image_id = im.id,
            .width = 256,
            .height = 256,
            .stride = 256 * 4,
            .fmt = @intFromEnum(sgtg2.ImagePixelFmt.rgba8888),
            .kind = @intFromEnum(sgtg2.ImageFdKind.memfd),
        };
        try sgtg2.sendMsgWithFds(sfd, .{ .opcode = @intFromEnum(sgtg2.KajOp.attach_image), .req_id = im.id + 1 }, std.mem.asBytes(&ip), &.{im.fd});
    }

    var writer = sgtg2.SlabWriter.init(slab, attach.surface_id);
    slab.hdr.phys_w = 1280;
    slab.hdr.phys_h = 800;
    slab.hdr.base_font_px = 20;
    slab.hdr.cell_w = 12;
    slab.hdr.cell_h = 24;

    const lines = [_]struct { text: []const u8, px: u16, face: sgtg2.FontFaceId, fg: u32 }{
        .{ .text = "*varv inbox* — SGTG v2 Native Proportional Prose", .px = 28, .face = .prose_bold, .fg = 0xFFE5E9F0 },
        .{ .text = "Zero PTY escapes, zero double VT parsing, direct AGX GPU textures.", .px = 22, .face = .prose_italic, .fg = 0xFF9AA7B8 },
        .{ .text = "(-> *1 (filter #(> (:size %) 1024)) (take 5))", .px = 20, .face = .mono_regular, .fg = 0xFF88C0D0 },
    };

    const frames = envInt("SGTG2_FRAMES", 60);
    const interval_ms = envInt("SGTG2_INTERVAL_MS", 0);
    const hold = sys.getenv("SGTG2_HOLD") != null;
    var stdin_buf: [64]u8 = undefined;
    // Smooth fractional scroll, 0.5 px per frame.
    for (0..frames) |f| {
        if (f == 1 and hold and @as(isize, @bitCast(linux.read(0, &stdin_buf, stdin_buf.len))) <= 0) return;
        if (f > 0 and interval_ms > 0) sleepMs(interval_ms);
        const slot = writer.beginFrame();
        slot.meta = .{
            .flags = sgtg2.FLAG_READY | sgtg2.FLAG_FOCUSED | sgtg2.FLAG_OPAQUE | sgtg2.FLAG_FULL_DAMAGE,
            .cols = 0,
            .rows = 0,
            .scroll_y_px = @as(f32, @floatFromInt(f)) * 0.5,
            .bg_rgba = 0xFF141820,
            .fg_rgba = 0xFFE5E9F0,
        };
        var uoff: u32 = 0;
        for (lines, 0..) |ln, i| {
            @memcpy(slot.utf8_arena[uoff .. uoff + ln.text.len], ln.text);
            slot.spans[i] = .{
                .x_px = 24.0,
                .y_px = @floatFromInt(48 + i * 38),
                .utf8_off = uoff,
                .utf8_len = @intCast(ln.text.len),
                .font_px = ln.px,
                .face_id = @intFromEnum(ln.face),
                .flags = sgtg2.SPAN_APPLY_SCROLL,
                .fg_rgba = ln.fg,
            };
            uoff += @intCast(ln.text.len);
        }
        slot.meta.utf8_len = uoff;
        slot.meta.span_count = lines.len;
        slot.meta.image_count = 2;
        slot.images[0] = .{ .image_id = 1, .layer = 1, .flags = sgtg2.IMG_APPLY_SCROLL | sgtg2.IMG_ROUNDED_CLIP, .dst_x = 24, .dst_y = 180, .dst_w = 256, .dst_h = 256, .radius_px = 12 };
        slot.images[1] = .{ .image_id = 2, .layer = 1, .flags = sgtg2.IMG_APPLY_SCROLL | sgtg2.IMG_ROUNDED_CLIP, .dst_x = 304, .dst_y = 180, .dst_w = 256, .dst_h = 256, .radius_px = 12 };
        _ = writer.commitFrame();
        sgtg2.signalWake(wake_fd);
    }
    std.debug.print("sgtg2-mock: published {d}\n", .{frames});
    if (hold) {
        while (@as(isize, @bitCast(linux.read(0, &stdin_buf, stdin_buf.len))) > 0) {}
    }
}

fn envInt(name: []const u8, default: usize) usize {
    const v = sys.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, v, 10) catch default;
}

fn sleepMs(ms: usize) void {
    var ts: linux.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * 1_000_000) };
    _ = linux.nanosleep(&ts, null);
}
