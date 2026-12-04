const std = @import("std");
const core = @import("lebop_core");

pub const SessionOutcome = struct {
    is_error: bool,
    payload_json: []u8,
};

/// Persistent native HTTP/TLS driver backed by Zig's `std.http.Client` (keep-alive pool + pure-Zig TLS 1.3).
/// Reuse one instance across a long-lived `lebop mcp` session to keep TCP+TLS connections warm!
pub const NativeDriver = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    client: std.http.Client,

    pub fn init(gpa: std.mem.Allocator, io: std.Io) NativeDriver {
        return .{
            .gpa = gpa,
            .io = io,
            .client = .{ .allocator = gpa, .io = io },
        };
    }

    pub fn deinit(self: *NativeDriver) void {
        self.client.deinit();
    }

    /// Drive a `core.session.Session` start JSON to completion over native HTTP/TLS + `io.sleep`.
    pub fn runSession(self: *NativeDriver, start_req_json: []const u8) !SessionOutcome {
        const sess = try core.session.Session.create(self.gpa, start_req_json);
        defer sess.destroy();

        var reply_buf: ?[]u8 = null;
        defer if (reply_buf) |b| self.gpa.free(b);

        while (true) {
            const effect_json = try sess.step(reply_buf orelse "");
            if (reply_buf) |b| {
                self.gpa.free(b);
                reply_buf = null;
            }

            var parsed = try std.json.parseFromSlice(std.json.Value, self.gpa, effect_json, .{});
            defer parsed.deinit();

            if (parsed.value != .object) {
                return .{
                    .is_error = true,
                    .payload_json = try self.gpa.dupe(u8, "{\"schema_version\":2,\"ok\":false,\"error\":{\"code\":\"unknown\",\"message\":\"invalid effect from core\"}}"),
                };
            }
            const obj = parsed.value.object;
            const kind = getStr(obj, "kind") orelse "";

            if (std.mem.eql(u8, kind, "done") or std.mem.eql(u8, kind, "error")) {
                const payload_val = obj.get("payload") orelse std.json.Value.null;
                var out: std.Io.Writer.Allocating = .init(self.gpa);
                errdefer out.deinit();
                try std.json.Stringify.value(payload_val, .{}, &out.writer);
                return .{
                    .is_error = std.mem.eql(u8, kind, "error"),
                    .payload_json = try out.toOwnedSlice(),
                };
            }

            if (std.mem.eql(u8, kind, "sleep")) {
                const ms = getInt(obj, "duration_ms") orelse 200;
                const clamped: i64 = @max(1, @min(ms, 60_000));
                try self.io.sleep(.fromMilliseconds(clamped), .awake);
                continue;
            }

            if (std.mem.eql(u8, kind, "http_batch")) {
                const reqs_val = obj.get("requests") orelse return error.InvalidEffect;
                if (reqs_val != .array) return error.InvalidEffect;
                reply_buf = try self.executeHttpBatch(reqs_val.array.items);
                continue;
            }

            return error.UnknownEffect;
        }
    }

    /// Execute one remote RPC HTTP call (used by CLI `--remote <url>` mode pointing at `LebopWorkspaceDO`).
    pub fn postRemoteRpc(
        self: *NativeDriver,
        remote_url: []const u8,
        bearer_token: ?[]const u8,
        workspace: ?[]const u8,
        body_json: []const u8,
    ) !SessionOutcome {
        var hdrs: [4]std.http.Header = undefined;
        var hlen: usize = 0;
        hdrs[hlen] = .{ .name = "Content-Type", .value = "application/json" };
        hlen += 1;
        hdrs[hlen] = .{ .name = "Accept", .value = "application/json" };
        hlen += 1;
        var auth_alloc: ?[]u8 = null;
        defer if (auth_alloc) |a| self.gpa.free(a);
        if (bearer_token) |tok| {
            if (tok.len > 0) {
                auth_alloc = try std.fmt.allocPrint(self.gpa, "Bearer {s}", .{tok});
                hdrs[hlen] = .{ .name = "Authorization", .value = auth_alloc.? };
                hlen += 1;
            }
        }
        if (workspace) |ws| {
            if (ws.len > 0) {
                hdrs[hlen] = .{ .name = "X-Lebop-Workspace", .value = ws };
                hlen += 1;
            }
        }

        const resp = self.performOneHttp(.POST, remote_url, hdrs[0..hlen], body_json) catch |err| {
            const msg = try std.fmt.allocPrint(
                self.gpa,
                "{{\"schema_version\":2,\"ok\":false,\"error\":{{\"code\":\"network_error\",\"message\":\"remote DO request failed: {s}\"}}}}",
                .{@errorName(err)},
            );
            return .{ .is_error = true, .payload_json = msg };
        };
        defer {
            self.gpa.free(resp.body);
            for (resp.headers) |h| {
                self.gpa.free(h.name);
                self.gpa.free(h.value);
            }
            self.gpa.free(resp.headers);
        }

        const is_err = resp.status >= 400 or std.mem.find(u8, resp.body, "\"ok\":false") != null;
        return .{
            .is_error = is_err,
            .payload_json = try self.gpa.dupe(u8, resp.body),
        };
    }

    /// Forward one raw MCP JSON-RPC frame to a remote Streamable HTTP MCP endpoint (`LebopWorkspaceDO /mcp`).
    /// Returns `null` when the remote returns 202/204 with empty body (JSON-RPC notification).
    pub fn postRemoteMcp(
        self: *NativeDriver,
        mcp_url: []const u8,
        bearer_token: ?[]const u8,
        profile_name: []const u8,
        read_only: bool,
        workspace: ?[]const u8,
        jsonrpc_line: []const u8,
    ) !?[]u8 {
        var hdrs: [6]std.http.Header = undefined;
        var hlen: usize = 0;
        hdrs[hlen] = .{ .name = "Content-Type", .value = "application/json" };
        hlen += 1;
        hdrs[hlen] = .{ .name = "Accept", .value = "application/json" };
        hlen += 1;
        hdrs[hlen] = .{ .name = "X-Lebop-Profile", .value = profile_name };
        hlen += 1;
        if (read_only) {
            hdrs[hlen] = .{ .name = "X-Lebop-Mode", .value = "read_only" };
            hlen += 1;
        }
        if (workspace) |ws| {
            if (ws.len > 0) {
                hdrs[hlen] = .{ .name = "X-Lebop-Workspace", .value = ws };
                hlen += 1;
            }
        }
        var auth_alloc: ?[]u8 = null;
        defer if (auth_alloc) |a| self.gpa.free(a);
        if (bearer_token) |tok| {
            if (tok.len > 0) {
                auth_alloc = try std.fmt.allocPrint(self.gpa, "Bearer {s}", .{tok});
                hdrs[hlen] = .{ .name = "Authorization", .value = auth_alloc.? };
                hlen += 1;
            }
        }

        const resp = self.performOneHttp(.POST, mcp_url, hdrs[0..hlen], jsonrpc_line) catch |err| {
            return try std.fmt.allocPrint(
                self.gpa,
                "{{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{{\"code\":-32603,\"message\":\"remote MCP request failed: {s}\"}}}}",
                .{@errorName(err)},
            );
        };
        defer {
            self.gpa.free(resp.body);
            for (resp.headers) |h| {
                self.gpa.free(h.name);
                self.gpa.free(h.value);
            }
            self.gpa.free(resp.headers);
        }

        const trimmed = std.mem.trim(u8, resp.body, " \t\r\n");
        if (resp.status == 202 or resp.status == 204 or trimmed.len == 0) return null;
        return try self.gpa.dupe(u8, trimmed);
    }

    fn executeHttpBatch(self: *NativeDriver, requests: []const std.json.Value) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(self.gpa);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("responses");
        try jw.beginArray();

        for (requests) |req_val| {
            if (req_val != .object) continue;
            const ro = req_val.object;
            const id = getInt(ro, "id") orelse 1;
            const method_str = getStr(ro, "method") orelse "POST";
            const url = getStr(ro, "url") orelse "";
            const body = getStr(ro, "body");

            var extra_hdrs: std.ArrayList(std.http.Header) = .empty;
            defer extra_hdrs.deinit(self.gpa);
            if (ro.get("headers")) |hv| {
                if (hv == .array) {
                    for (hv.array.items) |he| {
                        if (he != .object) continue;
                        const n = getStr(he.object, "name") orelse continue;
                        const v = getStr(he.object, "value") orelse "";
                        try extra_hdrs.append(self.gpa, .{ .name = n, .value = v });
                    }
                }
            }

            const method = parseMethod(method_str);
            const result = self.performOneHttp(method, url, extra_hdrs.items, body);
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(id);

            if (result) |ok| {
                defer {
                    self.gpa.free(ok.body);
                    for (ok.headers) |h| {
                        self.gpa.free(h.name);
                        self.gpa.free(h.value);
                    }
                    self.gpa.free(ok.headers);
                }
                try jw.objectField("status");
                try jw.write(ok.status);
                try jw.objectField("headers");
                try jw.beginArray();
                for (ok.headers) |h| {
                    try jw.beginObject();
                    try jw.objectField("name");
                    try jw.write(h.name);
                    try jw.objectField("value");
                    try jw.write(h.value);
                    try jw.endObject();
                }
                try jw.endArray();
                try jw.objectField("body");
                try jw.write(ok.body);
            } else |err| {
                try jw.objectField("status");
                try jw.write(@as(u16, 0));
                try jw.objectField("headers");
                try jw.beginArray();
                try jw.endArray();
                try jw.objectField("body");
                try jw.write("");
                try jw.objectField("network_error");
                const net_err_msg = try std.fmt.allocPrint(self.gpa, "native HTTP/TLS error: {s}", .{@errorName(err)});
                defer self.gpa.free(net_err_msg);
                try jw.write(net_err_msg);
            }
            try jw.endObject();
        }

        try jw.endArray();
        try jw.endObject();
        return out.toOwnedSlice();
    }

    const RawHttpResult = struct {
        status: u16,
        headers: []core.ports.Header,
        body: []u8,
    };

    fn performOneHttp(
        self: *NativeDriver,
        method: std.http.Method,
        url: []const u8,
        headers: []const std.http.Header,
        payload: ?[]const u8,
    ) !RawHttpResult {
        const uri = try std.Uri.parse(url);
        var req = try self.client.request(method, uri, .{
            .redirect_behavior = if (payload == null) .init(3) else .unhandled,
            .extra_headers = headers,
            .keep_alive = true,
        });
        defer req.deinit();

        if (payload) |body| {
            req.transfer_encoding = .{ .content_length = body.len };
            var bw = try req.sendBodyUnflushed(&.{});
            try bw.writer.writeAll(body);
            try bw.end();
            try req.connection.?.flush();
        } else {
            try req.sendBodiless();
        }

        var redirect_buf: [8192]u8 = undefined;
        var response = try req.receiveHead(&redirect_buf);

        const status: u16 = @backingInt(response.head.status);

        // CRITICAL (Zig 0.17.1): capture response headers BEFORE calling response.readerDecompressing(),
        // because creating the body reader invalidates response.head string slices!
        var captured_hdrs: std.ArrayList(core.ports.Header) = .empty;
        errdefer {
            for (captured_hdrs.items) |h| {
                self.gpa.free(h.name);
                self.gpa.free(h.value);
            }
            captured_hdrs.deinit(self.gpa);
        }
        var hit = response.head.iterateHeaders();
        while (hit.next()) |h| {
            // Keep rate-limit, retry-after, and content-type headers (skip irrelevant headers to save allocs).
            if (isUsefulHeader(h.name)) {
                try captured_hdrs.append(self.gpa, .{
                    .name = try self.gpa.dupe(u8, h.name),
                    .value = try self.gpa.dupe(u8, h.value),
                });
            }
        }

        const decompress_buf: []u8 = switch (response.head.content_encoding) {
            .identity => &.{},
            .zstd => try self.gpa.alloc(u8, std.compress.zstd.default_window_len),
            .deflate, .gzip => try self.gpa.alloc(u8, std.compress.flate.max_window_len),
            .compress => return error.UnsupportedCompressionMethod,
        };
        defer if (decompress_buf.len > 0) self.gpa.free(decompress_buf);

        var transfer_buf: [64]u8 = undefined;
        var decompress: std.http.Decompress = undefined;
        const reader = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);

        var body_out: std.Io.Writer.Allocating = .init(self.gpa);
        errdefer body_out.deinit();
        _ = reader.streamRemaining(&body_out.writer) catch |err| switch (err) {
            error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
            else => |e| return e,
        };

        return .{
            .status = status,
            .headers = try captured_hdrs.toOwnedSlice(self.gpa),
            .body = try body_out.toOwnedSlice(),
        };
    }
};

fn parseMethod(s: []const u8) std.http.Method {
    if (std.ascii.eqlIgnoreCase(s, "GET")) return .GET;
    if (std.ascii.eqlIgnoreCase(s, "PUT")) return .PUT;
    if (std.ascii.eqlIgnoreCase(s, "DELETE")) return .DELETE;
    if (std.ascii.eqlIgnoreCase(s, "PATCH")) return .PATCH;
    if (std.ascii.eqlIgnoreCase(s, "HEAD")) return .HEAD;
    return .POST;
}

fn isUsefulHeader(name: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(name, "x-ratelimit-") or
        std.ascii.eqlIgnoreCase(name, "x-complexity") or
        std.ascii.eqlIgnoreCase(name, "retry-after") or
        std.ascii.eqlIgnoreCase(name, "content-type");
}

fn getStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn getInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |n| n,
        else => null,
    };
}
