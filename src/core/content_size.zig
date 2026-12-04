const std = @import("std");
const version = @import("version.zig");

pub const BodySource = enum {
    wire,
    truncated_wire,
    file,

    pub fn asString(self: BodySource) []const u8 {
        return @tagName(self);
    }
};

pub const AppliedContent = struct {
    value: []const u8,
    truncated: bool,
    original_bytes: usize,
    limit_bytes: usize,
    body_source: BodySource,
};

/// Apply UTF-8 byte-cap policy to a text field (pure Sans-IO; file writeback happens in host adapter).
pub fn applyPolicy(
    text: []const u8,
    full_content: bool,
    max_bytes_override: ?usize,
) AppliedContent {
    const limit = max_bytes_override orelse version.DEFAULT_CONTENT_MAX_BYTES;
    const orig = text.len;
    if (full_content or orig <= limit) {
        return .{
            .value = text,
            .truncated = false,
            .original_bytes = orig,
            .limit_bytes = limit,
            .body_source = .wire,
        };
    }

    const prefix = truncateUtf8Prefix(text, limit);
    return .{
        .value = prefix,
        .truncated = true,
        .original_bytes = orig,
        .limit_bytes = limit,
        .body_source = .truncated_wire,
    };
}

/// Truncate `text` to `<= max_bytes` without splitting a UTF-8 codepoint,
/// preferring a newline cut within the trailing 512 bytes when present.
pub fn truncateUtf8Prefix(text: []const u8, max_bytes: usize) []const u8 {
    if (max_bytes == 0) return "";
    if (text.len <= max_bytes) return text;

    var end = max_bytes;
    // Back up past UTF-8 continuation bytes (10xxxxxx) so we cut on a codepoint boundary.
    while (end > 0 and (text[end] & 0xC0) == 0x80) {
        end -= 1;
    }

    const slice = text[0..end];
    const window_start = if (slice.len > 512) slice.len - 512 else 0;
    if (std.mem.findScalarLast(u8, slice[window_start..], '\n')) |rel_nl| {
        const cut = window_start + rel_nl;
        if (cut > 0) return slice[0..cut];
    }
    return slice;
}

test "truncateUtf8Prefix preserves valid UTF-8 and prefers newline boundary" {
    const emoji = "hello\nworld\n🚀🔥✨";
    // "hello\nworld\n" is 12 bytes, 🚀 is 4 bytes (12..16). Cut at 14 must not split 🚀.
    const t = truncateUtf8Prefix(emoji, 14);
    try std.testing.expectEqualStrings("hello\nworld", t);
    try std.testing.expect(std.unicode.utf8ValidateSlice(t));

    // Without newline, still avoids splitting multibyte sequence.
    const no_nl = "abc🚀def";
    const t2 = truncateUtf8Prefix(no_nl, 5);
    try std.testing.expectEqualStrings("abc", t2);
    try std.testing.expect(std.unicode.utf8ValidateSlice(t2));
}
