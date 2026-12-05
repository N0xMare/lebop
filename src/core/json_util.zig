const std = @import("std");
const errors = @import("errors.zig");
const version = @import("version.zig");

/// Parse options disabling `parseFloat(f64)` so neither native nor Wasm pulls in
/// Eisel-Lemire/pow5 float parsing tables (~35 KB raw / ~14.4 KB gz9).
/// All JSON numbers are preserved losslessly as `.number_string` slices.
pub const PARSE_OPTS: std.json.ParseOptions = .{ .parse_numbers = false };

pub fn parseValue(gpa: std.mem.Allocator, text: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, gpa, text, PARSE_OPTS);
}

pub fn parseValueLeaky(arena: std.mem.Allocator, text: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, text, PARSE_OPTS);
}

/// Strictly extract an `i64` from `.integer` or an exact integer `.number_string` (rejects floats like `3.5`).
pub fn parseStrictInt(val: std.json.Value) ?i64 {
    return switch (val) {
        .integer => |n| n,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch null,
        else => null,
    };
}

/// Extract epoch-ms timestamp from `.integer` or `.number_string` (tolerates trailing `.0` and scientific notation like `1.7e12`).
pub fn parseEpochMs(val: std.json.Value) ?i64 {
    return switch (val) {
        .integer => |n| n,
        .number_string => |s| parseEpochMsStr(s),
        else => null,
    };
}

fn parseEpochMsStr(s: []const u8) ?i64 {
    if (s.len == 0) return null;
    if (std.fmt.parseInt(i64, s, 10)) |n| return n else |_| {}

    var idx: usize = 0;
    var negative = false;
    if (s[0] == '-') {
        negative = true;
        idx = 1;
    } else if (s[0] == '+') {
        idx = 1;
    }
    if (idx >= s.len) return null;

    var mantissa: i128 = 0;
    var int_digits: usize = 0;
    while (idx < s.len and std.ascii.isDigit(s[idx])) : (idx += 1) {
        if (mantissa > 1_000_000_000_000_000_000) return null;
        mantissa = mantissa * 10 + (s[idx] - '0');
        int_digits += 1;
    }
    if (int_digits == 0) return null;

    var frac_digits: usize = 0;
    if (idx < s.len and s[idx] == '.') {
        idx += 1;
        const frac_start = idx;
        while (idx < s.len and std.ascii.isDigit(s[idx])) : (idx += 1) {
            if (frac_digits < 12) {
                mantissa = mantissa * 10 + (s[idx] - '0');
                frac_digits += 1;
            }
        }
        if (idx == frac_start) return null;
    }

    var exp: i32 = 0;
    if (idx < s.len and (s[idx] == 'e' or s[idx] == 'E')) {
        idx += 1;
        exp = std.fmt.parseInt(i32, s[idx..], 10) catch return null;
        if (exp < -30 or exp > 30) return null;
    } else if (idx != s.len) {
        return null;
    }

    const shift: i32 = exp - @as(i32, @intCast(frac_digits));
    if (shift >= 0) {
        var k: i32 = 0;
        while (k < shift) : (k += 1) {
            if (mantissa > @divTrunc(@as(i128, std.math.maxInt(i64)), 10)) return null;
            mantissa *= 10;
        }
    } else {
        var k: i32 = 0;
        while (k < -shift) : (k += 1) {
            mantissa = @divTrunc(mantissa, 10);
        }
    }
    if (negative) mantissa = -mantissa;
    if (mantissa < std.math.minInt(i64) or mantissa > std.math.maxInt(i64)) return null;
    return @intCast(mantissa);
}

const MAX_WRITE_DEPTH: usize = 64;

/// Serialize a `std.json.Value` without touching `std.json.Value.jsonStringify` (which would
/// instantiate Dragonbox `f64` formatting). `.number_string` emits exact raw JSON number tokens.
pub fn writeValue(jw: *std.json.Stringify, val: std.json.Value) anyerror!void {
    return writeValueDepth(jw, val, 0);
}

