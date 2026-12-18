//! The native render smoke: a real wl_shm client (over a socketpair, the
//! same wire path as any app) and a real SGTG v2 slab frame, composed by
//! NativeCompositor's OutputRenderer and read back. `segel-native
//! --headless-egl` runs it on the GPU (-Dnative_gpu), `--headless-soft` and
//! src/tests.zig on SoftRaster.
//!
//! Layout on a W x H output: the SHM window (solid `shm_argb`) is the only
//! toplevel, so it covers the output; the SGTG v2 frame is drawn over the
//! right half: background `sgtg_bg`, a 3x1 row of cells "SG2" (white text
//! when system fonts load) on `cell_bg`, and a rounded LayerRect of `rect_fill`.
const std = @import("std");
const linux = std.os.linux;
const sgtg2 = @import("sgtg2");
const native_comp = @import("../hal/native_compositor.zig");
const wl_server = @import("wl_server.zig");
const session = @import("session.zig");

pub const shm_argb: u32 = 0xFFE04030;
/// SGTG colours are 0xAABBGGRR (red in the low byte).
pub const sgtg_bg: u32 = 0xFF603010; // rgb(16, 48, 96)
pub const cell_bg: u32 = 0xFF20A020; // rgb(32, 160, 32)
pub const rect_fill: u32 = 0xFF00D0F0; // rgb(240, 208, 0)

pub const BUF_W = 64;
pub const BUF_H = 64;
/// Smallest output the scene fits in: the rect sits at (half + 40..80, 60..90) and
/// the SGTG background is sampled 8 px above the bottom edge.
pub const MIN_W = 200;
pub const MIN_H = 100;

pub const Result = struct {
    width: u32,
    height: u32,
    /// Pixels that are not the clear colour's black (any composed content).
    nonblack: usize,
    /// Output pixel inside the SHM window (left half).
    shm_px: u32,
    /// Output pixel on the SGTG v2 frame background (right half, below the cells).
    sgtg_bg_px: u32,
    /// Output pixel on the first SGTG v2 cell background (its top-left corner, clear of the glyph).
    cell_px: u32,
    /// Output pixel at the centre of the SGTG v2 LayerRect.
    rect_px: u32,
    frame: native_comp.FrameReport,
    /// How many wl_buffer.release the client got (the SHM commit round trip).
    buffer_releases: usize,

    /// The scene's colours, compared on RGB (a GPU may round by one).
    pub fn ok(self: Result) bool {
        return self.frame.rendered and self.nonblack > 0 and
            near(self.shm_px, shm_argb) and near(self.sgtg_bg_px, argbOf(sgtg_bg)) and
            near(self.cell_px, argbOf(cell_bg)) and near(self.rect_px, argbOf(rect_fill));
    }
};

/// 0xAABBGGRR -> 0xAARRGGBB.
pub fn argbOf(rgba: u32) u32 {
    return (rgba & 0xFF00FF00) | ((rgba & 0xFF) << 16) | ((rgba >> 16) & 0xFF);
}

pub fn near(a: u32, b: u32) bool {
    inline for (.{ 0, 8, 16 }) |sh| {
        const x: i32 = @intCast((a >> sh) & 0xFF);
        const y: i32 = @intCast((b >> sh) & 0xFF);
        if (@abs(x - y) > 2) return false;
    }
    return true;
}

fn send(fd: i32, bytes: []const u8) void {
    _ = linux.write(fd, bytes.ptr, bytes.len);
}

fn bind(fd: i32, name: u32, iface: []const u8, ver: u32, new_id: u32) void {
    var w: wl_server.WlWriter = .{};
    w.putU32(name);
    w.putString(iface);
    w.putU32(ver);
    w.putU32(new_id);
    send(fd, w.finish(2, 0));
}

