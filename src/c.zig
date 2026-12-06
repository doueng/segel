//! Unified C ABI imports for wlroots 0.20, Wayland, libinput, xkbcommon,
//! Pixman, OpenGL ES 3/2, EGL, FreeType 2, libjpeg-turbo, and D-Bus.
//! Zig 0.17 has no @cImport: build.zig translates c.h into the module
//! segel_c once, which keeps Zig from creating duplicate opaque C struct
//! types across compilation units.
pub const c = @import("segel_c");
