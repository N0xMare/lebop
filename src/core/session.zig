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
const ops_extended = @import("ops_extended.zig");
const ops_domain = @import("ops_domain.zig");

/// Per-invocation isolated Session owning its own ArenaAllocator.
/// Safe under concurrent Durable Object `await` interleaving.
pub const Session = struct {
    backing: std.mem.Allocator,
    arena_impl: std.heap.ArenaAllocator,

    op: ?*const ops.OpSpec = null,
    op_name: []const u8 = "",
    args_json: []const u8 = "{}",
    api_url: []const u8 = version.DEFAULT_LINEAR_API_URL,
    auth_header: []const u8 = "",
    workspace: ?[]const u8 = null,
    surface: Surface = .cli,
    read_only_policy: bool = false,
    omit_nulls: bool = false,
    actionable_next_only: bool = false,

    // FSM state
    phase: Phase = .init,
    resume_phase: Phase = .await_http,
    attempt: u8 = 0,
    pending_query: ?[]const u8 = null,
    pending_variables: ?[]const u8 = null,
    pending_is_idempotent: bool = true,
    telemetry: rate_limit.RateLimitTelemetry = .{},

    // Multi-step op state (all slices owned by arena_impl)
    resolved_issue_id: ?[]const u8 = null,
    resolved_issue_ident: ?[]const u8 = null,
    resolved_description: ?[]const u8 = null,
    explore_norm_path: ?[]const u8 = null,
    explore_target: ops_workspace.ExploreTarget = .root,
    fetch_kind: FetchKind = .issue,
    fetch_norm_path: ?[]const u8 = null,
    fetch_item_id: ?[]const u8 = null,
    projects_team_scoped: bool = false,
    projects_team_label: []const u8 = "all",
    pull_ids: []const []const u8 = &.{},
    publish_idx: usize = 0,
    publish_results: std.ArrayList([]const u8) = .empty,
    domain_stage: u8 = 0,

    pub const Surface = enum { cli, mcp, rpc };
    const FetchKind = enum { issue, project, document };

    const Phase = enum {
        init,
        await_http,
        await_sleep,
        await_update_preflight,
        await_update_mutation,
        await_create_team_meta,
        await_create_mutation,
        await_archive_resolve,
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
        await_publish_step,
        await_label_team_resolve,
        await_project_team_resolve,
        await_project_status_resolve,
        await_relation_resolve,
        await_doc_issue_resolve,
        await_domain_op,
        finished,
    };

    pub fn create(backing: std.mem.Allocator, request_json: []const u8) !*Session {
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

    fn parseStartRequest(self: *Session, arena: std.mem.Allocator, request_json: []const u8) !void {
        const parsed = std.json.parseFromSlice(std.json.Value, arena, request_json, .{}) catch {
            self.phase = .finished;
            return;
        };
        if (parsed.value != .object) {
            self.phase = .finished;
            return;
        }
        const obj = parsed.value.object;
        if (getStr(obj, "op")) |s| self.op_name = try arena.dupe(u8, s);
        if (getStr(obj, "api_url")) |s| {
            if (s.len > 0) self.api_url = try arena.dupe(u8, s);
        }
        if (getStr(obj, "token")) |tok| {
            if (tok.len > 0) self.auth_header = try graphql.formatAuthHeader(arena, tok);
        }
        if (getStr(obj, "workspace")) |ws| {
            if (ws.len > 0) self.workspace = try arena.dupe(u8, ws);
        }
        if (getStr(obj, "surface")) |sf| {
            if (std.mem.eql(u8, sf, "mcp")) self.surface = .mcp else if (std.mem.eql(u8, sf, "rpc")) self.surface = .rpc;
        }
        if (getBool(obj, "read_only")) |ro| self.read_only_policy = ro;
        if (getBool(obj, "omit_nulls")) |on| self.omit_nulls = on;
        if (getBool(obj, "actionable_next_only")) |an| self.actionable_next_only = an;

        if (obj.get("arguments")) |av| {
            var out: std.Io.Writer.Allocating = .init(arena);
            try std.json.Stringify.value(av, .{}, &out.writer);
            self.args_json = try out.toOwnedSlice();
        }
        self.op = ops.findByOpOrTool(self.op_name);
    }

    /// Advance the Step/Effect FSM and return an Effect JSON slice owned by this session's arena.
    pub fn step(self: *Session, host_reply_json: []const u8) anyerror![]const u8 {
        const arena = self.arena_impl.allocator();
        if (self.phase == .finished) {
            return self.emitError(arena, errors.make(.validation_error, "session already finished", null));
        }

        const op = self.op orelse {
            self.phase = .finished;
            return self.emitError(arena, errors.make(
                .not_found,
                try std.fmt.allocPrint(arena, "Unknown operation: {s}", .{self.op_name}),
                "run `lebop help` or `lebop_catalog` to list available operations",
            ));
        };

        // Unwrap meta_call immediately so validation + policy run on target op.
        if (self.phase == .init and op.id == .meta_call) {
            return self.handleMetaCall(arena);
        }

        if (self.phase == .init) {
            // Validate arguments strictly against comptime schema.
            const parsed_args = std.json.parseFromSlice(std.json.Value, arena, self.args_json, .{}) catch {
                self.phase = .finished;
                return self.emitError(arena, errors.make(.invalid_arguments, "arguments must be valid JSON", null));
            };
            if (try ops.validateArgs(arena, op, parsed_args.value)) |verr| {
                self.phase = .finished;
                return self.emitError(arena, verr);
            }

            // Generic read-only safety gate (used by LebopWorkspaceDO without coupling to subagents).
            if (self.read_only_policy and !op.safety.read_only) {
                self.phase = .finished;
                return self.emitError(arena, errors.make(
                    .permission_error,
                    try std.fmt.allocPrint(arena, "operation {s} is blocked by read_only policy", .{op.op_name}),
                    "request read_write capability or use a read-only operation",
                ));
            }

            return switch (op.id) {
                .lint_text => self.execLintText(arena, parsed_args.value.object),
                .plan_validate => self.execPlanValidate(arena, parsed_args.value.object),
                .meta_catalog => self.execMetaCatalog(arena, parsed_args.value.object),
                .meta_schema => self.execMetaSchema(arena, parsed_args.value.object),
                .teams_list => self.startTeamsList(arena),
                .teams_get => self.startTeamsGet(arena, parsed_args.value.object),
                .users_viewer => self.startUsersViewer(arena),
                .users_list => self.startUsersList(arena, parsed_args.value.object),
                .workspace_explore => self.startWorkspaceExplore(arena, parsed_args.value.object),
                .workspace_fetch => self.startWorkspaceFetch(arena, parsed_args.value.object),
                .issues_get => self.startIssuesGet(arena, parsed_args.value.object),
                .issues_list => self.startIssuesList(arena, parsed_args.value.object),
                .issues_create => self.startIssuesCreate(arena, parsed_args.value.object),
                .issues_update => self.startIssuesUpdate(arena, parsed_args.value.object),
                .issues_archive => self.startIssuesArchive(arena, parsed_args.value.object),
                .comments_list => self.startCommentsList(arena, parsed_args.value.object),
                .comments_add => self.startCommentsAdd(arena, parsed_args.value.object),
                .projects_list => self.startProjectsList(arena, parsed_args.value.object),
                .projects_get => self.startProjectsGet(arena, parsed_args.value.object),
                .projects_create => self.startProjectsCreate(arena, parsed_args.value.object),
                .projects_update => self.startProjectsUpdate(arena, parsed_args.value.object),
                .cycles_list => self.startCyclesList(arena, parsed_args.value.object),
                .labels_list => self.startLabelsList(arena, parsed_args.value.object),
                .labels_create => self.startLabelsCreate(arena, parsed_args.value.object),
                .labels_delete => self.startLabelsDelete(arena, parsed_args.value.object),
                .milestones_list => self.startMilestonesList(arena, parsed_args.value.object),
                .milestones_create => self.startMilestonesCreate(arena, parsed_args.value.object),
                .documents_list => self.startDocumentsList(arena, parsed_args.value.object),
                .documents_get => self.startDocumentsGet(arena, parsed_args.value.object),
                .documents_create => self.startDocumentsCreate(arena, parsed_args.value.object),
                .initiatives_list => self.startInitiativesList(arena, parsed_args.value.object),
                .initiatives_get => self.startInitiativesGet(arena, parsed_args.value.object),
                .relations_create => self.startRelationsCreate(arena, parsed_args.value.object),
                .relations_delete => self.startRelationsDelete(arena, parsed_args.value.object),
                .search_linear => self.startSearchLinear(arena, parsed_args.value.object),
                .history_list => self.startHistoryList(arena, parsed_args.value.object),
                .pull_issues => self.startPullIssues(arena, parsed_args.value.object),
                .cache_status => self.startCacheStatus(arena, parsed_args.value.object),
                .publish_review => self.startPublishReview(arena, parsed_args.value.object),
                .publish_apply => self.startPublishApply(arena, parsed_args.value.object),
                .raw_graphql => self.startRawGraphql(arena, parsed_args.value.object),
                .meta_call => unreachable,
                else => self.startDomainOp(arena, parsed_args.value.object),
            };
        }

        if (self.phase == .await_sleep) {
            return self.dispatchPendingGraphql(arena);
        }

        // Parse HTTP batch reply from host: `{"responses":[{id, status, headers:[{name,value}], body, network_error?}]}`.
        const resp = self.parseFirstHttpReply(arena, host_reply_json) catch {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.network_error, "invalid host HTTP reply envelope", null));
        };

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

        if (try graphql.classifyResponseError(arena, resp.status, resp.body)) |gerr| {
            // Automatic fallback for search_linear when Linear's primary searchIssues errors.
            if (self.phase == .await_search_primary and gerr.retry_class == .none and gerr.err.code != .auth_error) {
                const parsed_args = try std.json.parseFromSlice(std.json.Value, arena, self.args_json, .{});
                return self.startSearchFallback(arena, parsed_args.value.object);
            }
            return self.maybeRetryOrFail(arena, gerr);
        }

        // Success path! Route by phase / op.
        self.attempt = 0;
        const parsed_args = try std.json.parseFromSlice(std.json.Value, arena, self.args_json, .{});
        const args_obj = parsed_args.value.object;

        return switch (self.phase) {
            .await_update_preflight => self.finishUpdatePreflight(arena, args_obj, resp.body),
            .await_update_mutation => self.finishIssuesUpdate(arena, resp.body),
            .await_create_team_meta => self.finishCreateTeamMeta(arena, args_obj, resp.body),
            .await_create_mutation => self.finishIssuesCreate(arena, resp.body),
            .await_archive_resolve => self.finishArchiveResolve(arena, resp.body),
            .await_archive_mutation => self.finishIssuesArchive(arena, resp.body),
            .await_comment_resolve => self.finishCommentResolve(arena, args_obj, resp.body),
            .await_comment_mutation => self.finishCommentsAdd(arena, resp.body),
            .await_search_primary => self.finishSearchLinear(arena, args_obj, resp.body, false),
            .await_search_fallback => self.finishSearchLinear(arena, args_obj, resp.body, true),
            .await_workspace_explore => self.finishWorkspaceExplore(arena, args_obj, resp.body),
            .await_workspace_fetch => self.finishWorkspaceFetch(arena, args_obj, resp.body),
            .await_pull_issues => self.finishPullIssues(arena, args_obj, resp.body),
            .await_cache_status => self.finishCacheStatus(arena, args_obj, resp.body),
            .await_publish_review_preflight => self.finishPublishReview(arena, args_obj, resp.body),
            .await_publish_step => self.finishPublishStep(arena, args_obj, resp.body),
            .await_label_team_resolve => self.finishLabelTeamResolve(arena, args_obj, resp.body),
            .await_project_team_resolve => self.finishProjectTeamResolve(arena, args_obj, resp.body),
            .await_project_status_resolve => self.finishProjectStatusResolve(arena, args_obj, resp.body),
            .await_relation_resolve => self.finishRelationResolve(arena, args_obj, resp.body),
            .await_doc_issue_resolve => self.finishDocIssueResolve(arena, args_obj, resp.body),
            .await_domain_op => self.finishDomainOp(arena, args_obj, resp.body),
            .await_http => switch (op.id) {
                .teams_list => self.finishTeamsList(arena, resp.body),
                .teams_get => self.finishTeamsGet(arena, args_obj, resp.body),
                .users_viewer => self.finishUsersViewer(arena, resp.body),
                .users_list => self.finishConnection(arena, resp.body, "users", "users"),
                .issues_get => self.finishIssuesGet(arena, args_obj, resp.body),
                .issues_list => self.finishIssuesList(arena, args_obj, resp.body),
                .comments_list => self.finishCommentsList(arena, args_obj, resp.body),
                .projects_list => self.finishProjectsList(arena, args_obj, resp.body),
                .projects_get => self.finishProjectsGet(arena, args_obj, resp.body),
                .projects_create => self.finishMutation(arena, resp.body, "projectCreate", "project", "project"),
                .projects_update => self.finishMutation(arena, resp.body, "projectUpdate", "project", "project"),
                .cycles_list => self.finishConnection(arena, resp.body, "cycles", "cycles"),
                .labels_list => self.finishConnection(arena, resp.body, "issueLabels", "labels"),
                .labels_create => self.finishMutation(arena, resp.body, "issueLabelCreate", "issueLabel", "label"),
                .labels_delete => self.finishMutation(arena, resp.body, "issueLabelDelete", null, "deleted"),
                .milestones_list => self.finishConnection(arena, resp.body, "projectMilestones", "milestones"),
                .milestones_create => self.finishMutation(arena, resp.body, "projectMilestoneCreate", "projectMilestone", "milestone"),
                .documents_list => self.finishConnection(arena, resp.body, "documents", "documents"),
                .documents_get => self.finishDocumentsGet(arena, args_obj, resp.body),
                .documents_create => self.finishMutation(arena, resp.body, "documentCreate", "document", "document"),
                .initiatives_list => self.finishConnection(arena, resp.body, "initiatives", "initiatives"),
                .initiatives_get => self.finishInitiativesGet(arena, args_obj, resp.body),
                .relations_create => self.finishMutation(arena, resp.body, "issueRelationCreate", "issueRelation", "relation"),
                .relations_delete => self.finishMutation(arena, resp.body, "issueRelationDelete", null, "deleted"),
                .history_list => self.finishHistoryList(arena, args_obj, resp.body),
                .raw_graphql => self.finishRawGraphql(arena, resp.body),
                else => unreachable,
            },
            else => unreachable,
        };
    }

    fn handleMetaCall(self: *Session, arena: std.mem.Allocator) anyerror![]const u8 {
        const parsed = std.json.parseFromSlice(std.json.Value, arena, self.args_json, .{}) catch {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.invalid_arguments, "Invalid arguments for lebop_call", null));
        };
        if (try ops.validateArgs(arena, self.op.?, parsed.value)) |verr| {
            self.phase = .finished;
            return self.emitError(arena, verr);
        }
        const obj = parsed.value.object;
        const target_name = getStr(obj, "op") orelse "";
        const target = ops.findByOpOrTool(target_name) orelse {
            self.phase = .finished;
            return self.emitError(arena, errors.make(
                .not_found,
                try std.fmt.allocPrint(arena, "Unknown operation: {s}", .{target_name}),
                "call lebop_catalog to list available operations",
            ));
        };
        if (target.id == .meta_call) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.validation_error, "recursive lebop_call is not allowed", null));
        }
        self.op = target;
        self.op_name = target.op_name;
        if (obj.get("arguments")) |sub| {
            var out: std.Io.Writer.Allocating = .init(arena);
            try std.json.Stringify.value(sub, .{}, &out.writer);
            self.args_json = try out.toOwnedSlice();
        } else {
            self.args_json = "{}";
        }
        return self.step("");
    }

    fn requireAuth(self: *Session, arena: std.mem.Allocator) !?[]const u8 {
        if (self.auth_header.len == 0) {
            self.phase = .finished;
            return try self.emitError(arena, errors.make(
                .auth_error,
                "no Linear credentials found",
                "set LEBOP_SANDBOX_TOKEN / LINEAR_API_KEY or run `lebop auth login`",
            ));
        }
        return null;
    }

    fn startGraphql(
        self: *Session,
        arena: std.mem.Allocator,
        query: []const u8,
        variables_json: ?[]const u8,
        idempotent: bool,
        next_phase: Phase,
    ) ![]const u8 {
        if (try self.requireAuth(arena)) |err_eff| return err_eff;
        self.pending_query = query;
        self.pending_variables = variables_json;
        self.pending_is_idempotent = idempotent;
        self.phase = next_phase;
        return self.dispatchPendingGraphql(arena);
    }

    fn dispatchPendingGraphql(self: *Session, arena: std.mem.Allocator) ![]const u8 {
        const body = try graphql.buildRequestBody(arena, self.pending_query.?, self.pending_variables);
        const headers = [_]ports.Header{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "Accept", .value = "application/json" },
            .{ .name = "Authorization", .value = self.auth_header },
        };
        const reqs = [_]ports.HttpRequest{.{
            .id = 1,
            .method = "POST",
            .url = self.api_url,
            .headers = &headers,
            .body = body,
        }};
        if (self.phase == .await_sleep) {
            self.phase = self.resume_phase;
        }
        return ports.writeHttpBatchEffectJson(arena, &reqs);
    }

    fn maybeRetryOrFail(self: *Session, arena: std.mem.Allocator, info: graphql.GraphqlErrorInfo) ![]const u8 {
        const can_retry = self.pending_is_idempotent and info.retry_class != .none and (self.attempt + 1) < rate_limit.DEFAULT_MAX_ATTEMPTS;
        if (can_retry) {
            const delay_opt = rate_limit.computeRetryDelayMs(
                self.attempt,
                info.retry_class == .rate_limit,
                self.telemetry.retry_after_seconds,
            );
            if (delay_opt) |delay_ms| {
                self.attempt += 1;
                self.resume_phase = self.phase;
                self.phase = .await_sleep;
                return ports.writeSleepEffectJson(arena, delay_ms);
            }
        }
        self.phase = .finished;
        return self.emitError(arena, info.err);
    }

    // --- Pure local ops ---

    fn execLintText(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        self.phase = .finished;
        const text = getStr(args, "content") orelse "";
        const do_fix = getBool(args, "fix") orelse false;

        var current = text;
        var passes: usize = 0;
        const initial_warnings = (try lint.lintMarkdown(arena, text, false)).warnings;
        var final_warnings = initial_warnings;
        var fixed_content: ?[]u8 = null;

        if (do_fix) {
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
            }
        }

        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("schema_version");
        try jw.write(version.SCHEMA_VERSION);
        try jw.objectField("warning_count");
        try jw.write(initial_warnings.len);
        try jw.objectField("warnings");
        try writeWarningsArray(initial_warnings, &jw);
        if (do_fix) {
            try jw.objectField("fixed");
            try jw.write(passes > 0);
            try jw.objectField("fixed_content");
            try jw.write(fixed_content orelse text);
            try jw.objectField("fix_passes");
            try jw.write(passes);
            try jw.objectField("remaining_warning_count");
            try jw.write(final_warnings.len);
            try jw.objectField("remaining_warnings");
            try writeWarningsArray(final_warnings, &jw);
        }
        try jw.endObject();
        return ports.writeTerminalEffectJson(arena, false, out.written());
    }

    fn execMetaCatalog(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        self.phase = .finished;
        const domain_filter = getStr(args, "domain");

        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("schema_version");
        try jw.write(version.SCHEMA_VERSION);
        try jw.objectField("ops");
        try jw.beginArray();
        for (&ops.ALL_OPS) |*o| {
            if (o.in_compact) continue;
            if (self.read_only_policy and !o.safety.read_only) continue;
            if (domain_filter) |df| {
                if (!std.mem.eql(u8, o.domain, df)) continue;
            }
            try jw.beginObject();
            try jw.objectField("op");
            try jw.write(o.op_name);
            try jw.objectField("tool");
            try jw.write(o.mcp_tool);
            try jw.objectField("cli");
            try jw.write(o.cli_command);
            try jw.objectField("domain");
            try jw.write(o.domain);
            try jw.objectField("read_only");
            try jw.write(o.safety.read_only);
            try jw.objectField("summary");
            try jw.write(o.title);
            try jw.endObject();
        }
        try jw.endArray();
        try jw.endObject();
        return ports.writeTerminalEffectJson(arena, false, out.written());
    }

    fn execMetaSchema(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        self.phase = .finished;
        const target_name = getStr(args, "op") orelse "";
        const target = ops.findByOpOrTool(target_name) orelse {
            return self.emitError(arena, errors.make(
                .not_found,
                try std.fmt.allocPrint(arena, "Unknown operation: {s}", .{target_name}),
                "call lebop_catalog to list operations",
            ));
        };

        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("schema_version");
        try jw.write(version.SCHEMA_VERSION);
        try jw.objectField("op");
        try jw.write(target.op_name);
        try jw.objectField("tool");
        try jw.write(target.mcp_tool);
        try jw.objectField("cli");
        try jw.write(target.cli_command);
        try jw.objectField("description");
        try jw.write(target.description);
        try jw.objectField("inputSchema");
        try ops.writeInputSchemaJson(target, &jw);
        try jw.endObject();
        return ports.writeTerminalEffectJson(arena, false, out.written());
    }

    // --- teams.list ---

    fn startTeamsList(self: *Session, arena: std.mem.Allocator) ![]const u8 {
        const q =
            \\query ListTeams($first: Int!) {
            \\  teams(first: $first) {
            \\    nodes { id key name description }
            \\    pageInfo { hasNextPage endCursor }
            \\  }
            \\}
        ;
        return self.startGraphql(arena, q, "{\"first\":250}", true, .await_http);
    }

    fn finishTeamsList(self: *Session, arena: std.mem.Allocator, body: []const u8) ![]const u8 {
        self.phase = .finished;
        const parsed = try std.json.parseFromSlice(std.json.Value, arena, body, .{});
        const nodes = getNestedArray(parsed.value, &.{ "data", "teams", "nodes" }) orelse &.{};

        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("schema_version");
        try jw.write(version.SCHEMA_VERSION);
        try jw.objectField("teams");
        try jw.beginArray();
        for (nodes) |n| {
            if (n != .object) continue;
            const o = n.object;
            try jw.beginObject();
            try jw.objectField("key");
            try jw.write(getStr(o, "key") orelse "");
            try jw.objectField("name");
            try jw.write(getStr(o, "name") orelse "");
            try jw.objectField("id");
            try jw.write(getStr(o, "id") orelse "");
            try jw.objectField("description");
            if (getStr(o, "description")) |d| try jw.write(d) else try jw.write(null);
            try jw.endObject();
        }
        try jw.endArray();
        if (!self.actionable_next_only) {
            try jw.objectField("next");
            try jw.beginArray();
            if (self.surface == .mcp) {
                try jw.write("get_team");
                try jw.write("list_issues");
            } else {
                try jw.write("list --team <key>");
                try jw.write("show <id>");
            }
            try jw.endArray();
        }
        try self.telemetry.writeMetaJson(self.workspace, &jw);
        try jw.endObject();
        return ports.writeTerminalEffectJson(arena, false, out.written());
    }

    // --- issues.get (single + batched AXI #2 + --fields + --max-bytes) ---

    fn startIssuesGet(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        var ids: std.ArrayList([]const u8) = .empty;
        if (getStr(args, "identifier")) |id| {
            if (id.len > 0) try ids.append(arena, try normalizeId(arena, id));
        }
        if (args.get("identifiers")) |arr_v| {
            if (arr_v == .array) {
                for (arr_v.array.items) |elem| {
                    if (elem == .string and elem.string.len > 0) {
                        try ids.append(arena, try normalizeId(arena, elem.string));
                    }
                }
            }
        }
        if (ids.items.len == 0) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(
                .validation_error,
                "identifier (or identifiers[]) is required",
                "pass an issue identifier like LEB-1 or UUID",
            ));
        }
        for (ids.items) |id| {
            if (!graphql.isSafeIssueIdentifier(id)) {
                self.phase = .finished;
                return self.emitError(arena, errors.make(
                    .validation_error,
                    try std.fmt.allocPrint(arena, "invalid issue identifier: {s}", .{id}),
                    "expected TEAM-123 or UUID",
                ));
            }
        }

        const include_comments = getBool(args, "include_comments") orelse false;
        const include_relations = getBool(args, "include_relations") orelse (self.surface == .cli);

        var qb: std.Io.Writer.Allocating = .init(arena);
        try qb.writer.writeAll("query PullIssues {\n");
        for (ids.items, 0..) |id, i| {
            try qb.writer.print("  a{d}: issue(id: \"{s}\") {{ ...IssueFields", .{ i, id });
            if (include_comments) try qb.writer.writeAll(" ...CommentFields");
            if (include_relations) try qb.writer.writeAll(" ...RelationFields");
            try qb.writer.writeAll(" }\n");
        }
        try qb.writer.writeAll("}\n");
        try qb.writer.writeAll(ISSUE_FIELDS_FRAGMENT);
        if (include_comments) try qb.writer.writeAll(COMMENT_FIELDS_FRAGMENT);
        if (include_relations) try qb.writer.writeAll(RELATION_FIELDS_FRAGMENT);

        return self.startGraphql(arena, qb.written(), null, true, .await_http);
    }

    fn finishIssuesGet(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, body: []const u8) ![]const u8 {
        self.phase = .finished;
        const parsed = try std.json.parseFromSlice(std.json.Value, arena, body, .{});
        const data_val = if (parsed.value == .object) parsed.value.object.get("data") else null;
        if (data_val == null or data_val.? != .object) {
            return self.emitError(arena, errors.make(.network_error, "missing data object in Linear response", null));
        }
        const data_obj = data_val.?.object;

        const is_batch = args.get("identifiers") != null and args.get("identifier") == null;
        const full_content = getBool(args, "full_content") orelse false;
        const max_bytes: ?usize = if (getInt(args, "max_bytes")) |n| (if (n > 0) @intCast(n) else null) else null;
        const fields_csv = getStr(args, "fields");

        // Batch mode (AXI #2): emit compact uniform tabular array `issues: [...]`!
        if (is_batch) {
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("schema_version");
            try jw.write(version.SCHEMA_VERSION);
            try jw.objectField("issues");
            try jw.beginArray();
            var idx: usize = 0;
            var count: usize = 0;
            while (true) : (idx += 1) {
                const alias = try std.fmt.allocPrint(arena, "a{d}", .{idx});
                const node = data_obj.get(alias) orelse break;
                if (node != .object) continue;
                try writeProjectedIssueRow(node.object, fields_csv, full_content, max_bytes, &jw);
                count += 1;
            }
            try jw.endArray();
            try jw.objectField("count");
            try jw.write(count);
            try self.telemetry.writeMetaJson(self.workspace, &jw);
            try jw.endObject();
            return ports.writeTerminalEffectJson(arena, false, out.written());
        }

        // Single-issue mode (v0.1.1 parity + optional fields/max_bytes).
        const node = data_obj.get("a0") orelse {
            return self.emitError(arena, errors.make(.not_found, "issue not found", "verify the issue identifier/UUID exists"));
        };
        if (node != .object) {
            const req_id = getStr(args, "identifier") orelse "unknown";
            return self.emitError(arena, errors.make(
                .not_found,
                try std.fmt.allocPrint(arena, "not found: {s}", .{req_id}),
                "verify the issue identifier/UUID exists; run list_issues to discover issues",
            ));
        }

        const io = node.object;
        const ident = getStr(io, "identifier") orelse "";
        const desc_raw = getStr(io, "description") orelse "";
        const applied = content_size.applyPolicy(desc_raw, full_content, max_bytes);

        // Compute sha256 of full description for _server.description_hash parity.
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(desc_raw, &digest, .{});
        const desc_hash = std.fmt.bytesToHex(digest, .lower);

        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("schema_version");
        try jw.write(version.SCHEMA_VERSION);

        if (fields_csv != null) {
            try jw.objectField("issue");
            try writeProjectedIssueRow(io, fields_csv, full_content, max_bytes, &jw);
        } else {
            try jw.objectField("issue");
            try jw.beginObject();
            try jw.objectField("metadata");
            try writeIssueMetadataJson(io, &desc_hash, self.omit_nulls, &jw);
            try jw.objectField("description");
            try jw.write(applied.value);

            if (io.get("comments")) |cv| {
                if (cv == .object) {
                    if (cv.object.get("nodes")) |cn| {
                        if (cn == .array) {
                            try jw.objectField("comments");
                            try jw.beginArray();
                            for (cn.array.items) |c| {
                                if (c != .object) continue;
                                const co = c.object;
                                const cbody = getStr(co, "body") orelse "";
                                const cap = content_size.applyPolicy(cbody, full_content, max_bytes);
                                try jw.beginObject();
                                try jw.objectField("frontmatter");
                                try jw.beginObject();
                                try jw.objectField("id");
                                try jw.write(getStr(co, "id") orelse "");
                                try jw.objectField("author");
                                try jw.write(getNestedStr(c, &.{ "user", "email" }) orelse "unknown");
                                try jw.objectField("author_name");
                                try jw.write(getNestedStr(c, &.{ "user", "name" }) orelse "unknown");
                                try jw.objectField("created_at");
                                try jw.write(getStr(co, "createdAt") orelse "");
                                try jw.objectField("updated_at");
                                try jw.write(getStr(co, "updatedAt") orelse "");
                                try jw.endObject();
                                try jw.objectField("body");
                                try jw.write(cap.value);
                                try jw.endObject();
                            }
                            try jw.endArray();
                        }
                    }
                }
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
            try jw.objectField("next");
            try jw.beginArray();
            if (self.surface == .mcp) {
                try jw.write(try std.fmt.allocPrint(arena, "get_issue identifier={s} full_content=true", .{ident}));
                try jw.write("update_issue");
            } else {
                try jw.write(try std.fmt.allocPrint(arena, "show {s} --content-file ./content.md", .{ident}));
                try jw.write(try std.fmt.allocPrint(arena, "show {s} --full-content", .{ident}));
            }
            try jw.endArray();
        } else if (!self.actionable_next_only) {
            try jw.objectField("next");
            try jw.beginArray();
            if (self.surface == .mcp) {
                try jw.write("update_issue");
                try jw.write("list_comments");
            } else {
                try jw.write(try std.fmt.allocPrint(arena, "show {s} --comments", .{ident}));
                try jw.write(try std.fmt.allocPrint(arena, "set {s} --state …", .{ident}));
            }
            try jw.endArray();
        }
        try self.telemetry.writeMetaJson(self.workspace, &jw);
        try jw.endObject();
        return ports.writeTerminalEffectJson(arena, false, out.written());
    }

    // --- issues.list (single-trip GraphQL, no N+1) ---

    fn startIssuesList(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        const limit_raw = getInt(args, "limit") orelse 50;
        const first: i64 = if (limit_raw <= 0 or limit_raw > 250) 250 else limit_raw;
        const all_teams = getBool(args, "all_teams") orelse false;
        const team = getStr(args, "team");

        var vars_out: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vars_out.writer };
        try vw.beginObject();
        try vw.objectField("first");
        try vw.write(first);
        if (getStr(args, "cursor")) |cur| {
            try vw.objectField("after");
            try vw.write(cur);
        }
        if (getBool(args, "include_archived")) |ia| {
            try vw.objectField("includeArchived");
            try vw.write(ia);
        }

        // Build Linear IssueFilter object cleanly.
        try vw.objectField("filter");
        try vw.beginObject();
        if (!all_teams) {
            if (team) |t| {
                const upper = try toUpperAlloc(arena, t);
                try vw.objectField("team");
                try vw.beginObject();
                try vw.objectField("key");
                try vw.beginObject();
                try vw.objectField("eq");
                try vw.write(upper);
                try vw.endObject();
                try vw.endObject();
            }
        }
        if (getStr(args, "state")) |st| {
            try vw.objectField("state");
            try vw.beginObject();
            try vw.objectField("name");
            try vw.beginObject();
            try vw.objectField("eq");
            try vw.write(st);
            try vw.endObject();
            try vw.endObject();
        } else if (getStr(args, "state_type")) |stt| {
            try vw.objectField("state");
            try vw.beginObject();
            try vw.objectField("type");
            try vw.beginObject();
            try vw.objectField("eq");
            try vw.write(stt);
            try vw.endObject();
            try vw.endObject();
        }
        if (getStr(args, "project_id")) |pid| {
            try vw.objectField("project");
            try vw.beginObject();
            try vw.objectField("id");
            try vw.beginObject();
            try vw.objectField("eq");
            try vw.write(pid);
            try vw.endObject();
            try vw.endObject();
        } else if (getStr(args, "project")) |pname| {
            try vw.objectField("project");
            try vw.beginObject();
            try vw.objectField("name");
            try vw.beginObject();
            try vw.objectField("eq");
            try vw.write(pname);
            try vw.endObject();
            try vw.endObject();
        }
        if (getBool(args, "unassigned") orelse false) {
            try vw.objectField("assignee");
            try vw.beginObject();
            try vw.objectField("null");
            try vw.write(true);
            try vw.endObject();
        } else if (getStr(args, "assignee")) |who| {
            if (!std.mem.eql(u8, who, "*")) {
                try vw.objectField("assignee");
                try vw.beginObject();
                if (std.mem.findScalar(u8, who, '@') != null) {
                    try vw.objectField("email");
                } else {
                    try vw.objectField("name");
                }
                try vw.beginObject();
                try vw.objectField("eq");
                try vw.write(who);
                try vw.endObject();
                try vw.endObject();
            }
        }
        if (getInt(args, "priority")) |prio| {
            try vw.objectField("priority");
            try vw.beginObject();
            try vw.objectField("eq");
            try vw.write(prio);
            try vw.endObject();
        }
        if (getStr(args, "search")) |term| {
            try vw.objectField("searchableContent");
            try vw.beginObject();
            try vw.objectField("contains");
            try vw.write(term);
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
                try vw.objectField("in");
                try vw.write(lv);
                try vw.endObject();
                try vw.endObject();
                try vw.endObject();
            }
        }
        try vw.endObject(); // filter
        try vw.endObject(); // variables

        return self.startGraphql(arena, LIST_ISSUES_QUERY, vars_out.written(), true, .await_http);
    }

    fn finishIssuesList(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, body: []const u8) ![]const u8 {
        self.phase = .finished;
        const parsed = try std.json.parseFromSlice(std.json.Value, arena, body, .{});
        const nodes = getNestedArray(parsed.value, &.{ "data", "issues", "nodes" }) orelse &.{};
        const has_next = getNestedBool(parsed.value, &.{ "data", "issues", "pageInfo", "hasNextPage" }) orelse false;
        const end_cursor = getNestedStr(parsed.value, &.{ "data", "issues", "pageInfo", "endCursor" });

        const all_teams = getBool(args, "all_teams") orelse (getStr(args, "team") == null);
        const team_upper: ?[]const u8 = if (!all_teams)
            if (getStr(args, "team")) |t| try toUpperAlloc(arena, t) else null
        else
            null;
        const limit_val = getInt(args, "limit") orelse 50;
        const fields_csv = getStr(args, "fields");

        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("schema_version");
        try jw.write(version.SCHEMA_VERSION);
        try jw.objectField("scope");
        try jw.beginObject();
        try jw.objectField("type");
        try jw.write(if (team_upper != null) "team" else "all");
        try jw.objectField("team");
        if (team_upper) |tu| try jw.write(tu) else try jw.write(null);
        try jw.endObject();
        try jw.objectField("team");
        if (team_upper) |tu| try jw.write(tu) else try jw.write(null);
        try jw.objectField("all_teams");
        try jw.write(team_upper == null);
        try jw.objectField("count");
        try jw.write(nodes.len);
        try jw.objectField("limit");
        try jw.write(limit_val);
        try jw.objectField("has_more");
        try jw.write(has_next);
        try jw.objectField("next_cursor");
        if (has_next and end_cursor != null) try jw.write(end_cursor.?) else try jw.write(null);
        try jw.objectField("truncated");
        try jw.write(has_next);

        try jw.objectField("issues");
        try jw.beginArray();
        for (nodes) |n| {
            if (n != .object) continue;
            try writeProjectedIssueRow(n.object, fields_csv, false, null, &jw);
        }
        try jw.endArray();

        if (has_next and end_cursor != null) {
            try jw.objectField("next");
            try jw.beginArray();
            if (self.surface == .mcp) {
                try jw.write(try std.fmt.allocPrint(arena, "list_issues cursor={s}", .{end_cursor.?}));
            } else {
                try jw.write(try std.fmt.allocPrint(arena, "--cursor {s}", .{end_cursor.?}));
            }
            try jw.endArray();
        } else if (!self.actionable_next_only) {
            try jw.objectField("next");
            try jw.beginArray();
            if (self.surface == .mcp) {
                try jw.write("get_issue");
                try jw.write("list_issues fields=full");
            } else {
                try jw.write("show <id>");
                try jw.write("list --fields full");
            }
            try jw.endArray();
        }
        try self.telemetry.writeMetaJson(self.workspace, &jw);
        try jw.endObject();
        return ports.writeTerminalEffectJson(arena, false, out.written());
    }

    // --- issues.update (AXI #1 multi-field + AXI #3 description_patch + CAS + AXI #6 lint_fix) ---

    fn startIssuesUpdate(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        const raw_id = getStr(args, "identifier") orelse "";
        const norm_id = try normalizeId(arena, raw_id);
        if (!graphql.isSafeIssueIdentifier(norm_id)) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.validation_error, "invalid issue identifier", "expected TEAM-123 or UUID"));
        }

        const has_patch = args.get("description_patch") != null;
        const has_desc = args.get("description") != null;
        if (has_patch and has_desc) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(
                .validation_error,
                "cannot pass both `description` and `description_patch`",
                "use either full `description` or surgical `description_patch`",
            ));
        }

        const needs_preflight = has_patch or args.get("expected_updated_at") != null or !graphql.isUuid(norm_id);
        if (needs_preflight) {
            const q =
                \\query IssuePreflight($id: String!) {
                \\  issue(id: $id) { id identifier description updatedAt }
                \\}
            ;
            var vo: std.Io.Writer.Allocating = .init(arena);
            var vw: std.json.Stringify = .{ .writer = &vo.writer };
            try vw.beginObject();
            try vw.objectField("id");
            try vw.write(norm_id);
            try vw.endObject();
            return self.startGraphql(arena, q, vo.written(), true, .await_update_preflight);
        }

        self.resolved_issue_id = norm_id;
        return self.dispatchIssueUpdateMutation(arena, args, norm_id, getStr(args, "description"));
    }

    fn finishUpdatePreflight(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, body: []const u8) ![]const u8 {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena, body, .{});
        const issue_val = getNested(parsed.value, &.{ "data", "issue" });
        if (issue_val == null or issue_val.? != .object) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.not_found, "issue not found", "verify the issue identifier exists"));
        }
        const io = issue_val.?.object;
        const uuid = getStr(io, "id") orelse "";
        const remote_updated_at = getStr(io, "updatedAt") orelse "";
        self.resolved_issue_id = uuid;

        if (getStr(args, "expected_updated_at")) |expected| {
            if (!std.mem.eql(u8, expected, remote_updated_at)) {
                self.phase = .finished;
                return self.emitError(arena, errors.make(
                    .cas_error,
                    try std.fmt.allocPrint(arena, "stale issue: expected updatedAt={s}, remote has {s}", .{ expected, remote_updated_at }),
                    "re-fetch the issue before updating",
                ));
            }
        }

        var next_desc: ?[]const u8 = getStr(args, "description");
        if (args.get("description_patch")) |pv| {
            if (pv == .array) {
                var hunks: std.ArrayList(patch.PatchHunk) = .empty;
                for (pv.array.items) |elem| {
                    if (elem != .object) continue;
                    try hunks.append(arena, .{
                        .old = getStr(elem.object, "old") orelse "",
                        .new = getStr(elem.object, "new") orelse "",
                        .replace_all = getBool(elem.object, "replace_all") orelse false,
                    });
                }
                const current_desc = getStr(io, "description") orelse "";
                next_desc = patch.applyPatches(arena, current_desc, hunks.items) catch |perr| {
                    self.phase = .finished;
                    const msg = switch (perr) {
                        error.EmptyOldText => "description_patch hunk has empty `old` string",
                        error.TargetNotFound => "description_patch `old` text not found in current issue description",
                        error.AmbiguousTarget => "description_patch `old` text matched multiple locations; provide more context or set replace_all=true",
                        error.OutOfMemory => return error.OutOfMemory,
                    };
                    return self.emitError(arena, errors.make(.validation_error, msg, "fetch latest description and adjust patch context"));
                };
            }
        }

        return self.dispatchIssueUpdateMutation(arena, args, uuid, next_desc);
    }

    fn dispatchIssueUpdateMutation(
        self: *Session,
        arena: std.mem.Allocator,
        args: std.json.ObjectMap,
        uuid: []const u8,
        raw_desc: ?[]const u8,
    ) ![]const u8 {
        var final_desc = raw_desc;
        if (raw_desc) |d| {
            if (getBool(args, "lint_fix") orelse false) {
                const res = try lint.lintMarkdown(arena, d, true);
                if (res.fixed_text) |ft| final_desc = ft;
            }
        }

        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        try vw.beginObject();
        try vw.objectField("id");
        try vw.write(uuid);
        try vw.objectField("input");
        try vw.beginObject();
        var field_count: usize = 0;
        if (getStr(args, "title")) |v| {
            try vw.objectField("title");
            try vw.write(v);
            field_count += 1;
        }
        if (final_desc) |v| {
            try vw.objectField("description");
            try vw.write(v);
            field_count += 1;
        }
        if (getInt(args, "priority")) |v| {
            try vw.objectField("priority");
            try vw.write(v);
            field_count += 1;
        }
        if (getInt(args, "estimate")) |v| {
            try vw.objectField("estimate");
            try vw.write(v);
            field_count += 1;
        }
        if (getStr(args, "state_id")) |v| {
            try vw.objectField("stateId");
            try vw.write(v);
            field_count += 1;
        }
        if (getStr(args, "due_date")) |v| {
            try vw.objectField("dueDate");
            try vw.write(v);
            field_count += 1;
        }
        try vw.endObject();
        try vw.endObject();

        if (field_count == 0) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.validation_error, "no update fields provided", "pass at least one field such as title, description, description_patch, priority, estimate, state_id, or due_date"));
        }

        const q =
            \\mutation IssueUpdate($id: String!, $input: IssueUpdateInput!) {
            \\  issueUpdate(id: $id, input: $input) {
            \\    success
            \\    issue { id identifier title priority estimate url updatedAt state { id name type } }
            \\  }
            \\}
        ;
        // issueUpdate is value-level idempotent per lebop spec!
        return self.startGraphql(arena, q, vo.written(), true, .await_update_mutation);
    }

    fn finishIssuesUpdate(self: *Session, arena: std.mem.Allocator, body: []const u8) ![]const u8 {
        self.phase = .finished;
        const parsed = try std.json.parseFromSlice(std.json.Value, arena, body, .{});
        const upd = getNested(parsed.value, &.{ "data", "issueUpdate" }) orelse {
            return self.emitError(arena, errors.make(.network_error, "missing issueUpdate payload", null));
        };
        const issue_val = getNested(upd, &.{"issue"});
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("schema_version");
        try jw.write(version.SCHEMA_VERSION);
        try jw.objectField("success");
        try jw.write(getNestedBool(upd, &.{"success"}) orelse true);
        if (issue_val) |iv| {
            try jw.objectField("issue");
            try jw.write(iv);
        }
        try self.telemetry.writeMetaJson(self.workspace, &jw);
        try jw.endObject();
        return ports.writeTerminalEffectJson(arena, false, out.written());
    }

    // --- plan.validate (pure Sans-IO) ---

    fn execPlanValidate(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        self.phase = .finished;
        const files_v = args.get("files") orelse {
            return self.emitError(arena, errors.make(.invalid_arguments, "files array is required", null));
        };
        if (files_v != .array) {
            return self.emitError(arena, errors.make(.invalid_arguments, "files must be an array", null));
        }
        var vfiles: std.ArrayList(plan_mod.VirtualFile) = .empty;
        for (files_v.array.items) |elem| {
            if (elem != .object) continue;
            const name = getStr(elem.object, "name") orelse continue;
            const content = getStr(elem.object, "content") orelse "";
            try vfiles.append(arena, .{ .name = name, .content = content });
        }
        const res = try plan_mod.validatePlan(arena, vfiles.items);
        const json = try ops_workspace.formatPlanValidationJson(arena, res);
        return ports.writeTerminalEffectJson(arena, false, json);
    }

    // --- issues.create (team meta resolve -> non-retryable issueCreate) ---

    fn startIssuesCreate(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        const team = std.mem.trim(u8, getStr(args, "team") orelse "", " \t\r\n");
        const title = std.mem.trim(u8, getStr(args, "title") orelse "", " \t\r\n");
        if (team.len == 0 or title.len == 0) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.validation_error, "team and non-empty title are required", null));
        }
        const upper_team = try toUpperAlloc(arena, team);
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        try vw.beginObject();
        try vw.objectField("key");
        try vw.write(upper_team);
        try vw.endObject();
        return self.startGraphql(arena, ops_projects.RESOLVE_TEAM_BY_KEY_QUERY, vo.written(), true, .await_create_team_meta);
    }

    fn finishCreateTeamMeta(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, body: []const u8) ![]const u8 {
        const built = try ops_projects.buildCreateIssueVariables(arena, args, body);
        if (built.err) |e| {
            self.phase = .finished;
            return self.emitError(arena, e);
        }
        // issueCreate MUST NOT be retried (not idempotent: would create duplicates on lost response).
        return self.startGraphql(arena, ops_projects.CREATE_ISSUE_MUTATION, built.vars_json, false, .await_create_mutation);
    }

    fn finishIssuesCreate(self: *Session, arena: std.mem.Allocator, body: []const u8) ![]const u8 {
        self.phase = .finished;
        const formatted = try ops_projects.formatCreateIssue(
            arena,
            body,
            self.surface == .mcp,
            self.actionable_next_only,
            self.telemetry,
            self.workspace,
        );
        return ports.writeTerminalEffectJson(arena, formatted.is_error, formatted.json);
    }

    // --- issues.archive (confirm=true required; resolve UUID -> non-retryable issueArchive) ---

    fn startIssuesArchive(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        if (!(getBool(args, "confirm") orelse false)) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(
                .validation_error,
                "archiving an issue requires confirm=true",
                "pass --yes / confirm: true to confirm archiving",
            ));
        }
        const norm_id = try normalizeId(arena, getStr(args, "identifier") orelse "");
        if (!graphql.isSafeIssueIdentifier(norm_id)) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.validation_error, "invalid issue identifier", "expected TEAM-123 or UUID"));
        }
        self.resolved_issue_ident = norm_id;
        if (graphql.isUuid(norm_id)) {
            self.resolved_issue_id = norm_id;
            return self.dispatchIssueArchive(arena, norm_id);
        }
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        try vw.beginObject();
        try vw.objectField("id");
        try vw.write(norm_id);
        try vw.endObject();
        return self.startGraphql(arena, ops_social.RESOLVE_ISSUE_ID_QUERY, vo.written(), true, .await_archive_resolve);
    }

    fn finishArchiveResolve(self: *Session, arena: std.mem.Allocator, body: []const u8) ![]const u8 {
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
        const iss = getNested(parsed, &.{ "data", "issue" });
        if (iss == null or iss.? != .object) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.not_found, "issue not found", "verify the issue identifier exists"));
        }
        const uuid = getStr(iss.?.object, "id") orelse "";
        self.resolved_issue_id = uuid;
        if (getStr(iss.?.object, "identifier")) |ident| self.resolved_issue_ident = ident;
        return self.dispatchIssueArchive(arena, uuid);
    }

    fn dispatchIssueArchive(self: *Session, arena: std.mem.Allocator, uuid: []const u8) ![]const u8 {
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        try vw.beginObject();
        try vw.objectField("id");
        try vw.write(uuid);
        try vw.endObject();
        return self.startGraphql(arena, ops_projects.ARCHIVE_ISSUE_MUTATION, vo.written(), false, .await_archive_mutation);
    }

    fn finishIssuesArchive(self: *Session, arena: std.mem.Allocator, body: []const u8) ![]const u8 {
        self.phase = .finished;
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
        const ok = getNestedBool(parsed, &.{ "data", "issueArchive", "success" }) orelse false;
        if (!ok) {
            return self.emitError(arena, errors.make(.validation_error, "Linear failed to archive issue", null));
        }
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("schema_version");
        try jw.write(version.SCHEMA_VERSION);
        try jw.objectField("archived");
        try jw.write(true);
        try jw.objectField("identifier");
        try jw.write(self.resolved_issue_ident orelse "");
        try jw.objectField("id");
        try jw.write(self.resolved_issue_id orelse "");
        try self.telemetry.writeMetaJson(self.workspace, &jw);
        try jw.endObject();
        return ports.writeTerminalEffectJson(arena, false, out.written());
    }

    // --- comments.list & comments.add ---

    fn startCommentsList(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        const norm_id = try normalizeId(arena, getStr(args, "identifier") orelse "");
        if (!graphql.isSafeIssueIdentifier(norm_id)) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.validation_error, "invalid issue identifier", "expected TEAM-123 or UUID"));
        }
        self.resolved_issue_ident = norm_id;
        const limit = getInt(args, "limit") orelse 50;
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        try vw.beginObject();
        try vw.objectField("id");
        try vw.write(norm_id);
        try vw.objectField("first");
        try vw.write(@max(@as(i64, 1), @min(limit, 250)));
        if (getStr(args, "cursor")) |cur| {
            try vw.objectField("after");
            try vw.write(cur);
        }
        try vw.endObject();
        return self.startGraphql(arena, ops_social.LIST_COMMENTS_QUERY, vo.written(), true, .await_http);
    }

    fn finishCommentsList(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, body: []const u8) ![]const u8 {
        self.phase = .finished;
        const req_id = self.resolved_issue_ident orelse (getStr(args, "identifier") orelse "");
        const formatted = try ops_social.formatCommentsList(
            arena,
            body,
            req_id,
            self.surface == .mcp,
            self.actionable_next_only,
            self.telemetry,
            self.workspace,
        );
        return ports.writeTerminalEffectJson(arena, formatted.is_error, formatted.json);
    }

    fn startCommentsAdd(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        const norm_id = try normalizeId(arena, getStr(args, "identifier") orelse "");
        if (!graphql.isSafeIssueIdentifier(norm_id)) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.validation_error, "invalid issue identifier", "expected TEAM-123 or UUID"));
        }
        const raw_body = std.mem.trim(u8, getStr(args, "body") orelse "", " \t\r\n");
        if (raw_body.len == 0) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.validation_error, "comment body cannot be empty", null));
        }
        self.resolved_issue_ident = norm_id;
        if (graphql.isUuid(norm_id)) {
            self.resolved_issue_id = norm_id;
            return self.dispatchCreateComment(arena, args, norm_id);
        }
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        try vw.beginObject();
        try vw.objectField("id");
        try vw.write(norm_id);
        try vw.endObject();
        return self.startGraphql(arena, ops_social.RESOLVE_ISSUE_ID_QUERY, vo.written(), true, .await_comment_resolve);
    }

    fn finishCommentResolve(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, body: []const u8) ![]const u8 {
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
        const iss = getNested(parsed, &.{ "data", "issue" });
        if (iss == null or iss.? != .object) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.not_found, "issue not found", "verify the issue identifier exists"));
        }
        const uuid = getStr(iss.?.object, "id") orelse "";
        self.resolved_issue_id = uuid;
        if (getStr(iss.?.object, "identifier")) |ident| self.resolved_issue_ident = ident;
        return self.dispatchCreateComment(arena, args, uuid);
    }

    fn dispatchCreateComment(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, uuid: []const u8) ![]const u8 {
        var final_body = getStr(args, "body") orelse "";
        if (getBool(args, "lint_fix") orelse false) {
            const res = try lint.lintMarkdown(arena, final_body, true);
            if (res.fixed_text) |ft| final_body = ft;
        }
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        try vw.beginObject();
        try vw.objectField("input");
        try vw.beginObject();
        try vw.objectField("issueId");
        try vw.write(uuid);
        try vw.objectField("body");
        try vw.write(final_body);
        if (getStr(args, "parent_id")) |pid| {
            try vw.objectField("parentId");
            try vw.write(pid);
        }
        try vw.endObject();
        try vw.endObject();
        // commentCreate MUST NOT be retried (would post duplicate comments).
        return self.startGraphql(arena, ops_social.CREATE_COMMENT_MUTATION, vo.written(), false, .await_comment_mutation);
    }

    fn finishCommentsAdd(self: *Session, arena: std.mem.Allocator, body: []const u8) ![]const u8 {
        self.phase = .finished;
        const formatted = try ops_social.formatCommentAdd(
            arena,
            body,
            self.resolved_issue_ident orelse "",
            self.surface == .mcp,
            self.actionable_next_only,
            self.telemetry,
            self.workspace,
        );
        return ports.writeTerminalEffectJson(arena, formatted.is_error, formatted.json);
    }

    // --- projects.list & projects.get ---

    fn startProjectsList(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        const all_teams = getBool(args, "all_teams") orelse false;
        const team = getStr(args, "team");
        const is_team_scoped = !all_teams and team != null and team.?.len > 0;
        const limit = getInt(args, "limit") orelse 50;

        self.projects_team_scoped = is_team_scoped;
        self.projects_team_label = if (is_team_scoped) try toUpperAlloc(arena, team.?) else "all";

        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        try vw.beginObject();
        if (is_team_scoped) {
            try vw.objectField("key");
            try vw.write(self.projects_team_label);
        }
        try vw.objectField("first");
        try vw.write(@max(@as(i64, 1), @min(limit, 250)));
        if (getStr(args, "cursor")) |cur| {
            try vw.objectField("after");
            try vw.write(cur);
        }
        if (getBool(args, "include_archived")) |ia| {
            try vw.objectField("includeArchived");
            try vw.write(ia);
        }
        try vw.objectField("filter");
        try vw.beginObject();
        if (getStr(args, "state")) |st| {
            try vw.objectField("state");
            try vw.beginObject();
            try vw.objectField("eq");
            try vw.write(st);
            try vw.endObject();
        }
        try vw.endObject();
        try vw.endObject();

        const query = if (is_team_scoped) ops_projects.LIST_PROJECTS_TEAM_QUERY else ops_projects.LIST_PROJECTS_ALL_QUERY;
        return self.startGraphql(arena, query, vo.written(), true, .await_http);
    }

    fn finishProjectsList(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, body: []const u8) ![]const u8 {
        self.phase = .finished;
        const limit = getInt(args, "limit") orelse 50;
        const formatted = try ops_projects.formatProjectsList(
            arena,
            body,
            self.projects_team_label,
            self.projects_team_scoped,
            limit,
            self.surface == .mcp,
            self.actionable_next_only,
            self.telemetry,
            self.workspace,
        );
        return ports.writeTerminalEffectJson(arena, formatted.is_error, formatted.json);
    }

    fn startProjectsGet(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        const id = std.mem.trim(u8, getStr(args, "id") orelse "", " \t\r\n");
        if (id.len == 0) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.validation_error, "project id is required", "run list_projects to find project UUIDs"));
        }
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        try vw.beginObject();
        try vw.objectField("id");
        try vw.write(id);
        try vw.endObject();
        return self.startGraphql(arena, ops_projects.GET_PROJECT_QUERY, vo.written(), true, .await_http);
    }

    fn finishProjectsGet(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, body: []const u8) ![]const u8 {
        self.phase = .finished;
        const full_content = getBool(args, "full_content") orelse false;
        const max_bytes: ?usize = if (getInt(args, "max_bytes")) |n| (if (n > 0) @intCast(n) else null) else null;
        const formatted = try ops_projects.formatProjectGet(
            arena,
            body,
            getStr(args, "id") orelse "",
            full_content,
            max_bytes,
            self.surface == .mcp,
            self.actionable_next_only,
            self.telemetry,
            self.workspace,
        );
        return ports.writeTerminalEffectJson(arena, formatted.is_error, formatted.json);
    }

    // --- search.linear (primary searchIssues + automatic fallback to searchableContent) ---

    fn startSearchLinear(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        const q = std.mem.trim(u8, getStr(args, "query") orelse "", " \t\r\n");
        if (q.len == 0) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.validation_error, "search query cannot be empty", null));
        }
        // When team is explicitly scoped, use filter query directly to honor team scoping accurately.
        if (getStr(args, "team")) |t| {
            if (t.len > 0) return self.startSearchFallback(arena, args);
        }
        const limit = getInt(args, "limit") orelse 20;
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        try vw.beginObject();
        try vw.objectField("term");
        try vw.write(q);
        try vw.objectField("first");
        try vw.write(@max(@as(i64, 1), @min(limit, 100)));
        try vw.endObject();
        return self.startGraphql(arena, ops_social.SEARCH_ISSUES_PRIMARY_QUERY, vo.written(), true, .await_search_primary);
    }

    fn startSearchFallback(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        const q = std.mem.trim(u8, getStr(args, "query") orelse "", " \t\r\n");
        const limit = getInt(args, "limit") orelse 20;
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        try vw.beginObject();
        try vw.objectField("first");
        try vw.write(@max(@as(i64, 1), @min(limit, 100)));
        try vw.objectField("filter");
        try vw.beginObject();
        try vw.objectField("searchableContent");
        try vw.beginObject();
        try vw.objectField("contains");
        try vw.write(q);
        try vw.endObject();
        if (getStr(args, "team")) |t| {
            if (t.len > 0) {
                try vw.objectField("team");
                try vw.beginObject();
                try vw.objectField("key");
                try vw.beginObject();
                try vw.objectField("eq");
                try vw.write(try toUpperAlloc(arena, t));
                try vw.endObject();
                try vw.endObject();
            }
        }
        try vw.endObject();
        try vw.endObject();
        return self.startGraphql(arena, ops_social.SEARCH_ISSUES_FALLBACK_QUERY, vo.written(), true, .await_search_fallback);
    }

    fn finishSearchLinear(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, body: []const u8, from_fallback: bool) ![]const u8 {
        self.phase = .finished;
        const json = try ops_social.formatSearchResult(
            arena,
            body,
            getStr(args, "query") orelse "",
            from_fallback,
            self.surface == .mcp,
            self.actionable_next_only,
            self.telemetry,
            self.workspace,
        );
        return ports.writeTerminalEffectJson(arena, false, json);
    }

    // --- history.list ---

    fn startHistoryList(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        const norm_id = try normalizeId(arena, getStr(args, "identifier") orelse "");
        if (!graphql.isSafeIssueIdentifier(norm_id)) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.validation_error, "invalid issue identifier", "expected TEAM-123 or UUID"));
        }
        self.resolved_issue_ident = norm_id;
        const limit = getInt(args, "limit") orelse 50;
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        try vw.beginObject();
        try vw.objectField("id");
        try vw.write(norm_id);
        try vw.objectField("first");
        try vw.write(@max(@as(i64, 1), @min(limit, 250)));
        if (getStr(args, "cursor")) |cur| {
            try vw.objectField("after");
            try vw.write(cur);
        }
        try vw.endObject();
        return self.startGraphql(arena, ops_social.ISSUE_HISTORY_QUERY, vo.written(), true, .await_http);
    }

    fn finishHistoryList(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, body: []const u8) ![]const u8 {
        self.phase = .finished;
        const formatted = try ops_social.formatIssueHistory(
            arena,
            body,
            self.resolved_issue_ident orelse (getStr(args, "identifier") orelse ""),
            getStr(args, "since"),
            self.surface == .mcp,
            self.actionable_next_only,
            self.telemetry,
            self.workspace,
        );
        return ports.writeTerminalEffectJson(arena, formatted.is_error, formatted.json);
    }

    // --- workspace.explore & workspace.fetch ---

    fn startWorkspaceExplore(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        const norm = try ops_workspace.normalizeWorkspacePath(arena, getStr(args, "path"));
        const target = ops_workspace.classifyExplorePath(norm);
        self.explore_norm_path = norm;
        self.explore_target = target;

        if (target == .root) {
            self.phase = .finished;
            const json = try ops_workspace.buildExploreRootEnvelope(arena, self.surface == .mcp);
            return ports.writeTerminalEffectJson(arena, false, json);
        }

        const limit = getInt(args, "limit") orelse 50;
        const built = try ops_workspace.buildExploreQuery(
            arena,
            target,
            getStr(args, "team"),
            getStr(args, "query"),
            limit,
            getStr(args, "cursor"),
        );
        return self.startGraphql(arena, built.query, built.vars_json, true, .await_workspace_explore);
    }

    fn finishWorkspaceExplore(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, body: []const u8) ![]const u8 {
        self.phase = .finished;
        const limit = getInt(args, "limit") orelse 50;
        const json = try ops_workspace.formatExploreResponse(
            arena,
            self.explore_norm_path orelse "/",
            self.explore_target,
            body,
            getStr(args, "team"),
            getStr(args, "query"),
            limit,
            self.telemetry,
            self.workspace,
        );
        return ports.writeTerminalEffectJson(arena, false, json);
    }

    fn startWorkspaceFetch(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        const norm = try ops_workspace.normalizeWorkspacePath(arena, getStr(args, "path"));
        self.fetch_norm_path = norm;

        if (std.mem.startsWith(u8, norm, "/issues/")) {
            const id_raw = norm["/issues/".len..];
            const id = try normalizeId(arena, id_raw);
            if (!graphql.isSafeIssueIdentifier(id)) {
                self.phase = .finished;
                return self.emitError(arena, errors.make(.validation_error, "invalid issue path identifier", "expected /issues/TEAM-123 or /issues/<uuid>"));
            }
            self.fetch_kind = .issue;
            self.fetch_item_id = id;
            const q = try std.fmt.allocPrint(
                arena,
                "query FetchIssue {{ item: issue(id: \"{s}\") {{ ...IssueFields ...CommentFields ...RelationFields }} }}\n{s}{s}{s}",
                .{ id, ISSUE_FIELDS_FRAGMENT, COMMENT_FIELDS_FRAGMENT, RELATION_FIELDS_FRAGMENT },
            );
            return self.startGraphql(arena, q, null, true, .await_workspace_fetch);
        }
        if (std.mem.startsWith(u8, norm, "/projects/")) {
            const id = std.mem.trim(u8, norm["/projects/".len..], "/ \t");
            if (id.len == 0) {
                self.phase = .finished;
                return self.emitError(arena, errors.make(.validation_error, "missing project id in path", "use explore_linear_workspace path=/projects to find ids"));
            }
            self.fetch_kind = .project;
            self.fetch_item_id = id;
            var vo: std.Io.Writer.Allocating = .init(arena);
            var vw: std.json.Stringify = .{ .writer = &vo.writer };
            try vw.beginObject();
            try vw.objectField("id");
            try vw.write(id);
            try vw.endObject();
            return self.startGraphql(arena, ops_projects.GET_PROJECT_QUERY, vo.written(), true, .await_workspace_fetch);
        }
        if (std.mem.startsWith(u8, norm, "/documents/")) {
            const id = std.mem.trim(u8, norm["/documents/".len..], "/ \t");
            if (id.len == 0) {
                self.phase = .finished;
                return self.emitError(arena, errors.make(.validation_error, "missing document id in path", "use explore_linear_workspace path=/documents to find ids"));
            }
            self.fetch_kind = .document;
            self.fetch_item_id = id;
            const q = "query FetchDoc($id: String!) { document(id: $id) { id title content url updatedAt project { id name } creator { name email } } }";
            var vo: std.Io.Writer.Allocating = .init(arena);
            var vw: std.json.Stringify = .{ .writer = &vo.writer };
            try vw.beginObject();
            try vw.objectField("id");
            try vw.write(id);
            try vw.endObject();
            return self.startGraphql(arena, q, vo.written(), true, .await_workspace_fetch);
        }

        self.phase = .finished;
        return self.emitError(arena, errors.make(
            .validation_error,
            try std.fmt.allocPrint(arena, "path `{s}` is not a fetchable item", .{norm}),
            "call explore_linear_workspace first to discover fetchable /issues/<id>, /projects/<id>, or /documents/<id> paths",
        ));
    }

    fn finishWorkspaceFetch(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, body: []const u8) ![]const u8 {
        self.phase = .finished;
        const full_content = getBool(args, "full_content") orelse false;
        const max_bytes: ?usize = if (getInt(args, "max_bytes")) |n| (if (n > 0) @intCast(n) else null) else null;
        const path = self.fetch_norm_path orelse "/";

        if (self.fetch_kind == .project) {
            const formatted = try ops_projects.formatProjectGet(
                arena,
                body,
                self.fetch_item_id orelse "",
                full_content,
                max_bytes,
                self.surface == .mcp,
                self.actionable_next_only,
                self.telemetry,
                self.workspace,
            );
            return ports.writeTerminalEffectJson(arena, formatted.is_error, formatted.json);
        }

        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
        if (self.fetch_kind == .document) {
            const doc = getNested(parsed, &.{ "data", "document" });
            if (doc == null or doc.? != .object) {
                return self.emitError(arena, errors.make(.not_found, "document not found", "verify the document UUID"));
            }
            const o = doc.?.object;
            const raw_c = getStr(o, "content") orelse "";
            const applied = content_size.applyPolicy(raw_c, full_content, max_bytes);

            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("schema_version");
            try jw.write(version.SCHEMA_VERSION);
            try jw.objectField("path");
            try jw.write(path);
            try jw.objectField("kind");
            try jw.write("document");
            try jw.objectField("document");
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(getStr(o, "id") orelse "");
            try jw.objectField("title");
            try jw.write(getStr(o, "title") orelse "");
            try jw.objectField("url");
            try jw.write(getStr(o, "url") orelse "");
            try jw.objectField("updated_at");
            try jw.write(getStr(o, "updatedAt") orelse "");
            try jw.objectField("content");
            try jw.write(applied.value);
            try jw.endObject();
            try jw.objectField("content");
            try writeContentMetaJson(applied, &jw);
            try self.telemetry.writeMetaJson(self.workspace, &jw);
            try jw.endObject();
            return ports.writeTerminalEffectJson(arena, false, out.written());
        }

        // .issue
        const item = getNested(parsed, &.{ "data", "item" });
        if (item == null or item.? != .object) {
            return self.emitError(arena, errors.make(.not_found, try std.fmt.allocPrint(arena, "not found: {s}", .{path}), null));
        }
        const io = item.?.object;
        const ident = getStr(io, "identifier") orelse "";
        const desc_raw = getStr(io, "description") orelse "";
        const applied = content_size.applyPolicy(desc_raw, full_content, max_bytes);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(desc_raw, &digest, .{});
        const desc_hash = std.fmt.bytesToHex(digest, .lower);

        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("schema_version");
        try jw.write(version.SCHEMA_VERSION);
        try jw.objectField("path");
        try jw.write(path);
        try jw.objectField("kind");
        try jw.write("issue");
        try jw.objectField("identifier");
        try jw.write(ident);
        try jw.objectField("issue");
        try jw.beginObject();
        try jw.objectField("metadata");
        try writeIssueMetadataJson(io, &desc_hash, self.omit_nulls, &jw);
        try jw.objectField("description");
        try jw.write(applied.value);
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
        try jw.endObject();
        return ports.writeTerminalEffectJson(arena, false, out.written());
    }

    // --- pull.issues (range expansion + batched full hydration) ---

    fn startPullIssues(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        const arr_v = args.get("identifiers") orelse {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.validation_error, "identifiers array is required", null));
        };
        if (arr_v != .array or arr_v.array.items.len == 0) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.validation_error, "at least one issue identifier is required", null));
        }
        var raw_ids: std.ArrayList([]const u8) = .empty;
        for (arr_v.array.items) |elem| {
            if (elem == .string and elem.string.len > 0) try raw_ids.append(arena, elem.string);
        }
        const expanded = try ops_workspace.expandIdentifierRanges(arena, raw_ids.items);
        if (expanded.len == 0 or expanded.len > 50) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.validation_error, "pull_issues accepts between 1 and 50 expanded identifiers per batch", null));
        }
        for (expanded) |id| {
            if (!graphql.isSafeIssueIdentifier(id)) {
                self.phase = .finished;
                return self.emitError(arena, errors.make(.validation_error, try std.fmt.allocPrint(arena, "invalid issue identifier: {s}", .{id}), "expected TEAM-123 or UUID"));
            }
        }
        self.pull_ids = expanded;

        const include_comments = getBool(args, "include_comments") orelse true;
        const include_relations = getBool(args, "include_relations") orelse true;
        var qb: std.Io.Writer.Allocating = .init(arena);
        try qb.writer.writeAll("query PullIssuesBatch {\n");
        for (expanded, 0..) |id, i| {
            try qb.writer.print("  a{d}: issue(id: \"{s}\") {{ ...IssueFields", .{ i, id });
            if (include_comments) try qb.writer.writeAll(" ...CommentFields");
            if (include_relations) try qb.writer.writeAll(" ...RelationFields");
            try qb.writer.writeAll(" }\n");
        }
        try qb.writer.writeAll("}\n");
        try qb.writer.writeAll(ISSUE_FIELDS_FRAGMENT);
        if (include_comments) try qb.writer.writeAll(COMMENT_FIELDS_FRAGMENT);
        if (include_relations) try qb.writer.writeAll(RELATION_FIELDS_FRAGMENT);
        return self.startGraphql(arena, qb.written(), null, true, .await_pull_issues);
    }

    fn finishPullIssues(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, body: []const u8) ![]const u8 {
        self.phase = .finished;
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
        const data_val = if (parsed == .object) parsed.object.get("data") else null;
        if (data_val == null or data_val.? != .object) {
            return self.emitError(arena, errors.make(.network_error, "missing data object in Linear response", null));
        }
        const data_obj = data_val.?.object;
        const full_content = getBool(args, "full_content") orelse true;
        const max_bytes: ?usize = if (getInt(args, "max_bytes")) |n| (if (n > 0) @intCast(n) else null) else null;

        var missing: std.ArrayList([]const u8) = .empty;
        var hydrated_count: usize = 0;

        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("schema_version");
        try jw.write(version.SCHEMA_VERSION);
        try jw.objectField("issues");
        try jw.beginArray();
        for (self.pull_ids, 0..) |req_id, idx| {
            const alias = try std.fmt.allocPrint(arena, "a{d}", .{idx});
            const node = data_obj.get(alias);
            if (node == null or node.? != .object) {
                try missing.append(arena, req_id);
                continue;
            }
            const io = node.?.object;
            const desc_raw = getStr(io, "description") orelse "";
            const applied = content_size.applyPolicy(desc_raw, full_content, max_bytes);
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(desc_raw, &digest, .{});
            const desc_hash = std.fmt.bytesToHex(digest, .lower);

            try jw.beginObject();
            try jw.objectField("metadata");
            try writeIssueMetadataJson(io, &desc_hash, self.omit_nulls, &jw);
            try jw.objectField("description");
            try jw.write(applied.value);
            if (io.get("comments")) |cv| {
                if (cv == .object) {
                    if (cv.object.get("nodes")) |cn| {
                        if (cn == .array) {
                            try jw.objectField("comments");
                            try jw.write(cn);
                        }
                    }
                }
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
        try jw.objectField("count");
        try jw.write(hydrated_count);
        try jw.objectField("missing");
        try jw.beginArray();
        for (missing.items) |m| try jw.write(m);
        try jw.endArray();
        try jw.objectField("hydration");
        try jw.beginObject();
        try jw.objectField("requested_count");
        try jw.write(self.pull_ids.len);
        try jw.objectField("hydrated_count");
        try jw.write(hydrated_count);
        try jw.objectField("missing_count");
        try jw.write(missing.items.len);
        try jw.endObject();
        try self.telemetry.writeMetaJson(self.workspace, &jw);
        try jw.endObject();
        return ports.writeTerminalEffectJson(arena, false, out.written());
    }

    // --- cache.status (CAS comparison against live Linear updatedAt) ---

    fn startCacheStatus(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        const cached_v = args.get("cached_issues");
        if (cached_v == null or cached_v.? != .array or cached_v.?.array.items.len == 0) {
            self.phase = .finished;
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("schema_version");
            try jw.write(version.SCHEMA_VERSION);
            try jw.objectField("tracked");
            try jw.write(@as(usize, 0));
            try jw.objectField("modified");
            try jw.beginArray();
            try jw.endArray();
            try jw.objectField("stale");
            try jw.beginArray();
            try jw.endArray();
            try jw.objectField("remote_conflicts");
            try jw.beginArray();
            try jw.endArray();
            try jw.objectField("clean");
            try jw.beginArray();
            try jw.endArray();
            try jw.endObject();
            return ports.writeTerminalEffectJson(arena, false, out.written());
        }

        const items = cached_v.?.array.items;
        const cap = @min(items.len, 50);
        var ids: std.ArrayList([]const u8) = .empty;
        for (items[0..cap]) |elem| {
            if (elem != .object) continue;
            const raw = getStr(elem.object, "identifier") orelse continue;
            const norm = try normalizeId(arena, raw);
            if (graphql.isSafeIssueIdentifier(norm)) try ids.append(arena, norm);
        }
        if (ids.items.len == 0) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.validation_error, "no valid identifiers in cached_issues", null));
        }
        self.pull_ids = ids.items;

        var qb: std.Io.Writer.Allocating = .init(arena);
        try qb.writer.writeAll("query CasFetch {\n");
        for (ids.items, 0..) |id, i| {
            try qb.writer.print("  a{d}: issue(id: \"{s}\") {{ id identifier updatedAt title state {{ name }} }}\n", .{ i, id });
        }
        try qb.writer.writeAll("}\n");
        return self.startGraphql(arena, qb.written(), null, true, .await_cache_status);
    }

    fn finishCacheStatus(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, body: []const u8) ![]const u8 {
        self.phase = .finished;
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
        const data_obj = if (parsed == .object and parsed.object.get("data") != null and parsed.object.get("data").? == .object)
            parsed.object.get("data").?.object
        else
            return self.emitError(arena, errors.make(.network_error, "missing data object in CAS fetch", null));

        const items = args.get("cached_issues").?.array.items;
        var modified: std.ArrayList([]const u8) = .empty;
        var stale: std.ArrayList([]const u8) = .empty;
        var conflicts: std.ArrayList([]const u8) = .empty;
        var clean: std.ArrayList([]const u8) = .empty;

        var alias_idx: usize = 0;
        for (items[0..@min(items.len, 50)]) |elem| {
            if (elem != .object) continue;
            const raw = getStr(elem.object, "identifier") orelse continue;
            const norm = try normalizeId(arena, raw);
            if (!graphql.isSafeIssueIdentifier(norm)) continue;

            const alias = try std.fmt.allocPrint(arena, "a{d}", .{alias_idx});
            alias_idx += 1;

            const local_updated = getStr(elem.object, "updated_at") orelse "";
            const local_mod = getBool(elem.object, "local_modified") orelse false;

            const node = data_obj.get(alias);
            const remote_updated = if (node != null and node.? == .object) (getStr(node.?.object, "updatedAt") orelse "") else "";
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
        try jw.beginObject();
        try jw.objectField("schema_version");
        try jw.write(version.SCHEMA_VERSION);
        try jw.objectField("tracked");
        try jw.write(alias_idx);
        try jw.objectField("modified");
        try writeStrArray(modified.items, &jw);
        try jw.objectField("stale");
        try writeStrArray(stale.items, &jw);
        try jw.objectField("remote_conflicts");
        try writeStrArray(conflicts.items, &jw);
        try jw.objectField("clean");
        try writeStrArray(clean.items, &jw);
        try self.telemetry.writeMetaJson(self.workspace, &jw);
        try jw.endObject();
        return ports.writeTerminalEffectJson(arena, false, out.written());
    }

    // --- publish.review & publish.apply (Myers diff + CAS + SHA-256 content_hash guard) ---

    fn startPublishReview(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        var preflight_ids: std.ArrayList([]const u8) = .empty;
        if (args.get("changes")) |cv| {
            if (cv == .array) {
                for (cv.array.items) |elem| {
                    if (elem != .object) continue;
                    if (getStr(elem.object, "identifier")) |raw_id| {
                        const norm = try normalizeId(arena, raw_id);
                        if (graphql.isSafeIssueIdentifier(norm)) {
                            var dup = false;
                            for (preflight_ids.items) |existing| {
                                if (std.mem.eql(u8, existing, norm)) {
                                    dup = true;
                                    break;
                                }
                            }
                            if (!dup and preflight_ids.items.len < 50) {
                                try preflight_ids.append(arena, norm);
                            }
                        }
                    }
                }
            }
        }
        self.pull_ids = preflight_ids.items;

        if (preflight_ids.items.len > 0) {
            var qb: std.Io.Writer.Allocating = .init(arena);
            try qb.writer.writeAll("query PublishPreflight {\n");
            for (preflight_ids.items, 0..) |id, i| {
                try qb.writer.print("  a{d}: issue(id: \"{s}\") {{ id identifier title description updatedAt state {{ name }} }}\n", .{ i, id });
            }
            try qb.writer.writeAll("}\n");
            return self.startGraphql(arena, qb.written(), null, true, .await_publish_review_preflight);
        }

        return self.finishPublishReview(arena, args, null);
    }

    fn finishPublishReview(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, preflight_body: ?[]const u8) ![]const u8 {
        self.phase = .finished;
        var remote_map = std.StringHashMapUnmanaged(std.json.ObjectMap){};
        if (preflight_body) |body| {
            const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
            if (parsed == .object) {
                if (parsed.object.get("data")) |dv| {
                    if (dv == .object) {
                        for (self.pull_ids, 0..) |id, i| {
                            const alias = try std.fmt.allocPrint(arena, "a{d}", .{i});
                            if (dv.object.get(alias)) |node| {
                                if (node == .object) try remote_map.put(arena, id, node.object);
                            }
                        }
                    }
                }
            }
        }

        var plan_valid = true;
        var plan_res_opt: ?plan_mod.PlanValidation = null;
        if (args.get("plan_files")) |pfv| {
            if (pfv == .array and pfv.array.items.len > 0) {
                var vfiles: std.ArrayList(plan_mod.VirtualFile) = .empty;
                for (pfv.array.items) |elem| {
                    if (elem != .object) continue;
                    const name = getStr(elem.object, "name") orelse continue;
                    try vfiles.append(arena, .{ .name = name, .content = getStr(elem.object, "content") orelse "" });
                }
                const pv = try plan_mod.validatePlan(arena, vfiles.items);
                plan_valid = pv.valid;
                plan_res_opt = pv;
            }
        }

        const changes_val = args.get("changes") orelse std.json.Value{ .array = std.json.Array.init(arena) };
        const changes_items = if (changes_val == .array) changes_val.array.items else &[_]std.json.Value{};
        const content_hash = try computeChangesHashHex(arena, changes_val);
        const review_id = try std.fmt.allocPrint(arena, "pub_{s}", .{content_hash[0..16]});

        var creates: usize = 0;
        var updates: usize = 0;
        var comments_n: usize = 0;
        var archives: usize = 0;
        var conflict_count: usize = 0;
        var lint_warnings: usize = 0;

        var items_out: std.Io.Writer.Allocating = .init(arena);
        var iw: std.json.Stringify = .{ .writer = &items_out.writer };
        try iw.beginArray();
        for (changes_items, 0..) |ch, idx| {
            if (ch != .object) continue;
            const co = ch.object;
            const op_str = getStr(co, "op") orelse "update";
            if (std.mem.eql(u8, op_str, "create")) creates += 1 else if (std.mem.eql(u8, op_str, "comment")) comments_n += 1 else if (std.mem.eql(u8, op_str, "archive")) archives += 1 else updates += 1;

            const ident_opt = if (getStr(co, "identifier")) |r| try normalizeId(arena, r) else null;
            const remote_opt = if (ident_opt) |id| remote_map.get(id) else null;

            var is_conflict = false;
            var unified_diff: ?[]const u8 = null;
            var resolved_uuid: ?[]const u8 = null;

            if (remote_opt) |ro| {
                resolved_uuid = getStr(ro, "id");
                const r_upd = getStr(ro, "updatedAt") orelse "";
                if (getStr(co, "expected_updated_at")) |exp| {
                    if (!std.mem.eql(u8, exp, r_upd)) {
                        is_conflict = true;
                        conflict_count += 1;
                    }
                }
                if (getStr(co, "description")) |new_desc| {
                    const old_desc = getStr(ro, "description") orelse "";
                    if (!std.mem.eql(u8, old_desc, new_desc)) {
                        const label = ident_opt orelse "issue";
                        const old_lbl = try std.fmt.allocPrint(arena, "a/{s}/description.md", .{label});
                        const new_lbl = try std.fmt.allocPrint(arena, "b/{s}/description.md", .{label});
                        unified_diff = try diff.createUnifiedPatch(arena, old_lbl, new_lbl, old_desc, new_desc, "remote", "staged", 3);
                    }
                }
            }

            const text_to_lint = getStr(co, "description") orelse getStr(co, "body");
            var item_warns: usize = 0;
            if (text_to_lint) |t| {
                const lr = try lint.lintMarkdown(arena, t, false);
                item_warns = lr.warnings.len;
                lint_warnings += item_warns;
            }

            try iw.beginObject();
            try iw.objectField("index");
            try iw.write(idx);
            try iw.objectField("op");
            try iw.write(op_str);
            try iw.objectField("identifier");
            if (ident_opt) |id| try iw.write(id) else try iw.write(null);
            try iw.objectField("resolved_id");
            if (resolved_uuid) |uid| try iw.write(uid) else try iw.write(null);
            try iw.objectField("conflict");
            try iw.write(is_conflict);
            try iw.objectField("lint_warnings");
            try iw.write(item_warns);
            if (unified_diff) |ud| {
                try iw.objectField("diff");
                try iw.write(ud);
            }
            try iw.endObject();
        }
        try iw.endArray();

        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("schema_version");
        try jw.write(version.SCHEMA_VERSION);
        try jw.objectField("review_id");
        try jw.write(review_id);
        try jw.objectField("content_hash");
        try jw.write(content_hash);
        try jw.objectField("valid");
        try jw.write(conflict_count == 0 and plan_valid);
        try jw.objectField("conflict_count");
        try jw.write(conflict_count);
        try jw.objectField("lint_warnings");
        try jw.write(lint_warnings);
        try jw.objectField("summary");
        try jw.beginObject();
        try jw.objectField("creates");
        try jw.write(creates);
        try jw.objectField("updates");
        try jw.write(updates);
        try jw.objectField("comments");
        try jw.write(comments_n);
        try jw.objectField("archives");
        try jw.write(archives);
        try jw.endObject();
        try jw.objectField("items");
        try jw.beginWriteRaw();
        try jw.writer.writeAll(items_out.written());
        jw.endWriteRaw();
        try jw.objectField("changes");
        try jw.write(changes_val);
        if (plan_res_opt) |pv| {
            try jw.objectField("plan_validation");
            try jw.beginWriteRaw();
            try jw.writer.writeAll(try ops_workspace.formatPlanValidationJson(arena, pv));
            jw.endWriteRaw();
        }
        if (!self.actionable_next_only) {
            try jw.objectField("next");
            try jw.beginArray();
            if (changes_items.len > 0) {
                try jw.write(try std.fmt.allocPrint(arena, "{s} review_id={s} content_hash={s} confirm=true", .{
                    if (self.surface == .mcp) "publish_linear_changes" else "publish apply",
                    review_id,
                    content_hash,
                }));
            } else if (plan_res_opt != null and self.surface != .mcp) {
                try jw.write("plan apply <dir> --yes");
            }
            try jw.endArray();
        }
        try self.telemetry.writeMetaJson(self.workspace, &jw);
        try jw.endObject();
        return ports.writeTerminalEffectJson(arena, false, out.written());
    }

    fn startPublishApply(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        if (!(getBool(args, "confirm") orelse false)) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.validation_error, "publish_linear_changes requires confirm=true", "review changes first, then re-run with confirm=true"));
        }
        const review_id = getStr(args, "review_id") orelse "";
        const expected_hash = getStr(args, "content_hash") orelse "";
        const changes_v = args.get("changes") orelse {
            self.phase = .finished;
            return self.emitError(arena, errors.make(
                .validation_error,
                "missing reviewed `changes` array",
                "pass a review_id stored by review_linear_changes or pass the reviewed changes array inline",
            ));
        };
        if (changes_v != .array or changes_v.array.items.len == 0) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.validation_error, "changes array cannot be empty", null));
        }

        const actual_hash = try computeChangesHashHex(arena, changes_v);
        if (!std.mem.eql(u8, actual_hash, expected_hash)) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(
                .cas_error,
                "content_hash mismatch: changes were modified after review",
                "re-run review_linear_changes to obtain a fresh review_id and content_hash",
            ));
        }
        if (review_id.len == 0) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.validation_error, "review_id cannot be empty", null));
        }

        self.publish_idx = 0;
        self.publish_results = .empty;
        return self.dispatchNextPublishStep(arena, args);
    }

    fn dispatchNextPublishStep(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        const items = args.get("changes").?.array.items;
        if (self.publish_idx >= items.len) {
            self.phase = .finished;
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("schema_version");
            try jw.write(version.SCHEMA_VERSION);
            try jw.objectField("review_id");
            try jw.write(getStr(args, "review_id") orelse "");
            try jw.objectField("content_hash");
            try jw.write(getStr(args, "content_hash") orelse "");
            try jw.objectField("applied");
            try jw.write(self.publish_results.items.len);
            try jw.objectField("results");
            try jw.beginArray();
            for (self.publish_results.items) |rjson| {
                try jw.beginWriteRaw();
                try jw.writer.writeAll(rjson);
                jw.endWriteRaw();
            }
            try jw.endArray();
            try self.telemetry.writeMetaJson(self.workspace, &jw);
            try jw.endObject();
            return ports.writeTerminalEffectJson(arena, false, out.written());
        }

        const item = items[self.publish_idx];
        if (item != .object) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.validation_error, "each change item must be an object", null));
        }
        const co = item.object;
        const op_str = getStr(co, "op") orelse "update";

        if (std.mem.eql(u8, op_str, "archive")) {
            const target_id = getStr(co, "id") orelse getStr(co, "identifier") orelse "";
            var vo: std.Io.Writer.Allocating = .init(arena);
            var vw: std.json.Stringify = .{ .writer = &vo.writer };
            try vw.beginObject();
            try vw.objectField("id");
            try vw.write(target_id);
            try vw.endObject();
            return self.startGraphql(arena, ops_projects.ARCHIVE_ISSUE_MUTATION, vo.written(), false, .await_publish_step);
        }
        if (std.mem.eql(u8, op_str, "comment")) {
            const issue_id = getStr(co, "issue_id") orelse getStr(co, "id") orelse getStr(co, "identifier") orelse "";
            const body_txt = getStr(co, "body") orelse "";
            var vo: std.Io.Writer.Allocating = .init(arena);
            var vw: std.json.Stringify = .{ .writer = &vo.writer };
            try vw.beginObject();
            try vw.objectField("input");
            try vw.beginObject();
            try vw.objectField("issueId");
            try vw.write(issue_id);
            try vw.objectField("body");
            try vw.write(body_txt);
            try vw.endObject();
            try vw.endObject();
            return self.startGraphql(arena, ops_social.CREATE_COMMENT_MUTATION, vo.written(), false, .await_publish_step);
        }
        if (std.mem.eql(u8, op_str, "create")) {
            const team_id = getStr(co, "team_id") orelse "";
            if (team_id.len == 0) {
                self.phase = .finished;
                return self.emitError(arena, errors.make(.validation_error, "publish create item requires team_id", null));
            }
            var vo: std.Io.Writer.Allocating = .init(arena);
            var vw: std.json.Stringify = .{ .writer = &vo.writer };
            try vw.beginObject();
            try vw.objectField("input");
            try vw.beginObject();
            try vw.objectField("teamId");
            try vw.write(team_id);
            try vw.objectField("title");
            try vw.write(getStr(co, "title") orelse "");
            if (getStr(co, "description")) |v| {
                try vw.objectField("description");
                try vw.write(v);
            }
            if (getInt(co, "priority")) |v| {
                try vw.objectField("priority");
                try vw.write(v);
            }
            if (getInt(co, "estimate")) |v| {
                try vw.objectField("estimate");
                try vw.write(v);
            }
            if (getStr(co, "state_id")) |v| {
                try vw.objectField("stateId");
                try vw.write(v);
            }
            if (getStr(co, "due_date")) |v| {
                try vw.objectField("dueDate");
                try vw.write(v);
            }
            try vw.endObject();
            try vw.endObject();
            return self.startGraphql(arena, ops_projects.CREATE_ISSUE_MUTATION, vo.written(), false, .await_publish_step);
        }

        // Default: update
        const target_id = getStr(co, "id") orelse getStr(co, "identifier") orelse "";
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        try vw.beginObject();
        try vw.objectField("id");
        try vw.write(target_id);
        try vw.objectField("input");
        try vw.beginObject();
        if (getStr(co, "title")) |v| {
            try vw.objectField("title");
            try vw.write(v);
        }
        if (getStr(co, "description")) |v| {
            try vw.objectField("description");
            try vw.write(v);
        }
        if (getInt(co, "priority")) |v| {
            try vw.objectField("priority");
            try vw.write(v);
        }
        if (getInt(co, "estimate")) |v| {
            try vw.objectField("estimate");
            try vw.write(v);
        }
        if (getStr(co, "state_id")) |v| {
            try vw.objectField("stateId");
            try vw.write(v);
        }
        if (getStr(co, "due_date")) |v| {
            try vw.objectField("dueDate");
            try vw.write(v);
        }
        try vw.endObject();
        try vw.endObject();
        const q = "mutation PublishUpdate($id: String!, $input: IssueUpdateInput!) { issueUpdate(id: $id, input: $input) { success issue { id identifier url updatedAt } } }";
        return self.startGraphql(arena, q, vo.written(), true, .await_publish_step);
    }

    fn finishPublishStep(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, body: []const u8) ![]const u8 {
        const items = args.get("changes").?.array.items;
        const co = items[self.publish_idx].object;
        const op_str = getStr(co, "op") orelse "update";
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});

        var r_out: std.Io.Writer.Allocating = .init(arena);
        var rw: std.json.Stringify = .{ .writer = &r_out.writer };
        try rw.beginObject();
        try rw.objectField("index");
        try rw.write(self.publish_idx);
        try rw.objectField("op");
        try rw.write(op_str);
        try rw.objectField("ok");
        try rw.write(true);
        if (getNestedStr(parsed, &.{ "data", "issueUpdate", "issue", "identifier" })) |id| {
            try rw.objectField("identifier");
            try rw.write(id);
        } else if (getNestedStr(parsed, &.{ "data", "issueCreate", "issue", "identifier" })) |id| {
            try rw.objectField("identifier");
            try rw.write(id);
        } else if (getStr(co, "identifier")) |id| {
            try rw.objectField("identifier");
            try rw.write(id);
        }
        try rw.endObject();
        try self.publish_results.append(arena, r_out.written());

        self.publish_idx += 1;
        return self.dispatchNextPublishStep(arena, args);
    }

    // --- Phase 3 Extended Non-Core Operations ---

    fn finishConnection(self: *Session, arena: std.mem.Allocator, body: []const u8, gql_field: []const u8, out_key: []const u8) ![]const u8 {
        self.phase = .finished;
        const json = try ops_extended.formatConnectionList(arena, body, gql_field, out_key, self.telemetry, self.workspace);
        return ports.writeTerminalEffectJson(arena, false, json);
    }

    fn finishMutation(self: *Session, arena: std.mem.Allocator, body: []const u8, mut_field: []const u8, entity_field: ?[]const u8, out_key: []const u8) ![]const u8 {
        self.phase = .finished;
        const formatted = try ops_extended.formatEntityMutation(arena, body, mut_field, entity_field, out_key, self.surface == .mcp, self.telemetry, self.workspace);
        return ports.writeTerminalEffectJson(arena, formatted.is_error, formatted.json);
    }

    fn startTeamsGet(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        const team = std.mem.trim(u8, getStr(args, "team") orelse "", " \t\r\n");
        if (team.len == 0) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.validation_error, "team key is required", null));
        }
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        try vw.beginObject();
        try vw.objectField("key");
        try vw.write(try toUpperAlloc(arena, team));
        try vw.endObject();
        return self.startGraphql(arena, ops_projects.RESOLVE_TEAM_BY_KEY_QUERY, vo.written(), true, .await_http);
    }

    fn finishTeamsGet(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, body: []const u8) ![]const u8 {
        self.phase = .finished;
        const formatted = try ops_extended.formatTeamGet(arena, body, getStr(args, "team") orelse "", self.surface == .mcp, self.telemetry, self.workspace);
        return ports.writeTerminalEffectJson(arena, formatted.is_error, formatted.json);
    }

    fn startUsersViewer(self: *Session, arena: std.mem.Allocator) ![]const u8 {
        return self.startGraphql(arena, ops_extended.VIEWER_QUERY, null, true, .await_http);
    }

    fn finishUsersViewer(self: *Session, arena: std.mem.Allocator, body: []const u8) ![]const u8 {
        self.phase = .finished;
        const json = try ops_extended.formatViewer(arena, body, self.telemetry, self.workspace);
        return ports.writeTerminalEffectJson(arena, false, json);
    }

    fn startUsersList(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        try vw.beginObject();
        try vw.objectField("first");
        try vw.write(@max(@as(i64, 1), @min(getInt(args, "limit") orelse 50, 250)));
        if (getStr(args, "cursor")) |c| {
            try vw.objectField("after");
            try vw.write(c);
        }
        try vw.endObject();
        return self.startGraphql(arena, ops_extended.LIST_USERS_QUERY, vo.written(), true, .await_http);
    }

    fn startCyclesList(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        try vw.beginObject();
        try vw.objectField("first");
        try vw.write(@max(@as(i64, 1), @min(getInt(args, "limit") orelse 50, 250)));
        if (getStr(args, "cursor")) |c| {
            try vw.objectField("after");
            try vw.write(c);
        }
        if (getBool(args, "include_archived")) |ia| {
            try vw.objectField("includeArchived");
            try vw.write(ia);
        }
        try vw.objectField("filter");
        try vw.beginObject();
        if (getStr(args, "team")) |t| {
            if (t.len > 0) {
                try vw.objectField("team");
                try vw.beginObject();
                try vw.objectField("key");
                try vw.beginObject();
                try vw.objectField("eq");
                try vw.write(try toUpperAlloc(arena, t));
                try vw.endObject();
                try vw.endObject();
            }
        }
        if (getBool(args, "active") orelse false) {
            try vw.objectField("isActive");
            try vw.beginObject();
            try vw.objectField("eq");
            try vw.write(true);
            try vw.endObject();
        }
        try vw.endObject();
        try vw.endObject();
        return self.startGraphql(arena, ops_extended.LIST_CYCLES_QUERY, vo.written(), true, .await_http);
    }

    fn startLabelsList(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        try vw.beginObject();
        try vw.objectField("first");
        try vw.write(@max(@as(i64, 1), @min(getInt(args, "limit") orelse 100, 250)));
        if (getStr(args, "cursor")) |c| {
            try vw.objectField("after");
            try vw.write(c);
        }
        try vw.objectField("filter");
        try vw.beginObject();
        if (getBool(args, "workspace_only") orelse false) {
            try vw.objectField("team");
            try vw.beginObject();
            try vw.objectField("null");
            try vw.write(true);
            try vw.endObject();
        } else if (getStr(args, "team")) |t| {
            if (t.len > 0) {
                // Include team labels OR workspace-scoped labels (exact v0.1.1 parity).
                try vw.objectField("or");
                try vw.beginArray();
                try vw.beginObject();
                try vw.objectField("team");
                try vw.beginObject();
                try vw.objectField("key");
                try vw.beginObject();
                try vw.objectField("eq");
                try vw.write(try toUpperAlloc(arena, t));
                try vw.endObject();
                try vw.endObject();
                try vw.endObject();
                try vw.beginObject();
                try vw.objectField("team");
                try vw.beginObject();
                try vw.objectField("null");
                try vw.write(true);
                try vw.endObject();
                try vw.endObject();
                try vw.endArray();
            }
        }
        try vw.endObject();
        try vw.endObject();
        return self.startGraphql(arena, ops_extended.LIST_LABELS_QUERY, vo.written(), true, .await_http);
    }

    fn startLabelsCreate(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        const name = std.mem.trim(u8, getStr(args, "name") orelse "", " \t\r\n");
        if (name.len == 0) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.validation_error, "label name cannot be empty", null));
        }
        if (getStr(args, "team")) |t| {
            if (t.len > 0) {
                var vo: std.Io.Writer.Allocating = .init(arena);
                var vw: std.json.Stringify = .{ .writer = &vo.writer };
                try vw.beginObject();
                try vw.objectField("key");
                try vw.write(try toUpperAlloc(arena, t));
                try vw.endObject();
                return self.startGraphql(arena, ops_projects.RESOLVE_TEAM_BY_KEY_QUERY, vo.written(), true, .await_label_team_resolve);
            }
        }
        return self.dispatchCreateLabel(arena, args, null);
    }

    fn finishLabelTeamResolve(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, body: []const u8) ![]const u8 {
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
        const tnodes = getNestedArray(parsed, &.{ "data", "teams", "nodes" }) orelse &.{};
        if (tnodes.len == 0 or tnodes[0] != .object) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.not_found, "team not found", "run `lebop teams` to list team keys"));
        }
        return self.dispatchCreateLabel(arena, args, getStr(tnodes[0].object, "id"));
    }

    fn dispatchCreateLabel(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, team_id: ?[]const u8) ![]const u8 {
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        try vw.beginObject();
        try vw.objectField("input");
        try vw.beginObject();
        try vw.objectField("name");
        try vw.write(getStr(args, "name") orelse "");
        if (team_id) |tid| {
            try vw.objectField("teamId");
            try vw.write(tid);
        }
        if (getStr(args, "color")) |c| {
            try vw.objectField("color");
            try vw.write(c);
        }
        if (getStr(args, "description")) |d| {
            try vw.objectField("description");
            try vw.write(d);
        }
        try vw.endObject();
        try vw.endObject();
        return self.startGraphql(arena, ops_extended.CREATE_LABEL_MUTATION, vo.written(), false, .await_http);
    }

    fn startLabelsDelete(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        if (!(getBool(args, "confirm") orelse false)) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.validation_error, "deleting a label requires confirm=true", "pass --yes / confirm: true"));
        }
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        try vw.beginObject();
        try vw.objectField("id");
        try vw.write(getStr(args, "id") orelse "");
        try vw.endObject();
        return self.startGraphql(arena, ops_extended.DELETE_LABEL_MUTATION, vo.written(), false, .await_http);
    }

    fn startMilestonesList(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        try vw.beginObject();
        try vw.objectField("first");
        try vw.write(@max(@as(i64, 1), @min(getInt(args, "limit") orelse 50, 250)));
        if (getStr(args, "cursor")) |c| {
            try vw.objectField("after");
            try vw.write(c);
        }
        try vw.objectField("filter");
        try vw.beginObject();
        if (getStr(args, "project_id")) |pid| {
            try vw.objectField("project");
            try vw.beginObject();
            try vw.objectField("id");
            try vw.beginObject();
            try vw.objectField("eq");
            try vw.write(pid);
            try vw.endObject();
            try vw.endObject();
        }
        try vw.endObject();
        try vw.endObject();
        return self.startGraphql(arena, ops_extended.LIST_MILESTONES_QUERY, vo.written(), true, .await_http);
    }

    fn startMilestonesCreate(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        try vw.beginObject();
        try vw.objectField("input");
        try vw.beginObject();
        try vw.objectField("projectId");
        try vw.write(getStr(args, "project_id") orelse "");
        try vw.objectField("name");
        try vw.write(getStr(args, "name") orelse "");
        if (getStr(args, "description")) |d| {
            try vw.objectField("description");
            try vw.write(d);
        }
        if (getStr(args, "target_date")) |td| {
            try vw.objectField("targetDate");
            try vw.write(td);
        }
        try vw.endObject();
        try vw.endObject();
        return self.startGraphql(arena, ops_extended.CREATE_MILESTONE_MUTATION, vo.written(), false, .await_http);
    }

    fn startDocumentsList(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        try vw.beginObject();
        try vw.objectField("first");
        try vw.write(@max(@as(i64, 1), @min(getInt(args, "limit") orelse 50, 250)));
        if (getStr(args, "cursor")) |c| {
            try vw.objectField("after");
            try vw.write(c);
        }
        if (getBool(args, "include_archived")) |ia| {
            try vw.objectField("includeArchived");
            try vw.write(ia);
        }
        try vw.objectField("filter");
        try vw.beginObject();
        if (getStr(args, "project_id")) |pid| {
            try vw.objectField("project");
            try vw.beginObject();
            try vw.objectField("id");
            try vw.beginObject();
            try vw.objectField("eq");
            try vw.write(pid);
            try vw.endObject();
            try vw.endObject();
        }
        try vw.endObject();
        try vw.endObject();
        return self.startGraphql(arena, ops_extended.LIST_DOCUMENTS_QUERY, vo.written(), true, .await_http);
    }

    fn startDocumentsGet(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        try vw.beginObject();
        try vw.objectField("id");
        try vw.write(getStr(args, "id") orelse "");
        try vw.endObject();
        return self.startGraphql(arena, ops_extended.GET_DOCUMENT_QUERY, vo.written(), true, .await_http);
    }

    fn finishDocumentsGet(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, body: []const u8) ![]const u8 {
        self.phase = .finished;
        const full_c = getBool(args, "full_content") orelse false;
        const max_b: ?usize = if (getInt(args, "max_bytes")) |n| (if (n > 0) @intCast(n) else null) else null;
        const formatted = try ops_extended.formatDocumentGet(arena, body, getStr(args, "id") orelse "", full_c, max_b, self.surface == .mcp, self.telemetry, self.workspace);
        return ports.writeTerminalEffectJson(arena, formatted.is_error, formatted.json);
    }

    fn startDocumentsCreate(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        const proj_id = getStr(args, "project_id");
        const issue_id = getStr(args, "issue_id");
        if (proj_id == null and issue_id == null) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.validation_error, "create_document requires project_id or issue_id", "pass --project-id or --issue"));
        }
        if (issue_id) |iid| {
            const norm = try normalizeId(arena, iid);
            if (!graphql.isUuid(norm)) {
                if (!graphql.isSafeIssueIdentifier(norm)) {
                    self.phase = .finished;
                    return self.emitError(arena, errors.make(.validation_error, "invalid issue_id", "expected TEAM-123 or UUID"));
                }
                var vo: std.Io.Writer.Allocating = .init(arena);
                var vw: std.json.Stringify = .{ .writer = &vo.writer };
                try vw.beginObject();
                try vw.objectField("id");
                try vw.write(norm);
                try vw.endObject();
                return self.startGraphql(arena, ops_social.RESOLVE_ISSUE_ID_QUERY, vo.written(), true, .await_doc_issue_resolve);
            }
        }
        return self.dispatchCreateDocument(arena, args, issue_id);
    }

    fn finishDocIssueResolve(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, body: []const u8) ![]const u8 {
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
        const iss = getNested(parsed, &.{ "data", "issue" });
        if (iss == null or iss.? != .object) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.not_found, "issue not found", null));
        }
        return self.dispatchCreateDocument(arena, args, getStr(iss.?.object, "id"));
    }

    fn dispatchCreateDocument(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, resolved_issue_uuid: ?[]const u8) ![]const u8 {
        var content = getStr(args, "content");
        if (content) |c| {
            if (getBool(args, "lint_fix") orelse false) {
                const res = try lint.lintMarkdown(arena, c, true);
                if (res.fixed_text) |ft| content = ft;
            }
        }
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        try vw.beginObject();
        try vw.objectField("input");
        try vw.beginObject();
        try vw.objectField("title");
        try vw.write(getStr(args, "title") orelse "");
        if (content) |c| {
            try vw.objectField("content");
            try vw.write(c);
        }
        if (getStr(args, "project_id")) |pid| {
            try vw.objectField("projectId");
            try vw.write(pid);
        }
        if (resolved_issue_uuid) |iid| {
            try vw.objectField("issueId");
            try vw.write(iid);
        }
        try vw.endObject();
        try vw.endObject();
        return self.startGraphql(arena, ops_extended.CREATE_DOCUMENT_MUTATION, vo.written(), false, .await_http);
    }

    fn startInitiativesList(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        try vw.beginObject();
        try vw.objectField("first");
        try vw.write(@max(@as(i64, 1), @min(getInt(args, "limit") orelse 50, 250)));
        if (getStr(args, "cursor")) |c| {
            try vw.objectField("after");
            try vw.write(c);
        }
        if (getBool(args, "include_archived")) |ia| {
            try vw.objectField("includeArchived");
            try vw.write(ia);
        }
        try vw.objectField("filter");
        try vw.beginObject();
        try vw.endObject();
        try vw.endObject();
        return self.startGraphql(arena, ops_extended.LIST_INITIATIVES_QUERY, vo.written(), true, .await_http);
    }

    fn startInitiativesGet(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        try vw.beginObject();
        try vw.objectField("id");
        try vw.write(getStr(args, "id") orelse "");
        try vw.endObject();
        return self.startGraphql(arena, ops_extended.GET_INITIATIVE_BY_FILTER_QUERY, vo.written(), true, .await_http);
    }

    fn finishInitiativesGet(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, body: []const u8) ![]const u8 {
        self.phase = .finished;
        const formatted = try ops_extended.formatInitiativeGet(arena, body, getStr(args, "id") orelse "", self.surface == .mcp, self.telemetry, self.workspace);
        return ports.writeTerminalEffectJson(arena, formatted.is_error, formatted.json);
    }

    fn startRelationsCreate(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        const src = try normalizeId(arena, getStr(args, "identifier") orelse "");
        const dst = try normalizeId(arena, getStr(args, "target") orelse "");
        const rel_type = getStr(args, "type") orelse "";
        if (!graphql.isSafeIssueIdentifier(src) or !graphql.isSafeIssueIdentifier(dst)) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.validation_error, "invalid source or target issue identifier", "expected TEAM-123 or UUID"));
        }
        if (!std.mem.eql(u8, rel_type, "blocks") and !std.mem.eql(u8, rel_type, "blocked_by") and !std.mem.eql(u8, rel_type, "related") and !std.mem.eql(u8, rel_type, "duplicate")) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.validation_error, "unsupported relation type", "pick one of: blocks, blocked_by, related, duplicate"));
        }
        if (graphql.isUuid(src) and graphql.isUuid(dst)) {
            return self.dispatchCreateRelation(arena, src, dst, rel_type);
        }
        const q = try std.fmt.allocPrint(
            arena,
            "query ResolveRelIssues {{ src: issue(id: \"{s}\") {{ id }} dst: issue(id: \"{s}\") {{ id }} }}",
            .{ src, dst },
        );
        return self.startGraphql(arena, q, null, true, .await_relation_resolve);
    }

    fn finishRelationResolve(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, body: []const u8) ![]const u8 {
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
        const src_uuid = getNestedStr(parsed, &.{ "data", "src", "id" });
        const dst_uuid = getNestedStr(parsed, &.{ "data", "dst", "id" });
        if (src_uuid == null or dst_uuid == null) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.not_found, "source or target issue not found", "verify both issue identifiers exist"));
        }
        return self.dispatchCreateRelation(arena, src_uuid.?, dst_uuid.?, getStr(args, "type") orelse "related");
    }

    fn dispatchCreateRelation(self: *Session, arena: std.mem.Allocator, src_uuid: []const u8, dst_uuid: []const u8, rel_type: []const u8) ![]const u8 {
        // Linear stores `blocked_by` as inverse `blocks` (dst blocks src).
        const is_blocked_by = std.mem.eql(u8, rel_type, "blocked_by");
        const issue_id = if (is_blocked_by) dst_uuid else src_uuid;
        const related_id = if (is_blocked_by) src_uuid else dst_uuid;
        const linear_type = if (is_blocked_by) "blocks" else rel_type;

        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        try vw.beginObject();
        try vw.objectField("input");
        try vw.beginObject();
        try vw.objectField("issueId");
        try vw.write(issue_id);
        try vw.objectField("relatedIssueId");
        try vw.write(related_id);
        try vw.objectField("type");
        try vw.write(linear_type);
        try vw.endObject();
        try vw.endObject();
        return self.startGraphql(arena, ops_extended.CREATE_RELATION_MUTATION, vo.written(), true, .await_http);
    }

    fn startRelationsDelete(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        if (!(getBool(args, "confirm") orelse false)) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.validation_error, "deleting an issue relation requires confirm=true", "pass --yes / confirm: true"));
        }
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        try vw.beginObject();
        try vw.objectField("id");
        try vw.write(getStr(args, "id") orelse "");
        try vw.endObject();
        return self.startGraphql(arena, ops_extended.DELETE_RELATION_MUTATION, vo.written(), false, .await_http);
    }

    fn startProjectsCreate(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        const team = std.mem.trim(u8, getStr(args, "team") orelse "", " \t\r\n");
        const name = std.mem.trim(u8, getStr(args, "name") orelse "", " \t\r\n");
        if (team.len == 0 or name.len == 0) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.validation_error, "team and project name are required", null));
        }
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        try vw.beginObject();
        try vw.objectField("key");
        try vw.write(try toUpperAlloc(arena, team));
        try vw.endObject();
        return self.startGraphql(arena, ops_projects.RESOLVE_TEAM_BY_KEY_QUERY, vo.written(), true, .await_project_team_resolve);
    }

    fn finishProjectTeamResolve(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, body: []const u8) ![]const u8 {
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
        const tnodes = getNestedArray(parsed, &.{ "data", "teams", "nodes" }) orelse &.{};
        if (tnodes.len == 0 or tnodes[0] != .object) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.not_found, "team not found", "run `lebop teams`"));
        }
        const team_id = getStr(tnodes[0].object, "id") orelse "";
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        try vw.beginObject();
        try vw.objectField("input");
        try vw.beginObject();
        try vw.objectField("name");
        try vw.write(getStr(args, "name") orelse "");
        try vw.objectField("teamIds");
        try vw.beginArray();
        try vw.write(team_id);
        try vw.endArray();
        if (getStr(args, "description")) |v| {
            try vw.objectField("description");
            try vw.write(v);
        }
        if (getStr(args, "content")) |v| {
            try vw.objectField("content");
            try vw.write(v);
        }
        if (getStr(args, "status_id")) |sid| {
            try vw.objectField("statusId");
            try vw.write(sid);
        } else if (getStr(args, "state")) |v| {
            const sid = ops_projects.resolveProjectStatusId(parsed, v) orelse {
                self.phase = .finished;
                return self.emitError(arena, errors.make(.validation_error, try std.fmt.allocPrint(arena, "unknown project status: {s}", .{v}), "use one of Backlog, Planned, In Progress, Completed, Canceled or pass status_id"));
            };
            try vw.objectField("statusId");
            try vw.write(sid);
        }
        if (getStr(args, "start_date")) |v| {
            try vw.objectField("startDate");
            try vw.write(v);
        }
        if (getStr(args, "target_date")) |v| {
            try vw.objectField("targetDate");
            try vw.write(v);
        }
        try vw.endObject();
        try vw.endObject();
        return self.startGraphql(arena, ops_extended.CREATE_PROJECT_MUTATION, vo.written(), false, .await_http);
    }

    fn startProjectsUpdate(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        if (getStr(args, "status_id") == null and getStr(args, "state") != null) {
            return self.startGraphql(arena, ops_projects.PROJECT_STATUSES_QUERY, null, true, .await_project_status_resolve);
        }
        return self.dispatchProjectsUpdate(arena, args, getStr(args, "status_id"));
    }

    fn finishProjectStatusResolve(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, body: []const u8) ![]const u8 {
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
        const wanted = getStr(args, "state") orelse "";
        const sid = ops_projects.resolveProjectStatusId(parsed, wanted) orelse {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.validation_error, try std.fmt.allocPrint(arena, "unknown project status: {s}", .{wanted}), "use one of Backlog, Planned, In Progress, Completed, Canceled or pass status_id"));
        };
        return self.dispatchProjectsUpdate(arena, args, sid);
    }

    fn dispatchProjectsUpdate(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, resolved_status_id: ?[]const u8) ![]const u8 {
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        try vw.beginObject();
        try vw.objectField("id");
        try vw.write(getStr(args, "id") orelse "");
        try vw.objectField("input");
        try vw.beginObject();
        var n: usize = 0;
        if (getStr(args, "name")) |v| {
            try vw.objectField("name");
            try vw.write(v);
            n += 1;
        }
        if (getStr(args, "description")) |v| {
            try vw.objectField("description");
            try vw.write(v);
            n += 1;
        }
        if (getStr(args, "content")) |v| {
            try vw.objectField("content");
            try vw.write(v);
            n += 1;
        }
        if (resolved_status_id) |sid| {
            try vw.objectField("statusId");
            try vw.write(sid);
            n += 1;
        }
        if (getStr(args, "start_date")) |v| {
            try vw.objectField("startDate");
            try vw.write(v);
            n += 1;
        }
        if (getStr(args, "target_date")) |v| {
            try vw.objectField("targetDate");
            try vw.write(v);
            n += 1;
        }
        try vw.endObject();
        try vw.endObject();
        if (n == 0) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(.validation_error, "no project update fields provided", null));
        }
        return self.startGraphql(arena, ops_extended.UPDATE_PROJECT_MUTATION, vo.written(), true, .await_http);
    }

    fn startDomainOp(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        const act = try ops_domain.start(arena, self.op.?.id, args, self.surface == .mcp, self.workspace);
        return self.applyDomainAction(arena, act);
    }

    fn finishDomainOp(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap, body: []const u8) ![]const u8 {
        const act = try ops_domain.finish(arena, self.op.?.id, self.domain_stage, args, body, self.surface == .mcp, self.telemetry, self.workspace);
        return self.applyDomainAction(arena, act);
    }

    fn applyDomainAction(self: *Session, arena: std.mem.Allocator, act: ops_domain.DomainAction) ![]const u8 {
        switch (act) {
            .graphql => |g| {
                self.domain_stage = g.stage;
                return self.startGraphql(arena, g.query, g.vars_json, g.retryable, .await_domain_op);
            },
            .done => |d| {
                self.phase = .finished;
                return ports.writeTerminalEffectJson(arena, d.is_error, d.json);
            },
        }
    }

    // --- raw.graphql ---

    fn startRawGraphql(self: *Session, arena: std.mem.Allocator, args: std.json.ObjectMap) ![]const u8 {
        const query = getStr(args, "query") orelse "";
        const kind = classifyGraphqlOp(query);
        if (kind == .mutation) {
            const allow = getBool(args, "allow_mutation") orelse false;
            const confirm = getBool(args, "confirm") orelse false;
            if (!allow or !confirm) {
                self.phase = .finished;
                return self.emitError(arena, errors.make(
                    .validation_error,
                    "raw GraphQL mutations require both allow_mutation=true and confirm=true",
                    "prefer first-class verbs, or pass --allow-mutation --yes / allow_mutation: true, confirm: true",
                ));
            }
        } else if (kind != .query) {
            self.phase = .finished;
            return self.emitError(arena, errors.make(
                .validation_error,
                "raw GraphQL requires a query or explicitly allowed mutation",
                "provide a GraphQL query or mutation document",
            ));
        }

        var vars_json: ?[]const u8 = null;
        if (args.get("variables")) |vv| {
            var vo: std.Io.Writer.Allocating = .init(arena);
            try std.json.Stringify.value(vv, .{}, &vo.writer);
            vars_json = vo.written();
        }
        return self.startGraphql(arena, query, vars_json, kind == .query, .await_http);
    }

    fn finishRawGraphql(self: *Session, arena: std.mem.Allocator, body: []const u8) ![]const u8 {
        self.phase = .finished;
        const parsed = try std.json.parseFromSlice(std.json.Value, arena, body, .{});
        const data_val = if (parsed.value == .object) parsed.value.object.get("data") else null;

        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("schema_version");
        try jw.write(version.SCHEMA_VERSION);
        try jw.objectField("data");
        if (data_val) |dv| try jw.write(dv) else try jw.write(null);
        try self.telemetry.writeMetaJson(self.workspace, &jw);
        try jw.endObject();
        return ports.writeTerminalEffectJson(arena, false, out.written());
    }

    // --- Error formatting & reply parsing ---

    fn emitError(self: *Session, arena: std.mem.Allocator, err: errors.LebopError) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("schema_version");
        try jw.write(version.SCHEMA_VERSION);
        // CLI envelopes include `ok: false`; MCP LebopError envelopes omit `ok: false` (v0.1.1 wire parity).
        if (self.surface != .mcp) {
            try jw.objectField("ok");
            try jw.write(false);
        }
        try jw.objectField("error");
        try errors.writeErrorObjectJson(err, &jw);
        try jw.endObject();
        return ports.writeTerminalEffectJson(arena, true, out.written());
    }

    fn parseFirstHttpReply(_: *Session, arena: std.mem.Allocator, reply_json: []const u8) !ports.HttpResponse {
        var parsed = try std.json.parseFromSlice(std.json.Value, arena, reply_json, .{});
        if (parsed.value != .object) return error.InvalidReply;
        const responses = parsed.value.object.get("responses") orelse return error.InvalidReply;
        if (responses != .array or responses.array.items.len == 0) return error.InvalidReply;
        const first = responses.array.items[0];
        if (first != .object) return error.InvalidReply;
        const fo = first.object;

        var hdrs: std.ArrayList(ports.Header) = .empty;
        if (fo.get("headers")) |hv| {
            if (hv == .array) {
                for (hv.array.items) |he| {
                    if (he != .object) continue;
                    const n = getStr(he.object, "name") orelse continue;
                    const v = getStr(he.object, "value") orelse "";
                    try hdrs.append(arena, .{ .name = n, .value = v });
                }
            }
        }
        const status_i = getInt(fo, "status") orelse 0;
        return .{
            .id = @intCast(getInt(fo, "id") orelse 1),
            .status = if (status_i >= 0 and status_i <= 65535) @intCast(status_i) else 0,
            .headers = hdrs.items,
            .body = getStr(fo, "body") orelse "",
            .network_error = getStr(fo, "network_error"),
        };
    }
};

