const std = @import("std");

pub const MAX_DEPTH: u16 = 64;

pub const ParseError = error{
    InvalidYaml,
    UnsupportedSyntax,
    MaxDepthExceeded,
    OutOfMemory,
};

pub const FrontmatterSplit = struct {
    frontmatter: std.json.Value,
    body: []const u8,
};

/// Split `---\n<yaml>\n---\n<body>` frontmatter markdown (handles UTF-8 BOM and CRLF,
/// stripping one conventional blank line after closing `---` for exact planParse.ts parity).
pub fn splitFrontmatter(arena: std.mem.Allocator, raw: []const u8) ParseError!FrontmatterSplit {
    var s = raw;
    if (std.mem.startsWith(u8, s, "\xef\xbb\xbf")) s = s[3..];

    const first_nl = std.mem.findScalar(u8, s, '\n') orelse return error.InvalidYaml;
    const first_line = std.mem.trimEnd(u8, s[0..first_nl], "\r");
    if (!std.mem.eql(u8, first_line, "---")) return error.InvalidYaml;

    const rest = s[first_nl + 1 ..];
    var pos: usize = 0;
    while (pos <= rest.len) {
        const nl = std.mem.findScalarPos(u8, rest, pos, '\n') orelse rest.len;
        const line = std.mem.trimEnd(u8, rest[pos..nl], "\r");
        if (std.mem.eql(u8, line, "---")) {
            const yaml_block = rest[0..pos];
            var body = if (nl < rest.len) rest[nl + 1 ..] else "";
            if (std.mem.startsWith(u8, body, "\r\n")) {
                body = body[2..];
            } else if (std.mem.startsWith(u8, body, "\n")) {
                body = body[1..];
            }
            const fm = if (std.mem.trim(u8, yaml_block, " \t\r\n").len == 0)
                std.json.Value{ .object = .empty }
            else
                try parse(arena, yaml_block);
            if (fm != .object) return error.InvalidYaml;
            return .{ .frontmatter = fm, .body = body };
        }
        if (nl >= rest.len) break;
        pos = nl + 1;
    }
    return error.InvalidYaml;
}

/// Strict YAML subset parser returning `std.json.Value`:
/// Supports block mappings, block sequences (`- `), flow sequences (`[a, b]`),
/// flow mappings (`{k: v}`), single/double quoted strings, block scalars (`|` / `>`),
/// comments (`#`), booleans, ints, strings, and nulls. Rejects anchors/aliases (`&`/`*`).
pub fn parse(arena: std.mem.Allocator, input: []const u8) ParseError!std.json.Value {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, input, '\n');
    while (it.next()) |raw| {
        try lines.append(arena, std.mem.trimEnd(u8, raw, "\r"));
    }

    var p = Parser{ .arena = arena, .lines = lines.items, .idx = 0 };
    p.skipIgnorable();
    if (p.idx >= p.lines.len) return .{ .object = .empty };
    const indent = countIndent(p.lines[p.idx]);
    return p.parseBlock(indent, 0);
}

