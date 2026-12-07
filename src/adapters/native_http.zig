const std = @import("std");
const core = @import("lebop_core");
const native_fs = @import("native_fs.zig");
const local_ops = @import("local_ops.zig");

/// Maximum response body size (decompressed) accepted by `NativeDriver` (16 MiB).
pub const MAX_HTTP_BODY_BYTES: usize = 16 * 1024 * 1024;

pub const SessionOutcome = struct {
    is_error: bool,
    payload_json: []u8,
};

/// Persistent native HTTP/TLS driver backed by Zig's `std.http.Client` (keep-alive pool + pure-Zig TLS 1.3).
/// Reuse one instance across a long-lived `lebop mcp` session or embedded `Client` to keep TCP+TLS
/// connections warm and enforce cross-session rate-limit governance.
pub const NativeDriver = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    client: std.http.Client,
    decompress_buf: []u8 = &.{},
    governor: core.rate_limit.Governor = .{},
    rng_seed: u64 = 0x9e3779b97f4a7c15,
    max_body_bytes: usize = MAX_HTTP_BODY_BYTES,
    /// Optional Cloudflare Access Service Token headers for `--remote` Workers behind Access.
    cf_access_client_id: ?[]const u8 = null,
    cf_access_client_secret: ?[]const u8 = null,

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

    fn nowMs(self: *const NativeDriver) i64 {
        return @intCast(@divTrunc(std.Io.Clock.real.now(self.io).nanoseconds, std.time.ns_per_ms));
    }

    fn nextRngSeed(self: *NativeDriver) u64 {
        self.rng_seed +%= 0x9e3779b97f4a7c15;
        if (self.rng_seed == 0) self.rng_seed = 0x9e3779b97f4a7c15;
        return self.rng_seed;
    }

    /// Drive a typed `core.session.StartRequest` to completion via zero-copy `stepTyped`
    /// (zero JSON serialization of HTTP requests/responses).
    pub fn runSessionTyped(self: *NativeDriver, req: core.session.StartRequest) !SessionOutcome {
        var typed_req = req;
        if (typed_req.now_ms == 0) typed_req.now_ms = self.nowMs();
        if (typed_req.rng_seed == 0) typed_req.rng_seed = self.nextRngSeed();

        const sess = try core.session.Session.createTyped(self.gpa, typed_req);
        defer sess.destroy();
        return self.driveSession(sess);
    }

    /// Backward-compatible JSON-start `Session` runner that still drives the FSM via zero-copy `stepTyped`.
    pub fn runSession(self: *NativeDriver, start_req_json: []const u8) !SessionOutcome {
        const sess = try core.session.Session.create(self.gpa, start_req_json);
        defer sess.destroy();
        if (sess.now_ms == 0) sess.now_ms = self.nowMs();
        if (sess.rng_seed == 0) sess.rng_seed = self.nextRngSeed();
        return self.driveSession(sess);
    }

    fn driveSession(self: *NativeDriver, sess: *core.session.Session) !SessionOutcome {
        var step_input: core.ports.StepInput = .start;
        var batch_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer batch_arena.deinit();

        var step_count: u16 = 0;
        while (step_count < core.ports.MAX_SESSION_STEPS) : (step_count += 1) {
            const prev_was_http = (step_input == .http_responses);
            const prev_had_429: bool = switch (step_input) {
                .http_responses => |hr| blk: {
                    var hit = false;
                    for (hr.responses) |r| {
                        if (r.status == 429) {
                            hit = true;
                            break;
                        }
                    }
                    break :blk hit;
                },
                else => false,
            };

            const eff = try sess.stepTyped(step_input);
            // Release previous HTTP batch response buffers immediately after `stepTyped` consumes them.
            _ = batch_arena.reset(.retain_capacity);

            if (prev_was_http) {
                const obs_now = self.nowMs();
                self.governor.observe(sess.telemetry, obs_now);
                if (prev_had_429) {
                    const cooldown_ms: u32 = switch (eff) {
                        .sleep_ms => |ms| ms,
                        else => core.rate_limit.DEFAULT_INITIAL_DELAY_MS,
                    };
                    self.governor.recordRateLimited(cooldown_ms, obs_now);
                }
            }

            switch (eff) {
                .done => |payload| {
                    return .{
                        .is_error = false,
                        .payload_json = try self.gpa.dupe(u8, payload),
                    };
                },
                .err => |payload| {
                    return .{
                        .is_error = true,
                        .payload_json = try self.gpa.dupe(u8, payload),
                    };
                },
                .sleep_ms => |ms| {
                    const clamped: i64 = @max(1, @min(@as(i64, ms), core.rate_limit.DEFAULT_MAX_RATE_LIMIT_DELAY_MS));
                    try self.io.sleep(.fromMilliseconds(clamped), .awake);
                    step_input = .{ .slept = .{ .now_ms = self.nowMs() } };
                },
                .http_batch => |reqs| {
                    std.debug.assert(reqs.len <= core.ports.MAX_BATCH_SIZE);
                    const pre_now = self.nowMs();
                    const throttle_ms = self.governor.nextDelayMs(pre_now, self.nextRngSeed());
                    if (throttle_ms > 0) {
                        try self.io.sleep(.fromMilliseconds(@intCast(throttle_ms)), .awake);
                    }
                    const responses = try self.executeHttpBatchTyped(batch_arena.allocator(), reqs);
                    step_input = .{ .http_responses = .{
                        .responses = responses,
                        .now_ms = self.nowMs(),
                    } };
                },
            }
        }

        return .{
            .is_error = true,
            .payload_json = try core.json_util.errJson(
                self.gpa,
                .validation_error,
                "session exceeded maximum step limit",
                "check for infinite retry loops or malformed host responses",
            ),
        };
    }

    /// Execute one remote RPC HTTP call (used by CLI `--remote <url>` mode pointing at `LebopWorkspaceDO`).
    pub fn postRemoteRpc(
        self: *NativeDriver,
        remote_url: []const u8,
        bearer_token: ?[]const u8,
        workspace: ?[]const u8,
        body_json: []const u8,
    ) !SessionOutcome {
        var hdrs: [6]std.http.Header = undefined;
        var hlen: usize = 0;
        hdrs[hlen] = .{ .name = "Content-Type", .value = "application/json" };
        hlen += 1;
        hdrs[hlen] = .{ .name = "Accept", .value = "application/json" };
        hlen += 1;
        var auth_alloc: ?[]u8 = null;
        defer if (auth_alloc) |a| self.gpa.free(a);
        try appendAuthWorkspaceHeaders(self.gpa, &hdrs, &hlen, bearer_token, workspace, self.cf_access_client_id, self.cf_access_client_secret, &auth_alloc);

        const resp = self.performOneHttp(self.gpa, .POST, remote_url, hdrs[0..hlen], body_json) catch |err| {
            const msg = try std.fmt.allocPrint(
                self.gpa,
                "{{\"schema_version\":2,\"ok\":false,\"error\":{{\"code\":\"network_error\",\"message\":\"remote DO request failed: {s}\"}}}}",
                .{@errorName(err)},
            );
            return .{ .is_error = true, .payload_json = msg };
        };
        defer resp.deinit(self.gpa);

        const is_err = isRemoteRpcError(self.gpa, resp.status, resp.body);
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
        var hdrs: [8]std.http.Header = undefined;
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
        try appendAuthWorkspaceHeaders(self.gpa, &hdrs, &hlen, bearer_token, workspace, self.cf_access_client_id, self.cf_access_client_secret, &auth_alloc);

        const resp = self.performOneHttp(self.gpa, .POST, mcp_url, hdrs[0..hlen], jsonrpc_line) catch |err| {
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

    fn executeHttpBatchTyped(
        self: *NativeDriver,
        arena: std.mem.Allocator,
        requests: []const core.ports.HttpRequest,
    ) ![]core.ports.HttpResponse {
        std.debug.assert(requests.len <= core.ports.MAX_BATCH_SIZE);
        const responses = try arena.alloc(core.ports.HttpResponse, requests.len);

        for (requests, 0..) |req, idx| {
            var stack_hdrs: [16]std.http.Header = undefined;
            const extra_hdrs: []std.http.Header = if (req.headers.len <= stack_hdrs.len)
                stack_hdrs[0..req.headers.len]
            else
                try arena.alloc(std.http.Header, req.headers.len);

            for (req.headers, 0..) |h, hi| {
                extra_hdrs[hi] = .{ .name = h.name, .value = h.value };
            }

            const method = parseMethod(req.method);
            if (self.performOneHttp(arena, method, req.url, extra_hdrs, req.body)) |ok| {
                responses[idx] = .{
                    .id = req.id,
                    .status = ok.status,
                    .headers = ok.headers,
                    .body = ok.body,
                    .network_error = null,
                };
            } else |err| {
                responses[idx] = .{
                    .id = req.id,
                    .status = 0,
                    .headers = &.{},
                    .body = "",
                    .network_error = try core.json_util.concatSlices(arena, &.{ "native HTTP/TLS error: ", @errorName(err) }),
                };
            }
        }
        return responses;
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
        res_alloc: std.mem.Allocator,
        method: std.http.Method,
        url: []const u8,
        headers: []const std.http.Header,
        payload: ?[]const u8,
    ) !RawHttpResult {
        const uri = try std.Uri.parse(url);
        var req = try self.client.request(method, uri, .{
            .redirect_behavior = if (payload == null) .init(3) else .unhandled,
            .headers = .{
                // Advertise gzip/deflate only — deliberately omit zstd so `std.compress.zstd` is never linked.
                .accept_encoding = .{ .override = "gzip, deflate" },
            },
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
        const content_encoding = response.head.content_encoding;
        const content_length = response.head.content_length;

        // CRITICAL (Zig 0.17.1): capture response headers BEFORE calling `response.reader()`,
        // because creating the body reader invalidates `response.head` string slices!
        var captured_hdrs: std.ArrayList(core.ports.Header) = .empty;
        errdefer {
            for (captured_hdrs.items) |h| {
                res_alloc.free(h.name);
                res_alloc.free(h.value);
            }
            captured_hdrs.deinit(res_alloc);
        }
        var hit = response.head.iterateHeaders();
        while (hit.next()) |h| {
            // Keep rate-limit, retry-after, and content-type headers (skip irrelevant headers to save allocs).
            if (isUsefulHeader(h.name)) {
                try captured_hdrs.append(res_alloc, .{
                    .name = try res_alloc.dupe(u8, h.name),
                    .value = try res_alloc.dupe(u8, h.value),
                });
            }
        }

        // Fast-fail oversized uncompressed responses before reading body bytes.
        if (content_encoding == .identity) {
            if (content_length) |cl| {
                if (cl > self.max_body_bytes) {
                    if (req.connection) |conn| conn.closing = true;
                    return error.ResponseTooLarge;
                }
            }
        }

        const needed_decompress: usize = switch (content_encoding) {
            .identity => 0,
            .deflate, .gzip => std.compress.flate.max_window_len,
            .zstd, .compress => {
                if (req.connection) |conn| conn.closing = true;
                return error.UnsupportedCompressionMethod;
            },
        };
        if (needed_decompress > self.decompress_buf.len) {
            const grown = try self.gpa.alloc(u8, needed_decompress);
            if (self.decompress_buf.len > 0) self.gpa.free(self.decompress_buf);
            self.decompress_buf = grown;
        }
        const decompress_buf: []u8 = if (needed_decompress > 0) self.decompress_buf[0..needed_decompress] else &.{};

        var transfer_buf: [8192]u8 = undefined;
        const raw_reader = response.reader(&transfer_buf);

        const body = readBodyBounded(res_alloc, raw_reader, content_encoding, decompress_buf, self.max_body_bytes) catch |err| switch (err) {
            error.ResponseTooLarge => {
                // Close connection instead of draining an arbitrarily huge body in `req.deinit()`.
                if (req.connection) |conn| conn.closing = true;
                return error.ResponseTooLarge;
            },
            error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
            else => |e| return e,
        };

        return .{
            .status = status,
            .headers = try captured_hdrs.toOwnedSlice(res_alloc),
            .body = body,
        };
    }
};

/// Batteries-included configuration for native Zig embedders constructing `Client`.
/// Requires zero `std.process.Environ.Map` or global environment access.
pub const ClientConfig = struct {
    token: []const u8 = "",
    workspace: ?[]const u8 = null,
    api_url: []const u8 = core.version.DEFAULT_LINEAR_API_URL,
    allow_custom_api_url: bool = false,
    home_dir: ?[]const u8 = null,
    lebop_home: ?[]const u8 = null,
    base_dir: ?std.Io.Dir = null,
    surface: core.session.Surface = .rpc,
    read_only_policy: bool = false,
    omit_nulls: bool = false,
    actionable_next_only: bool = false,
    max_body_bytes: usize = MAX_HTTP_BODY_BYTES,
};

/// Per-call overrides for `Client.invoke`.
pub const InvokeOptions = struct {
    workspace: ?[]const u8 = null,
    surface: ?core.session.Surface = null,
    read_only_policy: ?bool = null,
    omit_nulls: ?bool = null,
    actionable_next_only: ?bool = null,
    allow_partial_errors: bool = false,
};

/// Batteries-included native Zig facade holding a warm `NativeDriver` (HTTP/TLS pool +
/// cross-session rate-limit governor) and an explicit `native_fs.Store`.
pub const Client = struct {
    gpa: std.mem.Allocator,
    driver: NativeDriver,
    store: native_fs.Store,
    cfg: ClientConfig,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, cfg: ClientConfig) Client {
        var driver = NativeDriver.init(gpa, io);
        driver.max_body_bytes = cfg.max_body_bytes;
        const store = native_fs.Store.initExplicit(io, cfg.base_dir orelse std.Io.Dir.cwd(), .{
            .lebop_home = cfg.lebop_home,
            .home_dir = cfg.home_dir,
            .env_api_key = if (cfg.token.len > 0) cfg.token else null,
            .env_workspace = cfg.workspace,
            .env_api_url = if (cfg.api_url.len > 0 and !std.mem.eql(u8, cfg.api_url, core.version.DEFAULT_LINEAR_API_URL)) cfg.api_url else null,
            .allow_custom_api_url = cfg.allow_custom_api_url,
        });
        return .{
            .gpa = gpa,
            .driver = driver,
            .store = store,
            .cfg = cfg,
        };
    }

    pub fn deinit(self: *Client) void {
        self.driver.deinit();
    }

    /// Execute any typed `core.session.StartRequest` using this client's warm driver and default config.
    pub fn runSession(self: *Client, req: core.session.StartRequest) !SessionOutcome {
        var resolved = req;
        if (resolved.token.len == 0 and self.cfg.token.len > 0) resolved.token = self.cfg.token;
        if (resolved.workspace == null) resolved.workspace = self.cfg.workspace;
        if (resolved.api_url.len == 0 or std.mem.eql(u8, resolved.api_url, core.version.DEFAULT_LINEAR_API_URL)) {
            resolved.api_url = self.cfg.api_url;
        }
        return self.driver.runSessionTyped(resolved);
    }

    /// Invoke any lebop operation (pure Sans-IO, local-FS, or live Linear GraphQL) with typed args.
    pub fn invoke(
        self: *Client,
        op_name: []const u8,
        args_val: std.json.Value,
        opts: InvokeOptions,
    ) !SessionOutcome {
        const effective_ws = opts.workspace orelse self.cfg.workspace;
        const effective_surface = opts.surface orelse self.cfg.surface;
        const effective_ro = opts.read_only_policy orelse self.cfg.read_only_policy;

        var arena_impl = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_impl.deinit();
        const arena = arena_impl.allocator();

        const resolved_auth: native_fs.ResolvedAuth = if (self.cfg.token.len > 0)
            .{
                .token = self.cfg.token,
                .workspace = effective_ws,
                .api_url = self.cfg.api_url,
            }
        else
            self.store.resolveAuth(arena, effective_ws) catch .{
                .token = "",
                .workspace = effective_ws,
                .api_url = self.cfg.api_url,
            };

        if (core.ops.findByOpOrTool(op_name)) |spec| {
            if (local_ops.isLocalOp(spec.id) and args_val == .object) {
                if ((try core.ops.validateArgs(arena, spec, args_val)) == null) {
                    if (try local_ops.tryHandleLocalOpWithStore(
                        self.gpa,
                        arena,
                        self.store,
                        &self.driver,
                        resolved_auth,
                        spec,
                        args_val.object,
                        effective_surface == .mcp,
                        effective_ro,
                    )) |local_res| {
                        return local_res;
                    }
                }
            }
        }

        return self.driver.runSessionTyped(.{
            .op_name = op_name,
            .args = args_val,
            .token = resolved_auth.token,
            .workspace = resolved_auth.workspace,
            .api_url = resolved_auth.api_url,
            .surface = effective_surface,
            .read_only_policy = effective_ro,
            .omit_nulls = opts.omit_nulls orelse self.cfg.omit_nulls,
            .actionable_next_only = opts.actionable_next_only orelse self.cfg.actionable_next_only,
            .allow_partial_errors = opts.allow_partial_errors,
        });
    }
};

/// Read and optionally decompress an HTTP body stream enforcing a strict `max_body_bytes` cap
/// on the final decompressed output (mitigating both huge responses and gzip bombs).
/// Deliberately omits `std.compress.zstd`.
pub fn readBodyBounded(
    alloc: std.mem.Allocator,
    raw_reader: *std.Io.Reader,
    content_encoding: std.http.ContentEncoding,
    decompress_buf: []u8,
    max_body_bytes: usize,
) ![]u8 {
    const bounded_cap: usize = @min(max_body_bytes, std.math.maxInt(usize) - 1);
    switch (content_encoding) {
        .identity => {
            return raw_reader.allocRemaining(alloc, .limited(bounded_cap)) catch |err| switch (err) {
                error.StreamTooLong => return error.ResponseTooLarge,
                else => |e| return e,
            };
        },
        .gzip, .deflate => {
            const container: std.compress.flate.Container = if (content_encoding == .gzip) .gzip else .zlib;
            var decomp = std.compress.flate.Decompress.init(raw_reader, container, decompress_buf);
            return decomp.reader.allocRemaining(alloc, .limited(bounded_cap)) catch |err| switch (err) {
                error.StreamTooLong => return error.ResponseTooLarge,
                error.ReadFailed => return decomp.err orelse error.ReadFailed,
                else => |e| return e,
            };
        },
        .zstd, .compress => return error.UnsupportedCompressionMethod,
    }
}

/// Strictly classify remote RPC HTTP errors by HTTP status or top-level JSON `"ok": false`
/// (avoids false positives when nested issue text literally contains `"ok":false`).
pub fn isRemoteRpcError(gpa: std.mem.Allocator, status: u16, body: []const u8) bool {
    if (status >= 400) return true;
    var parsed = core.json_util.parseValue(gpa, body) catch return false;
    defer parsed.deinit();
    if (parsed.value == .object) {
        if (core.json_util.getBool(parsed.value.object, "ok")) |ok_val| {
            return !ok_val;
        }
    }
    return false;
}

fn appendAuthWorkspaceHeaders(
    gpa: std.mem.Allocator,
    hdrs: []std.http.Header,
    hlen: *usize,
    bearer_token: ?[]const u8,
    workspace: ?[]const u8,
    cf_access_client_id: ?[]const u8,
    cf_access_client_secret: ?[]const u8,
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
    if (cf_access_client_id) |cid| {
        if (cf_access_client_secret) |csec| {
            if (cid.len > 0 and csec.len > 0) {
                hdrs[hlen.*] = .{ .name = "CF-Access-Client-Id", .value = cid };
                hlen.* += 1;
                hdrs[hlen.*] = .{ .name = "CF-Access-Client-Secret", .value = csec };
                hlen.* += 1;
            }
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

test "NativeDriver compiles all methods and drives typed & JSON sessions zero-copy" {
    std.testing.refAllDecls(NativeDriver);
    std.testing.refAllDecls(Client);

    var driver = NativeDriver.init(std.testing.allocator, std.testing.io);
    defer driver.deinit();

    // 1. Legacy JSON-start wrapper still executes via stepTyped.
    const ok_res = try driver.runSession(
        \\{"op":"lint.text","surface":"mcp","arguments":{"content":"Para\n---","fix":true}}
    );
    defer std.testing.allocator.free(ok_res.payload_json);
    try std.testing.expect(!ok_res.is_error);
    try std.testing.expect(std.mem.find(u8, ok_res.payload_json, "\"fixed\":true") != null);

    // 2. Typed StartRequest fast-path (zero JSON serialization of StartRequest / args).
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();
    var args_obj: std.json.ObjectMap = .empty;
    try args_obj.put(arena, "content", .{ .string = "Para\n---" });
    try args_obj.put(arena, "fix", .{ .bool = true });

    const typed_ok = try driver.runSessionTyped(.{
        .op_name = "lint.text",
        .surface = .rpc,
        .args = .{ .object = args_obj },
    });
    defer std.testing.allocator.free(typed_ok.payload_json);
    try std.testing.expect(!typed_ok.is_error);
    try std.testing.expect(std.mem.find(u8, typed_ok.payload_json, "\"fixed\":true") != null);

    // 3. Terminal error path (invalid arguments).
    const err_res = try driver.runSession(
        \\{"op":"issues.get","surface":"cli","arguments":{"bogus":true}}
    );
    defer std.testing.allocator.free(err_res.payload_json);
    try std.testing.expect(err_res.is_error);
    try std.testing.expect(std.mem.find(u8, err_res.payload_json, "\"invalid_arguments\"") != null);
}

test "isRemoteRpcError inspects top-level JSON ok field without substring false positives" {
    const gpa = std.testing.allocator;

    // Issue body literally containing `"ok":false` while top-level `"ok":true` MUST NOT be flagged as error!
    const false_positive_body =
        \\{"schema_version":2,"ok":true,"issue":{"identifier":"LEB-1","description":"Repro payload: {\"ok\":false,\"code\":\"foo\"}"}}
    ;
    try std.testing.expect(!isRemoteRpcError(gpa, 200, false_positive_body));

    // Top-level `"ok":false` with HTTP 200 MUST be flagged as error.
    const real_err_body =
        \\{"schema_version":2,"ok":false,"error":{"code":"not_found","message":"missing"}}
    ;
    try std.testing.expect(isRemoteRpcError(gpa, 200, real_err_body));

    // HTTP >= 400 is always an error regardless of body.
    try std.testing.expect(isRemoteRpcError(gpa, 500, "{\"ok\":true}"));
    try std.testing.expect(isRemoteRpcError(gpa, 404, "not found"));

    // Non-error 200 without `ok` key is not treated as error.
    try std.testing.expect(!isRemoteRpcError(gpa, 200, "{\"schema_version\":2,\"items\":[]}"));
}

test "readBodyBounded enforces MAX_HTTP_BODY_BYTES and supports gzip/deflate without zstd" {
    const gpa = std.testing.allocator;
    const expected = "{\"schema_version\":2,\"ok\":true,\"data\":\"hello gzip world!\"}";

    // 1. Identity exact boundary succeeds; limit + 1 returns error.ResponseTooLarge.
    {
        var r_exact = std.Io.Reader.fixed("12345");
        const ok = try readBodyBounded(gpa, &r_exact, .identity, &.{}, 5);
        defer gpa.free(ok);
        try std.testing.expectEqualStrings("12345", ok);

        var r_over = std.Io.Reader.fixed("123456");
        try std.testing.expectError(error.ResponseTooLarge, readBodyBounded(gpa, &r_over, .identity, &.{}, 5));
    }

    const decomp_buf = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(decomp_buf);

    // 2. Real RFC 1952 gzip decompression succeeds.
    const gzip_hello = [_]u8{
        0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0xff, 0xab, 0x56, 0x2a, 0x4e, 0xce, 0x48,
        0xcd, 0x4d, 0x8c, 0x2f, 0x4b, 0x2d, 0x2a, 0xce, 0xcc, 0xcf, 0x53, 0xb2, 0x32, 0xd2, 0x51, 0xca,
        0xcf, 0x56, 0xb2, 0x2a, 0x29, 0x2a, 0x4d, 0xd5, 0x51, 0x4a, 0x49, 0x2c, 0x49, 0x54, 0xb2, 0x52,
        0xca, 0x48, 0xcd, 0xc9, 0xc9, 0x57, 0x48, 0xaf, 0xca, 0x2c, 0x50, 0x28, 0xcf, 0x2f, 0xca, 0x49,
        0x51, 0x54, 0xaa, 0x05, 0x00, 0x25, 0x12, 0xdc, 0xfd, 0x39, 0x00, 0x00, 0x00,
    };
    {
        var r_gz = std.Io.Reader.fixed(&gzip_hello);
        const out = try readBodyBounded(gpa, &r_gz, .gzip, decomp_buf, 1024);
        defer gpa.free(out);
        try std.testing.expectEqualStrings(expected, out);
    }

    // 3. Real RFC 1950 zlib (HTTP `deflate`) decompression succeeds.
    const zlib_hello = [_]u8{
        0x78, 0xda, 0xab, 0x56, 0x2a, 0x4e, 0xce, 0x48, 0xcd, 0x4d, 0x8c, 0x2f, 0x4b, 0x2d, 0x2a, 0xce,
        0xcc, 0xcf, 0x53, 0xb2, 0x32, 0xd2, 0x51, 0xca, 0xcf, 0x56, 0xb2, 0x2a, 0x29, 0x2a, 0x4d, 0xd5,
        0x51, 0x4a, 0x49, 0x2c, 0x49, 0x54, 0xb2, 0x52, 0xca, 0x48, 0xcd, 0xc9, 0xc9, 0x57, 0x48, 0xaf,
        0xca, 0x2c, 0x50, 0x28, 0xcf, 0x2f, 0xca, 0x49, 0x51, 0x54, 0xaa, 0x05, 0x00, 0x41, 0x28, 0x13,
        0xa2,
    };
    {
        var r_zl = std.Io.Reader.fixed(&zlib_hello);
        const out = try readBodyBounded(gpa, &r_zl, .deflate, decomp_buf, 1024);
        defer gpa.free(out);
        try std.testing.expectEqualStrings(expected, out);
    }

    // 4. Gzip bomb (40B compressed -> 4096B decompressed) rejected when cap is 1024B.
    const gzip_bomb_4k = [_]u8{
        0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0xff, 0xed, 0xc1, 0x01, 0x0d, 0x00, 0x00,
        0x00, 0xc2, 0xa0, 0x6c, 0xef, 0x5f, 0xca, 0x1e, 0x0e, 0x28, 0x00, 0x00, 0x00, 0xe0, 0xdd, 0x00,
        0x40, 0x34, 0xa6, 0xfe, 0x00, 0x10, 0x00, 0x00,
    };
    {
        var r_bomb = std.Io.Reader.fixed(&gzip_bomb_4k);
        try std.testing.expectError(error.ResponseTooLarge, readBodyBounded(gpa, &r_bomb, .gzip, decomp_buf, 1024));
    }

    // 5. zstd cleanly rejected without linking std.compress.zstd.
    {
        var r_zstd = std.Io.Reader.fixed("dummy");
        try std.testing.expectError(error.UnsupportedCompressionMethod, readBodyBounded(gpa, &r_zstd, .zstd, &.{}, 1024));
    }
}