fn writeValueDepth(jw: *std.json.Stringify, val: std.json.Value, depth: usize) anyerror!void {
    if (depth > MAX_WRITE_DEPTH) return error.MaxDepthExceeded;
    switch (val) {
        .null => try jw.write(null),
        .bool => |b| try jw.write(b),
        .integer => |n| try jw.write(n),
        .float => try jw.write(null),
        .number_string => |s| {
            try jw.beginWriteRaw();
            try jw.writer.writeAll(s);
            jw.endWriteRaw();
        },
        .string => |s| try jw.write(s),
        .array => |arr| {
            try jw.beginArray();
            for (arr.items) |item| try writeValueDepth(jw, item, depth + 1);
            try jw.endArray();
        },
        .object => |obj| {
            try jw.beginObject();
            var it = obj.iterator();
            while (it.next()) |entry| {
                try jw.objectField(entry.key_ptr.*);
                try writeValueDepth(jw, entry.value_ptr.*, depth + 1);
            }
            try jw.endObject();
        },
    }
}

pub fn writeValueAlloc(
    allocator: std.mem.Allocator,
    val: std.json.Value,
    options: std.json.Stringify.Options,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer, .options = options };
    try writeValue(&jw, val);
    return out.toOwnedSlice();
}

/// Non-generic, `noinline` JSON object writer helper to prevent Wasm/LLVM inlining explosion
/// across hundreds of repetitive `objectField` + `write` sites.
pub const ObjWriter = struct {
    jw: *std.json.Stringify,

    pub fn init(jw: *std.json.Stringify) ObjWriter {
        return .{ .jw = jw };
    }

    pub noinline fn kvStr(self: *ObjWriter, key: []const u8, val: []const u8) !void {
        try self.jw.objectField(key);
        try self.jw.write(val);
    }

    pub noinline fn kvOptStr(self: *ObjWriter, key: []const u8, val: ?[]const u8) !void {
        if (val) |s| {
            try self.jw.objectField(key);
            try self.jw.write(s);
        }
    }

    pub noinline fn kvNullStr(self: *ObjWriter, key: []const u8, val: ?[]const u8) !void {
        try self.jw.objectField(key);
        if (val) |s| try self.jw.write(s) else try self.jw.write(null);
    }

    pub noinline fn kvInt(self: *ObjWriter, key: []const u8, val: i64) !void {
        try self.jw.objectField(key);
        try self.jw.write(val);
    }

    pub noinline fn kvOptInt(self: *ObjWriter, key: []const u8, val: ?i64) !void {
        if (val) |n| {
            try self.jw.objectField(key);
            try self.jw.write(n);
        }
    }

    pub noinline fn kvNullInt(self: *ObjWriter, key: []const u8, val: ?i64) !void {
        try self.jw.objectField(key);
        if (val) |n| try self.jw.write(n) else try self.jw.write(null);
    }

    pub noinline fn kvUsize(self: *ObjWriter, key: []const u8, val: usize) !void {
        try self.jw.objectField(key);
        try self.jw.write(val);
    }

    pub noinline fn kvBool(self: *ObjWriter, key: []const u8, val: bool) !void {
        try self.jw.objectField(key);
        try self.jw.write(val);
    }

    pub noinline fn kvOptBool(self: *ObjWriter, key: []const u8, val: ?bool) !void {
        if (val) |b| {
            try self.jw.objectField(key);
            try self.jw.write(b);
        }
    }

    pub noinline fn kvRaw(self: *ObjWriter, key: []const u8, raw_json: []const u8) !void {
        try self.jw.objectField(key);
        try self.jw.beginWriteRaw();
        try self.jw.writer.writeAll(raw_json);
        self.jw.endWriteRaw();
    }

    pub noinline fn kvVal(self: *ObjWriter, key: []const u8, val: std.json.Value) !void {
        try self.jw.objectField(key);
        try writeValue(self.jw, val);
    }

    pub noinline fn kvStrArr(self: *ObjWriter, key: []const u8, items: []const []const u8) !void {
        try self.jw.objectField(key);
        try self.jw.beginArray();
        for (items) |s| try self.jw.write(s);
        try self.jw.endArray();
    }

    pub noinline fn kvEqFilter(self: *ObjWriter, key: []const u8, val: []const u8) !void {
        try self.jw.objectField(key);
        try self.jw.beginObject();
        try self.jw.objectField("eq");
        try self.jw.write(val);
        try self.jw.endObject();
    }

    pub noinline fn kvNestedEqFilter(self: *ObjWriter, outer: []const u8, inner: []const u8, val: []const u8) !void {
        try self.jw.objectField(outer);
        try self.jw.beginObject();
        try self.jw.objectField(inner);
        try self.jw.beginObject();
        try self.jw.objectField("eq");
        try self.jw.write(val);
        try self.jw.endObject();
        try self.jw.endObject();
    }

    pub noinline fn kvEqIgnoreCaseFilter(self: *ObjWriter, key: []const u8, val: []const u8) !void {
        try self.jw.objectField(key);
        try self.jw.beginObject();
        try self.jw.objectField("eqIgnoreCase");
        try self.jw.write(val);
        try self.jw.endObject();
    }

    pub noinline fn kvContainsIgnoreCaseFilter(self: *ObjWriter, key: []const u8, val: []const u8) !void {
        try self.jw.objectField(key);
        try self.jw.beginObject();
        try self.jw.objectField("containsIgnoreCase");
        try self.jw.write(val);
        try self.jw.endObject();
    }
};