const Parser = struct {
    arena: std.mem.Allocator,
    lines: []const []const u8,
    idx: usize,

    fn skipIgnorable(self: *Parser) void {
        while (self.idx < self.lines.len) : (self.idx += 1) {
            const trimmed = std.mem.trim(u8, self.lines[self.idx], " \t");
            if (trimmed.len == 0 or trimmed[0] == '#') continue;
            break;
        }
        std.debug.assert(self.idx <= self.lines.len);
    }

    fn parseBlock(self: *Parser, min_indent: usize, depth: u16) ParseError!std.json.Value {
        if (depth >= MAX_DEPTH) return error.MaxDepthExceeded;
        std.debug.assert(depth < MAX_DEPTH);

        self.skipIgnorable();
        if (self.idx >= self.lines.len) return .null;
        std.debug.assert(self.idx < self.lines.len);
        const line = self.lines[self.idx];
        const indent = countIndent(line);
        std.debug.assert(indent <= line.len);
        if (indent < min_indent) return .null;
        const content = line[indent..];

        if (content.len > 0 and (content[0] == '[' or content[0] == '{')) {
            self.idx += 1;
            return parseFlowValue(self.arena, stripInlineComment(content), depth);
        }
        if (std.mem.startsWith(u8, content, "- ") or std.mem.eql(u8, std.mem.trimEnd(u8, content, " \t"), "-")) {
            return self.parseSequence(indent, depth);
        }
        return self.parseMapping(indent, depth);
    }

    fn parseSequence(self: *Parser, seq_indent: usize, depth: u16) ParseError!std.json.Value {
        if (depth >= MAX_DEPTH) return error.MaxDepthExceeded;
        std.debug.assert(depth < MAX_DEPTH);

        var arr = std.json.Array.init(self.arena);
        while (true) {
            self.skipIgnorable();
            if (self.idx >= self.lines.len) break;
            std.debug.assert(self.idx < self.lines.len);
            const line = self.lines[self.idx];
            const indent = countIndent(line);
            std.debug.assert(indent <= line.len);
            if (indent < seq_indent) break;
            if (indent != seq_indent) return error.InvalidYaml;

            const content = line[indent..];
            if (!std.mem.startsWith(u8, content, "- ") and !std.mem.eql(u8, std.mem.trimEnd(u8, content, " \t"), "-")) {
                break;
            }
            const rest = if (content.len >= 2) std.mem.trim(u8, content[2..], " \t") else "";
            self.idx += 1;

            if (rest.len == 0 or rest[0] == '#') {
                const nested = try self.parseBlock(seq_indent + 1, depth + 1);
                try arr.append(nested);
            } else if (rest[0] == '{' or rest[0] == '[') {
                try arr.append(try parseFlowValue(self.arena, stripInlineComment(rest), depth + 1));
            } else if (findKeyColon(rest) != null) {
                // Inline map item inside sequence (`- from: a\n  to: b`)
                const item_indent = seq_indent + 2;
                var map: std.json.ObjectMap = .empty;
                try self.insertKeyValue(&map, rest, item_indent, depth + 1);
                while (true) {
                    self.skipIgnorable();
                    if (self.idx >= self.lines.len) break;
                    const nl = self.lines[self.idx];
                    const ni = countIndent(nl);
                    std.debug.assert(ni <= nl.len);
                    if (ni < item_indent) break;
                    if (ni != item_indent) return error.InvalidYaml;
                    const nc = nl[ni..];
                    if (std.mem.startsWith(u8, nc, "- ")) break;
                    self.idx += 1;
                    try self.insertKeyValue(&map, nc, item_indent, depth + 1);
                }
                try arr.append(.{ .object = map });
            } else {
                try arr.append(try parseScalar(self.arena, stripInlineComment(rest)));
            }
        }
        return .{ .array = arr };
    }

    fn parseMapping(self: *Parser, map_indent: usize, depth: u16) ParseError!std.json.Value {
        if (depth >= MAX_DEPTH) return error.MaxDepthExceeded;
        std.debug.assert(depth < MAX_DEPTH);

        var map: std.json.ObjectMap = .empty;
        while (true) {
            self.skipIgnorable();
            if (self.idx >= self.lines.len) break;
            std.debug.assert(self.idx < self.lines.len);
            const line = self.lines[self.idx];
            const indent = countIndent(line);
            std.debug.assert(indent <= line.len);
            if (indent < map_indent) break;
            if (indent != map_indent) return error.InvalidYaml;

            const content = line[indent..];
            if (std.mem.startsWith(u8, content, "- ")) break;
            self.idx += 1;
            try self.insertKeyValue(&map, content, map_indent, depth);
        }
        return .{ .object = map };
    }

    fn insertKeyValue(self: *Parser, map: *std.json.ObjectMap, line: []const u8, cur_indent: usize, depth: u16) ParseError!void {
        if (depth >= MAX_DEPTH) return error.MaxDepthExceeded;
        std.debug.assert(depth < MAX_DEPTH);

        const colon = findKeyColon(line) orelse return error.InvalidYaml;
        std.debug.assert(colon < line.len);
        const raw_key = std.mem.trim(u8, line[0..colon], " \t");
        if (raw_key.len == 0) return error.InvalidYaml;
        const key = try unquoteKey(self.arena, raw_key);
        const val_raw = std.mem.trim(u8, line[colon + 1 ..], " \t");

        if (val_raw.len == 0 or val_raw[0] == '#') {
            self.skipIgnorable();
            if (self.idx < self.lines.len) {
                const ni = countIndent(self.lines[self.idx]);
                std.debug.assert(ni <= self.lines[self.idx].len);
                const nc = self.lines[self.idx][ni..];
                if (ni > cur_indent or (ni == cur_indent and std.mem.startsWith(u8, nc, "- "))) {
                    const child = try self.parseBlock(ni, depth + 1);
                    try map.put(self.arena, key, child);
                    return;
                }
            }
            try map.put(self.arena, key, .null);
            return;
        }

        if (std.mem.eql(u8, val_raw, "|") or std.mem.eql(u8, val_raw, "|-") or
            std.mem.eql(u8, val_raw, ">") or std.mem.eql(u8, val_raw, ">-"))
        {
            const folded = val_raw[0] == '>';
            const chomp_strip = val_raw.len == 2 and val_raw[1] == '-';
            const block = try self.parseBlockScalar(cur_indent, folded, chomp_strip);
            try map.put(self.arena, key, .{ .string = block });
            return;
        }

        const clean = stripInlineComment(val_raw);
        if (clean.len > 0 and (clean[0] == '&' or clean[0] == '*')) return error.UnsupportedSyntax;
        const val = if (clean.len > 0 and (clean[0] == '[' or clean[0] == '{'))
            try parseFlowValue(self.arena, clean, depth + 1)
        else
            try parseScalar(self.arena, clean);
        try map.put(self.arena, key, val);
    }

    fn parseBlockScalar(self: *Parser, parent_indent: usize, folded: bool, strip_trailing_nl: bool) ParseError![]u8 {
        var out: std.ArrayList(u8) = .empty;
        var block_indent: ?usize = null;
        while (self.idx < self.lines.len) {
            const line = self.lines[self.idx];
            const trimmed = std.mem.trim(u8, line, " \t");
            if (trimmed.len == 0) {
                if (block_indent != null) try out.append(self.arena, '\n');
                self.idx += 1;
                continue;
            }
            const ind = countIndent(line);
            if (ind <= parent_indent) break;
            if (block_indent == null) block_indent = ind;
            const cut = @min(line.len, block_indent.?);
            if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') {
                try out.append(self.arena, if (folded) ' ' else '\n');
            }
            try out.appendSlice(self.arena, line[cut..]);
            self.idx += 1;
        }
        if (!strip_trailing_nl and out.items.len > 0) try out.append(self.arena, '\n');
        return out.toOwnedSlice(self.arena);
    }
};

