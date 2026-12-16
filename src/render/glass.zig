//! Liquid Glass renderer: 100% migrated to Malm (src/render/glass.malm -> glass_malm.zig)
//! using Phase-2 defcomptime `defshader` for zero-drift GLSL + Prog + uniform linking.
const m = @import("glass_malm.zig");

pub const Params = @import("scene.zig").GlassParams;
pub const edge_frag = m.edge_frag;
pub const inner_frag = m.inner_frag;
pub const Live = m.Live;
pub const Source = m.Source;
pub const Glass = m.Glass;
