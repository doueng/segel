//! Declarative Flexbox-lite UI layout engine (replaces Dusk/GPUI).
//! Migrated to Malm (src/render/ui.malm -> ui_malm.zig); fixed capacities from
//! limits.zig, zero heap allocation per frame.
const m = @import("ui_malm.zig");
pub const Measure = @import("ui_measure.zig").Measure;

pub const Color = m.Color;
pub const NodeKind = m.NodeKind;
pub const Align = m.Align;
pub const SizeSpec = m.SizeSpec;
pub const UiError = m.UiError;
pub const Node = m.Node;
pub const Quad = m.Quad;
pub const TextRun = m.TextRun;
pub const Group = m.Group;
pub const HitBox = m.HitBox;
pub const FitResult = m.FitResult;
pub const fitRun = m.fitRun;
pub const text_arena_max = m.text_arena_max;
pub const InternResult = m.InternResult;
pub const UiTree = m.UiTree;

/// Returns a slice into tree.text_arena (kept in Zig because Malm forbids
/// returning slices borrowing a struct's internal array).
pub fn textSlice(tree: *const UiTree, off: u32, len: u16) []const u8 {
    const start: usize = off;
    const end: usize = @min(start + len, tree.text_len);
    return tree.text_arena[start..end];
}