fn parseFlowValue(arena: std.mem.Allocator, raw: []const u8, depth: u16) ParseError!std.json.Value {
    if (depth >= MAX_DEPTH) return error.MaxDepthExceeded;
    std.debug.assert(depth < MAX_DEPTH);

    const s = std.mem.trim(u8, raw, " \t");
    if (s.len < 2) return error.InvalidYaml;

    if (s[0] == '[') {
        if (s[s.len - 1] != ']') return error.InvalidYaml;
        var arr = std.json.Array.init(arena);
        const inner = std.mem.trim(u8, s[1 .. s.len - 1], " \t");
        if (inner.len == 0) return .{ .array = arr };
        const parts = try splitTopLevel(arena, inner, ',', depth);
        for (parts) |part| {
            const p = std.mem.trim(u8, part, " \t");
            if (p.len == 0) continue;
            const v = if (p[0] == '[' or p[0] == '{') try parseFlowValue(arena, p, depth + 1) else try parseScalar(arena, p);
            try arr.append(v);
        }
        return .{ .array = arr };
    }

    if (s[0] == '{') {
        if (s[s.len - 1] != '}') return error.InvalidYaml;
        var map: std.json.ObjectMap = .empty;
        const inner = std.mem.trim(u8, s[1 .. s.len - 1], " \t");
        if (inner.len == 0) return .{ .object = map };
        const parts = try splitTopLevel(arena, inner, ',', depth);
        for (parts) |part| {
            const p = std.mem.trim(u8, part, " \t");
            if (p.len == 0) continue;
            const colon = findKeyColon(p) orelse return error.InvalidYaml;
            std.debug.assert(colon < p.len);
            const key = try unquoteKey(arena, std.mem.trim(u8, p[0..colon], " \t"));
            const vr = std.mem.trim(u8, p[colon + 1 ..], " \t");
            const v = if (vr.len > 0 and (vr[0] == '[' or vr[0] == '{'))
                try parseFlowValue(arena, vr, depth + 1)
            else
                try parseScalar(arena, vr);
            try map.put(arena, key, v);
        }
        return .{ .object = map };
    }

    return error.InvalidYaml;
}

