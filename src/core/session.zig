const std = @import("std");
const version = @import("version.zig");
const errors = @import("errors.zig");
const content_size = @import("content_size.zig");
const rate_limit = @import("rate_limit.zig");
const graphql = @import("graphql.zig");
const lint = @import("lint.zig");
const diff = @import("diff.zig");
const patch = @import("patch.zig");
const plan_mod = @import("plan.zig");
const ports = @import("ports.zig");
const ops = @import("ops.zig");
const ops_social = @import("ops_social.zig");
const ops_projects = @import("ops_projects.zig");
const ops_workspace = @import("ops_workspace.zig");
const ops_domain = @import("ops_domain.zig");
const json_util = @import("json_util.zig");

const g = graphql.minifyGql;

pub const Surface = enum { cli, mcp, rpc };

pub const StepError = std.mem.Allocator.Error || json_util.WriteError;

/// Typed Zig-native start request for `Session.createTyped`.
/// Ownership: scalar strings (`op_name`, `token`, `workspace`, `api_url`) are duplicated
/// into the session's internal arena; `args` is borrowed zero-copy and its backing storage
/// must outlive the `Session`.
pub const StartRequest = struct {
    op_name: []const u8,
    args: std.json.Value = .{ .object = .empty },
    token: []const u8 = "",
    workspace: ?[]const u8 = null,
    api_url: []const u8 = version.DEFAULT_LINEAR_API_URL,
    surface: Surface = .rpc,
    read_only_policy: bool = false,
    omit_nulls: bool = false,
    actionable_next_only: bool = false,
    allow_partial_errors: bool = false,
    now_ms: i64 = 0,
    rng_seed: u64 = 0,
};

/// Hoisted bitmask for `fields` CSV projection (parsed once per query, matching TS `projectMirrorIssue`).
pub const FieldMask = packed struct(u16) {
    state_type: bool = false,
    priority: bool = false,
    assignee: bool = false,
    updated_at: bool = false,
    due_date: bool = false,
    url: bool = false,
    description: bool = false,
    labels: bool = false,
    project: bool = false,
    estimate: bool = false,
    milestone: bool = false,
    cycle: bool = false,
    parent: bool = false,
    _pad: u3 = 0,

    pub fn parse(fields_csv: ?[]const u8) FieldMask {
        const raw = fields_csv orelse return .{ .assignee = true };
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "default")) {
            return .{ .assignee = true };
        }
        if (std.mem.eql(u8, trimmed, "full") or std.mem.eql(u8, trimmed, "all")) {
            return .{
                .state_type = true,
                .priority = true,
                .assignee = true,
                .updated_at = true,
                .due_date = true,
                .url = true,
            };
        }
        var mask: FieldMask = .{};
        var it = std.mem.splitScalar(u8, trimmed, ',');
        while (it.next()) |part| {
            const tok = std.mem.trim(u8, part, " \t");
            if (tok.len == 0) continue;
            if (std.mem.eql(u8, tok, "state_type")) {
                mask.state_type = true;
            } else if (std.mem.eql(u8, tok, "priority")) {
                mask.priority = true;
            } else if (std.mem.eql(u8, tok, "assignee")) {
                mask.assignee = true;
            } else if (std.mem.eql(u8, tok, "updated_at")) {
                mask.updated_at = true;
            } else if (std.mem.eql(u8, tok, "due_date")) {
                mask.due_date = true;
            } else if (std.mem.eql(u8, tok, "url")) {
                mask.url = true;
            } else if (std.mem.eql(u8, tok, "description")) {
                mask.description = true;
            } else if (std.mem.eql(u8, tok, "labels")) {
                mask.labels = true;
            } else if (std.mem.eql(u8, tok, "project")) {
                mask.project = true;
            } else if (std.mem.eql(u8, tok, "estimate")) {
                mask.estimate = true;
            } else if (std.mem.eql(u8, tok, "milestone")) {
                mask.milestone = true;
            } else if (std.mem.eql(u8, tok, "cycle")) {
                mask.cycle = true;
            } else if (std.mem.eql(u8, tok, "parent")) {
                mask.parent = true;
            }
        }
        return mask;
    }

    pub fn needsExtendedListFields(self: FieldMask) bool {
        return self.project or self.estimate or self.milestone or self.cycle or self.parent or self.description;
    }
};

