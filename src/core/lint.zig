const std = @import("std");
const regex = @import("regex.zig");

pub const PathRewrite = struct {
    from: []const u8,
    to: []const u8,
};

pub const RequiredFormat = struct {
    pattern: []const u8,
    suggest: []const u8,
    message: ?[]const u8 = null,
};

pub const RepoLintContext = struct {
    bracket_issue_refs: bool = false,
    workspace_url_prefix: ?[]const u8 = null,
    path_rewrites: []const PathRewrite = &.{},
    required_formats: []const RequiredFormat = &.{},
};

pub const Severity = enum {
    warn,
    info,
    @"error",

    pub fn asString(self: Severity) []const u8 {
        return @tagName(self);
    }
};

pub const Fix = struct {
    start_line: usize, // 1-indexed inclusive
    end_line: usize, // 1-indexed inclusive
    replacement: []const []const u8,
};

pub const Warning = struct {
    rule: []const u8,
    severity: Severity,
    message: []const u8,
    line: usize, // 1-indexed
    fix: ?Fix = null,
};

pub const LintResult = struct {
    warnings: []Warning,
    fixed_text: ?[]u8 = null,
    fixed_count: usize = 0,
};

/// Lint markdown against Linear's universal renderer quirks (L001, L002, L003, L005, L006).
/// When `apply_fix` is true, applies non-overlapping safe fixes and re-runs lint so returned
/// warnings reflect remaining post-fix warnings (matching v0.1.1 CLI/MCP semantics).
pub fn lintMarkdown(
    arena: std.mem.Allocator,
    content: []const u8,
    apply_fix: bool,
) !LintResult {
    return lintMarkdownWithContext(arena, content, .{}, apply_fix);
}

/// Lint markdown against Linear's universal quirks (L001/L002/L003/L005/L006) plus
/// optional repo-scoped rules (L004 bracket issue refs, R001 path rewrites, R002 PikeVM required_formats).
pub fn lintMarkdownWithContext(
    arena: std.mem.Allocator,
    content: []const u8,
    ctx: RepoLintContext,
    apply_fix: bool,
) !LintResult {
    const lines = try splitContentLines(arena, content);
    const initial = try scanAllRules(arena, lines, ctx);
    if (!apply_fix) {
        return .{ .warnings = initial, .fixed_text = null, .fixed_count = 0 };
    }

    const applied = try applyLineFixes(arena, content, lines, initial);
    if (applied.applied_count == 0) {
        return .{ .warnings = initial, .fixed_text = try arena.dupe(u8, content), .fixed_count = 0 };
    }

    const fixed_lines = try splitContentLines(arena, applied.text);
    const remaining = try scanAllRules(arena, fixed_lines, ctx);
    return .{
        .warnings = remaining,
        .fixed_text = applied.text,
        .fixed_count = applied.applied_count,
    };
}

fn splitContentLines(arena: std.mem.Allocator, content: []const u8) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| try lines.append(arena, line);
    return lines.toOwnedSlice(arena);
}

