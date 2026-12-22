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
pub const DRM_IOCTL_PRIME_HANDLE_TO_FD: u32 = 0xC00C_642D;
pub const DRM_IOCTL_PRIME_FD_TO_HANDLE: u32 = 0xC00C_642E;
pub const DRM_IOCTL_MODE_GETRESOURCES: u32 = 0xC040_64A0;
pub const DRM_IOCTL_MODE_GETCRTC: u32 = 0xC068_64A1;
pub const DRM_IOCTL_MODE_GETCONNECTOR: u32 = 0xC050_64A7;
pub const DRM_IOCTL_MODE_GETPROPERTY: u32 = 0xC040_64AA;
pub const DRM_IOCTL_MODE_RMFB: u32 = 0xC004_64AF;
pub const DRM_IOCTL_MODE_GETPLANERESOURCES: u32 = 0xC010_64B5;
pub const DRM_IOCTL_MODE_GETPLANE: u32 = 0xC020_64B6;
pub const DRM_IOCTL_MODE_ADDFB2: u32 = 0xC068_64B8;
pub const DRM_IOCTL_MODE_OBJ_GETPROPERTIES: u32 = 0xC020_64B9;
pub const DRM_IOCTL_MODE_ATOMIC: u32 = 0xC038_64BC;
pub const DRM_IOCTL_MODE_CREATEPROPBLOB: u32 = 0xC010_64BD;
pub const DRM_IOCTL_MODE_DESTROYPROPBLOB: u32 = 0xC004_64BE;
pub const DRM_IOCTL_SYNCOBJ_CREATE: u32 = 0xC008_64BF;
pub const DRM_IOCTL_SYNCOBJ_DESTROY: u32 = 0xC008_64C0;
pub const DRM_IOCTL_SYNCOBJ_HANDLE_TO_FD: u32 = 0xC010_64C1;
pub const DRM_IOCTL_SYNCOBJ_FD_TO_HANDLE: u32 = 0xC010_64C2;
pub const DRM_IOCTL_SYNCOBJ_TIMELINE_WAIT: u32 = 0xC030_64CA;
pub const DRM_IOCTL_SYNCOBJ_QUERY: u32 = 0xC018_64CB;
pub const DRM_IOCTL_SYNCOBJ_TRANSFER: u32 = 0xC020_64CC;
pub const DRM_IOCTL_SYNCOBJ_TIMELINE_SIGNAL: u32 = 0xC018_64CD;
pub const DRM_IOCTL_SYNCOBJ_EVENTFD: u32 = 0xC018_64CF;
pub const DRM_IOCTL_GET_CAP: u32 = 0xC010_640C;

pub const DRM_CAP_SYNCOBJ: u64 = 0x13;
pub const DRM_CAP_SYNCOBJ_TIMELINE: u64 = 0x14;

pub const DRM_CLIENT_CAP_UNIVERSAL_PLANES: u64 = 2;
pub const DRM_CLIENT_CAP_ATOMIC: u64 = 3;

pub const DRM_MODE_ATOMIC_TEST_ONLY: u32 = 0x0100;
pub const DRM_MODE_ATOMIC_NONBLOCK: u32 = 0x0200;
pub const DRM_MODE_ATOMIC_ALLOW_MODESET: u32 = 0x0400;
pub const DRM_MODE_PAGE_FLIP_EVENT: u32 = 0x01;
pub const DRM_MODE_FB_MODIFIERS: u32 = 1 << 1;

pub const DRM_MODE_OBJECT_CRTC: u32 = 0xCCCC_CCCC;
pub const DRM_MODE_OBJECT_CONNECTOR: u32 = 0xC0C0_C0C0;
pub const DRM_MODE_OBJECT_PLANE: u32 = 0xEEEE_EEEE;

pub const DRM_PLANE_TYPE_OVERLAY: u64 = 0;
pub const DRM_PLANE_TYPE_PRIMARY: u64 = 1;
pub const DRM_PLANE_TYPE_CURSOR: u64 = 2;

pub const DRM_EVENT_VBLANK: u32 = 0x01;
pub const DRM_EVENT_FLIP_COMPLETE: u32 = 0x02;
pub const DRM_EVENT_CRTC_SEQUENCE: u32 = 0x03;

pub const DRM_SYNCOBJ_CREATE_SIGNALED: u32 = 1 << 0;
pub const DRM_SYNCOBJ_HANDLE_TO_FD_FLAGS_EXPORT_SYNC_FILE: u32 = 1 << 0;
pub const DRM_SYNCOBJ_FD_TO_HANDLE_FLAGS_IMPORT_SYNC_FILE: u32 = 1 << 0;
pub const DRM_SYNCOBJ_WAIT_FLAGS_WAIT_ALL: u32 = 1 << 0;
pub const DRM_SYNCOBJ_WAIT_FLAGS_WAIT_FOR_SUBMIT: u32 = 1 << 1;
pub const DRM_SYNCOBJ_WAIT_FLAGS_WAIT_AVAILABLE: u32 = 1 << 2;

pub const DrmSetClientCap = extern struct {
    capability: u64,
    value: u64,
};

pub const DrmModeModeInfo = extern struct {
    clock: u32 = 0,
    hdisplay: u16 = 0,
    hsync_start: u16 = 0,
    hsync_end: u16 = 0,
    htotal: u16 = 0,
    hskew: u16 = 0,
    vdisplay: u16 = 0,
    vsync_start: u16 = 0,
    vsync_end: u16 = 0,
    vtotal: u16 = 0,
    vscan: u16 = 0,
    vrefresh: u32 = 0,
    flags: u32 = 0,
    type: u32 = 0,
    name: [32]u8 = @splat(0),
};

pub const DrmModeCardRes = extern struct {
    fb_id_ptr: u64 = 0,
    crtc_id_ptr: u64 = 0,
    connector_id_ptr: u64 = 0,
    encoder_id_ptr: u64 = 0,
    count_fbs: u32 = 0,
    count_crtcs: u32 = 0,
    count_connectors: u32 = 0,
    count_encoders: u32 = 0,
    min_width: u32 = 0,
    max_width: u32 = 0,
    min_height: u32 = 0,
    max_height: u32 = 0,
};

pub const DrmModeCrtc = extern struct {
    set_connectors_ptr: u64 = 0,
    count_connectors: u32 = 0,
    crtc_id: u32 = 0,
    fb_id: u32 = 0,
    x: u32 = 0,
    y: u32 = 0,
    gamma_size: u32 = 0,
    mode_valid: u32 = 0,
    mode: DrmModeModeInfo = .{},
};

pub const DrmModeGetConnector = extern struct {
    encoders_ptr: u64 = 0,
    modes_ptr: u64 = 0,
    props_ptr: u64 = 0,
    prop_values_ptr: u64 = 0,
    count_modes: u32 = 0,
    count_props: u32 = 0,
    count_encoders: u32 = 0,
    encoder_id: u32 = 0,
    connector_id: u32 = 0,
    connector_type: u32 = 0,
    connector_type_id: u32 = 0,
    connection: u32 = 0,
    mm_width: u32 = 0,
    mm_height: u32 = 0,
    subpixel: u32 = 0,
    pad: u32 = 0,
};

