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

pub const RemoteMcpMeta = struct {
    protocol_version: ?[]const u8 = null,
    method: ?[]const u8 = null,
    name: ?[]const u8 = null,
};

pub const EncodedHeaderValue = struct {
    value: []const u8,
    owned: bool,

    pub fn deinit(self: EncodedHeaderValue, gpa: std.mem.Allocator) void {
        if (self.owned) gpa.free(self.value);
    }
};

const B64_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

fn encodeBase64(dst: []u8, src: []const u8) void {
    var si: usize = 0;
    var di: usize = 0;
    while (si < src.len) : (si += 3) {
        const b0: u24 = src[si];
        const has1 = si + 1 < src.len;
        const has2 = si + 2 < src.len;
        const b1: u24 = if (has1) src[si + 1] else 0;
        const b2: u24 = if (has2) src[si + 2] else 0;
        const triple: u24 = (b0 << 16) | (b1 << 8) | b2;
        dst[di] = B64_ALPHABET[(triple >> 18) & 0x3f];
        dst[di + 1] = B64_ALPHABET[(triple >> 12) & 0x3f];
        dst[di + 2] = if (has1) B64_ALPHABET[(triple >> 6) & 0x3f] else '=';
        dst[di + 3] = if (has2) B64_ALPHABET[triple & 0x3f] else '=';
        di += 4;
    }
    std.debug.assert(di == dst.len);
}

/// SEP-2243 `=?base64?...?=` sentinel encoding for MCP HTTP header values (`Mcp-Method`, `Mcp-Name`).
/// Borrows `raw` zero-copy when empty or containing only printable ASCII (`0x20..0x7E`) without
/// leading/trailing whitespace and without colliding with the `=?base64?...?=` sentinel.
pub fn encodeMcpHeaderValue(gpa: std.mem.Allocator, raw: []const u8) !EncodedHeaderValue {
    if (raw.len == 0) return .{ .value = raw, .owned = false };
    const needs_encode = blk: {
        if (raw[0] == ' ' or raw[raw.len - 1] == ' ') break :blk true;
        if (std.mem.startsWith(u8, raw, "=?base64?") and std.mem.endsWith(u8, raw, "?=")) break :blk true;
        for (raw) |b| {
            if (b < 0x20 or b > 0x7e) break :blk true;
        }
        break :blk false;
    };
    if (!needs_encode) return .{ .value = raw, .owned = false };

    const prefix = "=?base64?";
    const suffix = "?=";
    const groups = (raw.len / 3) + @intFromBool((raw.len % 3) != 0);
    const enc_len = std.math.mul(usize, groups, 4) catch return error.OutOfMemory;
    const total = std.math.add(usize, prefix.len + suffix.len, enc_len) catch return error.OutOfMemory;
    const buf = try gpa.alloc(u8, total);
    @memcpy(buf[0..prefix.len], prefix);
    encodeBase64(buf[prefix.len .. prefix.len + enc_len], raw);
    @memcpy(buf[prefix.len + enc_len ..], suffix);
    return .{ .value = buf, .owned = true };
}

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
    pub noinline fn postRemoteRpc(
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
            const msg = try core.json_util.concatSlices(self.gpa, &.{ "remote DO request failed: ", @errorName(err) });
            defer self.gpa.free(msg);
            return .{ .is_error = true, .payload_json = try core.json_util.errJson(self.gpa, .network_error, msg, null) };
        };
        defer resp.deinit(self.gpa);

        const is_err = isRemoteRpcError(self.gpa, resp.status, resp.body);
        return .{
            .is_error = is_err,
            .payload_json = try self.gpa.dupe(u8, resp.body),
        };
    }

    /// Forward one raw MCP JSON-RPC frame to a remote Streamable HTTP MCP endpoint (`LebopWorkspaceDO /mcp`).
    /// Returns `null` for notifications (`req_id_raw == null`) or 202/204 responses; otherwise guarantees
    /// a single-line JSON-RPC 2.0 response frame (unwrapping SSE or synthesizing `-32603` on non-JSON-RPC errors).
    pub noinline fn postRemoteMcp(
        self: *NativeDriver,
        mcp_url: []const u8,
        bearer_token: ?[]const u8,
        profile_name: []const u8,
        read_only: bool,
        workspace: ?[]const u8,
        jsonrpc_line: []const u8,
        req_id_raw: ?[]const u8,
        mcp_meta: RemoteMcpMeta,
    ) !?[]u8 {
        var hdrs: [12]std.http.Header = undefined;
        var hlen: usize = 0;
        hdrs[hlen] = .{ .name = "Content-Type", .value = "application/json" };
        hlen += 1;
        hdrs[hlen] = .{ .name = "Accept", .value = "application/json, text/event-stream" };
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

        var enc_method: EncodedHeaderValue = .{ .value = "", .owned = false };
        defer enc_method.deinit(self.gpa);
        var enc_name: EncodedHeaderValue = .{ .value = "", .owned = false };
        defer enc_name.deinit(self.gpa);

        if (mcp_meta.protocol_version) |pv| {
            if (pv.len > 0 and isVisibleAscii(pv)) {
                std.debug.assert(hlen < hdrs.len);
                hdrs[hlen] = .{ .name = "MCP-Protocol-Version", .value = pv };
                hlen += 1;
            }
        }
        if (mcp_meta.method) |m| {
            enc_method = try encodeMcpHeaderValue(self.gpa, m);
            std.debug.assert(hlen < hdrs.len);
            hdrs[hlen] = .{ .name = "Mcp-Method", .value = enc_method.value };
            hlen += 1;
        }
        if (mcp_meta.name) |n| {
            if (n.len > 0) {
                enc_name = try encodeMcpHeaderValue(self.gpa, n);
                std.debug.assert(hlen < hdrs.len);
                hdrs[hlen] = .{ .name = "Mcp-Name", .value = enc_name.value };
                hlen += 1;
            }
        }
        std.debug.assert(hlen <= hdrs.len);

        const resp = self.performOneHttp(self.gpa, .POST, mcp_url, hdrs[0..hlen], jsonrpc_line) catch |err| {
            const id_raw = req_id_raw orelse return null;
            const msg = try core.json_util.concatSlices(self.gpa, &.{ "remote MCP request failed: ", @errorName(err) });
            defer self.gpa.free(msg);
            return try core.mcp_proto.formatJsonRpcError(self.gpa, id_raw, -32603, msg);
        };
        defer resp.deinit(self.gpa);

        var content_type: ?[]const u8 = null;
        for (resp.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "content-type")) {
                content_type = h.value;
                break;
            }
        }
        return normalizeRemoteMcpReply(self.gpa, req_id_raw, resp.status, content_type, resp.body);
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