// --- GraphQL query fragments & projection helpers ---

const ISSUE_FIELDS_FRAGMENT =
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
    \\
;

const COMMENT_FIELDS_FRAGMENT =
    \\fragment CommentFields on Issue {
    \\  comments(first: 250) {
    \\    nodes { id body createdAt updatedAt user { id name email } }
    \\    pageInfo { hasNextPage endCursor }
    \\  }
    \\}
    \\
;

const RELATION_FIELDS_FRAGMENT =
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
    \\
;

const LIST_ISSUES_QUERY =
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
;

fn writeProjectedIssueRow(
    io: std.json.ObjectMap,
    fields_csv: ?[]const u8,
    full_content: bool,
    max_bytes: ?usize,
    jw: *std.json.Stringify,
) !void {
    const is_full = if (fields_csv) |f| (std.mem.eql(u8, f, "full") or std.mem.eql(u8, f, "all")) else false;
    const is_default = fields_csv == null or std.mem.eql(u8, fields_csv.?, "default");

    try jw.beginObject();
    // identifier, title, state are always emitted.
    try jw.objectField("identifier");
    try jw.write(getStr(io, "identifier") orelse "");
    try jw.objectField("title");
    try jw.write(getStr(io, "title") orelse "");
    try jw.objectField("state");
    try jw.write(getNestedStr(.{ .object = io }, &.{ "state", "name" }) orelse "");

    if (is_full or fieldRequested(fields_csv, "state_type")) {
        try jw.objectField("state_type");
        try jw.write(getNestedStr(.{ .object = io }, &.{ "state", "type" }) orelse "");
    }
    if (is_full or fieldRequested(fields_csv, "priority")) {
        try jw.objectField("priority");
        try jw.write(getInt(io, "priority") orelse 0);
    }
    if (is_default or is_full or fieldRequested(fields_csv, "assignee")) {
        try jw.objectField("assignee");
        const aname = getNestedStr(.{ .object = io }, &.{ "assignee", "name" });
        const aemail = getNestedStr(.{ .object = io }, &.{ "assignee", "email" });
        if (aname != null and aname.?.len > 0) {
            try jw.write(aname.?);
        } else if (aemail != null and aemail.?.len > 0) {
            try jw.write(aemail.?);
        } else {
            try jw.write(null);
        }
    }
    if (is_full or fieldRequested(fields_csv, "updated_at")) {
        try jw.objectField("updated_at");
        try jw.write(getStr(io, "updatedAt") orelse "");
    }
    if (is_full or fieldRequested(fields_csv, "due_date")) {
        try jw.objectField("due_date");
        if (getStr(io, "dueDate")) |d| try jw.write(d) else try jw.write(null);
    }
    if (is_full or fieldRequested(fields_csv, "url")) {
        try jw.objectField("url");
        try jw.write(getStr(io, "url") orelse "");
    }
    if (fieldRequested(fields_csv, "description")) {
        const desc = getStr(io, "description") orelse "";
        const applied = content_size.applyPolicy(desc, full_content, max_bytes);
        try jw.objectField("description");
        try jw.write(applied.value);
    }
    try jw.endObject();
}