/// Per-invocation isolated Session owning its own ArenaAllocator.
/// Safe under concurrent Durable Object `await` interleaving.
pub const Session = struct {
    backing: std.mem.Allocator,
    arena_impl: std.heap.ArenaAllocator,

    op: ?*const ops.OpSpec = null,
    op_name: []const u8 = "",
    parsed_args: std.json.Value = .{ .object = .empty },
    api_url: []const u8 = version.DEFAULT_LINEAR_API_URL,
    auth_header: []const u8 = "",
    workspace: ?[]const u8 = null,
    surface: Surface = .cli,
    read_only_policy: bool = false,
    omit_nulls: bool = false,
    actionable_next_only: bool = false,
    allow_partial_errors: bool = false,
    now_ms: i64 = 0,
    rng_seed: u64 = 0,

    // FSM state
    phase: Phase = .init,
    resume_phase: Phase = .await_http,
    attempt: u8 = 0,
    step_count: u16 = 0,
    requested_count: usize = 0,
    pending_query: ?[]const u8 = null,
    pending_variables: ?[]const u8 = null,
    pending_is_idempotent: bool = true,
    telemetry: rate_limit.RateLimitTelemetry = .{},

    // Multi-step op state (all slices owned by arena_impl)
    resolved_issue_id: ?[]const u8 = null,
    resolved_issue_ident: ?[]const u8 = null,
    explore_norm_path: ?[]const u8 = null,
    explore_target: ops_workspace.ExploreTarget = .root,
    fetch_kind: FetchKind = .issue,
    fetch_norm_path: ?[]const u8 = null,
    fetch_item_id: ?[]const u8 = null,
    projects_team_scoped: bool = false,
    projects_team_label: []const u8 = "all",
    pull_ids: []const []const u8 = &.{},
    domain_stage: u8 = 0,

    const FetchKind = enum { issue, project, document };

    const Phase = enum {
        init,
        await_http,
        await_sleep,
        await_update_preflight,
        await_update_mutation,
        await_create_team_meta,
        await_create_mutation,
        await_archive_mutation,
        await_comment_resolve,
        await_comment_mutation,
        await_search_primary,
        await_search_fallback,
        await_workspace_explore,
        await_workspace_fetch,
        await_pull_issues,
        await_cache_status,
        await_publish_review_preflight,
        await_publish_comment_resolve,
        await_publish_batch,
        await_domain_op,
        finished,
    };

    /// Create a typed Zig-native Session without serializing/re-parsing start request JSON.
    /// Scalar strings in `req` are copied into the session's arena; `req.args` is borrowed
    /// and its backing storage must outlive this `Session`.
    pub fn createTyped(backing: std.mem.Allocator, req: StartRequest) std.mem.Allocator.Error!*Session {
        const self = try backing.create(Session);
        errdefer backing.destroy(self);
        self.* = .{
            .backing = backing,
            .arena_impl = std.heap.ArenaAllocator.init(backing),
            .surface = req.surface,
            .read_only_policy = req.read_only_policy,
            .omit_nulls = req.omit_nulls,
            .actionable_next_only = req.actionable_next_only,
            .allow_partial_errors = req.allow_partial_errors,
            .now_ms = req.now_ms,
            .rng_seed = req.rng_seed,
            .parsed_args = req.args,
        };
        errdefer self.arena_impl.deinit();

        const arena = self.arena_impl.allocator();
        self.op_name = try arena.dupe(u8, req.op_name);
        if (req.api_url.len > 0) self.api_url = try arena.dupe(u8, req.api_url);
        if (req.token.len > 0) self.auth_header = try graphql.formatAuthHeader(arena, req.token);
        if (req.workspace) |ws| {
            if (ws.len > 0) self.workspace = try arena.dupe(u8, ws);
        }
        self.op = ops.findByOpOrTool(self.op_name);
        return self;
    }

    pub fn create(backing: std.mem.Allocator, request_json: []const u8) std.mem.Allocator.Error!*Session {
        const self = try backing.create(Session);
        errdefer backing.destroy(self);
        self.* = .{
            .backing = backing,
            .arena_impl = std.heap.ArenaAllocator.init(backing),
        };
        errdefer self.arena_impl.deinit();

        const arena = self.arena_impl.allocator();
        try self.parseStartRequest(arena, request_json);
        return self;
    }

    pub fn destroy(self: *Session) void {
        const backing = self.backing;
        self.arena_impl.deinit();
        backing.destroy(self);
    }

    fn parseStartRequest(self: *Session, arena: std.mem.Allocator, request_json: []const u8) std.mem.Allocator.Error!void {
        // `std.json.Value.jsonParse` always copies all `.string`, `.number_string`, and object key
        // tokens into `arena` via `.alloc_always`, so no full-buffer pre-dupe is needed.
        const parsed = json_util.parseValueLeaky(arena, request_json) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                self.phase = .finished;
                return;
            },
        };
        if (parsed != .object) {
            self.phase = .finished;
            return;
        }
        const obj = parsed.object;
        if (json_util.getStr(obj, "op")) |s| self.op_name = s;
        if (json_util.getStr(obj, "api_url")) |s| {
            if (s.len > 0) self.api_url = s;
        }
        if (json_util.getStr(obj, "token")) |tok| {
            if (tok.len > 0) self.auth_header = try graphql.formatAuthHeader(arena, tok);
        }
        if (json_util.getStr(obj, "workspace")) |ws| {
            if (ws.len > 0) self.workspace = ws;
        }
        if (json_util.getStr(obj, "surface")) |sf| {
            if (std.mem.eql(u8, sf, "mcp")) self.surface = .mcp else if (std.mem.eql(u8, sf, "rpc")) self.surface = .rpc;
        }
        if (json_util.getBool(obj, "read_only")) |ro| self.read_only_policy = ro;
        if (json_util.getBool(obj, "omit_nulls")) |on| self.omit_nulls = on;
        if (json_util.getBool(obj, "actionable_next_only")) |an| self.actionable_next_only = an;
        if (json_util.getBool(obj, "allow_partial_errors")) |ap| self.allow_partial_errors = ap;
        if (obj.get("now_ms")) |nv| {
            if (json_util.parseEpochMs(nv)) |ms| self.now_ms = ms;
        }
        if (obj.get("rng_seed")) |sv| {
            if (json_util.parseStrictInt(sv)) |signed| self.rng_seed = @bitCast(signed);
        }

        if (obj.get("arguments")) |av| {
            self.parsed_args = av;
        }
        self.op = ops.findByOpOrTool(self.op_name);
    }

    /// Advance the Step/Effect FSM with typed Zig-native inputs and return a typed `ports.Effect`.
    /// All slices inside the returned `Effect` are owned by this session's arena until `destroy()`.
    pub fn stepTyped(self: *Session, input: ports.StepInput) StepError!ports.Effect {
        const arena = self.arena_impl.allocator();
        return self.stepTypedInner(arena, input) catch |err| switch (err) {
            error.MaxDepthExceeded => {
                self.phase = .finished;
                return self.emitErrorEffect(arena, errors.make(.invalid_arguments, "JSON nesting depth exceeds maximum limit", null));
            },
            else => return err,
        };
    }

    /// Backward-compatible JSON Step ABI wrapper delegating to `stepTyped` + `ports.writeEffectJson`.
    /// Returned Effect JSON slice is owned by this session's arena until `destroy()`.
    pub fn step(self: *Session, host_reply_json: []const u8) StepError![]const u8 {
        const arena = self.arena_impl.allocator();
        const input: ports.StepInput = switch (self.phase) {
            .init, .finished => .start,
            .await_sleep => blk: {
                var reply_now_ms: i64 = 0;
                if (host_reply_json.len > 0) {
                    if (json_util.parseValueLeaky(arena, host_reply_json)) |v| {
                        if (v == .object) {
                            if (v.object.get("now_ms")) |nv| {
                                reply_now_ms = json_util.parseEpochMs(nv) orelse 0;
                            }
                        }
                    } else |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => {},
                    }
                }
                break :blk .{ .slept = .{ .now_ms = reply_now_ms } };
            },
            else => blk: {
                const parsed_reply = self.parseFirstHttpReply(arena, host_reply_json) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        self.phase = .finished;
                        const err_eff = try self.emitErrorEffect(arena, errors.make(.network_error, "invalid host HTTP reply envelope", null));
                        return ports.writeEffectJson(arena, err_eff);
                    },
                };
                const resps = try arena.alloc(ports.HttpResponse, 1);
                resps[0] = parsed_reply.resp;
                break :blk .{ .http_responses = .{ .responses = resps, .now_ms = parsed_reply.now_ms } };
            },
        };
        const eff = try self.stepTyped(input);
        return ports.writeEffectJson(arena, eff);
    }

    noinline fn stepTypedInner(self: *Session, arena: std.mem.Allocator, input: ports.StepInput) StepError!ports.Effect {
        std.debug.assert(self.step_count <= ports.MAX_SESSION_STEPS);

        if (self.phase == .finished) {
            return self.emitErrorEffect(arena, errors.make(.validation_error, "session already finished", null));
        }

        if (self.step_count >= ports.MAX_SESSION_STEPS) {
            self.phase = .finished;
            return self.emitErrorEffect(arena, errors.make(
                .validation_error,
                "session exceeded maximum step limit",
                "check for infinite retry loops or malformed host responses",
            ));
        }
        self.step_count += 1;
        std.debug.assert(self.step_count <= ports.MAX_SESSION_STEPS);

        switch (input) {
            .start => {},
            .slept => |s| {
                if (s.now_ms != 0) self.now_ms = s.now_ms;
            },
            .http_responses => |hr| {
                if (hr.now_ms != 0) self.now_ms = hr.now_ms;
            },
        }

        var op = self.op orelse {
            self.phase = .finished;
            return self.emitErrorEffect(arena, errors.make(
                .not_found,
                try json_util.concatSlices(arena, &.{ "Unknown operation: ", self.op_name }),
                "run `lebop help` or `lebop_catalog` to list available operations",
            ));
        };
        std.debug.assert(self.op != null);

        if (self.phase == .init) {
            if (input != .start) {
                self.phase = .finished;
                return self.emitErrorEffect(arena, errors.make(.validation_error, "expected .start input for initial session step", null));
            }
            // Unwrap meta_call immediately so validation + policy run on target op.
            if (op.id == .meta_call) {
                if (try ops.validateArgs(arena, op, self.parsed_args)) |verr| {
                    self.phase = .finished;
                    return self.emitErrorEffect(arena, verr);
                }
                const obj = self.parsed_args.object;
                const target_name = json_util.getStr(obj, "op") orelse "";
                const target = ops.findByOpOrTool(target_name) orelse {
                    self.phase = .finished;
                    return self.emitErrorEffect(arena, errors.make(
                        .not_found,
                        try json_util.concatSlices(arena, &.{ "Unknown operation: ", target_name }),
                        "call lebop_catalog to list available operations",
                    ));
                };
                if (target.id == .meta_call) {
                    self.phase = .finished;
                    return self.emitErrorEffect(arena, errors.make(.validation_error, "recursive lebop_call is not allowed", null));
                }
                self.op = target;
                self.op_name = target.op_name;
                self.parsed_args = obj.get("arguments") orelse .{ .object = .empty };
                op = target;
            }
            std.debug.assert(self.op != null and op.id != .meta_call);

            if (try ops.validateArgs(arena, op, self.parsed_args)) |verr| {
                self.phase = .finished;
                return self.emitErrorEffect(arena, verr);
            }
            if (self.read_only_policy and !op.safety.read_only) {
                self.phase = .finished;
                return self.emitErrorEffect(arena, errors.make(
                    .permission_error,
                    try json_util.concatSlices(arena, &.{ "operation ", op.op_name, " is blocked by read_only policy" }),
                    "request read_write capability or use a read-only operation",
                ));
            }

            const args_obj = self.parsed_args.object;
            return switch (op.id) {
                .lint_text => self.execLintText(arena, args_obj),
                .plan_validate => self.execPlanValidate(arena, args_obj),
                .meta_catalog => self.execMetaCatalog(arena, args_obj),
                .meta_schema => self.execMetaSchema(arena, args_obj),
                .teams_list => self.startTeamsList(arena),
                .workspace_explore => self.startWorkspaceExplore(arena, args_obj),
                .workspace_fetch => self.startWorkspaceFetch(arena, args_obj),
                .issues_get => self.startIssuesGet(arena, args_obj),
                .issues_list => self.startIssuesList(arena, args_obj),
                .issues_create => self.startIssuesCreate(arena, args_obj),
                .issues_update => self.startIssuesUpdate(arena, args_obj),
                .issues_archive => self.startIssuesArchive(arena, args_obj),
                .comments_list => self.startCommentsList(arena, args_obj),
                .comments_add => self.startCommentsAdd(arena, args_obj),
                .projects_list => self.startProjectsList(arena, args_obj),
                .projects_get => self.startProjectsGet(arena, args_obj),
                .search_linear => self.startSearchLinear(arena, args_obj),
                .history_list => self.startHistoryList(arena, args_obj),
                .pull_issues => self.startPullIssues(arena, args_obj),
                .cache_status => self.startCacheStatus(arena, args_obj),
                .publish_review => self.startPublishReview(arena, args_obj),
                .publish_apply => self.startPublishApply(arena, args_obj),
                .raw_graphql => self.startRawGraphql(arena, args_obj),
                .meta_call => unreachable,
                else => self.startDomainOp(arena, args_obj),
            };
        }

        if (self.phase == .await_sleep) {
            if (input != .slept) {
                self.phase = .finished;
                return self.emitErrorEffect(arena, errors.make(.validation_error, "expected .slept input while awaiting sleep", null));
            }
            return self.dispatchPendingGraphql(arena);
        }

        const resp = switch (input) {
            .http_responses => |hr| blk: {
                if (hr.responses.len == 0) {
                    self.phase = .finished;
                    return self.emitErrorEffect(arena, errors.make(.network_error, "empty host HTTP response batch", null));
                }
                break :blk hr.responses[0];
            },
            else => {
                self.phase = .finished;
                return self.emitErrorEffect(arena, errors.make(.validation_error, "expected .http_responses input while awaiting HTTP", null));
            },
        };

        self.telemetry.retry_after_seconds = null;
        if (resp.network_error) |ne| {
            return self.maybeRetryOrFail(arena, .{
                .err = errors.make(.network_error, ne, "check your connection and retry"),
                .retry_class = .transient,
            });
        }

        self.telemetry.requests_made += 1;
        for (resp.headers) |h| {
            self.telemetry.observeHeader(h.name, h.value);
        }

        // Check HTTP status first, then parse Linear body ONCE and reuse for error classification + response formatting!
        if (try graphql.classifyHttpStatus(arena, resp.status)) |gerr| {
            return self.maybeRetryOrFail(arena, gerr);
        }

        const parsed_body = json_util.parseValueLeaky(arena, resp.body) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                if (resp.status >= 400) {
                    var num_buf: [24]u8 = undefined;
                    const msg = try json_util.concatSlices(arena, &.{ "Linear API returned HTTP ", json_util.fmtUintBuf(&num_buf, resp.status), " with non-JSON body" });
                    return self.maybeRetryOrFail(arena, .{ .err = errors.make(.network_error, msg, null), .retry_class = .none });
                }
                self.phase = .finished;
                return self.emitErrorEffect(arena, errors.make(.network_error, "Linear API returned invalid JSON body", null));
            },
        };

        if (try graphql.classifyParsedBody(arena, resp.status, parsed_body)) |gerr| {
            const allow_partial = resp.status == 200 and json_util.getPathObj(parsed_body, &.{"data"}) != null and
                ((self.allow_partial_errors and op.id == .raw_graphql) or
                    (self.phase == .await_pull_issues and gerr.err.code == .not_found));
            if (!allow_partial) {
                // Automatic fallback for search_linear when Linear's primary searchIssues errors.
                if (self.phase == .await_search_primary and gerr.retry_class == .none and gerr.err.code != .auth_error) {
                    return self.startSearchFallback(arena, self.parsed_args.object);
                }
                return self.maybeRetryOrFail(arena, gerr);
            }
        }

        self.attempt = 0;
        const args_obj = self.parsed_args.object;

        return switch (self.phase) {
            .await_update_preflight => self.finishUpdatePreflight(arena, args_obj, parsed_body),
            .await_update_mutation => self.finishIssuesUpdate(arena, parsed_body),
            .await_create_team_meta => self.finishCreateTeamMeta(arena, args_obj, parsed_body),
            .await_create_mutation => self.finishIssuesCreate(arena, parsed_body),
            .await_archive_mutation => self.finishIssuesArchive(arena, parsed_body),
            .await_comment_resolve => self.finishCommentResolve(arena, args_obj, parsed_body),
            .await_comment_mutation => self.finishCommentsAdd(arena, parsed_body),
            .await_search_primary => self.finishSearchLinear(arena, args_obj, parsed_body, false),
            .await_search_fallback => self.finishSearchLinear(arena, args_obj, parsed_body, true),
            .await_workspace_explore => self.finishWorkspaceExplore(arena, args_obj, parsed_body),
            .await_workspace_fetch => self.finishWorkspaceFetch(arena, args_obj, parsed_body),
            .await_pull_issues => self.finishPullIssues(arena, args_obj, parsed_body),
            .await_cache_status => self.finishCacheStatus(arena, args_obj, parsed_body),
            .await_publish_review_preflight => self.finishPublishReview(arena, args_obj, parsed_body),
            .await_publish_comment_resolve => self.finishPublishCommentResolve(arena, args_obj, parsed_body),
            .await_publish_batch => self.finishPublishBatch(arena, args_obj, parsed_body),
            .await_domain_op => self.finishDomainOp(arena, args_obj, parsed_body),
            .await_http => switch (op.id) {
                .teams_list => self.finishTeamsList(arena, parsed_body),
                .issues_get => self.finishIssuesGet(arena, args_obj, parsed_body),
                .issues_list => self.finishIssuesList(arena, args_obj, parsed_body),
                .comments_list => self.finishCommentsList(arena, args_obj, parsed_body),
                .projects_list => self.finishProjectsList(arena, args_obj, parsed_body),
                .projects_get => self.finishProjectsGet(arena, args_obj, parsed_body),
                .history_list => self.finishHistoryList(arena, args_obj, parsed_body),
                .raw_graphql => self.finishRawGraphql(arena, parsed_body),
                else => unreachable,
            },
            else => unreachable,
        };
    }

    fn requireAuth(self: *Session, arena: std.mem.Allocator) StepError!?ports.Effect {
        if (self.auth_header.len == 0) {
            self.phase = .finished;
            return try self.emitErrorEffect(arena, errors.make(
                .auth_error,
                "no Linear credentials found",
                "set LEBOP_SANDBOX_TOKEN / LINEAR_API_KEY or run `lebop auth login`",
            ));
        }
        return null;
    }

    noinline fn startGraphql(
        self: *Session,
        arena: std.mem.Allocator,
        query: []const u8,
        variables_json: ?[]const u8,
        idempotent: bool,
        next_phase: Phase,
    ) StepError!ports.Effect {
        std.debug.assert(query.len > 0);
        std.debug.assert(next_phase != .init and next_phase != .await_sleep and next_phase != .finished);
        if (try self.requireAuth(arena)) |err_eff| return err_eff;
        self.pending_query = query;
        self.pending_variables = variables_json;
        self.pending_is_idempotent = idempotent;
        self.phase = next_phase;
        return self.dispatchPendingGraphql(arena);
    }

    noinline fn dispatchPendingGraphql(self: *Session, arena: std.mem.Allocator) StepError!ports.Effect {
        std.debug.assert(self.pending_query != null);
        std.debug.assert(self.auth_header.len > 0);
        const body = try graphql.buildRequestBody(arena, self.pending_query.?, self.pending_variables);
        const headers = try arena.alloc(ports.Header, 3);
        headers[0] = .{ .name = "Content-Type", .value = "application/json" };
        headers[1] = .{ .name = "Accept", .value = "application/json" };
        headers[2] = .{ .name = "Authorization", .value = self.auth_header };
        const reqs = try arena.alloc(ports.HttpRequest, 1);
        reqs[0] = .{
            .id = 1,
            .method = "POST",
            .url = self.api_url,
            .headers = headers,
            .body = body,
        };
        if (self.phase == .await_sleep) {
            std.debug.assert(self.resume_phase != .init and self.resume_phase != .await_sleep and self.resume_phase != .finished);
            self.phase = self.resume_phase;
        }
        return .{ .http_batch = reqs };
    }

    noinline fn maybeRetryOrFail(self: *Session, arena: std.mem.Allocator, info: graphql.GraphqlErrorInfo) StepError!ports.Effect {
        std.debug.assert(self.phase != .init and self.phase != .await_sleep and self.phase != .finished);
        const can_retry = self.pending_is_idempotent and info.retry_class != .none and (self.attempt + 1) < rate_limit.DEFAULT_MAX_ATTEMPTS;
        if (can_retry) {
            const delay_opt = rate_limit.computeRetryDelayMsSeeded(
                self.attempt,
                info.retry_class == .rate_limit,
                self.telemetry.retry_after_seconds,
                self.rng_seed,
            );
            if (delay_opt) |delay_ms| {
                self.attempt += 1;
                self.resume_phase = self.phase;
                self.phase = .await_sleep;
                return .{ .sleep_ms = delay_ms };
            }
        }
        self.phase = .finished;
        return self.emitErrorEffect(arena, info.err);
    }

    // --- Pure local ops ---

    noinline fn execLintText(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) StepError!ports.Effect {
        self.phase = .finished;
        const text = json_util.getStr(args, "content") orelse "";
        const do_fix = json_util.getBool(args, "fix") orelse false;

        const initial_warnings = (try lint.lintMarkdown(arena, text, false)).warnings;
        var final_warnings = initial_warnings;
        var fixed_content: ?[]u8 = null;
        var passes: usize = 0;

        if (do_fix and hasFixableWarning(initial_warnings)) {
            var current = text;
            const max_passes: usize = 10;
            while (passes < max_passes) {
                const res = try lint.lintMarkdown(arena, current, true);
                if (res.fixed_count == 0 or res.fixed_text == null or std.mem.eql(u8, res.fixed_text.?, current)) {
                    final_warnings = res.warnings;
                    fixed_content = res.fixed_text orelse try arena.dupe(u8, current);
                    break;
                }
                current = res.fixed_text.?;
                fixed_content = res.fixed_text;
                final_warnings = res.warnings;
                passes += 1;
                if (!hasFixableWarning(res.warnings)) break;
            }
        }

        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        var ow = json_util.ObjWriter.init(&jw);
        try json_util.EnvelopeBuilder.begin(&jw, true);
        try ow.kvUsize("warning_count", initial_warnings.len);
        try jw.objectField("warnings");
        try writeWarningsArray(initial_warnings, &jw);
        if (do_fix) {
            try ow.kvBool("fixed", passes > 0);
            try ow.kvStr("fixed_content", fixed_content orelse text);
            try ow.kvUsize("fix_passes", passes);
            try ow.kvUsize("remaining_warning_count", final_warnings.len);
            try jw.objectField("remaining_warnings");
            try writeWarningsArray(final_warnings, &jw);
        }
        try json_util.EnvelopeBuilder.end(&jw);
        return .{ .done = out.written() };
    }

    noinline fn execMetaCatalog(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) StepError!ports.Effect {
        self.phase = .finished;
        const domain_filter = json_util.getStr(args, "domain");

        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        var ow = json_util.ObjWriter.init(&jw);
        try json_util.EnvelopeBuilder.begin(&jw, true);
        try jw.objectField("ops");
        try jw.beginArray();
        for (&ops.ALL_OPS) |*o| {
            if (o.in_compact) continue;
            if (self.read_only_policy and !o.safety.read_only) continue;
            if (domain_filter) |df| {
                if (!std.mem.eql(u8, o.domain, df)) continue;
            }
            try jw.beginObject();
            try ow.kvStr("op", o.op_name);
            try ow.kvStr("tool", o.mcp_tool);
            try ow.kvStr("cli", o.cli_command);
            try ow.kvStr("domain", o.domain);
            try ow.kvBool("read_only", o.safety.read_only);
            try ow.kvStr("summary", o.title);
            try jw.endObject();
        }
        try jw.endArray();
        try json_util.EnvelopeBuilder.end(&jw);
        return .{ .done = out.written() };
    }

    noinline fn execMetaSchema(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) StepError!ports.Effect {
        self.phase = .finished;
        const target_name = json_util.getStr(args, "op") orelse "";
        const target = ops.findByOpOrTool(target_name) orelse {
            return self.emitErrorEffect(arena, errors.make(
                .not_found,
                try json_util.concatSlices(arena, &.{ "Unknown operation: ", target_name }),
                "call lebop_catalog to list operations",
            ));
        };

        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        var ow = json_util.ObjWriter.init(&jw);
        try json_util.EnvelopeBuilder.begin(&jw, true);
        try ow.kvStr("op", target.op_name);
        try ow.kvStr("tool", target.mcp_tool);
        try ow.kvStr("cli", target.cli_command);
        try ow.kvStr("description", target.description);
        try jw.objectField("inputSchema");
        try ops.writeInputSchemaJson(target, &jw);
        try json_util.EnvelopeBuilder.end(&jw);
        return .{ .done = out.written() };
    }

    // --- teams.list ---

    fn startTeamsList(self: *Session, arena: std.mem.Allocator) StepError!ports.Effect {
        const q = g("query ListTeams($first: Int!) { teams(first: $first) { nodes { id key name description } pageInfo { hasNextPage endCursor } } }");
        return self.startGraphql(arena, q, "{\"first\":250}", true, .await_http);
    }

    noinline fn finishTeamsList(self: *Session, arena: std.mem.Allocator, parsed: std.json.Value) StepError!ports.Effect {
        self.phase = .finished;
        const nodes = getPathArr(parsed, &.{ "data", "teams", "nodes" }) orelse &.{};

        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        var ow = json_util.ObjWriter.init(&jw);
        try json_util.EnvelopeBuilder.begin(&jw, true);
        try jw.objectField("teams");
        try jw.beginArray();
        for (nodes) |n| {
            if (n != .object) continue;
            const o = n.object;
            try jw.beginObject();
            try ow.kvStr("key", json_util.getStr(o, "key") orelse "");
            try ow.kvStr("name", json_util.getStr(o, "name") orelse "");
            try ow.kvStr("id", json_util.getStr(o, "id") orelse "");
            try ow.kvNullStr("description", json_util.getStr(o, "description"));
            try jw.endObject();
        }
        try jw.endArray();
        if (!self.actionable_next_only) {
            try ow.kvStrArr("next", if (self.surface == .mcp) &.{ "get_team", "list_issues" } else &.{ "list --team <key>", "show <id>" });
        }
        try self.telemetry.writeMetaJson(self.workspace, &jw);
        try json_util.EnvelopeBuilder.end(&jw);
        return .{ .done = out.written() };
    }

    // --- issues.get (single + batched AXI #2 + --fields + --max-bytes) ---

    noinline fn startIssuesGet(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) StepError!ports.Effect {
        var ids: std.ArrayList([]const u8) = .empty;
        if (json_util.getStr(args, "identifier")) |id| {
            if (id.len > 0) try ids.append(arena, try normalizeId(arena, id));
        }
        if (json_util.getArr(args, "identifiers")) |items| {
            if (items.len > ports.MAX_BATCH_SIZE) {
                self.phase = .finished;
                return self.emitErrorEffect(arena, errors.make(
                    .validation_error,
                    "issues.get accepts at most 50 identifiers per batch",
                    "split identifiers[] into batches of at most 50 items",
                ));
            }
            for (items) |elem| {
                if (elem == .string and elem.string.len > 0) {
                    if (ids.items.len >= ports.MAX_BATCH_SIZE) {
                        self.phase = .finished;
                        return self.emitErrorEffect(arena, errors.make(
                            .validation_error,
                            "issues.get accepts at most 50 identifiers per batch",
                            "split identifiers[] into batches of at most 50 items",
                        ));
                    }
                    try ids.append(arena, try normalizeId(arena, elem.string));
                }
            }
        }
        if (ids.items.len == 0) {
            self.phase = .finished;
            return self.emitErrorEffect(arena, errors.make(.validation_error, "identifier (or identifiers[]) is required", "pass an issue identifier like LEB-1 or UUID"));
        }
        std.debug.assert(ids.items.len <= ports.MAX_BATCH_SIZE);
        for (ids.items) |id| {
            if (!graphql.isSafeIssueIdentifier(id)) {
                self.phase = .finished;
                return self.emitErrorEffect(arena, errors.make(.validation_error, try json_util.concatSlices(arena, &.{ "invalid issue identifier: ", id }), "expected TEAM-123 or UUID"));
            }
        }

        self.requested_count = ids.items.len;
        std.debug.assert(self.requested_count >= 1 and self.requested_count <= ports.MAX_BATCH_SIZE);

        const include_comments = json_util.getBool(args, "include_comments") orelse false;
        const include_relations = json_util.getBool(args, "include_relations") orelse (self.surface == .cli);
        const q = try buildAliasedIssueQuery(arena, "PullIssues", ids.items, include_comments, include_relations);
        return self.startGraphql(arena, q, null, true, .await_http);
    }

    noinline fn finishIssuesGet(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, parsed: std.json.Value) StepError!ports.Effect {
        self.phase = .finished;
        const data_obj = json_util.getPathObj(parsed, &.{"data"}) orelse {
            return self.emitErrorEffect(arena, errors.make(.network_error, "missing data object in Linear response", null));
        };

        const is_batch = args.get("identifiers") != null and args.get("identifier") == null;
        const full_content = json_util.getBool(args, "full_content") orelse false;
        const max_bytes: ?usize = json_util.getPositiveUsize(args, "max_bytes");
        const fields_csv = json_util.getStr(args, "fields");
        const field_mask = FieldMask.parse(fields_csv);

        if (is_batch) {
            std.debug.assert(self.requested_count <= ports.MAX_BATCH_SIZE);
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            var ow = json_util.ObjWriter.init(&jw);
            try json_util.EnvelopeBuilder.begin(&jw, true);
            try jw.objectField("issues");
            try jw.beginArray();
            var count: usize = 0;
            var alias_buf: [28]u8 = undefined;
            for (0..self.requested_count) |idx| {
                const alias = formatPrefixedUint(&alias_buf, "a", idx);
                const node = data_obj.get(alias) orelse continue;
                if (node != .object) continue;
                try writeProjectedIssueRow(node.object, field_mask, full_content, max_bytes, &jw);
                count += 1;
            }
            try jw.endArray();
            try ow.kvUsize("count", count);
            try self.telemetry.writeMetaJson(self.workspace, &jw);
            try json_util.EnvelopeBuilder.end(&jw);
            return .{ .done = out.written() };
        }

        const node = data_obj.get("a0") orelse {
            return self.emitErrorEffect(arena, errors.make(.not_found, "issue not found", "verify the issue identifier/UUID exists"));
        };
        if (node != .object) {
            const req_id = json_util.getStr(args, "identifier") orelse "unknown";
            return self.emitErrorEffect(arena, errors.make(.not_found, try json_util.concatSlices(arena, &.{ "not found: ", req_id }), "verify the issue identifier/UUID exists; run list_issues to discover issues"));
        }

        const io = node.object;
        const ident = json_util.getStr(io, "identifier") orelse "";
        const desc_raw = json_util.getStr(io, "description") orelse "";
        const applied = content_size.applyPolicy(desc_raw, full_content, max_bytes);

        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(desc_raw, &digest, .{});
        const desc_hash = std.fmt.bytesToHex(digest, .lower);

        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        var ow = json_util.ObjWriter.init(&jw);
        try json_util.EnvelopeBuilder.begin(&jw, true);

        if (fields_csv != null) {
            try jw.objectField("issue");
            try writeProjectedIssueRow(io, field_mask, full_content, max_bytes, &jw);
        } else {
            try jw.objectField("issue");
            try jw.beginObject();
            try jw.objectField("metadata");
            try writeIssueMetadataJson(io, &desc_hash, self.omit_nulls, &jw);
            try ow.kvStr("description", applied.value);

            if (getPathArr(.{ .object = io }, &.{ "comments", "nodes" })) |cn| {
                try jw.objectField("comments");
                try jw.beginArray();
                for (cn) |c| {
                    if (c != .object) continue;
                    const co = c.object;
                    const cap = content_size.applyPolicy(json_util.getStr(co, "body") orelse "", full_content, max_bytes);
                    try jw.beginObject();
                    try jw.objectField("frontmatter");
                    try jw.beginObject();
                    try ow.kvStr("id", json_util.getStr(co, "id") orelse "");
                    try ow.kvStr("author", json_util.getPathStr(c, &.{ "user", "email" }) orelse "unknown");
                    try ow.kvStr("author_name", json_util.getPathStr(c, &.{ "user", "name" }) orelse "unknown");
                    try ow.kvStr("created_at", json_util.getStr(co, "createdAt") orelse "");
                    try ow.kvStr("updated_at", json_util.getStr(co, "updatedAt") orelse "");
                    try jw.endObject();
                    try ow.kvStr("body", cap.value);
                    try jw.endObject();
                }
                try jw.endArray();
            }

            if (io.get("relations") != null or io.get("inverseRelations") != null) {
                try jw.objectField("relations");
                try jw.beginObject();
                try jw.objectField("outbound");
                try writeRelationsArray(io.get("relations"), "relatedIssue", &jw);
                try jw.objectField("inbound");
                try writeRelationsArray(io.get("inverseRelations"), "issue", &jw);
                try jw.endObject();
            }

            try jw.objectField("content");
            try writeContentMetaJson(applied, &jw);
            try jw.endObject(); // issue

            try jw.objectField("content");
            try writeContentMetaJson(applied, &jw);
        }

        if (applied.truncated) {
            if (self.surface == .mcp) {
                try ow.kvStrArr("next", &.{ try json_util.concatSlices(arena, &.{ "get_issue identifier=", ident, " full_content=true" }), "update_issue" });
            } else {
                try ow.kvStrArr("next", &.{
                    try json_util.concatSlices(arena, &.{ "show ", ident, " --content-file ./content.md" }),
                    try json_util.concatSlices(arena, &.{ "show ", ident, " --full-content" }),
                });
            }
        } else if (!self.actionable_next_only) {
            if (self.surface == .mcp) {
                try ow.kvStrArr("next", &.{ "update_issue", "list_comments" });
            } else {
                try ow.kvStrArr("next", &.{
                    try json_util.concatSlices(arena, &.{ "show ", ident, " --comments" }),
                    try json_util.concatSlices(arena, &.{ "set ", ident, " --state …" }),
                });
            }
        }
        try self.telemetry.writeMetaJson(self.workspace, &jw);
        try json_util.EnvelopeBuilder.end(&jw);
        return .{ .done = out.written() };
    }

    // --- issues.list (single-trip GraphQL, no N+1) ---

    noinline fn startIssuesList(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) StepError!ports.Effect {
        const limit_raw = json_util.getInt(args, "limit") orelse 50;
        const first: i64 = if (limit_raw <= 0 or limit_raw > 250) 250 else limit_raw;
        const all_teams = json_util.getBool(args, "all_teams") orelse false;
        const field_mask = FieldMask.parse(json_util.getStr(args, "fields"));

        var vars_out: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vars_out.writer };
        var ow = json_util.ObjWriter.init(&vw);
        try vw.beginObject();
        try ow.kvInt("first", first);
        try ow.kvOptStr("after", json_util.getStr(args, "cursor"));
        try ow.kvOptBool("includeArchived", json_util.getBool(args, "include_archived"));

        try vw.objectField("filter");
        try vw.beginObject();
        if (!all_teams) {
            if (json_util.getStr(args, "team")) |t| try ow.kvNestedEqFilter("team", "key", try json_util.toUpper(arena, t));
        }
        if (json_util.getStr(args, "state")) |st| {
            try ow.kvNestedEqFilter("state", "name", st);
        } else if (json_util.getStr(args, "state_type")) |stt| {
            try ow.kvNestedEqFilter("state", "type", stt);
        }
        if (json_util.getStr(args, "project_id")) |pid| {
            try ow.kvNestedEqFilter("project", "id", pid);
        } else if (json_util.getStr(args, "project")) |pname| {
            try ow.kvNestedEqFilter("project", "name", pname);
        }
        if (json_util.getBool(args, "unassigned") orelse false) {
            try ow.kvRaw("assignee", "{\"null\":true}");
        } else if (json_util.getStr(args, "assignee")) |who| {
            if (!std.mem.eql(u8, who, "*")) {
                const sub = if (std.mem.findScalar(u8, who, '@') != null) "email" else "name";
                try ow.kvNestedEqFilter("assignee", sub, who);
            }
        }
        if (json_util.getInt(args, "priority")) |prio| {
            try vw.objectField("priority");
            try vw.beginObject();
            try ow.kvInt("eq", prio);
            try vw.endObject();
        }
        if (json_util.getStr(args, "search")) |term| {
            try vw.objectField("searchableContent");
            try vw.beginObject();
            try ow.kvStr("contains", term);
            try vw.endObject();
        }
        if (args.get("label")) |lv| {
            if (lv == .array and lv.array.items.len > 0) {
                try vw.objectField("labels");
                try vw.beginObject();
                try vw.objectField("some");
                try vw.beginObject();
                try vw.objectField("name");
                try vw.beginObject();
                try ow.kvVal("in", lv);
                try vw.endObject();
                try vw.endObject();
                try vw.endObject();
            }
        }
        try vw.endObject();
        try vw.endObject();

        const query = if (field_mask.needsExtendedListFields()) LIST_ISSUES_EXTENDED_QUERY else LIST_ISSUES_QUERY;
        return self.startGraphql(arena, query, vars_out.written(), true, .await_http);
    }

    noinline fn finishIssuesList(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, parsed: std.json.Value) StepError!ports.Effect {
        self.phase = .finished;
        const nodes = getPathArr(parsed, &.{ "data", "issues", "nodes" }) orelse &.{};
        const has_next = getPathBool(parsed, &.{ "data", "issues", "pageInfo", "hasNextPage" }) orelse false;
        const end_cursor = json_util.getPathStr(parsed, &.{ "data", "issues", "pageInfo", "endCursor" });

        const all_teams = json_util.getBool(args, "all_teams") orelse (json_util.getStr(args, "team") == null);
        const team_upper: ?[]const u8 = if (!all_teams)
            if (json_util.getStr(args, "team")) |t| try json_util.toUpper(arena, t) else null
        else
            null;
        const limit_val = json_util.getInt(args, "limit") orelse 50;
        const field_mask = FieldMask.parse(json_util.getStr(args, "fields"));

        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        var ow = json_util.ObjWriter.init(&jw);
        try json_util.EnvelopeBuilder.begin(&jw, true);
        try jw.objectField("scope");
        try jw.beginObject();
        try ow.kvStr("type", if (team_upper != null) "team" else "all");
        try ow.kvNullStr("team", team_upper);
        try jw.endObject();
        try ow.kvNullStr("team", team_upper);
        try ow.kvBool("all_teams", team_upper == null);
        try ow.kvUsize("count", nodes.len);
        try ow.kvInt("limit", limit_val);
        try ow.kvBool("has_more", has_next);
        try ow.kvNullStr("next_cursor", if (has_next) end_cursor else null);
        try ow.kvBool("truncated", has_next);

        try jw.objectField("issues");
        try jw.beginArray();
        for (nodes) |n| {
            if (n != .object) continue;
            try writeProjectedIssueRow(n.object, field_mask, false, null, &jw);
        }
        try jw.endArray();

        if (has_next and end_cursor != null) {
            try ow.kvStrArr("next", &.{try json_util.concatSlices(arena, &.{ if (self.surface == .mcp) "list_issues cursor=" else "--cursor ", end_cursor.? })});
        } else if (!self.actionable_next_only) {
            try ow.kvStrArr("next", if (self.surface == .mcp) &.{ "get_issue", "list_issues fields=full" } else &.{ "show <id>", "list --fields full" });
        }
        try self.telemetry.writeMetaJson(self.workspace, &jw);
        try json_util.EnvelopeBuilder.end(&jw);
        return .{ .done = out.written() };
    }

    // --- issues.update (1 RTT for direct updates including TEAM-NN; lean preflight when CAS-only!) ---

    noinline fn startIssuesUpdate(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) StepError!ports.Effect {
        const norm_id = try normalizeId(arena, json_util.getStr(args, "identifier") orelse "");
        if (!graphql.isSafeIssueIdentifier(norm_id)) {
            self.phase = .finished;
            return self.emitErrorEffect(arena, errors.make(.validation_error, "invalid issue identifier", "expected TEAM-123 or UUID"));
        }

        const has_patch = args.get("description_patch") != null;
        const has_desc = args.get("description") != null;
        if (has_patch and has_desc) {
            self.phase = .finished;
            return self.emitErrorEffect(arena, errors.make(.validation_error, "cannot pass both `description` and `description_patch`", "use either full `description` or surgical `description_patch`"));
        }

        // Linear's `issueUpdate(id: String!, ...)` accepts TEAM-123 directly — skip preflight unless patching or CAS-checking!
        const needs_preflight = has_patch or args.get("expected_updated_at") != null;
        if (needs_preflight) {
            const q = if (has_patch)
                g("query IssuePreflight($id: String!) { issue(id: $id) { id identifier description updatedAt } }")
            else
                g("query IssueCasPreflight($id: String!) { issue(id: $id) { id identifier updatedAt } }");
            return self.startGraphql(arena, q, try json_util.idVarsJson(arena, norm_id), true, .await_update_preflight);
        }

        self.resolved_issue_id = norm_id;
        return self.dispatchIssueUpdateMutation(arena, args, norm_id, json_util.getStr(args, "description"));
    }

    noinline fn finishUpdatePreflight(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, parsed: std.json.Value) StepError!ports.Effect {
        const io = json_util.getPathObj(parsed, &.{ "data", "issue" }) orelse {
            self.phase = .finished;
            return self.emitErrorEffect(arena, errors.make(.not_found, "issue not found", "verify the issue identifier exists"));
        };
        const uuid = json_util.getStr(io, "id") orelse "";
        const remote_updated_at = json_util.getStr(io, "updatedAt") orelse "";
        self.resolved_issue_id = uuid;

        if (json_util.getStr(args, "expected_updated_at")) |expected| {
            if (!std.mem.eql(u8, expected, remote_updated_at)) {
                self.phase = .finished;
                return self.emitErrorEffect(arena, errors.make(
                    .cas_error,
                    try json_util.concatSlices(arena, &.{ "stale issue: expected updatedAt=", expected, ", remote has ", remote_updated_at }),
                    "re-fetch the issue before updating",
                ));
            }
        }

        var next_desc: ?[]const u8 = json_util.getStr(args, "description");
        if (json_util.getArr(args, "description_patch")) |items| {
            var hunks: std.ArrayList(patch.PatchHunk) = .empty;
            for (items) |elem| {
                if (elem != .object) continue;
                try hunks.append(arena, .{
                    .old = json_util.getStr(elem.object, "old") orelse "",
                    .new = json_util.getStr(elem.object, "new") orelse "",
                    .replace_all = json_util.getBool(elem.object, "replace_all") orelse false,
                });
            }
            const current_desc = json_util.getStr(io, "description") orelse "";
            next_desc = patch.applyPatches(arena, current_desc, hunks.items) catch |perr| {
                self.phase = .finished;
                const msg = switch (perr) {
                    error.EmptyOldText => "description_patch hunk has empty `old` string",
                    error.TargetNotFound => "description_patch `old` text not found in current issue description",
                    error.AmbiguousTarget => "description_patch `old` text matched multiple locations; provide more context or set replace_all=true",
                    error.OutOfMemory => return error.OutOfMemory,
                };
                return self.emitErrorEffect(arena, errors.make(.validation_error, msg, "fetch latest description and adjust patch context"));
            };
        }

        return self.dispatchIssueUpdateMutation(arena, args, uuid, next_desc);
    }

    noinline fn dispatchIssueUpdateMutation(
        self: *Session,
        arena: std.mem.Allocator,
        args: std.json.ObjectMap,
        target_id: []const u8,
        raw_desc: ?[]const u8,
    ) StepError!ports.Effect {
        var final_desc = raw_desc;
        if (raw_desc) |d| {
            if (json_util.getBool(args, "lint_fix") orelse false) {
                const res = try lint.lintMarkdown(arena, d, true);
                if (res.fixed_text) |ft| final_desc = ft;
            }
        }

        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        var ow = json_util.ObjWriter.init(&vw);
        try vw.beginObject();
        try ow.kvStr("id", target_id);
        try vw.objectField("input");
        try vw.beginObject();
        const field_count = try writeIssueUpdateFields(&ow, args, final_desc);
        try vw.endObject();
        try vw.endObject();

        if (field_count == 0) {
            self.phase = .finished;
            return self.emitErrorEffect(arena, errors.make(.validation_error, "no update fields provided", "pass at least one field such as title, description, description_patch, priority, estimate, state_id, or due_date"));
        }

        const q = g("mutation IssueUpdate($id: String!, $input: IssueUpdateInput!) { issueUpdate(id: $id, input: $input) { success issue { id identifier title priority estimate url updatedAt state { id name type } } } }");
        return self.startGraphql(arena, q, vo.written(), true, .await_update_mutation);
    }

    noinline fn finishIssuesUpdate(self: *Session, arena: std.mem.Allocator, parsed: std.json.Value) StepError!ports.Effect {
        self.phase = .finished;
        const upd = json_util.getPathObj(parsed, &.{ "data", "issueUpdate" }) orelse {
            return self.emitErrorEffect(arena, errors.make(.network_error, "missing issueUpdate payload", null));
        };
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        var ow = json_util.ObjWriter.init(&jw);
        try json_util.EnvelopeBuilder.begin(&jw, true);
        try ow.kvBool("success", json_util.getBool(upd, "success") orelse true);
        if (upd.get("issue")) |iv| try ow.kvVal("issue", iv);
        try self.telemetry.writeMetaJson(self.workspace, &jw);
        try json_util.EnvelopeBuilder.end(&jw);
        return .{ .done = out.written() };
    }

    // --- plan.validate (pure Sans-IO) ---

    noinline fn execPlanValidate(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) StepError!ports.Effect {
        self.phase = .finished;
        const items = json_util.getArr(args, "files") orelse {
            return self.emitErrorEffect(arena, errors.make(.invalid_arguments, "files array is required", null));
        };
        var vfiles: std.ArrayList(plan_mod.VirtualFile) = .empty;
        for (items) |elem| {
            if (elem != .object) continue;
            const name = json_util.getStr(elem.object, "name") orelse continue;
            try vfiles.append(arena, .{ .name = name, .content = json_util.getStr(elem.object, "content") orelse "" });
        }
        const res = try plan_mod.validatePlan(arena, vfiles.items);
        return .{ .done = try plan_mod.formatValidationJson(arena, res) };
    }

    // --- issues.create (lean team resolve when no named lookups needed -> non-retryable issueCreate) ---

    noinline fn startIssuesCreate(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) StepError!ports.Effect {
        const team = std.mem.trim(u8, json_util.getStr(args, "team") orelse "", " \t\r\n");
        const title = std.mem.trim(u8, json_util.getStr(args, "title") orelse "", " \t\r\n");
        if (team.len == 0 or title.len == 0) {
            self.phase = .finished;
            return self.emitErrorEffect(arena, errors.make(.validation_error, "team and non-empty title are required", null));
        }
        const needs_meta = args.get("state") != null or args.get("project") != null or args.get("labels") != null;
        const q = if (needs_meta) ops_projects.RESOLVE_TEAM_BY_KEY_QUERY else ops_projects.RESOLVE_TEAM_ID_QUERY;
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        var ow = json_util.ObjWriter.init(&vw);
        try vw.beginObject();
        try ow.kvStr("key", try json_util.toUpper(arena, team));
        try vw.endObject();
        return self.startGraphql(arena, q, vo.written(), true, .await_create_team_meta);
    }

    noinline fn finishCreateTeamMeta(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, parsed: std.json.Value) StepError!ports.Effect {
        const built = try ops_projects.buildCreateIssueVariables(arena, args, parsed);
        if (built.err) |e| {
            self.phase = .finished;
            return self.emitErrorEffect(arena, e);
        }
        return self.startGraphql(arena, ops_projects.CREATE_ISSUE_MUTATION, built.vars_json, false, .await_create_mutation);
    }

    fn finishIssuesCreate(self: *Session, arena: std.mem.Allocator, parsed: std.json.Value) StepError!ports.Effect {
        self.phase = .finished;
        const formatted = try ops_projects.formatCreateIssue(arena, parsed, self.surface == .mcp, self.actionable_next_only, self.telemetry, self.workspace);
        return if (formatted.is_error) .{ .err = formatted.json } else .{ .done = formatted.json };
    }

    // --- issues.archive (1 RTT! issueArchive accepts TEAM-NN directly & returns entity { id identifier }) ---

    noinline fn startIssuesArchive(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) StepError!ports.Effect {
        if (!(json_util.getBool(args, "confirm") orelse false)) {
            self.phase = .finished;
            return self.emitErrorEffect(arena, errors.make(.validation_error, "archiving an issue requires confirm=true", "pass --yes / confirm: true to confirm archiving"));
        }
        const norm_id = try normalizeId(arena, json_util.getStr(args, "identifier") orelse "");
        if (!graphql.isSafeIssueIdentifier(norm_id)) {
            self.phase = .finished;
            return self.emitErrorEffect(arena, errors.make(.validation_error, "invalid issue identifier", "expected TEAM-123 or UUID"));
        }
        self.resolved_issue_ident = norm_id;
        if (graphql.isUuid(norm_id)) self.resolved_issue_id = norm_id;
        return self.startGraphql(arena, ops_projects.ARCHIVE_ISSUE_MUTATION, try json_util.idVarsJson(arena, norm_id), false, .await_archive_mutation);
    }

    noinline fn finishIssuesArchive(self: *Session, arena: std.mem.Allocator, parsed: std.json.Value) StepError!ports.Effect {
        self.phase = .finished;
        const ok = getPathBool(parsed, &.{ "data", "issueArchive", "success" }) orelse false;
        if (!ok) {
            return self.emitErrorEffect(arena, errors.make(.validation_error, "Linear failed to archive issue", null));
        }
        const ent_id = json_util.getPathStr(parsed, &.{ "data", "issueArchive", "entity", "id" }) orelse self.resolved_issue_id orelse "";
        const ent_ident = json_util.getPathStr(parsed, &.{ "data", "issueArchive", "entity", "identifier" }) orelse self.resolved_issue_ident orelse "";

        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        var ow = json_util.ObjWriter.init(&jw);
        try json_util.EnvelopeBuilder.begin(&jw, true);
        try ow.kvBool("archived", true);
        try ow.kvStr("identifier", ent_ident);
        try ow.kvStr("id", ent_id);
        try self.telemetry.writeMetaJson(self.workspace, &jw);
        try json_util.EnvelopeBuilder.end(&jw);
        return .{ .done = out.written() };
    }

    // --- comments.list & comments.add ---

    noinline fn startCommentsList(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) StepError!ports.Effect {
        const norm_id = try normalizeId(arena, json_util.getStr(args, "identifier") orelse "");
        if (!graphql.isSafeIssueIdentifier(norm_id)) {
            self.phase = .finished;
            return self.emitErrorEffect(arena, errors.make(.validation_error, "invalid issue identifier", "expected TEAM-123 or UUID"));
        }
        self.resolved_issue_ident = norm_id;
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        var ow = json_util.ObjWriter.init(&vw);
        try vw.beginObject();
        try ow.kvStr("id", norm_id);
        try ow.kvInt("first", @max(@as(i64, 1), @min(json_util.getInt(args, "limit") orelse 50, 250)));
        try ow.kvOptStr("after", json_util.getStr(args, "cursor"));
        try vw.endObject();
        return self.startGraphql(arena, ops_social.LIST_COMMENTS_QUERY, vo.written(), true, .await_http);
    }

    fn finishCommentsList(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, parsed: std.json.Value) StepError!ports.Effect {
        self.phase = .finished;
        const req_id = self.resolved_issue_ident orelse (json_util.getStr(args, "identifier") orelse "");
        const formatted = try ops_social.formatCommentsList(arena, parsed, req_id, self.surface == .mcp, self.actionable_next_only, self.telemetry, self.workspace);
        return if (formatted.is_error) .{ .err = formatted.json } else .{ .done = formatted.json };
    }

    noinline fn startCommentsAdd(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) StepError!ports.Effect {
        const norm_id = try normalizeId(arena, json_util.getStr(args, "identifier") orelse "");
        if (!graphql.isSafeIssueIdentifier(norm_id)) {
            self.phase = .finished;
            return self.emitErrorEffect(arena, errors.make(.validation_error, "invalid issue identifier", "expected TEAM-123 or UUID"));
        }
        if (std.mem.trim(u8, json_util.getStr(args, "body") orelse "", " \t\r\n").len == 0) {
            self.phase = .finished;
            return self.emitErrorEffect(arena, errors.make(.validation_error, "comment body cannot be empty", null));
        }
        self.resolved_issue_ident = norm_id;
        if (graphql.isUuid(norm_id)) {
            self.resolved_issue_id = norm_id;
            return self.dispatchCreateComment(arena, args, norm_id);
        }
        return self.startGraphql(arena, ops_social.RESOLVE_ISSUE_ID_QUERY, try json_util.idVarsJson(arena, norm_id), true, .await_comment_resolve);
    }

    noinline fn finishCommentResolve(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, parsed: std.json.Value) StepError!ports.Effect {
        const iss = json_util.getPathObj(parsed, &.{ "data", "issue" }) orelse {
            self.phase = .finished;
            return self.emitErrorEffect(arena, errors.make(.not_found, "issue not found", "verify the issue identifier exists"));
        };
        const uuid = json_util.getStr(iss, "id") orelse "";
        self.resolved_issue_id = uuid;
        if (json_util.getStr(iss, "identifier")) |ident| self.resolved_issue_ident = ident;
        return self.dispatchCreateComment(arena, args, uuid);
    }

    noinline fn dispatchCreateComment(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, uuid: []const u8) StepError!ports.Effect {
        var final_body = json_util.getStr(args, "body") orelse "";
        if (json_util.getBool(args, "lint_fix") orelse false) {
            const res = try lint.lintMarkdown(arena, final_body, true);
            if (res.fixed_text) |ft| final_body = ft;
        }
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        var ow = json_util.ObjWriter.init(&vw);
        try vw.beginObject();
        try vw.objectField("input");
        try vw.beginObject();
        try ow.kvStr("issueId", uuid);
        try ow.kvStr("body", final_body);
        try ow.kvOptStr("parentId", json_util.getStr(args, "parent_id"));
        try vw.endObject();
        try vw.endObject();
        return self.startGraphql(arena, ops_social.CREATE_COMMENT_MUTATION, vo.written(), false, .await_comment_mutation);
    }

    fn finishCommentsAdd(self: *Session, arena: std.mem.Allocator, parsed: std.json.Value) StepError!ports.Effect {
        self.phase = .finished;
        const formatted = try ops_social.formatCommentAdd(arena, parsed, self.resolved_issue_ident orelse "", self.surface == .mcp, self.actionable_next_only, self.telemetry, self.workspace);
        return if (formatted.is_error) .{ .err = formatted.json } else .{ .done = formatted.json };
    }

    // --- projects.list & projects.get ---

    noinline fn startProjectsList(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) StepError!ports.Effect {
        const all_teams = json_util.getBool(args, "all_teams") orelse false;
        const team = json_util.getStr(args, "team");
        const is_team_scoped = !all_teams and team != null and team.?.len > 0;

        self.projects_team_scoped = is_team_scoped;
        self.projects_team_label = if (is_team_scoped) try json_util.toUpper(arena, team.?) else "all";

        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        var ow = json_util.ObjWriter.init(&vw);
        try vw.beginObject();
        if (is_team_scoped) try ow.kvStr("key", self.projects_team_label);
        try ow.kvInt("first", @max(@as(i64, 1), @min(json_util.getInt(args, "limit") orelse 50, 250)));
        try ow.kvOptStr("after", json_util.getStr(args, "cursor"));
        try ow.kvOptBool("includeArchived", json_util.getBool(args, "include_archived"));
        try vw.objectField("filter");
        try vw.beginObject();
        if (json_util.getStr(args, "state")) |st| try ow.kvEqFilter("state", st);
        try vw.endObject();
        try vw.endObject();

        const query = if (is_team_scoped) ops_projects.LIST_PROJECTS_TEAM_QUERY else ops_projects.LIST_PROJECTS_ALL_QUERY;
        return self.startGraphql(arena, query, vo.written(), true, .await_http);
    }

    fn finishProjectsList(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, parsed: std.json.Value) StepError!ports.Effect {
        self.phase = .finished;
        const formatted = try ops_projects.formatProjectsList(arena, parsed, self.projects_team_label, self.projects_team_scoped, json_util.getInt(args, "limit") orelse 50, self.surface == .mcp, self.actionable_next_only, self.telemetry, self.workspace);
        return if (formatted.is_error) .{ .err = formatted.json } else .{ .done = formatted.json };
    }

    noinline fn startProjectsGet(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) StepError!ports.Effect {
        const id = std.mem.trim(u8, json_util.getStr(args, "id") orelse "", " \t\r\n");
        if (id.len == 0) {
            self.phase = .finished;
            return self.emitErrorEffect(arena, errors.make(.validation_error, "project id is required", "run list_projects to find project UUIDs"));
        }
        return self.startGraphql(arena, ops_projects.GET_PROJECT_QUERY, try json_util.idVarsJson(arena, id), true, .await_http);
    }

    fn finishProjectsGet(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, parsed: std.json.Value) StepError!ports.Effect {
        self.phase = .finished;
        const full_content = json_util.getBool(args, "full_content") orelse false;
        const max_bytes: ?usize = json_util.getPositiveUsize(args, "max_bytes");
        const formatted = try ops_projects.formatProjectGet(arena, parsed, json_util.getStr(args, "id") orelse "", full_content, max_bytes, self.surface == .mcp, self.actionable_next_only, self.telemetry, self.workspace);
        return if (formatted.is_error) .{ .err = formatted.json } else .{ .done = formatted.json };
    }

    // --- search.linear ---

    noinline fn startSearchLinear(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) StepError!ports.Effect {
        const q = std.mem.trim(u8, json_util.getStr(args, "query") orelse "", " \t\r\n");
        if (q.len == 0) {
            self.phase = .finished;
            return self.emitErrorEffect(arena, errors.make(.validation_error, "search query cannot be empty", null));
        }
        if (json_util.getStr(args, "team")) |t| {
            if (t.len > 0) return self.startSearchFallback(arena, args);
        }
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        var ow = json_util.ObjWriter.init(&vw);
        try vw.beginObject();
        try ow.kvStr("term", q);
        try ow.kvInt("first", @max(@as(i64, 1), @min(json_util.getInt(args, "limit") orelse 20, 100)));
        try vw.endObject();
        return self.startGraphql(arena, ops_social.SEARCH_ISSUES_PRIMARY_QUERY, vo.written(), true, .await_search_primary);
    }

    noinline fn startSearchFallback(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) StepError!ports.Effect {
        const q = std.mem.trim(u8, json_util.getStr(args, "query") orelse "", " \t\r\n");
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        var ow = json_util.ObjWriter.init(&vw);
        try vw.beginObject();
        try ow.kvInt("first", @max(@as(i64, 1), @min(json_util.getInt(args, "limit") orelse 20, 100)));
        try vw.objectField("filter");
        try vw.beginObject();
        try vw.objectField("searchableContent");
        try vw.beginObject();
        try ow.kvStr("contains", q);
        try vw.endObject();
        if (json_util.getStr(args, "team")) |t| {
            if (t.len > 0) try ow.kvNestedEqFilter("team", "key", try json_util.toUpper(arena, t));
        }
        try vw.endObject();
        try vw.endObject();
        return self.startGraphql(arena, ops_social.SEARCH_ISSUES_FALLBACK_QUERY, vo.written(), true, .await_search_fallback);
    }

    fn finishSearchLinear(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, parsed: std.json.Value, from_fallback: bool) StepError!ports.Effect {
        self.phase = .finished;
        const json = try ops_social.formatSearchResult(arena, parsed, json_util.getStr(args, "query") orelse "", from_fallback, self.surface == .mcp, self.actionable_next_only, self.telemetry, self.workspace);
        return .{ .done = json };
    }

    // --- history.list ---

    noinline fn startHistoryList(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) StepError!ports.Effect {
        const norm_id = try normalizeId(arena, json_util.getStr(args, "identifier") orelse "");
        if (!graphql.isSafeIssueIdentifier(norm_id)) {
            self.phase = .finished;
            return self.emitErrorEffect(arena, errors.make(.validation_error, "invalid issue identifier", "expected TEAM-123 or UUID"));
        }
        self.resolved_issue_ident = norm_id;
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        var ow = json_util.ObjWriter.init(&vw);
        try vw.beginObject();
        try ow.kvStr("id", norm_id);
        try ow.kvInt("first", @max(@as(i64, 1), @min(json_util.getInt(args, "limit") orelse 50, 250)));
        try ow.kvOptStr("after", json_util.getStr(args, "cursor"));
        try vw.endObject();
        return self.startGraphql(arena, ops_social.ISSUE_HISTORY_QUERY, vo.written(), true, .await_http);
    }

    fn finishHistoryList(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, parsed: std.json.Value) StepError!ports.Effect {
        self.phase = .finished;
        const formatted = try ops_social.formatIssueHistory(arena, parsed, self.resolved_issue_ident orelse (json_util.getStr(args, "identifier") orelse ""), json_util.getStr(args, "since"), self.surface == .mcp, self.actionable_next_only, self.telemetry, self.workspace);
        return if (formatted.is_error) .{ .err = formatted.json } else .{ .done = formatted.json };
    }

    // --- workspace.explore & workspace.fetch ---

    noinline fn startWorkspaceExplore(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) StepError!ports.Effect {
        const norm = try ops_workspace.normalizeWorkspacePath(arena, json_util.getStr(args, "path"));
        const target = ops_workspace.classifyExplorePath(norm);
        self.explore_norm_path = norm;
        self.explore_target = target;

        if (target == .root) {
            self.phase = .finished;
            return .{ .done = try ops_workspace.buildExploreRootEnvelope(arena, self.surface == .mcp) };
        }

        const built = try ops_workspace.buildExploreQuery(arena, target, json_util.getStr(args, "team"), json_util.getStr(args, "query"), json_util.getInt(args, "limit") orelse 50, json_util.getStr(args, "cursor"));
        return self.startGraphql(arena, built.query, built.vars_json, true, .await_workspace_explore);
    }

    fn finishWorkspaceExplore(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, parsed: std.json.Value) StepError!ports.Effect {
        self.phase = .finished;
        const json = try ops_workspace.formatExploreResponse(arena, self.explore_norm_path orelse "/", self.explore_target, parsed, json_util.getStr(args, "team"), json_util.getStr(args, "query"), json_util.getInt(args, "limit") orelse 50, self.telemetry, self.workspace);
        return .{ .done = json };
    }

    noinline fn startWorkspaceFetch(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) StepError!ports.Effect {
        const norm = try ops_workspace.normalizeWorkspacePath(arena, json_util.getStr(args, "path"));
        self.fetch_norm_path = norm;

        if (std.mem.startsWith(u8, norm, "/issues/")) {
            const id = try normalizeId(arena, norm["/issues/".len..]);
            if (!graphql.isSafeIssueIdentifier(id)) {
                self.phase = .finished;
                return self.emitErrorEffect(arena, errors.make(.validation_error, "invalid issue path identifier", "expected /issues/TEAM-123 or /issues/<uuid>"));
            }
            self.fetch_kind = .issue;
            self.fetch_item_id = id;
            const q = try json_util.concatSlices(arena, &.{ "query FetchIssue{item:issue(id:\"", id, "\"){...IssueFields ...CommentFields ...RelationFields}} ", ISSUE_FIELDS_FRAGMENT, " ", COMMENT_FIELDS_FRAGMENT, " ", RELATION_FIELDS_FRAGMENT });
            return self.startGraphql(arena, q, null, true, .await_workspace_fetch);
        }
        if (std.mem.startsWith(u8, norm, "/projects/")) {
            const id = std.mem.trim(u8, norm["/projects/".len..], "/ \t");
            if (id.len == 0) {
                self.phase = .finished;
                return self.emitErrorEffect(arena, errors.make(.validation_error, "missing project id in path", "use explore_linear_workspace path=/projects to find ids"));
            }
            self.fetch_kind = .project;
            self.fetch_item_id = id;
            return self.startGraphql(arena, ops_projects.GET_PROJECT_QUERY, try json_util.idVarsJson(arena, id), true, .await_workspace_fetch);
        }
        if (std.mem.startsWith(u8, norm, "/documents/")) {
            const id = std.mem.trim(u8, norm["/documents/".len..], "/ \t");
            if (id.len == 0) {
                self.phase = .finished;
                return self.emitErrorEffect(arena, errors.make(.validation_error, "missing document id in path", "use explore_linear_workspace path=/documents to find ids"));
            }
            self.fetch_kind = .document;
            self.fetch_item_id = id;
            const q = g("query FetchDoc($id: String!) { document(id: $id) { id title content url updatedAt project { id name } creator { name email } } }");
            return self.startGraphql(arena, q, try json_util.idVarsJson(arena, id), true, .await_workspace_fetch);
        }

        self.phase = .finished;
        return self.emitErrorEffect(arena, errors.make(
            .validation_error,
            try json_util.concatSlices(arena, &.{ "path `", norm, "` is not a fetchable item" }),
            "call explore_linear_workspace first to discover fetchable /issues/<id>, /projects/<id>, or /documents/<id> paths",
        ));
    }

    noinline fn finishWorkspaceFetch(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, parsed: std.json.Value) StepError!ports.Effect {
        self.phase = .finished;
        const full_content = json_util.getBool(args, "full_content") orelse false;
        const max_bytes: ?usize = json_util.getPositiveUsize(args, "max_bytes");
        const path = self.fetch_norm_path orelse "/";

        if (self.fetch_kind == .project) {
            const formatted = try ops_projects.formatProjectGet(arena, parsed, self.fetch_item_id orelse "", full_content, max_bytes, self.surface == .mcp, self.actionable_next_only, self.telemetry, self.workspace);
            return if (formatted.is_error) .{ .err = formatted.json } else .{ .done = formatted.json };
        }

        if (self.fetch_kind == .document) {
            const o = json_util.getPathObj(parsed, &.{ "data", "document" }) orelse {
                return self.emitErrorEffect(arena, errors.make(.not_found, "document not found", "verify the document UUID"));
            };
            const applied = content_size.applyPolicy(json_util.getStr(o, "content") orelse "", full_content, max_bytes);

            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            var ow = json_util.ObjWriter.init(&jw);
            try json_util.EnvelopeBuilder.begin(&jw, true);
            try ow.kvStr("path", path);
            try ow.kvStr("kind", "document");
            try jw.objectField("document");
            try jw.beginObject();
            try ow.kvStr("id", json_util.getStr(o, "id") orelse "");
            try ow.kvStr("title", json_util.getStr(o, "title") orelse "");
            try ow.kvStr("url", json_util.getStr(o, "url") orelse "");
            try ow.kvStr("updated_at", json_util.getStr(o, "updatedAt") orelse "");
            try ow.kvStr("content", applied.value);
            try jw.endObject();
            try jw.objectField("content");
            try writeContentMetaJson(applied, &jw);
            try self.telemetry.writeMetaJson(self.workspace, &jw);
            try json_util.EnvelopeBuilder.end(&jw);
            return .{ .done = out.written() };
        }

        const io = json_util.getPathObj(parsed, &.{ "data", "item" }) orelse {
            return self.emitErrorEffect(arena, errors.make(.not_found, try json_util.concatSlices(arena, &.{ "not found: ", path }), null));
        };
        const ident = json_util.getStr(io, "identifier") orelse "";
        const desc_raw = json_util.getStr(io, "description") orelse "";
        const applied = content_size.applyPolicy(desc_raw, full_content, max_bytes);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(desc_raw, &digest, .{});
        const desc_hash = std.fmt.bytesToHex(digest, .lower);

        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        var ow = json_util.ObjWriter.init(&jw);
        try json_util.EnvelopeBuilder.begin(&jw, true);
        try ow.kvStr("path", path);
        try ow.kvStr("kind", "issue");
        try ow.kvStr("identifier", ident);
        try jw.objectField("issue");
        try jw.beginObject();
        try jw.objectField("metadata");
        try writeIssueMetadataJson(io, &desc_hash, self.omit_nulls, &jw);
        try ow.kvStr("description", applied.value);
        try jw.objectField("relations");
        try jw.beginObject();
        try jw.objectField("outbound");
        try writeRelationsArray(io.get("relations"), "relatedIssue", &jw);
        try jw.objectField("inbound");
        try writeRelationsArray(io.get("inverseRelations"), "issue", &jw);
        try jw.endObject();
        try jw.endObject();
        try jw.objectField("content");
        try writeContentMetaJson(applied, &jw);
        try self.telemetry.writeMetaJson(self.workspace, &jw);
        try json_util.EnvelopeBuilder.end(&jw);
        return .{ .done = out.written() };
    }

    // --- pull.issues ---

    noinline fn startPullIssues(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) StepError!ports.Effect {
        const items = json_util.getArr(args, "identifiers") orelse {
            self.phase = .finished;
            return self.emitErrorEffect(arena, errors.make(.validation_error, "identifiers array is required", null));
        };
        if (items.len == 0) {
            self.phase = .finished;
            return self.emitErrorEffect(arena, errors.make(.validation_error, "at least one issue identifier is required", null));
        }
        var raw_ids: std.ArrayList([]const u8) = .empty;
        for (items) |elem| {
            if (elem == .string and elem.string.len > 0) try raw_ids.append(arena, elem.string);
        }
        const expanded = ops_workspace.expandIdentifierRanges(arena, raw_ids.items) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooManyIdentifiers => {
                self.phase = .finished;
                return self.emitErrorEffect(arena, errors.make(.validation_error, "pull_issues accepts between 1 and 50 expanded identifiers per batch", null));
            },
        };
        if (expanded.len == 0 or expanded.len > ports.MAX_BATCH_SIZE) {
            self.phase = .finished;
            return self.emitErrorEffect(arena, errors.make(.validation_error, "pull_issues accepts between 1 and 50 expanded identifiers per batch", null));
        }
        std.debug.assert(expanded.len <= ports.MAX_BATCH_SIZE);
        for (expanded) |id| {
            if (!graphql.isSafeIssueIdentifier(id)) {
                self.phase = .finished;
                return self.emitErrorEffect(arena, errors.make(.validation_error, try json_util.concatSlices(arena, &.{ "invalid issue identifier: ", id }), "expected TEAM-123 or UUID"));
            }
        }
        self.pull_ids = expanded;

        const include_comments = json_util.getBool(args, "include_comments") orelse true;
        const include_relations = json_util.getBool(args, "include_relations") orelse true;
        const q = try buildAliasedIssueQuery(arena, "PullIssuesBatch", expanded, include_comments, include_relations);
        return self.startGraphql(arena, q, null, true, .await_pull_issues);
    }

    noinline fn finishPullIssues(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, parsed: std.json.Value) StepError!ports.Effect {
        self.phase = .finished;
        std.debug.assert(self.pull_ids.len <= ports.MAX_BATCH_SIZE);
        const data_obj = json_util.getPathObj(parsed, &.{"data"}) orelse {
            return self.emitErrorEffect(arena, errors.make(.network_error, "missing data object in Linear response", null));
        };
        const full_content = json_util.getBool(args, "full_content") orelse true;
        const max_bytes: ?usize = json_util.getPositiveUsize(args, "max_bytes");

        var missing: std.ArrayList([]const u8) = .empty;
        var hydrated_count: usize = 0;

        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        var ow = json_util.ObjWriter.init(&jw);
        try json_util.EnvelopeBuilder.begin(&jw, true);
        try jw.objectField("issues");
        try jw.beginArray();
        var alias_buf: [28]u8 = undefined;
        for (self.pull_ids, 0..) |req_id, idx| {
            const alias = formatPrefixedUint(&alias_buf, "a", idx);
            const node = data_obj.get(alias);
            if (node == null or node.? != .object) {
                try missing.append(arena, req_id);
                continue;
            }
            const io = node.?.object;
            const desc_raw = json_util.getStr(io, "description") orelse "";
            const applied = content_size.applyPolicy(desc_raw, full_content, max_bytes);
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(desc_raw, &digest, .{});
            const desc_hash = std.fmt.bytesToHex(digest, .lower);

            try jw.beginObject();
            try jw.objectField("metadata");
            try writeIssueMetadataJson(io, &desc_hash, self.omit_nulls, &jw);
            try ow.kvStr("description", applied.value);
            try jw.objectField("content");
            try writeContentMetaJson(applied, &jw);
            if (json_util.getPathVal(.{ .object = io }, &.{ "comments", "nodes" })) |cn| {
                if (cn == .array) try ow.kvVal("comments", cn);
            }
            if (io.get("relations") != null or io.get("inverseRelations") != null) {
                try jw.objectField("relations");
                try jw.beginObject();
                try jw.objectField("outbound");
                try writeRelationsArray(io.get("relations"), "relatedIssue", &jw);
                try jw.objectField("inbound");
                try writeRelationsArray(io.get("inverseRelations"), "issue", &jw);
                try jw.endObject();
            }
            try jw.endObject();
            hydrated_count += 1;
        }
        try jw.endArray();
        try ow.kvUsize("count", hydrated_count);
        try ow.kvStrArr("missing", missing.items);
        try jw.objectField("hydration");
        try jw.beginObject();
        try ow.kvUsize("requested_count", self.pull_ids.len);
        try ow.kvUsize("hydrated_count", hydrated_count);
        try ow.kvUsize("missing_count", missing.items.len);
        try jw.endObject();
        try self.telemetry.writeMetaJson(self.workspace, &jw);
        try json_util.EnvelopeBuilder.end(&jw);
        return .{ .done = out.written() };
    }

    // --- cache.status ---

    noinline fn startCacheStatus(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) StepError!ports.Effect {
        const items = json_util.getArr(args, "cached_issues") orelse &.{};
        if (items.len == 0) {
            self.phase = .finished;
            return .{ .done = "{\"schema_version\":2,\"ok\":true,\"tracked\":0,\"modified\":[],\"stale\":[],\"remote_conflicts\":[],\"clean\":[]}" };
        }

        const cap = @min(items.len, ports.MAX_BATCH_SIZE);
        var ids: std.ArrayList([]const u8) = .empty;
        for (items[0..cap]) |elem| {
            if (elem != .object) continue;
            const raw = json_util.getStr(elem.object, "identifier") orelse continue;
            const norm = try normalizeId(arena, raw);
            if (graphql.isSafeIssueIdentifier(norm)) try ids.append(arena, norm);
        }
        if (ids.items.len == 0) {
            self.phase = .finished;
            return self.emitErrorEffect(arena, errors.make(.validation_error, "no valid identifiers in cached_issues", null));
        }
        self.pull_ids = ids.items;

        var qb: std.Io.Writer.Allocating = .init(arena);
        var num_buf: [24]u8 = undefined;
        try qb.writer.writeAll("query CasFetch{");
        for (ids.items, 0..) |id, i| {
            try writeParts(&qb.writer, &.{ " a", json_util.fmtUintBuf(&num_buf, i), ":issue(id:\"", id, "\"){id identifier updatedAt title state{name}}" });
        }
        try qb.writer.writeByte('}');
        return self.startGraphql(arena, qb.written(), null, true, .await_cache_status);
    }

    noinline fn finishCacheStatus(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, parsed: std.json.Value) StepError!ports.Effect {
        self.phase = .finished;
        const data_obj = json_util.getPathObj(parsed, &.{"data"}) orelse {
            return self.emitErrorEffect(arena, errors.make(.network_error, "missing data object in CAS fetch", null));
        };

        const items = json_util.getArr(args, "cached_issues") orelse &.{};
        var modified: std.ArrayList([]const u8) = .empty;
        var stale: std.ArrayList([]const u8) = .empty;
        var conflicts: std.ArrayList([]const u8) = .empty;
        var clean: std.ArrayList([]const u8) = .empty;

        var alias_idx: usize = 0;
        var alias_buf: [28]u8 = undefined;
        for (items[0..@min(items.len, ports.MAX_BATCH_SIZE)]) |elem| {
            if (elem != .object) continue;
            const raw = json_util.getStr(elem.object, "identifier") orelse continue;
            const norm = try normalizeId(arena, raw);
            if (!graphql.isSafeIssueIdentifier(norm)) continue;

            const alias = formatPrefixedUint(&alias_buf, "a", alias_idx);
            alias_idx += 1;

            const local_updated = json_util.getStr(elem.object, "updated_at") orelse "";
            const local_mod = json_util.getBool(elem.object, "local_modified") orelse false;
            const node = data_obj.get(alias);
            const remote_updated = if (node != null and node.? == .object) (json_util.getStr(node.?.object, "updatedAt") orelse "") else "";
            const remote_changed = remote_updated.len > 0 and !std.mem.eql(u8, local_updated, remote_updated);

            if (local_mod and remote_changed) {
                try conflicts.append(arena, norm);
            } else if (local_mod) {
                try modified.append(arena, norm);
            } else if (remote_changed) {
                try stale.append(arena, norm);
            } else {
                try clean.append(arena, norm);
            }
        }

        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        var ow = json_util.ObjWriter.init(&jw);
        try json_util.EnvelopeBuilder.begin(&jw, true);
        try ow.kvUsize("tracked", alias_idx);
        try ow.kvStrArr("modified", modified.items);
        try ow.kvStrArr("stale", stale.items);
        try ow.kvStrArr("remote_conflicts", conflicts.items);
        try ow.kvStrArr("clean", clean.items);
        try self.telemetry.writeMetaJson(self.workspace, &jw);
        try json_util.EnvelopeBuilder.end(&jw);
        return .{ .done = out.written() };
    }

    // --- publish.review & publish.apply (1-RTT aliased GraphQL batch!) ---

    noinline fn startPublishReview(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) StepError!ports.Effect {
        var preflight_ids: std.ArrayList([]const u8) = .empty;
        if (json_util.getArr(args, "changes")) |items| {
            for (items) |elem| {
                if (elem != .object) continue;
                if (json_util.getStr(elem.object, "identifier")) |raw_id| {
                    const norm = try normalizeId(arena, raw_id);
                    if (graphql.isSafeIssueIdentifier(norm)) {
                        var dup = false;
                        for (preflight_ids.items) |existing| {
                            if (std.mem.eql(u8, existing, norm)) {
                                dup = true;
                                break;
                            }
                        }
                        if (!dup) {
                            if (preflight_ids.items.len >= ports.MAX_BATCH_SIZE) {
                                self.phase = .finished;
                                return self.emitErrorEffect(arena, errors.make(
                                    .validation_error,
                                    "publish.review exceeds maximum of 50 unique issue targets",
                                    "split staged changes into batches of at most 50 unique issues",
                                ));
                            }
                            try preflight_ids.append(arena, norm);
                        }
                    }
                }
            }
            if (items.len > ports.MAX_BATCH_SIZE) {
                self.phase = .finished;
                return self.emitErrorEffect(arena, errors.make(
                    .validation_error,
                    "publish.review accepts at most 50 changes per batch",
                    "split staged changes into batches of at most 50 items",
                ));
            }
        }
        std.debug.assert(preflight_ids.items.len <= ports.MAX_BATCH_SIZE);
        self.pull_ids = preflight_ids.items;

        if (preflight_ids.items.len > 0) {
            var qb: std.Io.Writer.Allocating = .init(arena);
            var num_buf: [24]u8 = undefined;
            try qb.writer.writeAll("query PublishPreflight{");
            for (preflight_ids.items, 0..) |id, i| {
                try writeParts(&qb.writer, &.{ " a", json_util.fmtUintBuf(&num_buf, i), ":issue(id:\"", id, "\"){id identifier title description updatedAt state{name}}" });
            }
            try qb.writer.writeByte('}');
            return self.startGraphql(arena, qb.written(), null, true, .await_publish_review_preflight);
        }

        return self.finishPublishReview(arena, args, null);
    }

    noinline fn finishPublishReview(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, preflight_parsed: ?std.json.Value) StepError!ports.Effect {
        self.phase = .finished;
        var remote_map = std.StringHashMapUnmanaged(std.json.ObjectMap){};
        if (preflight_parsed) |parsed| {
            if (json_util.getPathObj(parsed, &.{"data"})) |dv| {
                var alias_buf: [28]u8 = undefined;
                for (self.pull_ids, 0..) |id, i| {
                    const alias = formatPrefixedUint(&alias_buf, "a", i);
                    if (dv.get(alias)) |node| {
                        if (node == .object) try remote_map.put(arena, id, node.object);
                    }
                }
            }
        }

        var plan_valid = true;
        var plan_res_opt: ?plan_mod.PlanValidation = null;
        if (json_util.getArr(args, "plan_files")) |pf_items| {
            if (pf_items.len > 0) {
                var vfiles: std.ArrayList(plan_mod.VirtualFile) = .empty;
                for (pf_items) |elem| {
                    if (elem != .object) continue;
                    const name = json_util.getStr(elem.object, "name") orelse continue;
                    try vfiles.append(arena, .{ .name = name, .content = json_util.getStr(elem.object, "content") orelse "" });
                }
                const pv = try plan_mod.validatePlan(arena, vfiles.items);
                plan_valid = pv.valid;
                plan_res_opt = pv;
            }
        }

        const changes_val = args.get("changes") orelse std.json.Value{ .array = std.json.Array.init(arena) };
        const changes_items = if (changes_val == .array) changes_val.array.items else &[_]std.json.Value{};
        const content_hash = try computeChangesHashHex(arena, changes_val);
        const review_id = try json_util.concatSlices(arena, &.{ "pub_", content_hash[0..16] });

        var creates: usize = 0;
        var updates: usize = 0;
        var comments_n: usize = 0;
        var archives: usize = 0;
        var conflict_count: usize = 0;
        var lint_warnings: usize = 0;

        var items_out: std.Io.Writer.Allocating = .init(arena);
        var iw: std.json.Stringify = .{ .writer = &items_out.writer };
        var iow = json_util.ObjWriter.init(&iw);
        try iw.beginArray();
        for (changes_items, 0..) |ch, idx| {
            if (ch != .object) continue;
            const co = ch.object;
            const op_str = json_util.getStr(co, "op") orelse "update";
            if (std.mem.eql(u8, op_str, "create")) creates += 1 else if (std.mem.eql(u8, op_str, "comment")) comments_n += 1 else if (std.mem.eql(u8, op_str, "archive")) archives += 1 else updates += 1;

            const ident_opt = if (json_util.getStr(co, "identifier")) |r| try normalizeId(arena, r) else null;
            const remote_opt = if (ident_opt) |id| remote_map.get(id) else null;

            var is_conflict = false;
            var unified_diff: ?[]const u8 = null;
            var resolved_uuid: ?[]const u8 = null;

            if (remote_opt) |ro| {
                resolved_uuid = json_util.getStr(ro, "id");
                const r_upd = json_util.getStr(ro, "updatedAt") orelse "";
                if (json_util.getStr(co, "expected_updated_at")) |exp| {
                    if (!std.mem.eql(u8, exp, r_upd)) {
                        is_conflict = true;
                        conflict_count += 1;
                    }
                }
                if (json_util.getStr(co, "description")) |new_desc| {
                    const old_desc = json_util.getStr(ro, "description") orelse "";
                    if (!std.mem.eql(u8, old_desc, new_desc)) {
                        const label = ident_opt orelse "issue";
                        const old_lbl = try json_util.concatSlices(arena, &.{ "a/", label, "/description.md" });
                        const new_lbl = try json_util.concatSlices(arena, &.{ "b/", label, "/description.md" });
                        unified_diff = try diff.createUnifiedPatch(arena, old_lbl, new_lbl, old_desc, new_desc, "remote", "staged", 3);
                    }
                }
            }

            const text_to_lint = json_util.getStr(co, "description") orelse json_util.getStr(co, "body");
            var item_warns: usize = 0;
            if (text_to_lint) |t| {
                const lr = try lint.lintMarkdown(arena, t, false);
                item_warns = lr.warnings.len;
                lint_warnings += item_warns;
            }

            try iw.beginObject();
            try iow.kvUsize("index", idx);
            try iow.kvStr("op", op_str);
            try iow.kvNullStr("identifier", ident_opt);
            try iow.kvNullStr("resolved_id", resolved_uuid);
            try iow.kvBool("conflict", is_conflict);
            try iow.kvUsize("lint_warnings", item_warns);
            try iow.kvOptStr("diff", unified_diff);
            try iw.endObject();
        }
        try iw.endArray();

        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        var ow = json_util.ObjWriter.init(&jw);
        try json_util.EnvelopeBuilder.begin(&jw, true);
        try ow.kvStr("review_id", review_id);
        try ow.kvStr("content_hash", content_hash);
        try ow.kvBool("valid", conflict_count == 0 and plan_valid);
        try ow.kvUsize("conflict_count", conflict_count);
        try ow.kvUsize("lint_warnings", lint_warnings);
        try jw.objectField("summary");
        try jw.beginObject();
        try ow.kvUsize("creates", creates);
        try ow.kvUsize("updates", updates);
        try ow.kvUsize("comments", comments_n);
        try ow.kvUsize("archives", archives);
        try jw.endObject();
        try ow.kvRaw("items", items_out.written());
        try ow.kvVal("changes", changes_val);
        if (plan_res_opt) |pv| try ow.kvRaw("plan_validation", try plan_mod.formatValidationJson(arena, pv));
        if (!self.actionable_next_only) {
            if (changes_items.len > 0) {
                try ow.kvStrArr("next", &.{try json_util.concatSlices(arena, &.{ if (self.surface == .mcp) "publish_linear_changes" else "publish apply", " review_id=", review_id, " content_hash=", content_hash, " confirm=true" })});
            } else if (plan_res_opt != null and self.surface != .mcp) {
                try ow.kvStrArr("next", &.{"plan apply <dir> --yes"});
            } else {
                try ow.kvStrArr("next", &.{});
            }
        }
        try self.telemetry.writeMetaJson(self.workspace, &jw);
        try json_util.EnvelopeBuilder.end(&jw);
        return .{ .done = out.written() };
    }

    noinline fn startPublishApply(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) StepError!ports.Effect {
        if (!(json_util.getBool(args, "confirm") orelse false)) {
            self.phase = .finished;
            return self.emitErrorEffect(arena, errors.make(.validation_error, "publish_linear_changes requires confirm=true", "review changes first, then re-run with confirm=true"));
        }
        const review_id = json_util.getStr(args, "review_id") orelse "";
        const expected_hash = json_util.getStr(args, "content_hash") orelse "";
        const changes_v = args.get("changes") orelse {
            self.phase = .finished;
            return self.emitErrorEffect(arena, errors.make(.validation_error, "missing reviewed `changes` array", "pass a review_id stored by review_linear_changes or pass the reviewed changes array inline"));
        };
        if (changes_v != .array or changes_v.array.items.len == 0) {
            self.phase = .finished;
            return self.emitErrorEffect(arena, errors.make(.validation_error, "changes array cannot be empty", null));
        }
        if (changes_v.array.items.len > ports.MAX_BATCH_SIZE) {
            self.phase = .finished;
            return self.emitErrorEffect(arena, errors.make(
                .validation_error,
                "publish.apply accepts at most 50 changes per batch",
                "split changes into batches of at most 50 items",
            ));
        }
        const actual_hash = try computeChangesHashHex(arena, changes_v);
        if (!std.mem.eql(u8, actual_hash, expected_hash)) {
            self.phase = .finished;
            return self.emitErrorEffect(arena, errors.make(.cas_error, "content_hash mismatch: changes were modified after review", "re-run review_linear_changes to obtain a fresh review_id and content_hash"));
        }
        if (review_id.len == 0) {
            self.phase = .finished;
            return self.emitErrorEffect(arena, errors.make(.validation_error, "review_id cannot be empty", null));
        }

        // Resolve any non-UUID `comment` targets in 1 aliased preflight query so `commentCreate` receives real UUIDs.
        const items = changes_v.array.items;
        std.debug.assert(items.len <= ports.MAX_BATCH_SIZE);
        var resolve_q: std.Io.Writer.Allocating = .init(arena);
        var num_buf: [24]u8 = undefined;
        var need_resolve = false;
        for (items, 0..) |item, i| {
            if (item != .object) {
                self.phase = .finished;
                return self.emitErrorEffect(arena, errors.make(.validation_error, "each change item must be an object", null));
            }
            const co = item.object;
            const op_str = json_util.getStr(co, "op") orelse "update";
            if (std.mem.eql(u8, op_str, "comment")) {
                const raw_id = json_util.getStr(co, "issue_id") orelse json_util.getStr(co, "id") orelse json_util.getStr(co, "identifier") orelse "";
                if (raw_id.len > 0 and !graphql.isUuid(raw_id)) {
                    const norm = try normalizeId(arena, raw_id);
                    if (!graphql.isSafeIssueIdentifier(norm)) {
                        self.phase = .finished;
                        return self.emitErrorEffect(arena, errors.make(.invalid_arguments, "invalid comment issue identifier", null));
                    }
                    if (!need_resolve) {
                        try resolve_q.writer.writeAll("query PublishCommentResolve{");
                        need_resolve = true;
                    }
                    try writeParts(&resolve_q.writer, &.{ " c", json_util.fmtUintBuf(&num_buf, i), ":issue(id:\"", norm, "\"){id}" });
                }
            }
        }
        if (need_resolve) {
            try resolve_q.writer.writeByte('}');
            return self.startGraphql(arena, resolve_q.written(), null, true, .await_publish_comment_resolve);
        }

        return self.dispatchPublishBatch(arena, items, null);
    }

    noinline fn finishPublishCommentResolve(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, parsed: std.json.Value) StepError!ports.Effect {
        const items = json_util.getArr(args, "changes") orelse &.{};
        const data_obj = json_util.getPathObj(parsed, &.{"data"});
        return self.dispatchPublishBatch(arena, items, data_obj);
    }

    noinline fn dispatchPublishBatch(
        self: *Session,
        arena: std.mem.Allocator,
        items: []const std.json.Value,
        resolved_comments: ?std.json.ObjectMap,
    ) StepError!ports.Effect {
        std.debug.assert(items.len <= ports.MAX_BATCH_SIZE);
        // Batch ALL reviewed mutations into ONE ordered aliased GraphQL mutation (GraphQL executes root mutations serially in document order).
        var decls: std.Io.Writer.Allocating = .init(arena);
        var body_q: std.Io.Writer.Allocating = .init(arena);
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        var vow = json_util.ObjWriter.init(&vw);
        try vw.beginObject();

        var all_updates = true;
        var num_buf: [24]u8 = undefined;
        var key_buf: [28]u8 = undefined;
        var alias_buf: [28]u8 = undefined;
        for (items, 0..) |item, i| {
            if (item != .object) {
                self.phase = .finished;
                return self.emitErrorEffect(arena, errors.make(.validation_error, "each change item must be an object", null));
            }
            const co = item.object;
            const op_str = json_util.getStr(co, "op") orelse "update";
            if (i > 0) try decls.writer.writeByte(',');
            const idx_s = json_util.fmtUintBuf(&num_buf, i);

            if (std.mem.eql(u8, op_str, "archive")) {
                all_updates = false;
                try writeParts(&decls.writer, &.{ "$id", idx_s, ":String!" });
                try writeParts(&body_q.writer, &.{ " m", idx_s, ":issueArchive(id:$id", idx_s, "){success entity{id identifier}}" });
                const k = formatPrefixedUint(&key_buf, "id", i);
                const raw_id = json_util.getStr(co, "id") orelse json_util.getStr(co, "identifier") orelse "";
                try vow.kvStr(k, if (raw_id.len > 0) try normalizeId(arena, raw_id) else "");
            } else if (std.mem.eql(u8, op_str, "comment")) {
                all_updates = false;
                try writeParts(&decls.writer, &.{ "$in", idx_s, ":CommentCreateInput!" });
                try writeParts(&body_q.writer, &.{ " m", idx_s, ":commentCreate(input:$in", idx_s, "){success comment{id}}" });
                const k = formatPrefixedUint(&key_buf, "in", i);
                const raw_id = json_util.getStr(co, "issue_id") orelse json_util.getStr(co, "id") orelse json_util.getStr(co, "identifier") orelse "";
                var target_uuid = raw_id;
                if (resolved_comments) |rc| {
                    const calias = formatPrefixedUint(&alias_buf, "c", i);
                    if (json_util.getObj(rc, calias)) |cn| {
                        if (json_util.getStr(cn, "id")) |uid| {
                            if (uid.len > 0) target_uuid = uid;
                        }
                    }
                }
                try vw.objectField(k);
                try vw.beginObject();
                try vow.kvStr("issueId", target_uuid);
                try vow.kvStr("body", json_util.getStr(co, "body") orelse "");
                try vw.endObject();
            } else if (std.mem.eql(u8, op_str, "create")) {
                all_updates = false;
                const team_id = json_util.getStr(co, "team_id") orelse "";
                if (team_id.len == 0) {
                    self.phase = .finished;
                    return self.emitErrorEffect(arena, errors.make(.validation_error, "publish create item requires team_id", null));
                }
                try writeParts(&decls.writer, &.{ "$in", idx_s, ":IssueCreateInput!" });
                try writeParts(&body_q.writer, &.{ " m", idx_s, ":issueCreate(input:$in", idx_s, "){success issue{id identifier url updatedAt}}" });
                const k = formatPrefixedUint(&key_buf, "in", i);
                try vw.objectField(k);
                try vw.beginObject();
                try vow.kvStr("teamId", team_id);
                try vow.kvStr("title", json_util.getStr(co, "title") orelse "");
                try vow.kvOptStr("description", json_util.getStr(co, "description"));
                try vow.kvOptInt("priority", json_util.getInt(co, "priority"));
                try vow.kvOptInt("estimate", json_util.getInt(co, "estimate"));
                try vow.kvOptStr("stateId", json_util.getStr(co, "state_id"));
                try vow.kvOptStr("dueDate", json_util.getStr(co, "due_date"));
                try vw.endObject();
            } else {
                try writeParts(&decls.writer, &.{ "$id", idx_s, ":String!,$in", idx_s, ":IssueUpdateInput!" });
                try writeParts(&body_q.writer, &.{ " m", idx_s, ":issueUpdate(id:$id", idx_s, ",input:$in", idx_s, "){success issue{id identifier url updatedAt}}" });
                const idk = formatPrefixedUint(&key_buf, "id", i);
                const raw_id = json_util.getStr(co, "id") orelse json_util.getStr(co, "identifier") orelse "";
                try vow.kvStr(idk, if (raw_id.len > 0) try normalizeId(arena, raw_id) else "");
                const ink = formatPrefixedUint(&key_buf, "in", i);
                try vw.objectField(ink);
                try vw.beginObject();
                _ = try writeIssueUpdateFields(&vow, co, json_util.getStr(co, "description"));
                try vw.endObject();
            }
        }
        try vw.endObject();

        const query = try json_util.concatSlices(arena, &.{ "mutation PublishBatch(", decls.written(), "){", body_q.written(), "}" });
        return self.startGraphql(arena, query, vo.written(), all_updates, .await_publish_batch);
    }

    noinline fn finishPublishBatch(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, parsed: std.json.Value) StepError!ports.Effect {
        self.phase = .finished;
        const data_obj = json_util.getPathObj(parsed, &.{"data"}) orelse {
            return self.emitErrorEffect(arena, errors.make(.network_error, "missing data object in publish batch response", null));
        };
        const items = json_util.getArr(args, "changes") orelse &.{};

        var results_out: std.Io.Writer.Allocating = .init(arena);
        var rjw: std.json.Stringify = .{ .writer = &results_out.writer };
        var row = json_util.ObjWriter.init(&rjw);
        var applied_count: usize = 0;
        try rjw.beginArray();
        var alias_buf: [28]u8 = undefined;
        for (items, 0..) |item, i| {
            const co = item.object;
            const op_str = json_util.getStr(co, "op") orelse "update";
            const alias = formatPrefixedUint(&alias_buf, "m", i);
            const mval = data_obj.get(alias);
            const ok = if (mval != null and mval.? == .object) (json_util.getBool(mval.?.object, "success") orelse false) else false;
            if (ok) applied_count += 1;
            const ident = (if (mval) |mv| json_util.getPathStr(mv, &.{ "issue", "identifier" }) orelse json_util.getPathStr(mv, &.{ "entity", "identifier" }) else null) orelse json_util.getStr(co, "identifier");

            try rjw.beginObject();
            try row.kvUsize("index", i);
            try row.kvStr("op", op_str);
            try row.kvBool("ok", ok);
            try row.kvOptStr("identifier", ident);
            try rjw.endObject();
        }
        try rjw.endArray();

        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        var ow = json_util.ObjWriter.init(&jw);
        try json_util.EnvelopeBuilder.begin(&jw, true);
        try ow.kvStr("review_id", json_util.getStr(args, "review_id") orelse "");
        try ow.kvStr("content_hash", json_util.getStr(args, "content_hash") orelse "");
        try ow.kvUsize("applied", applied_count);
        try ow.kvRaw("results", results_out.written());
        try self.telemetry.writeMetaJson(self.workspace, &jw);
        try json_util.EnvelopeBuilder.end(&jw);
        return .{ .done = out.written() };
    }

    // --- Unified Domain Operations (84 ops via ops_domain.zig) ---

    fn startDomainOp(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) StepError!ports.Effect {
        const act = try ops_domain.start(arena, self.op.?.id, args, self.surface == .mcp, self.workspace);
        return self.applyDomainAction(arena, act);
    }

    fn finishDomainOp(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, parsed: std.json.Value) StepError!ports.Effect {
        const act = try ops_domain.finish(arena, self.op.?.id, self.domain_stage, args, parsed, self.surface == .mcp, self.telemetry, self.workspace);
        return self.applyDomainAction(arena, act);
    }

    fn applyDomainAction(self: *Session, arena: std.mem.Allocator, act: ops_domain.DomainAction) StepError!ports.Effect {
        switch (act) {
            .graphql => |req| {
                self.domain_stage = req.stage;
                return self.startGraphql(arena, req.query, req.vars_json, req.retryable, .await_domain_op);
            },
            .done => |d| {
                self.phase = .finished;
                return if (d.is_error) .{ .err = d.json } else .{ .done = d.json };
            },
        }
    }

    // --- raw.graphql ---

    noinline fn startRawGraphql(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) StepError!ports.Effect {
        const query = json_util.getStr(args, "query") orelse "";
        const kind = classifyGraphqlOp(query);
        if (kind == .mutation) {
            if (!(json_util.getBool(args, "allow_mutation") orelse false) or !(json_util.getBool(args, "confirm") orelse false)) {
                self.phase = .finished;
                return self.emitErrorEffect(arena, errors.make(.validation_error, "raw GraphQL mutations require both allow_mutation=true and confirm=true", "prefer first-class verbs, or pass --allow-mutation --yes / allow_mutation: true, confirm: true"));
            }
        } else if (kind != .query) {
            self.phase = .finished;
            return self.emitErrorEffect(arena, errors.make(.validation_error, "raw GraphQL requires a query or explicitly allowed mutation", "provide a GraphQL query or mutation document"));
        }

        const vars_json: ?[]const u8 = if (args.get("variables")) |vv| try json_util.writeValueAlloc(arena, vv, .{}) else null;
        return self.startGraphql(arena, query, vars_json, kind == .query, .await_http);
    }

    noinline fn finishRawGraphql(self: *Session, arena: std.mem.Allocator, parsed: std.json.Value) StepError!ports.Effect {
        self.phase = .finished;
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        var ow = json_util.ObjWriter.init(&jw);
        try json_util.EnvelopeBuilder.begin(&jw, true);
        try ow.kvVal("data", json_util.getPathVal(parsed, &.{"data"}) orelse .null);
        if (self.allow_partial_errors) {
            if (json_util.getPathVal(parsed, &.{"errors"})) |errs| {
                if (errs == .array and errs.array.items.len > 0) {
                    try ow.kvVal("errors", errs);
                }
            }
        }
        try self.telemetry.writeMetaJson(self.workspace, &jw);
        try json_util.EnvelopeBuilder.end(&jw);
        return .{ .done = out.written() };
    }

    // --- Error formatting & reply parsing ---

    noinline fn emitErrorEffect(self: *Session, arena: std.mem.Allocator, err: errors.LebopError) StepError!ports.Effect {
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        var ow = json_util.ObjWriter.init(&jw);
        if (self.surface != .mcp) {
            try json_util.EnvelopeBuilder.begin(&jw, false);
        } else {
            try jw.beginObject();
            try ow.kvUsize("schema_version", version.SCHEMA_VERSION);
        }
        try jw.objectField("error");
        try errors.writeErrorObjectJson(err, &jw);
        try json_util.EnvelopeBuilder.end(&jw);
        return .{ .err = out.written() };
    }

    const ParsedHttpReply = struct {
        resp: ports.HttpResponse,
        now_ms: i64 = 0,
    };

    noinline fn parseFirstHttpReply(_: *Session, arena: std.mem.Allocator, reply_json: []const u8) !ParsedHttpReply {
        // `std.json.Value.jsonParse` always allocates `.string`/`.number_string` slices into `arena`.
        const parsed = try json_util.parseValueLeaky(arena, reply_json);
        if (parsed != .object) return error.InvalidReply;
        const now_ms: i64 = if (parsed.object.get("now_ms")) |nv| json_util.parseEpochMs(nv) orelse 0 else 0;
        const responses = json_util.getArr(parsed.object, "responses") orelse return error.InvalidReply;
        if (responses.len == 0 or responses[0] != .object) return error.InvalidReply;
        const fo = responses[0].object;

        var hdrs: std.ArrayList(ports.Header) = .empty;
        if (json_util.getArr(fo, "headers")) |hitems| {
            for (hitems) |he| {
                if (he != .object) continue;
                const n = json_util.getStr(he.object, "name") orelse continue;
                try hdrs.append(arena, .{ .name = n, .value = json_util.getStr(he.object, "value") orelse "" });
            }
        }
        const raw_id = json_util.getInt(fo, "id") orelse 1;
        if (raw_id < 0 or raw_id > std.math.maxInt(u32)) return error.InvalidReply;
        const status_i = json_util.getInt(fo, "status") orelse 0;
        return .{
            .resp = .{
                .id = @intCast(raw_id),
                .status = if (status_i >= 0 and status_i <= 65535) @intCast(status_i) else 0,
                .headers = hdrs.items,
                .body = json_util.getStr(fo, "body") orelse "",
                .network_error = json_util.getStr(fo, "network_error"),
            },
            .now_ms = now_ms,
        };
    }
};

