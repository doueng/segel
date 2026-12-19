//! Touchpad settings segel gives libinput, set from init.clj with
//! (segel.core/set-touchpad! {...}). Pure, so tests.zig covers it; the
//! compositor turns them into libinput_device_config_* calls.
//!
//! The settings and their rule are Malm (input/touchpad.malm, T505): zig
//! build malm regenerates touchpad_malm.zig from it, and check.sh fails when
//! the two disagree. Config.tapButton(fingers) is the button libinput sends
//! for such a tap, or null when it does not click.
const m = @import("touchpad_malm.zig");

/// linux/input-event-codes.h
pub const BTN_LEFT = m.BTN_LEFT;
pub const BTN_RIGHT = m.BTN_RIGHT;
pub const BTN_MIDDLE = m.BTN_MIDDLE;

pub const TapButtonMap = m.TapButtonMap;
pub const DragLock = m.DragLock;
pub const Config = m.Config;
pub const CursorConfig = m.CursorConfig;