fn fieldRequested(csv: ?[]const u8, needle: []const u8) bool {
    const s = csv orelse return false;
    var it = std.mem.splitScalar(u8, s, ',');
    while (it.next()) |raw| {
        if (std.mem.eql(u8, std.mem.trim(u8, raw, " \t"), needle)) return true;
    }
    return false;
}

fn writeIssueMetadataJson(
    io: std.json.ObjectMap,
    desc_hash: []const u8,
    omit_nulls: bool,
    jw: *std.json.Stringify,
) !void {
    const v = std.json.Value{ .object = io };
    try jw.beginObject();
    try jw.objectField("identifier");
    try jw.write(getStr(io, "identifier") orelse "");
    try jw.objectField("title");
    try jw.write(getStr(io, "title") orelse "");
    try jw.objectField("state");
    try jw.write(getNestedStr(v, &.{ "state", "name" }) orelse "");
    try jw.objectField("priority");
    try jw.write(getInt(io, "priority") orelse 0);

    try writeOptInt(jw, "estimate", getInt(io, "estimate"), omit_nulls);

    try jw.objectField("labels");
    try jw.beginArray();
    if (getNestedArray(v, &.{ "labels", "nodes" })) |lnodes| {
        for (lnodes) |ln| {
            if (ln == .object) {
                if (getStr(ln.object, "name")) |nm| try jw.write(nm);
            }
        }
    }
    try jw.endArray();

    const assignee = getNestedStr(v, &.{ "assignee", "email" }) orelse getNestedStr(v, &.{ "assignee", "name" });
    try writeOptStr(jw, "assignee", assignee, omit_nulls);
    try writeOptStr(jw, "project", getNestedStr(v, &.{ "project", "name" }), omit_nulls);
    try writeOptStr(jw, "milestone", getNestedStr(v, &.{ "projectMilestone", "name" }), omit_nulls);
    try writeOptStr(jw, "cycle", getNestedStr(v, &.{ "cycle", "name" }), omit_nulls);
    try writeOptStr(jw, "parent", getNestedStr(v, &.{ "parent", "identifier" }), omit_nulls);

    try jw.objectField("_server");
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(getStr(io, "id") orelse "");
    try jw.objectField("identifier");
    try jw.write(getStr(io, "identifier") orelse "");
    try jw.objectField("url");
    try jw.write(getStr(io, "url") orelse "");
    try jw.objectField("state_id");
    try jw.write(getNestedStr(v, &.{ "state", "id" }) orelse "");
    try jw.objectField("state_name");
    try jw.write(getNestedStr(v, &.{ "state", "name" }) orelse "");
    try jw.objectField("state_type");
    try jw.write(getNestedStr(v, &.{ "state", "type" }) orelse "");
    try jw.objectField("priority");
    try jw.write(getInt(io, "priority") orelse 0);
    try jw.objectField("description_hash");
    try jw.write(desc_hash);
    try jw.objectField("updated_at");
    try jw.write(getStr(io, "updatedAt") orelse "");
    try jw.endObject();

    try jw.endObject();
}

