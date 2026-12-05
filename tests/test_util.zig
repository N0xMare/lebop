const std = @import("std");

/// Reads `.env.local` (if present) into a string map, stripping optional surrounding
/// single or double quotes from values and ignoring comments / blank lines.
pub fn loadDotEnvLocal(arena: std.mem.Allocator, io: std.Io) std.StringHashMapUnmanaged([]const u8) {
    var map: std.StringHashMapUnmanaged([]const u8) = .{};
    const raw = std.Io.Dir.cwd().readFileAlloc(io, ".env.local", arena, .limited(256 * 1024)) catch return map;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const eq = std.mem.findScalar(u8, line, '=') orelse continue;
        if (eq == 0) continue;
        const k = std.mem.trim(u8, line[0..eq], " \t");
        var v = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (v.len >= 2 and ((v[0] == '"' and v[v.len - 1] == '"') or (v[0] == '\'' and v[v.len - 1] == '\''))) {
            v = v[1 .. v.len - 1];
        }
        if (k.len > 0 and v.len > 0) map.put(arena, k, v) catch {};
    }
    return map;
}
