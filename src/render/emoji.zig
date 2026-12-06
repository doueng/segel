//! Which parts of a UI string are emoji, so font.zig can shape them as one
//! cluster with HarfBuzz on the colour emoji face (ZWJ sequences, skin tones,
//! flags, keycaps) and draw the rest with the text face. Pure: the faces'
//! coverage comes in through a context, so tests.zig checks it without fonts.
const std = @import("std");

pub const zwj: u21 = 0x200D;
pub const vs15: u21 = 0xFE0E;
pub const vs16: u21 = 0xFE0F;
pub const keycap: u21 = 0x20E3;

/// Code points that only modify the emoji before them, or join it to the next.
pub fn isContinuation(cp: u21) bool {
    return cp == zwj or cp == vs16 or cp == vs15 or cp == keycap or
        (cp >= 0x1F3FB and cp <= 0x1F3FF) or // skin tones
        (cp >= 0xE0020 and cp <= 0xE007F); // tag sequences (subdivision flags)
}

/// Whether CP, followed by NEXT (0 at the end), starts an emoji. Code points
/// from U+1F000 up show as emoji by default, as does anything followed by
/// VS16; others (λ, ✓, ★) only when the text face lacks them.
pub fn startsEmoji(cp: u21, next: u21, ctx: anytype) bool {
    if (isContinuation(cp)) return false;
    if (next == vs15) return false;
    if (!ctx.emojiHas(cp)) return false;
    return cp >= 0x1F000 or next == vs16 or !ctx.primaryHas(cp);
}

/// End (byte offset) of the emoji segment that starts at START: emoji, their
/// modifiers, and whatever a ZWJ joins on, up to the first plain text.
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

/// The code point at byte offset I, or 0 at the end or on bad UTF-8.
pub fn peek(text: []const u8, i: usize) u21 {
    if (i >= text.len) return 0;
    const len = std.unicode.utf8ByteSequenceLength(text[i]) catch return 0;
    if (i + len > text.len) return 0;
    return std.unicode.utf8Decode(text[i .. i + len]) catch 0;
}
