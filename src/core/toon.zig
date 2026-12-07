const std = @import("std");
const json_util = @import("json_util.zig");

pub const OutputFormat = enum {
    auto,
    toon,
    json,
    pretty,

    pub fn parse(raw: ?[]const u8) ?OutputFormat {
        const s = raw orelse return null;
        if (std.mem.eql(u8, s, "toon")) return .toon;
        if (std.mem.eql(u8, s, "json")) return .json;
        if (std.mem.eql(u8, s, "pretty")) return .pretty;
        if (std.mem.eql(u8, s, "auto")) return .auto;
        return null;
    }
};

pub const ResolvedFormat = enum {
    toon,
    json,
    pretty,
};

pub const DEFAULT_NESTED_DEPTH: usize = 3;
pub const MAX_DEPTH: u16 = 64;

pub const EncodeError = std.mem.Allocator.Error || std.Io.Writer.Error || error{MaxDepthExceeded};

/// Encode a JSON string into the requested agent wire format (TOON / compact JSON / pretty JSON).
/// When `format == .auto`, mirrors v0.1.1 encode.ts heuristics: uniform tabular envelopes and
/// shallow flat records emit TOON; deeply nested shapes fall back to compact JSON.
pub fn encodeJsonForAgent(
    gpa: std.mem.Allocator,
    json_bytes: []const u8,
    format: OutputFormat,
) ![]u8 {
    if (format == .json) return gpa.dupe(u8, json_bytes);

    var parsed = try json_util.parseValue(gpa, json_bytes);
    defer parsed.deinit();

    const resolved = resolveFormat(parsed.value, format);
    switch (resolved) {
        .json => return gpa.dupe(u8, json_bytes),
        .pretty => return json_util.writeValueAlloc(gpa, parsed.value, .{ .whitespace = .indent_2 }),
        .toon => {
            var out: std.Io.Writer.Allocating = .init(gpa);
            errdefer out.deinit();
            if (format == .auto and parsed.value == .array) {
                try writeTabularArray(null, parsed.value.array.items, 0, &out.writer);
            } else {
                try encodeToonValue(parsed.value, 0, 0, &out.writer);
            }
            const slice = out.written();
            if (slice.len > 0 and slice[slice.len - 1] == '\n') {
                out.shrinkRetainingCapacity(slice.len - 1);
            }
            return out.toOwnedSlice();
        },
    }
}

pub fn resolveFormat(val: std.json.Value, requested: OutputFormat) ResolvedFormat {
    return switch (requested) {
        .pretty => .pretty,
        .json => .json,
        .toon => .toon,
        .auto => {
            if (isUniformListEnvelope(val)) return .toon;
            if (maxDepth(val, 0) > DEFAULT_NESTED_DEPTH) return .json;
            if (isUniformObjectArray(val) or isFlatObject(val)) return .toon;
            return .json;
        },
    };
}

pub fn maxDepth(val: std.json.Value, depth: usize) usize {
    if (depth >= MAX_DEPTH) return MAX_DEPTH;
    return switch (val) {
        .array => |arr| {
            if (arr.items.len == 0) return depth + 1;
            var best = depth + 1;
            for (arr.items) |item| {
                best = @max(best, maxDepth(item, depth + 1));
                if (best >= MAX_DEPTH) return MAX_DEPTH;
            }
            return best;
        },
        .object => |obj| {
            if (obj.count() == 0) return depth + 1;
            var best = depth + 1;
            var it = obj.iterator();
            while (it.next()) |entry| {
                best = @max(best, maxDepth(entry.value_ptr.*, depth + 1));
                if (best >= MAX_DEPTH) return MAX_DEPTH;
            }
            return best;
        },
        else => depth,
    };
}

fn isScalar(v: std.json.Value) bool {
    return switch (v) {
        .null, .bool, .integer, .float, .number_string, .string => true,
        else => false,
    };
}