pub const DrmModeGetPlaneRes = extern struct {
    plane_id_ptr: u64 = 0,
    count_planes: u32 = 0,
    pad: u32 = 0,
};

pub const DrmModeGetPlane = extern struct {
    plane_id: u32 = 0,
    crtc_id: u32 = 0,
    fb_id: u32 = 0,
    possible_crtcs: u32 = 0,
    gamma_size: u32 = 0,
    count_format_types: u32 = 0,
    format_type_ptr: u64 = 0,
};

pub const DrmModeObjGetProperties = extern struct {
    props_ptr: u64 = 0,
    prop_values_ptr: u64 = 0,
    count_props: u32 = 0,
    obj_id: u32 = 0,
    obj_type: u32 = 0,
    pad: u32 = 0,
};

pub const DrmModeGetProperty = extern struct {
    values_ptr: u64 = 0,
    enum_blob_ptr: u64 = 0,
    prop_id: u32 = 0,
    flags: u32 = 0,
    name: [32]u8 = @splat(0),
    count_values: u32 = 0,
    count_enum_blobs: u32 = 0,
};

pub const DrmModeFbCmd2 = extern struct {
    fb_id: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    pixel_format: u32 = 0,
    flags: u32 = 0,
    handles: [4]u32 = @splat(0),
    pitches: [4]u32 = @splat(0),
    offsets: [4]u32 = @splat(0),
    pad: u32 = 0,
    modifier: [4]u64 = @splat(0),
};

pub const DrmPrimeHandle = extern struct {
    handle: u32 = 0,
    flags: u32 = 0,
    fd: i32 = -1,
};

pub const DrmSyncobjCreate = extern struct {
    handle: u32 = 0,
    flags: u32 = 0,
};

pub const DrmSyncobjDestroy = extern struct {
    handle: u32 = 0,
    pad: u32 = 0,
};

pub const DrmSyncobjHandle = extern struct {
    handle: u32 = 0,
    flags: u32 = 0,
    fd: i32 = -1,
    pad: u32 = 0,
};

/// `struct drm_get_cap` (DRM_IOCTL_GET_CAP).
pub const DrmGetCap = extern struct {
    capability: u64 = 0,
    value: u64 = 0,
};

/// `struct drm_syncobj_timeline_wait`: wait until every (handle, point) has
/// signalled, or until the absolute CLOCK_MONOTONIC `timeout_nsec`.
pub const DrmSyncobjTimelineWait = extern struct {
    handles: u64 = 0,
    points: u64 = 0,
    timeout_nsec: i64 = 0,
    count_handles: u32 = 0,
    flags: u32 = 0,
    first_signaled: u32 = 0,
    pad: u32 = 0,
    deadline_nsec: u64 = 0,
};

/// `struct drm_syncobj_timeline_array` (TIMELINE_SIGNAL and QUERY).
pub const DrmSyncobjTimelineArray = extern struct {
    handles: u64 = 0,
    points: u64 = 0,
    count_handles: u32 = 0,
    flags: u32 = 0,
};

/// `struct drm_syncobj_transfer`: copy the fence at (src, src_point) to (dst, dst_point).
pub const DrmSyncobjTransfer = extern struct {
    src_handle: u32 = 0,
    dst_handle: u32 = 0,
    src_point: u64 = 0,
    dst_point: u64 = 0,
    flags: u32 = 0,
    pad: u32 = 0,
};

/// `struct drm_syncobj_eventfd`: bump eventfd `fd` once `point` on `handle` signals.
pub const DrmSyncobjEventfd = extern struct {
    handle: u32 = 0,
    flags: u32 = 0,
    point: u64 = 0,
    fd: i32 = -1,
    pad: u32 = 0,
};

comptime {
    std.debug.assert(@sizeOf(DrmSyncobjEventfd) == (DRM_IOCTL_SYNCOBJ_EVENTFD >> 16) & 0x3FFF);
    // The ioctl numbers encode these sizes (_IOC_SIZE, bits 16..29).
    std.debug.assert(@sizeOf(DrmGetCap) == (DRM_IOCTL_GET_CAP >> 16) & 0x3FFF);
    std.debug.assert(@sizeOf(DrmSyncobjTimelineWait) == (DRM_IOCTL_SYNCOBJ_TIMELINE_WAIT >> 16) & 0x3FFF);
    std.debug.assert(@sizeOf(DrmSyncobjTimelineArray) == (DRM_IOCTL_SYNCOBJ_TIMELINE_SIGNAL >> 16) & 0x3FFF);
    std.debug.assert(@sizeOf(DrmSyncobjTimelineArray) == (DRM_IOCTL_SYNCOBJ_QUERY >> 16) & 0x3FFF);
    std.debug.assert(@sizeOf(DrmSyncobjTransfer) == (DRM_IOCTL_SYNCOBJ_TRANSFER >> 16) & 0x3FFF);
    std.debug.assert(@sizeOf(DrmSyncobjHandle) == (DRM_IOCTL_SYNCOBJ_FD_TO_HANDLE >> 16) & 0x3FFF);
    std.debug.assert(@sizeOf(DrmSyncobjDestroy) == (DRM_IOCTL_SYNCOBJ_DESTROY >> 16) & 0x3FFF);
}

pub const DrmEventHdr = extern struct {
    type: u32,
    length: u32,
};

pub const DrmEventVblank = extern struct {
    base: DrmEventHdr,
    user_data: u64,
    tv_sec: u32,
    tv_usec: u32,
    sequence: u32,
    crtc_id: u32,
};

comptime {
    std.debug.assert(@sizeOf(DrmModeCardRes) == 64);
    std.debug.assert(@sizeOf(DrmModeCrtc) == 104);
    std.debug.assert(@sizeOf(DrmModeGetConnector) == 80);
    std.debug.assert(@sizeOf(DrmModeGetPlaneRes) == 16);
    std.debug.assert(@sizeOf(DrmModeGetPlane) == 32);
    std.debug.assert(@sizeOf(DrmModeObjGetProperties) == 32);
    std.debug.assert(@sizeOf(DrmModeGetProperty) == 64);
    std.debug.assert(@sizeOf(DrmModeFbCmd2) == 104);
    std.debug.assert(@sizeOf(DrmPrimeHandle) == 12);
    std.debug.assert(@sizeOf(DrmSyncobjCreate) == 8);
    std.debug.assert(@sizeOf(DrmSyncobjDestroy) == 8);
    std.debug.assert(@sizeOf(DrmSyncobjHandle) == 16);
    std.debug.assert(@sizeOf(DrmEventVblank) == 32);
}

pub const DrmEvent = union(enum) {
    vblank: struct { user_data: u64, tv_sec: u32, tv_usec: u32, sequence: u32, crtc_id: u32 },
    flip_complete: struct { user_data: u64, tv_sec: u32, tv_usec: u32, sequence: u32, crtc_id: u32 },
    unknown: struct { event_type: u32, length: u32 },
};