/// Read and count wl_buffer.release events for object `buffer_id` (fds the server sends are closed).
fn drain(fd: i32, buffer_id: u32) usize {
    var releases: usize = 0;
    var raw: [16384]u8 = undefined;
    var len: usize = 0;
    while (len < raw.len) {
        var iov = [1]std.posix.iovec{.{ .base = raw[len..].ptr, .len = raw.len - len }};
        var ctrl: [256]u8 align(8) = undefined;
        var msg: linux.msghdr = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &ctrl, .controllen = ctrl.len, .flags = 0 };
        const rc = linux.recvmsg(fd, &msg, linux.MSG.DONTWAIT | linux.MSG.CMSG_CLOEXEC);
        if (linux.errno(rc) != .SUCCESS or rc == 0) break;
        len += rc;
        // SCM_RIGHTS fds (keymaps) are not needed here.
        var off: usize = 0;
        while (off + 16 <= msg.controllen) {
            const clen = std.mem.readInt(usize, ctrl[off..][0..8], .little);
            if (clen < 16 or off + clen > msg.controllen) break;
            var p = off + 16;
            while (p + 4 <= off + clen) : (p += 4) _ = linux.close(std.mem.readInt(i32, ctrl[p..][0..4], .little));
            off += (clen + 7) & ~@as(usize, 7);
        }
    }
    var pos: usize = 0;
    while (pos + 8 <= len) {
        const oid = std.mem.readInt(u32, raw[pos..][0..4], .little);
        const sop = std.mem.readInt(u32, raw[pos + 4 ..][0..4], .little);
        const size: usize = sop >> 16;
        if (size < 8 or pos + size > len) break;
        if (oid == buffer_id and (sop & 0xFFFF) == 0) releases += 1;
        pos += size;
    }
    return releases;
}

/// What the Liquid Glass scene (runGlass) measured.
pub const GlassResult = struct {
    /// Green spread across one 8 px stripe period: outside the pane, and
    /// inside it (past the bezel), where the Kawase blur must flatten it.
    contrast_out: u32,
    contrast_in: u32,
    /// Brightness mid-pane: the blurred half-white stripes read mid-grey
    /// (an empty or unblurred backdrop reads near black or white).
    mid_in: u32,
    /// Rim light: brightness just inside the top edge near the top-left
    /// corner, and just inside the bottom edge near the bottom-right one.
    rim_tl: u32,
    rim_br: u32,
    /// Largest and mean per-channel difference from SoftRaster's pixels of
    /// the same draw list (zero when the output is SoftRaster itself).
    max_diff: u32,
    mean_diff: f32,

    pub fn ok(self: GlassResult) bool {
        return self.contrast_out >= 200 and self.contrast_in * 8 <= self.contrast_out and
            self.mid_in >= 60 and self.mid_in <= 190 and
            self.rim_tl > self.rim_br + 40 and self.mean_diff <= 2.0 and self.max_diff <= 40;
    }
};

fn luma(p: u32) u32 {
    return (((p >> 16) & 0xFF) * 2 + ((p >> 8) & 0xFF) * 7 + (p & 0xFF)) / 10;
}

