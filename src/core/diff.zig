const std = @import("std");

pub const EditKind = enum { equal, delete, insert };

pub const Edit = struct {
    kind: EditKind,
    line: []const u8,
};

pub const DEFAULT_MAX_D: usize = 512;

/// Compute shortest line-level edit script using Myers O(ND) algorithm.
/// Falls back cleanly to a simple prefix/suffix + delete-all/insert-all diff if
/// D exceeds `DEFAULT_MAX_D` (bounds worst-case CPU/RAM inside Cloudflare Workers).
pub fn diffLines(
    arena: std.mem.Allocator,
    old_lines: []const []const u8,
    new_lines: []const []const u8,
) ![]Edit {
    // Strip common prefix and suffix first — huge speedup on real markdown edits!
    var prefix: usize = 0;
    while (prefix < old_lines.len and prefix < new_lines.len and
        std.mem.eql(u8, old_lines[prefix], new_lines[prefix])) : (prefix += 1)
    {}
    std.debug.assert(prefix <= old_lines.len and prefix <= new_lines.len);

    var old_end = old_lines.len;
    var new_end = new_lines.len;
    while (old_end > prefix and new_end > prefix and
        std.mem.eql(u8, old_lines[old_end - 1], new_lines[new_end - 1]))
    {
        old_end -= 1;
        new_end -= 1;
    }
    std.debug.assert(prefix <= old_end and old_end <= old_lines.len);
    std.debug.assert(prefix <= new_end and new_end <= new_lines.len);

    var edits: std.ArrayList(Edit) = .empty;
    for (old_lines[0..prefix]) |l| try edits.append(arena, .{ .kind = .equal, .line = l });

    const a = old_lines[prefix..old_end];
    const b = new_lines[prefix..new_end];

    if (a.len == 0) {
        for (b) |l| try edits.append(arena, .{ .kind = .insert, .line = l });
    } else if (b.len == 0) {
        for (a) |l| try edits.append(arena, .{ .kind = .delete, .line = l });
    } else {
        const mid = try myersMid(arena, a, b, DEFAULT_MAX_D);
        try edits.appendSlice(arena, mid);
    }

    for (old_lines[old_end..]) |l| try edits.append(arena, .{ .kind = .equal, .line = l });
    return edits.toOwnedSlice(arena);
}

fn fallbackEdits(
    arena: std.mem.Allocator,
    a: []const []const u8,
    b: []const []const u8,
) std.mem.Allocator.Error![]Edit {
    var fallback: std.ArrayList(Edit) = .empty;
    try fallback.ensureTotalCapacity(arena, a.len + b.len);
    for (a) |l| fallback.appendAssumeCapacity(.{ .kind = .delete, .line = l });
    for (b) |l| fallback.appendAssumeCapacity(.{ .kind = .insert, .line = l });
    return fallback.toOwnedSlice(arena);
}

