//! Emoji segmentation: pure Z3-verified predicates live in src/render/emoji.malm;
//! this thin adapter bridges Zig's duck-typed `ctx: anytype` and UTF-8 iteration.
const std = @import("std");
const m = @import("emoji_malm.zig");

pub const zwj: u21 = @intCast(m.zwj);
pub const vs15: u21 = @intCast(m.vs15);
pub const vs16: u21 = @intCast(m.vs16);
pub const keycap: u21 = @intCast(m.keycap);

pub fn isContinuation(cp: u21) bool {
    return m.isContinuation(cp);
}

pub fn startsEmoji(cp: u21, next: u21, ctx: anytype) bool {
    if (m.isContinuation(cp) or next == vs15) return false;
    return m.startsEmojiCore(cp, next, ctx.emojiHas(cp), ctx.primaryHas(cp));
}

pub fn segmentEnd(text: []const u8, start: usize, ctx: anytype) usize {
    var i = start;
    var after_zwj = false;
    var first = true;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch return i + 1;
        if (i + len > text.len) return text.len;
        const cp = std.unicode.utf8Decode(text[i .. i + len]) catch return i + len;
        const next = peek(text, i + len);
        const take = first or after_zwj or isContinuation(cp) or startsEmoji(cp, next, ctx);
        if (!take) return i;
        first = false;
        after_zwj = cp == zwj;
        i += len;
    }
    return i;
}

pub fn peek(text: []const u8, i: usize) u21 {
    if (i >= text.len) return 0;
    const len = std.unicode.utf8ByteSequenceLength(text[i]) catch return 0;
    if (i + len > text.len) return 0;
    return std.unicode.utf8Decode(text[i .. i + len]) catch 0;
}
