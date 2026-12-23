//! A co-pilot's marks on the screen (segel.main/set-annotations!): rings,
//! boxes, arrows and labels over the windows. They take no input. Points are
//! logical px, as window rectangles and the pointer are.
const std = @import("std");
const limits = @import("../limits.zig");

pub const Kind = enum(u8) { ring, box, arrow, label };

/// ARGB; the design's red.
pub const default_color: u32 = 0xffe06c75;

/// Far past any output, near enough that no pixel sum leaves i32.
pub const coord_max: f32 = 65536;

pub const Annotation = struct {
    kind: Kind = .ring,
    /// ring: x y r _; box: x y w h; arrow: tail x y, tip x y; label: x y _ _.
    p: [4]f32 = @splat(0),
    argb: u32 = default_color,
    label_buf: [limits.annotation_label_bytes_max]u8 = @splat(0),
    label_len: u8 = 0,

    pub fn label(self: *const Annotation) []const u8 {
        return self.label_buf[0..self.label_len];
    }

    pub fn setLabel(self: *Annotation, text: []const u8) error{Invalid}!void {
        if (text.len > self.label_buf.len or !std.unicode.utf8ValidateSlice(text)) return error.Invalid;
        @memcpy(self.label_buf[0..text.len], text);
        self.label_len = @intCast(text.len);
    }

    pub fn valid(self: *const Annotation) bool {
        for (self.p) |v| if (!std.math.isFinite(v) or @abs(v) > coord_max) return false;
        return switch (self.kind) {
            .ring => self.p[2] > 0,
            .box => self.p[2] > 0 and self.p[3] > 0,
            .arrow => self.p[0] != self.p[2] or self.p[1] != self.p[3],
            .label => self.label_len > 0,
        };
    }
};

pub const Annotations = struct {
    buf: [limits.annotations_max]Annotation = @splat(.{}),
    len: usize = 0,

    pub fn items(self: *const Annotations) []const Annotation {
        std.debug.assert(self.len <= self.buf.len);
        return self.buf[0..self.len];
    }

    pub fn set(self: *Annotations, list: []const Annotation) void {
        std.debug.assert(list.len <= self.buf.len);
        for (list, self.buf[0..list.len]) |a, *slot| {
            std.debug.assert(a.valid());
            slot.* = a;
        }
        self.len = list.len;
    }
};
