const std = @import("std");
const version = @import("version.zig");
const errors = @import("errors.zig");
const ops = @import("ops.zig");
const lint = @import("lint.zig");
const diff_mod = @import("diff.zig");
const rate_limit = @import("rate_limit.zig");
const ops_extended = @import("ops_extended.zig");
const dom = @import("ops_domain.zig");

const LIST_VIEWS_QUERY =
    \\query ListViews($first: Int!, $after: String) {
    \\  customViews(first: $first, after: $after) {
    \\    nodes { id name description icon color shared updatedAt owner { id name email } }
    \\    pageInfo { hasNextPage endCursor }
    \\  }
    \\}
;

const GET_VIEW_QUERY =
    \\query GetView($id: String!) {
    \\  customView(id: $id) {
    \\    id name description icon color shared filterData updatedAt
    \\    owner { id name email }
    \\    team { id key name }
    \\  }
    \\}
;

const CREATE_VIEW_MUTATION =
    \\mutation CreateView($input: CustomViewCreateInput!) {
    \\  customViewCreate(input: $input) {
    \\    success
    \\    customView { id name description shared }
    \\  }
    \\}
;

const UPDATE_VIEW_MUTATION =
    \\mutation UpdateView($id: String!, $input: CustomViewUpdateInput!) {
    \\  customViewUpdate(id: $id, input: $input) {
    \\    success
    \\    customView { id name description shared updatedAt }
    \\  }
    \\}
;

const DELETE_VIEW_MUTATION =
    \\mutation DeleteView($id: String!) {
    \\  customViewDelete(id: $id) { success }
    \\}
;

const MATERIALIZE_ISSUES_QUERY =
    \\query MaterializeViewIssues($filter: IssueFilter, $first: Int!, $after: String) {
    \\  issues(filter: $filter, first: $first, after: $after) {
    \\    nodes { id identifier title priority url updatedAt state { name type } assignee { name email } }
    \\    pageInfo { hasNextPage endCursor }
    \\  }
    \\}
;

const LIST_AGENT_SESSIONS_QUERY =
    \\query ListAgentSessions($first: Int!, $after: String) {
    \\  agentSessions(first: $first, after: $after) {
    \\    nodes {
    \\      id status createdAt updatedAt endedAt
    \\      issue { id identifier title }
    \\      creator { id name email }
    \\    }
    \\    pageInfo { hasNextPage endCursor }
    \\  }
    \\}
;

const GET_AGENT_SESSION_QUERY =
    \\query GetAgentSession($id: String!) {
    \\  agentSession(id: $id) {
    \\    id status createdAt updatedAt endedAt plan
    \\    externalLinks { label url }
    \\    issue { id identifier title }
    \\    creator { id name email }
    \\    activities(first: 50) {
    \\      nodes {
    \\        id createdAt updatedAt ephemeral
    \\        content {
    \\          __typename
    \\          ... on AgentActivityThoughtContent { type body }
    \\          ... on AgentActivityActionContent { type action parameter result }
    \\          ... on AgentActivityResponseContent { type body }
    \\          ... on AgentActivityPromptContent { type body }
    \\          ... on AgentActivityErrorContent { type body }
    \\        }
    \\      }
    \\    }
    \\  }
    \\}
;

const LIST_NOTIFICATIONS_QUERY =
    \\query ListNotifications($first: Int!, $after: String) {
    \\  notifications(first: $first, after: $after) {
    \\    nodes {
    \\      id type readAt createdAt
    \\      ... on IssueNotification { issue { id identifier title } }
    \\      ... on ProjectNotification { project { id name } }
    \\    }
    \\    pageInfo { hasNextPage endCursor }
    \\  }
    \\}
;

const LIST_WORKFLOW_STATES_QUERY =
    \\query ListWorkflowStates($filter: WorkflowStateFilter, $first: Int!) {
    \\  workflowStates(filter: $filter, first: $first) {
    \\    nodes { id name type color position team { id key name } }
    \\  }
    \\}
;

const LIST_TEAM_MEMBERS_QUERY =
    \\query ListTeamMembers($key: String!) {
    \\  teams(filter: { key: { eq: $key } }, first: 1) {
    \\    nodes {
    \\      id key name
    \\      members(first: 250) { nodes { id name displayName email active admin } }
    \\    }
    \\  }
    \\}
;

const LOOKUP_LABEL_QUERY =
    \\query LookupLabel($first: Int!) {
    \\  issueLabels(first: $first) {
    \\    nodes { id name color description team { id key } }
    \\  }
    \\}