fn isFlatObject(val: std.json.Value) bool {
    if (val != .object) return false;
    var it = val.object.iterator();
    while (it.next()) |entry| {
        const v = entry.value_ptr.*;
        if (isScalar(v)) continue;
        if (v == .array) {
            for (v.array.items) |item| {
                if (!isScalar(item)) return false;
            }
            continue;
        }
        return false;
    }
    return true;
}

fn isUniformObjectArray(val: std.json.Value) bool {
    if (val != .array) return false;
    const items = val.array.items;
    if (items.len == 0) return false;
    if (items[0] != .object) return false;
    const first_obj = items[0].object;
    const expected_len = first_obj.count();
    if (expected_len == 0) return false;

    // Require every row to be an object with identical keys and scalar values (tabular TOON).
    for (items) |row| {
        if (row != .object) return false;
        if (row.object.count() != expected_len) return false;
        var it = first_obj.iterator();
        while (it.next()) |entry| {
            const rv = row.object.get(entry.key_ptr.*) orelse return false;
            if (!isScalar(rv)) return false;
        }
    }
    return true;
}

fn isNonRowEnvelopeKey(key: []const u8) bool {
    const keys = [_][]const u8{
        "schema_version", "ok",        "count",      "limit",  "has_more",
        "next_cursor",    "truncated", "next",       "team",   "all_teams",
        "query",          "scope",     "identifier", "status", "cmd",
        "usage",          "s",         "error",      "hint",   "_meta",
    };
    for (keys) |k| {
        if (std.mem.eql(u8, key, k)) return true;
    }
    return false;
}

fn isUniformListEnvelope(val: std.json.Value) bool {
    if (val != .object) return false;
    var it = val.object.iterator();
    while (it.next()) |entry| {
        if (isNonRowEnvelopeKey(entry.key_ptr.*)) continue;
        if (isUniformObjectArray(entry.value_ptr.*)) return true;
    }
    return false;
}

fn writeIndent(w: *std.Io.Writer, indent: usize) std.Io.Writer.Error!void {
    for (0..indent) |_| try w.writeAll("  ");
}

fn encodeToonValue(val: std.json.Value, indent: usize, depth: u16, w: *std.Io.Writer) EncodeError!void {
    if (depth > MAX_DEPTH) return error.MaxDepthExceeded;
    std.debug.assert(depth <= MAX_DEPTH);

    switch (val) {
        .object => |obj| {
            var it = obj.iterator();
            while (it.next()) |entry| {
                const k = entry.key_ptr.*;
                const v = entry.value_ptr.*;
                try encodeToonField(k, v, indent, depth + 1, w);
            }
        },
        .array => |arr| {
            if (isUniformObjectArray(val)) {
                try writeTabularArray(null, arr.items, indent, w);
            } else if (isPrimitiveArray(arr.items)) {
                try writeIndent(w, indent);
                var nbuf: [24]u8 = undefined;
                try w.writeByte('[');
                try w.writeAll(json_util.fmtUintBuf(&nbuf, arr.items.len));
                try w.writeAll("]:");
                if (arr.items.len > 0) {
                    try w.writeByte(' ');
                    try writePrimitiveList(arr.items, w);
                }
                try w.writeByte('\n');
            } else {
                try writeIndent(w, indent);
                var nbuf: [24]u8 = undefined;
                try w.writeByte('[');
                try w.writeAll(json_util.fmtUintBuf(&nbuf, arr.items.len));
                try w.writeAll("]:\n");
                for (arr.items) |item| {
                    try writeListItem(item, indent + 1, depth + 1, w);
                }
            }
        },
        else => {
            try writeIndent(w, indent);
            try writeToonScalar(val, w);
            try w.writeByte('\n');
        },
    }
}

