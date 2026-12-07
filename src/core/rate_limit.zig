const std = @import("std");
const json_util = @import("json_util.zig");

pub const MAX_ENDPOINT_NAME_BYTES: usize = 64;

pub const RateLimitWindow = struct {
    limit: ?i64 = null,
    remaining: ?i64 = null,
    reset_epoch_ms: ?i64 = null,
    /// Inline fixed-capacity buffer avoids dangling slices when callers reuse/reset
    /// transient per-step HTTP header arenas across multi-step `Session` turns.
    name_buf: [MAX_ENDPOINT_NAME_BYTES]u8 = undefined,
    name_len: u8 = 0,
    used: ?i64 = null,

    pub fn setName(self: *RateLimitWindow, raw: []const u8) void {
        const len: usize = @min(raw.len, MAX_ENDPOINT_NAME_BYTES);
        @memcpy(self.name_buf[0..len], raw[0..len]);
        self.name_len = @intCast(len);
    }

    pub fn nameSlice(self: *const RateLimitWindow) ?[]const u8 {
        if (self.name_len == 0) return null;
        return self.name_buf[0..self.name_len];
    }

    pub fn isPresent(self: RateLimitWindow) bool {
        return self.limit != null or self.remaining != null or self.reset_epoch_ms != null or self.used != null;
    }
};

pub const RateLimitTelemetry = struct {
    requests_made: u32 = 0,
    observed: bool = false,
    requests: RateLimitWindow = .{},
    endpoint: RateLimitWindow = .{},
    complexity: RateLimitWindow = .{},
    retry_after_seconds: ?i64 = null,

    pub fn observeHeader(self: *RateLimitTelemetry, name: []const u8, value: []const u8) void {
        const trimmed = std.mem.trim(u8, value, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(name, "x-ratelimit-requests-limit")) {
            self.requests.limit = parseI64(trimmed);
            if (self.requests.limit != null) self.observed = true;
        } else if (std.ascii.eqlIgnoreCase(name, "x-ratelimit-requests-remaining")) {
            self.requests.remaining = parseI64(trimmed);
            if (self.requests.remaining != null) self.observed = true;
        } else if (std.ascii.eqlIgnoreCase(name, "x-ratelimit-requests-reset")) {
            self.requests.reset_epoch_ms = normalizeResetMs(parseI64(trimmed));
            if (self.requests.reset_epoch_ms != null) self.observed = true;
        } else if (std.ascii.eqlIgnoreCase(name, "x-ratelimit-endpoint-requests-limit")) {
            self.endpoint.limit = parseI64(trimmed);
            if (self.endpoint.limit != null) self.observed = true;
        } else if (std.ascii.eqlIgnoreCase(name, "x-ratelimit-endpoint-requests-remaining")) {
            self.endpoint.remaining = parseI64(trimmed);
            if (self.endpoint.remaining != null) self.observed = true;
        } else if (std.ascii.eqlIgnoreCase(name, "x-ratelimit-endpoint-requests-reset")) {
            self.endpoint.reset_epoch_ms = normalizeResetMs(parseI64(trimmed));
            if (self.endpoint.reset_epoch_ms != null) self.observed = true;
        } else if (std.ascii.eqlIgnoreCase(name, "x-ratelimit-endpoint-name")) {
            if (trimmed.len > 0) self.endpoint.setName(trimmed);
        } else if (std.ascii.eqlIgnoreCase(name, "x-ratelimit-complexity-limit")) {
            self.complexity.limit = parseI64(trimmed);
            if (self.complexity.limit != null) self.observed = true;
        } else if (std.ascii.eqlIgnoreCase(name, "x-ratelimit-complexity-remaining")) {
            self.complexity.remaining = parseI64(trimmed);
            if (self.complexity.remaining != null) self.observed = true;
        } else if (std.ascii.eqlIgnoreCase(name, "x-ratelimit-complexity-reset")) {
            self.complexity.reset_epoch_ms = normalizeResetMs(parseI64(trimmed));
            if (self.complexity.reset_epoch_ms != null) self.observed = true;
        } else if (std.ascii.eqlIgnoreCase(name, "x-complexity")) {
            self.complexity.used = parseI64(trimmed);
            if (self.complexity.used != null) self.observed = true;
        } else if (std.ascii.eqlIgnoreCase(name, "retry-after")) {
            self.retry_after_seconds = parseI64(trimmed);
            if (self.retry_after_seconds != null) self.observed = true;
        }
    }

    pub fn writeMetaJson(self: RateLimitTelemetry, workspace: ?[]const u8, jw: *std.json.Stringify) !void {
        if (!self.observed) return;
        var ow = json_util.ObjWriter.init(jw);
        try jw.objectField("_meta");
        try jw.beginObject();
        try jw.objectField("linear_api");
        try jw.beginObject();
        try ow.kvUsize("request_count", self.requests_made);
        if (workspace) |ws| {
            try ow.kvStrArr("workspaces", &.{ws});
        }
        try jw.objectField("rate_limit");
        try jw.beginObject();
        if (self.requests.isPresent()) {
            try jw.objectField("requests");
            try writeWindowJson(self.requests, jw);
        }
        if (self.endpoint.isPresent()) {
            try jw.objectField("endpoint");
            try writeWindowJson(self.endpoint, jw);
        }
        if (self.complexity.isPresent()) {
            try jw.objectField("complexity");
            try writeWindowJson(self.complexity, jw);
        }
        try jw.endObject();
        try jw.endObject();
        try jw.endObject();
    }
};

