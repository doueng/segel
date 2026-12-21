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
//! The pure part of that decision lives here; native/drm_dcp.zig gathers the
//! frame's surfaces and rectangles, and an atomic test-only commit has the
//! last word (a rejected configuration is composed as before).
const std = @import("std");
const Box = @import("clip.zig").Box;
const m = @import("plane_malm.zig");

pub const fourcc_nv12 = m.fourcc_nv12;
pub const fourcc_p010 = m.fourcc_p010;
pub const isVideoFormat = m.isVideoFormat;
pub const coeffs_bt709 = m.coeffs_bt709;
pub const range_limited = m.range_limited;
pub const planeColourMatches = m.planeColourMatches;
pub const FBox = m.FBox;
pub const Cropped = m.Cropped;
pub const cropToOutput = m.cropToOutput;
pub const Above = m.Above;
pub const insideRim = m.insideRim;
pub const configKey = m.configKey;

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
