//! Liquid Glass: a blurred backdrop with a refracting lens band at the
//! rounded edge, adaptive tint and a directional rim, drawn under the windows
//! a :glass rule marks, their popups, layer surfaces and segel's own cards.
//!
//! Cost model, measured on the M1 at 2560x1600 paced at 60 Hz (T403, W559's
//! AGX harness, ~/guix/docs/liquid-glass.html):
//!   - Tiled windows only have the wallpaper behind them, so their backdrop is
//!     one blurred copy of the wallpaper, built once per wallpaper or output
//!     size (`bg`). A frame then costs only the backdrop draw.
//!   - The edge maths (SDF, normal, refraction, rim) runs only in four strips
//!     along each edge; the interior is one blurred tap plus tint, drawn
//!     unblended so AGX hidden-surface removal drops what is under it.
//!   - Glass that can sit over other windows (floating windows, popups,
//!     layers, cards) blurs the framebuffer under its box at 1/4 scale
//!     (`live`), one cached blur per element, rebuilt only when the backdrop
//!     under it changes (Scene.backdropChanged).
//! Everything draws inside the frame's repaint region (render/clip.zig).
const std = @import("std");
const c = @import("../c.zig").c;
const shaders = @import("shaders.zig");
const limits = @import("../limits.zig");
const sys = @import("sys");
const clip_mod = @import("clip.zig");
const Box = clip_mod.Box;
const Clip = clip_mod.Clip;

pub const Params = @import("scene.zig").GlassParams;

const glass_common =
    \\float sdRoundBox(vec2 p, vec2 b, float r) {
    \\    vec2 q = abs(p) - b + vec2(r);
    \\    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
    \\}
    \\vec3 grade(vec3 col, vec4 tint) {
    \\    float lum = dot(col, vec3(0.2126, 0.7152, 0.0722));
    \\    col = mix(vec3(lum), col, 1.35);
    \\    col = mix(col, tint.rgb, tint.a);
    \\    col *= 1.0 - 0.25 * smoothstep(0.55, 0.95, lum);
    \\    col += 0.06 * (1.0 - smoothstep(0.1, 0.45, lum));
    \\    return col;
    \\}
    \\
;

/// The lens band and rim. U_MODE 0 draws the backdrop, 1 only the rim (added
/// over the window's own pixels so its background does not dim it), 2 paints
/// the strips red (SEGEL_GLASS_DEBUG). The rim is a light catch, not an
/// outline: a 1 px line with a 3 px inward feather, strong where the edge
/// faces U_LIGHT and fading along the edge away from the lit corner (a fainter
/// counter-catch on the far corner), tinted towards the backdrop's hue from
/// the blur already bound, so it costs one tap and no extra pass.
pub const edge_frag: [:0]const u8 =
    \\#version 100
    \\precision highp float;
    \\varying vec2 v_local;
    \\uniform vec2 u_size;
    \\uniform float u_radius;
    \\uniform sampler2D u_blur;
    \\uniform vec4 u_blur_rect;
    \\uniform sampler2D u_sharp;
    \\uniform vec4 u_sharp_rect;
    \\uniform float u_sharp_k;
    \\uniform float u_bezel;
    \\uniform float u_refr;
    \\uniform vec4 u_tint;
    \\uniform float u_spec;
    \\uniform vec2 u_light;
    \\uniform float u_opacity;
    \\uniform float u_mode;
    \\