fn writeWindowJson(win: RateLimitWindow, jw: *std.json.Stringify) !void {
    var ow = json_util.ObjWriter.init(jw);
    try jw.beginObject();
    try ow.kvOptStr("name", win.nameSlice());
    try ow.kvOptInt("limit", win.limit);
    try ow.kvOptInt("remaining", win.remaining);
    try ow.kvOptInt("used", win.used);
    try ow.kvOptInt("reset_epoch_ms", win.reset_epoch_ms);
    try jw.endObject();
}

pub const DEFAULT_MAX_ATTEMPTS: u8 = 5;
pub const DEFAULT_INITIAL_DELAY_MS: u32 = 200;
pub const DEFAULT_MAX_DELAY_MS: u32 = 5_000;
pub const DEFAULT_MAX_RATE_LIMIT_DELAY_MS: u32 = 60_000;

fn splitMix64(x_in: u64) u64 {
    var z = x_in +% 0x9e3779b97f4a7c15;
    z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
    z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
    return z ^ (z >> 31);
}

/// Compute retry delay in ms for attempt index (0-based), honoring Retry-After when within cap.
/// Returns `null` if server-directed wait exceeds `DEFAULT_MAX_RATE_LIMIT_DELAY_MS`.
pub fn computeRetryDelayMs(attempt: u8, is_rate_limit: bool, retry_after_seconds: ?i64) ?u32 {
    if (is_rate_limit) {
        if (retry_after_seconds) |secs| {
            if (secs > 0) {
                if (secs > @as(i64, DEFAULT_MAX_RATE_LIMIT_DELAY_MS / 1000)) return null;
                const ms_i64 = secs * 1000;
                std.debug.assert(ms_i64 > 0 and ms_i64 <= DEFAULT_MAX_RATE_LIMIT_DELAY_MS);
                return @intCast(ms_i64);
            }
        }
    }
    const shift: u5 = @intCast(@min(attempt, 10));
    const exp: u32 = DEFAULT_INITIAL_DELAY_MS << shift;
    return @min(exp, DEFAULT_MAX_DELAY_MS);
}