// ---------------------------------------------------------------------------
// ObjectMap accessors
// ---------------------------------------------------------------------------

pub fn getStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

pub fn getBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}

pub fn getInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    return parseStrictInt(v);
}

pub fn getObj(obj: std.json.ObjectMap, key: []const u8) ?std.json.ObjectMap {
    const v = obj.get(key) orelse return null;
    return if (v == .object) v.object else null;
}

pub fn getArr(obj: std.json.ObjectMap, key: []const u8) ?[]const std.json.Value {
    const v = obj.get(key) orelse return null;
    return if (v == .array) v.array.items else null;
}

pub fn getNestedObj(obj: std.json.ObjectMap, k1: []const u8, k2: []const u8) ?std.json.ObjectMap {
    const inner = getObj(obj, k1) orelse return null;
    return getObj(inner, k2);
}

pub fn getNestedStr(obj: std.json.ObjectMap, k1: []const u8, k2: []const u8) ?[]const u8 {
    const inner = getObj(obj, k1) orelse return null;
    return getStr(inner, k2);
}

pub fn getNestedInt(obj: std.json.ObjectMap, k1: []const u8, k2: []const u8) ?i64 {
    const inner = getObj(obj, k1) orelse return null;
    return getInt(inner, k2);
}

pub fn getNestedBool(obj: std.json.ObjectMap, k1: []const u8, k2: []const u8) ?bool {
    const inner = getObj(obj, k1) orelse return null;
    return getBool(inner, k2);
}

pub fn getPathVal(root: std.json.Value, keys: []const []const u8) ?std.json.Value {
    var cur = root;
    for (keys) |k| {
        if (cur != .object) return null;
        cur = cur.object.get(k) orelse return null;
    }
    return cur;
}

pub fn getPathObj(root: std.json.Value, keys: []const []const u8) ?std.json.ObjectMap {
    const v = getPathVal(root, keys) orelse return null;
    return if (v == .object) v.object else null;
}

pub fn getPathStr(root: std.json.Value, keys: []const []const u8) ?[]const u8 {
    const v = getPathVal(root, keys) orelse return null;
    return if (v == .string) v.string else null;
}

// ---------------------------------------------------------------------------
// Shared string / JSON payload builders (non-generic to curb Wasm monomorphization)
// ---------------------------------------------------------------------------

pub noinline fn concatSlices(allocator: std.mem.Allocator, parts: []const []const u8) ![]u8 {
    var total: usize = 0;
    for (parts) |p| total += p.len;
    const buf = try allocator.alloc(u8, total);
    var pos: usize = 0;
    for (parts) |p| {
        @memcpy(buf[pos .. pos + p.len], p);
        pos += p.len;
    }
    return buf;
}

pub fn toUpper(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    const buf = try allocator.alloc(u8, s.len);
    for (s, 0..) |c, i| buf[i] = std.ascii.toUpper(c);
    return buf;
}

