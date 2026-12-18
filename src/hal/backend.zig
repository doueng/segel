//! The compositor backend full segel (main.zig, bridge/natives.zig) runs on,
//! picked at compile time by -Dbackend: wlroots (hal/compositor.zig, the
//! default) or native_full (hal/native_adapter.zig over NativeCompositor,
//! with no wlroots, wayland-server, libinput, xkbcommon, pixman or libdrm).
//! Only the chosen file is analysed, so a native_full build never translates
//! src/c.h. Both export the same surface: `Compositor`, `Event`, `EventKind`,
//! `BackendMode`, `ipc_payload_slots` (hal/types.zig).

pub const Kind = enum { wlroots, native_full };

pub const kind: Kind = if (@import("backend_options").native_full) .native_full else .wlroots;

pub const comp_mod = switch (kind) {
    .wlroots => @import("compositor.zig"),
    .native_full => @import("native_adapter.zig"),
};