/// Compute retry delay in ms with deterministic SplitMix64 jitter (80%..120% of exponential delay,
/// clamped to `[1, DEFAULT_MAX_DELAY_MS]`) when not using an explicit server `Retry-After`.
pub fn computeRetryDelayMsSeeded(
    attempt: u8,
    is_rate_limit: bool,
    retry_after_seconds: ?i64,
    rng_seed: u64,
) ?u32 {
    if (is_rate_limit) {
        if (retry_after_seconds) |secs| {
            if (secs > 0) {
                if (secs > @as(i64, DEFAULT_MAX_RATE_LIMIT_DELAY_MS / 1000)) return null;
                const ms_i64 = secs * 1000;
                std.debug.assert(ms_i64 > 0 and ms_i64 <= DEFAULT_MAX_RATE_LIMIT_DELAY_MS);
                return @intCast(ms_i64);
            }
        }
    }
    const base = computeRetryDelayMs(attempt, false, null).?;
    const mixed = splitMix64(rng_seed ^ @as(u64, attempt));
    const pct: u64 = 80 + (mixed % 41); // [80, 120] inclusive
    const jittered: u64 = (@as(u64, base) * pct) / 100;
    const clamped: u32 = @intCast(@min(@max(jittered, 1), DEFAULT_MAX_DELAY_MS));
    std.debug.assert(clamped >= 1 and clamped <= DEFAULT_MAX_DELAY_MS);
    return clamped;
}

/// Pure Sans-IO cross-session rate-limit governor.
/// Tracks observed Linear API quota windows and active 429 cooldowns without OS clocks.
pub const Governor = struct {
    requests_remaining: ?i64 = null,
    requests_reset_ms: ?i64 = null,
    complexity_remaining: ?i64 = null,
    complexity_reset_ms: ?i64 = null,
    cooldown_until_ms: i64 = 0,

    pub fn observe(self: *Governor, telemetry: RateLimitTelemetry, now_ms: i64) void {
        if (telemetry.requests.remaining) |rem| self.requests_remaining = rem;
        if (telemetry.requests.reset_epoch_ms) |rst| self.requests_reset_ms = rst;
        if (telemetry.complexity.remaining) |rem| self.complexity_remaining = rem;
        if (telemetry.complexity.reset_epoch_ms) |rst| self.complexity_reset_ms = rst;
        if (telemetry.retry_after_seconds) |secs| {
            if (secs > 0) {
                const bounded_secs: i64 = @min(secs, @as(i64, DEFAULT_MAX_RATE_LIMIT_DELAY_MS / 1000));
                const until = now_ms +| (bounded_secs * 1000);
                if (until > self.cooldown_until_ms) self.cooldown_until_ms = until;
            }
        }
    }

    pub fn recordRateLimited(self: *Governor, delay_ms: u32, now_ms: i64) void {
        const bounded: i64 = @min(delay_ms, DEFAULT_MAX_RATE_LIMIT_DELAY_MS);
        const until = now_ms +| bounded;
        if (until > self.cooldown_until_ms) self.cooldown_until_ms = until;
    }

    pub fn nextDelayMs(self: Governor, now_ms: i64, rng_seed: u64) u32 {
        var wait_ms: u32 = 0;

        if (now_ms < self.cooldown_until_ms) {
            const diff: u64 = @intCast(@as(i128, self.cooldown_until_ms) - @as(i128, now_ms));
            const capped: u32 = @intCast(@min(diff, DEFAULT_MAX_RATE_LIMIT_DELAY_MS));
            wait_ms = @max(wait_ms, capped);
        }

        if (self.requests_remaining) |rem| {
            if (rem <= 1) {
                if (self.requests_reset_ms) |reset_ms| {
                    if (reset_ms > now_ms) {
                        const diff: u64 = @intCast(@as(i128, reset_ms) - @as(i128, now_ms));
                        if (diff <= DEFAULT_MAX_RATE_LIMIT_DELAY_MS) {
                            wait_ms = @max(wait_ms, @as(u32, @intCast(diff)));
                        }
                    }
                }
            }
        }

        if (self.complexity_remaining) |rem| {
            if (rem <= 1) {
                if (self.complexity_reset_ms) |reset_ms| {
                    if (reset_ms > now_ms) {
                        const diff: u64 = @intCast(@as(i128, reset_ms) - @as(i128, now_ms));
                        if (diff <= DEFAULT_MAX_RATE_LIMIT_DELAY_MS) {
                            wait_ms = @max(wait_ms, @as(u32, @intCast(diff)));
                        }
                    }
                }
            }
        }

        if (wait_ms == 0) return 0;

        if (rng_seed != 0) {
            const jitter: u32 = @intCast(splitMix64(rng_seed ^ @as(u64, @bitCast(now_ms))) % 251);
            wait_ms = @min(wait_ms +| jitter, DEFAULT_MAX_RATE_LIMIT_DELAY_MS);
        }

        std.debug.assert(wait_ms <= DEFAULT_MAX_RATE_LIMIT_DELAY_MS);
        return wait_ms;
    }

    pub fn writeSnapshotJson(self: Governor, jw: *std.json.Stringify) std.Io.Writer.Error!void {
        var ow = json_util.ObjWriter.init(jw);
        try jw.beginObject();
        try ow.kvOptInt("requests_remaining", self.requests_remaining);
        try ow.kvOptInt("requests_reset_ms", self.requests_reset_ms);
        try ow.kvOptInt("complexity_remaining", self.complexity_remaining);
        try ow.kvOptInt("complexity_reset_ms", self.complexity_reset_ms);
        try ow.kvInt("cooldown_until_ms", self.cooldown_until_ms);
        try jw.endObject();
    }

    pub fn loadSnapshotJson(val: std.json.Value) Governor {
        if (val != .object) return .{};
        const obj = val.object;
        return .{
            .requests_remaining = json_util.getInt(obj, "requests_remaining"),
            .requests_reset_ms = json_util.getInt(obj, "requests_reset_ms"),
            .complexity_remaining = json_util.getInt(obj, "complexity_remaining"),
            .complexity_reset_ms = json_util.getInt(obj, "complexity_reset_ms"),
            .cooldown_until_ms = json_util.getInt(obj, "cooldown_until_ms") orelse 0,
        };
    }
};

