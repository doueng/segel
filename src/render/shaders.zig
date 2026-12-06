//! GLES 2.0 / 3.0 shaders for segel's Apple M1 AGX TBDR renderer.
//!
//! All 4 passes are written in GLSL ES 1.00 so they run identically inside
//! wlroots 0.20's wlr_gles2 EGL context on Mesa 26 AGX (and llvmpipe headless)
//! while supporting both GL_TEXTURE_2D (wl_shm / FBO) and GL_TEXTURE_EXTERNAL_OES
//! (zero-copy dmabuf clients like Chrome).

pub const quad_vert: [:0]const u8 =
    \\#version 100
    \\precision highp float;
    \\attribute vec2 a_pos;
    \\attribute vec2 a_uv;
    \\uniform vec4 u_proj; // (2/W, 2/H, -1, -1) — top-down FBO space (row 0 = top)
    \\uniform vec4 u_rect; // (x, y, w, h) in physical pixels
    \\varying vec2 v_uv;
    \\varying vec2 v_local;
    \\void main() {
    \\    vec2 px = u_rect.xy + a_pos * u_rect.zw;
    \\    gl_Position = vec4(px.x * u_proj.x + u_proj.z, px.y * u_proj.y + u_proj.w, 0.0, 1.0);
    \\    v_uv = a_uv;
    \\    v_local = a_pos * u_rect.zw;
    \\}
;

/// quad_vert for client textures: U_UV (u0, v0, du, dv) picks the part of the
/// texture to show, the wp_viewport source box, or (0, 0, 1, 1) for all of it.
pub const window_vert: [:0]const u8 =
    \\#version 100
    \\precision highp float;
    \\attribute vec2 a_pos;
    \\attribute vec2 a_uv;
    \\uniform vec4 u_proj;
    \\uniform vec4 u_rect;
    \\uniform vec4 u_uv;
    \\varying vec2 v_uv;
    \\varying vec2 v_local;
    \\void main() {
    \\    vec2 px = u_rect.xy + a_pos * u_rect.zw;
    \\    gl_Position = vec4(px.x * u_proj.x + u_proj.z, px.y * u_proj.y + u_proj.w, 0.0, 1.0);
    \\    v_uv = u_uv.xy + a_uv * u_uv.zw;
    \\    v_local = a_pos * u_rect.zw;
    \\}
;

/// Textured rounded-corner window shader (GL_TEXTURE_2D) with analytical 1px AA
/// and optional 1px crisp border in a single pass (zero stencil/mask FBOs).
pub const window_2d_frag: [:0]const u8 =
    \\#version 100
    \\precision highp float;
    \\varying vec2 v_uv;
    \\varying vec2 v_local;
    \\uniform sampler2D u_tex;
    \\uniform vec2 u_size;
    \\uniform float u_radius;
    \\uniform float u_border_w;
    \\uniform vec4 u_border_col;
    \\uniform float u_opacity;
    \\uniform float u_has_alpha;
    \\
    \\float sdRoundBox(vec2 p, vec2 b, float r) {
    \\    vec2 q = abs(p) - b + vec2(r);
    \\    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
    \\}
    \\
    \\void main() {
    \\    vec2 half_sz = u_size * 0.5;
    \\    float r = min(u_radius, min(half_sz.x, half_sz.y));
    \\    float d = sdRoundBox(v_local - half_sz, half_sz, r);
    \\    float outer_a = 1.0 - smoothstep(-0.5, 0.5, d);
    \\    if (outer_a <= 0.001) discard;
    \\    vec4 texel = texture2D(u_tex, v_uv);
    \\    if (u_has_alpha < 0.5) texel.a = 1.0;
    \\    vec4 col = texel;
    \\    if (u_border_w > 0.0) {
    \\        float inner_a = 1.0 - smoothstep(-0.5, 0.5, d + u_border_w);
    \\        col = mix(u_border_col, col, inner_a);
    \\    }
    \\    gl_FragColor = vec4(col.rgb * (outer_a * u_opacity), col.a * outer_a * u_opacity);
    \\}
;

/// Same rounded-corner window shader for zero-copy dmabuf GL_TEXTURE_EXTERNAL_OES.
pub const window_ext_frag: [:0]const u8 =
    \\#version 100
    \\#extension GL_OES_EGL_image_external : require
    \\precision highp float;
    \\varying vec2 v_uv;
    \\varying vec2 v_local;
    \\uniform samplerExternalOES u_tex;
    \\uniform vec2 u_size;
    \\uniform float u_radius;
    \\uniform float u_border_w;
    \\uniform vec4 u_border_col;
    \\uniform float u_opacity;
    \\uniform float u_has_alpha;
    \\
    \\float sdRoundBox(vec2 p, vec2 b, float r) {
    \\    vec2 q = abs(p) - b + vec2(r);
    \\    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
    \\}
    \\
    \\void main() {
    \\    vec2 half_sz = u_size * 0.5;
    \\    float r = min(u_radius, min(half_sz.x, half_sz.y));
    \\    float d = sdRoundBox(v_local - half_sz, half_sz, r);
    \\    float outer_a = 1.0 - smoothstep(-0.5, 0.5, d);
    \\    if (outer_a <= 0.001) discard;
    \\    vec4 texel = texture2D(u_tex, v_uv);
    \\    if (u_has_alpha < 0.5) texel.a = 1.0;
    \\    vec4 col = texel;
    \\    if (u_border_w > 0.0) {
    \\        float inner_a = 1.0 - smoothstep(-0.5, 0.5, d + u_border_w);
    \\        col = mix(u_border_col, col, inner_a);
    \\    }
    \\    gl_FragColor = vec4(col.rgb * (outer_a * u_opacity), col.a * outer_a * u_opacity);
    \\}