/// Normalize a remote Streamable HTTP MCP response into a single-line JSON-RPC 2.0 stdio frame.
/// Returns `null` for notifications (`req_id_raw == null`) or 202/204 responses.
/// Unwraps SSE (`text/event-stream`) frames, compacts multi-line JSON-RPC responses, and synthesizes
/// a clean single-line JSON-RPC `-32603` error echoing `req_id_raw` for non-JSON-RPC bodies
/// (e.g. CF edge `401`/`404` `errorPayload`, CF Access HTML `403`/`502`, or empty `>=400` responses).
pub noinline fn normalizeRemoteMcpReply(
    gpa: std.mem.Allocator,
    req_id_raw: ?[]const u8,
    status: u16,
    content_type: ?[]const u8,
    body: []const u8,
) !?[]u8 {
    const id_raw = req_id_raw orelse return null;
    if (status == 202 or status == 204) return null;

    if (content_type) |ct| {
        const ct_trimmed = std.mem.trim(u8, ct, " \t");
        if (std.ascii.startsWithIgnoreCase(ct_trimmed, "text/event-stream")) {
            if (try extractSseLastJsonRpc(gpa, body)) |sse_reply| {
                return sse_reply;
            }
        }
    }

    if (try tryCompactJsonRpc(gpa, body)) |jsonrpc_reply| {
        return jsonrpc_reply;
    }

    var status_buf: [24]u8 = undefined;
    const status_str = core.json_util.fmtUintBuf(&status_buf, status);
    var snip_buf: [160]u8 = undefined;
    const snippet = sanitizeBodySnippet(&snip_buf, body);
    const msg = if (snippet.len > 0)
        try core.json_util.concatSlices(gpa, &.{ "remote MCP HTTP ", status_str, ": ", snippet })
    else
        try core.json_util.concatSlices(gpa, &.{ "remote MCP HTTP ", status_str, ": empty or non-JSON-RPC response" });
    defer gpa.free(msg);
    return try core.mcp_proto.formatJsonRpcError(gpa, id_raw, -32603, msg);
}

