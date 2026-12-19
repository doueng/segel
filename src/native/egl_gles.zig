//! Native GPU backend: EGL + GLES2 (+ GBM) for `-Dbackend=native`.
//!
//! Two halves. The pure half (formats, dma-buf EGLImage attribute lists,
//! SHM upload plans, projection, extension matching) always compiles and is
//! tested by `zig build native-test` with link_libc = false. The GPU half
//! (`Gpu`) declares the EGL, GLES2 and GBM entry points itself (no headers,
//! no translate-c) and only exists with `-Dnative_gpu=true`, which links
//! exactly libEGL, libGLESv2 and libgbm: no wlroots, wayland-server,
//! libinput, xkbcommon, pixman or libdrm. Without the option `Gpu` is a stub
//! whose init fails with error.NativeGpuDisabled, so callers need no comptime
//! switches of their own.
//!
//! Extension entry points (EGLImage, dma-buf import, native fence sync,
//! platform displays) come from eglGetProcAddress at init.
const std = @import("std");
const builtin = @import("builtin");
const options = @import("native_options");
const shaders = @import("../render/shaders_malm.zig");
/// Only its GLSL strings: the Liquid Glass shaders wlroots' gpu.zig draws with.
const glass_glsl = @import("../render/glass_malm.zig");
const dl = @import("draw_list.zig");
const font = @import("../render/font.zig");

/// True when built with `-Dnative_gpu=true` (EGL/GLES2/GBM linked).
pub const enabled: bool = options.native_gpu;

// ---------------------------------------------------------------------------
// DRM fourcc formats and modifiers (drm_fourcc.h)
// ---------------------------------------------------------------------------

pub fn fourcc(comptime s: *const [4]u8) u32 {
    return @as(u32, s[0]) | (@as(u32, s[1]) << 8) | (@as(u32, s[2]) << 16) | (@as(u32, s[3]) << 24);
}

pub const DRM_FORMAT_ARGB8888 = fourcc("AR24");
pub const DRM_FORMAT_XRGB8888 = fourcc("XR24");
pub const DRM_FORMAT_ABGR8888 = fourcc("AB24");
pub const DRM_FORMAT_XBGR8888 = fourcc("XB24");
pub const DRM_FORMAT_ARGB2101010 = fourcc("AR30");
pub const DRM_FORMAT_XRGB2101010 = fourcc("XR30");
pub const DRM_FORMAT_RGB565 = fourcc("RG16");
pub const DRM_FORMAT_NV12 = fourcc("NV12");
pub const DRM_FORMAT_P010 = fourcc("P010");
pub const DRM_FORMAT_YUV420 = fourcc("YU12");

pub const DRM_FORMAT_MOD_LINEAR: u64 = 0;
pub const DRM_FORMAT_MOD_INVALID: u64 = 0x00ff_ffff_ffff_ffff;

/// wl_shm.format: 0 and 1 are ARGB8888 and XRGB8888; every other value is its DRM fourcc.
pub fn shmFormatToFourcc(wl_format: u32) u32 {
    return switch (wl_format) {
        0 => DRM_FORMAT_ARGB8888,
        1 => DRM_FORMAT_XRGB8888,
        else => wl_format,
    };
}

/// Planes a dma-buf of `format` carries, or null for a format segel does not import.
pub fn formatPlaneCount(format: u32) ?u8 {
    return switch (format) {
        DRM_FORMAT_ARGB8888, DRM_FORMAT_XRGB8888, DRM_FORMAT_ABGR8888, DRM_FORMAT_XBGR8888, DRM_FORMAT_ARGB2101010, DRM_FORMAT_XRGB2101010, DRM_FORMAT_RGB565 => 1,
        DRM_FORMAT_NV12, DRM_FORMAT_P010 => 2,
        DRM_FORMAT_YUV420 => 3,
        else => null,
    };
}

pub fn formatHasAlpha(format: u32) bool {
    return switch (format) {
        DRM_FORMAT_ARGB8888, DRM_FORMAT_ABGR8888, DRM_FORMAT_ARGB2101010 => true,
        else => false,
    };
}

/// YUV formats sample through GL_TEXTURE_EXTERNAL_OES; RGB ones through GL_TEXTURE_2D.
pub fn formatIsYuv(format: u32) bool {
    return switch (format) {
        DRM_FORMAT_NV12, DRM_FORMAT_P010, DRM_FORMAT_YUV420 => true,
        else => false,
    };
}

// ---------------------------------------------------------------------------
// EGL / GL enums (only those segel uses)
// ---------------------------------------------------------------------------

pub const EGL_NONE: i32 = 0x3038;
pub const EGL_TRUE: u32 = 1;
pub const EGL_EXTENSIONS: i32 = 0x3055;
pub const EGL_VENDOR: i32 = 0x3053;
pub const EGL_VERSION: i32 = 0x3054;
pub const EGL_WIDTH: i32 = 0x3057;
pub const EGL_HEIGHT: i32 = 0x3056;
pub const EGL_OPENGL_ES_API: u32 = 0x30A0;
pub const EGL_CONTEXT_CLIENT_VERSION: i32 = 0x3098;
pub const EGL_PLATFORM_GBM_KHR: u32 = 0x31D7;
pub const EGL_PLATFORM_SURFACELESS_MESA: u32 = 0x31DD;
pub const EGL_LINUX_DMA_BUF_EXT: u32 = 0x3270;
pub const EGL_LINUX_DRM_FOURCC_EXT: i32 = 0x3271;
pub const EGL_IMAGE_PRESERVED_KHR: i32 = 0x30D2;
pub const EGL_SYNC_NATIVE_FENCE_ANDROID: u32 = 0x3144;
pub const EGL_SYNC_NATIVE_FENCE_FD_ANDROID: i32 = 0x3145;
pub const EGL_NO_NATIVE_FENCE_FD_ANDROID: i32 = -1;
pub const EGL_SYNC_FLUSH_COMMANDS_BIT_KHR: i32 = 0x0001;
pub const EGL_FOREVER_KHR: u64 = 0xFFFF_FFFF_FFFF_FFFF;
pub const EGL_CONDITION_SATISFIED_KHR: i32 = 0x30F6;

/// Per-plane fd, offset, pitch, modifier-lo and modifier-hi attribute names (EGL_EXT_image_dma_buf_import(_modifiers)).
pub const dmabuf_plane_attrs = [4][5]i32{
    .{ 0x3272, 0x3273, 0x3274, 0x3443, 0x3444 },
    .{ 0x3275, 0x3276, 0x3277, 0x3445, 0x3446 },
    .{ 0x3278, 0x3279, 0x327A, 0x3447, 0x3448 },
    .{ 0x3440, 0x3441, 0x3442, 0x3449, 0x344A },
};

pub const GL_TEXTURE_2D: u32 = 0x0DE1;
pub const GL_TEXTURE_EXTERNAL_OES: u32 = 0x8D65;
pub const GL_RGBA: u32 = 0x1908;
pub const GL_ALPHA: u32 = 0x1906;
pub const GL_BGRA_EXT: u32 = 0x80E1;
pub const GL_UNSIGNED_BYTE: u32 = 0x1401;

// ---------------------------------------------------------------------------
// Pure planning: dma-buf import, SHM upload, projection, extensions
// ---------------------------------------------------------------------------

pub const DmabufPlane = struct {
    fd: i32 = -1,
    offset: u32 = 0,
    pitch: u32 = 0,
    modifier: u64 = DRM_FORMAT_MOD_INVALID,
};

/// What a linux-dmabuf wl_buffer (or a GBM scanout buffer) is, for EGLImage import.
pub const DmabufDesc = struct {
    width: u32,
    height: u32,
    format: u32,
    planes: [4]DmabufPlane = @splat(.{}),
    plane_count: u8 = 0,
};

/// Room for every attribute buildDmabufAttribs writes (7 + 4 planes x 10 + EGL_NONE).
pub const DMABUF_ATTRIBS_MAX = 7 + 4 * 10 + 1;

pub const DmabufError = error{ EmptySize, UnsupportedFormat, PlaneCountMismatch, BadPlane, MixedModifiers };

/// The EGL_LINUX_DMA_BUF_EXT attribute list for eglCreateImageKHR: size,
/// fourcc, then per plane fd/offset/pitch and (unless the modifier is
/// DRM_FORMAT_MOD_INVALID, the implicit one) modifier lo/hi, then EGL_NONE.
/// The linux-dmabuf protocol requires one modifier for all planes.
pub fn buildDmabufAttribs(desc: *const DmabufDesc, out: *[DMABUF_ATTRIBS_MAX]i32) DmabufError![]const i32 {
    if (desc.width == 0 or desc.height == 0 or desc.width > std.math.maxInt(i32) or desc.height > std.math.maxInt(i32)) return error.EmptySize;
    const want = formatPlaneCount(desc.format) orelse return error.UnsupportedFormat;
    if (desc.plane_count != want) return error.PlaneCountMismatch;
    const modifier = desc.planes[0].modifier;
    var n: usize = 0;
    const put = struct {
        fn f(o: *[DMABUF_ATTRIBS_MAX]i32, i: *usize, k: i32, v: i32) void {
            o[i.*] = k;
            o[i.* + 1] = v;
            i.* += 2;
        }
    }.f;
    put(out, &n, EGL_WIDTH, @intCast(desc.width));
    put(out, &n, EGL_HEIGHT, @intCast(desc.height));
    put(out, &n, EGL_LINUX_DRM_FOURCC_EXT, @bitCast(desc.format));
    for (desc.planes[0..desc.plane_count], 0..) |p, i| {
        if (p.fd < 0 or p.pitch == 0 or p.offset > std.math.maxInt(i32) or p.pitch > std.math.maxInt(i32)) return error.BadPlane;
        if (p.modifier != modifier) return error.MixedModifiers;
        const names = dmabuf_plane_attrs[i];
        put(out, &n, names[0], p.fd);
        put(out, &n, names[1], @intCast(p.offset));
        put(out, &n, names[2], @intCast(p.pitch));
        if (modifier != DRM_FORMAT_MOD_INVALID) {
            put(out, &n, names[3], @bitCast(@as(u32, @truncate(modifier))));
            put(out, &n, names[4], @bitCast(@as(u32, @truncate(modifier >> 32))));
        }
    }
    put(out, &n, EGL_IMAGE_PRESERVED_KHR, 1);
    out[n] = EGL_NONE;
    return out[0 .. n + 1];
}

/// How one SHM buffer reaches a GL_TEXTURE_2D.
pub const ShmUpload = struct {
    /// glTexImage2D's internalformat and format (GLES2 wants them equal).
    gl_format: u32,
    /// Swap the R and B bytes on the CPU first (BGRA without EXT_texture_format_BGRA8888).
    swizzle: bool,
    /// GL_UNPACK_ROW_LENGTH in pixels, 0 when rows are packed.
    row_length_px: u32,
    /// Upload row by row (padded rows and no EXT_unpack_subimage / ES3).
    per_row: bool,
    has_alpha: bool,
    bytes: usize,
};