;

/// Dual-Kawase downsample (5 taps) for damage-gated backdrop blur.
pub const kawase_down_frag: [:0]const u8 =
    \\#version 100
    \\precision mediump float;
    \\varying vec2 v_uv;
    \\uniform sampler2D u_tex;
    \\uniform vec2 u_halfpixel;
    \\uniform float u_offset;
    \\void main() {
    \\    vec2 o = u_halfpixel * u_offset;
    \\    vec4 sum = texture2D(u_tex, v_uv) * 4.0;
    \\    sum += texture2D(u_tex, v_uv - o);
    \\    sum += texture2D(u_tex, v_uv + o);
    \\    sum += texture2D(u_tex, v_uv + vec2(o.x, -o.y));
    \\    sum += texture2D(u_tex, v_uv - vec2(o.x, -o.y));
    \\    gl_FragColor = sum * 0.125;
    \\}
;

/// Dual-Kawase upsample (8 taps) for smooth 2-pass frosted glass cards.
pub const kawase_up_frag: [:0]const u8 =
    \\#version 100
    \\precision mediump float;
    \\varying vec2 v_uv;
    \\uniform sampler2D u_tex;
    \\uniform vec2 u_halfpixel;
    \\uniform float u_offset;
    \\void main() {
    \\    vec2 o = u_halfpixel * u_offset;
    \\    vec4 sum = vec4(0.0);
    \\    sum += texture2D(u_tex, v_uv + vec2(-o.x * 2.0, 0.0));
    \\    sum += texture2D(u_tex, v_uv + vec2(-o.x, o.y)) * 2.0;
    \\    sum += texture2D(u_tex, v_uv + vec2(0.0, o.y * 2.0));
    \\    sum += texture2D(u_tex, v_uv + vec2(o.x, o.y)) * 2.0;
    \\    sum += texture2D(u_tex, v_uv + vec2(o.x * 2.0, 0.0));
    \\    sum += texture2D(u_tex, v_uv + vec2(o.x, -o.y)) * 2.0;
    \\    sum += texture2D(u_tex, v_uv + vec2(0.0, -o.y * 2.0));
    \\    sum += texture2D(u_tex, v_uv + vec2(-o.x, -o.y)) * 2.0;
    \\    gl_FragColor = sum / 12.0;
    \\}
;

/// Unified SDF UI primitive shader: rounded cards, borders, progress pills,
/// and soft analytical drop shadows (Evan-Wallace Gaussian approximation).
pub const ui_sdf_frag: [:0]const u8 =
    \\#version 100
    \\precision highp float;
    \\varying vec2 v_local;
    \\uniform vec2 u_size;
    \\uniform vec2 u_pad; // shadow padding on each side
    \\uniform float u_radius;
    \\uniform float u_border_w;
    \\uniform vec4 u_fill_col;
    \\uniform vec4 u_border_col;
    \\uniform float u_shadow_sigma;
    \\uniform vec4 u_shadow_col;
    \\
    \\float sdRoundBox(vec2 p, vec2 b, float r) {
    \\    vec2 q = abs(p) - b + vec2(r);
    \\    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
    \\}
    \\
    \\void main() {
    \\    vec2 box_sz = u_size - u_pad * 2.0;
    \\    vec2 half_sz = box_sz * 0.5;
    \\    vec2 center = u_size * 0.5;
    \\    float r = min(u_radius, min(half_sz.x, half_sz.y));
    \\    float d = sdRoundBox(v_local - center, half_sz, r);
    \\
    \\    vec4 out_col = vec4(0.0);
    \\    if (u_shadow_sigma > 0.5 && d > -1.0) {
    \\        float s = exp(-max(d, 0.0) * max(d, 0.0) / (2.0 * u_shadow_sigma * u_shadow_sigma));
    \\        float sa = s * u_shadow_col.a;
    \\        out_col = vec4(u_shadow_col.rgb * sa, sa);
    \\    }
    \\
    \\    float fill_a = 1.0 - smoothstep(-0.5, 0.5, d);
    \\    if (fill_a > 0.001) {
    \\        vec4 body = u_fill_col;
    \\        if (u_border_w > 0.0) {
    \\            float inner_a = 1.0 - smoothstep(-0.5, 0.5, d + u_border_w);
    \\            body = mix(u_border_col, body, inner_a);
    \\        }
    \\        float a = body.a * fill_a;
    \\        vec4 premul = vec4(body.rgb * a, a);
    \\        out_col = premul + out_col * (1.0 - a);
    \\    }
    \\
    \\    if (out_col.a <= 0.001) discard;
    \\    gl_FragColor = out_col;
    \\}
;

/// Colour emoji from the RGBA atlas (premultiplied), faded by the run's alpha.
pub const color_glyph_frag: [:0]const u8 =
    \\#version 100
    \\precision mediump float;
    \\varying vec2 v_uv;
    \\uniform sampler2D u_atlas;
    \\uniform vec4 u_color;
    \\void main() {
    \\    vec4 t = texture2D(u_atlas, v_uv) * u_color.a;
    \\    if (t.a <= 0.001) discard;
    \\    gl_FragColor = t;
    \\}
;

/// Single-channel glyph atlas text shader.
pub const glyph_frag: [:0]const u8 =
    \\#version 100
    \\precision mediump float;
    \\varying vec2 v_uv;
    \\uniform sampler2D u_atlas;
    \\uniform vec4 u_color;
    \\void main() {
    \\    float cov = texture2D(u_atlas, v_uv).a;
    \\    float a = cov * u_color.a;
    \\    if (a <= 0.001) discard;
    \\    gl_FragColor = vec4(u_color.rgb * a, a);
    \\}
;