fn splitTopLevel(arena: std.mem.Allocator, s: []const u8, delim: u8, base_depth: u16) ParseError![]const []const u8 {
    std.debug.assert(base_depth < MAX_DEPTH);
    var parts: std.ArrayList([]const u8) = .empty;
    var local_depth: usize = 0;
    var in_single = false;
    var in_double = false;
    var start: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const ch = s[i];
        if (in_double) {
            if (ch == '\\') {
                i += 1;
                continue;
            }
            if (ch == '"') in_double = false;
            continue;
        }
        if (in_single) {
            if (ch == '\'') in_single = false;
            continue;
        }
        if (ch == '"') {
            in_double = true;
        } else if (ch == '\'') {
            in_single = true;
        } else if (ch == '[' or ch == '{') {
            local_depth += 1;
            if (@as(usize, base_depth) + local_depth >= MAX_DEPTH) return error.MaxDepthExceeded;
        } else if (ch == ']' or ch == '}') {
            if (local_depth > 0) local_depth -= 1;
        } else if (ch == delim and local_depth == 0) {
            std.debug.assert(start <= i);
            try parts.append(arena, s[start..i]);
            start = i + 1;
        }
    }
    std.debug.assert(start <= s.len);
    try parts.append(arena, s[start..]);
    return parts.toOwnedSlice(arena);
}

fn parseScalar(arena: std.mem.Allocator, raw: []const u8) ParseError!std.json.Value {
    const s = std.mem.trim(u8, raw, " \t");
    if (s.len == 0 or std.mem.eql(u8, s, "null") or std.mem.eql(u8, s, "~")) return .null;
    if (std.mem.eql(u8, s, "true")) return .{ .bool = true };
    if (std.mem.eql(u8, s, "false")) return .{ .bool = false };

    if (s[0] == '"' and s.len >= 2 and s[s.len - 1] == '"') {
        const unesc = try unescapeDoubleQuoted(arena, s[1 .. s.len - 1]);
        return .{ .string = unesc };
    }
    if (s[0] == '\'' and s.len >= 2 and s[s.len - 1] == '\'') {
        // YAML single-quoted string: '' escapes a literal '.
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 1;
        while (i + 1 < s.len) {
            if (s[i] == '\'' and i + 2 < s.len and s[i + 1] == '\'') {
                try out.append(arena, '\'');
                i += 2;
            } else {
                try out.append(arena, s[i]);
                i += 1;
            }
        }
        return .{ .string = try out.toOwnedSlice(arena) };
    }

    if (std.fmt.parseInt(i64, s, 10)) |n| return .{ .integer = n } else |_| {}

    return .{ .string = try arena.dupe(u8, s) };
}

fn unescapeDoubleQuoted(arena: std.mem.Allocator, inner: []const u8) ParseError![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, inner.len);
    var i: usize = 0;
    while (i < inner.len) {
        const ch = inner[i];
        if (ch == '"' or ch < 0x20) return error.InvalidYaml;
        if (ch != '\\') {
            try out.append(arena, ch);
            i += 1;
            continue;
        }
        i += 1;
        if (i >= inner.len) return error.InvalidYaml;
        const esc = inner[i];
        i += 1;
        switch (esc) {
            '"' => try out.append(arena, '"'),
            '\\' => try out.append(arena, '\\'),
            '/' => try out.append(arena, '/'),
            'b' => try out.append(arena, 0x08),
            'f' => try out.append(arena, 0x0c),
            'n' => try out.append(arena, '\n'),
            'r' => try out.append(arena, '\r'),
            't' => try out.append(arena, '\t'),
            '0' => try out.append(arena, 0),
            'u' => {
                if (i + 4 > inner.len) return error.InvalidYaml;
                const hi = parseHex4(inner[i .. i + 4]) orelse return error.InvalidYaml;
                i += 4;
                var cp: u21 = hi;
                if (hi >= 0xD800 and hi <= 0xDBFF) {
                    if (i + 6 > inner.len or inner[i] != '\\' or inner[i + 1] != 'u') return error.InvalidYaml;
                    const lo = parseHex4(inner[i + 2 .. i + 6]) orelse return error.InvalidYaml;
                    if (lo < 0xDC00 or lo > 0xDFFF) return error.InvalidYaml;
                    i += 6;
                    cp = 0x10000 + ((@as(u21, hi - 0xD800) << 10) | @as(u21, lo - 0xDC00));
                } else if (hi >= 0xDC00 and hi <= 0xDFFF) {
                    return error.InvalidYaml;
                }
                var utf8_buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &utf8_buf) catch return error.InvalidYaml;
                try out.appendSlice(arena, utf8_buf[0..n]);
            },
            else => return error.InvalidYaml,
        }
    }
    return out.toOwnedSlice(arena);
}