pub fn jsonQuote(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try std.json.Stringify.encodeJsonString(s, .{}, &out.writer);
    return out.toOwnedSlice();
}

pub noinline fn errJson(
    arena: std.mem.Allocator,
    code: errors.Code,
    msg: []const u8,
    hint: ?[]const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = ObjWriter.init(&jw);
    try jw.beginObject();
    try ow.kvUsize("schema_version", version.SCHEMA_VERSION);
    try ow.kvBool("ok", false);
    try jw.objectField("error");
    try errors.writeErrorObjectJson(errors.make(code, msg, hint), &jw);
    try jw.endObject();
    return out.toOwnedSlice();
}

pub noinline fn idVarsJson(arena: std.mem.Allocator, id: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = ObjWriter.init(&jw);
    try jw.beginObject();
    try ow.kvStr("id", id);
    try jw.endObject();
    return out.toOwnedSlice();
}

pub noinline fn pageVarsJson(
    arena: std.mem.Allocator,
    limit: i64,
    cursor: ?[]const u8,
    include_archived: ?bool,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = ObjWriter.init(&jw);
    try jw.beginObject();
    try ow.kvInt("first", limit);
    try ow.kvOptStr("after", cursor);
    try ow.kvOptBool("includeArchived", include_archived);
    try jw.endObject();
    return out.toOwnedSlice();
}

test "json_util parses numbers losslessly without parseFloat and writes compact/pretty JSON without Dragonbox" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const input =
        \\{"id":42,"neg":-7,"ts":1700000000000,"ratio":3.14159,"flag":true,"name":"hello","nested":{"k":"v"},"arr":[1,2.5,"x",null]}
    ;
    const val = try parseValueLeaky(arena, input);
    try std.testing.expect(val == .object);
    const obj = val.object;

    // Integers parsed cleanly from .number_string; floats rejected by strict getInt.
    try std.testing.expectEqual(@as(?i64, 42), getInt(obj, "id"));
    try std.testing.expectEqual(@as(?i64, -7), getInt(obj, "neg"));
    try std.testing.expectEqual(@as(?i64, 1700000000000), getInt(obj, "ts"));
    try std.testing.expectEqual(@as(?i64, null), getInt(obj, "ratio"));
    try std.testing.expectEqual(@as(?i64, null), getInt(obj, "name"));
    try std.testing.expectEqualStrings("v", getNestedStr(obj, "nested", "k").?);
    try std.testing.expectEqualStrings("v", getPathStr(val, &.{ "nested", "k" }).?);

    // Compact round-trip preserves raw decimal numbers without Dragonbox!
    const compact = try writeValueAlloc(arena, val, .{});
    try std.testing.expect(std.mem.find(u8, compact, "\"ratio\":3.14159") != null);
    try std.testing.expect(std.mem.find(u8, compact, "\"arr\":[1,2.5,\"x\",null]") != null);

    // Pretty round-trip works identically.
    const pretty = try writeValueAlloc(arena, val, .{ .whitespace = .indent_2 });
    try std.testing.expect(std.mem.find(u8, pretty, "\n  \"ratio\": 3.14159") != null);

    // concatSlices + toUpper + errJson
    const joined = try concatSlices(arena, &.{ "LEB", "-", "42" });
    try std.testing.expectEqualStrings("LEB-42", joined);
    const up = try toUpper(arena, "leb-42");
    try std.testing.expectEqualStrings("LEB-42", up);
    const ej = try errJson(arena, .not_found, "missing", "try again");
    try std.testing.expect(std.mem.find(u8, ej, "\"code\":\"not_found\"") != null);

    // parseEpochMs handles integers, trailing decimals, and scientific notation accurately.
    try std.testing.expectEqual(@as(?i64, 1700000000000), parseEpochMs(.{ .number_string = "1700000000000" }));
    try std.testing.expectEqual(@as(?i64, 1700000000000), parseEpochMs(.{ .number_string = "1700000000000.0" }));
    try std.testing.expectEqual(@as(?i64, 1700000000000), parseEpochMs(.{ .number_string = "1.7e12" }));
    try std.testing.expectEqual(@as(?i64, null), parseEpochMs(.{ .number_string = "not-a-num" }));
}