// --- GraphQL query fragments & projection helpers (comptime-minified!) ---

const ISSUE_FIELDS_FRAGMENT = g(
    \\fragment IssueFields on Issue {
    \\  id identifier title description priority estimate url updatedAt dueDate
    \\  state { id name type }
    \\  assignee { id name email }
    \\  project { id name }
    \\  projectMilestone { id name }
    \\  cycle { id name }
    \\  team { id key }
    \\  parent { id identifier }
    \\  labels { nodes { id name } }
    \\}
);

const COMMENT_FIELDS_FRAGMENT = g(
    \\fragment CommentFields on Issue {
    \\  comments(first: 250) {
    \\    nodes { id body createdAt updatedAt user { id name email } }
    \\    pageInfo { hasNextPage endCursor }
    \\  }
    \\}
);

const RELATION_FIELDS_FRAGMENT = g(
    \\fragment RelationFields on Issue {
    \\  relations(first: 250) {
    \\    nodes { id type relatedIssue { id identifier title } }
    \\    pageInfo { hasNextPage endCursor }
    \\  }
    \\  inverseRelations(first: 250) {
    \\    nodes { id type issue { id identifier title } }
    \\    pageInfo { hasNextPage endCursor }
    \\  }
    \\}
);

const LIST_ISSUES_QUERY = g(
    \\query ListIssues($filter: IssueFilter, $first: Int!, $after: String, $includeArchived: Boolean) {
    \\  issues(filter: $filter, first: $first, after: $after, includeArchived: $includeArchived) {
    \\    nodes {
    \\      identifier title priority updatedAt url dueDate
    \\      state { name type }
    \\      assignee { name email }
    \\      labels { nodes { name } }
    \\    }
    \\    pageInfo { hasNextPage endCursor }
    \\  }
    \\}
);