/// Liquid Glass on `out` (soft or gpu): black and white 4 px stripes over the
/// whole output, a rounded glass pane (default look) over the middle half
/// with a translucent card and the rim over it; read back into `pixels` and
/// compared with SoftRaster drawing the same list into `oracle`.
pub fn runGlass(out: *native_comp.OutputRenderer, pixels: []u32, oracle: []u32) !GlassResult {
    const dl = @import("draw_list.zig");
    const W = out.width;
    const H = out.height;
    if (out.mode == .none or W < MIN_W or H < MIN_H) return error.NoRenderer;
    const n = @as(usize, W) * H;
    if (pixels.len < n or oracle.len < n) return error.BufferTooSmall;
    const full: dl.Rect = .{ .w = @floatFromInt(W), .h = @floatFromInt(H) };
    out.list.reset(W, H, .{ .a = 1 });
    var x: u32 = 0;
    while (x < W) : (x += 8) out.list.addRect(.{ .rect = .{ .x = @floatFromInt(x), .w = 4, .h = full.h }, .fill = .{ .r = 1, .g = 1, .b = 1, .a = 1 }, .clip = full });
    const pane: dl.Rect = .{ .x = @floatFromInt(W / 4), .y = @floatFromInt(H / 4), .w = @floatFromInt(W / 2), .h = @floatFromInt(H / 2) };
    const g = out.list.addGlass(pane, 12, 1, dl.scaledGlass(.{}, 1), full) orelse return error.NoGlass;
    out.list.addRect(.{ .rect = pane, .radius = 12, .fill = .{ .r = 0.1, .g = 0.1, .b = 0.15, .a = 0.2 }, .clip = full });
    out.list.addGlassRim(g);
    const frame = out.render(null);
    if (!frame.rendered) return error.RenderFailed;
    if (!out.readback(pixels)) return error.ReadbackFailed;
    const t: dl.SoftTarget = .{ .pixels = oracle[0..n], .width = W, .height = H, .stride_px = W };
    _ = dl.rasterize(&out.list, &t, .{}, null);

    const spread = struct {
        fn f(p: []const u32, w: u32, x0: u32, y: u32) u32 {
            var lo: u32 = 255;
            var hi: u32 = 0;
            for (x0..x0 + 8) |xx| {
                const v = (p[@as(usize, y) * w + xx] >> 8) & 0xFF;
                lo = @min(lo, v);
                hi = @max(hi, v);
            }
            return hi - lo;
        }
    }.f;
    var max_diff: u32 = 0;
    var sum: u64 = 0;
    for (pixels[0..n], oracle[0..n]) |a, b| {
        inline for (.{ 0, 8, 16 }) |sh| {
            const d: u32 = @intCast(@abs(@as(i32, @intCast((a >> sh) & 0xFF)) - @as(i32, @intCast((b >> sh) & 0xFF))));
            max_diff = @max(max_diff, d);
            sum += d;
        }
    }
    const px0: u32 = W / 4;
    const py0: u32 = H / 4;
    const px1: u32 = px0 + W / 2;
    const py1: u32 = py0 + H / 2;
    return .{
        .contrast_out = spread(pixels, W, 0, H / 2),
        .contrast_in = spread(pixels, W, W / 2 - 4, H / 2),
        .mid_in = luma(pixels[@as(usize, H / 2) * W + W / 2]),
        .rim_tl = luma(pixels[@as(usize, py0) * W + px0 + 16]),
        .rim_br = luma(pixels[@as(usize, py1 - 1) * W + px1 - 17]),
        .max_diff = max_diff,
        .mean_diff = @floatCast(@as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(n * 3))),
    };
}