fn parseHex4(s: []const u8) ?u16 {
    if (s.len != 4) return null;
    var val: u16 = 0;
    for (s) |ch| {
        const digit: u16 = switch (ch) {
            '0'...'9' => ch - '0',
            'a'...'f' => ch - 'a' + 10,
            'A'...'F' => ch - 'A' + 10,
            else => return null,
        };
        val = (val << 4) | digit;
    }
    return val;
}

fn unquoteKey(arena: std.mem.Allocator, raw: []const u8) ParseError![]const u8 {
    if (raw.len >= 2 and ((raw[0] == '"' and raw[raw.len - 1] == '"') or (raw[0] == '\'' and raw[raw.len - 1] == '\''))) {
        const v = try parseScalar(arena, raw);
        return v.string;
    }
    return arena.dupe(u8, raw);
}

fn countIndent(line: []const u8) usize {
    var i: usize = 0;
    while (i < line.len and line[i] == ' ') : (i += 1) {}
    return i;
}

fn findKeyColon(line: []const u8) ?usize {
    var in_single = false;
    var in_double = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const ch = line[i];
        if (in_double) {
            if (ch == '\\') {
                i += 1;
                continue;
            }
            if (ch == '"') in_double = false;
            continue;
        }
        if (in_single) {
            if (ch == '\'') in_single = false;
            continue;
        }
        if (ch == '"') {
            in_double = true;
        } else if (ch == '\'') {
            in_single = true;
        } else if (ch == ':' and (i + 1 == line.len or line[i + 1] == ' ' or line[i + 1] == '\t')) {
            return i;
        }
    }
    return null;
}

fn stripInlineComment(s: []const u8) []const u8 {
    var in_single = false;
    var in_double = false;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const ch = s[i];
        if (in_double) {
            if (ch == '\\') {
                i += 1;
                continue;
            }
            if (ch == '"') in_double = false;
            continue;
        }
        if (in_single) {
            if (ch == '\'') in_single = false;
            continue;
        }
        if (ch == '"') {
            in_double = true;
        } else if (ch == '\'') {
            in_single = true;
        } else if (ch == '#' and (i == 0 or s[i - 1] == ' ' or s[i - 1] == '\t')) {
            return std.mem.trimEnd(u8, s[0..i], " \t");
        }
    }
    return std.mem.trimEnd(u8, s, " \t");
}

