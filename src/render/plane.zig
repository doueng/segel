//! Video on the display's overlay plane (T477).
//!
//! The Apple DCP has a primary plane and one overlay plane, fixed above it
//! (zpos 0 and 1), and both convert NV12/P010 to RGB and scale in hardware
//! (COLOR_ENCODING BT.709, COLOR_RANGE limited by default). A video subsurface
//! (mpv --vo=dmabuf-wayland, Chrome with overlay delegation) can go on the
//! overlay plane instead of being sampled by the AGX into the composed frame,
//! but only where nothing that segel composes would show above it: the plane
//! hides whatever the primary has there. No underlay is possible.
//!
//! The pure part of that decision lives here; render/gpu.zig gathers the
//! frame's surfaces and rectangles, and an atomic test-only commit has the
//! last word (a rejected configuration is composed as before).
const std = @import("std");
const Box = @import("clip.zig").Box;

pub const fourcc_nv12: u32 = 0x3231564e;
pub const fourcc_p010: u32 = 0x30313050;

/// YCbCr formats the planes convert in hardware.
pub fn isVideoFormat(fourcc: u32) bool {
    return fourcc == fourcc_nv12 or fourcc == fourcc_p010;
}

/// wp_color_representation_surface_v1 values (0 = unset).
pub const coeffs_bt709: u32 = 2;
pub const range_limited: u32 = 2;

/// True when a surface's declared colour representation is what the planes
/// convert with: BT.709 limited range, the plane defaults wlroots leaves in
/// place, and what an unset representation means for HD video.
pub fn planeColourMatches(coefficients: u32, range: u32) bool {
    return (coefficients == 0 or coefficients == coeffs_bt709) and (range == 0 or range == range_limited);
}

pub const FBox = struct { x: f64, y: f64, w: f64, h: f64 };

/// DST (physical px) with its buffer source SRC cut to the output OUT: the
/// plane cannot start off-screen. Null when nothing is left on screen.
pub fn cropToOutput(dst: Box, src: FBox, out: Box) ?struct { dst: Box, src: FBox } {
    const vis = dst.intersect(out);
    if (vis.empty() or dst.w <= 0 or dst.h <= 0) return null;
    const kx = src.w / @as(f64, @floatFromInt(dst.w));
    const ky = src.h / @as(f64, @floatFromInt(dst.h));
    return .{ .dst = vis, .src = .{
        .x = src.x + @as(f64, @floatFromInt(vis.x - dst.x)) * kx,
        .y = src.y + @as(f64, @floatFromInt(vis.y - dst.y)) * ky,
        .w = @as(f64, @floatFromInt(vis.w)) * kx,
        .h = @as(f64, @floatFromInt(vis.h)) * ky,
    } };
}

/// What the frame draws above a video candidate. Past its capacity it
/// answers that everything is covered: composing is always correct.
pub const Above = struct {
    boxes: [64]Box = undefined,
    len: usize = 0,
    overflow: bool = false,

    pub fn add(self: *Above, b: Box) void {
        if (b.empty()) return;
        if (self.len == self.boxes.len) {
            self.overflow = true;
            return;
        }
        self.boxes[self.len] = b;
        self.len += 1;
    }

    /// R's four rounded corners of RADIUS physical px: the window's corner
    /// mask cuts them, which the plane cannot.
    pub fn addCorners(self: *Above, r: Box, radius: f32) void {
        if (radius <= 0) return;
        const s = @min(@as(i32, @intFromFloat(@ceil(radius))), @divTrunc(@min(r.w, r.h), 2));
        self.add(.{ .x = r.x, .y = r.y, .w = s, .h = s });
        self.add(.{ .x = r.x + r.w - s, .y = r.y, .w = s, .h = s });
        self.add(.{ .x = r.x, .y = r.y + r.h - s, .w = s, .h = s });
        self.add(.{ .x = r.x + r.w - s, .y = r.y + r.h - s, .w = s, .h = s });
    }

    pub fn meets(self: *const Above, r: Box) bool {
        if (self.overflow) return true;
        for (self.boxes[0..self.len]) |b| {
            if (!b.intersect(r).empty()) return true;
        }
        return false;
    }
};

/// R inside its glass rim: a 1 px line with a 3 px inward feather
/// (render/glass.zig), drawn over the window's own pixels. A video on the
/// plane is cropped to this, so the rim's few pixels at the window's edge
/// show the window under the video, not the video, and the rest goes on the
/// plane (a video filling a tiled window's width touches the rim).
pub fn insideRim(r: Box, scale: f32) Box {
    const px: i32 = @intFromFloat(@ceil(4.0 * scale));
    const b = @min(px, @divTrunc(@min(r.w, r.h), 2));
    return .{ .x = r.x + b, .y = r.y + b, .w = r.w - 2 * b, .h = r.h - 2 * b };
}

