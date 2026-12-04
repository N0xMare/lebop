const std = @import("std");

pub const PatchHunk = struct {
    old: []const u8,
    new: []const u8,
    replace_all: bool = false,
};

pub const PatchError = error{
    EmptyOldText,
    TargetNotFound,
    AmbiguousTarget,
    OutOfMemory,
};

/// Deterministically apply one or more `{old, new}` replacements to a markdown body.
/// Fails closed if `old` is missing or ambiguous (unless `replace_all == true`).
pub fn applyPatches(
    gpa: std.mem.Allocator,
    source: []const u8,
    hunks: []const PatchHunk,
) PatchError![]u8 {
    var current = try gpa.dupe(u8, source);
    errdefer gpa.free(current);

    for (hunks) |hunk| {
        if (hunk.old.len == 0) return error.EmptyOldText;

        const first = std.mem.find(u8, current, hunk.old) orelse return error.TargetNotFound;
        if (!hunk.replace_all) {
            if (std.mem.findPos(u8, current, first + hunk.old.len, hunk.old) != null) {
                return error.AmbiguousTarget;
            }
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(gpa);
            try out.ensureTotalCapacity(gpa, current.len - hunk.old.len + hunk.new.len);
            try out.appendSlice(gpa, current[0..first]);
            try out.appendSlice(gpa, hunk.new);
            try out.appendSlice(gpa, current[first + hunk.old.len ..]);
            gpa.free(current);
            current = try out.toOwnedSlice(gpa);
        } else {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(gpa);
            var pos: usize = 0;
            while (std.mem.findPos(u8, current, pos, hunk.old)) |idx| {
                try out.appendSlice(gpa, current[pos..idx]);
                try out.appendSlice(gpa, hunk.new);
                pos = idx + hunk.old.len;
            }
            try out.appendSlice(gpa, current[pos..]);
            gpa.free(current);
            current = try out.toOwnedSlice(gpa);
        }
    }

    return current;
}

test "applyPatches deterministic single & multi hunk + ambiguity guard" {
    const gpa = std.testing.allocator;
    const base = "line1\nstatus: draft\nline3\n";
    const hunks = [_]PatchHunk{
        .{ .old = "status: draft", .new = "status: ready" },
        .{ .old = "line3", .new = "line3-done" },
    };
    const res = try applyPatches(gpa, base, &hunks);
    defer gpa.free(res);
    try std.testing.expectEqualStrings("line1\nstatus: ready\nline3-done\n", res);

    // Ambiguous target rejected by default
    const dup = "foo bar foo";
    try std.testing.expectError(error.AmbiguousTarget, applyPatches(gpa, dup, &.{.{ .old = "foo", .new = "baz" }}));
    // Missing target rejected
    try std.testing.expectError(error.TargetNotFound, applyPatches(gpa, dup, &.{.{ .old = "missing", .new = "x" }}));
}