fn myersMid(
    arena: std.mem.Allocator,
    a: []const []const u8,
    b: []const []const u8,
    max_d_cap: usize,
) ![]Edit {
    const max_coord: usize = std.math.maxInt(i32) / 4;
    if (a.len > max_coord or b.len > max_coord) {
        return fallbackEdits(arena, a, b);
    }

    const n: i32 = @intCast(a.len);
    const m: i32 = @intCast(b.len);
    const max_d_u: usize = @min(a.len + b.len, max_d_cap);
    if (max_d_u == 0) return fallbackEdits(arena, a, b);
    std.debug.assert(max_d_u <= @as(usize, std.math.maxInt(i32) / 2));

    const offset: i32 = @intCast(max_d_u);
    const v_len: usize = 2 * max_d_u + 1;

    var v = try arena.alloc(i32, v_len);
    @memset(v, 0);

    var trace: std.ArrayList([]i32) = .empty;

    var found_d: ?usize = null;
    var d: usize = 0;
    outer: while (d <= max_d_u) : (d += 1) {
        std.debug.assert(d <= max_d_u);
        // Snapshot only the active diagonal window [-d..d] instead of the entire v buffer.
        const snap: []i32 = if (d == 0)
            &.{}
        else
            try arena.dupe(i32, v[max_d_u - d .. max_d_u + d + 1]);
        try trace.append(arena, snap);

        const di: i32 = @intCast(d);
        var k: i32 = -di;
        while (k <= di) : (k += 2) {
            std.debug.assert(k + offset >= 0);
            const idx_k: usize = @intCast(k + offset);
            std.debug.assert(idx_k < v.len);
            var x: i32 = if (k == -di or (k != di and v[@intCast(k - 1 + offset)] < v[@intCast(k + 1 + offset)]))
                v[@intCast(k + 1 + offset)]
            else
                v[@intCast(k - 1 + offset)] + 1;
            var y: i32 = x - k;
            std.debug.assert(x >= 0 and y >= 0);

            while (x < n and y < m and std.mem.eql(u8, a[@intCast(x)], b[@intCast(y)])) {
                x += 1;
                y += 1;
            }
            v[idx_k] = x;
            if (x >= n and y >= m) {
                found_d = d;
                break :outer;
            }
        }
    }

    if (found_d == null) {
        // Bounded fallback when documents diverge massively (>DEFAULT_MAX_D edits).
        return fallbackEdits(arena, a, b);
    }

    // Backtrack shortest edit script using windowed trace snapshots (index diag -> diag + di).
    var rev: std.ArrayList(Edit) = .empty;
    var x: i32 = n;
    var y: i32 = m;
    var step_d: usize = found_d.?;
    std.debug.assert(step_d <= max_d_u);
    while (step_d > 0) : (step_d -= 1) {
        const prev_v = trace.items[step_d];
        const k: i32 = x - y;
        const di: i32 = @intCast(step_d);
        std.debug.assert(k >= -di and k <= di);
        const prev_k: i32 = if (k == -di or (k != di and prev_v[@intCast(k - 1 + di)] < prev_v[@intCast(k + 1 + di)]))
            k + 1
        else
            k - 1;

        std.debug.assert(prev_k + di >= 0);
        const prev_idx: usize = @intCast(prev_k + di);
        std.debug.assert(prev_idx < prev_v.len);
        const prev_x: i32 = prev_v[prev_idx];
        const prev_y: i32 = prev_x - prev_k;
        std.debug.assert(prev_x >= 0 and prev_y >= 0);

        while (x > prev_x and y > prev_y) {
            x -= 1;
            y -= 1;
            std.debug.assert(x >= 0 and y >= 0);
            try rev.append(arena, .{ .kind = .equal, .line = a[@intCast(x)] });
        }

        if (x == prev_x) {
            y -= 1;
            std.debug.assert(y >= 0 and y < m);
            try rev.append(arena, .{ .kind = .insert, .line = b[@intCast(y)] });
        } else {
            x -= 1;
            std.debug.assert(x >= 0 and x < n);
            try rev.append(arena, .{ .kind = .delete, .line = a[@intCast(x)] });
        }
    }

    while (x > 0 and y > 0) {
        x -= 1;
        y -= 1;
        std.debug.assert(x >= 0 and y >= 0);
        try rev.append(arena, .{ .kind = .equal, .line = a[@intCast(x)] });
    }
    std.debug.assert(x == 0 and y == 0);

    std.mem.reverse(Edit, rev.items);
    return rev.toOwnedSlice(arena);
}