const LIST_ISSUES_EXTENDED_QUERY = g(
    \\query ListIssuesExtended($filter: IssueFilter, $first: Int!, $after: String, $includeArchived: Boolean) {
    \\  issues(filter: $filter, first: $first, after: $after, includeArchived: $includeArchived) {
    \\    nodes {
    \\      identifier title description priority estimate updatedAt url dueDate
    \\      state { name type }
    \\      assignee { name email }
    \\      project { name }
    \\      projectMilestone { name }
    \\      cycle { name }
    \\      parent { identifier }
    \\      labels { nodes { name } }
    \\    }
    \\    pageInfo { hasNextPage endCursor }
    \\  }
    \\}
);

noinline fn writeParts(w: *std.Io.Writer, parts: []const []const u8) std.Io.Writer.Error!void {
    for (parts) |p| try w.writeAll(p);
}

noinline fn formatPrefixedUint(buf: *[28]u8, prefix: []const u8, n: usize) []const u8 {
    std.debug.assert(prefix.len <= 4);
    var num_buf: [24]u8 = undefined;
    const digits = json_util.fmtUintBuf(&num_buf, n);
    @memcpy(buf[0..prefix.len], prefix);
    @memcpy(buf[prefix.len .. prefix.len + digits.len], digits);
    return buf[0 .. prefix.len + digits.len];
}