++ glass_common ++
    \\void main() {
    \\    vec2 h = u_size * 0.5;
    \\    vec2 p = v_local - h;
    \\    float r = min(u_radius, min(h.x, h.y));
    \\    float d = sdRoundBox(p, h, r);
    \\    float aa = 1.0 - smoothstep(-0.5, 0.5, d);
    \\    if (aa <= 0.001) discard;
    \\    float e = 1.0 - clamp(-d / u_bezel, 0.0, 1.0);
    \\    vec2 q = abs(p) - h + vec2(r);
    \\    vec2 sg = sign(p);
    \\    vec2 n;
    \\    if (q.x > 0.0 && q.y > 0.0) n = normalize(q) * sg;
    \\    else n = (q.x > q.y) ? vec2(sg.x, 0.0) : vec2(0.0, sg.y);
    \\    if (u_mode > 1.5) { gl_FragColor = vec4(1.0, 0.0, 0.0, 1.0); return; }
    \\    if (u_mode > 0.5) {
    \\        float lit = max(dot(n, -u_light), 0.0);
    \\        float back = max(dot(n, u_light), 0.0);
    \\        vec2 lc = -sign(u_light) * h;
    \\        float fall = 8.0 * u_bezel;
    \\        float catchl = lit * lit * (0.2 + 0.8 * exp(-length(p - lc) / fall)) + 0.3 * back * back * exp(-length(p + lc) / fall);
    \\        float line = 1.0 - smoothstep(0.0, 1.0, -d) + 0.3 * (1.0 - smoothstep(0.0, 3.0, -d));
    \\        float hl = u_spec * catchl * (0.6 * line + 0.12 * e * e * e * e);
    \\        vec3 bd = texture2D(u_blur, (gl_FragCoord.xy - u_blur_rect.xy) / u_blur_rect.zw).rgb;
    \\        vec3 hue = bd / max(max(bd.r, bd.g), max(bd.b, 0.001));
    \\        gl_FragColor = vec4(mix(vec3(1.0), hue, 0.35) * (hl * aa * u_opacity), 0.0);
    \\        return;
    \\    }
    \\    float rf = min(u_refr, 0.45 * u_bezel);
    \\    vec2 sp = gl_FragCoord.xy - n * (e * e) * rf;
    \\    vec3 col = texture2D(u_blur, (sp - u_blur_rect.xy) / u_blur_rect.zw).rgb;
    \\    if (u_sharp_k > 0.0) col = mix(col, texture2D(u_sharp, (sp - u_sharp_rect.xy) / u_sharp_rect.zw).rgb, u_sharp_k * e * e * e);
    \\    gl_FragColor = vec4(grade(col, u_tint), 1.0) * (aa * u_opacity);
    \\}
;

/// The interior: one blurred tap and the tint, no SDF. Same precision as the
/// edge shader, so the two meet without a seam.
pub const inner_frag: [:0]const u8 =
    \\#version 100
    \\precision highp float;
    \\uniform sampler2D u_blur;
    \\uniform vec4 u_blur_rect;
    \\uniform vec4 u_tint;
    \\uniform float u_opacity;
    \\
++ glass_common ++
    \\void main() {
    \\    vec2 uv = (gl_FragCoord.xy - u_blur_rect.xy) / u_blur_rect.zw;
    \\    gl_FragColor = vec4(grade(texture2D(u_blur, uv).rgb, u_tint), 1.0) * u_opacity;
    \\}
;

/// Dual Kawase (Bjorge, ARM 2015) with a source-uv transform so the first pass
/// can read the wallpaper's cover rect or a framebuffer copy directly.
/// U_HALFPIXEL is half an output pixel in source uv: the four corner taps
/// then cover the output pixel's whole footprint, which for the first pass's
/// 4:1 step is 4x4 source pixels (a 1-pixel offset there aliases into streaks).
const down_frag: [:0]const u8 =
    \\#version 100
    \\precision mediump float;
    \\varying vec2 v_uv;
    \\uniform sampler2D u_tex;
    \\uniform highp vec2 u_halfpixel;
    \\uniform highp vec4 u_uvxf;
    \\void main() {
    \\    highp vec2 uv = v_uv * u_uvxf.xy + u_uvxf.zw;
    \\    highp vec2 o = u_halfpixel;
    \\    vec4 s = texture2D(u_tex, uv) * 4.0;
    \\    s += texture2D(u_tex, uv - o);
    \\    s += texture2D(u_tex, uv + o);
    \\    s += texture2D(u_tex, uv + vec2(o.x, -o.y));
    \\    s += texture2D(u_tex, uv - vec2(o.x, -o.y));
    \\    gl_FragColor = s * 0.125;
    \\}