/// Plan a wl_shm buffer's upload, or null when its format or geometry cannot be one.
pub fn planShmUpload(wl_format: u32, width: i32, height: i32, stride: i32, pool_size: usize, offset: u32, has_bgra: bool, has_row_length: bool) ?ShmUpload {
    if (width <= 0 or height <= 0 or stride <= 0) return null;
    const fmt = shmFormatToFourcc(wl_format);
    const bgra = switch (fmt) {
        DRM_FORMAT_ARGB8888, DRM_FORMAT_XRGB8888 => true,
        DRM_FORMAT_ABGR8888, DRM_FORMAT_XBGR8888 => false,
        else => return null,
    };
    const w: usize = @intCast(width);
    const h: usize = @intCast(height);
    const s: usize = @intCast(stride);
    if (s < w * 4 or s % 4 != 0) return null;
    const bytes = s * (h - 1) + w * 4;
    if (@as(usize, offset) + bytes > pool_size) return null;
    const padded = s != w * 4;
    return .{
        .gl_format = if (bgra and has_bgra) GL_BGRA_EXT else GL_RGBA,
        .swizzle = bgra and !has_bgra,
        .row_length_px = if (padded and has_row_length) @intCast(s / 4) else 0,
        .per_row = padded and !has_row_length,
        .has_alpha = formatHasAlpha(fmt),
        .bytes = bytes,
    };
}

/// u_proj for render/shaders.malm's vertex shaders: physical pixels (origin
/// top-left, y down) to clip space, with pixel row 0 landing in the target's
/// first row in memory, so a GBM scanout buffer and glReadPixels both read
/// top-down.
pub fn projection(width: u32, height: u32) [4]f32 {
    return .{ 2.0 / @as(f32, @floatFromInt(@max(width, 1))), 2.0 / @as(f32, @floatFromInt(@max(height, 1))), -1.0, -1.0 };
}

/// Whether the space-separated extension string `list` names `ext` exactly.
pub fn hasExtension(list: []const u8, ext: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, list, ' ');
    while (it.next()) |tok| if (std.mem.eql(u8, tok, ext)) return true;
    return false;
}

/// glReadPixels' RGBA bytes to 0xAARRGGBB words (the DRM ARGB8888 layout SoftRaster draws).
pub fn rgbaBytesToArgb(rgba: []const u8, out: []u32) void {
    const n = @min(rgba.len / 4, out.len);
    for (0..n) |i| {
        const p = rgba[i * 4 ..][0..4];
        out[i] = (@as(u32, p[3]) << 24) | (@as(u32, p[0]) << 16) | (@as(u32, p[1]) << 8) | p[2];
    }
}

/// Copy `upload.bytes` of SHM pixels into packed 0xAARRGGBB words (what
/// SoftRaster samples), swapping R and B for the ABGR/XBGR formats and
/// forcing alpha opaque for X formats.
pub fn copyShmToArgb(src: []const u8, wl_format: u32, width: u32, height: u32, stride: u32, out: []u32) bool {
    const fmt = shmFormatToFourcc(wl_format);
    if (out.len < @as(usize, width) * height) return false;
    if (height == 0 or src.len < @as(usize, stride) * (height - 1) + @as(usize, width) * 4) return false;
    for (0..height) |y| {
        const row = src[y * stride ..][0 .. width * 4];
        for (0..width) |x| {
            const v = std.mem.readInt(u32, row[x * 4 ..][0..4], .little);
            out[y * width + x] = switch (fmt) {
                DRM_FORMAT_ARGB8888 => v,
                DRM_FORMAT_XRGB8888 => v | 0xFF00_0000,
                DRM_FORMAT_ABGR8888 => (v & 0xFF00_FF00) | ((v >> 16) & 0xFF) | ((v & 0xFF) << 16),
                DRM_FORMAT_XBGR8888 => 0xFF00_0000 | ((v >> 16) & 0xFF) | (v & 0xFF00) | ((v & 0xFF) << 16),
                else => return false,
            };
        }
    }
    return true;
}

// ---------------------------------------------------------------------------
// GPU half: `Gpu` is RealGpu with -Dnative_gpu=true, else the NoGpu stub
// ---------------------------------------------------------------------------

pub const GpuError = error{
    NativeGpuDisabled,
    NoDisplay,
    EglInitFailed,
    MissingExtension,
    ContextFailed,
    ShaderCompileFailed,
    ProgramLinkFailed,
    FramebufferIncomplete,
    ImportFailed,
    GbmFailed,
    OutOfMemory,
};

pub const Platform = enum { gbm, surfaceless };

/// Where a frame is drawn: a framebuffer over a texture (offscreen) or over
/// an EGLImage of a dma-buf (a GBM scanout buffer).
pub const Target = struct {
    fbo: u32 = 0,
    tex: u32 = 0,
    rb: u32 = 0,
    image: ?*anyopaque = null,
    width: u32 = 0,
    height: u32 = 0,
};

/// A GBM buffer the display can scan out and GLES can draw into.
pub const ScanoutBuffer = struct {
    bo: ?*anyopaque = null,
    /// plane 0's fd is ours (gbm_bo_get_fd), closed by freeScanout.
    desc: DmabufDesc = .{ .width = 0, .height = 0, .format = 0 },
    /// GEM handle on the device GBM was created on, for DRM_IOCTL_MODE_ADDFB2.
    handle: u32 = 0,
    target: Target = .{},
};

pub const DrawStats = struct {
    cmds: usize = 0,
    draw_calls: usize = 0,
    skipped: usize = 0,
    /// The wallpaper's blur was (re)built this frame.
    bg_built: bool = false,
};

pub const InitOptions = struct {
    /// A DRM device fd (KMS card or render node) to create the GBM device on; -1 for none.
    drm_fd: i32 = -1,
    /// Fall back to EGL_PLATFORM_SURFACELESS_MESA when GBM is unavailable.
    surfaceless_fallback: bool = true,
};

/// The surface texture cache's size: wl_server.MAX_SURFACES.
pub const MAX_SURFACES = 128;

pub const Gpu = if (enabled) RealGpu else NoGpu;

/// Stands in for RealGpu without -Dnative_gpu: init fails, so nothing else is called.
const NoGpu = struct {
    platform: Platform = .surfaceless,

    pub fn init(_: *NoGpu, _: InitOptions) GpuError!void {
        return error.NativeGpuDisabled;
    }
    pub fn deinit(_: *NoGpu) void {}
    pub fn rendererName(_: *const NoGpu) []const u8 {
        return "";
    }
    pub fn canImportDmabuf(_: *const NoGpu) bool {
        return false;
    }
    pub fn uploadShm(_: *NoGpu, _: u16, _: []const u8, _: u32, _: i32, _: i32, _: i32) bool {
        return false;
    }
    pub fn importDmabuf(_: *NoGpu, _: u16, _: *const DmabufDesc) bool {
        return false;
    }
    pub fn dropSurface(_: *NoGpu, _: u16) void {}
    pub fn createOffscreenTarget(_: *NoGpu, _: u32, _: u32) GpuError!Target {
        return error.NativeGpuDisabled;
    }
    pub fn allocScanout(_: *NoGpu, _: u32, _: u32, _: u32) GpuError!ScanoutBuffer {
        return error.NativeGpuDisabled;
    }
    pub fn freeScanout(_: *NoGpu, _: *ScanoutBuffer) void {}
    pub fn destroyTarget(_: *NoGpu, _: *Target) void {}
    pub fn draw(_: *NoGpu, _: *const dl.DrawList, _: *const Target, _: ?*font.FontAtlas) DrawStats {
        return .{};
    }
    pub fn drawCached(_: *NoGpu, _: *const dl.DrawList, _: *const Target, _: ?*font.FontAtlas, _: bool) DrawStats {
        return .{};
    }
    pub fn glassCached(_: *const NoGpu, _: u64, _: [4]i32) bool {
        return false;
    }
    pub fn invalidateGlass(_: *NoGpu) void {}
    pub fn readPixels(_: *NoGpu, _: *const Target, _: []u32) bool {
        return false;
    }
    pub fn setWallpaper(_: *NoGpu, _: []const u8, _: u32, _: u32) bool {
        return false;
    }
    pub fn setCursorImage(_: *NoGpu, _: []const u32, _: u32, _: u32) bool {
        return false;
    }
    pub fn createFenceFd(_: *NoGpu) i32 {
        return -1;
    }
    pub fn finish(_: *NoGpu) void {}
};

/// GLES2 entry points and enums by their C names (font.FontAtlas.syncGpu takes this too).
pub const gl = if (enabled) GlApi else struct {};

