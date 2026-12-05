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
    decompress_buf: []u8 = &.{},

    pub fn init(gpa: std.mem.Allocator, io: std.Io) NativeDriver {
        return .{
            .gpa = gpa,
            .io = io,
            .client = .{ .allocator = gpa, .io = io },
        };
    }

    pub fn deinit(self: *NativeDriver) void {
        if (self.decompress_buf.len > 0) {
            self.gpa.free(self.decompress_buf);
            self.decompress_buf = &.{};
        }
        self.client.deinit();
    }

    /// Drive a `core.session.Session` start JSON to completion over native HTTP/TLS + `io.sleep`.
    pub fn runSession(self: *NativeDriver, start_req_json: []const u8) !SessionOutcome {
        const sess = try core.session.Session.create(self.gpa, start_req_json);
        defer sess.destroy();

        var reply_buf: ?[]u8 = null;
        defer if (reply_buf) |b| self.gpa.free(b);

        const done_prefix = "{\"kind\":\"done\",\"payload\":";
        const err_prefix = "{\"kind\":\"error\",\"payload\":";

        while (true) {
            const effect_json = try sess.step(reply_buf orelse "");
            if (reply_buf) |b| {
                self.gpa.free(b);
                reply_buf = null;
            }

            // Fast-path terminal effects emitted by `core.ports.writeTerminalEffectJson` without JSON parse/re-stringify!
            if (std.mem.startsWith(u8, effect_json, done_prefix) and
                effect_json.len > done_prefix.len and
                effect_json[effect_json.len - 1] == '}')
            {
                return .{
                    .is_error = false,
                    .payload_json = try self.gpa.dupe(u8, effect_json[done_prefix.len .. effect_json.len - 1]),
                };
            }
            if (std.mem.startsWith(u8, effect_json, err_prefix) and
                effect_json.len > err_prefix.len and
                effect_json[effect_json.len - 1] == '}')
            {
                return .{
                    .is_error = true,
                    .payload_json = try self.gpa.dupe(u8, effect_json[err_prefix.len .. effect_json.len - 1]),
                };
            }

            var parsed = try core.json_util.parseValue(self.gpa, effect_json);
            defer parsed.deinit();

            if (parsed.value != .object) {
                return .{
                    .is_error = true,
                    .payload_json = try self.gpa.dupe(u8, "{\"schema_version\":2,\"ok\":false,\"error\":{\"code\":\"unknown\",\"message\":\"invalid effect from core\"}}"),
                };
            }
            const obj = parsed.value.object;
            const kind = core.json_util.getStr(obj, "kind") orelse "";

            if (std.mem.eql(u8, kind, "done") or std.mem.eql(u8, kind, "error")) {
                const payload_val = obj.get("payload") orelse std.json.Value.null;
                return .{
                    .is_error = std.mem.eql(u8, kind, "error"),
                    .payload_json = try core.json_util.writeValueAlloc(self.gpa, payload_val, .{}),
                };
            }

            if (std.mem.eql(u8, kind, "sleep")) {
                const ms = core.json_util.getInt(obj, "duration_ms") orelse 200;
                const clamped: i64 = @max(1, @min(ms, 60_000));
                try self.io.sleep(.fromMilliseconds(clamped), .awake);
                continue;
            }

            if (std.mem.eql(u8, kind, "http_batch")) {
                const reqs = core.json_util.getArr(obj, "requests") orelse return error.InvalidEffect;
                reply_buf = try self.executeHttpBatch(reqs);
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
        try appendAuthWorkspaceHeaders(self.gpa, &hdrs, &hlen, bearer_token, workspace, &auth_alloc);

        const resp = self.performOneHttp(.POST, remote_url, hdrs[0..hlen], body_json) catch |err| {
            const msg = try std.fmt.allocPrint(
                self.gpa,
                "{{\"schema_version\":2,\"ok\":false,\"error\":{{\"code\":\"network_error\",\"message\":\"remote DO request failed: {s}\"}}}}",
                .{@errorName(err)},
            );
            return .{ .is_error = true, .payload_json = msg };
        };
        defer resp.deinit(self.gpa);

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
        var auth_alloc: ?[]u8 = null;
        defer if (auth_alloc) |a| self.gpa.free(a);
        try appendAuthWorkspaceHeaders(self.gpa, &hdrs, &hlen, bearer_token, workspace, &auth_alloc);

        const resp = self.performOneHttp(.POST, mcp_url, hdrs[0..hlen], jsonrpc_line) catch |err| {
            return try std.fmt.allocPrint(
                self.gpa,
                "{{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{{\"code\":-32603,\"message\":\"remote MCP request failed: {s}\"}}}}",
                .{@errorName(err)},
            );
        };
        defer resp.deinit(self.gpa);

        const trimmed = std.mem.trim(u8, resp.body, " \t\r\n");
        if (resp.status == 202 or resp.status == 204 or trimmed.len == 0) return null;
        return try self.gpa.dupe(u8, trimmed);
    }

    fn executeHttpBatch(self: *NativeDriver, requests: []const std.json.Value) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(self.gpa);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        var ow = core.json_util.ObjWriter.init(&jw);
        try jw.beginObject();
        try jw.objectField("responses");
        try jw.beginArray();

        for (requests) |req_val| {
            if (req_val != .object) continue;
            const ro = req_val.object;
            const id = core.json_util.getInt(ro, "id") orelse 1;
            const method_str = core.json_util.getStr(ro, "method") orelse "POST";
            const url = core.json_util.getStr(ro, "url") orelse "";
            const body = core.json_util.getStr(ro, "body");

            var extra_hdrs: std.ArrayList(std.http.Header) = .empty;
            defer extra_hdrs.deinit(self.gpa);
            if (core.json_util.getArr(ro, "headers")) |hitems| {
                for (hitems) |he| {
                    if (he != .object) continue;
                    const n = core.json_util.getStr(he.object, "name") orelse continue;
                    const v = core.json_util.getStr(he.object, "value") orelse "";
                    try extra_hdrs.append(self.gpa, .{ .name = n, .value = v });
                }
            }

            const method = parseMethod(method_str);
            const result = self.performOneHttp(method, url, extra_hdrs.items, body);
            try jw.beginObject();
            try ow.kvInt("id", id);

            if (result) |ok| {
                defer ok.deinit(self.gpa);
                try ow.kvUsize("status", ok.status);
                try jw.objectField("headers");
                try jw.beginArray();
                for (ok.headers) |h| {
                    try jw.beginObject();
                    try ow.kvStr("name", h.name);
                    try ow.kvStr("value", h.value);
                    try jw.endObject();
                }
                try jw.endArray();
                try ow.kvStr("body", ok.body);
            } else |err| {
                try ow.kvUsize("status", 0);
                try jw.objectField("headers");
                try jw.beginArray();
                try jw.endArray();
                try ow.kvStr("body", "");
                const net_err_msg = try core.json_util.concatSlices(self.gpa, &.{ "native HTTP/TLS error: ", @errorName(err) });
                defer self.gpa.free(net_err_msg);
                try ow.kvStr("network_error", net_err_msg);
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

        fn deinit(self: RawHttpResult, gpa: std.mem.Allocator) void {
            gpa.free(self.body);
            for (self.headers) |h| {
                gpa.free(h.name);
                gpa.free(h.value);
            }
            gpa.free(self.headers);
        }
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

        const needed_decompress: usize = switch (response.head.content_encoding) {
            .identity => 0,
            .zstd => std.compress.zstd.default_window_len,
            .deflate, .gzip => std.compress.flate.max_window_len,
            .compress => return error.UnsupportedCompressionMethod,
        };
        if (needed_decompress > self.decompress_buf.len) {
            const grown = try self.gpa.alloc(u8, needed_decompress);
            if (self.decompress_buf.len > 0) self.gpa.free(self.decompress_buf);
            self.decompress_buf = grown;
        }
        const decompress_buf: []u8 = if (needed_decompress > 0) self.decompress_buf[0..needed_decompress] else &.{};

        var transfer_buf: [8192]u8 = undefined;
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

fn appendAuthWorkspaceHeaders(
    gpa: std.mem.Allocator,
    hdrs: []std.http.Header,
    hlen: *usize,
    bearer_token: ?[]const u8,
    workspace: ?[]const u8,
    auth_alloc: *?[]u8,
) !void {
    if (bearer_token) |tok| {
        if (tok.len > 0) {
            auth_alloc.* = try core.json_util.concatSlices(gpa, &.{ "Bearer ", tok });
            hdrs[hlen.*] = .{ .name = "Authorization", .value = auth_alloc.*.? };
            hlen.* += 1;
        }
    }
    if (workspace) |ws| {
        if (ws.len > 0) {
            hdrs[hlen.*] = .{ .name = "X-Lebop-Workspace", .value = ws };
            hlen.* += 1;
        }
    }
}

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

test "NativeDriver compiles all methods and fast-paths terminal Session effects" {
    std.testing.refAllDecls(NativeDriver);

    var driver = NativeDriver.init(std.testing.allocator, std.testing.io);
    defer driver.deinit();

    // Terminal `done` fast-path (pure Sans-IO lint.text, zero HTTP)
    const ok_res = try driver.runSession(
        \\{"op":"lint.text","surface":"mcp","arguments":{"content":"Para\n---","fix":true}}
    );
    defer std.testing.allocator.free(ok_res.payload_json);
    try std.testing.expect(!ok_res.is_error);
    try std.testing.expect(std.mem.find(u8, ok_res.payload_json, "\"fixed\":true") != null);

    // Terminal `error` fast-path (invalid arguments)
    const err_res = try driver.runSession(
        \\{"op":"issues.get","surface":"cli","arguments":{"bogus":true}}
    );
    defer std.testing.allocator.free(err_res.payload_json);
    try std.testing.expect(err_res.is_error);
    try std.testing.expect(std.mem.find(u8, err_res.payload_json, "\"invalid_arguments\"") != null);
}