/// State kept per output (its overlay plane), N outputs at most. Each output
/// has its own overlay layer, and a layer keeps its buffer until a commit to
/// that output sets it again, so one output's commit must not clear another's
/// record. Past N outputs, `of` answers null: the caller composes that
/// output's video and clears its layer every commit.
pub fn PerOutput(comptime T: type, comptime n: usize) type {
    return struct {
        keys: [n]?*const anyopaque = @splat(null),
        vals: [n]T = @splat(.{}),

        /// KEY's state, taking a fresh slot for a new key; null when full.
        pub fn of(self: *@This(), key: *const anyopaque) ?*T {
            for (&self.keys, &self.vals) |k, *v| if (k == key) return v;
            for (&self.keys, &self.vals) |*k, *v| if (k.* == null) {
                k.* = key;
                v.* = .{};
                return v;
            };
            return null;
        }

        /// KEY is gone: its slot is free.
        pub fn drop(self: *@This(), key: *const anyopaque) void {
            for (&self.keys, &self.vals) |*k, *v| if (k.* == key) {
                k.* = null;
                v.* = .{};
            };
        }

        /// Every slot in use, to update them all.
        pub fn each(self: *@This()) []T {
            return &self.vals;
        }
    };
}

/// What a test-only commit judged: the same key is not tried again after a
/// rejection, so a configuration DCP refuses costs one extra test, not one
/// per frame. Buffer size, format and modifier, and the size on screen.
pub fn configKey(buf_w: i32, buf_h: i32, fourcc: u32, modifier: u64, dst: Box) u64 {
    var h = std.hash.Wyhash.init(0x7477);
    h.update(std.mem.asBytes(&[_]i64{ buf_w, buf_h, fourcc, @bitCast(modifier), dst.w, dst.h }));
    return h.final();
}

test "video formats are the YCbCr ones the planes convert" {
    try std.testing.expect(isVideoFormat(fourcc_nv12));
    try std.testing.expect(isVideoFormat(fourcc_p010));
    try std.testing.expect(!isVideoFormat(0x34325241)); // AR24
}

test "only BT.709 limited (or unset) matches the plane defaults" {
    try std.testing.expect(planeColourMatches(0, 0));
    try std.testing.expect(planeColourMatches(coeffs_bt709, range_limited));
    try std.testing.expect(!planeColourMatches(6, 0)); // BT.2020
    try std.testing.expect(!planeColourMatches(0, 1)); // full range
}

test "a video hanging off the output is cropped with its source" {
    const out = Box{ .w = 2560, .h = 1600 };
    const r = cropToOutput(.{ .x = -100, .y = 0, .w = 1000, .h = 500 }, .{ .x = 0, .y = 0, .w = 1920, .h = 1080 }, out).?;
    try std.testing.expectEqual(Box{ .x = 0, .y = 0, .w = 900, .h = 500 }, r.dst);
    try std.testing.expectApproxEqAbs(@as(f64, 192), r.src.x, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1728), r.src.w, 1e-9);
    try std.testing.expect(cropToOutput(.{ .x = 3000, .y = 0, .w = 10, .h = 10 }, .{ .x = 0, .y = 0, .w = 1, .h = 1 }, out) == null);
}

test "anything above the video keeps it composed" {
    var a: Above = .{};
    const video = Box{ .x = 100, .y = 100, .w = 800, .h = 450 };
    try std.testing.expect(!a.meets(video));
    a.add(.{ .x = 0, .y = 0, .w = 50, .h = 50 });
    try std.testing.expect(!a.meets(video));
    a.add(.{ .x = 850, .y = 500, .w = 100, .h = 100 });
    try std.testing.expect(a.meets(video));
    var full: Above = .{ .overflow = true };
    try std.testing.expect(full.meets(video));
}

test "a video touching the glass rim is cropped inside it, its source with it" {
    const win = Box{ .x = 0, .y = 0, .w = 1000, .h = 800 };
    const inner = insideRim(win, 1.6);
    try std.testing.expectEqual(Box{ .x = 7, .y = 7, .w = 986, .h = 786 }, inner);
    const cut = cropToOutput(.{ .x = 0, .y = 118, .w = 1000, .h = 563 }, .{ .x = 0, .y = 0, .w = 1920, .h = 1080 }, inner).?;
    try std.testing.expectEqual(Box{ .x = 7, .y = 118, .w = 986, .h = 563 }, cut.dst);
    try std.testing.expectApproxEqAbs(@as(f64, 7 * 1.92), cut.src.x, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 986 * 1.92), cut.src.w, 1e-9);
}

test "a video in a rounded corner keeps it composed; letterboxed, it goes on the plane" {
    const win = Box{ .x = 0, .y = 0, .w = 1000, .h = 800 };
    var a: Above = .{};
    a.addCorners(win, 16);
    try std.testing.expect(a.meets(win));
    try std.testing.expect(!a.meets(.{ .x = 0, .y = 120, .w = 1000, .h = 560 }));
    var square: Above = .{};
    square.addCorners(win, 0);
    try std.testing.expect(!square.meets(win));
}

test "each output keeps its own plane record, and a fifth is refused" {
    const Rec = struct { busy: bool = false };
    var per: PerOutput(Rec, 4) = .{};
    var outs: [5]u8 = undefined;
    per.of(&outs[0]).?.busy = true;
    per.of(&outs[1]).?.busy = true;
    // Output 0 clears its layer: output 1 still has to clear its own.
    per.of(&outs[0]).?.busy = false;
    try std.testing.expect(per.of(&outs[1]).?.busy);
    _ = per.of(&outs[2]).?;
    _ = per.of(&outs[3]).?;
    try std.testing.expect(per.of(&outs[4]) == null);
    // A gone output frees its slot, and a new one starts clean.
    per.drop(&outs[1]);
    try std.testing.expect(!per.of(&outs[4]).?.busy);
}
