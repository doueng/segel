//! The hand-written Zig that hal/presence.malm replaced (T505), kept as the
//! oracle of tests.zig's differential test. Not used by segel itself.
//!
//! Two pure rules behind protocols that report where a client is shown and
//! whether someone is at the machine. compositor.zig applies them to wlroots.
//!
//! Outputs. A surface is on an output when the surface's box (layout
//! coordinates) overlaps the output's layout box with positive area, and only
//! while segel shows it: a window on another workspace, a popup of a hidden
//! window, or a layer surface segel does not draw is on no output.
//! wl_surface.enter and leave move a surface's entered set to that.
//! segel puts every output at 0,0 to mirror the primary one, so a visible
//! surface is usually on every enabled output. The rule does not assume this.
//!
//! Idle. wlroots' ext-idle-notify-v1 runs the timers. segel reports activity
//! and whether idle is inhibited: idle-inhibit-unstable-v1 inhibitors count
//! while their surface is mapped and shown (sway's rule, so a video on another
//! workspace no longer keeps the screen on), and while the session is locked
//! only a lock surface's inhibitor counts.
const std = @import("std");
const limits = @import("../limits.zig");

comptime {
    std.debug.assert(limits.outputs_max <= 8);
}

/// A set of output slots (bit i is compositor.outputs[i]).
pub const Mask = u8;

pub const Box = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,

    pub fn overlaps(a: Box, b: Box) bool {
        if (a.w <= 0 or a.h <= 0 or b.w <= 0 or b.h <= 0) return false;
        const ax2 = @as(i64, a.x) + a.w;
        const ay2 = @as(i64, a.y) + a.h;
        const bx2 = @as(i64, b.x) + b.w;
        const by2 = @as(i64, b.y) + b.h;
        return a.x < bx2 and b.x < ax2 and a.y < by2 and b.y < ay2;
    }
};

pub fn bit(slot: usize) Mask {
    return @as(Mask, 1) << @intCast(slot);
}

/// The outputs a surface shown at BOX is on (null BOX: not shown). OUTPUTS
/// holds each slot's layout box, or null for an unused or disabled slot.
pub fn outputsOf(box: ?Box, outputs: []const ?Box) Mask {
    const b = box orelse return 0;
    var m: Mask = 0;
    for (outputs[0..@min(outputs.len, 8)], 0..) |ob, i| {
        const o = ob orelse continue;
        if (b.overlaps(o)) m |= bit(i);
    }
    return m;
}

/// The enter and leave events that move a surface's entered set to WANT.
pub const Change = struct {
    enter: Mask,
    leave: Mask,

    pub fn none(self: Change) bool {
        return self.enter == 0 and self.leave == 0;
    }
};

pub fn change(entered: Mask, want: Mask) Change {
    return .{ .enter = want & ~entered, .leave = entered & ~want };
}

/// An xdg-activation-v1 token as segel judges it when a window asks to be
/// activated with it (mutter's and KWin's rule; sway asks only for the
/// serial). It focuses only if it carries an input serial (wlroots checked
/// it against the seat) and was made by the surface that had the keyboard
/// then: the focused app passing focus on (a clicked link, an Open with).
/// wlroots already rejects a token whose surface has neither the keyboard
/// nor the pointer; this also refuses one the pointer merely passes over.
/// Any other token marks the window urgent, so a background app can't
/// steal focus.
pub const Token = struct {
    seat: bool,
    from_focused: bool,
};

pub const Activation = enum { focus, urgent };

pub fn activation(t: Token) Activation {
    return if (t.seat and t.from_focused) .focus else .urgent;
}

/// One idle inhibitor's surface as segel sees it.
pub const Inhibitor = struct {
    /// The surface (or the window it belongs to) is mapped.
    mapped: bool,
    /// segel draws it now: a placed window, a drawn popup or layer surface.
    shown: bool,
    /// It is a session-lock surface.
    lock_surface: bool = false,
};

pub fn inhibitorActive(i: Inhibitor, locked: bool) bool {
    if (!i.mapped) return false;
    if (locked) return i.lock_surface;
    return i.shown;
}

/// Idle is inhibited while any inhibitor is active.
pub fn idleInhibited(inhibitors: []const Inhibitor, locked: bool) bool {
    for (inhibitors) |i| {
        if (inhibitorActive(i, locked)) return true;
    }
    return false;
}
