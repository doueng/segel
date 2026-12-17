//! Direct Linux DRM/KMS Atomic + Apple M1 DCP 2-Plane Backend, EDID 1.4
//! Parser, Hardware Gamma / Night-Shift LUT Builder, and Explicit Syncobj Ioctls.
//!
//! Replaces `libdrm`, `libliftoff`, `libdisplay-info`, and `liblcms2` for
//! Apple M1 DCP's exact 2-plane display pipeline (Primary Plane 0 + Hardware
//! NV12/P010 Overlay Plane 1), wired directly to Z3-verified `render/plane.malm`.
const std = @import("std");
const linux = std.os.linux;
const clip = @import("../render/clip_malm.zig");
const plane = @import("../render/plane.zig");

// Linux DRM ioctl command numbers (aarch64/generic _IO/_IOW/_IOR/_IOWR 'd')
pub const DRM_IOCTL_SET_CLIENT_CAP: u32 = 0x4010_640D;
pub const DRM_IOCTL_MODE_GETRESOURCES: u32 = 0xC040_64A0;
pub const DRM_IOCTL_MODE_GETCRTC: u32 = 0xC068_64A1;
pub const DRM_IOCTL_MODE_GETCONNECTOR: u32 = 0xC050_64A7;
pub const DRM_IOCTL_MODE_GETPLANERESOURCES: u32 = 0xC010_64B5;
pub const DRM_IOCTL_MODE_GETPLANE: u32 = 0xC020_64B6;
pub const DRM_IOCTL_MODE_ATOMIC: u32 = 0xC038_64BC;
pub const DRM_IOCTL_MODE_CREATEPROPBLOB: u32 = 0xC010_64BD;
pub const DRM_IOCTL_MODE_DESTROYPROPBLOB: u32 = 0xC004_64BE;
pub const DRM_IOCTL_SYNCOBJ_TIMELINE_WAIT: u32 = 0xC030_64CA;

pub const DRM_CLIENT_CAP_UNIVERSAL_PLANES: u64 = 2;
pub const DRM_CLIENT_CAP_ATOMIC: u64 = 3;

pub const DRM_MODE_ATOMIC_TEST_ONLY: u32 = 0x0100;
pub const DRM_MODE_ATOMIC_NONBLOCK: u32 = 0x0200;
pub const DRM_MODE_ATOMIC_ALLOW_MODESET: u32 = 0x0400;
pub const DRM_MODE_PAGE_FLIP_EVENT: u32 = 0x01;

pub const DrmSetClientCap = extern struct {
    capability: u64,
    value: u64,
};

pub const DrmModeAtomic = extern struct {
    flags: u32,
    count_objs: u32,
    objs_ptr: u64,
    count_props_ptr: u64,
    props_ptr: u64,
    prop_values_ptr: u64,
    reserved: u64 = 0,
    user_data: u64 = 0,
};

pub const DrmColorLut = extern struct {
    red: u16,
    green: u16,
    blue: u16,
    reserved: u16 = 0,
};

pub const DrmCreateBlob = extern struct {
    data: u64,
    length: u32,
    blob_id: u32 = 0,
};