;
const up_frag: [:0]const u8 =
    \\#version 100
    \\precision mediump float;
    \\varying vec2 v_uv;
    \\uniform sampler2D u_tex;
    \\uniform highp vec2 u_halfpixel;
    \\void main() {
    \\    highp vec2 o = u_halfpixel;
    \\    vec4 s = texture2D(u_tex, v_uv + vec2(-o.x * 2.0, 0.0));
    \\    s += texture2D(u_tex, v_uv + vec2(-o.x, o.y)) * 2.0;
    \\    s += texture2D(u_tex, v_uv + vec2(0.0, o.y * 2.0));
    \\    s += texture2D(u_tex, v_uv + vec2(o.x, o.y)) * 2.0;
    \\    s += texture2D(u_tex, v_uv + vec2(o.x * 2.0, 0.0));
    \\    s += texture2D(u_tex, v_uv + vec2(o.x, -o.y)) * 2.0;
    \\    s += texture2D(u_tex, v_uv + vec2(0.0, -o.y * 2.0));
    \\    s += texture2D(u_tex, v_uv + vec2(-o.x, -o.y)) * 2.0;
    \\    gl_FragColor = s / 12.0;
    \\}
;
const Prog = struct {
    prog: c.GLuint = 0,
    u_proj: c.GLint = -1,
    u_rect: c.GLint = -1,
    u_size: c.GLint = -1,
    u_radius: c.GLint = -1,
    u_blur: c.GLint = -1,
    u_blur_rect: c.GLint = -1,
    u_sharp: c.GLint = -1,
    u_sharp_rect: c.GLint = -1,
    u_sharp_k: c.GLint = -1,
    u_bezel: c.GLint = -1,
    u_refr: c.GLint = -1,
    u_tint: c.GLint = -1,
    u_spec: c.GLint = -1,
    u_light: c.GLint = -1,
    u_opacity: c.GLint = -1,
    u_mode: c.GLint = -1,
    u_tex: c.GLint = -1,
    u_halfpixel: c.GLint = -1,
    u_uvxf: c.GLint = -1,
};

fn compile(kind: c.GLenum, src: [:0]const u8) c.GLuint {
    const s = c.glCreateShader(kind);
    var ptr: [*c]const c.GLchar = src.ptr;
    c.glShaderSource(s, 1, &ptr, null);
    c.glCompileShader(s);
    var ok: c.GLint = 0;
    c.glGetShaderiv(s, c.GL_COMPILE_STATUS, &ok);
    if (ok == 0) {
        var log: [512]u8 = undefined;
        var len: c.GLsizei = 0;
        c.glGetShaderInfoLog(s, log.len, &len, &log);
        std.debug.print("segel glass shader: {s}\n", .{log[0..@intCast(@max(0, len))]});
        c.glDeleteShader(s);
        return 0;
    }
    return s;
}

fn link(frag: [:0]const u8) Prog {
    const vs = compile(c.GL_VERTEX_SHADER, shaders.quad_vert);
    const fs = compile(c.GL_FRAGMENT_SHADER, frag);
    if (vs == 0 or fs == 0) return .{};
    defer c.glDeleteShader(vs);
    defer c.glDeleteShader(fs);
    const p = c.glCreateProgram();
    c.glAttachShader(p, vs);
    c.glAttachShader(p, fs);
    c.glBindAttribLocation(p, 0, "a_pos");
    c.glBindAttribLocation(p, 1, "a_uv");
    c.glLinkProgram(p);
    var ok: c.GLint = 0;
    c.glGetProgramiv(p, c.GL_LINK_STATUS, &ok);
    if (ok == 0) {
        var log: [512]u8 = undefined;
        var len: c.GLsizei = 0;
        c.glGetProgramInfoLog(p, log.len, &len, &log);
        std.debug.print("segel glass link: {s}\n", .{log[0..@intCast(@max(0, len))]});
        c.glDeleteProgram(p);
        return .{};
    }
    const u = struct {
        fn at(pr: c.GLuint, name: [*c]const u8) c.GLint {
            return c.glGetUniformLocation(pr, name);
        }
    }.at;
    return .{
        .prog = p,
        .u_proj = u(p, "u_proj"),
        .u_rect = u(p, "u_rect"),
        .u_size = u(p, "u_size"),
        .u_radius = u(p, "u_radius"),
        .u_blur = u(p, "u_blur"),
        .u_blur_rect = u(p, "u_blur_rect"),
        .u_sharp = u(p, "u_sharp"),
        .u_sharp_rect = u(p, "u_sharp_rect"),
        .u_sharp_k = u(p, "u_sharp_k"),
        .u_bezel = u(p, "u_bezel"),
        .u_refr = u(p, "u_refr"),
        .u_tint = u(p, "u_tint"),
        .u_spec = u(p, "u_spec"),
        .u_light = u(p, "u_light"),
        .u_opacity = u(p, "u_opacity"),
        .u_mode = u(p, "u_mode"),
        .u_tex = u(p, "u_tex"),
        .u_halfpixel = u(p, "u_halfpixel"),
        .u_uvxf = u(p, "u_uvxf"),
    };
}

