//! Touchpad settings segel gives libinput, set from init.clj with
//! (segel.core/set-touchpad! {...}). Pure, so tests.zig covers it; the
//! compositor turns them into libinput_device_config_* calls.
//!
//! Tap to click follows libinput's button map: with :lrm (the default) one
//! finger taps a left click, two a right click and three a middle click; :lmr
//! swaps right and middle.
const std = @import("std");

/// linux/input-event-codes.h
pub const BTN_LEFT: u32 = 0x110;
pub const BTN_RIGHT: u32 = 0x111;
pub const BTN_MIDDLE: u32 = 0x112;

pub const TapButtonMap = enum { lrm, lmr };
pub const DragLock = enum { off, timeout, sticky };

pub const Config = struct {
    /// Tap to click.
    tap: bool = true,
    /// Which button a two- and a three-finger tap send.
    tap_button_map: TapButtonMap = .lrm,
    /// Tap, then touch and move, to drag.
    tap_drag: bool = true,
    /// Whether a tap-drag survives lifting the finger: off, for a moment
    /// (timeout) or until the next tap (sticky).
    drag_lock: DragLock = .off,
    /// Disable the touchpad while typing.
    dwt: bool = true,

    /// The button libinput sends for a FINGERS-finger tap under this config,
    /// or null when such a tap does not click.
    pub fn tapButton(self: Config, fingers: u32) ?u32 {
        if (!self.tap) return null;
        return switch (fingers) {
            1 => BTN_LEFT,
            2 => switch (self.tap_button_map) {
                .lrm => BTN_RIGHT,
                .lmr => BTN_MIDDLE,
            },
            3 => switch (self.tap_button_map) {
                .lrm => BTN_MIDDLE,
                .lmr => BTN_RIGHT,
            },
            else => null,
        };
    }
};