fn encodeToonField(key: []const u8, val: std.json.Value, indent: usize, depth: u16, w: *std.Io.Writer) EncodeError!void {
    if (depth > MAX_DEPTH) return error.MaxDepthExceeded;
    std.debug.assert(depth <= MAX_DEPTH);

    switch (val) {
        .object => |obj| {
            try writeIndent(w, indent);
            try writeToonKey(key, w);
            try w.writeAll(":\n");
            var it = obj.iterator();
            while (it.next()) |entry| {
                try encodeToonField(entry.key_ptr.*, entry.value_ptr.*, indent + 1, depth + 1, w);
            }
        },
        .array => |arr| {
            if (isUniformObjectArray(val)) {
                try writeTabularArray(key, arr.items, indent, w);
            } else if (isPrimitiveArray(arr.items)) {
                try writeIndent(w, indent);
                try writeToonKey(key, w);
                var nbuf: [24]u8 = undefined;
                try w.writeByte('[');
                try w.writeAll(json_util.fmtUintBuf(&nbuf, arr.items.len));
                try w.writeAll("]:");
                if (arr.items.len > 0) {
                    try w.writeByte(' ');
                    try writePrimitiveList(arr.items, w);
                }
                try w.writeByte('\n');
            } else {
                try writeIndent(w, indent);
                try writeToonKey(key, w);
                var nbuf: [24]u8 = undefined;
                try w.writeByte('[');
                try w.writeAll(json_util.fmtUintBuf(&nbuf, arr.items.len));
                try w.writeAll("]:\n");
                for (arr.items) |item| {
                    try writeListItem(item, indent + 1, depth + 1, w);
                }
            }
        },
        else => {
            try writeIndent(w, indent);
            try writeToonKey(key, w);
            try w.writeAll(": ");
            try writeToonScalar(val, w);
            try w.writeByte('\n');
        },
    }
}

fn writeTabularArray(key: ?[]const u8, items: []const std.json.Value, indent: usize, w: *std.Io.Writer) EncodeError!void {
    std.debug.assert(items.len > 0);
    const first_obj = items[0].object;
    try writeIndent(w, indent);
    if (key) |k| try writeToonKey(k, w);
    var nbuf: [24]u8 = undefined;
    try w.writeByte('[');
    try w.writeAll(json_util.fmtUintBuf(&nbuf, items.len));
    try w.writeAll("]{");
    {
        var it = first_obj.iterator();
        var i: usize = 0;
        while (it.next()) |entry| : (i += 1) {
            if (i > 0) try w.writeByte(',');
            try writeToonKey(entry.key_ptr.*, w);
        }
    }
    try w.writeAll("}:\n");

    for (items) |row| {
        try writeIndent(w, indent + 1);
        var it = first_obj.iterator();
        var i: usize = 0;
        while (it.next()) |entry| : (i += 1) {
            if (i > 0) try w.writeByte(',');
            const cell = row.object.get(entry.key_ptr.*).?;
            try writeToonScalar(cell, w);
        }
        try w.writeByte('\n');
    }
}

fn writeListItem(item: std.json.Value, indent: usize, depth: u16, w: *std.Io.Writer) EncodeError!void {
    if (depth > MAX_DEPTH) return error.MaxDepthExceeded;
    std.debug.assert(depth <= MAX_DEPTH);

    if (item == .object) {
        var it = item.object.iterator();
        var first = true;
        while (it.next()) |entry| {
            if (first) {
                first = false;
                try writeIndent(w, indent);
                try w.writeAll("- ");
                try writeToonKey(entry.key_ptr.*, w);
                if (isScalar(entry.value_ptr.*)) {
                    try w.writeAll(": ");
                    try writeToonScalar(entry.value_ptr.*, w);
                    try w.writeByte('\n');
                } else {
                    try w.writeAll(":\n");
                    try encodeToonValue(entry.value_ptr.*, indent + 2, depth + 1, w);
                }
            } else {
                try encodeToonField(entry.key_ptr.*, entry.value_ptr.*, indent + 1, depth + 1, w);
            }
        }
        if (first) {
            try writeIndent(w, indent);
            try w.writeAll("- {}\n");
        }
    } else {
        if (!isScalar(item) and @as(usize, depth) + maxDepth(item, 0) > MAX_DEPTH) {
            return error.MaxDepthExceeded;
        }
        try writeIndent(w, indent);
        try w.writeAll("- ");
        try writeToonScalar(item, w);
        try w.writeByte('\n');
    }
}