noinline fn buildAliasedIssueQuery(
    arena: std.mem.Allocator,
    op_label: []const u8,
    ids: []const []const u8,
    include_comments: bool,
    include_relations: bool,
) ![]const u8 {
    std.debug.assert(ids.len > 0 and ids.len <= ports.MAX_BATCH_SIZE);
    var qb: std.Io.Writer.Allocating = .init(arena);
    var num_buf: [24]u8 = undefined;
    try writeParts(&qb.writer, &.{ "query ", op_label, "{" });
    for (ids, 0..) |id, i| {
        try writeParts(&qb.writer, &.{ " a", json_util.fmtUintBuf(&num_buf, i), ":issue(id:\"", id, "\"){...IssueFields" });
        if (include_comments) try qb.writer.writeAll(" ...CommentFields");
        if (include_relations) try qb.writer.writeAll(" ...RelationFields");
        try qb.writer.writeByte('}');
    }
    try writeParts(&qb.writer, &.{ "} ", ISSUE_FIELDS_FRAGMENT });
    if (include_comments) try writeParts(&qb.writer, &.{ " ", COMMENT_FIELDS_FRAGMENT });
    if (include_relations) try writeParts(&qb.writer, &.{ " ", RELATION_FIELDS_FRAGMENT });
    return qb.written();
}