const GlApi = struct {
    pub const GLuint = u32;
    pub const GLint = i32;
    pub const GLenum = u32;
    pub const GLsizei = i32;

    pub const GL_TEXTURE_2D = 0x0DE1;
    pub const GL_TEXTURE_EXTERNAL_OES = 0x8D65;
    pub const GL_TEXTURE_MIN_FILTER = 0x2801;
    pub const GL_TEXTURE_MAG_FILTER = 0x2800;
    pub const GL_TEXTURE_WRAP_S = 0x2802;
    pub const GL_TEXTURE_WRAP_T = 0x2803;
    pub const GL_LINEAR = 0x2601;
    pub const GL_NEAREST = 0x2600;
    pub const GL_CLAMP_TO_EDGE = 0x812F;
    pub const GL_RGBA = 0x1908;
    pub const GL_ALPHA = 0x1906;
    pub const GL_BGRA_EXT = 0x80E1;
    pub const GL_UNSIGNED_BYTE = 0x1401;
    pub const GL_FLOAT = 0x1406;
    pub const GL_FALSE = 0;
    pub const GL_UNPACK_ALIGNMENT = 0x0CF5;
    pub const GL_UNPACK_ROW_LENGTH = 0x0CF2;
    pub const GL_PACK_ALIGNMENT = 0x0D05;
    pub const GL_FRAMEBUFFER = 0x8D40;
    pub const GL_FRAMEBUFFER_BINDING = 0x8CA6;
    pub const GL_RENDERBUFFER = 0x8D41;
    pub const GL_COLOR_ATTACHMENT0 = 0x8CE0;
    pub const GL_FRAMEBUFFER_COMPLETE = 0x8CD5;
    pub const GL_COLOR_BUFFER_BIT = 0x4000;
    pub const GL_BLEND = 0x0BE2;
    pub const GL_SCISSOR_TEST = 0x0C11;
    pub const GL_ONE = 1;
    pub const GL_ONE_MINUS_SRC_ALPHA = 0x0303;
    pub const GL_TRIANGLES = 0x0004;
    pub const GL_TRIANGLE_STRIP = 0x0005;
    pub const GL_ARRAY_BUFFER = 0x8892;
    pub const GL_VERTEX_SHADER = 0x8B31;
    pub const GL_FRAGMENT_SHADER = 0x8B30;
    pub const GL_COMPILE_STATUS = 0x8B81;
    pub const GL_LINK_STATUS = 0x8B82;
    pub const GL_TEXTURE0 = 0x84C0;
    pub const GL_TEXTURE1 = 0x84C1;
    pub const GL_VENDOR = 0x1F00;
    pub const GL_RENDERER = 0x1F01;
    pub const GL_VERSION = 0x1F02;
    pub const GL_EXTENSIONS = 0x1F03;

    pub extern fn glGetString(name: u32) callconv(.c) ?[*:0]const u8;
    pub extern fn glGetError() callconv(.c) u32;
    pub extern fn glGetIntegerv(pname: u32, out: *i32) callconv(.c) void;
    pub extern fn glGenTextures(n: i32, textures: *u32) callconv(.c) void;
    pub extern fn glDeleteTextures(n: i32, textures: *const u32) callconv(.c) void;
    pub extern fn glBindTexture(target: u32, texture: u32) callconv(.c) void;
    pub extern fn glActiveTexture(texture: u32) callconv(.c) void;
    pub extern fn glTexParameteri(target: u32, pname: u32, param: i32) callconv(.c) void;
    pub extern fn glTexImage2D(target: u32, level: i32, internalformat: i32, width: i32, height: i32, border: i32, format: u32, type: u32, pixels: ?*const anyopaque) callconv(.c) void;
    pub extern fn glTexSubImage2D(target: u32, level: i32, xoffset: i32, yoffset: i32, width: i32, height: i32, format: u32, type: u32, pixels: ?*const anyopaque) callconv(.c) void;
    pub extern fn glPixelStorei(pname: u32, param: i32) callconv(.c) void;
    pub extern fn glGenFramebuffers(n: i32, fbs: *u32) callconv(.c) void;
    pub extern fn glDeleteFramebuffers(n: i32, fbs: *const u32) callconv(.c) void;
    pub extern fn glBindFramebuffer(target: u32, fb: u32) callconv(.c) void;
    pub extern fn glFramebufferTexture2D(target: u32, attachment: u32, textarget: u32, texture: u32, level: i32) callconv(.c) void;
    pub extern fn glFramebufferRenderbuffer(target: u32, attachment: u32, rbtarget: u32, rb: u32) callconv(.c) void;
    pub extern fn glCheckFramebufferStatus(target: u32) callconv(.c) u32;
    pub extern fn glGenRenderbuffers(n: i32, rbs: *u32) callconv(.c) void;
    pub extern fn glDeleteRenderbuffers(n: i32, rbs: *const u32) callconv(.c) void;
    pub extern fn glBindRenderbuffer(target: u32, rb: u32) callconv(.c) void;
    pub extern fn glViewport(x: i32, y: i32, w: i32, h: i32) callconv(.c) void;
    pub extern fn glScissor(x: i32, y: i32, w: i32, h: i32) callconv(.c) void;
    pub extern fn glClearColor(r: f32, g: f32, b: f32, a: f32) callconv(.c) void;
    pub extern fn glClear(mask: u32) callconv(.c) void;
    pub extern fn glEnable(cap: u32) callconv(.c) void;
    pub extern fn glDisable(cap: u32) callconv(.c) void;
    pub extern fn glBlendFunc(s: u32, d: u32) callconv(.c) void;
    pub extern fn glCreateShader(kind: u32) callconv(.c) u32;
    pub extern fn glShaderSource(shader: u32, count: i32, strings: *const [*:0]const u8, lengths: ?*const i32) callconv(.c) void;
    pub extern fn glCompileShader(shader: u32) callconv(.c) void;
    pub extern fn glGetShaderiv(shader: u32, pname: u32, out: *i32) callconv(.c) void;
    pub extern fn glGetShaderInfoLog(shader: u32, max: i32, len: ?*i32, log: [*]u8) callconv(.c) void;
    pub extern fn glDeleteShader(shader: u32) callconv(.c) void;
    pub extern fn glCreateProgram() callconv(.c) u32;
    pub extern fn glAttachShader(prog: u32, shader: u32) callconv(.c) void;
    pub extern fn glBindAttribLocation(prog: u32, index: u32, name: [*:0]const u8) callconv(.c) void;
    pub extern fn glLinkProgram(prog: u32) callconv(.c) void;
    pub extern fn glGetProgramiv(prog: u32, pname: u32, out: *i32) callconv(.c) void;
    pub extern fn glGetProgramInfoLog(prog: u32, max: i32, len: ?*i32, log: [*]u8) callconv(.c) void;
    pub extern fn glDeleteProgram(prog: u32) callconv(.c) void;
    pub extern fn glUseProgram(prog: u32) callconv(.c) void;
    pub extern fn glGetUniformLocation(prog: u32, name: [*:0]const u8) callconv(.c) i32;
    pub extern fn glUniform1f(loc: i32, v: f32) callconv(.c) void;
    pub extern fn glUniform1i(loc: i32, v: i32) callconv(.c) void;
    pub extern fn glUniform2f(loc: i32, a: f32, b: f32) callconv(.c) void;
    pub extern fn glUniform4f(loc: i32, a: f32, b: f32, c: f32, d: f32) callconv(.c) void;
    pub extern fn glEnableVertexAttribArray(index: u32) callconv(.c) void;
    pub extern fn glDisableVertexAttribArray(index: u32) callconv(.c) void;
    pub extern fn glVertexAttribPointer(index: u32, size: i32, type: u32, normalized: u8, stride: i32, ptr: ?*const anyopaque) callconv(.c) void;
    pub extern fn glBindBuffer(target: u32, buf: u32) callconv(.c) void;
    pub extern fn glDrawArrays(mode: u32, first: i32, count: i32) callconv(.c) void;
    pub extern fn glCopyTexSubImage2D(target: u32, level: i32, xoff: i32, yoff: i32, x: i32, y: i32, w: i32, h: i32) callconv(.c) void;
    pub extern fn glReadPixels(x: i32, y: i32, w: i32, h: i32, format: u32, type: u32, pixels: *anyopaque) callconv(.c) void;
    pub extern fn glFlush() callconv(.c) void;
    pub extern fn glFinish() callconv(.c) void;
};

const EglApi = struct {
    pub extern fn eglGetProcAddress(name: [*:0]const u8) callconv(.c) ?*const anyopaque;
    pub extern fn eglQueryString(dpy: ?*anyopaque, name: i32) callconv(.c) ?[*:0]const u8;
    pub extern fn eglInitialize(dpy: ?*anyopaque, major: ?*i32, minor: ?*i32) callconv(.c) u32;
    pub extern fn eglTerminate(dpy: ?*anyopaque) callconv(.c) u32;
    pub extern fn eglBindAPI(api: u32) callconv(.c) u32;
    pub extern fn eglCreateContext(dpy: ?*anyopaque, config: ?*anyopaque, share: ?*anyopaque, attribs: [*]const i32) callconv(.c) ?*anyopaque;
    pub extern fn eglDestroyContext(dpy: ?*anyopaque, ctx: ?*anyopaque) callconv(.c) u32;
    pub extern fn eglMakeCurrent(dpy: ?*anyopaque, draw: ?*anyopaque, read: ?*anyopaque, ctx: ?*anyopaque) callconv(.c) u32;
    pub extern fn eglGetError() callconv(.c) i32;
    pub extern fn eglReleaseThread() callconv(.c) u32;
};

const GbmBoHandle = extern union { ptr: ?*anyopaque, s32: i32, u32_: u32, s64: i64, u64_: u64 };

const GbmApi = struct {
    pub const GBM_BO_USE_SCANOUT: u32 = 1 << 0;
    pub const GBM_BO_USE_RENDERING: u32 = 1 << 2;
    pub extern fn gbm_create_device(fd: i32) callconv(.c) ?*anyopaque;
    pub extern fn gbm_device_destroy(dev: *anyopaque) callconv(.c) void;
    pub extern fn gbm_bo_create(dev: *anyopaque, w: u32, h: u32, format: u32, flags: u32) callconv(.c) ?*anyopaque;
    pub extern fn gbm_bo_destroy(bo: *anyopaque) callconv(.c) void;
    pub extern fn gbm_bo_get_fd(bo: *anyopaque) callconv(.c) i32;
    pub extern fn gbm_bo_get_stride(bo: *anyopaque) callconv(.c) u32;
    pub extern fn gbm_bo_get_offset(bo: *anyopaque, plane: i32) callconv(.c) u32;
    pub extern fn gbm_bo_get_modifier(bo: *anyopaque) callconv(.c) u64;
    pub extern fn gbm_bo_get_handle(bo: *anyopaque) callconv(.c) GbmBoHandle;
};

const Procs = struct {
    getPlatformDisplay: ?*const fn (platform: u32, native: ?*anyopaque, attribs: ?[*]const i32) callconv(.c) ?*anyopaque = null,
    createImage: ?*const fn (dpy: ?*anyopaque, ctx: ?*anyopaque, target: u32, buffer: ?*anyopaque, attribs: [*]const i32) callconv(.c) ?*anyopaque = null,
    destroyImage: ?*const fn (dpy: ?*anyopaque, image: ?*anyopaque) callconv(.c) u32 = null,
    imageTargetTexture: ?*const fn (target: u32, image: ?*anyopaque) callconv(.c) void = null,
    imageTargetRenderbuffer: ?*const fn (target: u32, image: ?*anyopaque) callconv(.c) void = null,
    createSync: ?*const fn (dpy: ?*anyopaque, kind: u32, attribs: [*]const i32) callconv(.c) ?*anyopaque = null,
    destroySync: ?*const fn (dpy: ?*anyopaque, sync: ?*anyopaque) callconv(.c) u32 = null,
    dupNativeFence: ?*const fn (dpy: ?*anyopaque, sync: ?*anyopaque) callconv(.c) i32 = null,
};

fn OptChild(comptime T: type) type {
    return @typeInfo(T).optional.child;
}

fn loadProc(comptime T: type, name: [*:0]const u8) ?T {
    const p = EglApi.eglGetProcAddress(name) orelse return null;
    return @ptrCast(@alignCast(p));
}

const Prog = struct {
    id: u32 = 0,
    u: [16]i32 = @splat(-1),

    fn compile(kind: u32, src: [:0]const u8) GpuError!u32 {
        const g = GlApi;
        const sh = g.glCreateShader(kind);
        const p: [*:0]const u8 = src.ptr;
        g.glShaderSource(sh, 1, &p, null);
        g.glCompileShader(sh);
        var ok: i32 = 0;
        g.glGetShaderiv(sh, g.GL_COMPILE_STATUS, &ok);
        if (ok == 0) {
            var log: [512]u8 = undefined;
            var n: i32 = 0;
            g.glGetShaderInfoLog(sh, log.len, &n, &log);
            std.log.err("native gpu: shader: {s}", .{log[0..@intCast(@max(n, 0))]});
            g.glDeleteShader(sh);
            return error.ShaderCompileFailed;
        }
        return sh;
    }

    /// Attributes a_pos, a_uv and a_col at locations 0, 1 and 2; uniforms in `names` order.
    fn build(vs: [:0]const u8, fs: [:0]const u8, comptime names: []const [:0]const u8) GpuError!Prog {
        const g = GlApi;
        const v = try compile(g.GL_VERTEX_SHADER, vs);
        defer g.glDeleteShader(v);
        const f = try compile(g.GL_FRAGMENT_SHADER, fs);
        defer g.glDeleteShader(f);
        const id = g.glCreateProgram();
        g.glAttachShader(id, v);
        g.glAttachShader(id, f);
        g.glBindAttribLocation(id, 0, "a_pos");
        g.glBindAttribLocation(id, 1, "a_uv");
        g.glBindAttribLocation(id, 2, "a_col");
        g.glLinkProgram(id);
        var ok: i32 = 0;
        g.glGetProgramiv(id, g.GL_LINK_STATUS, &ok);
        if (ok == 0) {
            g.glDeleteProgram(id);
            return error.ProgramLinkFailed;
        }
        var p: Prog = .{ .id = id };
        inline for (names, 0..) |n, i| p.u[i] = g.glGetUniformLocation(id, n.ptr);
        return p;
    }
};