/// Surgical comment-preserving patcher for `~/.lebop/config.yaml`:
/// Sets `workspace_team_defaults.<workspace_slug>: <team_key>` without disturbing any
/// user comments, blank lines, or other top-level sections!
pub fn patchWorkspaceDefaultTeam(
    arena: std.mem.Allocator,
    existing_yaml: []const u8,
    workspace_slug: []const u8,
    team_key: []const u8,
) ![]u8 {
    if (std.mem.trim(u8, existing_yaml, " \t\r\n").len == 0) {
        return std.fmt.allocPrint(arena, "workspace_team_defaults:\n  {s}: {s}\n", .{ workspace_slug, team_key });
    }

    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, existing_yaml, '\n');
    while (it.next()) |raw| try lines.append(arena, std.mem.trimEnd(u8, raw, "\r"));
    const had_trailing_nl = existing_yaml[existing_yaml.len - 1] == '\n';
    if (had_trailing_nl and lines.items.len > 0 and lines.items[lines.items.len - 1].len == 0) {
        _ = lines.pop();
    }

    var section_idx: ?usize = null;
    for (lines.items, 0..) |l, idx| {
        if (countIndent(l) == 0 and std.mem.startsWith(u8, l, "workspace_team_defaults:")) {
            section_idx = idx;
            break;
        }
    }

    const new_entry = try std.fmt.allocPrint(arena, "  {s}: {s}", .{ workspace_slug, team_key });

    if (section_idx) |sidx| {
        var insert_at = sidx + 1;
        var replaced = false;
        var j = sidx + 1;
        while (j < lines.items.len) : (j += 1) {
            const l = lines.items[j];
            const trimmed = std.mem.trim(u8, l, " \t");
            if (trimmed.len == 0 or trimmed[0] == '#') continue;
            const ind = countIndent(l);
            if (ind == 0) break;
            insert_at = j + 1;
            const content = l[ind..];
            if (findKeyColon(content)) |c| {
                const k = std.mem.trim(u8, content[0..c], " \t\"'");
                if (std.mem.eql(u8, k, workspace_slug)) {
                    // Preserve any trailing inline comment if present.
                    const after = content[c + 1 ..];
                    const clean = stripInlineComment(after);
                    const comment_tail = after[clean.len..];
                    lines.items[j] = try std.fmt.allocPrint(arena, "  {s}: {s}{s}", .{ workspace_slug, team_key, comment_tail });
                    replaced = true;
                    break;
                }
            }
        }
        if (!replaced) {
            try lines.insert(arena, insert_at, new_entry);
        }
    } else {
        try lines.append(arena, "");
        try lines.append(arena, "workspace_team_defaults:");
        try lines.append(arena, new_entry);
    }

    var out: std.ArrayList(u8) = .empty;
    for (lines.items) |l| {
        try out.appendSlice(arena, l);
        try out.append(arena, '\n');
    }
    return out.toOwnedSlice(arena);
}

test "YAML parser handles plan frontmatter, flow arrays/maps, and comment-preserving config patch" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const md =
        \\---
        \\title: "Design metering API"
        \\state: Backlog
        \\priority: 2
        \\estimate: 3
        \\labels: [type:feature, area:backend]
        \\blocks: [impl, TEAM-250]
        \\---
        \\
        \\Body paragraph here.
    ;

    const sp = try splitFrontmatter(arena, md);
    try std.testing.expectEqualStrings("Body paragraph here.", sp.body);
    try std.testing.expectEqualStrings("Design metering API", sp.frontmatter.object.get("title").?.string);
    try std.testing.expectEqual(@as(i64, 3), sp.frontmatter.object.get("estimate").?.integer);
    try std.testing.expectEqual(@as(usize, 2), sp.frontmatter.object.get("labels").?.array.items.len);

    // Comment-preserving config patch
    const cfg =
        \\# User header comment
        \\default_team: ENG
        \\workspace_team_defaults:
        \\  acme: ENG # keep me
        \\repos:
        \\  /tmp/repo:
        \\    team: ENG
        \\
    ;
    const patched = try patchWorkspaceDefaultTeam(arena, cfg, "lebop-playground", "LEB");
    try std.testing.expect(std.mem.find(u8, patched, "# User header comment") != null);
    try std.testing.expect(std.mem.find(u8, patched, "  acme: ENG # keep me") != null);
    try std.testing.expect(std.mem.find(u8, patched, "  lebop-playground: LEB") != null);

    // Updating existing key preserves its inline comment!
    const patched2 = try patchWorkspaceDefaultTeam(arena, patched, "acme", "CORE");
    try std.testing.expect(std.mem.find(u8, patched2, "  acme: CORE # keep me") != null);
}