const Level = struct { fb: c.GLuint = 0, tex: c.GLuint = 0, w: i32 = 0, h: i32 = 0 };

fn makeTex(w: i32, h: i32) c.GLuint {
    var t: c.GLuint = 0;
    c.glGenTextures(1, &t);
    c.glBindTexture(c.GL_TEXTURE_2D, t);
    c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA, w, h, 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, null);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
    return t;
}


/// Three dual-Kawase levels at 1/4, 1/8 and 1/16 of a W x H source; the
/// result ends in level 0 (1/4 scale).
const Chain = struct {
    lv: [3]Level = @splat(.{}),
    w: i32 = 0,
    h: i32 = 0,

    fn free(self: *Chain) void {
        for (&self.lv) |*l| {
            if (l.fb != 0) {
                c.glDeleteFramebuffers(1, &l.fb);
                c.glDeleteTextures(1, &l.tex);
            }
            l.* = .{};
        }
        self.w = 0;
        self.h = 0;
    }

    /// Size the levels for a W x H source; true when they were (re)made.
    fn ensure(self: *Chain, w: i32, h: i32) bool {
        if (self.w == w and self.h == h and self.lv[0].fb != 0) return false;
        self.free();
        for (&self.lv, 0..) |*l, i| {
            const sh: u5 = @intCast(i + 2);
            l.w = @max(8, w >> sh);
            l.h = @max(8, h >> sh);
            l.tex = makeTex(l.w, l.h);
            c.glGenFramebuffers(1, &l.fb);
            c.glBindFramebuffer(c.GL_FRAMEBUFFER, l.fb);
            c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, l.tex, 0);
        }
        self.w = w;
        self.h = h;
        return true;
    }
};

/// One element's live blur: the framebuffer under BOX when it was built.
pub const Live = struct {
    key: u64 = 0,
    box: Box = .{},
    src: c.GLuint = 0,
    src_w: i32 = 0,
    src_h: i32 = 0,
    chain: Chain = .{},
    valid: bool = false,
    /// Glass.frame when last drawn, for least-recently-used reuse.
    used: u64 = 0,

    fn free(self: *Live) void {
        if (self.src != 0) c.glDeleteTextures(1, &self.src);
        self.chain.free();
        self.* = .{};
    }
};

/// Frames an unused live blur keeps its textures.
const live_keep_frames: u64 = 600;