/// Produce a standard unified diff (`--- old_name\told_header`, `+++ new_name\tnew_header`, `@@ ... @@`).
/// Returns `null` when `old_text` and `new_text` are identical.
pub fn createUnifiedPatch(
    arena: std.mem.Allocator,
    old_name: []const u8,
    new_name: []const u8,
    old_text: []const u8,
    new_text: []const u8,
    old_header: ?[]const u8,
    new_header: ?[]const u8,
    context: usize,
) !?[]u8 {
    if (std.mem.eql(u8, old_text, new_text)) return null;

    const old_lines = try splitLines(arena, old_text);
    const new_lines = try splitLines(arena, new_text);
    const edits = try diffLines(arena, old_lines, new_lines);

    var has_change = false;
    for (edits) |e| {
        if (e.kind != .equal) {
            has_change = true;
            break;
        }
    }
    if (!has_change) return null;

    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.print("--- {s}", .{old_name});
    if (old_header) |h| try out.writer.print("\t{s}", .{h});
    try out.writer.writeByte('\n');
    try out.writer.print("+++ {s}", .{new_name});
    if (new_header) |h| try out.writer.print("\t{s}", .{h});
    try out.writer.writeByte('\n');

    // Group non-equal edit indices into hunks separated by > 2 * context equal lines.
    var i: usize = 0;
    var old_line: usize = 1;
    var new_line: usize = 1;

    // Precompute old/new 1-indexed line numbers at every edit index.
    var old_pos = try arena.alloc(usize, edits.len + 1);
    var new_pos = try arena.alloc(usize, edits.len + 1);
    for (edits, 0..) |e, idx| {
        old_pos[idx] = old_line;
        new_pos[idx] = new_line;
        switch (e.kind) {
            .equal => {
                old_line += 1;
                new_line += 1;
            },
            .delete => old_line += 1,
            .insert => new_line += 1,
        }
    }
    old_pos[edits.len] = old_line;
    new_pos[edits.len] = new_line;

    while (i < edits.len) {
        while (i < edits.len and edits[i].kind == .equal) : (i += 1) {}
        if (i >= edits.len) break;

        const hunk_start = if (i > context) i - context else 0;
        var hunk_end = i;
        while (hunk_end < edits.len) {
            // Advance through changes.
            while (hunk_end < edits.len and edits[hunk_end].kind != .equal) : (hunk_end += 1) {}
            // Check how many equal lines follow.
            var eq_end = hunk_end;
            while (eq_end < edits.len and edits[eq_end].kind == .equal) : (eq_end += 1) {}
            const eq_run = eq_end - hunk_end;
            if (eq_end < edits.len and eq_run <= context * 2) {
                hunk_end = eq_end;
            } else {
                hunk_end = @min(edits.len, hunk_end + context);
                break;
            }
        }

        const slice = edits[hunk_start..hunk_end];
        var old_count: usize = 0;
        var new_count: usize = 0;
        for (slice) |e| {
            switch (e.kind) {
                .equal => {
                    old_count += 1;
                    new_count += 1;
                },
                .delete => old_count += 1,
                .insert => new_count += 1,
            }
        }
        const o_start = if (old_count == 0 and old_pos[hunk_start] > 1) old_pos[hunk_start] - 1 else old_pos[hunk_start];
        const n_start = if (new_count == 0 and new_pos[hunk_start] > 1) new_pos[hunk_start] - 1 else new_pos[hunk_start];

        try out.writer.print("@@ -{d},{d} +{d},{d} @@\n", .{ o_start, old_count, n_start, new_count });
        for (slice) |e| {
            const prefix: u8 = switch (e.kind) {
                .equal => ' ',
                .delete => '-',
                .insert => '+',
            };
            try out.writer.writeByte(prefix);
            try out.writer.writeAll(e.line);
            try out.writer.writeByte('\n');
        }

        i = hunk_end;
    }

    return try out.toOwnedSlice();
}

fn splitLines(arena: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    if (text.len == 0) return &.{};
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        try lines.append(arena, line);
    }
    // Trim trailing empty element when text ends with '\n'.
    if (lines.items.len > 0 and lines.items[lines.items.len - 1].len == 0 and text[text.len - 1] == '\n') {
        _ = lines.pop();
    }
    return lines.toOwnedSlice(arena);
}

test "createUnifiedPatch produces standard unified diff hunks" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const old_md = "line1\nline2\nstatus: old\nline4\nline5\n";
    const new_md = "line1\nline2\nstatus: new\nline4\nextra\nline5\n";

    const patch = (try createUnifiedPatch(
        arena,
        "a/LEB-1/description.md",
        "b/LEB-1/description.md",
        old_md,
        new_md,
        "remote (live)",
        "local (cache)",
        3,
    )).?;

    try std.testing.expect(std.mem.find(u8, patch, "--- a/LEB-1/description.md\tremote (live)") != null);
    try std.testing.expect(std.mem.find(u8, patch, "+++ b/LEB-1/description.md\tlocal (cache)") != null);
    try std.testing.expect(std.mem.find(u8, patch, "-status: old") != null);
    try std.testing.expect(std.mem.find(u8, patch, "+status: new") != null);
    try std.testing.expect(std.mem.find(u8, patch, "+extra") != null);

    // Identical inputs return null.
    try std.testing.expect((try createUnifiedPatch(arena, "a", "b", old_md, old_md, null, null, 3)) == null);
}