const rect_uniforms = [_][:0]const u8{ "u_proj", "u_rect", "u_size", "u_pad", "u_radius", "u_border_w", "u_fill_col", "u_border_col", "u_shadow_sigma", "u_shadow_col" };
const tex_uniforms = [_][:0]const u8{ "u_proj", "u_rect", "u_uv", "u_size", "u_radius", "u_border_w", "u_border_col", "u_opacity", "u_has_alpha", "u_tex" };
const glyph_uniforms = [_][:0]const u8{ "u_proj", "u_clip_rect", "u_clip_radius", "u_is_color", "u_atlas" };
const edge_uniforms = [_][:0]const u8{ "u_proj", "u_rect", "u_size", "u_radius", "u_bezel", "u_refr", "u_sharp_k", "u_spec", "u_opacity", "u_mode", "u_blur_rect", "u_sharp_rect", "u_tint", "u_light", "u_blur", "u_sharp" };
const kawase_uniforms = [_][:0]const u8{ "u_proj", "u_rect", "u_halfpixel", "u_uvxf", "u_tex" };

/// A render-to-texture level of a glass blur chain (LINEAR, CLAMP_TO_EDGE).
const BlurLevel = struct { fb: u32 = 0, tex: u32 = 0, w: i32 = 0, h: i32 = 0 };

/// One glass pane's textures, kept across frames and resized as boxes change:
/// the copied backdrop (the sharp source) and the Kawase chain over it.
const GlassPane = struct {
    src: u32 = 0,
    src_w: i32 = 0,
    src_h: i32 = 0,
    lv: [3]BlurLevel = @splat(.{}),
    box: [4]i32 = .{ 0, 0, 0, 0 },
    valid: bool = false,
};

/// A live blur kept across frames for one glass key (glass.malm's Live).
const LivePane = struct { key: u64 = 0, pane: GlassPane = .{}, used: u64 = 0 };
/// Frames an unused live blur is kept (glass.malm's live-keep-frames).
const live_keep_frames: u64 = 600;

const SurfTex = struct {
    tex: u32 = 0,
    image: ?*anyopaque = null,
    width: u32 = 0,
    height: u32 = 0,
    has_alpha: bool = true,
    external: bool = false,
};

const unit_quad = [8]f32{ 0, 0, 1, 0, 0, 1, 1, 1 };
const GLYPH_BATCH = 512;