fn writeOptStr(jw: *std.json.Stringify, key: []const u8, val: ?[]const u8, omit_nulls: bool) !void {
    if (val) |s| {
        try jw.objectField(key);
        try jw.write(s);
    } else if (!omit_nulls) {
        try jw.objectField(key);
        try jw.write(null);
    }
}

fn writeOptInt(jw: *std.json.Stringify, key: []const u8, val: ?i64, omit_nulls: bool) !void {
    if (val) |n| {
        try jw.objectField(key);
        try jw.write(n);
    } else if (!omit_nulls) {
        try jw.objectField(key);
        try jw.write(null);
    }
}

fn writeRelationsArray(rel_conn: ?std.json.Value, nested_key: []const u8, jw: *std.json.Stringify) !void {
    try jw.beginArray();
    if (rel_conn) |rc| {
        if (getNestedArray(rc, &.{"nodes"})) |nodes| {
            for (nodes) |n| {
                if (n != .object) continue;
                const no = n.object;
                try jw.beginObject();
                try jw.objectField("id");
                try jw.write(getStr(no, "id") orelse "");
                try jw.objectField("type");
                try jw.write(getStr(no, "type") orelse "");
                try jw.objectField("identifier");
                try jw.write(getNestedStr(n, &.{ nested_key, "identifier" }) orelse "");
                try jw.objectField("title");
                try jw.write(getNestedStr(n, &.{ nested_key, "title" }) orelse "");
                try jw.endObject();
            }
        }
    }
    try jw.endArray();
}