fn parseI64(s: []const u8) ?i64 {
    return std.fmt.parseInt(i64, s, 10) catch null;
}

fn normalizeResetMs(v: ?i64) ?i64 {
    const raw = v orelse return null;
    if (raw <= 0) return null;
    // Linear sends epoch ms (>= 1e12), or occasionally epoch seconds.
    if (raw < 1_000_000_000_000) return raw * 1000;
    return raw;
}

test "RateLimitTelemetry parses headers and formats _meta.linear_api" {
    const gpa = std.testing.allocator;
    var t: RateLimitTelemetry = .{ .requests_made = 1 };
    t.observeHeader("X-RateLimit-Requests-Limit", "1500");
    t.observeHeader("X-RateLimit-Requests-Remaining", "1498");
    t.observeHeader("X-Complexity", "12");

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try t.writeMetaJson("lebop-playground", &jw);
    try jw.endObject();

    const s = out.written();
    try std.testing.expect(std.mem.find(u8, s, "\"request_count\":1") != null);
    try std.testing.expect(std.mem.find(u8, s, "\"remaining\":1498") != null);
    try std.testing.expect(std.mem.find(u8, s, "\"used\":12") != null);
}

test "computeRetryDelayMs and computeRetryDelayMsSeeded guard overflow and bound jitter" {
    // Overflow safety on extreme Retry-After values.
    try std.testing.expectEqual(@as(?u32, null), computeRetryDelayMs(0, true, std.math.maxInt(i64)));
    try std.testing.expectEqual(@as(?u32, null), computeRetryDelayMs(0, true, 61));
    try std.testing.expectEqual(@as(?u32, 60_000), computeRetryDelayMs(0, true, 60));
    try std.testing.expectEqual(@as(?u32, 5_000), computeRetryDelayMs(0, true, 5));

    try std.testing.expectEqual(@as(?u32, null), computeRetryDelayMsSeeded(0, true, std.math.maxInt(i64), 12345));
    try std.testing.expectEqual(@as(?u32, 7_000), computeRetryDelayMsSeeded(0, true, 7, 12345));

    // Deterministic bounded jitter (80%..120% clamped to [1, DEFAULT_MAX_DELAY_MS]).
    for (0..8) |attempt_usize| {
        const attempt: u8 = @intCast(attempt_usize);
        const base = computeRetryDelayMs(attempt, false, null).?;
        const min_expected: u32 = @max((base * 80) / 100, 1);
        const max_expected: u32 = @min((base * 120) / 100, DEFAULT_MAX_DELAY_MS);
        for ([_]u64{ 0, 1, 42, 0xdeadbeef, std.math.maxInt(u64) }) |seed| {
            const d1 = computeRetryDelayMsSeeded(attempt, false, null, seed).?;
            const d2 = computeRetryDelayMsSeeded(attempt, false, null, seed).?;
            try std.testing.expectEqual(d1, d2);
            try std.testing.expect(d1 >= min_expected and d1 <= max_expected);
        }
    }
}

