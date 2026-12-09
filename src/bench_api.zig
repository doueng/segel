//! The pure modules bench/main.zig measures: the scene (layout transaction,
//! damage, hit tests) and the key router. Under src/ so their relative
//! imports resolve.
pub const scene = @import("render/scene.zig");
pub const router = @import("input/router.zig");
pub const limits = @import("limits.zig");
