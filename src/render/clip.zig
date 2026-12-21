//! The frame's repaint region. A composed frame repaints only what changed:
//! every draw stays inside this rect.
const std = @import("std");

// Box and Boxes are Malm (render/clip.malm, T503): zig build malm regenerates
// clip_malm.zig from it, and check.sh fails when the two disagree.
const m = @import("clip_malm.zig");
pub const Box = m.Box;

pub const Clip = struct {
    /// The repaint region, physical px (FBO row 0 is the top scanline).
    region: Box = .{},
    /// The output: a region covering it needs no scissor at all.
    output: Box = .{},

    pub fn whole(self: Clip) bool {
        return self.region.contains(self.output);
    }

    /// True when something drawn inside B would show this frame.
    pub fn meets(self: Clip, b: Box) bool {
        return !b.intersect(self.region.intersect(self.output)).empty();
    }
};

/// A region as disjoint boxes: what is left of a box after cutting others
/// out of it (the wallpaper not hidden under opaque glass). Past its capacity
/// it stops cutting, so it only ever errs towards covering too much.
pub const Boxes = m.Boxes;

/// The live boxes of BS.
pub fn live(bs: *const Boxes) []const Box {
    std.debug.assert(bs.len <= bs.items.len);
    return bs.items[0..bs.len];
}
