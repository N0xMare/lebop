const std = @import("std");

pub const RateLimitWindow = struct {
    limit: ?i64 = null,
    remaining: ?i64 = null,
    reset_epoch_ms: ?i64 = null,
    name: ?[]const u8 = null,
    used: ?i64 = null,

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
            if (trimmed.len > 0) self.endpoint.name = trimmed;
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
        try jw.objectField("_meta");
        try jw.beginObject();
        try jw.objectField("linear_api");
        try jw.beginObject();
        try jw.objectField("request_count");
        try jw.write(self.requests_made);
        if (workspace) |ws| {
            try jw.objectField("workspaces");
            try jw.beginArray();
            try jw.write(ws);
            try jw.endArray();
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
    try jw.beginObject();
    if (win.name) |n| {
        try jw.objectField("name");
        try jw.write(n);
    }
    if (win.limit) |v| {
        try jw.objectField("limit");
        try jw.write(v);
    }
    if (win.remaining) |v| {
        try jw.objectField("remaining");
        try jw.write(v);
    }
    if (win.used) |v| {
        try jw.objectField("used");
        try jw.write(v);
    }
    if (win.reset_epoch_ms) |v| {
        try jw.objectField("reset_epoch_ms");
        try jw.write(v);
    }
    try jw.endObject();
}

pub const DEFAULT_MAX_ATTEMPTS: u8 = 5;
pub const DEFAULT_INITIAL_DELAY_MS: u32 = 200;
pub const DEFAULT_MAX_DELAY_MS: u32 = 5_000;
pub const DEFAULT_MAX_RATE_LIMIT_DELAY_MS: u32 = 60_000;

/// Compute retry delay in ms for attempt index (0-based), honoring Retry-After when within cap.
/// Returns `null` if server-directed wait exceeds `DEFAULT_MAX_RATE_LIMIT_DELAY_MS`.
pub fn computeRetryDelayMs(attempt: u8, is_rate_limit: bool, retry_after_seconds: ?i64) ?u32 {
    if (is_rate_limit) {
        if (retry_after_seconds) |secs| {
            if (secs > 0) {
                const ms_i64 = secs * 1000;
                if (ms_i64 > DEFAULT_MAX_RATE_LIMIT_DELAY_MS) return null;
                return @intCast(ms_i64);
            }
        }
    }
    const shift: u5 = @intCast(@min(attempt, 10));
    const exp: u32 = DEFAULT_INITIAL_DELAY_MS << shift;
    return @min(exp, DEFAULT_MAX_DELAY_MS);
}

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