test "YAML double-quoted unescape handles escapes, Unicode surrogate pairs, invalid escapes, and decimal strings" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const doc =
        \\escaped: "a\"b\\c\/d\ne\tf\r\b\f\0"
        \\unicode_ascii: "\u0041"
        \\unicode_dash: "Row 1 \u2014 First"
        \\emoji: "\uD83D\uDE00"
        \\decimal: 3.14
        \\version: 0.2.0
    ;
    const val = try parse(arena, doc);
    try std.testing.expect(val == .object);
    const obj = val.object;

    try std.testing.expectEqualStrings("a\"b\\c/d\ne\tf\r\x08\x0c\x00", obj.get("escaped").?.string);
    try std.testing.expectEqualStrings("A", obj.get("unicode_ascii").?.string);
    try std.testing.expectEqualStrings("Row 1 — First", obj.get("unicode_dash").?.string);
    try std.testing.expectEqualStrings("😀", obj.get("emoji").?.string);
    // Decimals fall through cleanly to string without instantiating parseFloat.
    try std.testing.expectEqualStrings("3.14", obj.get("decimal").?.string);
    try std.testing.expectEqualStrings("0.2.0", obj.get("version").?.string);

    // Invalid escapes and lone surrogates fail with InvalidYaml.
    try std.testing.expectError(error.InvalidYaml, parse(arena, "bad: \"\\q\""));
    try std.testing.expectError(error.InvalidYaml, parse(arena, "bad: \"\\u123\""));
    try std.testing.expectError(error.InvalidYaml, parse(arena, "bad: \"\\uD83D\""));
    try std.testing.expectError(error.InvalidYaml, parse(arena, "bad: \"\\uDE00\""));
    try std.testing.expectError(error.InvalidYaml, parse(arena, "bad: \"\\uD83D\\u0041\""));
    try std.testing.expectError(error.InvalidYaml, parse(arena, "bad: \"a\x01b\""));
    try std.testing.expectError(error.InvalidYaml, parse(arena, "bad: \"a\"b\""));
}

test "YAML parser enforces MAX_DEPTH on deeply nested flow arrays, flow objects, and block structures" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    // 1. Deeply nested flow array (128 levels deep) — top-level and under a key.
    var deep_arr: std.ArrayList(u8) = .empty;
    for (0..128) |_| try deep_arr.append(arena, '[');
    try deep_arr.append(arena, '1');
    for (0..128) |_| try deep_arr.append(arena, ']');
    try std.testing.expectError(error.MaxDepthExceeded, parse(arena, deep_arr.items));

    var keyed_arr: std.ArrayList(u8) = .empty;
    try keyed_arr.appendSlice(arena, "x: ");
    try keyed_arr.appendSlice(arena, deep_arr.items);
    try std.testing.expectError(error.MaxDepthExceeded, parse(arena, keyed_arr.items));

    // 2. Deeply nested flow object (128 levels deep) — both valid `{a: {a: ...}}` and `{{{{...}}}}`.
    var deep_obj: std.ArrayList(u8) = .empty;
    for (0..128) |_| try deep_obj.appendSlice(arena, "{a: ");
    try deep_obj.append(arena, '1');
    for (0..128) |_| try deep_obj.append(arena, '}');
    try std.testing.expectError(error.MaxDepthExceeded, parse(arena, deep_obj.items));

    var raw_braces: std.ArrayList(u8) = .empty;
    for (0..128) |_| try raw_braces.append(arena, '{');
    for (0..128) |_| try raw_braces.append(arena, '}');
    try std.testing.expectError(error.MaxDepthExceeded, parse(arena, raw_braces.items));

    // 3. Deeply nested block mapping (80 levels deep).
    var deep_block_map: std.ArrayList(u8) = .empty;
    for (0..80) |lvl| {
        for (0..lvl * 2) |_| try deep_block_map.append(arena, ' ');
        try deep_block_map.appendSlice(arena, "k:\n");
    }
    for (0..80 * 2) |_| try deep_block_map.append(arena, ' ');
    try deep_block_map.appendSlice(arena, "leaf: 1\n");
    try std.testing.expectError(error.MaxDepthExceeded, parse(arena, deep_block_map.items));

    // 4. Deeply nested block sequence (80 levels deep).
    var deep_block_seq: std.ArrayList(u8) = .empty;
    for (0..80) |lvl| {
        for (0..lvl * 2) |_| try deep_block_seq.append(arena, ' ');
        try deep_block_seq.appendSlice(arena, "-\n");
    }
    for (0..80 * 2) |_| try deep_block_seq.append(arena, ' ');
    try deep_block_seq.appendSlice(arena, "- 1\n");
    try std.testing.expectError(error.MaxDepthExceeded, parse(arena, deep_block_seq.items));

    // 5. Reasonable nesting depth (16 levels) still parses cleanly.
    var ok_arr: std.ArrayList(u8) = .empty;
    for (0..16) |_| try ok_arr.append(arena, '[');
    try ok_arr.append(arena, '7');
    for (0..16) |_| try ok_arr.append(arena, ']');
    const parsed_ok = try parse(arena, ok_arr.items);
    try std.testing.expect(parsed_ok == .array);
}