fn isPrimitiveArray(items: []const std.json.Value) bool {
    for (items) |item| {
        if (!isScalar(item)) return false;
    }
    return true;
}

fn writePrimitiveList(items: []const std.json.Value, w: *std.Io.Writer) EncodeError!void {
    for (items, 0..) |item, i| {
        if (i > 0) try w.writeByte(',');
        try writeToonScalar(item, w);
    }
}

fn writeToonKey(key: []const u8, w: *std.Io.Writer) std.Io.Writer.Error!void {
    if (needsKeyQuoting(key)) {
        try std.json.Stringify.encodeJsonString(key, .{}, w);
    } else {
        try w.writeAll(key);
    }
}

fn needsKeyQuoting(key: []const u8) bool {
    if (key.len == 0) return true;
    for (key) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '.' or ch == '-')) return true;
    }
    return false;
}

fn writeToonScalar(val: std.json.Value, w: *std.Io.Writer) json_util.WriteError!void {
    switch (val) {
        .null => try w.writeAll("null"),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .integer => |n| {
            var nbuf: [24]u8 = undefined;
            try w.writeAll(json_util.fmtIntBuf(&nbuf, n));
        },
        .float => try w.writeAll("null"),
        .number_string => |s| try w.writeAll(s),
        .string => |s| {
            if (needsStringQuoting(s)) {
                try std.json.Stringify.encodeJsonString(s, .{}, w);
            } else {
                try w.writeAll(s);
            }
        },
        else => {
            var jw: std.json.Stringify = .{ .writer = w };
            try json_util.writeValue(&jw, val);
        },
    }
}

fn isJsonNumberToken(s: []const u8) bool {
    if (s.len == 0) return false;
    var i: usize = 0;
    if (s[i] == '-') {
        i += 1;
        if (i >= s.len) return false;
    }
    if (s[i] == '0') {
        i += 1;
    } else if (s[i] >= '1' and s[i] <= '9') {
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {}
    } else {
        return false;
    }
    if (i < s.len and s[i] == '.') {
        i += 1;
        const frac_start = i;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {}
        if (i == frac_start) return false;
    }
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        i += 1;
        if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
        const exp_start = i;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {}
        if (i == exp_start) return false;
    }
    return i == s.len;
}

fn needsStringQuoting(s: []const u8) bool {
    if (s.len == 0) return true;
    if (std.ascii.isWhitespace(s[0]) or std.ascii.isWhitespace(s[s.len - 1])) return true;
    if (std.mem.eql(u8, s, "true") or std.mem.eql(u8, s, "false") or std.mem.eql(u8, s, "null")) return true;
    if (s[0] == '-' and (s.len == 1 or s[1] == ' ')) return true;
    // Quote numeric-looking strings (integers, decimals, scientific notation) so decoders don't coerce them.
    if (isJsonNumberToken(s)) return true;
    for (s) |ch| {
        if (ch < 0x20 or ch == ',' or ch == ':' or ch == '"' or ch == '\\' or ch == '[' or ch == ']' or ch == '{' or ch == '}') {
            return true;
        }
    }
    return false;
}

test "encodeJsonForAgent emits compact tabular TOON for list envelopes" {
    const gpa = std.testing.allocator;
    const raw =
        \\{"schema_version":2,"count":2,"teams":[{"id":"1","key":"LEB","name":"Lebop"},{"id":"t2","key":"ENG","name":"Core, Team"}]}
    ;
    const toon = try encodeJsonForAgent(gpa, raw, .auto);
    defer gpa.free(toon);

    try std.testing.expect(std.mem.find(u8, toon, "schema_version: 2") != null);
    try std.testing.expect(std.mem.find(u8, toon, "teams[2]{id,key,name}:") != null);
    // Numeric-looking string "1" stays quoted so TOON decoders preserve string type.
    try std.testing.expect(std.mem.find(u8, toon, "  \"1\",LEB,Lebop") != null);
    try std.testing.expect(std.mem.find(u8, toon, "  t2,ENG,\"Core, Team\"") != null);
}

