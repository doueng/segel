//! segel's key router: pure, bounded, zero-allocation. Specified formally by
//! specs/quint/segel.qnt.
//!
//! The router is Malm (input/router.malm, T513, where its rules are
//! explained): zig build malm regenerates router_malm.zig from it, and
//! check.sh fails when the two disagree. input/router_ref.zig keeps the
//! hand-written Zig it replaced, the oracle of tests.zig's differential test.
const std = @import("std");
const limits = @import("../limits.zig");
const m = @import("router_malm.zig");

pub const Mod = struct {
    pub const shift: u8 = m.mod_shift;
    pub const ctrl: u8 = m.mod_ctrl;
    pub const alt: u8 = m.mod_alt;
    pub const super: u8 = m.mod_super;
};

// Linux evdev keycodes (matching linux/input-event-codes.h; xkb = evdev + 8).
pub const Key = struct {
    pub const esc: u32 = m.key_esc;
    pub const backspace: u32 = m.key_backspace;
    pub const r: u32 = m.key_r;
    pub const lctrl: u32 = m.key_lctrl;
    pub const lshift: u32 = m.key_lshift;
    pub const rshift: u32 = m.key_rshift;
    pub const lalt: u32 = m.key_lalt;
    pub const capslock: u32 = m.key_capslock;
    pub const f1: u32 = m.key_f1;
    pub const f6: u32 = m.key_f6;
    pub const rctrl: u32 = m.key_rctrl;
    pub const ralt: u32 = m.key_ralt;
    pub const lmeta: u32 = m.key_lmeta;
    pub const rmeta: u32 = m.key_rmeta;
};

pub const modBitForKeycode = m.mod_bit_for_keycode;
pub const isModifierKeycode = m.is_modifier_keycode;

pub const BindingKind = m.BindingKind;
pub const Binding = m.Binding;
pub const LeaderNodeKind = m.LeaderNodeKind;
pub const LeaderNode = m.LeaderNode;
pub const AppRouteKind = m.AppRouteKind;
/// A window class (class_buf[0..class_len], empty: any window) and the key
/// it routes.
pub const AppRoute = m.AppRoute;
pub const ActiveHold = m.ActiveHold;
/// What becomes of a key event.
pub const Decision = m.Decision;
/// BindingsFull, LeaderNodesFull or AppRoutesFull: a table is full.
pub const RouterError = m.RouterError;
/// The tables and state; methods clearBindings, addBinding, addLeaderNode,
/// addAppRoute, activeHoldCount, drainActiveHold, process and
/// processInhibited.
pub const Router = m.Router;

comptime {
    std.debug.assert(@typeInfo(@FieldType(Router, "bindings")).array.len == limits.bindings_max);
    std.debug.assert(@typeInfo(@FieldType(Router, "leader_nodes")).array.len == limits.leader_nodes_max);
    std.debug.assert(@typeInfo(@FieldType(Router, "app_routes")).array.len == limits.app_routes_max);
    std.debug.assert(@typeInfo(@FieldType(Router, "holds")).array.len == limits.active_holds_max);
}
