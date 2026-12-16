//! Two pure rules behind protocols that report where a client is shown and
//! whether someone is at the machine. compositor.zig applies them to wlroots.
//!
//! The rules are Malm (hal/presence.malm, T505, where they are explained):
//! zig build malm regenerates presence_malm.zig from it, and check.sh fails
//! when the two disagree.
const std = @import("std");
const limits = @import("../limits.zig");
const m = @import("presence_malm.zig");

comptime {
    std.debug.assert(limits.outputs_max <= 8);
}

/// A set of output slots (bit i is compositor.outputs[i]).
pub const Mask = u8;

/// A layout box; a.overlaps(b) when they share positive area.
pub const Box = m.Box;
/// The mask of one slot.
pub const bit = m.bit;
/// The outputs a surface shown at a box is on (null box: not shown), from
/// each slot's layout box (null: an unused or disabled slot).
pub const outputsOf = m.outputs_of;
/// The enter and leave events that move a surface's entered set to want.
pub const Change = m.Change;
pub const change = m.change;
/// An xdg-activation-v1 token: focus only with an input serial from the
/// surface that had the keyboard, else urgent.
pub const Token = m.Token;
pub const Activation = m.Activation;
pub const activation = m.activation;
/// One idle inhibitor's surface; it counts while mapped and shown, or while
/// locked only as a lock surface.
pub const Inhibitor = m.Inhibitor;
pub const inhibitorActive = m.inhibitor_active;
/// Idle is inhibited while any inhibitor is active.
pub const idleInhibited = m.idle_inhibited;
