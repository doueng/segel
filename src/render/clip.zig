//! The frame's repaint region as a GL scissor. A composed frame repaints only
//! what changed (render/gpu.zig): every draw stays inside this rect, and a
//! draw that needs its own scissor (a clipped window, a glass edge strip)
//! narrows it and restores it after.
const std = @import("std");
const c = @import("../c.zig").c;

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

    /// Scissor to the repaint region (or none when it is the whole output).
    pub fn apply(self: Clip) void {
        if (self.whole()) {
            c.glDisable(c.GL_SCISSOR_TEST);
        } else {
            std.debug.assert(self.region.w >= 0 and self.region.h >= 0);
            c.glEnable(c.GL_SCISSOR_TEST);
            c.glScissor(self.region.x, self.region.y, self.region.w, self.region.h);
        }
    }

    /// Scissor to B inside the repaint region; false (and nothing to draw)
    /// when they do not meet. Call apply after.
    pub fn narrow(self: Clip, b: Box) bool {
        const r = b.intersect(self.region.intersect(self.output));
        if (r.empty()) return false;
        std.debug.assert(r.w > 0 and r.h > 0);
        c.glEnable(c.GL_SCISSOR_TEST);
        c.glScissor(r.x, r.y, r.w, r.h);
        return true;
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