/// Parse one or more Linux kernel `drm_event` records from raw read bytes.
pub fn parseDrmEvents(raw: []const u8, out: []DrmEvent) usize {
    var pos: usize = 0;
    var n: usize = 0;
    while (pos + @sizeOf(DrmEventHdr) <= raw.len and n < out.len) {
        var hdr: DrmEventHdr = undefined;
        @memcpy(std.mem.asBytes(&hdr), raw[pos .. pos + @sizeOf(DrmEventHdr)]);
        if (hdr.length < @sizeOf(DrmEventHdr) or pos + hdr.length > raw.len) break;
        if ((hdr.type == DRM_EVENT_VBLANK or hdr.type == DRM_EVENT_FLIP_COMPLETE) and hdr.length >= @sizeOf(DrmEventVblank)) {
            var vb: DrmEventVblank = undefined;
            @memcpy(std.mem.asBytes(&vb), raw[pos .. pos + @sizeOf(DrmEventVblank)]);
            if (hdr.type == DRM_EVENT_FLIP_COMPLETE) {
                out[n] = .{ .flip_complete = .{
                    .user_data = vb.user_data,
                    .tv_sec = vb.tv_sec,
                    .tv_usec = vb.tv_usec,
                    .sequence = vb.sequence,
                    .crtc_id = vb.crtc_id,
                } };
            } else {
                out[n] = .{ .vblank = .{
                    .user_data = vb.user_data,
                    .tv_sec = vb.tv_sec,
                    .tv_usec = vb.tv_usec,
                    .sequence = vb.sequence,
                    .crtc_id = vb.crtc_id,
                } };
            }
        } else {
            out[n] = .{ .unknown = .{ .event_type = hdr.type, .length = hdr.length } };
        }
        n += 1;
        pos += hdr.length;
    }
    return n;
}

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

pub const DrmPlaneInfo = struct {
    plane_id: u32 = 0,
    crtc_id: u32 = 0,
    possible_crtcs: u32 = 0,
    plane_type: u64 = DRM_PLANE_TYPE_OVERLAY,
    prop_fb_id: u32 = 0,
    prop_crtc_id: u32 = 0,
    prop_src_x: u32 = 0,
    prop_src_y: u32 = 0,
    prop_src_w: u32 = 0,
    prop_src_h: u32 = 0,
    prop_crtc_x: u32 = 0,
    prop_crtc_y: u32 = 0,
    prop_crtc_w: u32 = 0,
    prop_crtc_h: u32 = 0,
    prop_in_fence_fd: u32 = 0,
};

pub const DrmCrtcInfo = struct {
    crtc_id: u32 = 0,
    gamma_size: u32 = 0,
    mode_valid: bool = false,
    width: u32 = 0,
    height: u32 = 0,
    vrefresh: u32 = 60,
    prop_active: u32 = 0,
    prop_mode_id: u32 = 0,
    prop_gamma_lut: u32 = 0,
    prop_out_fence_ptr: u32 = 0,
};

pub const DrmConnectorInfo = struct {
    connector_id: u32 = 0,
    connector_type: u32 = 0,
    connected: bool = false,
    mm_width: u32 = 0,
    mm_height: u32 = 0,
    pref_w: u32 = 0,
    pref_h: u32 = 0,
    pref_vrefresh: u32 = 60,
    /// The connector's first (preferred) mode, for the MODE_ID blob.
    pref_mode: DrmModeModeInfo = .{},
    prop_crtc_id: u32 = 0,
};

pub const DrmTopology = struct {
    connectors: [8]DrmConnectorInfo = @splat(.{}),
    connector_count: usize = 0,
    crtcs: [4]DrmCrtcInfo = @splat(.{}),
    crtc_count: usize = 0,
    planes: [16]DrmPlaneInfo = @splat(.{}),
    plane_count: usize = 0,
    primary_plane_idx: ?usize = null,
    overlay_plane_idx: ?usize = null,
};