fn isJsonRpcPayload(val: std.json.Value) bool {
    return switch (val) {
        .object => |obj| obj.get("jsonrpc") != null,
        .array => |arr| blk: {
            if (arr.items.len == 0) break :blk false;
            for (arr.items) |item| {
                if (item != .object or item.object.get("jsonrpc") == null) break :blk false;
            }
            break :blk true;
        },
        else => false,
    };
}

fn tryCompactJsonRpc(gpa: std.mem.Allocator, candidate: []const u8) !?[]u8 {
    const trimmed = std.mem.trim(u8, candidate, " \t\r\n");
    if (trimmed.len == 0) return null;
    var parsed = core.json_util.parseValue(gpa, trimmed) catch return null;
    defer parsed.deinit();
    var out: ?[]u8 = null;
    if (isJsonRpcPayload(parsed.value)) {
        var has_nl = false;
        for (trimmed) |c| {
            if (c == '\r' or c == '\n') {
                has_nl = true;
                break;
            }
        }
        out = if (!has_nl)
            try gpa.dupe(u8, trimmed)
        else
            core.json_util.writeValueAlloc(gpa, parsed.value, .{}) catch null;
    }
    return out;
}

fn extractSseLastJsonRpc(gpa: std.mem.Allocator, body: []const u8) !?[]u8 {
    var last_valid: ?[]u8 = null;
    errdefer if (last_valid) |buf| gpa.free(buf);

    var event_data: std.ArrayList(u8) = .empty;
    defer event_data.deinit(gpa);

    var lines = std.mem.splitScalar(u8, body, '\n');
    while (true) {
        const raw_line = lines.next();
        const is_eof = raw_line == null;
        const line = if (raw_line) |l|
            (if (l.len > 0 and l[l.len - 1] == '\r') l[0 .. l.len - 1] else l)
        else
            "";

        if (is_eof or line.len == 0) {
            if (event_data.items.len > 0) {
                if (try tryCompactJsonRpc(gpa, event_data.items)) |valid| {
                    if (last_valid) |old| gpa.free(old);
                    last_valid = valid;
                }
                event_data.clearRetainingCapacity();
            }
            if (is_eof) break;
            continue;
        }

        if (line[0] == ':') continue;
        if (std.mem.startsWith(u8, line, "data:")) {
            var payload = line["data:".len..];
            if (payload.len > 0 and payload[0] == ' ') payload = payload[1..];
            if (event_data.items.len > 0) try event_data.append(gpa, '\n');
            try event_data.appendSlice(gpa, payload);
        }
    }
    return last_valid;
}