fn writeIssueUpdateFields(ow: *json_util.ObjWriter, args: std.json.ObjectMap, final_desc: ?[]const u8) !usize {
    var count: usize = 0;
    if (json_util.getStr(args, "title")) |v| {
        try ow.kvStr("title", v);
        count += 1;
    }
    if (final_desc) |v| {
        try ow.kvStr("description", v);
        count += 1;
    }
    if (json_util.getInt(args, "priority")) |v| {
        try ow.kvInt("priority", v);
        count += 1;
    }
    if (json_util.getInt(args, "estimate")) |v| {
        try ow.kvInt("estimate", v);
        count += 1;
    }
    if (json_util.getStr(args, "state_id")) |v| {
        try ow.kvStr("stateId", v);
        count += 1;
    }
    if (json_util.getStr(args, "due_date")) |v| {
        try ow.kvStr("dueDate", v);
        count += 1;
    }
    return count;
}

noinline fn writeProjectedIssueRow(
    io: std.json.ObjectMap,
    mask: FieldMask,
    full_content: bool,
    max_bytes: ?usize,
    jw: *std.json.Stringify,
) !void {
    const v = std.json.Value{ .object = io };
    var ow = json_util.ObjWriter.init(jw);

    try jw.beginObject();
    try ow.kvStr("identifier", json_util.getStr(io, "identifier") orelse "");
    try ow.kvStr("title", json_util.getStr(io, "title") orelse "");
    try ow.kvStr("state", json_util.getPathStr(v, &.{ "state", "name" }) orelse "");

    if (mask.state_type) try ow.kvStr("state_type", json_util.getPathStr(v, &.{ "state", "type" }) orelse "");
    if (mask.priority) try ow.kvInt("priority", json_util.getInt(io, "priority") orelse 0);
    if (mask.assignee) {
        const aname = json_util.getPathStr(v, &.{ "assignee", "name" });
        const aemail = json_util.getPathStr(v, &.{ "assignee", "email" });
        const chosen = if (aname != null and aname.?.len > 0) aname else if (aemail != null and aemail.?.len > 0) aemail else null;
        try ow.kvNullStr("assignee", chosen);
    }
    if (mask.updated_at) try ow.kvStr("updated_at", json_util.getStr(io, "updatedAt") orelse "");
    if (mask.due_date) try ow.kvNullStr("due_date", json_util.getStr(io, "dueDate"));
    if (mask.url) try ow.kvStr("url", json_util.getStr(io, "url") orelse "");
    if (mask.labels) {
        try jw.objectField("labels");
        try jw.beginArray();
        if (getPathArr(v, &.{ "labels", "nodes" })) |lnodes| {
            for (lnodes) |ln| {
                if (ln == .object) {
                    if (json_util.getStr(ln.object, "name")) |nm| try jw.write(nm);
                } else if (ln == .string) {
                    try jw.write(ln.string);
                }
            }
        }
        try jw.endArray();
    }
    if (mask.project) try ow.kvNullStr("project", json_util.getPathStr(v, &.{ "project", "name" }));
    if (mask.estimate) try ow.kvNullInt("estimate", json_util.getInt(io, "estimate"));
    if (mask.milestone) try ow.kvNullStr("milestone", json_util.getPathStr(v, &.{ "projectMilestone", "name" }));
    if (mask.cycle) try ow.kvNullStr("cycle", json_util.getPathStr(v, &.{ "cycle", "name" }));
    if (mask.parent) try ow.kvNullStr("parent", json_util.getPathStr(v, &.{ "parent", "identifier" }));
    if (mask.description) {
        const applied = content_size.applyPolicy(json_util.getStr(io, "description") orelse "", full_content, max_bytes);
        try ow.kvStr("description", applied.value);
    }
    try jw.endObject();
}