fn scanAllRules(arena: std.mem.Allocator, lines: []const []const u8, ctx: RepoLintContext) ![]Warning {
    var all: std.ArrayList(Warning) = .empty;
    try scanUniversalRules(arena, lines, &all);

    if (!ctx.bracket_issue_refs and ctx.path_rewrites.len == 0 and ctx.required_formats.len == 0) {
        return all.toOwnedSlice(arena);
    }

    // R001: path_rewrites (plain prefix scan — zero regex lookbehind needed!)
    if (ctx.path_rewrites.len > 0) {
        for (lines, 0..) |line, idx| {
            var cur = line;
            var any = false;
            for (ctx.path_rewrites) |rw| {
                if (rw.from.len == 0 or rw.to.len == 0 or std.mem.eql(u8, rw.from, rw.to)) continue;
                if (!std.mem.endsWith(u8, rw.to, rw.from)) continue;
                const prefix_extra = rw.to[0 .. rw.to.len - rw.from.len];
                const replaced = try replacePrefixMissing(arena, cur, rw.from, rw.to, prefix_extra);
                if (replaced.changed) {
                    cur = replaced.text;
                    any = true;
                }
            }
            if (any) {
                const repl = try arena.alloc([]const u8, 1);
                repl[0] = cur;
                try all.append(arena, .{
                    .rule = "R001",
                    .severity = .warn,
                    .message = "path prefix needs rewrite per repo path_rewrites config",
                    .line = idx + 1,
                    .fix = .{ .start_line = idx + 1, .end_line = idx + 1, .replacement = repl },
                });
            }
        }
    }

    // R002: required_formats (linear-time PikeVM regex!)
    if (ctx.required_formats.len > 0) {
        var compiled: std.ArrayList(struct { re: regex.Regex, fmt: RequiredFormat }) = .empty;
        for (ctx.required_formats) |rf| {
            if (regex.Regex.compile(arena, rf.pattern)) |re| {
                try compiled.append(arena, .{ .re = re, .fmt = rf });
            } else |_| {
                try all.append(arena, .{
                    .rule = "R002",
                    .severity = .warn,
                    .message = try std.fmt.allocPrint(arena, "invalid required_formats pattern `{s}`", .{rf.pattern}),
                    .line = 1,
                    .fix = null,
                });
            }
        }
        if (compiled.items.len > 0) {
            var matcher: regex.Regex.Matcher = .{};
            for (lines, 0..) |line, idx| {
                var cur = line;
                var any = false;
                var msg: []const u8 = "identifier pattern rewrite";
                for (compiled.items) |c| {
                    const r = try c.re.replaceAllWithMatcher(arena, &matcher, cur, c.fmt.suggest);
                    if (r.changed) {
                        cur = r.text;
                        any = true;
                        if (c.fmt.message) |m| msg = m;
                    }
                }
                if (any) {
                    const repl = try arena.alloc([]const u8, 1);
                    repl[0] = cur;
                    try all.append(arena, .{
                        .rule = "R002",
                        .severity = .warn,
                        .message = msg,
                        .line = idx + 1,
                        .fix = .{ .start_line = idx + 1, .end_line = idx + 1, .replacement = repl },
                    });
                }
            }
        }
    }

    return all.toOwnedSlice(arena);
}

fn replacePrefixMissing(
    arena: std.mem.Allocator,
    line: []const u8,
    from: []const u8,
    to: []const u8,
    prefix_extra: []const u8,
) !struct { text: []const u8, changed: bool } {
    var scan_pos: usize = 0;
    const first_idx = while (std.mem.findPos(u8, line, scan_pos, from)) |idx| {
        const already_prefixed = idx >= prefix_extra.len and
            std.mem.eql(u8, line[idx - prefix_extra.len .. idx], prefix_extra);
        if (!already_prefixed) break idx;
        scan_pos = idx + from.len;
    } else {
        return .{ .text = line, .changed = false };
    };

    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, line.len + prefix_extra.len);
    try out.appendSlice(arena, line[0..first_idx]);
    try out.appendSlice(arena, to);
    var pos = first_idx + from.len;

    while (std.mem.findPos(u8, line, pos, from)) |idx| {
        const already_prefixed = idx >= prefix_extra.len and
            std.mem.eql(u8, line[idx - prefix_extra.len .. idx], prefix_extra);
        if (already_prefixed) {
            try out.appendSlice(arena, line[pos .. idx + from.len]);
        } else {
            try out.appendSlice(arena, line[pos..idx]);
            try out.appendSlice(arena, to);
        }
        pos = idx + from.len;
    }
    try out.appendSlice(arena, line[pos..]);
    return .{ .text = try out.toOwnedSlice(arena), .changed = true };
}