test "diffLines and createUnifiedPatch handle 500-line document with 100 edits accurately" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    var old_buf: std.ArrayList(u8) = .empty;
    var new_buf: std.ArrayList(u8) = .empty;
    for (0..500) |i| {
        const orig = try std.fmt.allocPrint(arena, "line-{d:0>3}\n", .{i});
        try old_buf.appendSlice(arena, orig);
        if (i % 5 == 0) {
            if (i % 15 == 0) {
                // Delete every 15th line.
                continue;
            } else if (i % 15 == 5) {
                // Replace line.
                const repl = try std.fmt.allocPrint(arena, "line-{d:0>3}-edited\n", .{i});
                try new_buf.appendSlice(arena, repl);
            } else {
                // Keep and insert an extra line after.
                try new_buf.appendSlice(arena, orig);
                const ins = try std.fmt.allocPrint(arena, "inserted-after-{d:0>3}\n", .{i});
                try new_buf.appendSlice(arena, ins);
            }
        } else {
            try new_buf.appendSlice(arena, orig);
        }
    }

    const old_lines = try splitLines(arena, old_buf.items);
    const new_lines = try splitLines(arena, new_buf.items);
    const edits = try diffLines(arena, old_lines, new_lines);

    // Reconstruct both old and new sequences from the edit script to prove exactness.
    var recon_old: std.ArrayList([]const u8) = .empty;
    var recon_new: std.ArrayList([]const u8) = .empty;
    var non_equal: usize = 0;
    for (edits) |e| {
        switch (e.kind) {
            .equal => {
                try recon_old.append(arena, e.line);
                try recon_new.append(arena, e.line);
            },
            .delete => {
                try recon_old.append(arena, e.line);
                non_equal += 1;
            },
            .insert => {
                try recon_new.append(arena, e.line);
                non_equal += 1;
            },
        }
    }
    try std.testing.expectEqual(old_lines.len, recon_old.items.len);
    for (old_lines, recon_old.items) |a, b| try std.testing.expectEqualStrings(a, b);
    try std.testing.expectEqual(new_lines.len, recon_new.items.len);
    for (new_lines, recon_new.items) |a, b| try std.testing.expectEqualStrings(a, b);
    // 34 deletes + 33 replacements (66 ops) + 33 inserts = 133 edit ops.
    try std.testing.expectEqual(@as(usize, 133), non_equal);

    const patch = (try createUnifiedPatch(arena, "a/doc.md", "b/doc.md", old_buf.items, new_buf.items, null, null, 2)).?;
    try std.testing.expect(std.mem.find(u8, patch, "-line-000\n") != null);
    try std.testing.expect(std.mem.find(u8, patch, "+line-005-edited\n") != null);
    try std.testing.expect(std.mem.find(u8, patch, "+inserted-after-010\n") != null);
    try std.testing.expect(std.mem.find(u8, patch, "@@ ") != null);
}

test "diffLines falls back cleanly with bounded memory when edits exceed DEFAULT_MAX_D" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    // 300 completely divergent old lines vs 300 completely divergent new lines (600 edits > 512),
    // wrapped in shared prefix and suffix lines.
    var old_lines: std.ArrayList([]const u8) = .empty;
    var new_lines: std.ArrayList([]const u8) = .empty;

    try old_lines.append(arena, "shared-header-1");
    try old_lines.append(arena, "shared-header-2");
    try new_lines.append(arena, "shared-header-1");
    try new_lines.append(arena, "shared-header-2");

    for (0..300) |i| {
        try old_lines.append(arena, try std.fmt.allocPrint(arena, "old-only-{d}", .{i}));
        try new_lines.append(arena, try std.fmt.allocPrint(arena, "new-only-{d}", .{i}));
    }

    try old_lines.append(arena, "shared-footer-1");
    try new_lines.append(arena, "shared-footer-1");

    const edits = try diffLines(arena, old_lines.items, new_lines.items);

    var recon_old: std.ArrayList([]const u8) = .empty;
    var recon_new: std.ArrayList([]const u8) = .empty;
    var eq_count: usize = 0;
    var del_count: usize = 0;
    var ins_count: usize = 0;
    for (edits) |e| {
        switch (e.kind) {
            .equal => {
                try recon_old.append(arena, e.line);
                try recon_new.append(arena, e.line);
                eq_count += 1;
            },
            .delete => {
                try recon_old.append(arena, e.line);
                del_count += 1;
            },
            .insert => {
                try recon_new.append(arena, e.line);
                ins_count += 1;
            },
        }
    }

    try std.testing.expectEqual(@as(usize, 3), eq_count);
    try std.testing.expectEqual(@as(usize, 300), del_count);
    try std.testing.expectEqual(@as(usize, 300), ins_count);
    try std.testing.expectEqual(old_lines.items.len, recon_old.items.len);
    for (old_lines.items, recon_old.items) |a, b| try std.testing.expectEqualStrings(a, b);
    try std.testing.expectEqual(new_lines.items.len, recon_new.items.len);
    for (new_lines.items, recon_new.items) |a, b| try std.testing.expectEqualStrings(a, b);

    // Peak memory with i32 trace and DEFAULT_MAX_D=512 stays well below 2.5 MiB (was 16-32 MiB).
    try std.testing.expect(arena_impl.queryCapacity() < 3 * 1024 * 1024);
}