pub const Glass = struct {
    ready: bool = false,
    tried: bool = false,
    p_edge: Prog = .{},
    p_inner: Prog = .{},
    p_down: Prog = .{},
    p_up: Prog = .{},
    /// Blurred wallpaper (or clear colour) for glass with only it behind.
    bg: Chain = .{},
    bg_valid: bool = false,
    bg_levels: u8 = 0,
    /// Live blurs of the framebuffer under floating glass, one per element.
    lives: [limits.glass_live_max]Live = @splat(.{}),
    frame: u64 = 0,
    /// 1x1 texture the edge shader reads as the sharp backdrop when there is none.
    blank: c.GLuint = 0,
    bg_builds: u64 = 0,
    live_builds: u64 = 0,
    /// SEGEL_GLASS_DEBUG: paint the edge strips red.
    debug: bool = false,
    warmed: bool = false,

    pub fn ensure(self: *Glass) bool {
        if (self.tried) return self.ready;
        self.tried = true;
        self.p_edge = link(edge_frag);
        self.p_inner = link(inner_frag);
        self.p_down = link(down_frag);
        self.p_up = link(up_frag);
        self.blank = makeTex(1, 1);
        self.debug = sys.getenv("SEGEL_GLASS_DEBUG") != null;
        self.ready = self.p_edge.prog != 0 and self.p_inner.prog != 0 and self.p_down.prog != 0 and self.p_up.prog != 0;
        return self.ready;
    }

    /// Run every glass program once on a small box of TARGET_FBO (the
    /// copy, the blur chain, the backdrop and the rim), so Mesa builds their
    /// variants at startup instead of on the first glass frame, which took
    /// 5-15 ms more than a steady one. The caller repaints the whole frame
    /// after (the first frame of a buffer always does).
    pub fn warmUp(self: *Glass, target_fbo: c.GLuint, phys_w: i32, phys_h: i32, prm: Params) void {
        if (self.warmed) return;
        self.warmed = true;
        if (!self.ensure() or phys_w < 64 or phys_h < 64) return;
        const box = Box{ .w = 64, .h = 64 };
        const live = self.buildLive(std.math.maxInt(u64), target_fbo, phys_w, phys_h, box, 3);
        self.live_builds -= 1;
        const clip = Clip{ .region = box, .output = .{ .w = phys_w, .h = phys_h } };
        c.glEnable(c.GL_BLEND);
        c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
        c.glEnable(c.GL_SCISSOR_TEST);
        self.drawBackdrop(liveSource(live), clip, phys_w, phys_h, box, 8, 0.9, prm, 1.0);
        self.drawRim(liveSource(live), clip, phys_w, phys_h, box, 8, 0.9, prm, 1.0);
        c.glDisable(c.GL_SCISSOR_TEST);
        live.free();
    }

    pub fn invalidateBackground(self: *Glass) void {
        self.bg_valid = false;
    }

    /// Forget every cached blur (the damage check rebuilds them all).
    pub fn invalidateAll(self: *Glass) void {
        self.bg_valid = false;
        for (&self.lives) |*l| l.valid = false;
    }

    /// Start a frame: free live blurs nothing has drawn for a while.
    pub fn beginFrame(self: *Glass) void {
        self.frame += 1;
        for (&self.lives) |*l| {
            if (l.src != 0 and self.frame - l.used > live_keep_frames) l.free();
        }
    }

    fn quad(p: *const Prog, w: f32, h: f32, x: f32, y: f32, rw: f32, rh: f32) void {
        const proj = [4]f32{ 2.0 / w, 2.0 / h, -1.0, -1.0 };
        c.glUniform4fv(p.u_proj, 1, &proj);
        c.glUniform4f(p.u_rect, x, y, rw, rh);
        c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
    }

    /// Blur SRC (SRC_W x SRC_H texels, sampled through UVXF from level 0's
    /// unit square) into CH. Leaves blending on and the scissor off.
    fn runChain(self: *Glass, ch: *Chain, src: c.GLuint, uvxf: [4]f32, levels: u8) void {
        const n: usize = std.math.clamp(@as(usize, levels), 1, ch.lv.len);
        c.glDisable(c.GL_SCISSOR_TEST);
        c.glDisable(c.GL_BLEND);
        c.glActiveTexture(c.GL_TEXTURE0);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const d = &ch.lv[i];
            c.glBindFramebuffer(c.GL_FRAMEBUFFER, d.fb);
            c.glViewport(0, 0, d.w, d.h);
            c.glUseProgram(self.p_down.prog);
            const s_tex = if (i == 0) src else ch.lv[i - 1].tex;
            c.glBindTexture(c.GL_TEXTURE_2D, s_tex);
            c.glUniform1i(self.p_down.u_tex, 0);
            // Half an output pixel, in the source's uv.
            const xf = if (i == 0) uvxf else [4]f32{ 1, 1, 0, 0 };
            const dw: f32 = @floatFromInt(d.w);
            const dh: f32 = @floatFromInt(d.h);
            c.glUniform2f(self.p_down.u_halfpixel, 0.5 / dw * xf[0], 0.5 / dh * xf[1]);
            c.glUniform4fv(self.p_down.u_uvxf, 1, &xf);
            quad(&self.p_down, dw, dh, 0, 0, dw, dh);
        }
        i = n - 1;
        while (i > 0) : (i -= 1) {
            const d = &ch.lv[i - 1];
            const s = &ch.lv[i];
            c.glBindFramebuffer(c.GL_FRAMEBUFFER, d.fb);
            c.glViewport(0, 0, d.w, d.h);
            c.glUseProgram(self.p_up.prog);
            c.glBindTexture(c.GL_TEXTURE_2D, s.tex);
            c.glUniform1i(self.p_up.u_tex, 0);
            c.glUniform2f(self.p_up.u_halfpixel, 0.5 / @as(f32, @floatFromInt(s.w)), 0.5 / @as(f32, @floatFromInt(s.h)));
            quad(&self.p_up, @floatFromInt(d.w), @floatFromInt(d.h), 0, 0, @floatFromInt(d.w), @floatFromInt(d.h));
        }
        c.glEnable(c.GL_BLEND);
    }

    /// Build the blurred wallpaper once per wallpaper, output size or blur
    /// level. WP is the wallpaper's cover rect in physical px (WP_TEX 0 for a
    /// plain CLEAR colour). True when it built.
    pub fn prepareBackground(self: *Glass, phys_w: i32, phys_h: i32, wp_tex: c.GLuint, wp: [4]f32, clear: [3]f32, levels: u8) bool {
        if (self.bg.ensure(phys_w, phys_h)) self.bg_valid = false;
        if (levels != self.bg_levels) self.bg_valid = false;
        self.bg_levels = levels;
        if (self.bg_valid) return false;
        const fw: f32 = @floatFromInt(phys_w);
        const fh: f32 = @floatFromInt(phys_h);
        if (wp_tex != 0) {
            // Level 0's unit square covers the screen; map it into the cover rect.
            const xf = [4]f32{ fw / wp[2], fh / wp[3], -wp[0] / wp[2], -wp[1] / wp[3] };
            self.runChain(&self.bg, wp_tex, xf, levels);
        } else {
            for (&self.bg.lv) |*l| {
                c.glBindFramebuffer(c.GL_FRAMEBUFFER, l.fb);
                c.glClearColor(clear[0], clear[1], clear[2], 1.0);
                c.glClear(c.GL_COLOR_BUFFER_BIT);
            }
        }
        self.bg_valid = true;
        self.bg_builds += 1;
        return true;
    }

    /// The live blur of element KEY if it still holds BOX's backdrop; the
    /// caller has checked that nothing under BOX changed.
    pub fn liveFor(self: *Glass, key: u64, box: Box) ?*Live {
        for (&self.lives) |*l| {
            if (l.valid and l.key == key and std.meta.eql(l.box, box)) {
                l.used = self.frame;
                return l;
            }
        }
        return null;
    }

    /// Element KEY's slot, sized for BOX: its own, else a free one, else the
    /// least recently used.
    fn slotFor(self: *Glass, key: u64, box: Box) *Live {
        var slot: *Live = &self.lives[0];
        for (&self.lives) |*l| {
            if (l.key == key and l.src != 0) {
                slot = l;
                break;
            }
            if (l.src == 0 and slot.src != 0) slot = l;
            if (l.src != 0 and slot.src != 0 and l.used < slot.used) slot = l;
        }
        if (slot.key != key) slot.valid = false;
        if (slot.src == 0 or slot.src_w != box.w or slot.src_h != box.h) {
            if (slot.src != 0) c.glDeleteTextures(1, &slot.src);
            slot.src = makeTex(box.w, box.h);
            slot.src_w = box.w;
            slot.src_h = box.h;
        }
        _ = slot.chain.ensure(box.w, box.h);
        slot.key = key;
        slot.box = box;
        return slot;
    }

    fn finishLive(self: *Glass, slot: *Live, levels: u8) *Live {
        self.runChain(&slot.chain, slot.src, .{ 1, 1, 0, 0 }, levels);
        slot.valid = true;
        slot.used = self.frame;
        self.live_builds += 1;
        return slot;
    }

    /// Copy the framebuffer under BOX (physical px, inside the output) and
    /// blur it for element KEY, in the middle of the frame's pass (drawing
    /// the backdrop into its own target before the frame cost AGX more).
    /// TARGET_FBO is left bound with the full viewport.
    pub fn buildLive(self: *Glass, key: u64, target_fbo: c.GLuint, phys_w: i32, phys_h: i32, box: Box, levels: u8) *Live {
        const slot = self.slotFor(key, box);
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, target_fbo);
        c.glActiveTexture(c.GL_TEXTURE0);
        c.glBindTexture(c.GL_TEXTURE_2D, slot.src);
        c.glCopyTexSubImage2D(c.GL_TEXTURE_2D, 0, 0, 0, box.x, box.y, box.w, box.h);
        _ = self.finishLive(slot, levels);
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, target_fbo);
        c.glViewport(0, 0, phys_w, phys_h);
        return slot;
    }

    pub const Source = struct {
        blur: c.GLuint,
        blur_rect: [4]f32,
        sharp: c.GLuint,
        sharp_rect: [4]f32,
        has_sharp: bool,
    };

    pub fn bgSource(self: *const Glass, phys_w: i32, phys_h: i32, wp_tex: c.GLuint, wp: [4]f32) Source {
        return .{
            .blur = self.bg.lv[0].tex,
            .blur_rect = .{ 0, 0, @floatFromInt(phys_w), @floatFromInt(phys_h) },
            .sharp = if (wp_tex != 0) wp_tex else self.blank,
            .sharp_rect = if (wp_tex != 0) wp else .{ 0, 0, 1, 1 },
            .has_sharp = wp_tex != 0,
        };
    }

    pub fn liveSource(l: *const Live) Source {
        const r = [4]f32{ @floatFromInt(l.box.x), @floatFromInt(l.box.y), @floatFromInt(l.box.w), @floatFromInt(l.box.h) };
        return .{ .blur = l.chain.lv[0].tex, .blur_rect = r, .sharp = l.src, .sharp_rect = r, .has_sharp = true };
    }

    fn setEdge(self: *Glass, src: Source, w: f32, h: f32, radius: f32, opacity: f32, prm: Params, scale: f32, mode: f32) void {
        const p = &self.p_edge;
        c.glUseProgram(p.prog);
        c.glActiveTexture(c.GL_TEXTURE1);
        c.glBindTexture(c.GL_TEXTURE_2D, src.sharp);
        c.glActiveTexture(c.GL_TEXTURE0);
        c.glBindTexture(c.GL_TEXTURE_2D, src.blur);
        c.glUniform1i(p.u_blur, 0);
        c.glUniform1i(p.u_sharp, 1);
        c.glUniform4fv(p.u_blur_rect, 1, &src.blur_rect);
        c.glUniform4fv(p.u_sharp_rect, 1, &src.sharp_rect);
        c.glUniform1f(p.u_sharp_k, if (src.has_sharp) prm.sharp else 0.0);
        c.glUniform2f(p.u_size, w, h);
        c.glUniform1f(p.u_radius, radius);
        c.glUniform1f(p.u_bezel, @max(1.0, prm.bezel * scale));
        c.glUniform1f(p.u_refr, prm.refraction * scale);
        c.glUniform4fv(p.u_tint, 1, &prm.tint);
        c.glUniform1f(p.u_spec, prm.highlight);
        c.glUniform2fv(p.u_light, 1, &prm.light);
        c.glUniform1f(p.u_opacity, opacity);
        c.glUniform1f(p.u_mode, mode);
    }

    /// The edge band's width in whole pixels: the lens and the rounded corner.
    pub fn bandWidth(prm: Params, scale: f32, radius: f32) i32 {
        return @intFromFloat(@ceil(@max(prm.bezel * scale, radius) + 2.0));
    }

    /// How far outside its rect glass reads the backdrop (the lens shift),
    /// physical px: the padding of a live blur's box.
    pub fn reach(prm: Params, scale: f32) f32 {
        return @min(prm.refraction, 0.45 * prm.bezel) * scale + 8.0;
    }

    /// The four edge strips of R (whole pixels), each scissored inside CLIP;
    /// each draws the whole rect so v_local stays rect-relative.
    fn strips(p: *const Prog, clip: Clip, fw: f32, fh: f32, r: Box, band: i32) void {
        const b = @min(band, @divTrunc(@min(r.w, r.h), 2));
        const s = [4]Box{
            .{ .x = r.x, .y = r.y, .w = r.w, .h = b },
            .{ .x = r.x, .y = r.y + r.h - b, .w = r.w, .h = b },
            .{ .x = r.x, .y = r.y + b, .w = b, .h = r.h - 2 * b },
            .{ .x = r.x + r.w - b, .y = r.y + b, .w = b, .h = r.h - 2 * b },
        };
        for (s) |sb| {
            if (sb.empty() or !clip.narrow(sb)) continue;
            quad(p, fw, fh, @floatFromInt(r.x), @floatFromInt(r.y), @floatFromInt(r.w), @floatFromInt(r.h));
        }
    }

    /// Draw the glass under rect R (physical px) inside CLIP; restores CLIP's scissor.
    pub fn drawBackdrop(self: *Glass, src: Source, clip: Clip, phys_w: i32, phys_h: i32, r: Box, radius: f32, opacity: f32, prm: Params, scale: f32) void {
        if (r.empty() or !clip.meets(r)) return;
        const fw: f32 = @floatFromInt(phys_w);
        const fh: f32 = @floatFromInt(phys_h);
        const bd = bandWidth(prm, scale, radius);
        self.setEdge(src, @floatFromInt(r.w), @floatFromInt(r.h), radius, opacity, prm, scale, if (self.debug) 2.0 else 0.0);
        strips(&self.p_edge, clip, fw, fh, r, bd);
        const b = @min(bd, @divTrunc(@min(r.w, r.h), 2));
        const inner = Box{ .x = r.x + b, .y = r.y + b, .w = r.w - 2 * b, .h = r.h - 2 * b };
        if (!inner.empty() and clip.narrow(inner)) {
            const p = &self.p_inner;
            c.glUseProgram(p.prog);
            c.glUniform1i(p.u_blur, 0);
            c.glUniform4fv(p.u_blur_rect, 1, &src.blur_rect);
            c.glUniform4fv(p.u_tint, 1, &prm.tint);
            c.glUniform1f(p.u_opacity, opacity);
            if (opacity >= 0.999) c.glDisable(c.GL_BLEND);
            quad(p, fw, fh, @floatFromInt(inner.x), @floatFromInt(inner.y), @floatFromInt(inner.w), @floatFromInt(inner.h));
            c.glEnable(c.GL_BLEND);
        }
        clip.apply();
    }

    /// The rim, added over the element's own pixels; restores CLIP's scissor.
    pub fn drawRim(self: *Glass, src: Source, clip: Clip, phys_w: i32, phys_h: i32, r: Box, radius: f32, opacity: f32, prm: Params, scale: f32) void {
        if (prm.highlight <= 0.0 or r.empty() or !clip.meets(r)) return;
        const fw: f32 = @floatFromInt(phys_w);
        const fh: f32 = @floatFromInt(phys_h);
        self.setEdge(src, @floatFromInt(r.w), @floatFromInt(r.h), radius, opacity, prm, scale, 1.0);
        c.glBlendFunc(c.GL_ONE, c.GL_ONE);
        strips(&self.p_edge, clip, fw, fh, r, bandWidth(prm, scale, radius));
        c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
        clip.apply();
    }
};