/// Run the scene on `comp` (initHeadless'd with a render mode) and read the
/// output back into `pixels` (at least output_w * output_h).
pub fn run(comp: *native_comp.NativeCompositor, pixels: []u32) !Result {
    const W: u32 = comp.out.width;
    const H: u32 = comp.out.height;
    if (comp.out.mode == .none or W < MIN_W or H < MIN_H) return error.NoRenderer;

    var sv: [2]i32 = undefined;
    if (linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0, &sv) != 0) return error.SocketPairFailed;
    defer _ = linux.close(sv[1]);
    _ = comp.wl.addClientFd(sv[0]) orelse return error.ClientAddFailed;

    var w: wl_server.WlWriter = .{};
    w.putU32(2);
    send(sv[1], w.finish(1, 1)); // wl_display.get_registry(2)
    _ = comp.stepOnce(0);
    _ = drain(sv[1], 0);
    bind(sv[1], wl_server.GlobalId.compositor, "wl_compositor", 6, 3);
    bind(sv[1], wl_server.GlobalId.shm, "wl_shm", 1, 5);
    bind(sv[1], wl_server.GlobalId.xdg_wm_base, "xdg_wm_base", 6, 6);

    w = .{};
    w.putU32(20);
    send(sv[1], w.finish(3, 0)); // wl_compositor.create_surface(20)
    w = .{};
    w.putU32(21);
    w.putU32(20);
    send(sv[1], w.finish(6, 2)); // xdg_wm_base.get_xdg_surface(21, 20)
    w = .{};
    w.putU32(22);
    send(sv[1], w.finish(21, 1)); // xdg_surface.get_toplevel(22)
    w = .{};
    w.putString("smoke");
    send(sv[1], w.finish(22, 2)); // set_title

    // A solid ARGB8888 buffer in a memfd pool.
    const size = BUF_W * BUF_H * 4;
    const shm_fd = try sgtg2.createSealedMemfd("segel-smoke-shm", size);
    defer _ = linux.close(shm_fd);
    var row: [BUF_W]u32 = @splat(shm_argb);
    for (0..BUF_H) |y| _ = linux.pwrite(shm_fd, std.mem.sliceAsBytes(&row).ptr, BUF_W * 4, @intCast(y * BUF_W * 4));
    w = .{};
    w.putU32(25);
    w.putI32(size);
    if (!session.sendWithOptionalFd(sv[1], w.finish(5, 0), shm_fd)) return error.SendFdFailed; // wl_shm.create_pool(25, fd, size)
    w = .{};
    w.putU32(26);
    w.putI32(0);
    w.putI32(BUF_W);
    w.putI32(BUF_H);
    w.putI32(BUF_W * 4);
    w.putU32(0); // ARGB8888
    send(sv[1], w.finish(25, 0)); // create_buffer(26, ...)
    w = .{};
    w.putU32(26);
    w.putI32(0);
    w.putI32(0);
    send(sv[1], w.finish(20, 1)); // attach(26, 0, 0)
    w = .{};
    send(sv[1], w.finish(20, 6)); // commit
    // Commits are dispatched and the frame composed by the compositor's own loop.
    _ = comp.stepOnce(0);
    const releases = drain(sv[1], 26);

    // An SGTG v2 frame, written with the client-side SlabWriter.
    const slab = try std.heap.page_allocator.create(sgtg2.Sgtg2Slab);
    defer std.heap.page_allocator.destroy(slab);
    var sw = sgtg2.SlabWriter.init(slab, 7);
    slab.hdr.cell_w = 16;
    slab.hdr.cell_h = 24;
    const slot = sw.beginFrame();
    slot.meta.flags = sgtg2.FLAG_READY;
    slot.meta.bg_rgba = sgtg_bg;
    slot.meta.cols = 3;
    slot.meta.rows = 1;
    slot.meta.cell_count = 3;
    for (slot.cells[0..3], "SG2") |*c, ch| c.* = .{ .cp = ch, .fg_rgba = 0xFFFFFFFF, .bg_rgba = cell_bg, .attrs = sgtg2.ATTR_BG_CUSTOM };
    slot.rects[0] = .{ .x_px = 40, .y_px = 60, .w_px = 40, .h_px = 30, .radius_px = 6, .fill_rgba = rect_fill, .flags = 0 };
    slot.meta.rect_count = 1;
    _ = sw.commitFrame();
    const res = sgtg2.beginRead(slab) orelse return error.SlabUnreadable;

    // Compose the compositor's windows, then the SGTG v2 frame over the right half.
    comp.out.compose(&comp.wl, &comp.sgtg2, comp.placed[0..comp.placed_count], comp.wl.output_scale);
    const half: f32 = @floatFromInt(W / 2);
    const win: @import("draw_list.zig").Rect = .{ .x = half, .y = 0, .w = half, .h = @floatFromInt(H) };
    comp.out.list.addSgtg2(.{ .surface_id = 7, .hdr = &slab.hdr, .meta = res.meta, .slot = res.slot }, win, 1.0, comp.out.atlas, .{});
    const frame = comp.out.render(null);
    if (!comp.out.readback(pixels)) return error.ReadbackFailed;

    const px = struct {
        fn at(p: []const u32, width: u32, x: u32, y: u32) u32 {
            return p[@as(usize, y) * width + x];
        }
    }.at;
    var nonblack: usize = 0;
    for (pixels[0 .. @as(usize, W) * H]) |p| {
        if ((p & 0x00FFFFFF) != 0) nonblack += 1;
    }
    const hx: u32 = W / 2;
    return .{
        .width = W,
        .height = H,
        .nonblack = nonblack,
        .shm_px = px(pixels, W, W / 4, H / 2),
        .sgtg_bg_px = px(pixels, W, hx + 8, H - 8),
        .cell_px = px(pixels, W, hx + 1, 1),
        .rect_px = px(pixels, W, hx + 60, 75),
        .frame = frame,
        .buffer_releases = releases,
    };
}