noinline fn writeIssueMetadataJson(
    io: std.json.ObjectMap,
    desc_hash: []const u8,
    omit_nulls: bool,
    jw: *std.json.Stringify,
) !void {
    const v = std.json.Value{ .object = io };
    var ow = json_util.ObjWriter.init(jw);
    try jw.beginObject();
    try ow.kvStr("identifier", json_util.getStr(io, "identifier") orelse "");
    try ow.kvStr("title", json_util.getStr(io, "title") orelse "");
    try ow.kvStr("state", json_util.getPathStr(v, &.{ "state", "name" }) orelse "");
    try ow.kvInt("priority", json_util.getInt(io, "priority") orelse 0);

    if (omit_nulls) try ow.kvOptInt("estimate", json_util.getInt(io, "estimate")) else try ow.kvNullInt("estimate", json_util.getInt(io, "estimate"));

    try jw.objectField("labels");
    try jw.beginArray();
    if (getPathArr(v, &.{ "labels", "nodes" })) |lnodes| {
        for (lnodes) |ln| {
            if (ln == .object) {
                if (json_util.getStr(ln.object, "name")) |nm| try jw.write(nm);
            }
        }
    }
    try jw.endArray();

    const assignee = json_util.getPathStr(v, &.{ "assignee", "email" }) orelse json_util.getPathStr(v, &.{ "assignee", "name" });
    const assignee_name = json_util.getPathStr(v, &.{ "assignee", "name" });
    const opt_fields = [_]struct { k: []const u8, val: ?[]const u8 }{
        .{ .k = "assignee", .val = assignee },
        .{ .k = "due_date", .val = json_util.getStr(io, "dueDate") },
        .{ .k = "project", .val = json_util.getPathStr(v, &.{ "project", "name" }) },
        .{ .k = "milestone", .val = json_util.getPathStr(v, &.{ "projectMilestone", "name" }) },
        .{ .k = "cycle", .val = json_util.getPathStr(v, &.{ "cycle", "name" }) },
        .{ .k = "parent", .val = json_util.getPathStr(v, &.{ "parent", "identifier" }) },
    };
    for (opt_fields) |f| {
        if (omit_nulls) try ow.kvOptStr(f.k, f.val) else try ow.kvNullStr(f.k, f.val);
    }

    try jw.objectField("_server");
    try jw.beginObject();
    try ow.kvStr("id", json_util.getStr(io, "id") orelse "");
    try ow.kvStr("identifier", json_util.getStr(io, "identifier") orelse "");
    try ow.kvStr("url", json_util.getStr(io, "url") orelse "");
    try ow.kvStr("state_id", json_util.getPathStr(v, &.{ "state", "id" }) orelse "");
    try ow.kvStr("state_name", json_util.getPathStr(v, &.{ "state", "name" }) orelse "");
    try ow.kvStr("state_type", json_util.getPathStr(v, &.{ "state", "type" }) orelse "");
    try ow.kvOptStr("assignee_name", assignee_name);
    try ow.kvInt("priority", json_util.getInt(io, "priority") orelse 0);
    try ow.kvStr("description_hash", desc_hash);
    try ow.kvStr("updated_at", json_util.getStr(io, "updatedAt") orelse "");
    try jw.endObject();
    try jw.endObject();
}

noinline fn writeRelationsArray(rel_conn: ?std.json.Value, nested_key: []const u8, jw: *std.json.Stringify) !void {
    var ow = json_util.ObjWriter.init(jw);
    try jw.beginArray();
    if (rel_conn) |rc| {
        if (getPathArr(rc, &.{"nodes"})) |nodes| {
            for (nodes) |n| {
                if (n != .object) continue;
                try jw.beginObject();
                try ow.kvStr("id", json_util.getStr(n.object, "id") orelse "");
                try ow.kvStr("type", json_util.getStr(n.object, "type") orelse "");
                try ow.kvStr("identifier", json_util.getPathStr(n, &.{ nested_key, "identifier" }) orelse "");
                try ow.kvStr("title", json_util.getPathStr(n, &.{ nested_key, "title" }) orelse "");
                try jw.endObject();
            }
        }
    }
    try jw.endArray();
}

noinline fn writeContentMetaJson(applied: content_size.AppliedContent, jw: *std.json.Stringify) !void {
    var ow = json_util.ObjWriter.init(jw);
    try jw.beginObject();
    try ow.kvBool("description_truncated", applied.truncated);
    try ow.kvUsize("description_original_bytes", applied.original_bytes);
    try ow.kvUsize("description_limit_bytes", applied.limit_bytes);
    try ow.kvStr("body_source", applied.body_source.asString());
    if (applied.truncated) {
        try ow.kvStr("hint", "description truncated for agent token budget; pass --full-content / full_content=true or higher --max-bytes before editing.");
    }
    try jw.endObject();
}

noinline fn writeWarningsArray(warnings: []const lint.Warning, jw: *std.json.Stringify) !void {
    var ow = json_util.ObjWriter.init(jw);
    try jw.beginArray();
    for (warnings) |w| {
        try jw.beginObject();
        try ow.kvStr("rule", w.rule);
        try ow.kvStr("severity", w.severity.asString());
        try ow.kvStr("message", w.message);
        try ow.kvUsize("line", w.line);
        try jw.endObject();
    }
    try jw.endArray();
}

fn hasFixableWarning(warnings: []const lint.Warning) bool {
    for (warnings) |w| {
        if (w.fix != null) return true;
    }
    return false;
}

const GqlOpKind = enum { query, mutation, subscription, unknown };

pub fn classifyGraphqlOp(doc: []const u8) GqlOpKind {
    var i: usize = 0;
    var depth: usize = 0;
    var saw_top_word = false;
    var has_query = false;
    var has_mut = false;
    var has_sub = false;

    while (i < doc.len) {
        const ch = doc[i];
        if (std.ascii.isWhitespace(ch)) {
            i += 1;
            continue;
        }
        if (ch == '#') {
            while (i < doc.len and doc[i] != '\n') : (i += 1) {}
            continue;
        }
        if (ch == '"') {
            if (i + 2 < doc.len and doc[i + 1] == '"' and doc[i + 2] == '"') {
                i = (std.mem.findPos(u8, doc, i + 3, "\"\"\"") orelse doc.len - 3) + 3;
            } else {
                i += 1;
                while (i < doc.len) {
                    if (doc[i] == '\\') {
                        i += 2;
                        continue;
                    }
                    if (doc[i] == '"') {
                        i += 1;
                        break;
                    }
                    i += 1;
                }
            }
            continue;
        }
        if (ch == '{') {
            if (depth == 0 and !saw_top_word) has_query = true;
            depth += 1;
            i += 1;
            continue;
        }
        if (ch == '}') {
            if (depth > 0) depth -= 1;
            i += 1;
            continue;
        }
        if (depth == 0 and (std.ascii.isAlphabetic(ch) or ch == '_')) {
            const start = i;
            while (i < doc.len and (std.ascii.isAlphanumeric(doc[i]) or doc[i] == '_')) : (i += 1) {}
            saw_top_word = true;
            const tok = doc[start..i];
            if (std.ascii.eqlIgnoreCase(tok, "subscription")) has_sub = true else if (std.ascii.eqlIgnoreCase(tok, "mutation")) has_mut = true else if (std.ascii.eqlIgnoreCase(tok, "query")) has_query = true;
            continue;
        }
        i += 1;
    }

    if (has_sub) return .subscription;
    if (has_mut) return .mutation;
    if (has_query) return .query;
    return .unknown;
}