;

const LOOKUP_USER_QUERY =
    \\query LookupUser($email: String!) {
    \\  users(filter: { email: { eqIgnoreCase: $email } }, first: 5) {
    \\    nodes { id name displayName email active admin }
    \\  }
    \\}
;

const PULL_PROJECT_QUERY =
    \\query PullProject($id: String!, $first: Int!) {
    \\  project(id: $id) {
    \\    id name description content icon status { id name type } url startDate targetDate updatedAt
    \\    issues(first: $first) {
    \\      nodes {
    \\        id identifier title description priority estimate dueDate url updatedAt
    \\        state { id name type }
    \\        assignee { name email }
    \\        labels { nodes { name } }
    \\      }
    \\    }
    \\  }
    \\}
;

const DIFF_ISSUE_QUERY =
    \\query DiffIssueRemote($id: String!) {
    \\  issue(id: $id) { id identifier title description updatedAt }
    \\}
;

const DIFF_PROJECT_QUERY =
    \\query DiffProjectRemote($id: String!) {
    \\  project(id: $id) { id name description content updatedAt }
    \\}
;

pub fn start(
    arena: std.mem.Allocator,
    op_id: ops.OpId,
    args: std.json.ObjectMap,
    is_mcp: bool,
    workspace: ?[]const u8,
) !?dom.DomainAction {
    switch (op_id) {
        .views_list => {
            var vo: std.Io.Writer.Allocating = .init(arena);
            var vw: std.json.Stringify = .{ .writer = &vo.writer };
            try vw.beginObject();
            try vw.objectField("first");
            try vw.write(dom.getInt(args, "limit") orelse 50);
            if (dom.getStr(args, "cursor")) |c| {
                try vw.objectField("after");
                try vw.write(c);
            }
            try vw.endObject();
            return dom.gql(LIST_VIEWS_QUERY, vo.written(), true, 0);
        },
        .views_get => return dom.gql(GET_VIEW_QUERY, try dom.idVars(arena, dom.getStr(args, "id") orelse ""), true, 0),
        .views_create => {
            var vo: std.Io.Writer.Allocating = .init(arena);
            var vw: std.json.Stringify = .{ .writer = &vo.writer };
            try vw.beginObject();
            try vw.objectField("input");
            try vw.beginObject();
            try vw.objectField("name");
            try vw.write(dom.getStr(args, "name") orelse "");
            if (dom.getStr(args, "description")) |v| {
                try vw.objectField("description");
                try vw.write(v);
            }
            if (dom.getStr(args, "team_id")) |v| {
                try vw.objectField("teamId");
                try vw.write(v);
            }
            if (dom.getBool(args, "shared")) |v| {
                try vw.objectField("shared");
                try vw.write(v);
            }
            if (args.get("filter_data")) |fd| {
                if (fd == .object) {
                    try vw.objectField("filterData");
                    try vw.write(fd);
                }
            }
            try vw.endObject();
            try vw.endObject();
            return dom.gql(CREATE_VIEW_MUTATION, vo.written(), false, 0);
        },
        .views_update => {
            var vo: std.Io.Writer.Allocating = .init(arena);
            var vw: std.json.Stringify = .{ .writer = &vo.writer };
            try vw.beginObject();
            try vw.objectField("id");
            try vw.write(dom.getStr(args, "id") orelse "");
            try vw.objectField("input");
            try vw.beginObject();
            var n: usize = 0;
            if (dom.getStr(args, "name")) |v| {
                try vw.objectField("name");
                try vw.write(v);
                n += 1;
            }
            if (dom.getStr(args, "description")) |v| {
                try vw.objectField("description");
                try vw.write(v);
                n += 1;
            }
            if (dom.getBool(args, "shared")) |v| {
                try vw.objectField("shared");
                try vw.write(v);
                n += 1;
            }
            if (args.get("filter_data")) |fd| {
                if (fd == .object) {
                    try vw.objectField("filterData");
                    try vw.write(fd);
                    n += 1;
                }
            }
            try vw.endObject();
            try vw.endObject();
            if (n == 0) return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .validation_error, "no view update fields provided", null) } };
            return dom.gql(UPDATE_VIEW_MUTATION, vo.written(), true, 0);
        },
        .views_delete => {
            if (!(dom.getBool(args, "confirm") orelse false)) return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .validation_error, "delete_view requires confirm=true", "pass --yes / confirm=true") } };
            return dom.gql(DELETE_VIEW_MUTATION, try dom.idVars(arena, dom.getStr(args, "id") orelse ""), false, 0);
        },
        .views_materialize => return dom.gql(GET_VIEW_QUERY, try dom.idVars(arena, dom.getStr(args, "id") orelse ""), true, 1),
        .agent_sessions_list => {
            var vo: std.Io.Writer.Allocating = .init(arena);
            var vw: std.json.Stringify = .{ .writer = &vo.writer };
            try vw.beginObject();
            try vw.objectField("first");
            try vw.write(dom.getInt(args, "limit") orelse 25);
            if (dom.getStr(args, "cursor")) |c| {
                try vw.objectField("after");
                try vw.write(c);
            }
            try vw.endObject();
            return dom.gql(LIST_AGENT_SESSIONS_QUERY, vo.written(), true, 0);
        },
        .agent_sessions_get => return dom.gql(GET_AGENT_SESSION_QUERY, try dom.idVars(arena, dom.getStr(args, "id") orelse ""), true, 0),
        .custom_fields_list, .custom_fields_get, .custom_fields_set => {
            return .{ .done = .{
                .is_error = true,
                .json = try dom.errJson(
                    arena,
                    !is_mcp,
                    .validation_error,
                    "Linear public GraphQL API does not currently expose issueFields/custom field roots on this workspace",
                    "verify workspace custom field API availability via `raw_graphql` or Linear changelog",
                ),
            } };
        },
        .notifications_list => {
            var vo: std.Io.Writer.Allocating = .init(arena);
            var vw: std.json.Stringify = .{ .writer = &vo.writer };
            try vw.beginObject();
            try vw.objectField("first");
            try vw.write(dom.getInt(args, "limit") orelse 25);
            if (dom.getStr(args, "cursor")) |c| {
                try vw.objectField("after");
                try vw.write(c);
            }
            try vw.endObject();
            return dom.gql(LIST_NOTIFICATIONS_QUERY, vo.written(), true, 0);
        },
        .workflow_states_list, .lookup_state => {
            var vo: std.Io.Writer.Allocating = .init(arena);
            var vw: std.json.Stringify = .{ .writer = &vo.writer };
            try vw.beginObject();
            try vw.objectField("first");
            try vw.write(dom.getInt(args, "limit") orelse 100);
            if (dom.getStr(args, "team")) |tk| {
                const up = try dom.toUpper(arena, tk);
                try vw.objectField("filter");
                try vw.beginObject();
                try vw.objectField("team");
                try vw.beginObject();
                try vw.objectField("key");
                try vw.beginObject();
                try vw.objectField("eq");
                try vw.write(up);
                try vw.endObject();
                try vw.endObject();
                try vw.endObject();
            }
            try vw.endObject();
            return dom.gql(LIST_WORKFLOW_STATES_QUERY, vo.written(), true, 0);
        },
        .team_members_list => {
            const up = try dom.toUpper(arena, dom.getStr(args, "team") orelse "");
            var vo: std.Io.Writer.Allocating = .init(arena);
            var vw: std.json.Stringify = .{ .writer = &vo.writer };
            try vw.beginObject();
            try vw.objectField("key");
            try vw.write(up);
            try vw.endObject();
            return dom.gql(LIST_TEAM_MEMBERS_QUERY, vo.written(), true, 0);
        },
        .lookup_label => return dom.gql(LOOKUP_LABEL_QUERY, "{\"first\":250}", true, 0),
        .lookup_user => {
            var vo: std.Io.Writer.Allocating = .init(arena);
            var vw: std.json.Stringify = .{ .writer = &vo.writer };
            try vw.beginObject();
            try vw.objectField("email");
            try vw.write(dom.getStr(args, "email") orelse "");
            try vw.endObject();
            return dom.gql(LOOKUP_USER_QUERY, vo.written(), true, 0);
        },
        .auth_refresh_whoami => return dom.gql(ops_extended.VIEWER_QUERY, null, true, 0),
        .pull_project => {
            var vo: std.Io.Writer.Allocating = .init(arena);
            var vw: std.json.Stringify = .{ .writer = &vo.writer };
            try vw.beginObject();
            try vw.objectField("id");
            try vw.write(dom.getStr(args, "project_id") orelse "");
            try vw.objectField("first");
            try vw.write(dom.getInt(args, "limit") orelse 100);
            try vw.endObject();
            return dom.gql(PULL_PROJECT_QUERY, vo.written(), true, 0);
        },
        .plan_lint => {
            const fv = args.get("files") orelse {
                return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .validation_error, "plan_lint requires `files` (or `dir` on native host)", "pass `files: [{name, content}]` in remote/Wasm mode, or run locally via CLI/stdio MCP") } };
            };
            if (fv != .array) return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .validation_error, "`files` must be an array", null) } };
            const do_fix = dom.getBool(args, "fix") orelse false;
            var total_warns: usize = 0;
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("schema_version");
            try jw.write(version.SCHEMA_VERSION);
            try jw.objectField("results");
            try jw.beginArray();
            for (fv.array.items) |elem| {
                if (elem != .object) continue;
                const name = dom.getStr(elem.object, "name") orelse "";
                const content = dom.getStr(elem.object, "content") orelse "";
                const lr = try lint.lintMarkdown(arena, content, do_fix);
                total_warns += lr.warnings.len;
                try jw.beginObject();
                try jw.objectField("name");
                try jw.write(name);
                try jw.objectField("warning_count");
                try jw.write(lr.warnings.len);
                try jw.objectField("fixed_count");
                try jw.write(lr.fixed_count);
                if (lr.fixed_text) |ft| {
                    try jw.objectField("fixed_content");
                    try jw.write(ft);
                }
                try jw.endObject();
            }
            try jw.endArray();
            try jw.objectField("total_warnings");
            try jw.write(total_warns);
            try jw.endObject();
            return .{ .done = .{ .is_error = false, .json = out.written() } };
        },
        .cache_diff_issue => return dom.gql(DIFF_ISSUE_QUERY, try dom.idVars(arena, dom.getStr(args, "identifier") orelse ""), true, 0),
        .cache_diff_project => return dom.gql(DIFF_PROJECT_QUERY, try dom.idVars(arena, dom.getStr(args, "project_id") orelse ""), true, 0),
        .auth_list_workspaces => {
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("schema_version");
            try jw.write(version.SCHEMA_VERSION);
            try jw.objectField("workspaces");
            try jw.beginArray();
            if (workspace) |ws| try jw.write(ws);
            try jw.endArray();
            try jw.objectField("default");
            if (workspace) |ws| try jw.write(ws) else try jw.write(null);
            try jw.endObject();
            return .{ .done = .{ .is_error = false, .json = out.written() } };
        },
        .plan_apply, .plan_diff, .plan_pull, .cache_push, .cache_gc, .lint_files, .auth_set_default_workspace, .config_set_workspace_default_team => {
            return .{ .done = .{
                .is_error = true,
                .json = try dom.errJson(
                    arena,
                    !is_mcp,
                    .validation_error,
                    "local filesystem/config operation requires native CLI or local stdio MCP host",
                    "in remote/Cloudflare mode use stateless alternatives (`lint_text`, `review_linear_changes`, `publish_linear_changes`, `update_issue`)",
                ),
            } };
        },
        else => return null,
    }
}