test "encodeJsonForAgent preserves decimals losslessly in pretty and toon modes without Dragonbox" {
    const gpa = std.testing.allocator;
    const raw =
        \\{"ratio":3.14,"ratio_str":"3.14","neg_str":"-0.5","sci_str":"1e5","version":"v0.2.0","semver":"1.2.3","items":[{"n":3.14,"label":"1"}]}
    ;

    const pretty = try encodeJsonForAgent(gpa, raw, .pretty);
    defer gpa.free(pretty);
    try std.testing.expect(std.mem.find(u8, pretty, "\n  \"ratio\": 3.14,") != null);
    try std.testing.expect(std.mem.find(u8, pretty, "\"n\": 3.14,") != null);

    const toon = try encodeJsonForAgent(gpa, raw, .toon);
    defer gpa.free(toon);
    try std.testing.expect(std.mem.find(u8, toon, "ratio: 3.14") != null);
    try std.testing.expect(std.mem.find(u8, toon, "ratio_str: \"3.14\"") != null);
    try std.testing.expect(std.mem.find(u8, toon, "neg_str: \"-0.5\"") != null);
    try std.testing.expect(std.mem.find(u8, toon, "sci_str: \"1e5\"") != null);
    try std.testing.expect(std.mem.find(u8, toon, "version: v0.2.0") != null);
    try std.testing.expect(std.mem.find(u8, toon, "semver: 1.2.3") != null);
    try std.testing.expect(std.mem.find(u8, toon, "  3.14,\"1\"") != null);
}

test "TOON encoder enforces MAX_DEPTH on >64-level nested JSON values" {
    const gpa = std.testing.allocator;
    var arena_impl = std.heap.ArenaAllocator.init(gpa);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    // 1. 70-level nested object fails with MaxDepthExceeded during TOON encoding
    //    while maxDepth caps cleanly at MAX_DEPTH and .auto falls back to .json.
    var deep_obj: std.json.Value = .{ .integer = 42 };
    for (0..70) |_| {
        var m: std.json.ObjectMap = .empty;
        try m.put(arena, "n", deep_obj);
        deep_obj = .{ .object = m };
    }
    try std.testing.expectEqual(@as(usize, MAX_DEPTH), maxDepth(deep_obj, 0));
    try std.testing.expectEqual(ResolvedFormat.json, resolveFormat(deep_obj, .auto));

    var out1: std.Io.Writer.Allocating = .init(gpa);
    defer out1.deinit();
    try std.testing.expectError(error.MaxDepthExceeded, encodeToonValue(deep_obj, 0, 0, &out1.writer));

    // 2. 70-level nested array fails with MaxDepthExceeded.
    var deep_arr: std.json.Value = .{ .integer = 1 };
    for (0..70) |_| {
        var a = std.json.Array.init(arena);
        try a.append(deep_arr);
        deep_arr = .{ .array = a };
    }
    try std.testing.expectEqual(@as(usize, MAX_DEPTH), maxDepth(deep_arr, 0));

    var out2: std.Io.Writer.Allocating = .init(gpa);
    defer out2.deinit();
    try std.testing.expectError(error.MaxDepthExceeded, encodeToonValue(deep_arr, 0, 0, &out2.writer));

    // 3. 70-level alternating array-of-objects fails in writeListItem with MaxDepthExceeded.
    var deep_list: std.json.Value = .{ .string = "leaf" };
    for (0..40) |_| {
        var m: std.json.ObjectMap = .empty;
        try m.put(arena, "k", deep_list);
        var a = std.json.Array.init(arena);
        try a.append(.{ .object = m });
        deep_list = .{ .array = a };
    }
    var out3: std.Io.Writer.Allocating = .init(gpa);
    defer out3.deinit();
    try std.testing.expectError(error.MaxDepthExceeded, encodeToonValue(deep_list, 0, 0, &out3.writer));
}