fn computeChangesHashHex(arena: std.mem.Allocator, changes_val: std.json.Value) ![]const u8 {
    const serialized = try json_util.writeValueAlloc(arena, changes_val, .{});
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(serialized, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return arena.dupe(u8, &hex);
}

fn normalizeId(arena: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (graphql.isUuid(trimmed)) return arena.dupe(u8, trimmed);
    return json_util.toUpper(arena, trimmed);
}

fn getPathArr(root: std.json.Value, path: []const []const u8) ?[]const std.json.Value {
    const v = json_util.getPathVal(root, path) orelse return null;
    return if (v == .array) v.array.items else null;
}

fn getPathBool(root: std.json.Value, path: []const []const u8) ?bool {
    const v = json_util.getPathVal(root, path) orelse return null;
    return if (v == .bool) v.bool else null;
}

test "Session drives pure sync lint_text and multi-step teams.list with retry" {
    const gpa = std.testing.allocator;

    const s1 = try Session.create(gpa,
        \\{"op":"lint.text","arguments":{"content":"hello\n---","fix":true}}
    );
    defer s1.destroy();
    const eff1 = try s1.step("");
    try std.testing.expect(std.mem.find(u8, eff1, "\"kind\":\"done\"") != null);
    try std.testing.expect(std.mem.find(u8, eff1, "\"fixed\":true") != null);

    const s2 = try Session.create(gpa,
        \\{"op":"teams.list","token":"lin_api_test","workspace":"lebop-playground","arguments":{}}
    );
    defer s2.destroy();
    const e1 = try s2.step("");
    try std.testing.expect(std.mem.find(u8, e1, "\"kind\":\"http_batch\"") != null);

    const e2 = try s2.step(
        \\{"responses":[{"id":1,"status":429,"headers":[{"name":"retry-after","value":"1"}],"body":"{}"}]}
    );
    try std.testing.expect(std.mem.find(u8, e2, "\"kind\":\"sleep\"") != null);
    try std.testing.expect(std.mem.find(u8, e2, "\"duration_ms\":1000") != null);

    const e3 = try s2.step("");
    try std.testing.expect(std.mem.find(u8, e3, "\"kind\":\"http_batch\"") != null);

    const e4 = try s2.step(
        \\{"responses":[{"id":1,"status":200,"headers":[{"name":"x-ratelimit-requests-remaining","value":"1499"}],"body":"{\"data\":{\"teams\":{\"nodes\":[{\"id\":\"t1\",\"key\":\"LEB\",\"name\":\"Lebop\",\"description\":null}]}}}"}]}
    );
    try std.testing.expect(std.mem.find(u8, e4, "\"kind\":\"done\"") != null);
    try std.testing.expect(std.mem.find(u8, e4, "\"key\":\"LEB\"") != null);
    try std.testing.expect(std.mem.find(u8, e4, "\"remaining\":1499") != null);
}

test "Session enforces raw_graphql mutation guard, read_only policy, and 1-RTT updates/archives" {
    const gpa = std.testing.allocator;
    const s = try Session.create(gpa,
        \\{"op":"raw.graphql","token":"lin_api_x","arguments":{"query":"mutation { issueDelete(id: \"1\") { success } }"}}
    );
    defer s.destroy();
    const eff = try s.step("");
    try std.testing.expect(std.mem.find(u8, eff, "\"kind\":\"error\"") != null);
    try std.testing.expect(std.mem.find(u8, eff, "\"validation_error\"") != null);

    const s_ro = try Session.create(gpa,
        \\{"op":"issues.update","token":"lin_api_x","read_only":true,"arguments":{"identifier":"LEB-1","title":"x"}}
    );
    defer s_ro.destroy();
    const eff_ro = try s_ro.step("");
    try std.testing.expect(std.mem.find(u8, eff_ro, "\"permission_error\"") != null);

    // 1-RTT update directly with TEAM-NN identifier (no preflight!)
    const s_upd = try Session.create(gpa,
        \\{"op":"issues.update","token":"lin_api_x","arguments":{"identifier":"LEB-1","title":"Fast"}}
    );
    defer s_upd.destroy();
    const e_upd = try s_upd.step("");
    try std.testing.expect(std.mem.find(u8, e_upd, "issueUpdate") != null);

    // 1-RTT archive directly with TEAM-NN identifier
    const s_arch = try Session.create(gpa,
        \\{"op":"issues.archive","token":"lin_api_x","arguments":{"identifier":"LEB-1","confirm":true}}
    );
    defer s_arch.destroy();
    const e_arch = try s_arch.step("");
    try std.testing.expect(std.mem.find(u8, e_arch, "issueArchive") != null);
}

test "Session Phase 2: search fallback, create non-retry, explore root, plan validate, publish review/apply guard" {
    const gpa = std.testing.allocator;

    const se = try Session.create(gpa,
        \\{"op":"workspace.explore","arguments":{"path":"/"}}
    );
    defer se.destroy();
    const ee = try se.step("");
    try std.testing.expect(std.mem.find(u8, ee, "\"kind\":\"done\"") != null);
    try std.testing.expect(std.mem.find(u8, ee, "/projects") != null);

    const ss = try Session.create(gpa,
        \\{"op":"search.linear","token":"lin_api_x","arguments":{"query":"billing"}}
    );
    defer ss.destroy();
    const s_req1 = try ss.step("");
    try std.testing.expect(std.mem.find(u8, s_req1, "searchIssues") != null);
    const s_req2 = try ss.step(
        \\{"responses":[{"id":1,"status":400,"headers":[],"body":"{\"errors\":[{\"message\":\"Cannot query field searchIssues\"}]}"}]}
    );
    try std.testing.expect(std.mem.find(u8, s_req2, "searchableContent") != null);
    const s_done = try ss.step(
        \\{"responses":[{"id":1,"status":200,"headers":[],"body":"{\"data\":{\"issues\":{\"nodes\":[{\"id\":\"i1\",\"identifier\":\"LEB-7\",\"title\":\"Billing fix\",\"url\":\"https://linear.app/x\"}]}}}"}]}
    );
    try std.testing.expect(std.mem.find(u8, s_done, "\"kind\":\"done\"") != null);
    try std.testing.expect(std.mem.find(u8, s_done, "LEB-7") != null);

    const sc = try Session.create(gpa,
        \\{"op":"issues.create","token":"lin_api_x","arguments":{"team":"LEB","title":"No dup"}}
    );
    defer sc.destroy();
    _ = try sc.step("");
    const sc_mut = try sc.step(
        \\{"responses":[{"id":1,"status":200,"headers":[],"body":"{\"data\":{\"teams\":{\"nodes\":[{\"id\":\"t-1\"}]}}}"}]}
    );
    try std.testing.expect(std.mem.find(u8, sc_mut, "issueCreate") != null);
    const sc_fail = try sc.step(
        \\{"responses":[{"id":1,"status":503,"headers":[],"body":"unavailable"}]}
    );
    try std.testing.expect(std.mem.find(u8, sc_fail, "\"kind\":\"error\"") != null);

    const sp = try Session.create(gpa,
        \\{"op":"plan.validate","arguments":{"files":[{"name":"_project.md","content":"---\nname: P\nteam: LEB\n---\n"},{"name":"a.md","content":"---\ntitle: Task A\n---\n"}]}}
    );
    defer sp.destroy();
    const ep = try sp.step("");
    try std.testing.expect(std.mem.find(u8, ep, "\"valid\":true") != null);

    const spa = try Session.create(gpa,
        \\{"op":"publish.apply","token":"lin_api_x","arguments":{"review_id":"pub_000","content_hash":"deadbeef","confirm":true,"changes":[{"op":"update","identifier":"LEB-1","title":"X"}]}}
    );
    defer spa.destroy();
    const epa = try spa.step("");
    try std.testing.expect(std.mem.find(u8, epa, "\"cas_error\"") != null);
}

test "Session Phase 3: relation blocked_by direction swap and confirm guards" {
    const gpa = std.testing.allocator;

    const sr = try Session.create(gpa,
        \\{"op":"relations.create","token":"lin_api_x","arguments":{"identifier":"00000000-0000-0000-0000-000000000001","target":"00000000-0000-0000-0000-000000000002","type":"blocked_by"}}
    );
    defer sr.destroy();
    const er = try sr.step("");
    try std.testing.expect(std.mem.find(u8, er, "issueRelationCreate") != null);
    try std.testing.expect(std.mem.find(u8, er, "\\\"issueId\\\":\\\"00000000-0000-0000-0000-000000000002\\\"") != null);
    try std.testing.expect(std.mem.find(u8, er, "\\\"type\\\":\\\"blocks\\\"") != null);

    const sl = try Session.create(gpa,
        \\{"op":"labels.delete","token":"lin_api_x","arguments":{"id":"lbl-1"}}
    );
    defer sl.destroy();
    const el = try sl.step("");
    try std.testing.expect(std.mem.find(u8, el, "\"validation_error\"") != null);
}

test "Session Wave C: partial batch errors, publish mixed batch + comment UUID resolve, pull partial missing, lean CAS, and 1-RTT view materialize" {
    const gpa = std.testing.allocator;

    // 1. allow_partial_errors preserves both `data` and `errors` on HTTP 200 raw.graphql batch
    {
        const s = try Session.create(gpa,
            \\{"op":"raw.graphql","token":"lin_api_x","allow_partial_errors":true,"arguments":{"query":"mutation { c0:issueCreate(input:{teamId:\"t\",title:\"A\"}){success} c1:issueCreate(input:{teamId:\"t\",title:\"B\"}){success} }","allow_mutation":true,"confirm":true}}
        );
        defer s.destroy();
        _ = try s.step("");
        const done = try s.step(
            \\{"responses":[{"id":1,"status":200,"headers":[],"body":"{\"data\":{\"c0\":{\"success\":true},\"c1\":null},\"errors\":[{\"message\":\"validation failed on c1\"}]}"}]}
        );
        try std.testing.expect(std.mem.find(u8, done, "\"kind\":\"done\"") != null);
        try std.testing.expect(std.mem.find(u8, done, "\"c0\":{\"success\":true}") != null);
        try std.testing.expect(std.mem.find(u8, done, "validation failed on c1") != null);
    }

    // 2. publish.apply mixed batch (update + non-UUID comment resolving via PublishCommentResolve + archive)
    //    AND null alias must report ok=false and exact applied=2 (not 3!).
    {
        var arena_impl = std.heap.ArenaAllocator.init(gpa);
        defer arena_impl.deinit();
        const arena = arena_impl.allocator();
        const changes_json =
            \\[{"op":"update","identifier":"leb-1","title":"New"},{"op":"comment","identifier":"leb-1","body":"Hi"},{"op":"archive","identifier":"leb-2"}]
        ;
        const changes_val = try json_util.parseValueLeaky(arena, changes_json);
        const chash = try computeChangesHashHex(arena, changes_val);
        const req = try json_util.concatSlices(arena, &.{
            "{\"op\":\"publish.apply\",\"token\":\"lin_api_x\",\"arguments\":{\"review_id\":\"pub_test\",\"content_hash\":\"",
            chash,
            "\",\"confirm\":true,\"changes\":",
            changes_json,
            "}}",
        });
        const s = try Session.create(gpa, req);
        defer s.destroy();
        // Stage 1: resolves non-UUID comment target `LEB-1`
        const e1 = try s.step("");
        try std.testing.expect(std.mem.find(u8, e1, "PublishCommentResolve") != null);
        try std.testing.expect(std.mem.find(u8, e1, "LEB-1") != null);
        // Stage 2: sends single aliased PublishBatch with resolved UUID for commentCreate
        const e2 = try s.step(
            \\{"responses":[{"id":1,"status":200,"headers":[],"body":"{\"data\":{\"c1\":{\"id\":\"11111111-1111-4111-8111-111111111111\"}}}"}]}
        );
        try std.testing.expect(std.mem.find(u8, e2, "PublishBatch") != null);
        try std.testing.expect(std.mem.find(u8, e2, "11111111-1111-4111-8111-111111111111") != null);
        // Reply with m0 ok, m1 ok, m2 null -> applied must be 2 and m2 ok must be false!
        const e3 = try s.step(
            \\{"responses":[{"id":1,"status":200,"headers":[],"body":"{\"data\":{\"m0\":{\"success\":true,\"issue\":{\"id\":\"u1\",\"identifier\":\"LEB-1\"}},\"m1\":{\"success\":true,\"comment\":{\"id\":\"cm1\"}},\"m2\":null}}"}]}
        );
        try std.testing.expect(std.mem.find(u8, e3, "\"applied\":2") != null);
        try std.testing.expect(std.mem.find(u8, e3, "\"op\":\"archive\",\"ok\":false") != null);
    }

    // 3. pull.issues partial Entity not found returns valid issue + content metadata + missing list
    {
        const s = try Session.create(gpa,
            \\{"op":"pull.issues","token":"lin_api_x","arguments":{"identifiers":["LEB-1","LEB-999"],"full_content":false,"max_bytes":10}}
        );
        defer s.destroy();
        _ = try s.step("");
        const done = try s.step(
            \\{"responses":[{"id":1,"status":200,"headers":[],"body":"{\"data\":{\"a0\":{\"id\":\"u1\",\"identifier\":\"LEB-1\",\"title\":\"T\",\"description\":\"0123456789ABCDEF\",\"priority\":2,\"dueDate\":\"2026-12-31\",\"url\":\"https://linear.app/x\",\"updatedAt\":\"2026-01-01T00:00:00Z\",\"state\":{\"id\":\"s1\",\"name\":\"Todo\",\"type\":\"unstarted\"}},\"a1\":null},\"errors\":[{\"message\":\"Entity not found\"}]}"}]}
        );
        try std.testing.expect(std.mem.find(u8, done, "\"kind\":\"done\"") != null);
        try std.testing.expect(std.mem.find(u8, done, "\"missing\":[\"LEB-999\"]") != null);
        try std.testing.expect(std.mem.find(u8, done, "\"description_truncated\":true") != null);
        try std.testing.expect(std.mem.find(u8, done, "\"due_date\":\"2026-12-31\"") != null);
    }

    // 4. issues.update lean CAS-only preflight omits description; description_patch fetches description
    {
        const s_cas = try Session.create(gpa,
            \\{"op":"issues.update","token":"lin_api_x","arguments":{"identifier":"LEB-1","title":"X","expected_updated_at":"2026-01-01T00:00:00Z"}}
        );
        defer s_cas.destroy();
        const e_cas = try s_cas.step("");
        try std.testing.expect(std.mem.find(u8, e_cas, "IssueCasPreflight") != null);
        try std.testing.expect(std.mem.find(u8, e_cas, "description") == null);
        // Stale timestamp triggers cas_error without mutating
        const e_cas_err = try s_cas.step(
            \\{"responses":[{"id":1,"status":200,"headers":[],"body":"{\"data\":{\"issue\":{\"id\":\"u1\",\"identifier\":\"LEB-1\",\"updatedAt\":\"2026-02-01T00:00:00Z\"}}}"}]}
        );
        try std.testing.expect(std.mem.find(u8, e_cas_err, "\"cas_error\"") != null);
    }

    // 5. views.materialize 1-RTT customView.issues + lookups.state eqIgnoreCase
    {
        const sv = try Session.create(gpa,
            \\{"op":"views.materialize","token":"lin_api_x","arguments":{"id":"view-123","limit":10}}
        );
        defer sv.destroy();
        const ev = try sv.step("");
        try std.testing.expect(std.mem.find(u8, ev, "customView(id:$id)") != null);
        try std.testing.expect(std.mem.find(u8, ev, "issues(first:$first") != null);

        const sls = try Session.create(gpa,
            \\{"op":"lookups.state","token":"lin_api_x","arguments":{"team":"LEB","name":"in progress"}}
        );
        defer sls.destroy();
        const els = try sls.step("");
        try std.testing.expect(std.mem.find(u8, els, "eqIgnoreCase") != null);
    }
}

test "Session create/step zero-dupe freed-buffer safety, typed API, FieldMask parity, and safe id bounds" {
    const gpa = std.testing.allocator;

    // 1. Freed & poisoned input buffers remain 100% safe after create() and step() (no redundant arena.dupe).
    {
        const req_buf = try gpa.dupe(u8,
            \\{"op":"teams.list","token":"lin_api_freed","workspace":"ws-freed","arguments":{}}
        );
        const s = try Session.create(gpa, req_buf);
        defer s.destroy();
        @memset(req_buf, 0xAA);
        gpa.free(req_buf);

        const e1 = try s.step("");
        try std.testing.expect(std.mem.find(u8, e1, "\"kind\":\"http_batch\"") != null);
        try std.testing.expect(std.mem.find(u8, e1, "lin_api_freed") != null);

        const reply_buf = try gpa.dupe(u8,
            \\{"responses":[{"id":1,"status":200,"headers":[],"body":"{\"data\":{\"teams\":{\"nodes\":[{\"id\":\"t1\",\"key\":\"FREED\",\"name\":\"Safe\",\"description\":null}]}}}"}]}
        );
        const e2 = try s.step(reply_buf);
        @memset(reply_buf, 0xBB);
        gpa.free(reply_buf);
        try std.testing.expect(std.mem.find(u8, e2, "\"key\":\"FREED\"") != null);
        try std.testing.expect(std.mem.find(u8, e2, "\"ok\":true") != null);
    }

    // 2. Untrusted out-of-range HTTP response id rejects cleanly without @intCast panic.
    for ([_][]const u8{
        \\{"responses":[{"id":-1,"status":200,"headers":[],"body":"{}"}]}
        ,
        \\{"responses":[{"id":999999999999,"status":200,"headers":[],"body":"{}"}]}
    }) |bad_reply| {
        const s = try Session.create(gpa,
            \\{"op":"teams.list","token":"lin_api_x","arguments":{}}
        );
        defer s.destroy();
        _ = try s.step("");
        const err_eff = try s.step(bad_reply);
        try std.testing.expect(std.mem.find(u8, err_eff, "\"kind\":\"error\"") != null);
        try std.testing.expect(std.mem.find(u8, err_eff, "invalid host HTTP reply envelope") != null);
    }

    // 3. Session.createTyped + stepTyped with FieldMask extra fields (labels, project, estimate, milestone, cycle, parent).
    {
        var args_parsed = try json_util.parseValue(gpa,
            \\{"identifiers":["LEB-1"],"fields":"identifier,title,state,labels,project,estimate,milestone,cycle,parent,description"}
        );
        defer args_parsed.deinit();

        const s = try Session.createTyped(gpa, .{
            .op_name = "issues.get",
            .args = args_parsed.value,
            .token = "lin_api_typed",
            .workspace = "acme",
            .surface = .mcp,
            .now_ms = 1_700_000_000_000,
            .rng_seed = 42,
        });
        defer s.destroy();

        const eff1 = try s.stepTyped(.start);
        try std.testing.expect(eff1 == .http_batch);
        try std.testing.expectEqual(@as(usize, 1), eff1.http_batch.len);
        try std.testing.expectEqualStrings("POST", eff1.http_batch[0].method);

        const body =
            \\{"data":{"a0":{"id":"u1","identifier":"LEB-1","title":"Typed","description":"Body","priority":2,"estimate":5,"url":"https://linear.app/x","updatedAt":"2026-12-06T00:00:00Z","state":{"id":"s1","name":"In Progress","type":"started"},"labels":{"nodes":[{"name":"bug"},{"name":"core"}]},"project":{"name":"V2"},"projectMilestone":{"name":"M1"},"cycle":{"name":"Sprint 9"},"parent":{"identifier":"LEB-0"}}}}
        ;
        const eff2 = try s.stepTyped(.{
            .http_responses = .{
                .responses = &.{.{ .id = 1, .status = 200, .body = body }},
                .now_ms = 1_700_000_000_500,
            },
        });
        try std.testing.expect(eff2 == .done);
        try std.testing.expectEqual(@as(i64, 1_700_000_000_500), s.now_ms);
        try std.testing.expect(std.mem.find(u8, eff2.done, "\"labels\":[\"bug\",\"core\"]") != null);
        try std.testing.expect(std.mem.find(u8, eff2.done, "\"project\":\"V2\"") != null);
        try std.testing.expect(std.mem.find(u8, eff2.done, "\"estimate\":5") != null);
        try std.testing.expect(std.mem.find(u8, eff2.done, "\"milestone\":\"M1\"") != null);
        try std.testing.expect(std.mem.find(u8, eff2.done, "\"cycle\":\"Sprint 9\"") != null);
        try std.testing.expect(std.mem.find(u8, eff2.done, "\"parent\":\"LEB-0\"") != null);
        try std.testing.expect(std.mem.find(u8, eff2.done, "\"description\":\"Body\"") != null);
    }
}