pub fn finish(
    arena: std.mem.Allocator,
    op_id: ops.OpId,
    stage: u8,
    args: std.json.ObjectMap,
    body: []const u8,
    is_mcp: bool,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) !?dom.DomainAction {
    switch (op_id) {
        .views_list => return try dom.formatConnection(arena, body, "customViews", "views", is_mcp, telemetry, workspace),
        .views_get => return try dom.formatSingle(arena, body, "customView", "view", is_mcp, telemetry, workspace),
        .views_create => return try dom.formatMutation(arena, body, "customViewCreate", "customView", "view", is_mcp, telemetry, workspace),
        .views_update => return try dom.formatMutation(arena, body, "customViewUpdate", "customView", "view", is_mcp, telemetry, workspace),
        .views_delete => return try dom.formatMutation(arena, body, "customViewDelete", null, "", is_mcp, telemetry, workspace),
        .views_materialize => {
            if (stage == 1) {
                const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
                const cv = dom.getNested(parsed, &.{ "data", "customView" }) orelse return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .not_found, "custom view not found", null) } };
                if (cv != .object) return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .not_found, "custom view not found", null) } };
                var vo: std.Io.Writer.Allocating = .init(arena);
                var vw: std.json.Stringify = .{ .writer = &vo.writer };
                try vw.beginObject();
                try vw.objectField("first");
                try vw.write(dom.getInt(args, "limit") orelse 50);
                if (dom.getStr(args, "cursor")) |c| {
                    try vw.objectField("after");
                    try vw.write(c);
                }
                if (cv.object.get("filterData")) |fd| {
                    if (fd == .object) {
                        try vw.objectField("filter");
                        try vw.write(fd);
                    }
                }
                try vw.endObject();
                return dom.gql(MATERIALIZE_ISSUES_QUERY, vo.written(), true, 2);
            }
            return try dom.formatConnection(arena, body, "issues", "issues", is_mcp, telemetry, workspace);
        },
        .agent_sessions_list => {
            const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
            const nodes = dom.getNestedArr(parsed, &.{ "data", "agentSessions", "nodes" }) orelse &.{};
            const want_status = dom.getStr(args, "status");
            const want_issue = dom.getStr(args, "issue_id");
            var filtered: std.ArrayList(std.json.Value) = .empty;
            for (nodes) |n| {
                if (n != .object) continue;
                if (want_status) |ws| {
                    const st = dom.getStr(n.object, "status") orelse "";
                    if (!std.ascii.eqlIgnoreCase(st, ws)) continue;
                }
                if (want_issue) |wi| {
                    const iid = dom.getNestedStr(n, &.{ "issue", "id" }) orelse "";
                    const ident = dom.getNestedStr(n, &.{ "issue", "identifier" }) orelse "";
                    if (!std.mem.eql(u8, iid, wi) and !std.ascii.eqlIgnoreCase(ident, wi)) continue;
                }
                try filtered.append(arena, n);
            }
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("schema_version");
            try jw.write(version.SCHEMA_VERSION);
            try jw.objectField("count");
            try jw.write(filtered.items.len);
            try jw.objectField("agent_sessions");
            try jw.beginArray();
            for (filtered.items) |item| try jw.write(item);
            try jw.endArray();
            try telemetry.writeMetaJson(workspace, &jw);
            try jw.endObject();
            return .{ .done = .{ .is_error = false, .json = out.written() } };
        },
        .agent_sessions_get => return try dom.formatSingle(arena, body, "agentSession", "agent_session", is_mcp, telemetry, workspace),
        .notifications_list => return try dom.formatConnection(arena, body, "notifications", "notifications", is_mcp, telemetry, workspace),
        .workflow_states_list => return try dom.formatConnection(arena, body, "workflowStates", "states", is_mcp, telemetry, workspace),
        .team_members_list => {
            const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
            const tnodes = dom.getNestedArr(parsed, &.{ "data", "teams", "nodes" }) orelse &.{};
            if (tnodes.len == 0 or tnodes[0] != .object) return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .not_found, "team not found", null) } };
            const members = dom.getNestedArr(tnodes[0], &.{ "members", "nodes" }) orelse &.{};
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("schema_version");
            try jw.write(version.SCHEMA_VERSION);
            try jw.objectField("team");
            try jw.write(dom.getStr(tnodes[0].object, "key") orelse "");
            try jw.objectField("count");
            try jw.write(members.len);
            try jw.objectField("members");
            try jw.beginArray();
            for (members) |m| try jw.write(m);
            try jw.endArray();
            try telemetry.writeMetaJson(workspace, &jw);
            try jw.endObject();
            return .{ .done = .{ .is_error = false, .json = out.written() } };
        },
        .lookup_label => {
            const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
            const nodes = dom.getNestedArr(parsed, &.{ "data", "issueLabels", "nodes" }) orelse &.{};
            const want = dom.getStr(args, "name") orelse "";
            const team_opt = dom.getStr(args, "team");
            for (nodes) |n| {
                if (n != .object) continue;
                const nm = dom.getStr(n.object, "name") orelse continue;
                if (!std.ascii.eqlIgnoreCase(nm, want)) continue;
                if (team_opt) |tk| {
                    if (dom.getNestedStr(n, &.{ "team", "key" })) |ntk| {
                        if (!std.ascii.eqlIgnoreCase(ntk, tk)) continue;
                    }
                }
                var out: std.Io.Writer.Allocating = .init(arena);
                var jw: std.json.Stringify = .{ .writer = &out.writer };
                try jw.beginObject();
                try jw.objectField("schema_version");
                try jw.write(version.SCHEMA_VERSION);
                try jw.objectField("label");
                try jw.write(n);
                try telemetry.writeMetaJson(workspace, &jw);
                try jw.endObject();
                return .{ .done = .{ .is_error = false, .json = out.written() } };
            }
            return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .not_found, try std.fmt.allocPrint(arena, "label not found: {s}", .{want}), null) } };
        },
        .lookup_state => {
            const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
            const nodes = dom.getNestedArr(parsed, &.{ "data", "workflowStates", "nodes" }) orelse &.{};
            const want = dom.getStr(args, "name") orelse "";
            for (nodes) |n| {
                if (n != .object) continue;
                const nm = dom.getStr(n.object, "name") orelse continue;
                if (!std.ascii.eqlIgnoreCase(nm, want)) continue;
                var out: std.Io.Writer.Allocating = .init(arena);
                var jw: std.json.Stringify = .{ .writer = &out.writer };
                try jw.beginObject();
                try jw.objectField("schema_version");
                try jw.write(version.SCHEMA_VERSION);
                try jw.objectField("state");
                try jw.write(n);
                try telemetry.writeMetaJson(workspace, &jw);
                try jw.endObject();
                return .{ .done = .{ .is_error = false, .json = out.written() } };
            }
            return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .not_found, try std.fmt.allocPrint(arena, "workflow state not found: {s}", .{want}), null) } };
        },
        .lookup_user => {
            const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
            const nodes = dom.getNestedArr(parsed, &.{ "data", "users", "nodes" }) orelse &.{};
            if (nodes.len == 0) return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .not_found, "user not found for email", null) } };
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("schema_version");
            try jw.write(version.SCHEMA_VERSION);
            try jw.objectField("user");
            try jw.write(nodes[0]);
            try telemetry.writeMetaJson(workspace, &jw);
            try jw.endObject();
            return .{ .done = .{ .is_error = false, .json = out.written() } };
        },
        .auth_refresh_whoami => {
            const j = try ops_extended.formatViewer(arena, body, telemetry, workspace);
            return .{ .done = .{ .is_error = false, .json = j } };
        },
        .pull_project => {
            const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
            const proj = dom.getNested(parsed, &.{ "data", "project" }) orelse return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .not_found, "project not found", null) } };
            if (proj != .object) return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .not_found, "project not found", null) } };
            const issues = dom.getNestedArr(proj, &.{ "issues", "nodes" }) orelse &.{};
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("schema_version");
            try jw.write(version.SCHEMA_VERSION);
            try jw.objectField("project");
            try jw.write(proj);
            try jw.objectField("count");
            try jw.write(issues.len);
            try jw.objectField("issues");
            try jw.beginArray();
            for (issues) |iss| try jw.write(iss);
            try jw.endArray();
            try telemetry.writeMetaJson(workspace, &jw);
            try jw.endObject();
            return .{ .done = .{ .is_error = false, .json = out.written() } };
        },
        .cache_diff_issue => {
            const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
            const iss = dom.getNested(parsed, &.{ "data", "issue" }) orelse return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .not_found, "issue not found", null) } };
            if (iss != .object) return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .not_found, "issue not found", null) } };
            const remote = dom.getStr(iss.object, "description") orelse "";
            const local = dom.getStr(args, "local_description") orelse remote;
            const ident = dom.getStr(iss.object, "identifier") orelse "";
            const patch_opt = try diff_mod.createUnifiedPatch(arena, "remote", "local", remote, local, null, null, 3);
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("schema_version");
            try jw.write(version.SCHEMA_VERSION);
            try jw.objectField("identifier");
            try jw.write(ident);
            try jw.objectField("changed");
            try jw.write(patch_opt != null);
            try jw.objectField("diff");
            try jw.write(patch_opt orelse "");
            try telemetry.writeMetaJson(workspace, &jw);
            try jw.endObject();
            return .{ .done = .{ .is_error = false, .json = out.written() } };
        },
        .cache_diff_project => {
            const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
            const proj = dom.getNested(parsed, &.{ "data", "project" }) orelse return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .not_found, "project not found", null) } };
            if (proj != .object) return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .not_found, "project not found", null) } };
            const remote = dom.getStr(proj.object, "content") orelse dom.getStr(proj.object, "description") orelse "";
            const local = dom.getStr(args, "local_content") orelse remote;
            const patch_opt = try diff_mod.createUnifiedPatch(arena, "remote", "local", remote, local, null, null, 3);
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("schema_version");
            try jw.write(version.SCHEMA_VERSION);
            try jw.objectField("project_id");
            try jw.write(dom.getStr(proj.object, "id") orelse "");
            try jw.objectField("changed");
            try jw.write(patch_opt != null);
            try jw.objectField("diff");
            try jw.write(patch_opt orelse "");
            try telemetry.writeMetaJson(workspace, &jw);
            try jw.endObject();
            return .{ .done = .{ .is_error = false, .json = out.written() } };
        },
        else => return null,
    }
}