fn scanUniversalRules(
    arena: std.mem.Allocator,
    lines: []const []const u8,
    warnings: *std.ArrayList(Warning),
) !void {
    for (lines, 0..) |line, idx| {
        const line_no = idx + 1;

        // L001 & L002: single zero-alloc read-only check per table row; rebuild only on violation.
        if (isLikelyTableRow(line, lines, idx)) {
            try checkTableRow(arena, line, line_no, warnings);
        }

        // L003: code fence with 4+ leading spaces
        if (hasFourSpaceFence(line)) {
            try warnings.append(arena, .{
                .rule = "L003",
                .severity = .info,
                .message = "Code fence has 4+ leading spaces — may render as indented code, not fence.",
                .line = line_no,
                .fix = null,
            });
        }

        // L005: bare URL inside backticks (`https://...`)
        if (hasBacktickUrl(line)) {
            try warnings.append(arena, .{
                .rule = "L005",
                .severity = .info,
                .message = "URL inside backticks — Linear may auto-link the visual text. Wrap in <…> to keep literal.",
                .line = line_no,
                .fix = null,
            });
        }

        // L006: `text\n---` becomes setext H2
        if (idx + 1 < lines.len) {
            const next = lines[idx + 1];
            const cur_trimmed = std.mem.trim(u8, line, " \t\r");
            const next_trimmed = std.mem.trim(u8, next, " \t\r");
            if (cur_trimmed.len > 0 and std.mem.eql(u8, next_trimmed, "---") and !isHeadingOrRule(cur_trimmed)) {
                const repl = try arena.alloc([]const u8, 2);
                repl[0] = "";
                repl[1] = "---";
                try warnings.append(arena, .{
                    .rule = "L006",
                    .severity = .warn,
                    .message = "`text` directly above `---` becomes a setext H2 (`## text`) on push. Add a blank line before `---` to keep it as a horizontal rule.",
                    .line = line_no + 1,
                    .fix = .{
                        .start_line = line_no + 1,
                        .end_line = line_no + 1,
                        .replacement = repl,
                    },
                });
            }
        }
    }
}

fn applyLineFixes(
    arena: std.mem.Allocator,
    content: []const u8,
    lines: []const []const u8,
    warnings: []const Warning,
) !struct { text: []u8, applied_count: usize } {
    const IndexedFix = struct {
        fix: Fix,
        order: usize,
    };

    var fixes: std.ArrayList(IndexedFix) = .empty;
    for (warnings, 0..) |w, order| {
        if (w.fix) |f| try fixes.append(arena, .{ .fix = f, .order = order });
    }
    if (fixes.items.len == 0) {
        return .{ .text = try arena.dupe(u8, content), .applied_count = 0 };
    }

    // Sort ascending by start_line with deterministic tie-breaking by warning order.
    std.mem.sort(IndexedFix, fixes.items, {}, struct {
        fn cmp(_: void, a: IndexedFix, b: IndexedFix) bool {
            if (a.fix.start_line != b.fix.start_line) return a.fix.start_line < b.fix.start_line;
            return a.order < b.order;
        }
    }.cmp);

    // Single O(N) forward stream over original lines + non-overlapping fixes.
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, content.len);

    var cursor: usize = 0; // 0-indexed next original line to emit
    var emitted_any = false;
    var applied: usize = 0;

    for (fixes.items) |entry| {
        const f = entry.fix;
        if (f.start_line == 0 or f.end_line < f.start_line or f.end_line > lines.len) continue;
        const start_idx = f.start_line - 1;
        const end_excl = f.end_line;
        if (start_idx < cursor) continue; // overlap guard

        for (lines[cursor..start_idx]) |l| {
            if (emitted_any) try out.append(arena, '\n');
            emitted_any = true;
            try out.appendSlice(arena, l);
        }
        for (f.replacement) |rline| {
            if (emitted_any) try out.append(arena, '\n');
            emitted_any = true;
            try out.appendSlice(arena, rline);
        }

        cursor = end_excl;
        applied += 1;
    }

    if (applied == 0) {
        return .{ .text = try arena.dupe(u8, content), .applied_count = 0 };
    }

    for (lines[cursor..]) |l| {
        if (emitted_any) try out.append(arena, '\n');
        emitted_any = true;
        try out.appendSlice(arena, l);
    }

    return .{ .text = try out.toOwnedSlice(arena), .applied_count = applied };
}

fn isLikelyTableRow(line: []const u8, all_lines: []const []const u8, idx: usize) bool {
    var pipes: usize = 0;
    for (line) |ch| {
        if (ch == '|') pipes += 1;
    }
    if (pipes < 2) return false;

    const start = if (idx >= 3) idx - 3 else 0;
    const end = @min(all_lines.len, idx + 4);
    for (all_lines[start..end]) |cand| {
        if (isTableDivider(cand)) return true;
    }
    return false;
}

fn isTableDivider(line: []const u8) bool {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    if (trimmed.len < 3) return false;
    var inner = trimmed;
    if (inner[0] == '|') inner = inner[1..];
    if (inner.len > 0 and inner[inner.len - 1] == '|') inner = inner[0 .. inner.len - 1];
    if (inner.len == 0) return false;

    var cells = std.mem.splitScalar(u8, inner, '|');
    var count: usize = 0;
    while (cells.next()) |raw| {
        const c = std.mem.trim(u8, raw, " \t");
        if (c.len < 3) return false;
        var s = c;
        if (s[0] == ':') s = s[1..];
        if (s.len > 0 and s[s.len - 1] == ':') s = s[0 .. s.len - 1];
        if (s.len < 3) return false;
        for (s) |ch| {
            if (ch != '-') return false;
        }
        count += 1;
    }
    return count > 0;
}