fn sanitizeBodySnippet(out: *[160]u8, body: []const u8) []const u8 {
    var len: usize = 0;
    var prev_space = true;
    for (body) |b| {
        const is_ws_or_ctrl = (b <= 0x20 or b == 0x7f);
        if (is_ws_or_ctrl) {
            if (!prev_space and len < out.len) {
                out[len] = ' ';
                len += 1;
                prev_space = true;
            }
        } else {
            if (len >= out.len) break;
            out[len] = b;
            len += 1;
            prev_space = false;
        }
    }
    while (len > 0 and out[len - 1] == ' ') len -= 1;
    if (len > 0 and out[len - 1] >= 0x80) {
        var i = len;
        while (i > 0 and (out[i - 1] & 0xc0) == 0x80) : (i -= 1) {}
        if (i > 0) {
            const lead = out[i - 1];
            const seq_len: usize = if (lead < 0xc0) 1 else if (lead < 0xe0) 2 else if (lead < 0xf0) 3 else 4;
            if ((len - (i - 1)) < seq_len) len = i - 1;
        }
    }
    return out[0..len];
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
        if (tok.len > 0 and isVisibleAscii(tok)) {
            auth_alloc.* = try core.json_util.concatSlices(gpa, &.{ "Bearer ", tok });
            std.debug.assert(hlen.* < hdrs.len);
            hdrs[hlen.*] = .{ .name = "Authorization", .value = auth_alloc.*.? };
            hlen.* += 1;
        }
    }
    if (workspace) |ws| {
        if (ws.len > 0 and isVisibleAscii(ws)) {
            std.debug.assert(hlen.* < hdrs.len);
            hdrs[hlen.*] = .{ .name = "X-Lebop-Workspace", .value = ws };
            hlen.* += 1;
        }
    }
    if (cf_access_client_id) |cid| {
        if (cf_access_client_secret) |csec| {
            if (cid.len > 0 and csec.len > 0 and isVisibleAscii(cid) and isVisibleAscii(csec)) {
                std.debug.assert(hlen.* < hdrs.len);
                hdrs[hlen.*] = .{ .name = "CF-Access-Client-Id", .value = cid };
                hlen.* += 1;
                std.debug.assert(hlen.* < hdrs.len);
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

pub fn isVisibleAscii(s: []const u8) bool {
    for (s) |b| {
        if (b < 0x21 or b > 0x7e) return false;
    }
    return true;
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

test "encodeMcpHeaderValue implements SEP-2243 zero-copy ASCII and compact base64 sentinel encoding" {
    const gpa = std.testing.allocator;

    // 1. Empty string & plain ASCII borrow zero-copy (no allocation, identical pointer)
    const empty_raw = "";
    const empty_enc = try encodeMcpHeaderValue(gpa, empty_raw);
    defer empty_enc.deinit(gpa);
    try std.testing.expect(!empty_enc.owned);
    try std.testing.expectEqualStrings("", empty_enc.value);

    const plain_raw = "tools/call";
    const plain = try encodeMcpHeaderValue(gpa, plain_raw);
    defer plain.deinit(gpa);
    try std.testing.expect(!plain.owned);
    try std.testing.expectEqualStrings(plain_raw, plain.value);
    try std.testing.expectEqual(@intFromPtr(plain_raw.ptr), @intFromPtr(plain.value.ptr));

    // Internal space in printable ASCII is also valid HTTP field-content (zero-copy)
    const mid_space = try encodeMcpHeaderValue(gpa, "my tool");
    defer mid_space.deinit(gpa);
    try std.testing.expect(!mid_space.owned);
    try std.testing.expectEqualStrings("my tool", mid_space.value);

    // 2. Whitespace, control chars, DEL, NUL, sentinels, and non-ASCII UTF-8 MUST encode as =?base64?...?=
    const must_encode = [_][]const u8{
        " ",
        "  ",
        "   ",
        "\t",
        "\x7f",
        "\x00",
        "=?base64??=",
        "=?base64?=",
        "=?base64?literal?=",
        "t\xc3\xa2che/\xf0\x9f\x9a\x80",
        " leading",
        "trailing ",
        "line1\nline2",
        "line1\r\nline2",
    };
    for (must_encode) |raw| {
        const enc = try encodeMcpHeaderValue(gpa, raw);
        defer enc.deinit(gpa);
        try std.testing.expect(enc.owned);
        try std.testing.expect(std.mem.startsWith(u8, enc.value, "=?base64?"));
        try std.testing.expect(std.mem.endsWith(u8, enc.value, "?="));

        // Decode base64 payload with stdlib Decoder and verify exact round-trip to original bytes.
        const b64 = enc.value["=?base64?".len .. enc.value.len - "?=".len];
        const dec_len = try std.base64.standard.Decoder.calcSizeForSlice(b64);
        const dec = try gpa.alloc(u8, dec_len);
        defer gpa.free(dec);
        try std.base64.standard.Decoder.decode(dec, b64);
        try std.testing.expectEqualStrings(raw, dec);
    }
}

test "isVisibleAscii and appendAuthWorkspaceHeaders block CRLF/control header injection" {
    const gpa = std.testing.allocator;

    try std.testing.expect(isVisibleAscii(""));
    try std.testing.expect(isVisibleAscii("acme-ws_01.prod"));
    try std.testing.expect(isVisibleAscii("lin_api_abc123~!@#"));
    try std.testing.expect(!isVisibleAscii("has space"));
    try std.testing.expect(!isVisibleAscii("ws\r\nX-Evil: 1"));
    try std.testing.expect(!isVisibleAscii("ws\nbar"));
    try std.testing.expect(!isVisibleAscii("ws\tbar"));
    try std.testing.expect(!isVisibleAscii("ws\x00bar"));
    try std.testing.expect(!isVisibleAscii("ws\x7fbar"));
    try std.testing.expect(!isVisibleAscii("caf\xc3\xa9"));

    var hdrs: [6]std.http.Header = undefined;
    var hlen: usize = 0;
    var auth_alloc: ?[]u8 = null;
    defer if (auth_alloc) |a| gpa.free(a);

    // Malicious CRLF values are silently refused; valid headers still pass safely.
    try appendAuthWorkspaceHeaders(
        gpa,
        &hdrs,
        &hlen,
        "bad\r\ntok",
        "bad\nws",
        "good-cid",
        "bad\rcsec",
        &auth_alloc,
    );
    try std.testing.expectEqual(@as(usize, 0), hlen);
    try std.testing.expect(auth_alloc == null);

    try appendAuthWorkspaceHeaders(
        gpa,
        &hdrs,
        &hlen,
        "good-tok",
        "good-ws",
        "good-cid",
        "good-csec",
        &auth_alloc,
    );
    try std.testing.expectEqual(@as(usize, 4), hlen);
    try std.testing.expectEqualStrings("Bearer good-tok", hdrs[0].value);
    try std.testing.expectEqualStrings("good-ws", hdrs[1].value);
    try std.testing.expectEqualStrings("good-cid", hdrs[2].value);
    try std.testing.expectEqualStrings("good-csec", hdrs[3].value);
}

test "normalizeRemoteMcpReply handles JSON-RPC, 202/204, notifications, non-JSON-RPC errors, HTML, and SSE" {
    const gpa = std.testing.allocator;

    // 1. 200 single-line JSON-RPC passes through unchanged
    {
        const r = (try normalizeRemoteMcpReply(gpa, "1", 200, "application/json", "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ok\":true}}\n")).?;
        defer gpa.free(r);
        try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ok\":true}}", r);
    }

    // 2. 200 multi-line pretty JSON-RPC is compacted to a single line
    {
        const pretty = "{\n  \"jsonrpc\": \"2.0\",\n  \"id\": 2,\n  \"result\": {\"resultType\": \"complete\"}\n}";
        const r = (try normalizeRemoteMcpReply(gpa, "2", 200, "application/json", pretty)).?;
        defer gpa.free(r);
        try std.testing.expect(std.mem.findAny(u8, r, "\r\n") == null);
        try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"resultType\":\"complete\"}}", r);
    }

    // 3. 202 / 204 return null
    try std.testing.expect((try normalizeRemoteMcpReply(gpa, "3", 202, null, "")) == null);
    try std.testing.expect((try normalizeRemoteMcpReply(gpa, "3", 204, null, "")) == null);

    // 4. Notification (req_id_raw == null) NEVER emits an unsolicited reply (even on 200, 401, or 502)
    try std.testing.expect((try normalizeRemoteMcpReply(gpa, null, 200, "application/json", "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}")) == null);
    try std.testing.expect((try normalizeRemoteMcpReply(gpa, null, 401, "application/json", "{\"schema_version\":2,\"ok\":false}")) == null);
    try std.testing.expect((try normalizeRemoteMcpReply(gpa, null, 502, "text/html", "<html>502</html>")) == null);

    // 5. 400 / 404 JSON-RPC error payloads pass through unchanged
    {
        const e400 = "{\"jsonrpc\":\"2.0\",\"id\":4,\"error\":{\"code\":-32020,\"message\":\"missing Mcp-Method\"}}";
        const r400 = (try normalizeRemoteMcpReply(gpa, "4", 400, "application/json", e400)).?;
        defer gpa.free(r400);
        try std.testing.expectEqualStrings(e400, r400);

        const e404 = "{\"jsonrpc\":\"2.0\",\"id\":5,\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}";
        const r404 = (try normalizeRemoteMcpReply(gpa, "5", 404, "application/json", e404)).?;
        defer gpa.free(r404);
        try std.testing.expectEqualStrings(e404, r404);
    }

    // 6. 401 non-JSON-RPC CF edge errorPayload synthesizes single-line JSON-RPC -32603 echoing req_id_raw
    {
        const cf401 = "{\"schema_version\":2,\"ok\":false,\"error\":{\"code\":\"auth_error\",\"message\":\"invalid remote bearer token\"}}";
        const r = (try normalizeRemoteMcpReply(gpa, "41", 401, "application/json", cf401)).?;
        defer gpa.free(r);
        try std.testing.expect(std.mem.findAny(u8, r, "\r\n") == null);
        var p = try core.json_util.parseValue(gpa, r);
        defer p.deinit();
        try std.testing.expectEqual(@as(?i64, 41), core.json_util.getInt(p.value.object, "id"));
        const err_obj = core.json_util.getObj(p.value.object, "error").?;
        try std.testing.expectEqual(@as(?i64, -32603), core.json_util.getInt(err_obj, "code"));
        const msg = core.json_util.getStr(err_obj, "message").?;
        try std.testing.expect(std.mem.find(u8, msg, "401") != null);
        try std.testing.expect(std.mem.find(u8, msg, "auth_error") != null);
    }

    // 7. 502 multi-line HTML synthesizes escaped single-line JSON-RPC -32603 echoing string id
    {
        const html502 = "<html>\r\n<head><title>502 \"Bad\" Gateway</title></head>\r\n<body>\n<h1>502 Bad Gateway</h1>\n</body>\r\n</html>";
        const r = (try normalizeRemoteMcpReply(gpa, "\"req-502\"", 502, "text/html; charset=utf-8", html502)).?;
        defer gpa.free(r);
        try std.testing.expect(std.mem.findAny(u8, r, "\r\n") == null);
        var p = try core.json_util.parseValue(gpa, r);
        defer p.deinit();
        try std.testing.expectEqualStrings("req-502", core.json_util.getStr(p.value.object, "id").?);
        const err_obj = core.json_util.getObj(p.value.object, "error").?;
        try std.testing.expectEqual(@as(?i64, -32603), core.json_util.getInt(err_obj, "code"));
        const msg = core.json_util.getStr(err_obj, "message").?;
        try std.testing.expect(std.mem.find(u8, msg, "502") != null);
        try std.testing.expect(std.mem.find(u8, msg, "Bad") != null);
    }

    // 8. Empty 500 body synthesizes -32603 echoing req_id_raw
    {
        const r = (try normalizeRemoteMcpReply(gpa, "500", 500, null, "")).?;
        defer gpa.free(r);
        try std.testing.expect(std.mem.findAny(u8, r, "\r\n") == null);
        var p = try core.json_util.parseValue(gpa, r);
        defer p.deinit();
        try std.testing.expectEqual(@as(?i64, 500), core.json_util.getInt(p.value.object, "id"));
        const err_obj = core.json_util.getObj(p.value.object, "error").?;
        try std.testing.expectEqual(@as(?i64, -32603), core.json_util.getInt(err_obj, "code"));
        try std.testing.expect(std.mem.find(u8, core.json_util.getStr(err_obj, "message").?, "500") != null);
    }

    // 9. SSE text/event-stream single event
    {
        const sse_single = ": keepalive\nevent: message\nid: 1\ndata: {\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"resultType\":\"complete\"}}\n\n";
        const r = (try normalizeRemoteMcpReply(gpa, "7", 200, "text/event-stream", sse_single)).?;
        defer gpa.free(r);
        try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"resultType\":\"complete\"}}", r);
    }

    // 10. SSE text/event-stream multi-event (progress + multi-line data final response + trailing comment/non-JSON)
    {
        const sse_multi =
            ": comment\r\n" ++
            "event: message\r\n" ++
            "id: 1\r\n" ++
            "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progress\":50}}\r\n" ++
            "\r\n" ++
            "event: message\r\n" ++
            "id: 2\r\n" ++
            "data: {\"jsonrpc\":\"2.0\",\r\n" ++
            "data: \"id\":8,\"result\":{\"ok\":true}}\r\n" ++
            "\r\n" ++
            ": done\r\n" ++
            "data: [DONE]\r\n\r\n";
        const r = (try normalizeRemoteMcpReply(gpa, "8", 200, "TEXT/EVENT-STREAM; charset=utf-8", sse_multi)).?;
        defer gpa.free(r);
        try std.testing.expect(std.mem.findAny(u8, r, "\r\n") == null);
        try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":8,\"result\":{\"ok\":true}}", r);
    }

    // 11. SSE stream with no valid JSON-RPC event synthesizes -32603
    {
        const sse_bad = ": ping\ndata: not-json\n\n";
        const r = (try normalizeRemoteMcpReply(gpa, "9", 200, "text/event-stream", sse_bad)).?;
        defer gpa.free(r);
        var p = try core.json_util.parseValue(gpa, r);
        defer p.deinit();
        try std.testing.expectEqual(@as(?i64, 9), core.json_util.getInt(p.value.object, "id"));
        try std.testing.expectEqual(@as(?i64, -32603), core.json_util.getInt(core.json_util.getObj(p.value.object, "error").?, "code"));
    }
}
