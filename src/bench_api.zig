//! The pure modules bench/main.zig measures: the scene (layout transaction,
//! damage, hit tests) and the key router. Under src/ so their relative
//! imports resolve.
pub const scene = @import("render/scene.zig");
pub const router = @import("input/router.zig");
/// The hand Zig router input/router.malm replaced (T513), measured beside it.
pub const router_ref = @import("input/router_ref.zig");
pub const limits = @import("limits.zig");
/// The repaint region's boxes (render/clip.malm, T503) and the hand Zig
/// they replaced, measured side by side.
pub const clip = @import("render/clip.zig");
pub const clip_ref = @import("render/clip_ref.zig");
pub const sgtg2 = @import("sgtg2");
pub const sgtg2_core = @import("render/sgtg2_core.zig");