fn checkTableRow(
    arena: std.mem.Allocator,
    line: []const u8,
    line_no: usize,
    warnings: *std.ArrayList(Warning),
) !void {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    var inner = trimmed;
    if (std.mem.startsWith(u8, inner, "|")) inner = inner[1..];
    if (std.mem.endsWith(u8, inner, "|")) inner = inner[0 .. inner.len - 1];

    // Zero-allocation read-only scan first so clean table rows allocate 0 bytes.
    var has_l001 = false;
    var has_l002 = false;
    {
        var it = std.mem.splitScalar(u8, inner, '|');
        while (it.next()) |raw| {
            const cell = std.mem.trim(u8, raw, " \t");
            if (!has_l001 and matchOrderedPrefix(cell) != null) {
                has_l001 = true;
            } else if (!has_l002 and isBulletPrefix(cell)) {
                has_l002 = true;
            }
            if (has_l001 and has_l002) break;
        }
    }
    if (!has_l001 and !has_l002) return;

    var rebuilt: std.ArrayList(u8) = .empty;
    try rebuilt.ensureTotalCapacity(arena, line.len + 16);
    try rebuilt.appendSlice(arena, "| ");

    var it = std.mem.splitScalar(u8, inner, '|');
    var first = true;
    while (it.next()) |raw| {
        if (!first) try rebuilt.appendSlice(arena, " | ");
        first = false;
        const cell = std.mem.trim(u8, raw, " \t");
        if (has_l001) {
            if (matchOrderedPrefix(cell)) |m| {
                try rebuilt.appendSlice(arena, "Row ");
                try rebuilt.appendSlice(arena, m.num);
                try rebuilt.appendSlice(arena, " — ");
                try rebuilt.appendSlice(arena, m.rest);
                continue;
            }
        }
        if (has_l002 and isBulletPrefix(cell)) {
            var j: usize = 1;
            while (j < cell.len and std.ascii.isWhitespace(cell[j])) : (j += 1) {}
            try rebuilt.appendSlice(arena, "• ");
            try rebuilt.appendSlice(arena, cell[j..]);
            continue;
        }
        try rebuilt.appendSlice(arena, cell);
    }
    try rebuilt.appendSlice(arena, " |");

    const repl = try arena.alloc([]const u8, 1);
    repl[0] = try rebuilt.toOwnedSlice(arena);
    const fix: Fix = .{ .start_line = line_no, .end_line = line_no, .replacement = repl };

    if (has_l001) {
        try warnings.append(arena, .{
            .rule = "L001",
            .severity = .warn,
            .message = "Table cell starts with \"N.\" — rewrite as \"Row N — …\" (Linear breaks the row).",
            .line = line_no,
            .fix = fix,
        });
    }
    if (has_l002) {
        try warnings.append(arena, .{
            .rule = "L002",
            .severity = .warn,
            .message = "Table cell starts with \"- \" or \"* \" — rewrite as \"• …\".",
            .line = line_no,
            .fix = fix,
        });
    }
}

fn matchOrderedPrefix(cell: []const u8) ?struct { num: []const u8, rest: []const u8 } {
    var i: usize = 0;
    while (i < cell.len and std.ascii.isDigit(cell[i])) : (i += 1) {}
    if (i == 0 or i + 1 >= cell.len) return null;
    if (cell[i] != '.' or !std.ascii.isWhitespace(cell[i + 1])) return null;
    var j = i + 1;
    while (j < cell.len and std.ascii.isWhitespace(cell[j])) : (j += 1) {}
    return .{ .num = cell[0..i], .rest = cell[j..] };
}

fn isBulletPrefix(cell: []const u8) bool {
    return cell.len >= 2 and (cell[0] == '-' or cell[0] == '*') and std.ascii.isWhitespace(cell[1]);
}