const RealGpu = struct {
    dpy: ?*anyopaque = null,
    ctx: ?*anyopaque = null,
    gbm: ?*anyopaque = null,
    platform: Platform = .surfaceless,
    procs: Procs = .{},
    has_bgra: bool = false,
    has_row_length: bool = false,
    has_fence: bool = false,
    has_external: bool = false,
    p_rect: Prog = .{},
    p_tex: Prog = .{},
    p_ext: Prog = .{},
    p_glyph: Prog = .{},
    p_edge: Prog = .{},
    p_down: Prog = .{},
    p_up: Prog = .{},
    panes: [dl.GLASS_SLOTS]GlassPane = @splat(.{}),
    /// The pane each slot's backdrop drew from this frame (its rim reads it).
    slot_pane: [dl.GLASS_SLOTS]?*GlassPane = @splat(null),
    /// Blurs kept across frames: the wallpaper's (tiled windows read it,
    /// valid while `bg_levels` and its size hold) and live ones by key.
    bg: GlassPane = .{},
    bg_levels: u8 = 0,
    /// A draw without the cache builds the wallpaper's blur here, once.
    bg_scratch: GlassPane = .{},
    bg_scratch_levels: u8 = 0,
    live: [dl.GLASS_LIVE_MAX]LivePane = @splat(.{}),
    glass_frame: u64 = 0,
    /// This draw keeps and reuses blurs (drawCached); off rebuilds them all.
    use_cache: bool = false,
    bg_built: bool = false,
    /// This draw's wallpaper placement and clear (the bg blur draws them alone).
    wallpaper_cmd: ?dl.TexCmd = null,
    clear_col: dl.Color = .{},
    wp_tex: u32 = 0,
    /// The pointer's image (setCursorImage), the `.cursor` texture source.
    cursor_tex: u32 = 0,
    /// Built-in macOS SDF cursor atlas (ensureCursorAtlas), the `.cursor_atlas` texture source.
    cursor_atlas_tex: u32 = 0,
    surfaces: [MAX_SURFACES]SurfTex = @splat(.{}),
    glyph_verts: [GLYPH_BATCH * 6 * 8]f32 = undefined,
    scratch: ?[]u8 = null,

    /// Create the EGL display (GBM on `opts.drm_fd`, else surfaceless), a
    /// GLES2 context with no surface, and the shader programs; leave it current.
    pub fn init(self: *RealGpu, opts: InitOptions) GpuError!void {
        const E = EglApi;
        self.* = .{};
        errdefer self.deinit();
        const client_exts = std.mem.span(E.eglQueryString(null, EGL_EXTENSIONS) orelse "");
        self.procs.getPlatformDisplay = loadProc(OptChild(@FieldType(Procs, "getPlatformDisplay")), "eglGetPlatformDisplayEXT");
        const gpd = self.procs.getPlatformDisplay orelse return error.MissingExtension;

        if (opts.drm_fd >= 0 and (hasExtension(client_exts, "EGL_KHR_platform_gbm") or hasExtension(client_exts, "EGL_MESA_platform_gbm"))) {
            if (GbmApi.gbm_create_device(opts.drm_fd)) |dev| {
                self.gbm = dev;
                self.dpy = gpd(EGL_PLATFORM_GBM_KHR, dev, null);
                self.platform = .gbm;
            }
        }
        if (self.dpy == null) {
            if (!opts.surfaceless_fallback or !hasExtension(client_exts, "EGL_MESA_platform_surfaceless")) return error.NoDisplay;
            self.dpy = gpd(EGL_PLATFORM_SURFACELESS_MESA, null, null);
            self.platform = .surfaceless;
        }
        if (self.dpy == null) return error.NoDisplay;
        if (E.eglInitialize(self.dpy, null, null) != EGL_TRUE) {
            self.dpy = null;
            return error.EglInitFailed;
        }
        const exts = std.mem.span(E.eglQueryString(self.dpy, EGL_EXTENSIONS) orelse "");
        if (!hasExtension(exts, "EGL_KHR_surfaceless_context")) return error.MissingExtension;
        if (!hasExtension(exts, "EGL_KHR_no_config_context") and !hasExtension(exts, "EGL_MESA_configless_context")) return error.MissingExtension;
        if (E.eglBindAPI(EGL_OPENGL_ES_API) != EGL_TRUE) return error.ContextFailed;
        const ctx_attribs = [_]i32{ EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE };
        self.ctx = E.eglCreateContext(self.dpy, null, null, &ctx_attribs) orelse return error.ContextFailed;
        if (E.eglMakeCurrent(self.dpy, null, null, self.ctx) != EGL_TRUE) return error.ContextFailed;

        if (hasExtension(exts, "EGL_KHR_image_base") and hasExtension(exts, "EGL_EXT_image_dma_buf_import")) {
            self.procs.createImage = loadProc(OptChild(@FieldType(Procs, "createImage")), "eglCreateImageKHR");
            self.procs.destroyImage = loadProc(OptChild(@FieldType(Procs, "destroyImage")), "eglDestroyImageKHR");
        }
        if (hasExtension(exts, "EGL_ANDROID_native_fence_sync")) {
            self.procs.createSync = loadProc(OptChild(@FieldType(Procs, "createSync")), "eglCreateSyncKHR");
            self.procs.destroySync = loadProc(OptChild(@FieldType(Procs, "destroySync")), "eglDestroySyncKHR");
            self.procs.dupNativeFence = loadProc(OptChild(@FieldType(Procs, "dupNativeFence")), "eglDupNativeFenceFDANDROID");
            self.has_fence = self.procs.createSync != null and self.procs.dupNativeFence != null;
        }

        const G = GlApi;
        const gl_exts = std.mem.span(G.glGetString(G.GL_EXTENSIONS) orelse "");
        const version = std.mem.span(G.glGetString(G.GL_VERSION) orelse "");
        self.has_bgra = hasExtension(gl_exts, "GL_EXT_texture_format_BGRA8888");
        self.has_row_length = hasExtension(gl_exts, "GL_EXT_unpack_subimage") or std.mem.startsWith(u8, version, "OpenGL ES 3");
        if (hasExtension(gl_exts, "GL_OES_EGL_image")) {
            self.procs.imageTargetTexture = loadProc(OptChild(@FieldType(Procs, "imageTargetTexture")), "glEGLImageTargetTexture2DOES");
            self.procs.imageTargetRenderbuffer = loadProc(OptChild(@FieldType(Procs, "imageTargetRenderbuffer")), "glEGLImageTargetRenderbufferStorageOES");
        }
        self.has_external = hasExtension(gl_exts, "GL_OES_EGL_image_external");

        self.p_rect = try Prog.build(shaders.quad_vert, shaders.ui_sdf_frag, &rect_uniforms);
        self.p_tex = try Prog.build(shaders.window_vert, shaders.window_2d_frag, &tex_uniforms);
        if (self.has_external) self.p_ext = Prog.build(shaders.window_vert, shaders.window_ext_frag, &tex_uniforms) catch .{};
        self.p_glyph = try Prog.build(shaders.term_glyph_vert, shaders.term_glyph_frag, &glyph_uniforms);
        // No glass without its programs: a :glass pane then draws as its fill.
        self.p_edge = Prog.build(shaders.quad_vert, glass_glsl.edge_frag, &edge_uniforms) catch .{};
        self.p_down = Prog.build(shaders.quad_vert, glass_glsl.down_frag, &kawase_uniforms) catch .{};
        self.p_up = Prog.build(shaders.quad_vert, glass_glsl.up_frag, &kawase_uniforms) catch .{};
    }

    pub fn deinit(self: *RealGpu) void {
        const E = EglApi;
        if (self.ctx != null) {
            for (0..MAX_SURFACES) |i| self.dropSurface(@intCast(i));
            for (&self.panes) |*pn| freePane(pn);
            self.invalidateGlass();
            if (self.wp_tex != 0) GlApi.glDeleteTextures(1, &self.wp_tex);
            if (self.cursor_tex != 0) GlApi.glDeleteTextures(1, &self.cursor_tex);
            if (self.cursor_atlas_tex != 0) GlApi.glDeleteTextures(1, &self.cursor_atlas_tex);
            self.wp_tex = 0;
            if (self.cursor_tex != 0) GlApi.glDeleteTextures(1, &self.cursor_tex);
            self.cursor_tex = 0;
            for ([_]*Prog{ &self.p_rect, &self.p_tex, &self.p_ext, &self.p_glyph, &self.p_edge, &self.p_down, &self.p_up }) |p| {
                if (p.id != 0) GlApi.glDeleteProgram(p.id);
                p.* = .{};
            }
            _ = E.eglMakeCurrent(self.dpy, null, null, null);
            _ = E.eglDestroyContext(self.dpy, self.ctx);
            self.ctx = null;
        }
        if (self.dpy != null) {
            _ = E.eglTerminate(self.dpy);
            self.dpy = null;
        }
        if (self.gbm) |dev| GbmApi.gbm_device_destroy(dev);
        self.gbm = null;
        if (self.scratch) |s| std.heap.page_allocator.free(s);
        self.scratch = null;
    }

    pub fn rendererName(_: *const RealGpu) []const u8 {
        return std.mem.span(GlApi.glGetString(GlApi.GL_RENDERER) orelse "");
    }

    pub fn canImportDmabuf(self: *const RealGpu) bool {
        return self.procs.createImage != null and self.procs.imageTargetTexture != null;
    }

    fn surfTex(self: *RealGpu, idx: u16) ?*SurfTex {
        if (idx >= MAX_SURFACES) return null;
        return &self.surfaces[idx];
    }

    pub fn dropSurface(self: *RealGpu, idx: u16) void {
        const st = self.surfTex(idx) orelse return;
        if (st.tex != 0) GlApi.glDeleteTextures(1, &st.tex);
        if (st.image != null) {
            if (self.procs.destroyImage) |d| _ = d(self.dpy, st.image);
        }
        st.* = .{};
    }

    /// Copy one SHM buffer (`pixels` from its offset) into surface `idx`'s
    /// GL_TEXTURE_2D: copy-on-commit, so the client may reuse the buffer at once.
    pub fn uploadShm(self: *RealGpu, idx: u16, pixels: []const u8, wl_format: u32, width: i32, height: i32, stride: i32) bool {
        const G = GlApi;
        const plan = planShmUpload(wl_format, width, height, stride, pixels.len, 0, self.has_bgra, self.has_row_length) orelse return false;
        const st = self.surfTex(idx) orelse return false;
        const w: u32 = @intCast(width);
        const h: u32 = @intCast(height);
        if (st.external or st.image != null or st.width != w or st.height != h) {
            self.dropSurface(idx);
        }
        const fresh = st.tex == 0;
        if (fresh) {
            G.glGenTextures(1, &st.tex);
            G.glBindTexture(G.GL_TEXTURE_2D, st.tex);
            G.glTexParameteri(G.GL_TEXTURE_2D, G.GL_TEXTURE_MIN_FILTER, G.GL_LINEAR);
            G.glTexParameteri(G.GL_TEXTURE_2D, G.GL_TEXTURE_MAG_FILTER, G.GL_LINEAR);
            G.glTexParameteri(G.GL_TEXTURE_2D, G.GL_TEXTURE_WRAP_S, G.GL_CLAMP_TO_EDGE);
            G.glTexParameteri(G.GL_TEXTURE_2D, G.GL_TEXTURE_WRAP_T, G.GL_CLAMP_TO_EDGE);
        } else {
            G.glBindTexture(G.GL_TEXTURE_2D, st.tex);
        }
        st.width = w;
        st.height = h;
        st.has_alpha = plan.has_alpha;
        st.external = false;

        var src: []const u8 = pixels[0..plan.bytes];
        var src_stride: usize = @intCast(stride);
        if (plan.swizzle) {
            const need = @as(usize, w) * h * 4;
            if (self.scratch == null or self.scratch.?.len < need) {
                if (self.scratch) |s| std.heap.page_allocator.free(s);
                self.scratch = std.heap.page_allocator.alloc(u8, need) catch return false;
            }
            const dst = self.scratch.?[0..need];
            for (0..h) |y| for (0..w) |x| {
                const s = src[y * src_stride + x * 4 ..][0..4];
                const d = dst[(y * w + x) * 4 ..][0..4];
                d.* = .{ s[2], s[1], s[0], s[3] };
            };
            src = dst;
            src_stride = @as(usize, w) * 4;
        }
        G.glPixelStorei(G.GL_UNPACK_ALIGNMENT, 4);
        const padded = src_stride != @as(usize, w) * 4;
        if (!padded or plan.row_length_px != 0) {
            if (padded) G.glPixelStorei(G.GL_UNPACK_ROW_LENGTH, @intCast(plan.row_length_px));
            if (fresh) {
                G.glTexImage2D(G.GL_TEXTURE_2D, 0, @intCast(plan.gl_format), width, height, 0, plan.gl_format, G.GL_UNSIGNED_BYTE, src.ptr);
            } else {
                G.glTexSubImage2D(G.GL_TEXTURE_2D, 0, 0, 0, width, height, plan.gl_format, G.GL_UNSIGNED_BYTE, src.ptr);
            }
            if (padded) G.glPixelStorei(G.GL_UNPACK_ROW_LENGTH, 0);
        } else {
            if (fresh) G.glTexImage2D(G.GL_TEXTURE_2D, 0, @intCast(plan.gl_format), width, height, 0, plan.gl_format, G.GL_UNSIGNED_BYTE, null);
            for (0..h) |y| G.glTexSubImage2D(G.GL_TEXTURE_2D, 0, 0, @intCast(y), width, 1, plan.gl_format, G.GL_UNSIGNED_BYTE, src[y * src_stride ..].ptr);
        }
        return G.glGetError() == 0;
    }

    fn createImage(self: *RealGpu, desc: *const DmabufDesc) ?*anyopaque {
        const create = self.procs.createImage orelse return null;
        var attrs: [DMABUF_ATTRIBS_MAX]i32 = undefined;
        const list = buildDmabufAttribs(desc, &attrs) catch return null;
        return create(self.dpy, null, EGL_LINUX_DMA_BUF_EXT, null, list.ptr);
    }

    /// Import a linux-dmabuf wl_buffer as surface `idx`'s texture (zero copy:
    /// EGLImageKHR + glEGLImageTargetTexture2DOES); YUV through GL_TEXTURE_EXTERNAL_OES.
    pub fn importDmabuf(self: *RealGpu, idx: u16, desc: *const DmabufDesc) bool {
        const G = GlApi;
        const bind = self.procs.imageTargetTexture orelse return false;
        _ = self.surfTex(idx) orelse return false;
        self.dropSurface(idx);
        const image = self.createImage(desc) orelse return false;
        const st = &self.surfaces[idx];
        const external = formatIsYuv(desc.format);
        if (external and self.p_ext.id == 0) {
            if (self.procs.destroyImage) |d| _ = d(self.dpy, image);
            return false;
        }
        const target: u32 = if (external) G.GL_TEXTURE_EXTERNAL_OES else G.GL_TEXTURE_2D;
        G.glGenTextures(1, &st.tex);
        G.glBindTexture(target, st.tex);
        G.glTexParameteri(target, G.GL_TEXTURE_MIN_FILTER, G.GL_LINEAR);
        G.glTexParameteri(target, G.GL_TEXTURE_MAG_FILTER, G.GL_LINEAR);
        G.glTexParameteri(target, G.GL_TEXTURE_WRAP_S, G.GL_CLAMP_TO_EDGE);
        G.glTexParameteri(target, G.GL_TEXTURE_WRAP_T, G.GL_CLAMP_TO_EDGE);
        bind(target, image);
        st.image = image;
        st.width = desc.width;
        st.height = desc.height;
        st.has_alpha = formatHasAlpha(desc.format);
        st.external = external;
        if (G.glGetError() != 0) {
            self.dropSurface(idx);
            return false;
        }
        return true;
    }

    fn finishTarget(t: *Target) GpuError!void {
        const G = GlApi;
        G.glGenFramebuffers(1, &t.fbo);
        G.glBindFramebuffer(G.GL_FRAMEBUFFER, t.fbo);
        if (t.tex != 0) {
            G.glFramebufferTexture2D(G.GL_FRAMEBUFFER, G.GL_COLOR_ATTACHMENT0, G.GL_TEXTURE_2D, t.tex, 0);
        } else {
            G.glFramebufferRenderbuffer(G.GL_FRAMEBUFFER, G.GL_COLOR_ATTACHMENT0, G.GL_RENDERBUFFER, t.rb);
        }
        if (G.glCheckFramebufferStatus(G.GL_FRAMEBUFFER) != G.GL_FRAMEBUFFER_COMPLETE) return error.FramebufferIncomplete;
    }

    /// An RGBA texture-backed framebuffer of `width` x `height` (headless frames).
    pub fn createOffscreenTarget(self: *RealGpu, width: u32, height: u32) GpuError!Target {
        const G = GlApi;
        var t: Target = .{ .width = width, .height = height };
        errdefer self.destroyTarget(&t);
        G.glGenTextures(1, &t.tex);
        G.glBindTexture(G.GL_TEXTURE_2D, t.tex);
        G.glTexParameteri(G.GL_TEXTURE_2D, G.GL_TEXTURE_MIN_FILTER, G.GL_NEAREST);
        G.glTexParameteri(G.GL_TEXTURE_2D, G.GL_TEXTURE_MAG_FILTER, G.GL_NEAREST);
        G.glTexImage2D(G.GL_TEXTURE_2D, 0, G.GL_RGBA, @intCast(width), @intCast(height), 0, G.GL_RGBA, G.GL_UNSIGNED_BYTE, null);
        try finishTarget(&t);
        return t;
    }

    /// A framebuffer over an EGLImage of `desc` (glEGLImageTargetRenderbufferStorageOES).
    pub fn createDmabufTarget(self: *RealGpu, desc: *const DmabufDesc) GpuError!Target {
        const G = GlApi;
        const bind = self.procs.imageTargetRenderbuffer orelse return error.MissingExtension;
        var t: Target = .{ .width = desc.width, .height = desc.height };
        errdefer self.destroyTarget(&t);
        t.image = self.createImage(desc) orelse return error.ImportFailed;
        G.glGenRenderbuffers(1, &t.rb);
        G.glBindRenderbuffer(G.GL_RENDERBUFFER, t.rb);
        bind(G.GL_RENDERBUFFER, t.image);
        try finishTarget(&t);
        return t;
    }

    pub fn destroyTarget(self: *RealGpu, t: *Target) void {
        const G = GlApi;
        if (t.fbo != 0) G.glDeleteFramebuffers(1, &t.fbo);
        if (t.tex != 0) G.glDeleteTextures(1, &t.tex);
        if (t.rb != 0) G.glDeleteRenderbuffers(1, &t.rb);
        if (t.image != null) {
            if (self.procs.destroyImage) |d| _ = d(self.dpy, t.image);
        }
        t.* = .{};
    }

    /// A `format` buffer GBM allocates for scanout and rendering, with a framebuffer over it.
    pub fn allocScanout(self: *RealGpu, width: u32, height: u32, format: u32) GpuError!ScanoutBuffer {
        const B = GbmApi;
        const dev = self.gbm orelse return error.GbmFailed;
        const bo = B.gbm_bo_create(dev, width, height, format, B.GBM_BO_USE_SCANOUT | B.GBM_BO_USE_RENDERING) orelse return error.GbmFailed;
        var sb: ScanoutBuffer = .{ .bo = bo };
        errdefer self.freeScanout(&sb);
        const fd = B.gbm_bo_get_fd(bo);
        if (fd < 0) return error.GbmFailed;
        sb.desc = .{ .width = width, .height = height, .format = format, .plane_count = 1 };
        sb.desc.planes[0] = .{ .fd = fd, .offset = B.gbm_bo_get_offset(bo, 0), .pitch = B.gbm_bo_get_stride(bo), .modifier = B.gbm_bo_get_modifier(bo) };
        sb.handle = B.gbm_bo_get_handle(bo).u32_;
        sb.target = try self.createDmabufTarget(&sb.desc);
        return sb;
    }

    pub fn freeScanout(self: *RealGpu, sb: *ScanoutBuffer) void {
        self.destroyTarget(&sb.target);
        if (sb.desc.planes[0].fd >= 0) _ = std.os.linux.close(sb.desc.planes[0].fd);
        if (sb.bo) |bo| GbmApi.gbm_bo_destroy(bo);
        sb.* = .{};
    }

    /// Execute `list` into `target`: rects through ui_sdf, textures through
    /// window_2d / window_ext, glyphs batched through term_glyph (render/shaders.malm).
    pub fn draw(self: *RealGpu, list: *const dl.DrawList, target: *const Target, atlas: ?*font.FontAtlas) DrawStats {
        return self.drawCached(list, target, atlas, false);
    }

    /// draw, keeping glass blurs across frames when `cache`: a `bg` command
    /// reads the wallpaper's blur, a keyed one that need not `rebuild` reuses
    /// its live blur. A `list.damage` repaints only that region.
    pub fn drawCached(self: *RealGpu, list: *const dl.DrawList, target: *const Target, atlas: ?*font.FontAtlas, cache: bool) DrawStats {
        self.use_cache = cache;
        self.bg_built = false;
        self.slot_pane = @splat(null);
        self.bg_scratch.valid = false;
        if (cache) self.beginGlassFrame();
        self.wallpaper_cmd = list.wallpaper;
        self.clear_col = list.clear;
        var stats = self.drawList(list, target, atlas);
        stats.bg_built = self.bg_built;
        return stats;
    }

    fn drawList(self: *RealGpu, list: *const dl.DrawList, target: *const Target, atlas: ?*font.FontAtlas) DrawStats {
        const G = GlApi;
        var stats: DrawStats = .{};
        if (atlas) |a| a.syncGpu(GlApi);
        const proj = projection(target.width, target.height);
        G.glBindFramebuffer(G.GL_FRAMEBUFFER, target.fbo);
        G.glViewport(0, 0, @intCast(target.width), @intCast(target.height));
        G.glDisable(G.GL_SCISSOR_TEST);
        const cl = list.clear;
        G.glClearColor(cl.r * cl.a, cl.g * cl.a, cl.b * cl.a, cl.a);
        if (list.damage) |d| {
            if (scissor(d, list.output())) {
                G.glEnable(G.GL_SCISSOR_TEST);
                G.glClear(G.GL_COLOR_BUFFER_BIT);
            }
        } else G.glClear(G.GL_COLOR_BUFFER_BIT);
        G.glEnable(G.GL_BLEND);
        G.glBlendFunc(G.GL_ONE, G.GL_ONE_MINUS_SRC_ALPHA);
        G.glEnable(G.GL_SCISSOR_TEST);
        G.glBindBuffer(G.GL_ARRAY_BUFFER, 0);

        const out = list.output();
        var batch: usize = 0;
        var batch_clip: dl.Rect = .{};
        var batch_color = false;
        for (list.items()) |cmd| {
            switch (cmd) {
                .glyph => |gc| {
                    const a = atlas orelse {
                        stats.skipped += 1;
                        continue;
                    };
                    const tex = if (gc.color_glyph) a.gl_tex_color else a.gl_tex;
                    if (tex == 0) {
                        stats.skipped += 1;
                        continue;
                    }
                    if (batch > 0 and (batch >= GLYPH_BATCH or gc.color_glyph != batch_color or !std.meta.eql(gc.clip, batch_clip))) {
                        self.flushGlyphs(proj, batch_clip, out, batch_color, a, batch, &stats);
                        batch = 0;
                    }
                    batch_clip = gc.clip;
                    batch_color = gc.color_glyph;
                    self.pushGlyph(batch, gc);
                    batch += 1;
                    stats.cmds += 1;
                },
                else => {
                    if (batch > 0) {
                        self.flushGlyphs(proj, batch_clip, out, batch_color, atlas.?, batch, &stats);
                        batch = 0;
                    }
                    if (self.drawOne(cmd, proj, out)) {
                        stats.cmds += 1;
                        stats.draw_calls += 1;
                    } else stats.skipped += 1;
                },
            }
        }
        if (batch > 0) self.flushGlyphs(proj, batch_clip, out, batch_color, atlas.?, batch, &stats);
        G.glDisable(G.GL_SCISSOR_TEST);
        return stats;
    }

    fn scissor(clip: dl.Rect, out: dl.Rect) bool {
        const c = clip.intersect(out);
        if (c.isEmpty()) return false;
        const x0 = @floor(c.x);
        const y0 = @floor(c.y);
        GlApi.glScissor(@intFromFloat(x0), @intFromFloat(y0), @intFromFloat(@ceil(c.x + c.w) - x0), @intFromFloat(@ceil(c.y + c.h) - y0));
        return true;
    }

    fn bindQuad() void {
        const G = GlApi;
        G.glEnableVertexAttribArray(0);
        G.glEnableVertexAttribArray(1);
        G.glDisableVertexAttribArray(2);
        G.glVertexAttribPointer(0, 2, G.GL_FLOAT, G.GL_FALSE, 0, &unit_quad);
        G.glVertexAttribPointer(1, 2, G.GL_FLOAT, G.GL_FALSE, 0, &unit_quad);
    }

    fn drawOne(self: *RealGpu, cmd: dl.Cmd, proj: [4]f32, out: dl.Rect) bool {
        const G = GlApi;
        switch (cmd) {
            .rect => |rc| {
                if (!scissor(rc.clip, out)) return false;
                const p = &self.p_rect;
                G.glUseProgram(p.id);
                G.glUniform4f(p.u[0], proj[0], proj[1], proj[2], proj[3]);
                G.glUniform4f(p.u[1], rc.rect.x, rc.rect.y, rc.rect.w, rc.rect.h);
                G.glUniform2f(p.u[2], rc.rect.w, rc.rect.h);
                G.glUniform2f(p.u[3], 0, 0);
                G.glUniform1f(p.u[4], rc.radius);
                G.glUniform1f(p.u[5], rc.border_w);
                G.glUniform4f(p.u[6], rc.fill.r, rc.fill.g, rc.fill.b, rc.fill.a);
                G.glUniform4f(p.u[7], rc.border.r, rc.border.g, rc.border.b, rc.border.a);
                G.glUniform1f(p.u[8], 0);
                G.glUniform4f(p.u[9], 0, 0, 0, 0);
                bindQuad();
                G.glDrawArrays(G.GL_TRIANGLE_STRIP, 0, 4);
                return true;
            },
            .texture => |tc| {
                var name: u32 = 0;
                var external = false;
                var has_alpha = tc.has_alpha;
                switch (tc.src) {
                    .surface => |idx| {
                        const st = self.surfTex(idx) orelse return false;
                        name = st.tex;
                        external = st.external;
                        has_alpha = has_alpha and st.has_alpha;
                    },
                    .gl => |g| {
                        name = g.name;
                        external = g.external;
                    },
                    .wallpaper => name = self.wp_tex,
                    .cursor => name = self.cursor_tex,
                    .cursor_atlas => {
                        self.ensureCursorAtlas();
                        name = self.cursor_atlas_tex;
                    },
                }
                if (name == 0) return false;
                const p = if (external) &self.p_ext else &self.p_tex;
                if (p.id == 0) return false;
                if (!scissor(tc.clip, out)) return false;
                const target: u32 = if (external) G.GL_TEXTURE_EXTERNAL_OES else G.GL_TEXTURE_2D;
                G.glUseProgram(p.id);
                G.glActiveTexture(G.GL_TEXTURE0);
                G.glBindTexture(target, name);
                G.glUniform4f(p.u[0], proj[0], proj[1], proj[2], proj[3]);
                G.glUniform4f(p.u[1], tc.rect.x, tc.rect.y, tc.rect.w, tc.rect.h);
                G.glUniform4f(p.u[2], tc.uv[0], tc.uv[1], tc.uv[2] - tc.uv[0], tc.uv[3] - tc.uv[1]);
                G.glUniform2f(p.u[3], tc.rect.w, tc.rect.h);
                G.glUniform1f(p.u[4], tc.radius);
                G.glUniform1f(p.u[5], 0);
                G.glUniform4f(p.u[6], 0, 0, 0, 0);
                G.glUniform1f(p.u[7], tc.opacity);
                G.glUniform1f(p.u[8], if (has_alpha) 1 else 0);
                G.glUniform1i(p.u[9], 0);
                bindQuad();
                G.glDrawArrays(G.GL_TRIANGLE_STRIP, 0, 4);
                return true;
            },
            .glyph => return false,
            .glass => |gc| return self.drawGlass(gc, proj, out),
        }
    }

    fn makeLinearTex(w: i32, h: i32) u32 {
        const G = GlApi;
        var t: u32 = 0;
        G.glGenTextures(1, &t);
        G.glBindTexture(G.GL_TEXTURE_2D, t);
        G.glTexImage2D(G.GL_TEXTURE_2D, 0, G.GL_RGBA, w, h, 0, G.GL_RGBA, G.GL_UNSIGNED_BYTE, null);
        G.glTexParameteri(G.GL_TEXTURE_2D, G.GL_TEXTURE_MIN_FILTER, G.GL_LINEAR);
        G.glTexParameteri(G.GL_TEXTURE_2D, G.GL_TEXTURE_MAG_FILTER, G.GL_LINEAR);
        G.glTexParameteri(G.GL_TEXTURE_2D, G.GL_TEXTURE_WRAP_S, G.GL_CLAMP_TO_EDGE);
        G.glTexParameteri(G.GL_TEXTURE_2D, G.GL_TEXTURE_WRAP_T, G.GL_CLAMP_TO_EDGE);
        return t;
    }

    fn freePane(pn: *GlassPane) void {
        const G = GlApi;
        if (pn.src != 0) G.glDeleteTextures(1, &pn.src);
        for (&pn.lv) |*l| {
            if (l.fb != 0) G.glDeleteFramebuffers(1, &l.fb);
            if (l.tex != 0) G.glDeleteTextures(1, &l.tex);
        }
        pn.* = .{};
    }

    /// Size pane `pn` for a W x H box: the backdrop copy and three chain levels.
    fn ensurePane(pn: *GlassPane, w: i32, h: i32) bool {
        const G = GlApi;
        if (pn.src != 0 and pn.src_w == w and pn.src_h == h) return true;
        freePane(pn);
        pn.src = makeLinearTex(w, h);
        pn.src_w = w;
        pn.src_h = h;
        for (&pn.lv, 0..) |*l, i| {
            const sz = dl.blurLevelSize(w, h, i);
            l.* = .{ .tex = makeLinearTex(sz[0], sz[1]), .w = sz[0], .h = sz[1] };
            G.glGenFramebuffers(1, &l.fb);
            G.glBindFramebuffer(G.GL_FRAMEBUFFER, l.fb);
            G.glFramebufferTexture2D(G.GL_FRAMEBUFFER, G.GL_COLOR_ATTACHMENT0, G.GL_TEXTURE_2D, l.tex, 0);
            if (G.glCheckFramebufferStatus(G.GL_FRAMEBUFFER) != G.GL_FRAMEBUFFER_COMPLETE) {
                freePane(pn);
                return false;
            }
        }
        return true;
    }

    fn kawasePass(p: *const Prog, fb: u32, w: i32, h: i32, src: u32, hx: f32, hy: f32) void {
        const G = GlApi;
        const fw: f32 = @floatFromInt(w);
        const fh: f32 = @floatFromInt(h);
        G.glBindFramebuffer(G.GL_FRAMEBUFFER, fb);
        G.glViewport(0, 0, w, h);
        G.glUseProgram(p.id);
        G.glBindTexture(G.GL_TEXTURE_2D, src);
        G.glUniform1i(p.u[4], 0);
        G.glUniform2f(p.u[2], hx, hy);
        G.glUniform4f(p.u[3], 1, 1, 0, 0);
        G.glUniform4f(p.u[0], 2.0 / fw, 2.0 / fh, -1, -1);
        G.glUniform4f(p.u[1], 0, 0, fw, fh);
        G.glDrawArrays(G.GL_TRIANGLE_STRIP, 0, 4);
    }

    /// Blur `box` of the bound framebuffer into `pn` (glass.malm's
    /// glass-build-live): copy it, then Kawase down and up `levels` steps.
    fn buildPane(self: *RealGpu, pn: *GlassPane, box: [4]i32, levels: u8, out: dl.Rect) bool {
        const G = GlApi;
        pn.valid = false;
        var target_fbo: i32 = 0;
        G.glGetIntegerv(G.GL_FRAMEBUFFER_BINDING, &target_fbo);
        if (!ensurePane(pn, box[2], box[3])) return false;
        G.glBindFramebuffer(G.GL_FRAMEBUFFER, @intCast(target_fbo));
        G.glActiveTexture(G.GL_TEXTURE0);
        G.glBindTexture(G.GL_TEXTURE_2D, pn.src);
        G.glCopyTexSubImage2D(G.GL_TEXTURE_2D, 0, 0, 0, box[0], box[1], box[2], box[3]);
        self.runChain(pn, levels);
        G.glBindFramebuffer(G.GL_FRAMEBUFFER, @intCast(target_fbo));
        G.glViewport(0, 0, @intFromFloat(out.w), @intFromFloat(out.h));
        pn.box = box;
        pn.valid = true;
        return true;
    }

    /// The Kawase chain over `pn.src`; leaves blending and scissoring on.
    fn runChain(self: *RealGpu, pn: *GlassPane, levels: u8) void {
        const G = GlApi;
        G.glDisable(G.GL_SCISSOR_TEST);
        G.glDisable(G.GL_BLEND);
        bindQuad();
        const n: usize = std.math.clamp(levels, 1, 3);
        for (0..n) |i| {
            const d = pn.lv[i];
            const s = if (i == 0) pn.src else pn.lv[i - 1].tex;
            kawasePass(&self.p_down, d.fb, d.w, d.h, s, 0.5 / @as(f32, @floatFromInt(d.w)), 0.5 / @as(f32, @floatFromInt(d.h)));
        }
        var i = n - 1;
        while (i > 0) : (i -= 1) {
            const d = pn.lv[i - 1];
            const s = pn.lv[i];
            kawasePass(&self.p_up, d.fb, d.w, d.h, s.tex, 0.5 / @as(f32, @floatFromInt(s.w)), 0.5 / @as(f32, @floatFromInt(s.h)));
        }
        G.glEnable(G.GL_BLEND);
        G.glEnable(G.GL_SCISSOR_TEST);
    }

    /// The wallpaper's blur over the whole output (gpu.zig's
    /// prepareBackground): the wallpaper alone over the clear colour, drawn
    /// into the pane's source, then blurred. Kept while the levels, the
    /// output size and the wallpaper hold; a draw without the cache builds
    /// it into a scratch pane instead.
    fn backgroundPane(self: *RealGpu, levels: u8, proj: [4]f32, out: dl.Rect) ?*GlassPane {
        const G = GlApi;
        const w: i32 = @intFromFloat(out.w);
        const h: i32 = @intFromFloat(out.h);
        const pn = if (self.use_cache) &self.bg else &self.bg_scratch;
        const lv = if (self.use_cache) &self.bg_levels else &self.bg_scratch_levels;
        if (pn.valid and lv.* == levels and pn.src_w == w and pn.src_h == h) return pn;
        pn.valid = false;
        var target_fbo: i32 = 0;
        G.glGetIntegerv(G.GL_FRAMEBUFFER_BINDING, &target_fbo);
        defer {
            G.glBindFramebuffer(G.GL_FRAMEBUFFER, @intCast(target_fbo));
            G.glViewport(0, 0, w, h);
        }
        if (!ensurePane(pn, w, h)) return null;
        var fb: u32 = 0;
        G.glGenFramebuffers(1, &fb);
        defer G.glDeleteFramebuffers(1, &fb);
        G.glBindFramebuffer(G.GL_FRAMEBUFFER, fb);
        G.glFramebufferTexture2D(G.GL_FRAMEBUFFER, G.GL_COLOR_ATTACHMENT0, G.GL_TEXTURE_2D, pn.src, 0);
        if (G.glCheckFramebufferStatus(G.GL_FRAMEBUFFER) != G.GL_FRAMEBUFFER_COMPLETE) return null;
        G.glViewport(0, 0, w, h);
        G.glDisable(G.GL_SCISSOR_TEST);
        const cl = self.clear_col;
        G.glClearColor(cl.r * cl.a, cl.g * cl.a, cl.b * cl.a, cl.a);
        G.glClear(G.GL_COLOR_BUFFER_BIT);
        G.glEnable(G.GL_SCISSOR_TEST);
        if (self.wallpaper_cmd) |wp| {
            var c = wp;
            c.clip = out;
            _ = self.drawOne(.{ .texture = c }, proj, out);
        }
        self.runChain(pn, levels);
        pn.box = .{ 0, 0, w, h };
        pn.valid = true;
        lv.* = levels;
        if (self.use_cache) self.bg_built = true;
        return pn;
    }

    /// The kept live blur of `key` over exactly `box` (the adapter's plan).
    pub fn glassCached(self: *const RealGpu, key: u64, box: [4]i32) bool {
        for (&self.live) |*l| {
            if (l.key == key and l.pane.valid) return std.mem.eql(i32, &l.pane.box, &box);
        }
        return false;
    }

    /// Drop every kept blur (the wallpaper changed, or the GPU goes).
    pub fn invalidateGlass(self: *RealGpu) void {
        freePane(&self.bg);
        freePane(&self.bg_scratch);
        for (&self.live) |*l| {
            freePane(&l.pane);
            l.* = .{};
        }
    }

    fn beginGlassFrame(self: *RealGpu) void {
        self.glass_frame += 1;
        for (&self.live) |*l| {
            if (l.pane.src != 0 and self.glass_frame - l.used > live_keep_frames) {
                freePane(&l.pane);
                l.* = .{};
            }
        }
    }

    /// Where `key` keeps its live blur: its own entry, a free one, or the one
    /// unused longest (never one used this frame).
    fn liveFor(self: *RealGpu, key: u64) ?*LivePane {
        var free: ?*LivePane = null;
        var oldest: ?*LivePane = null;
        for (&self.live) |*l| {
            if (l.pane.valid and l.key == key) return l;
            if (!l.pane.valid) {
                if (free == null) free = l;
            } else if (l.used != self.glass_frame and (oldest == null or l.used < oldest.?.used)) oldest = l;
        }
        return free orelse oldest;
    }

    /// render/glass.malm's drawBackdrop / drawRim for one GlassCmd, into the
    /// framebuffer `draw` has bound, building its blur first when the
    /// backdrop asks (or reading the wallpaper's, or the kept one).
    fn drawGlass(self: *RealGpu, gc: dl.GlassCmd, proj: [4]f32, out: dl.Rect) bool {
        const G = GlApi;
        if (self.p_edge.id == 0 or self.p_down.id == 0 or self.p_up.id == 0) return false;
        const si = gc.slot % dl.GLASS_SLOTS;
        if (!gc.rim) {
            self.slot_pane[si] = null;
            if (gc.bg) {
                self.slot_pane[si] = self.backgroundPane(gc.prm.levels, proj, out);
            } else {
                const box = gc.blurBox(@intFromFloat(out.w), @intFromFloat(out.h)) orelse return false;
                const kept = if (self.use_cache and gc.key != 0) self.liveFor(gc.key) else null;
                if (kept) |l| {
                    const reuse = !gc.rebuild and l.pane.valid and l.key == gc.key and std.mem.eql(i32, &l.pane.box, &box);
                    if (!reuse) {
                        l.key = gc.key;
                        if (!self.buildPane(&l.pane, box, gc.prm.levels, out)) return false;
                    }
                    l.used = self.glass_frame;
                    self.slot_pane[si] = &l.pane;
                } else {
                    const pn = &self.panes[si];
                    if (!self.buildPane(pn, box, gc.prm.levels, out)) return false;
                    self.slot_pane[si] = pn;
                }
            }
        }
        const pn = self.slot_pane[si] orelse return false;
        if (!pn.valid) return false;
        if (!scissor(gc.clip, out)) return false;
        const p = &self.p_edge;
        const bx: [4]f32 = .{ @floatFromInt(pn.box[0]), @floatFromInt(pn.box[1]), @floatFromInt(pn.box[2]), @floatFromInt(pn.box[3]) };
        const prm = gc.prm;
        G.glUseProgram(p.id);
        G.glActiveTexture(G.GL_TEXTURE1);
        G.glBindTexture(G.GL_TEXTURE_2D, pn.src);
        G.glActiveTexture(G.GL_TEXTURE0);
        G.glBindTexture(G.GL_TEXTURE_2D, pn.lv[0].tex);
        G.glUniform4f(p.u[0], proj[0], proj[1], proj[2], proj[3]);
        G.glUniform4f(p.u[1], gc.rect.x, gc.rect.y, gc.rect.w, gc.rect.h);
        G.glUniform2f(p.u[2], gc.rect.w, gc.rect.h);
        G.glUniform1f(p.u[3], gc.radius);
        G.glUniform1f(p.u[4], prm.bezel);
        G.glUniform1f(p.u[5], prm.refraction);
        G.glUniform1f(p.u[6], prm.sharp);
        G.glUniform1f(p.u[7], prm.highlight);
        G.glUniform1f(p.u[8], gc.opacity);
        G.glUniform1f(p.u[9], if (gc.rim) 1 else 0);
        G.glUniform4f(p.u[10], bx[0], bx[1], bx[2], bx[3]);
        G.glUniform4f(p.u[11], bx[0], bx[1], bx[2], bx[3]);
        G.glUniform4f(p.u[12], prm.tint[0], prm.tint[1], prm.tint[2], prm.tint[3]);
        G.glUniform2f(p.u[13], prm.light[0], prm.light[1]);
        G.glUniform1i(p.u[14], 0);
        G.glUniform1i(p.u[15], 1);
        if (gc.rim) G.glBlendFunc(G.GL_ONE, G.GL_ONE);
        bindQuad();
        G.glDrawArrays(G.GL_TRIANGLE_STRIP, 0, 4);
        if (gc.rim) G.glBlendFunc(G.GL_ONE, G.GL_ONE_MINUS_SRC_ALPHA);
        return true;
    }

    /// The wallpaper (packed RGB rows) as the `.wallpaper` texture source.
    pub fn setWallpaper(self: *RealGpu, rgb: []const u8, width: u32, height: u32) bool {
        const n = @as(usize, width) * height;
        if (width == 0 or height == 0 or rgb.len < n * 3) return false;
        const rgba = std.heap.page_allocator.alloc(u8, n * 4) catch return false;
        defer std.heap.page_allocator.free(rgba);
        for (0..n) |i| {
            rgba[i * 4] = rgb[i * 3];
            rgba[i * 4 + 1] = rgb[i * 3 + 1];
            rgba[i * 4 + 2] = rgb[i * 3 + 2];
            rgba[i * 4 + 3] = 255;
        }
        if (self.wp_tex != 0) GlApi.glDeleteTextures(1, &self.wp_tex);
        self.wp_tex = uploadRgbaTex(width, height, rgba.ptr);
        self.invalidateGlass();
        return self.wp_tex != 0;
    }

    /// The pointer's image (premultiplied ARGB rows, as an XCursor file
    /// holds them) as the `.cursor` texture source.
    pub fn setCursorImage(self: *RealGpu, argb: []const u32, width: u32, height: u32) bool {
        const n = @as(usize, width) * height;
        if (width == 0 or height == 0 or argb.len < n) return false;
        const rgba = std.heap.page_allocator.alloc(u8, n * 4) catch return false;
        defer std.heap.page_allocator.free(rgba);
        for (argb[0..n], 0..) |p, i| {
            rgba[i * 4] = @truncate(p >> 16);
            rgba[i * 4 + 1] = @truncate(p >> 8);
            rgba[i * 4 + 2] = @truncate(p);
            rgba[i * 4 + 3] = @truncate(p >> 24);
        }
        if (self.cursor_tex != 0) GlApi.glDeleteTextures(1, &self.cursor_tex);
        self.cursor_tex = uploadRgbaTex(width, height, rgba.ptr);
        return self.cursor_tex != 0;
    }

    fn ensureCursorAtlas(self: *RealGpu) void {
        if (self.cursor_atlas_tex != 0) return;
        const px = dl.cursor_atlas.sharedPixels();
        if (px.len == 0) return;
        const rgba = std.heap.page_allocator.alloc(u8, px.len * 4) catch return;
        defer std.heap.page_allocator.free(rgba);
        for (px, 0..) |w, i| {
            rgba[i * 4] = @truncate((w >> 16) & 0xFF);
            rgba[i * 4 + 1] = @truncate((w >> 8) & 0xFF);
            rgba[i * 4 + 2] = @truncate(w & 0xFF);
            rgba[i * 4 + 3] = @truncate((w >> 24) & 0xFF);
        }
        self.cursor_atlas_tex = uploadRgbaTex(dl.cursor_atlas.ATLAS_W, dl.cursor_atlas.ATLAS_H, rgba.ptr);
    }
    fn pushGlyph(self: *RealGpu, i: usize, gc: dl.GlyphCmd) void {
        const x0 = gc.rect.x;
        const y0 = gc.rect.y;
        const x1 = x0 + gc.rect.w;
        const y1 = y0 + gc.rect.h;
        const pts = [6][4]f32{
            .{ x0, y0, gc.uv[0], gc.uv[1] }, .{ x1, y0, gc.uv[2], gc.uv[1] }, .{ x0, y1, gc.uv[0], gc.uv[3] },
            .{ x1, y0, gc.uv[2], gc.uv[1] }, .{ x1, y1, gc.uv[2], gc.uv[3] }, .{ x0, y1, gc.uv[0], gc.uv[3] },
        };
        for (pts, 0..) |pt, k| {
            const v = self.glyph_verts[(i * 6 + k) * 8 ..][0..8];
            v.* = .{ pt[0], pt[1], pt[2], pt[3], gc.color.r, gc.color.g, gc.color.b, gc.color.a };
        }
    }

    fn flushGlyphs(self: *RealGpu, proj: [4]f32, clip: dl.Rect, out: dl.Rect, color: bool, a: *font.FontAtlas, n: usize, stats: *DrawStats) void {
        const G = GlApi;
        if (!scissor(clip, out)) return;
        const p = &self.p_glyph;
        G.glUseProgram(p.id);
        G.glUniform4f(p.u[0], proj[0], proj[1], proj[2], proj[3]);
        G.glUniform4f(p.u[1], clip.x, clip.y, clip.w, clip.h);
        G.glUniform1f(p.u[2], 0);
        G.glUniform1f(p.u[3], if (color) 1 else 0);
        G.glActiveTexture(G.GL_TEXTURE0);
        G.glBindTexture(G.GL_TEXTURE_2D, if (color) a.gl_tex_color else a.gl_tex);
        G.glUniform1i(p.u[4], 0);
        G.glEnableVertexAttribArray(0);
        G.glEnableVertexAttribArray(1);
        G.glEnableVertexAttribArray(2);
        const v: [*]const f32 = &self.glyph_verts;
        G.glVertexAttribPointer(0, 2, G.GL_FLOAT, G.GL_FALSE, 8 * @sizeOf(f32), v);
        G.glVertexAttribPointer(1, 2, G.GL_FLOAT, G.GL_FALSE, 8 * @sizeOf(f32), v + 2);
        G.glVertexAttribPointer(2, 4, G.GL_FLOAT, G.GL_FALSE, 8 * @sizeOf(f32), v + 4);
        G.glDrawArrays(G.GL_TRIANGLES, 0, @intCast(n * 6));
        stats.draw_calls += 1;
    }

    /// Read `target` back as 0xAARRGGBB words, top row first (as SoftRaster writes them).
    pub fn readPixels(_: *RealGpu, target: *const Target, out: []u32) bool {
        const G = GlApi;
        const n = @as(usize, target.width) * target.height;
        if (out.len < n) return false;
        G.glBindFramebuffer(G.GL_FRAMEBUFFER, target.fbo);
        G.glPixelStorei(G.GL_PACK_ALIGNMENT, 4);
        // RGBA bytes land in `out` in place, then become ARGB words.
        G.glReadPixels(0, 0, @intCast(target.width), @intCast(target.height), G.GL_RGBA, G.GL_UNSIGNED_BYTE, out.ptr);
        const bytes = std.mem.sliceAsBytes(out[0..n]);
        for (out[0..n], 0..) |*w, i| {
            const p = bytes[i * 4 ..][0..4];
            w.* = (@as(u32, p[3]) << 24) | (@as(u32, p[0]) << 16) | (@as(u32, p[1]) << 8) | p[2];
        }
        return G.glGetError() == 0;
    }

    /// A sync_file fd that signals when the GPU finishes what was submitted so
    /// far (EGL_ANDROID_native_fence_sync), for the plane's IN_FENCE_FD; -1 when
    /// unsupported, after a glFinish so the buffer is complete anyway.
    pub fn createFenceFd(self: *RealGpu) i32 {
        if (!self.has_fence) {
            GlApi.glFinish();
            return -1;
        }
        const attrs = [_]i32{ EGL_SYNC_NATIVE_FENCE_FD_ANDROID, EGL_NO_NATIVE_FENCE_FD_ANDROID, EGL_NONE };
        const sync = self.procs.createSync.?(self.dpy, EGL_SYNC_NATIVE_FENCE_ANDROID, &attrs) orelse {
            GlApi.glFinish();
            return -1;
        };
        GlApi.glFlush();
        const fd = self.procs.dupNativeFence.?(self.dpy, sync);
        if (self.procs.destroySync) |d| _ = d(self.dpy, sync);
        return fd;
    }

    pub fn finish(_: *RealGpu) void {
        GlApi.glFinish();
    }

    /// sgtg2_pool.TexOps.uploadRgba: an SGTG v2 GPU image as a GL_TEXTURE_2D.
    pub fn uploadRgbaTex(width: u32, height: u32, pixels: [*]const u8) u32 {
        const G = GlApi;
        var tex: u32 = 0;
        G.glGenTextures(1, &tex);
        G.glBindTexture(G.GL_TEXTURE_2D, tex);
        G.glTexParameteri(G.GL_TEXTURE_2D, G.GL_TEXTURE_MIN_FILTER, G.GL_LINEAR);
        G.glTexParameteri(G.GL_TEXTURE_2D, G.GL_TEXTURE_MAG_FILTER, G.GL_LINEAR);
        G.glTexParameteri(G.GL_TEXTURE_2D, G.GL_TEXTURE_WRAP_S, G.GL_CLAMP_TO_EDGE);
        G.glTexParameteri(G.GL_TEXTURE_2D, G.GL_TEXTURE_WRAP_T, G.GL_CLAMP_TO_EDGE);
        G.glPixelStorei(G.GL_UNPACK_ALIGNMENT, 4);
        G.glTexImage2D(G.GL_TEXTURE_2D, 0, G.GL_RGBA, @intCast(width), @intCast(height), 0, G.GL_RGBA, G.GL_UNSIGNED_BYTE, pixels);
        return tex;
    }

    /// sgtg2_pool.TexOps.deleteTex.
    pub fn deleteTex(tex: u32) void {
        if (tex != 0) GlApi.glDeleteTextures(1, &tex);
    }
};