fn writeContentMetaJson(applied: content_size.AppliedContent, jw: *std.json.Stringify) !void {
    try jw.beginObject();
    try jw.objectField("description_truncated");
    try jw.write(applied.truncated);
    try jw.objectField("description_original_bytes");
    try jw.write(applied.original_bytes);
    try jw.objectField("description_limit_bytes");
    try jw.write(applied.limit_bytes);
    try jw.objectField("body_source");
    try jw.write(applied.body_source.asString());
    if (applied.truncated) {
        try jw.objectField("hint");
        try jw.write("description truncated for agent token budget; pass --full-content / full_content=true or higher --max-bytes before editing.");
    }
    try jw.endObject();
}

fn writeWarningsArray(warnings: []const lint.Warning, jw: *std.json.Stringify) !void {
    try jw.beginArray();
    for (warnings) |w| {
        try jw.beginObject();
        try jw.objectField("rule");
        try jw.write(w.rule);
        try jw.objectField("severity");
        try jw.write(w.severity.asString());
        try jw.objectField("message");
        try jw.write(w.message);
        try jw.objectField("line");
        try jw.write(w.line);
        try jw.endObject();
    }
    try jw.endArray();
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

fn writeStrArray(items: []const []const u8, jw: *std.json.Stringify) !void {
    try jw.beginArray();
    for (items) |s| try jw.write(s);
    try jw.endArray();
}

fn computeChangesHashHex(arena: std.mem.Allocator, changes_val: std.json.Value) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(changes_val, .{}, &out.writer);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(out.written(), &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return arena.dupe(u8, &hex);
}

fn normalizeId(arena: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (graphql.isUuid(trimmed)) return arena.dupe(u8, trimmed);
    return toUpperAlloc(arena, trimmed);
}

fn toUpperAlloc(arena: std.mem.Allocator, s: []const u8) ![]u8 {
    const out = try arena.alloc(u8, s.len);
    for (s, 0..) |ch, i| out[i] = std.ascii.toUpper(ch);
    return out;
}

fn getStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn getBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .bool => |b| b,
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

fn getNested(root: std.json.Value, path: []const []const u8) ?std.json.Value {
    var cur = root;
    for (path) |seg| {
        if (cur != .object) return null;
        cur = cur.object.get(seg) orelse return null;
    }
    return cur;
}

fn getNestedStr(root: std.json.Value, path: []const []const u8) ?[]const u8 {
    const v = getNested(root, path) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn getNestedBool(root: std.json.Value, path: []const []const u8) ?bool {
    const v = getNested(root, path) orelse return null;
    return switch (v) {
        .bool => |b| b,
        else => null,
    };
}

fn getNestedArray(root: std.json.Value, path: []const []const u8) ?[]const std.json.Value {
    const v = getNested(root, path) orelse return null;
    return switch (v) {
        .array => |a| a.items,
        else => null,
    };
}

test "Session drives pure sync lint_text and multi-step teams.list with retry" {
    const gpa = std.testing.allocator;

    // 1. Sync op (lint.text) finishes on first step with zero HTTP calls.
    const s1 = try Session.create(gpa,
        \\{"op":"lint.text","arguments":{"content":"hello\n---","fix":true}}
    );
    defer s1.destroy();
    const eff1 = try s1.step("");
    try std.testing.expect(std.mem.find(u8, eff1, "\"kind\":\"done\"") != null);
    try std.testing.expect(std.mem.find(u8, eff1, "\"fixed\":true") != null);

    // 2. Multi-step teams.list with HTTP 429 -> sleep -> HTTP 200 success!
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

test "Session enforces raw_graphql mutation guard and read_only policy" {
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
}

test "Session Phase 2: search fallback, create non-retry, explore root, plan validate, publish review/apply guard" {
    const gpa = std.testing.allocator;

    // 1. workspace.explore / is pure sync
    const se = try Session.create(gpa,
        \\{"op":"workspace.explore","arguments":{"path":"/"}}
    );
    defer se.destroy();
    const ee = try se.step("");
    try std.testing.expect(std.mem.find(u8, ee, "\"kind\":\"done\"") != null);
    try std.testing.expect(std.mem.find(u8, ee, "/projects") != null);

    // 2. search.linear falls back from searchIssues GraphQL error to searchableContent filter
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

    // 3. issues.create NEVER retries mutation on HTTP 503 (prevents duplicate issues)
    const sc = try Session.create(gpa,
        \\{"op":"issues.create","token":"lin_api_x","arguments":{"team":"LEB","title":"No dup"}}
    );
    defer sc.destroy();
    _ = try sc.step(""); // ResolveTeamByKey
    const sc_mut = try sc.step(
        \\{"responses":[{"id":1,"status":200,"headers":[],"body":"{\"data\":{\"teams\":{\"nodes\":[{\"id\":\"t-1\",\"key\":\"LEB\",\"name\":\"Lebop\",\"states\":{\"nodes\":[]},\"labels\":{\"nodes\":[]},\"projects\":{\"nodes\":[]}}]}}}"}]}
    );
    try std.testing.expect(std.mem.find(u8, sc_mut, "issueCreate") != null);
    const sc_fail = try sc.step(
        \\{"responses":[{"id":1,"status":503,"headers":[],"body":"unavailable"}]}
    );
    // Must immediately return error, NOT sleep/retry!
    try std.testing.expect(std.mem.find(u8, sc_fail, "\"kind\":\"error\"") != null);

    // 4. plan.validate pure sync
    const sp = try Session.create(gpa,
        \\{"op":"plan.validate","arguments":{"files":[{"name":"_project.md","content":"---\nname: P\nteam: LEB\n---\n"},{"name":"a.md","content":"---\ntitle: Task A\n---\n"}]}}
    );
    defer sp.destroy();
    const ep = try sp.step("");
    try std.testing.expect(std.mem.find(u8, ep, "\"valid\":true") != null);

    // 5. publish.apply rejects tampered content_hash with cas_error
    const spa = try Session.create(gpa,
        \\{"op":"publish.apply","token":"lin_api_x","arguments":{"review_id":"pub_000","content_hash":"deadbeef","confirm":true,"changes":[{"op":"update","identifier":"LEB-1","title":"X"}]}}
    );
    defer spa.destroy();
    const epa = try spa.step("");
    try std.testing.expect(std.mem.find(u8, epa, "\"cas_error\"") != null);
}

test "Session Phase 3: relation blocked_by direction swap and confirm guards" {
    const gpa = std.testing.allocator;

    // 1. relations.create with blocked_by swaps issueId <-> relatedIssueId and emits type=blocks
    const sr = try Session.create(gpa,
        \\{"op":"relations.create","token":"lin_api_x","arguments":{"identifier":"00000000-0000-0000-0000-000000000001","target":"00000000-0000-0000-0000-000000000002","type":"blocked_by"}}
    );
    defer sr.destroy();
    const er = try sr.step("");
    try std.testing.expect(std.mem.find(u8, er, "issueRelationCreate") != null);
    try std.testing.expect(std.mem.find(u8, er, "\\\"issueId\\\":\\\"00000000-0000-0000-0000-000000000002\\\"") != null);
    try std.testing.expect(std.mem.find(u8, er, "\\\"type\\\":\\\"blocks\\\"") != null);

    // 2. labels.delete enforces confirm=true
    const sl = try Session.create(gpa,
        \\{"op":"labels.delete","token":"lin_api_x","arguments":{"id":"lbl-1"}}
    );
    defer sl.destroy();
    const el = try sl.step("");
    try std.testing.expect(std.mem.find(u8, el, "\"validation_error\"") != null);
}