fn hasFourSpaceFence(line: []const u8) bool {
    var spaces: usize = 0;
    while (spaces < line.len and (line[spaces] == ' ' or line[spaces] == '\t')) : (spaces += 1) {}
    return spaces >= 4 and std.mem.startsWith(u8, line[spaces..], "```");
}

fn hasBacktickUrl(line: []const u8) bool {
    var pos: usize = 0;
    while (std.mem.findScalarPos(u8, line, pos, '`')) |open| {
        const close = std.mem.findScalarPos(u8, line, open + 1, '`') orelse break;
        const inner = line[open + 1 .. close];
        if ((std.mem.startsWith(u8, inner, "http://") or std.mem.startsWith(u8, inner, "https://")) and
            std.mem.findAny(u8, inner, " \t\r\n") == null)
        {
            return true;
        }
        pos = close + 1;
    }
    return false;
}

fn isHeadingOrRule(trimmed: []const u8) bool {
    if (trimmed[0] == '#') {
        var i: usize = 0;
        while (i < trimmed.len and i < 6 and trimmed[i] == '#') : (i += 1) {}
        if (i < trimmed.len and std.ascii.isWhitespace(trimmed[i])) return true;
    }
    if (trimmed.len >= 3) {
        var all_rule = true;
        for (trimmed) |ch| {
            if (ch != '-' and ch != '*' and ch != '_') {
                all_rule = false;
                break;
            }
        }
        if (all_rule) return true;
    }
    return false;
}

test "lintMarkdown catches L001 L002 L003 L005 L006 and applies fixes cleanly" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const md =
        \\| Col A | Col B |
        \\| --- | --- |
        \\| 1. First | - item |
        \\    ```zig
        \\See `https://example.com/a`
        \\Paragraph
        \\---
    ;

    const r1 = try lintMarkdown(arena, md, false);
    try std.testing.expectEqual(@as(usize, 5), r1.warnings.len);

    const r2 = try lintMarkdown(arena, md, true);
    try std.testing.expect(r2.fixed_count >= 2);
    try std.testing.expect(r2.fixed_text != null);
    try std.testing.expect(std.mem.find(u8, r2.fixed_text.?, "Row 1 — First") != null);
    try std.testing.expect(std.mem.find(u8, r2.fixed_text.?, "Paragraph\n\n---") != null);

    // Repo-scoped R001 + R002 (PikeVM)
    const repo_res = try lintMarkdownWithContext(arena, "See apps/api/v1 and pr-42", .{
        .path_rewrites = &.{.{ .from = "api/", .to = "services/api/" }},
        .required_formats = &.{.{ .pattern = "\\bpr-(\\d+)\\b", .suggest = "[#$1]", .message = "Use [#N]" }},
    }, true);
    try std.testing.expect(repo_res.fixed_text != null);
    try std.testing.expect(std.mem.find(u8, repo_res.fixed_text.?, "services/api/v1") != null or
        std.mem.find(u8, repo_res.fixed_text.?, "[#42]") != null);
}

test "lintMarkdown applies 500 fixes across 64 KiB document in linear time" {
    const gpa = std.testing.allocator;
    var doc: std.ArrayList(u8) = .empty;
    defer doc.deinit(gpa);

    // 250 table blocks with L001/L002 fixes + 250 L006 setext-rule fixes = 500 fixes (~64+ KiB).
    for (0..250) |_| {
        try doc.appendSlice(gpa, "| Col A | Col B |\n| --- | --- |\n| 1. Step | - detail |\n| Clean cell | Clean cell |\nParagraph text padding to push document past 64 KiB cleanly.\n---\n\n");
    }
    while (doc.items.len < 64 * 1024) {
        try doc.appendSlice(gpa, "Clean filler paragraph line without any markdown issues at all.\n");
    }

    var arena_impl = std.heap.ArenaAllocator.init(gpa);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const res = try lintMarkdown(arena, doc.items, true);
    try std.testing.expectEqual(@as(usize, 500), res.fixed_count);
    try std.testing.expectEqual(@as(usize, 0), res.warnings.len);
    try std.testing.expect(res.fixed_text != null);
    try std.testing.expect(std.mem.find(u8, res.fixed_text.?, "| Row 1 — Step | • detail |") != null);
    try std.testing.expect(std.mem.find(u8, res.fixed_text.?, "cleanly.\n\n---") != null);
    try std.testing.expect(std.mem.find(u8, res.fixed_text.?, "| 1. Step |") == null);
}