/// Parsed EDID 1.4 summary (replaces `libdisplay-info` for Apple Retina + DP/HDMI).
pub const EdidInfo = struct {
    valid: bool = false,
    manufacturer: [3]u8 = .{ 'A', 'P', 'P' },
    width_mm: u32 = 0,
    height_mm: u32 = 0,
    pref_w: u32 = 0,
    pref_h: u32 = 0,
    pref_refresh_mhz: u32 = 60000,
    name_buf: [13]u8 = @splat(0),
    name_len: usize = 0,

    pub fn name(self: *const EdidInfo) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

/// Parse a 128-byte EDID 1.4 base block with checksum verification.
pub fn parseEdid(edid: []const u8) EdidInfo {
    if (edid.len < 128) return .{};
    const magic = [_]u8{ 0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00 };
    if (!std.mem.eql(u8, edid[0..8], &magic)) return .{};
    var sum: u8 = 0;
    for (edid[0..128]) |b| sum +%= b;
    if (sum != 0) return .{};

    var info: EdidInfo = .{ .valid = true };
    const mfg = std.mem.readInt(u16, edid[8..10], .big);
    info.manufacturer[0] = @intCast(((mfg >> 10) & 0x1F) + 'A' - 1);
    info.manufacturer[1] = @intCast(((mfg >> 5) & 0x1F) + 'A' - 1);
    info.manufacturer[2] = @intCast((mfg & 0x1F) + 'A' - 1);
    info.width_mm = @as(u32, edid[21]) * 10;
    info.height_mm = @as(u32, edid[22]) * 10;

    // First Detailed Timing Descriptor at offset 54 -> preferred mode
    const pclk_10khz = std.mem.readInt(u16, edid[54..56], .little);
    if (pclk_10khz > 0) {
        const h_active = @as(u32, edid[56]) | (@as(u32, edid[58] >> 4) << 8);
        const h_blank = @as(u32, edid[57]) | (@as(u32, edid[58] & 0x0F) << 8);
        const v_active = @as(u32, edid[59]) | (@as(u32, edid[61] >> 4) << 8);
        const v_blank = @as(u32, edid[60]) | (@as(u32, edid[61] & 0x0F) << 8);
        info.pref_w = h_active;
        info.pref_h = v_active;
        const total_px: u64 = @as(u64, h_active + h_blank) * @as(u64, v_active + v_blank);
        if (total_px > 0) {
            info.pref_refresh_mhz = @intCast((@as(u64, pclk_10khz) * 10_000 * 1000) / total_px);
        }
        const mm_w = @as(u32, edid[66]) | (@as(u32, edid[68] >> 4) << 8);
        const mm_h = @as(u32, edid[67]) | (@as(u32, edid[68] & 0x0F) << 8);
        if (mm_w > 0 and mm_h > 0) {
            info.width_mm = mm_w;
            info.height_mm = mm_h;
        }
    }

    // Monitor name descriptor (tag 0xFC) in descriptors 1..3
    for ([_]usize{ 72, 90, 108 }) |off| {
        if (edid[off] == 0 and edid[off + 1] == 0 and edid[off + 3] == 0xFC) {
            const raw = edid[off + 5 .. off + 18];
            const nl = std.mem.indexOfScalar(u8, raw, '\n') orelse raw.len;
            const trimmed = std.mem.trimEnd(u8, raw[0..nl], " ");
            @memcpy(info.name_buf[0..trimmed.len], trimmed);
            info.name_len = trimmed.len;
            break;
        }
    }
    return info;
}

/// Build an Apple DCP hardware gamma + Night Shift temperature LUT (zero shader cost!).
/// `kelvin_warmth` in [0.0 = 6500K neutral .. 1.0 = warm 3400K Night Shift].
pub fn buildHardwareGammaLut(out: []DrmColorLut, kelvin_warmth: f32, gamma: f32) void {
    const w = std.math.clamp(kelvin_warmth, 0.0, 1.0);
    const g_scale: f32 = 1.0 - 0.16 * w;
    const b_scale: f32 = 1.0 - 0.44 * w;
    const inv_n: f32 = if (out.len > 1) 1.0 / @as(f32, @floatFromInt(out.len - 1)) else 1.0;
    const inv_gamma: f32 = if (gamma > 0.1) 1.0 / gamma else 1.0;
    for (out, 0..) |*entry, i| {
        const t = std.math.pow(f32, @as(f32, @floatFromInt(i)) * inv_n, inv_gamma);
        entry.* = .{
            .red = @intFromFloat(std.math.clamp(@round(t * 65535.0), 0.0, 65535.0)),
            .green = @intFromFloat(std.math.clamp(@round(t * g_scale * 65535.0), 0.0, 65535.0)),
            .blue = @intFromFloat(std.math.clamp(@round(t * b_scale * 65535.0), 0.0, 65535.0)),
        };
    }
}

/// Direct Apple M1 DCP 2-plane atomic assignment (Primary Plane 0 + Overlay Plane 1).
/// Replaces libliftoff's generic N-plane solver using Z3-verified `render/plane.malm`.
pub const DcpPlanePlan = struct {
    primary_fb_id: u32 = 0,
    overlay_active: bool = false,
    overlay_fb_id: u32 = 0,
    overlay_dst: clip.Box = .{},
    overlay_src: plane.FBox = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
};

pub fn planAppleDcpPlanes(
    primary_fb_id: u32,
    output_box: clip.Box,
    video_fb_id: u32,
    video_fourcc: u32,
    color_coeffs: u32,
    color_range: u32,
    video_dst: clip.Box,
    video_src: plane.FBox,
    above: *const plane.Above,
) DcpPlanePlan {
    var plan: DcpPlanePlan = .{ .primary_fb_id = primary_fb_id };
    if (video_fb_id == 0) return plan;
    if (!plane.isVideoFormat(video_fourcc)) return plan;
    if (!plane.planeColourMatches(color_coeffs, color_range)) return plan;
    const cropped = plane.cropToOutput(video_dst, video_src, output_box) orelse return plan;
    if (above.meets(cropped.dst)) return plan;
    plan.overlay_active = true;
    plan.overlay_fb_id = video_fb_id;
    plan.overlay_dst = cropped.dst;
    plan.overlay_src = cropped.src;
    return plan;
}

pub const DrmDevice = struct {
    fd: i32 = -1,
    atomic_enabled: bool = false,

    pub fn init(fd: i32) DrmDevice {
        var dev: DrmDevice = .{ .fd = fd };
        var cap_u: DrmSetClientCap = .{ .capability = DRM_CLIENT_CAP_UNIVERSAL_PLANES, .value = 1 };
        _ = linux.ioctl(fd, DRM_IOCTL_SET_CLIENT_CAP, @intFromPtr(&cap_u));
        var cap_a: DrmSetClientCap = .{ .capability = DRM_CLIENT_CAP_ATOMIC, .value = 1 };
        const rc = linux.ioctl(fd, DRM_IOCTL_SET_CLIENT_CAP, @intFromPtr(&cap_a));
        dev.atomic_enabled = (@as(isize, @bitCast(rc)) >= 0);
        return dev;
    }

    pub fn createGammaBlob(self: *const DrmDevice, lut: []const DrmColorLut) ?u32 {
        if (self.fd < 0 or lut.len == 0) return null;
        var req: DrmCreateBlob = .{
            .data = @intFromPtr(lut.ptr),
            .length = @intCast(lut.len * @sizeOf(DrmColorLut)),
        };
        const rc = linux.ioctl(self.fd, DRM_IOCTL_MODE_CREATEPROPBLOB, @intFromPtr(&req));
        if (@as(isize, @bitCast(rc)) < 0) return null;
        return req.blob_id;
    }

    pub fn atomicCommit(
        self: *const DrmDevice,
        objs: []const u32,
        prop_counts: []const u32,
        props: []const u32,
        values: []const u64,
        flags: u32,
    ) bool {
        if (self.fd < 0 or !self.atomic_enabled or objs.len != prop_counts.len) return false;
        var req: DrmModeAtomic = .{
            .flags = flags,
            .count_objs = @intCast(objs.len),
            .objs_ptr = @intFromPtr(objs.ptr),
            .count_props_ptr = @intFromPtr(prop_counts.ptr),
            .props_ptr = @intFromPtr(props.ptr),
            .prop_values_ptr = @intFromPtr(values.ptr),
        };
        const rc = linux.ioctl(self.fd, DRM_IOCTL_MODE_ATOMIC, @intFromPtr(&req));
        return @as(isize, @bitCast(rc)) >= 0;
    }
};
