//! GLES 2.0 / 3.0 shaders for segel's Apple M1 AGX TBDR renderer.
//! Migrated to Malm (src/render/shaders.malm -> shaders_malm.zig).
const m = @import("shaders_malm.zig");

pub const sd_round_box = m.sd_round_box;
pub const quad_vert = m.quad_vert;
pub const window_vert = m.window_vert;
pub const window_2d_frag = m.window_2d_frag;
pub const window_ext_frag = m.window_ext_frag;
pub const window_morph_2d_frag = m.window_morph_2d_frag;
pub const window_morph_ext_frag = m.window_morph_ext_frag;
pub const blit_2d_frag = m.blit_2d_frag;
pub const blit_ext_frag = m.blit_ext_frag;
pub const ui_sdf_frag = m.ui_sdf_frag;
pub const color_glyph_frag = m.color_glyph_frag;
pub const glyph_frag = m.glyph_frag;
pub const term_bg_vert = m.term_bg_vert;
pub const term_bg_frag = m.term_bg_frag;
pub const term_glyph_vert = m.term_glyph_vert;
pub const term_glyph_frag = m.term_glyph_frag;