test "Governor enforces pre-flight throttling, cooldown expiry, and JSON snapshot round-trip" {
    const gpa = std.testing.allocator;
    const base_now: i64 = 1_700_000_000_000;

    var gov: Governor = .{};
    try std.testing.expectEqual(@as(u32, 0), gov.nextDelayMs(base_now, 0));

    // Observe near-exhausted requests window resetting in 15s (within cap).
    var t: RateLimitTelemetry = .{};
    t.observeHeader("X-RateLimit-Requests-Remaining", "1");
    t.observeHeader("X-RateLimit-Requests-Reset", "1700000015000");
    t.observeHeader("X-RateLimit-Complexity-Remaining", "500");
    t.observeHeader("X-RateLimit-Complexity-Reset", "1700000030000");
    gov.observe(t, base_now);

    try std.testing.expectEqual(@as(u32, 15_000), gov.nextDelayMs(base_now, 0));
    const jittered = gov.nextDelayMs(base_now, 99);
    try std.testing.expect(jittered >= 15_000 and jittered <= 15_250);
    // Deterministic for identical inputs.
    try std.testing.expectEqual(jittered, gov.nextDelayMs(base_now, 99));
    // Once reset timestamp passes, throttling expires cleanly.
    try std.testing.expectEqual(@as(u32, 0), gov.nextDelayMs(base_now + 15_000, 99));

    // Reset far beyond DEFAULT_MAX_RATE_LIMIT_DELAY_MS does not trigger unbounded sleep.
    var far_gov: Governor = .{
        .requests_remaining = 0,
        .requests_reset_ms = base_now + 3_600_000,
    };
    try std.testing.expectEqual(@as(u32, 0), far_gov.nextDelayMs(base_now, 0));

    // Complexity exhaustion within cap triggers throttling.
    far_gov.complexity_remaining = 0;
    far_gov.complexity_reset_ms = base_now + 4_500;
    try std.testing.expectEqual(@as(u32, 4_500), far_gov.nextDelayMs(base_now, 0));

    // Explicit 429 cooldown dominates and decays to 0 after expiry.
    gov.recordRateLimited(25_000, base_now);
    try std.testing.expectEqual(@as(u32, 25_000), gov.nextDelayMs(base_now, 0));
    try std.testing.expectEqual(@as(u32, 5_000), gov.nextDelayMs(base_now + 20_000, 0));
    try std.testing.expectEqual(@as(u32, 0), gov.nextDelayMs(base_now + 25_000, 0));

    // Cap enforcement even when jitter is applied at max boundary.
    gov.recordRateLimited(999_999, base_now);
    const max_j = gov.nextDelayMs(base_now, 777);
    try std.testing.expectEqual(DEFAULT_MAX_RATE_LIMIT_DELAY_MS, max_j);

    // JSON snapshot round-trip.
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try gov.writeSnapshotJson(&jw);

    var parsed = try json_util.parseValue(gpa, out.written());
    defer parsed.deinit();
    const restored = Governor.loadSnapshotJson(parsed.value);
    try std.testing.expectEqual(gov.requests_remaining, restored.requests_remaining);
    try std.testing.expectEqual(gov.requests_reset_ms, restored.requests_reset_ms);
    try std.testing.expectEqual(gov.complexity_remaining, restored.complexity_remaining);
    try std.testing.expectEqual(gov.complexity_reset_ms, restored.complexity_reset_ms);
    try std.testing.expectEqual(gov.cooldown_until_ms, restored.cooldown_until_ms);
}