/// Fixed-capacity atomic property commit builder (zero heap allocations).
pub const AtomicBatch = struct {
    objs: [8]u32 = @splat(0),
    prop_counts: [8]u32 = @splat(0),
    props: [64]u32 = @splat(0),
    values: [64]u64 = @splat(0),
    obj_len: usize = 0,
    prop_len: usize = 0,

    pub fn beginObj(self: *AtomicBatch, obj_id: u32) bool {
        if (obj_id == 0 or self.obj_len >= self.objs.len) return false;
        self.objs[self.obj_len] = obj_id;
        self.prop_counts[self.obj_len] = 0;
        self.obj_len += 1;
        return true;
    }

    pub fn addProp(self: *AtomicBatch, prop_id: u32, value: u64) bool {
        if (self.obj_len == 0 or prop_id == 0 or self.prop_len >= self.props.len) return false;
        self.props[self.prop_len] = prop_id;
        self.values[self.prop_len] = value;
        self.prop_len += 1;
        self.prop_counts[self.obj_len - 1] += 1;
        return true;
    }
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

// ---------------------------------------------------------------------------
// One output's atomic pipeline: modeset, 2-plane page flip, fences
// ---------------------------------------------------------------------------

/// The connector, CRTC and planes one output's commits address, with the
/// property ids each commit sets. Chosen from a DrmTopology by selectOutputPipe.
pub const OutputPipe = struct {
    connector_id: u32 = 0,
    conn_prop_crtc_id: u32 = 0,
    crtc: DrmCrtcInfo = .{},
    primary: DrmPlaneInfo = .{},
    overlay: ?DrmPlaneInfo = null,
    mode: DrmModeModeInfo = .{},

    pub fn width(self: *const OutputPipe) u32 {
        return self.mode.hdisplay;
    }
    pub fn height(self: *const OutputPipe) u32 {
        return self.mode.vdisplay;
    }
};

/// The first connected connector with a mode, the first CRTC its primary
/// plane can drive, and an overlay plane on that CRTC when there is one
/// (the M1 DCP has exactly one). Null when a required property id is missing.
pub fn selectOutputPipe(topo: *const DrmTopology) ?OutputPipe {
    const conn = for (topo.connectors[0..topo.connector_count]) |c| {
        if (c.connected and c.pref_mode.hdisplay > 0 and c.pref_mode.vdisplay > 0 and c.prop_crtc_id != 0) break c;
    } else return null;
    for (topo.crtcs[0..topo.crtc_count], 0..) |crtc, ci| {
        if (crtc.prop_active == 0 or crtc.prop_mode_id == 0) continue;
        const bit = @as(u32, 1) << @intCast(ci);
        const primary = for (topo.planes[0..topo.plane_count]) |p| {
            if (p.plane_type == DRM_PLANE_TYPE_PRIMARY and (p.possible_crtcs & bit) != 0) break p;
        } else continue;
        if (primary.prop_fb_id == 0 or primary.prop_crtc_id == 0) continue;
        const overlay: ?DrmPlaneInfo = for (topo.planes[0..topo.plane_count]) |p| {
            if (p.plane_type == DRM_PLANE_TYPE_OVERLAY and (p.possible_crtcs & bit) != 0 and p.prop_fb_id != 0) break p;
        } else null;
        return .{
            .connector_id = conn.connector_id,
            .conn_prop_crtc_id = conn.prop_crtc_id,
            .crtc = crtc,
            .primary = primary,
            .overlay = overlay,
            .mode = conn.pref_mode,
        };
    }
    return null;
}

/// What one frame puts on screen: the composed primary buffer, optionally a
/// video buffer on the overlay plane (planAppleDcpPlanes), and its fences.
pub const FrameCommit = struct {
    primary_fb_id: u32,
    plan: DcpPlanePlan = .{},
    /// A sync_file that signals when the GPU finished drawing the primary
    /// buffer (egl_gles.Gpu.createFenceFd), or -1 to scan out without waiting.
    in_fence_fd: i32 = -1,
    /// Where the kernel writes a sync_file that signals when this frame
    /// leaves the screen (the previous buffer may be reused), or null.
    out_fence: ?*i32 = null,
};

fn fixed16(v: anytype) u64 {
    return switch (@typeInfo(@TypeOf(v))) {
        .float => @intFromFloat(@max(v, 0) * 65536.0),
        else => @as(u64, @intCast(v)) << 16,
    };
}

/// Put `fb_id` on plane `pl` at CRTC rect (x, y, w, h) from source rect `src` (pixels).
fn addPlaneState(batch: *AtomicBatch, pl: DrmPlaneInfo, crtc_id: u32, fb_id: u32, src: plane.FBox, dst: clip.Box, in_fence_fd: i32) bool {
    if (!batch.beginObj(pl.plane_id)) return false;
    var ok = batch.addProp(pl.prop_fb_id, fb_id) and batch.addProp(pl.prop_crtc_id, crtc_id);
    ok = ok and batch.addProp(pl.prop_src_x, fixed16(src.x)) and batch.addProp(pl.prop_src_y, fixed16(src.y));
    ok = ok and batch.addProp(pl.prop_src_w, fixed16(src.w)) and batch.addProp(pl.prop_src_h, fixed16(src.h));
    ok = ok and batch.addProp(pl.prop_crtc_x, @as(u64, @bitCast(@as(i64, dst.x)))) and batch.addProp(pl.prop_crtc_y, @as(u64, @bitCast(@as(i64, dst.y))));
    ok = ok and batch.addProp(pl.prop_crtc_w, @intCast(@max(dst.w, 0))) and batch.addProp(pl.prop_crtc_h, @intCast(@max(dst.h, 0)));
    if (ok and in_fence_fd >= 0 and pl.prop_in_fence_fd != 0) ok = batch.addProp(pl.prop_in_fence_fd, @as(u64, @bitCast(@as(i64, in_fence_fd))));
    return ok;
}

/// True when sync_file `fd` has signalled (or is -1): a non-blocking poll.
pub fn fenceSignaled(fd: i32) bool {
    if (fd < 0) return true;
    var pfd = [1]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    const rc = linux.poll(&pfd, 1, 0);
    return linux.errno(rc) == .SUCCESS and rc > 0 and (pfd[0].revents & linux.POLL.IN) != 0;
}

fn addPlaneOff(batch: *AtomicBatch, pl: DrmPlaneInfo) bool {
    return batch.beginObj(pl.plane_id) and batch.addProp(pl.prop_fb_id, 0) and batch.addProp(pl.prop_crtc_id, 0);
}

fn addFramePlanes(batch: *AtomicBatch, pipe: *const OutputPipe, frame: FrameCommit) bool {
    const w = pipe.width();
    const h = pipe.height();
    if (pipe.crtc.prop_out_fence_ptr != 0) {
        if (frame.out_fence) |p| {
            p.* = -1;
            if (!(batch.beginObj(pipe.crtc.crtc_id) and batch.addProp(pipe.crtc.prop_out_fence_ptr, @intFromPtr(p)))) return false;
        }
    }
    const full_src: plane.FBox = .{ .x = 0, .y = 0, .w = @floatFromInt(w), .h = @floatFromInt(h) };
    const full_dst: clip.Box = .{ .w = @intCast(w), .h = @intCast(h) };
    if (!addPlaneState(batch, pipe.primary, pipe.crtc.crtc_id, frame.primary_fb_id, full_src, full_dst, frame.in_fence_fd)) return false;
    if (pipe.overlay) |ov| {
        if (frame.plan.overlay_active) {
            return addPlaneState(batch, ov, pipe.crtc.crtc_id, frame.plan.overlay_fb_id, frame.plan.overlay_src, frame.plan.overlay_dst, -1);
        }
        return addPlaneOff(batch, ov);
    }
    return !frame.plan.overlay_active;
}

/// The first commit on an output: route the connector to the CRTC, set its
/// mode (`mode_blob_id` from DrmDevice.createModeBlob) and activate it, with
/// the frame's planes. Commit with DRM_MODE_ATOMIC_ALLOW_MODESET.
pub fn buildModeset(batch: *AtomicBatch, pipe: *const OutputPipe, mode_blob_id: u32, frame: FrameCommit) bool {
    batch.* = .{};
    if (mode_blob_id == 0) return false;
    if (!(batch.beginObj(pipe.connector_id) and batch.addProp(pipe.conn_prop_crtc_id, pipe.crtc.crtc_id))) return false;
    if (!(batch.beginObj(pipe.crtc.crtc_id) and batch.addProp(pipe.crtc.prop_mode_id, mode_blob_id) and batch.addProp(pipe.crtc.prop_active, 1))) return false;
    // OUT_FENCE_PTR goes on the CRTC object begun above, not a second one.
    var f = frame;
    if (pipe.crtc.prop_out_fence_ptr != 0) if (f.out_fence) |p| {
        p.* = -1;
        if (!batch.addProp(pipe.crtc.prop_out_fence_ptr, @intFromPtr(p))) return false;
        f.out_fence = null;
    };
    return addFramePlanes(batch, pipe, f);
}

/// Every later frame: swap the planes' buffers. Commit with
/// DRM_MODE_PAGE_FLIP_EVENT | DRM_MODE_ATOMIC_NONBLOCK.
pub fn buildPageFlip(batch: *AtomicBatch, pipe: *const OutputPipe, frame: FrameCommit) bool {
    batch.* = .{};
    return addFramePlanes(batch, pipe, frame);
}

/// DPMS through the CRTC's ACTIVE property (zwlr_output_power_v1): off sets
/// ACTIVE=0 and keeps the mode and plane state, so on is ACTIVE=1 with the
/// mode blob again. Commit with DRM_MODE_ATOMIC_ALLOW_MODESET (blocking, no event).
pub fn buildCrtcPower(batch: *AtomicBatch, pipe: *const OutputPipe, on: bool, mode_blob_id: u32) bool {
    batch.* = .{};
    if (pipe.crtc.prop_active == 0 or !batch.beginObj(pipe.crtc.crtc_id)) return false;
    if (on) {
        if (mode_blob_id == 0 or pipe.crtc.prop_mode_id == 0) return false;
        if (!batch.addProp(pipe.crtc.prop_mode_id, mode_blob_id)) return false;
    }
    return batch.addProp(pipe.crtc.prop_active, if (on) 1 else 0);
}

/// The page-flip state of one output's swapchain: which buffer the display
/// shows (front), which a commit has queued (pending, at most one), and
/// whether the next commit must be a modeset. Pure, so its transitions are
/// unit-tested without a display; NativeCompositor drives it from commits,
/// DRM flip events and seatd enable/disable.
pub const ScanoutState = struct {
    pub const SLOTS = 3;

    slot_count: u8 = 2,
    front: ?u8 = null,
    pending: ?u8 = null,
    needs_modeset: bool = true,
    /// The seat is disabled (VT switched away): no commits until resume.
    paused: bool = false,
    /// DPMS off: the CRTC is inactive (ACTIVE=0), so no frames until power on.
    dpms_off: bool = false,
    submitted: u64 = 0,
    completed: u64 = 0,
    failed: u64 = 0,
    last_sequence: u32 = 0,

    /// A buffer to draw the next frame into: not on screen, not queued.
    /// Null while a flip is pending (one in flight) or the seat is paused.
    pub fn acquire(self: *const ScanoutState) ?u8 {
        if (self.paused or self.dpms_off or self.pending != null) return null;
        var i: u8 = 0;
        while (i < self.slot_count) : (i += 1) {
            if (self.front == null or self.front.? != i) return i;
        }
        return null;
    }

    /// The atomic flags for the next commit. Both ask for a flip event, so
    /// a modeset completes through flipComplete like any flip.
    pub fn commitFlags(self: *const ScanoutState) u32 {
        return if (self.needs_modeset)
            DRM_MODE_ATOMIC_ALLOW_MODESET | DRM_MODE_PAGE_FLIP_EVENT
        else
            DRM_MODE_ATOMIC_NONBLOCK | DRM_MODE_PAGE_FLIP_EVENT;
    }

    /// The commit carrying `slot` was accepted: it shows at the next vblank.
    pub fn committed(self: *ScanoutState, slot: u8) void {
        std.debug.assert(self.pending == null and slot < self.slot_count);
        self.pending = slot;
        self.needs_modeset = false;
        self.submitted += 1;
    }

    /// The kernel refused the commit; nothing changed on screen.
    pub fn commitFailed(self: *ScanoutState) void {
        self.failed += 1;
    }

    /// A DRM_EVENT_FLIP_COMPLETE arrived: the pending buffer is on screen.
    /// Returns the buffer that left the screen (free to draw into again).
    pub fn flipComplete(self: *ScanoutState, sequence: u32) ?u8 {
        const p = self.pending orelse return null;
        const old = self.front;
        self.front = p;
        self.pending = null;
        self.completed += 1;
        self.last_sequence = sequence;
        return old;
    }

    /// The atomic flags of a DPMS commit (buildCrtcPower): a blocking modeset.
    pub const power_flags: u32 = DRM_MODE_ATOMIC_ALLOW_MODESET;

    /// What a DPMS change must commit (the seat must not be paused): null
    /// when nothing (the state already matches), else the ACTIVE value to set.
    /// Power on before the first modeset needs no commit: the modeset sets ACTIVE=1.
    pub fn powerCommit(self: *const ScanoutState, on: bool) ?bool {
        if (self.dpms_off == !on) return null;
        if (on and self.needs_modeset) return null;
        return on;
    }

    /// The CRTC's ACTIVE now matches `on` (its commit succeeded, or none was needed).
    pub fn powered(self: *ScanoutState, on: bool) void {
        self.dpms_off = !on;
    }

    /// seatd disabled the seat: DRM master is gone until resume.
    pub fn pause(self: *ScanoutState) void {
        self.paused = true;
    }

    /// seatd enabled the seat again: another client may have changed the
    /// mode, so the next commit is a full modeset, and a flip queued before
    /// the switch will not complete.
    pub fn resumeSeat(self: *ScanoutState) void {
        self.paused = false;
        self.needs_modeset = true;
        // Another DRM master may have powered the CRTC: re-apply DPMS after resume.
        self.dpms_off = false;
        self.pending = null;
    }
};

pub const DrmDevice = struct {
    fd: i32 = -1,
    atomic_enabled: bool = false,
    topology: DrmTopology = .{},

    pub fn init(fd: i32) DrmDevice {
        var dev: DrmDevice = .{ .fd = fd };
        if (fd < 0) return dev;
        var cap_u: DrmSetClientCap = .{ .capability = DRM_CLIENT_CAP_UNIVERSAL_PLANES, .value = 1 };
        _ = linux.ioctl(fd, DRM_IOCTL_SET_CLIENT_CAP, @intFromPtr(&cap_u));
        var cap_a: DrmSetClientCap = .{ .capability = DRM_CLIENT_CAP_ATOMIC, .value = 1 };
        const rc = linux.ioctl(fd, DRM_IOCTL_SET_CLIENT_CAP, @intFromPtr(&cap_a));
        dev.atomic_enabled = (@as(isize, @bitCast(rc)) >= 0);
        return dev;
    }

    pub fn close(self: *DrmDevice) void {
        if (self.fd >= 0) _ = linux.close(self.fd);
        self.fd = -1;
        self.atomic_enabled = false;
    }

    /// Query a DRM object's atomic property ID and current value by name.
    pub fn findObjProp(self: *const DrmDevice, obj_id: u32, obj_type: u32, target_name: []const u8) ?struct { prop_id: u32, value: u64 } {
        if (self.fd < 0) return null;
        var prop_ids: [32]u32 = @splat(0);
        var prop_vals: [32]u64 = @splat(0);
        var req: DrmModeObjGetProperties = .{
            .props_ptr = @intFromPtr(&prop_ids),
            .prop_values_ptr = @intFromPtr(&prop_vals),
            .count_props = prop_ids.len,
            .obj_id = obj_id,
            .obj_type = obj_type,
        };
        if (@as(isize, @bitCast(linux.ioctl(self.fd, DRM_IOCTL_MODE_OBJ_GETPROPERTIES, @intFromPtr(&req)))) < 0) return null;
        const count = @min(@as(usize, req.count_props), prop_ids.len);
        for (0..count) |i| {
            var gp: DrmModeGetProperty = .{ .prop_id = prop_ids[i] };
            if (@as(isize, @bitCast(linux.ioctl(self.fd, DRM_IOCTL_MODE_GETPROPERTY, @intFromPtr(&gp)))) < 0) continue;
            const pname = std.mem.sliceTo(&gp.name, 0);
            if (std.mem.eql(u8, pname, target_name)) {
                return .{ .prop_id = prop_ids[i], .value = prop_vals[i] };
            }
        }
        return null;
    }

    /// Discover DRM connectors, CRTCs, planes, and atomic property IDs directly via kernel ioctls.
    pub fn discoverTopology(self: *DrmDevice) DrmTopology {
        var topo: DrmTopology = .{};
        if (self.fd < 0) return topo;

        // 1. Card resources (connectors & CRTCs)
        var crtc_ids: [4]u32 = @splat(0);
        var conn_ids: [8]u32 = @splat(0);
        var res: DrmModeCardRes = .{
            .crtc_id_ptr = @intFromPtr(&crtc_ids),
            .connector_id_ptr = @intFromPtr(&conn_ids),
            .count_crtcs = crtc_ids.len,
            .count_connectors = conn_ids.len,
        };
        if (@as(isize, @bitCast(linux.ioctl(self.fd, DRM_IOCTL_MODE_GETRESOURCES, @intFromPtr(&res)))) >= 0) {
            const n_crtcs = @min(@as(usize, res.count_crtcs), topo.crtcs.len);
            for (0..n_crtcs) |i| {
                var crtc: DrmModeCrtc = .{ .crtc_id = crtc_ids[i] };
                if (@as(isize, @bitCast(linux.ioctl(self.fd, DRM_IOCTL_MODE_GETCRTC, @intFromPtr(&crtc)))) < 0) continue;
                var ci: DrmCrtcInfo = .{
                    .crtc_id = crtc.crtc_id,
                    .gamma_size = crtc.gamma_size,
                    .mode_valid = crtc.mode_valid != 0,
                    .width = crtc.mode.hdisplay,
                    .height = crtc.mode.vdisplay,
                    .vrefresh = if (crtc.mode.vrefresh > 0) crtc.mode.vrefresh else 60,
                };
                if (self.findObjProp(crtc.crtc_id, DRM_MODE_OBJECT_CRTC, "ACTIVE")) |p| ci.prop_active = p.prop_id;
                if (self.findObjProp(crtc.crtc_id, DRM_MODE_OBJECT_CRTC, "MODE_ID")) |p| ci.prop_mode_id = p.prop_id;
                if (self.findObjProp(crtc.crtc_id, DRM_MODE_OBJECT_CRTC, "GAMMA_LUT")) |p| ci.prop_gamma_lut = p.prop_id;
                if (self.findObjProp(crtc.crtc_id, DRM_MODE_OBJECT_CRTC, "OUT_FENCE_PTR")) |p| ci.prop_out_fence_ptr = p.prop_id;
                topo.crtcs[topo.crtc_count] = ci;
                topo.crtc_count += 1;
            }

            const n_conns = @min(@as(usize, res.count_connectors), topo.connectors.len);
            for (0..n_conns) |i| {
                // The kernel copies no modes at all when they do not all fit; vkms has over 16.
                var modes: [128]DrmModeModeInfo = @splat(.{});
                var conn: DrmModeGetConnector = .{
                    .connector_id = conn_ids[i],
                    .modes_ptr = @intFromPtr(&modes),
                    .count_modes = modes.len,
                };
                if (@as(isize, @bitCast(linux.ioctl(self.fd, DRM_IOCTL_MODE_GETCONNECTOR, @intFromPtr(&conn)))) < 0) continue;
                var info: DrmConnectorInfo = .{
                    .connector_id = conn.connector_id,
                    .connector_type = conn.connector_type,
                    .connected = conn.connection == 1, // DRM_MODE_CONNECTED = 1
                    .mm_width = conn.mm_width,
                    .mm_height = conn.mm_height,
                };
                if (conn.count_modes > 0) {
                    info.pref_w = modes[0].hdisplay;
                    info.pref_h = modes[0].vdisplay;
                    info.pref_vrefresh = if (modes[0].vrefresh > 0) modes[0].vrefresh else 60;
                    info.pref_mode = modes[0];
                }
                if (self.findObjProp(conn.connector_id, DRM_MODE_OBJECT_CONNECTOR, "CRTC_ID")) |p| info.prop_crtc_id = p.prop_id;
                topo.connectors[topo.connector_count] = info;
                topo.connector_count += 1;
            }
        }

        // 2. Universal planes (Primary + Hardware Overlay for Apple M1 DCP)
        var plane_ids: [16]u32 = @splat(0);
        var pres: DrmModeGetPlaneRes = .{
            .plane_id_ptr = @intFromPtr(&plane_ids),
            .count_planes = plane_ids.len,
        };
        if (@as(isize, @bitCast(linux.ioctl(self.fd, DRM_IOCTL_MODE_GETPLANERESOURCES, @intFromPtr(&pres)))) >= 0) {
            const n_planes = @min(@as(usize, pres.count_planes), topo.planes.len);
            for (0..n_planes) |i| {
                var pl: DrmModeGetPlane = .{ .plane_id = plane_ids[i] };
                if (@as(isize, @bitCast(linux.ioctl(self.fd, DRM_IOCTL_MODE_GETPLANE, @intFromPtr(&pl)))) < 0) continue;
                var pi: DrmPlaneInfo = .{
                    .plane_id = pl.plane_id,
                    .crtc_id = pl.crtc_id,
                    .possible_crtcs = pl.possible_crtcs,
                };
                if (self.findObjProp(pl.plane_id, DRM_MODE_OBJECT_PLANE, "type")) |p| pi.plane_type = p.value;
                if (self.findObjProp(pl.plane_id, DRM_MODE_OBJECT_PLANE, "FB_ID")) |p| pi.prop_fb_id = p.prop_id;
                if (self.findObjProp(pl.plane_id, DRM_MODE_OBJECT_PLANE, "CRTC_ID")) |p| pi.prop_crtc_id = p.prop_id;
                if (self.findObjProp(pl.plane_id, DRM_MODE_OBJECT_PLANE, "SRC_X")) |p| pi.prop_src_x = p.prop_id;
                if (self.findObjProp(pl.plane_id, DRM_MODE_OBJECT_PLANE, "SRC_Y")) |p| pi.prop_src_y = p.prop_id;
                if (self.findObjProp(pl.plane_id, DRM_MODE_OBJECT_PLANE, "SRC_W")) |p| pi.prop_src_w = p.prop_id;
                if (self.findObjProp(pl.plane_id, DRM_MODE_OBJECT_PLANE, "SRC_H")) |p| pi.prop_src_h = p.prop_id;
                if (self.findObjProp(pl.plane_id, DRM_MODE_OBJECT_PLANE, "CRTC_X")) |p| pi.prop_crtc_x = p.prop_id;
                if (self.findObjProp(pl.plane_id, DRM_MODE_OBJECT_PLANE, "CRTC_Y")) |p| pi.prop_crtc_y = p.prop_id;
                if (self.findObjProp(pl.plane_id, DRM_MODE_OBJECT_PLANE, "CRTC_W")) |p| pi.prop_crtc_w = p.prop_id;
                if (self.findObjProp(pl.plane_id, DRM_MODE_OBJECT_PLANE, "CRTC_H")) |p| pi.prop_crtc_h = p.prop_id;
                if (self.findObjProp(pl.plane_id, DRM_MODE_OBJECT_PLANE, "IN_FENCE_FD")) |p| pi.prop_in_fence_fd = p.prop_id;

                const idx = topo.plane_count;
                topo.planes[idx] = pi;
                topo.plane_count += 1;
                if (pi.plane_type == DRM_PLANE_TYPE_PRIMARY and topo.primary_plane_idx == null) topo.primary_plane_idx = idx;
                if (pi.plane_type == DRM_PLANE_TYPE_OVERLAY and topo.overlay_plane_idx == null) topo.overlay_plane_idx = idx;
            }
        }
        self.topology = topo;
        return topo;
    }

    pub fn primeFdToHandle(self: *const DrmDevice, dmabuf_fd: i32) ?u32 {
        if (self.fd < 0 or dmabuf_fd < 0) return null;
        var req: DrmPrimeHandle = .{ .fd = dmabuf_fd };
        const rc = linux.ioctl(self.fd, DRM_IOCTL_PRIME_FD_TO_HANDLE, @intFromPtr(&req));
        if (@as(isize, @bitCast(rc)) < 0) return null;
        return req.handle;
    }

    pub fn addFb2(
        self: *const DrmDevice,
        width: u32,
        height: u32,
        pixel_format: u32,
        handles: [4]u32,
        pitches: [4]u32,
        offsets: [4]u32,
        modifiers: [4]u64,
        flags: u32,
    ) ?u32 {
        if (self.fd < 0 or width == 0 or height == 0) return null;
        var req: DrmModeFbCmd2 = .{
            .width = width,
            .height = height,
            .pixel_format = pixel_format,
            .flags = flags,
            .handles = handles,
            .pitches = pitches,
            .offsets = offsets,
            .modifier = modifiers,
        };
        const rc = linux.ioctl(self.fd, DRM_IOCTL_MODE_ADDFB2, @intFromPtr(&req));
        if (@as(isize, @bitCast(rc)) < 0) return null;
        return req.fb_id;
    }

    pub fn rmFb(self: *const DrmDevice, fb_id: u32) bool {
        if (self.fd < 0 or fb_id == 0) return false;
        var id: u32 = fb_id;
        const rc = linux.ioctl(self.fd, DRM_IOCTL_MODE_RMFB, @intFromPtr(&id));
        return @as(isize, @bitCast(rc)) >= 0;
    }

    pub fn syncobjCreate(self: *const DrmDevice, flags: u32) ?u32 {
        if (self.fd < 0) return null;
        var req: DrmSyncobjCreate = .{ .flags = flags };
        const rc = linux.ioctl(self.fd, DRM_IOCTL_SYNCOBJ_CREATE, @intFromPtr(&req));
        if (@as(isize, @bitCast(rc)) < 0) return null;
        return req.handle;
    }

    pub fn syncobjDestroy(self: *const DrmDevice, handle: u32) bool {
        if (self.fd < 0 or handle == 0) return false;
        var req: DrmSyncobjDestroy = .{ .handle = handle };
        const rc = linux.ioctl(self.fd, DRM_IOCTL_SYNCOBJ_DESTROY, @intFromPtr(&req));
        return @as(isize, @bitCast(rc)) >= 0;
    }

    pub fn syncobjFdToHandle(self: *const DrmDevice, sync_fd: i32, flags: u32) ?u32 {
        if (self.fd < 0 or sync_fd < 0) return null;
        var req: DrmSyncobjHandle = .{ .fd = sync_fd, .flags = flags };
        const rc = linux.ioctl(self.fd, DRM_IOCTL_SYNCOBJ_FD_TO_HANDLE, @intFromPtr(&req));
        if (@as(isize, @bitCast(rc)) < 0) return null;
        return req.handle;
    }

    pub fn syncobjHandleToFd(self: *const DrmDevice, handle: u32, flags: u32) ?i32 {
        if (self.fd < 0 or handle == 0) return null;
        var req: DrmSyncobjHandle = .{ .handle = handle, .flags = flags };
        const rc = linux.ioctl(self.fd, DRM_IOCTL_SYNCOBJ_HANDLE_TO_FD, @intFromPtr(&req));
        if (@as(isize, @bitCast(rc)) < 0) return null;
        return req.fd;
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

    pub fn destroyPropBlob(self: *const DrmDevice, blob_id: u32) bool {
        if (self.fd < 0 or blob_id == 0) return false;
        var id: u32 = blob_id;
        const rc = linux.ioctl(self.fd, DRM_IOCTL_MODE_DESTROYPROPBLOB, @intFromPtr(&id));
        return @as(isize, @bitCast(rc)) >= 0;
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

    /// commitBatch with `user_data` echoed back in the commit's flip event.
    pub fn commitBatchUser(self: *const DrmDevice, batch: *const AtomicBatch, flags: u32, user_data: u64) bool {
        if (self.fd < 0 or !self.atomic_enabled) return false;
        var req: DrmModeAtomic = .{
            .flags = flags,
            .count_objs = @intCast(batch.obj_len),
            .objs_ptr = @intFromPtr(&batch.objs),
            .count_props_ptr = @intFromPtr(&batch.prop_counts),
            .props_ptr = @intFromPtr(&batch.props),
            .prop_values_ptr = @intFromPtr(&batch.values),
            .user_data = user_data,
        };
        const rc = linux.ioctl(self.fd, DRM_IOCTL_MODE_ATOMIC, @intFromPtr(&req));
        return @as(isize, @bitCast(rc)) >= 0;
    }

    /// A property blob holding `mode`, for a CRTC's MODE_ID.
    pub fn createModeBlob(self: *const DrmDevice, mode: *const DrmModeModeInfo) ?u32 {
        if (self.fd < 0) return null;
        var req: DrmCreateBlob = .{ .data = @intFromPtr(mode), .length = @sizeOf(DrmModeModeInfo) };
        const rc = linux.ioctl(self.fd, DRM_IOCTL_MODE_CREATEPROPBLOB, @intFromPtr(&req));
        if (@as(isize, @bitCast(rc)) < 0) return null;
        return req.blob_id;
    }

    /// Replace the fence in syncobj `handle` with sync_file `sync_fd` (explicit sync import).
    pub fn syncobjImportSyncFile(self: *const DrmDevice, handle: u32, sync_fd: i32) bool {
        if (self.fd < 0 or handle == 0 or sync_fd < 0) return false;
        var req: DrmSyncobjHandle = .{ .handle = handle, .flags = DRM_SYNCOBJ_FD_TO_HANDLE_FLAGS_IMPORT_SYNC_FILE, .fd = sync_fd };
        return @as(isize, @bitCast(linux.ioctl(self.fd, DRM_IOCTL_SYNCOBJ_FD_TO_HANDLE, @intFromPtr(&req)))) >= 0;
    }

    /// A sync_file for the fence syncobj `handle` holds now (explicit sync export).
    pub fn syncobjExportSyncFile(self: *const DrmDevice, handle: u32) ?i32 {
        return self.syncobjHandleToFd(handle, DRM_SYNCOBJ_HANDLE_TO_FD_FLAGS_EXPORT_SYNC_FILE);
    }

    pub fn commitBatch(self: *const DrmDevice, batch: *const AtomicBatch, flags: u32) bool {
        return self.atomicCommit(
            batch.objs[0..batch.obj_len],
            batch.prop_counts[0..batch.obj_len],
            batch.props[0..batch.prop_len],
            batch.values[0..batch.prop_len],
            flags,
        );
    }

    /// DRM_IOCTL_GET_CAP: the device's value for `cap`, or null when unknown.
    pub fn getCap(self: *const DrmDevice, cap: u64) ?u64 {
        if (self.fd < 0) return null;
        var req: DrmGetCap = .{ .capability = cap };
        if (@as(isize, @bitCast(linux.ioctl(self.fd, DRM_IOCTL_GET_CAP, @intFromPtr(&req)))) < 0) return null;
        return req.value;
    }

    /// Timeline syncobjs (linux-drm-syncobj-v1 needs them).
    pub fn supportsSyncobjTimeline(self: *const DrmDevice) bool {
        return (self.getCap(DRM_CAP_SYNCOBJ_TIMELINE) orelse 0) != 0;
    }

    /// Wait until `point` on timeline `handle` signals, or until the absolute
    /// CLOCK_MONOTONIC `deadline_ns`. True when it signalled. `flags`
    /// DRM_SYNCOBJ_WAIT_FLAGS_WAIT_FOR_SUBMIT also waits for the point's fence to exist.
    pub fn syncobjTimelineWait(self: *const DrmDevice, handle: u32, point: u64, deadline_ns: i64, flags: u32) bool {
        if (self.fd < 0 or handle == 0) return false;
        var h = handle;
        var p = point;
        var req: DrmSyncobjTimelineWait = .{
            .handles = @intFromPtr(&h),
            .points = @intFromPtr(&p),
            .timeout_nsec = deadline_ns,
            .count_handles = 1,
            .flags = flags | DRM_SYNCOBJ_WAIT_FLAGS_WAIT_ALL,
        };
        return @as(isize, @bitCast(linux.ioctl(self.fd, DRM_IOCTL_SYNCOBJ_TIMELINE_WAIT, @intFromPtr(&req)))) >= 0;
    }

    /// Signal `point` on timeline `handle` (a release point).
    pub fn syncobjTimelineSignal(self: *const DrmDevice, handle: u32, point: u64) bool {
        if (self.fd < 0 or handle == 0) return false;
        var h = handle;
        var p = point;
        var req: DrmSyncobjTimelineArray = .{ .handles = @intFromPtr(&h), .points = @intFromPtr(&p), .count_handles = 1 };
        return @as(isize, @bitCast(linux.ioctl(self.fd, DRM_IOCTL_SYNCOBJ_TIMELINE_SIGNAL, @intFromPtr(&req)))) >= 0;
    }

    /// Has `point` on timeline `handle` signalled? Never blocks (a zero deadline);
    /// a point with no fence submitted yet has not.
    pub fn syncobjSignaled(self: *const DrmDevice, handle: u32, point: u64) bool {
        return self.syncobjTimelineWait(handle, point, 0, 0);
    }

    /// Make eventfd `event_fd` readable once `point` on `handle` signals (Linux 6.6+).
    pub fn syncobjEventfd(self: *const DrmDevice, handle: u32, point: u64, event_fd: i32) bool {
        if (self.fd < 0 or handle == 0 or event_fd < 0) return false;
        var req: DrmSyncobjEventfd = .{ .handle = handle, .point = point, .fd = event_fd };
        return @as(isize, @bitCast(linux.ioctl(self.fd, DRM_IOCTL_SYNCOBJ_EVENTFD, @intFromPtr(&req)))) >= 0;
    }

    /// The last signalled point on timeline `handle`.
    pub fn syncobjQuery(self: *const DrmDevice, handle: u32) ?u64 {
        if (self.fd < 0 or handle == 0) return null;
        var h = handle;
        var p: u64 = 0;
        var req: DrmSyncobjTimelineArray = .{ .handles = @intFromPtr(&h), .points = @intFromPtr(&p), .count_handles = 1 };
        if (@as(isize, @bitCast(linux.ioctl(self.fd, DRM_IOCTL_SYNCOBJ_QUERY, @intFromPtr(&req)))) < 0) return null;
        return p;
    }

    /// Copy the fence at (`src`, `src_point`) to (`dst`, `dst_point`); point 0 is a binary syncobj.
    pub fn syncobjTransfer(self: *const DrmDevice, src: u32, src_point: u64, dst: u32, dst_point: u64) bool {
        if (self.fd < 0 or src == 0 or dst == 0) return false;
        var req: DrmSyncobjTransfer = .{ .src_handle = src, .dst_handle = dst, .src_point = src_point, .dst_point = dst_point };
        return @as(isize, @bitCast(linux.ioctl(self.fd, DRM_IOCTL_SYNCOBJ_TRANSFER, @intFromPtr(&req)))) >= 0;
    }

    /// Non-blocking read of pending DRM page-flip / vblank completion events from `self.fd`.
    pub fn readEvents(self: *const DrmDevice, out: []DrmEvent) usize {
        if (self.fd < 0 or out.len == 0) return 0;
        var buf: [1024]u8 = undefined;
        const rc = linux.read(self.fd, &buf, buf.len);
        if (linux.errno(rc) != .SUCCESS or rc == 0) return 0;
        return parseDrmEvents(buf[0..rc], out);
    }
};

// =========================================================================
// Headless mock tests: DRM page-flip event reader + AtomicBatch + ioctl ABI
// =========================================================================

test "drm_dcp: headless mock DrmEvent page-flip/vblank reader and AtomicBatch" {
    var pfd: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.pipe2(&pfd, .{ .NONBLOCK = true, .CLOEXEC = true }));
    defer _ = linux.close(pfd[0]);
    defer _ = linux.close(pfd[1]);

    // Write a synthetic FLIP_COMPLETE and a VBLANK event into the pipe
    const flip_ev: DrmEventVblank = .{
        .base = .{ .type = DRM_EVENT_FLIP_COMPLETE, .length = @sizeOf(DrmEventVblank) },
        .user_data = 0xCAFEBABE,
        .tv_sec = 100,
        .tv_usec = 16667,
        .sequence = 42,
        .crtc_id = 31,
    };
    const vb_ev: DrmEventVblank = .{
        .base = .{ .type = DRM_EVENT_VBLANK, .length = @sizeOf(DrmEventVblank) },
        .user_data = 0x1234,
        .tv_sec = 100,
        .tv_usec = 33333,
        .sequence = 43,
        .crtc_id = 31,
    };
    _ = linux.write(pfd[1], std.mem.asBytes(&flip_ev).ptr, @sizeOf(DrmEventVblank));
    _ = linux.write(pfd[1], std.mem.asBytes(&vb_ev).ptr, @sizeOf(DrmEventVblank));

    var mock_dev: DrmDevice = .{ .fd = pfd[0], .atomic_enabled = false };
    var events: [4]DrmEvent = undefined;
    const n = mock_dev.readEvents(&events);
    try std.testing.expectEqual(@as(usize, 2), n);
    switch (events[0]) {
        .flip_complete => |fc| {
            try std.testing.expectEqual(@as(u64, 0xCAFEBABE), fc.user_data);
            try std.testing.expectEqual(@as(u32, 42), fc.sequence);
            try std.testing.expectEqual(@as(u32, 31), fc.crtc_id);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (events[1]) {
        .vblank => |vb| {
            try std.testing.expectEqual(@as(u32, 43), vb.sequence);
        },
        else => return error.TestUnexpectedResult,
    }

    // Headless pipe fails ioctls cleanly without panicking
    try std.testing.expectEqual(@as(?u32, null), mock_dev.syncobjCreate(0));
    try std.testing.expectEqual(@as(?u32, null), mock_dev.primeFdToHandle(pfd[1]));
    const topo = mock_dev.discoverTopology();
    try std.testing.expectEqual(@as(usize, 0), topo.connector_count);

    // AtomicBatch packs properties cleanly
    var batch: AtomicBatch = .{};
    try std.testing.expect(batch.beginObj(40));
    try std.testing.expect(batch.addProp(10, 55));
    try std.testing.expect(batch.addProp(11, 31));
    try std.testing.expectEqual(@as(usize, 1), batch.obj_len);
    try std.testing.expectEqual(@as(u32, 2), batch.prop_counts[0]);
    try std.testing.expectEqual(@as(usize, 2), batch.prop_len);
}
