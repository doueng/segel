//! Font width measurement callback interface for UiTree (used by ui.malm and ui.zig).
pub const Measure = struct {
    ctx: *anyopaque,
    width: *const fn (ctx: *anyopaque, text: []const u8, font_size: f32, bold: bool) f32,
};
