const std = @import("std");
const errors = @import("errors.zig");
const json_util = @import("json_util.zig");

pub const Profile = enum {
    compact,
    core,
    full,

    pub fn parse(raw: ?[]const u8) ?Profile {
        const s = raw orelse return .core;
        if (std.mem.eql(u8, s, "compact") or std.mem.eql(u8, s, "meta")) return .compact;
        if (std.mem.eql(u8, s, "core") or std.mem.eql(u8, s, "default")) return .core;
        if (std.mem.eql(u8, s, "full") or std.mem.eql(u8, s, "extended") or std.mem.eql(u8, s, "all")) return .full;
        return null;
    }
};

pub const Safety = packed struct(u8) {
    read_only: bool,
    destructive: bool = false,
    idempotent: bool = true,
    open_world: bool = true,
    confirm_required: bool = false,
    _pad: u3 = 0,
};

pub const FieldKind = enum(u8) {
    string,
    integer,
    boolean,
    string_array,
    patch_array,
    object_array,
    any_object,
};

/// Compact 1-byte integer bounds replacing 32 bytes of `min_int: ?i64` + `max_int: ?i64` per FieldSpec.
pub const IntBounds = enum(u8) {
    none,
    priority_0_4,
    estimate_0_100,
    estimate_0_1000,
    days_0_3650,
    limit_0_10000,
    limit_1_100,
    limit_1_250,
    bytes_1_10m,

    pub fn minVal(self: IntBounds) ?i64 {
        return switch (self) {
            .none => null,
            .priority_0_4, .estimate_0_100, .estimate_0_1000, .days_0_3650, .limit_0_10000 => 0,
            .limit_1_100, .limit_1_250, .bytes_1_10m => 1,
        };
    }

    pub fn maxVal(self: IntBounds) ?i64 {
        return switch (self) {
            .none => null,
            .priority_0_4 => 4,
            .estimate_0_100, .limit_1_100 => 100,
            .estimate_0_1000 => 1000,
            .days_0_3650 => 3650,
            .limit_0_10000 => 10_000,
            .limit_1_250 => 250,
            .bytes_1_10m => 10_000_000,
        };
    }
};

pub const FieldSpec = struct {
    name: []const u8,
    kind: FieldKind,
    required: bool = false,
    bounds: IntBounds = .none,
    description: []const u8,
};

// Shared comptime FieldSpecs (deduplicated across 108 ops).
pub const F_WORKSPACE: FieldSpec = .{ .name = "workspace", .kind = .string, .description = "Optional workspace slug override." };
pub const F_CONFIRM: FieldSpec = .{ .name = "confirm", .kind = .boolean, .description = "Explicit confirmation required (true)." };
pub const F_CURSOR: FieldSpec = .{ .name = "cursor", .kind = .string, .description = "Relay pagination cursor." };
pub const F_LINT_FIX: FieldSpec = .{ .name = "lint_fix", .kind = .boolean, .description = "Auto-apply safe Linear renderer fixes." };
pub const F_LIMIT_250: FieldSpec = .{ .name = "limit", .kind = .integer, .bounds = .limit_1_250, .description = "Max items to return (1..250)." };
pub const F_MAX_BYTES: FieldSpec = .{ .name = "max_bytes", .kind = .integer, .bounds = .bytes_1_10m, .description = "Per-call UTF-8 byte cap override." };
pub const F_FULL_CONTENT: FieldSpec = .{ .name = "full_content", .kind = .boolean, .description = "Return full body without truncation." };
pub const F_INCLUDE_ARCHIVED: FieldSpec = .{ .name = "include_archived", .kind = .boolean, .description = "Include archived items." };
pub const F_TEAM_OPT: FieldSpec = .{ .name = "team", .kind = .string, .description = "Optional team key filter." };
pub const F_TEAM_REQ: FieldSpec = .{ .name = "team", .kind = .string, .required = true, .description = "Team key (e.g. LEB)." };
pub const F_IDENT_REQ: FieldSpec = .{ .name = "identifier", .kind = .string, .required = true, .description = "Issue identifier (TEAM-101) or UUID." };

pub const OpId = enum {
    teams_list,
    teams_get,
    users_viewer,
    users_list,
    workspace_explore,
    workspace_fetch,
    issues_get,
    issues_list,
    issues_create,
    issues_update,
    issues_archive,
    comments_list,
    comments_add,
    projects_list,
    projects_get,
    projects_create,
    projects_update,
    cycles_list,
    labels_list,
    labels_create,
    labels_delete,
    milestones_list,
    milestones_create,
    documents_list,
    documents_get,
    documents_create,
    initiatives_list,
    initiatives_get,
    relations_create,
    relations_delete,
    search_linear,
    history_list,
    pull_issues,
    cache_status,
    publish_review,
    publish_apply,
    plan_validate,
    lint_text,
    raw_graphql,
    meta_catalog,
    meta_schema,
    meta_call,
    // --- Full v0.1.1 103-tool parity ops ---
    issues_unarchive,
    issues_bulk_update,
    comments_update,
    comments_delete,
    relations_list,
    relations_update,
    attachments_list,
    attachments_link_url,
    attachments_update,
    attachments_delete,
    projects_delete,
    project_updates_list,
    project_updates_create,
    project_updates_update,
    project_updates_delete,
    initiatives_create,
    initiatives_update,
    initiatives_archive,
    initiatives_unarchive,
    initiatives_delete,
    initiatives_add_project,
    initiatives_remove_project,
    initiative_updates_list,
    initiative_updates_create,
    initiative_updates_update,
    initiative_updates_delete,
    documents_update,
    documents_delete,
    milestones_get,
    milestones_update,
    milestones_delete,
    cycles_get,
    cycles_update,
    cycles_archive,
    labels_update,
    views_list,
    views_get,
    views_create,
    views_update,
    views_delete,
    views_materialize,
    agent_sessions_list,
    agent_sessions_get,
    custom_fields_list,
    custom_fields_get,
    custom_fields_set,
    notifications_list,
    workflow_states_list,
    team_members_list,
    lookup_label,
    lookup_state,
    lookup_user,
    auth_refresh_whoami,
    plan_lint,
    plan_apply,
    plan_diff,
    plan_pull,
    pull_project,
    cache_push,
    cache_diff_issue,
    cache_diff_project,
    cache_gc,
    lint_files,
    auth_list_workspaces,
    auth_set_default_workspace,
    config_set_workspace_default_team,
};

pub const OpSpec = struct {
    id: OpId,
    op_name: []const u8,
    domain: []const u8,
    cli_command: []const u8,
    mcp_tool: []const u8,
    title: []const u8,
    description: []const u8,
    in_core: bool = false,
    in_compact: bool = false,
    safety: Safety,
    fields: []const FieldSpec,
};

const BASE_OPS = [_]OpSpec{
    .{
        .id = .teams_list,
        .op_name = "teams.list",
        .domain = "teams",
        .cli_command = "teams",
        .mcp_tool = "list_teams",
        .title = "List teams in the Linear workspace",
        .description = "List Linear teams with id, key, name, and description.",
        .safety = .{ .read_only = true },
        .fields = &.{F_WORKSPACE},
    },
    .{
        .id = .workspace_explore,
        .op_name = "workspace.explore",
        .domain = "workspace",
        .cli_command = "workspace explore",
        .mcp_tool = "explore_linear_workspace",
        .title = "Explore Linear workspace collections and paths",
        .description = "Browse Linear workspace roots (/, /teams, /projects, /issues, /initiatives, /documents, /cycles) with optional team and search query.",
        .in_core = true,
        .safety = .{ .read_only = true },
        .fields = &.{
            .{ .name = "path", .kind = .string, .description = "Workspace path (e.g. /, /teams, /projects, /issues, /documents)." },
            F_TEAM_OPT,
            .{ .name = "query", .kind = .string, .description = "Optional search substring filter." },
            F_LIMIT_250,
            F_CURSOR,
            F_WORKSPACE,
        },
    },
    .{
        .id = .workspace_fetch,
        .op_name = "workspace.fetch",
        .domain = "workspace",
        .cli_command = "workspace fetch",
        .mcp_tool = "fetch_linear_workspace",
        .title = "Fetch a Linear workspace item by path",
        .description = "Fetch a concrete workspace resource (/issues/<id>, /projects/<id>, /documents/<id>) with structured manifest and content policy.",
        .in_core = true,
        .safety = .{ .read_only = true },
        .fields = &.{
            .{ .name = "path", .kind = .string, .required = true, .description = "Concrete item path (/issues/LEB-1, /projects/<uuid>, /documents/<uuid>, or LEB-1)." },
            F_FULL_CONTENT,
            F_MAX_BYTES,
            F_WORKSPACE,
        },
    },
    .{
        .id = .issues_get,
        .op_name = "issues.get",
        .domain = "issues",
        .cli_command = "show",
        .mcp_tool = "get_issue",
        .title = "Get one or more Linear issues",
        .description = "Get issue(s) by TEAM-NN or UUID. Dense shell (64 KiB cap; supports per-call max_bytes, fields projection, and batched identifiers).",
        .in_core = true,
        .safety = .{ .read_only = true },
        .fields = &.{
            .{ .name = "identifier", .kind = .string, .description = "Single issue identifier (TEAM-101) or UUID." },
            .{ .name = "identifiers", .kind = .string_array, .description = "Batch of issue identifiers/UUIDs fetched in one aliased GraphQL query." },
            .{ .name = "include_comments", .kind = .boolean, .description = "Include issue comments (default false)." },
            .{ .name = "include_relations", .kind = .boolean, .description = "Include outbound/inbound relations (default false on MCP, true on CLI)." },
            F_FULL_CONTENT,
            F_MAX_BYTES,
            .{ .name = "fields", .kind = .string, .description = "Optional comma-separated projection (e.g. identifier,title,state,priority)." },
            .{ .name = "content_file", .kind = .string, .description = "Optional host path for full body export (native CLI)." },
            .{ .name = "fresh", .kind = .boolean, .description = "Bypass DO SQLite mirror and force live Linear GraphQL read." },
            F_WORKSPACE,
        },
    },
    .{
        .id = .issues_list,
        .op_name = "issues.list",
        .domain = "issues",
        .cli_command = "list",
        .mcp_tool = "list_issues",
        .title = "List Linear issues by filter",
        .description = "Filter Linear issues in one GraphQL round-trip. Dense tabular TOON output by default.",
        .in_core = true,
        .safety = .{ .read_only = true },
        .fields = &.{
            F_TEAM_OPT,
            .{ .name = "all_teams", .kind = .boolean, .description = "Query across all teams (omits team filter)." },
            .{ .name = "state", .kind = .string, .description = "Filter by exact workflow state name." },
            .{ .name = "state_type", .kind = .string, .description = "Filter by state type (triage|backlog|unstarted|started|completed|canceled)." },
            .{ .name = "project", .kind = .string, .description = "Filter by project name." },
            .{ .name = "project_id", .kind = .string, .description = "Filter by project UUID." },
            .{ .name = "assignee", .kind = .string, .description = "Assignee email or name." },
            .{ .name = "unassigned", .kind = .boolean, .description = "Only unassigned issues." },
            .{ .name = "label", .kind = .string_array, .description = "Match issues having any of these label names." },
            .{ .name = "priority", .kind = .integer, .bounds = .priority_0_4, .description = "Priority 0 (none) .. 4 (low); 1=urgent." },
            .{ .name = "search", .kind = .string, .description = "Substring match on searchableContent." },
            F_INCLUDE_ARCHIVED,
            .{ .name = "limit", .kind = .integer, .bounds = .limit_0_10000, .description = "Max issues to return (default 50)." },
            F_CURSOR,
            .{ .name = "fields", .kind = .string, .description = "Projection: default | full | comma-separated field names." },
            .{ .name = "fresh", .kind = .boolean, .description = "Bypass DO SQLite mirror and query Linear live." },
            F_WORKSPACE,
        },
    },
    .{
        .id = .issues_update,
        .op_name = "issues.update",
        .domain = "issues",
        .cli_command = "set",
        .mcp_tool = "update_issue",
        .title = "Update one or more fields on a Linear issue",
        .description = "Multi-field issue update in 1 mutation. Supports surgical description_patch ([{old,new}]), optional expected_updated_at CAS guard, and lint_fix.",
        .in_core = true,
        .safety = .{ .read_only = false },
        .fields = &.{
            F_IDENT_REQ,
            .{ .name = "title", .kind = .string, .description = "New title." },
            .{ .name = "description", .kind = .string, .description = "Full replacement markdown description." },
            .{ .name = "description_patch", .kind = .patch_array, .description = "Surgical [{old, new, replace_all?}] patches applied to existing description." },
            .{ .name = "priority", .kind = .integer, .bounds = .priority_0_4, .description = "Priority 0..4." },
            .{ .name = "estimate", .kind = .integer, .bounds = .estimate_0_1000, .description = "Point estimate." },
            .{ .name = "state_id", .kind = .string, .description = "Workflow state UUID." },
            .{ .name = "due_date", .kind = .string, .description = "Due date YYYY-MM-DD." },
            .{ .name = "expected_updated_at", .kind = .string, .description = "Optional ISO updatedAt CAS preflight guard." },
            F_LINT_FIX,
            F_WORKSPACE,
        },
    },
    .{
        .id = .issues_create,
        .op_name = "issues.create",
        .domain = "issues",
        .cli_command = "new",
        .mcp_tool = "create_issue",
        .title = "Create a new Linear issue",
        .description = "Create a Linear issue on a team with optional state, project, priority, estimate, labels, due_date, parent_id, and lint_fix.",
        .in_core = true,
        .safety = .{ .read_only = false, .idempotent = false },
        .fields = &.{
            F_TEAM_REQ,
            .{ .name = "title", .kind = .string, .required = true, .description = "Issue title." },
            .{ .name = "description", .kind = .string, .description = "Markdown description." },
            .{ .name = "state", .kind = .string, .description = "Workflow state name (resolved on team)." },
            .{ .name = "state_id", .kind = .string, .description = "Workflow state UUID." },
            .{ .name = "priority", .kind = .integer, .bounds = .priority_0_4, .description = "Priority 0..4 (1=urgent)." },
            .{ .name = "estimate", .kind = .integer, .bounds = .estimate_0_1000, .description = "Point estimate." },
            .{ .name = "project", .kind = .string, .description = "Project name (resolved on team)." },
            .{ .name = "project_id", .kind = .string, .description = "Project UUID." },
            .{ .name = "labels", .kind = .string_array, .description = "Label names to attach (resolved on team)." },
            .{ .name = "due_date", .kind = .string, .description = "Due date YYYY-MM-DD." },
            .{ .name = "parent_id", .kind = .string, .description = "Optional parent issue UUID." },
            F_LINT_FIX,
            F_WORKSPACE,
        },
    },
    .{
        .id = .issues_archive,
        .op_name = "issues.archive",
        .domain = "issues",
        .cli_command = "archive",
        .mcp_tool = "archive_issue",
        .title = "Archive a Linear issue",
        .description = "Archive a Linear issue by identifier or UUID. Requires confirm=true.",
        .safety = .{ .read_only = false, .destructive = true, .confirm_required = true },
        .fields = &.{ F_IDENT_REQ, F_CONFIRM, F_WORKSPACE },
    },
    .{
        .id = .comments_list,
        .op_name = "comments.list",
        .domain = "comments",
        .cli_command = "comment list",
        .mcp_tool = "list_comments",
        .title = "List comments on a Linear issue",
        .description = "List comments for a Linear issue with author, timestamps, body, and reply parent_id.",
        .in_core = true,
        .safety = .{ .read_only = true },
        .fields = &.{ F_IDENT_REQ, F_LIMIT_250, F_CURSOR, F_WORKSPACE },
    },
    .{
        .id = .comments_add,
        .op_name = "comments.add",
        .domain = "comments",
        .cli_command = "comment add",
        .mcp_tool = "add_comment",
        .title = "Add a comment to a Linear issue",
        .description = "Post a markdown comment (or threaded reply) to a Linear issue. Supports lint_fix.",
        .in_core = true,
        .safety = .{ .read_only = false, .idempotent = false },
        .fields = &.{
            F_IDENT_REQ,
            .{ .name = "body", .kind = .string, .required = true, .description = "Markdown comment body (non-empty)." },
            .{ .name = "parent_id", .kind = .string, .description = "Optional parent comment UUID for threaded replies." },
            F_LINT_FIX,
            F_WORKSPACE,
        },
    },
    .{
        .id = .projects_list,
        .op_name = "projects.list",
        .domain = "projects",
        .cli_command = "projects",
        .mcp_tool = "list_projects",
        .title = "List Linear projects",
        .description = "List projects for a team or across the entire workspace with pagination.",
        .in_core = true,
        .safety = .{ .read_only = true },
        .fields = &.{
            F_TEAM_OPT,
            .{ .name = "all_teams", .kind = .boolean, .description = "List across all teams." },
            .{ .name = "state", .kind = .string, .description = "Optional project state filter." },
            F_INCLUDE_ARCHIVED,
            F_LIMIT_250,
            F_CURSOR,
            F_WORKSPACE,
        },
    },
    .{
        .id = .projects_get,
        .op_name = "projects.get",
        .domain = "projects",
        .cli_command = "project view",
        .mcp_tool = "get_project",
        .title = "Get a Linear project by UUID",
        .description = "Fetch project metadata, lead, teams, description, and full content with content-size policy.",
        .in_core = true,
        .safety = .{ .read_only = true },
        .fields = &.{
            .{ .name = "id", .kind = .string, .required = true, .description = "Project UUID." },
            F_FULL_CONTENT,
            F_MAX_BYTES,
            F_WORKSPACE,
        },
    },
    .{
        .id = .search_linear,
        .op_name = "search.linear",
        .domain = "search",
        .cli_command = "search",
        .mcp_tool = "search_linear",
        .title = "Search Linear issues",
        .description = "Search issues via Linear semantic search with automatic fallback to searchableContent filter.",
        .in_core = true,
        .safety = .{ .read_only = true },
        .fields = &.{
            .{ .name = "query", .kind = .string, .required = true, .description = "Search query string." },
            F_TEAM_OPT,
            .{ .name = "limit", .kind = .integer, .bounds = .limit_1_100, .description = "Max hits to return (default 20)." },
            F_WORKSPACE,
        },
    },
    .{
        .id = .history_list,
        .op_name = "history.list",
        .domain = "history",
        .cli_command = "history",
        .mcp_tool = "list_issue_history",
        .title = "List audit history for a Linear issue",
        .description = "Flatten Linear issue history into dense tabular rows (at, actor, kind, from, to).",
        .in_core = true,
        .safety = .{ .read_only = true },
        .fields = &.{
            F_IDENT_REQ,
            .{ .name = "since", .kind = .string, .description = "Optional ISO-8601 timestamp lower bound." },
            F_LIMIT_250,
            F_CURSOR,
            F_WORKSPACE,
        },
    },
    .{
        .id = .pull_issues,
        .op_name = "pull.issues",
        .domain = "sync",
        .cli_command = "pull",
        .mcp_tool = "pull_issues",
        .title = "Hydrate a batch of Linear issues",
        .description = "Pull full metadata, description, comments, and relations for one or more issues (supports TEAM-1..TEAM-5 ranges) in one aliased query.",
        .in_core = true,
        .safety = .{ .read_only = true },
        .fields = &.{
            .{ .name = "identifiers", .kind = .string_array, .required = true, .description = "Issue identifiers, UUIDs, or TEAM-N..TEAM-M ranges." },
            .{ .name = "include_comments", .kind = .boolean, .description = "Include comments (default true)." },
            .{ .name = "include_relations", .kind = .boolean, .description = "Include relations (default true)." },
            F_FULL_CONTENT,
            F_MAX_BYTES,
            F_WORKSPACE,
        },
    },
    .{
        .id = .cache_status,
        .op_name = "cache.status",
        .domain = "sync",
        .cli_command = "status",
        .mcp_tool = "cache_status",
        .title = "Check cache freshness and remote CAS conflicts",
        .description = "Compare cached issue snapshots against live Linear updatedAt timestamps to classify clean, modified, stale, and remote_conflicts.",
        .in_core = true,
        .safety = .{ .read_only = true },
        .fields = &.{
            .{ .name = "cached_issues", .kind = .object_array, .description = "Snapshot entries [{identifier, updated_at, local_modified?}]; hydrated automatically by CLI/DO." },
            F_TEAM_OPT,
            F_WORKSPACE,
        },
    },
    .{
        .id = .publish_review,
        .op_name = "publish.review",
        .domain = "publish",
        .cli_command = "publish review",
        .mcp_tool = "review_linear_changes",
        .title = "Review staged Linear changes with Myers diff and CAS check",
        .description = "Validate staged changes/plans, compute Myers unified diffs and CAS conflicts, and mint a review_id + content_hash for guarded publish.",
        .in_core = true,
        .safety = .{ .read_only = true },
        .fields = &.{
            .{ .name = "changes", .kind = .object_array, .description = "Staged mutations [{op: update|create|comment|archive, identifier?, team?, title?, description?, priority?, estimate?, state_id?, due_date?, body?, expected_updated_at?}]." },
            .{ .name = "plan_files", .kind = .object_array, .description = "Optional declarative plan files [{name, content}] to validate." },
            F_WORKSPACE,
        },
    },
    .{
        .id = .publish_apply,
        .op_name = "publish.apply",
        .domain = "publish",
        .cli_command = "publish apply",
        .mcp_tool = "publish_linear_changes",
        .title = "Apply a reviewed batch of Linear changes",
        .description = "Verify review_id + content_hash + confirm=true and execute the reviewed mutations against Linear.",
        .in_core = true,
        .safety = .{ .read_only = false, .idempotent = false, .confirm_required = true },
        .fields = &.{
            .{ .name = "review_id", .kind = .string, .required = true, .description = "Review ID returned by review_linear_changes." },
            .{ .name = "content_hash", .kind = .string, .required = true, .description = "SHA-256 content_hash from review_linear_changes." },
            .{ .name = "confirm", .kind = .boolean, .required = true, .description = "Explicit confirmation required (true)." },
            .{ .name = "changes", .kind = .object_array, .description = "Reviewed change array (auto-hydrated by DO/CLI from saved review_id when omitted)." },
            F_WORKSPACE,
        },
    },
    .{
        .id = .plan_validate,
        .op_name = "plan.validate",
        .domain = "plan",
        .cli_command = "plan validate",
        .mcp_tool = "plan_validate",
        .title = "Validate a declarative markdown plan directory",
        .description = "Parse _project.md + *.md frontmatter, check slug/ref integrity, detect parent cycles via Kahn topo-sort, and lint markdown bodies.",
        .safety = .{ .read_only = true, .open_world = false },
        .fields = &.{
            .{ .name = "dir", .kind = .string, .description = "Local plan directory path (native CLI / stdio MCP)." },
            .{ .name = "files", .kind = .object_array, .description = "Virtual plan files [{name, content}] (works everywhere including Wasm)." },
        },
    },
    .{
        .id = .lint_text,
        .op_name = "lint.text",
        .domain = "lint",
        .cli_command = "lint --text",
        .mcp_tool = "lint_text",
        .title = "Lint markdown for Linear renderer quirks",
        .description = "Checks Linear renderer quirks (L001/L002/L003/L005/L006) and optionally applies fixpoint safe rewrites.",
        .safety = .{ .read_only = true, .open_world = false },
        .fields = &.{
            .{ .name = "content", .kind = .string, .required = true, .description = "Markdown text to lint." },
            .{ .name = "fix", .kind = .boolean, .description = "Apply safe fixes and return fixed_content + remaining warnings." },
        },
    },
    // --- Phase 3 Extended Non-Core Surface ---
    .{
        .id = .teams_get,
        .op_name = "teams.get",
        .domain = "teams",
        .cli_command = "team view",
        .mcp_tool = "get_team",
        .title = "Inspect a Linear team (states, labels, projects)",
        .description = "Fetch team metadata including workflow states, labels, and projects in one GraphQL call.",
        .safety = .{ .read_only = true },
        .fields = &.{ F_TEAM_REQ, F_WORKSPACE },
    },
    .{
        .id = .users_viewer,
        .op_name = "users.viewer",
        .domain = "users",
        .cli_command = "whoami",
        .mcp_tool = "whoami",
        .title = "Inspect authenticated Linear viewer and organization",
        .description = "Return the authenticated Linear user profile and active workspace organization.",
        .safety = .{ .read_only = true },
        .fields = &.{F_WORKSPACE},
    },
    .{
        .id = .users_list,
        .op_name = "users.list",
        .domain = "users",
        .cli_command = "users",
        .mcp_tool = "list_users",
        .title = "List Linear workspace users",
        .description = "List users in the Linear workspace with id, name, email, active, and admin flags.",
        .safety = .{ .read_only = true },
        .fields = &.{ F_LIMIT_250, F_CURSOR, F_WORKSPACE },
    },
    .{
        .id = .cycles_list,
        .op_name = "cycles.list",
        .domain = "cycles",
        .cli_command = "cycles",
        .mcp_tool = "list_cycles",
        .title = "List Linear cycles",
        .description = "List cycles filtered by team and optional active-only flag.",
        .safety = .{ .read_only = true },
        .fields = &.{
            F_TEAM_OPT,
            .{ .name = "active", .kind = .boolean, .description = "Return only active cycles." },
            F_INCLUDE_ARCHIVED,
            F_LIMIT_250,
            F_CURSOR,
            F_WORKSPACE,
        },
    },
    .{
        .id = .labels_list,
        .op_name = "labels.list",
        .domain = "labels",
        .cli_command = "labels",
        .mcp_tool = "list_labels",
        .title = "List Linear issue labels",
        .description = "List issue labels (team-scoped includes workspace-scoped labels automatically).",
        .safety = .{ .read_only = true },
        .fields = &.{
            F_TEAM_OPT,
            .{ .name = "workspace_only", .kind = .boolean, .description = "Return only workspace-scoped labels." },
            F_LIMIT_250,
            F_CURSOR,
            F_WORKSPACE,
        },
    },
    .{
        .id = .labels_create,
        .op_name = "labels.create",
        .domain = "labels",
        .cli_command = "label create",
        .mcp_tool = "create_label",
        .title = "Create a Linear issue label",
        .description = "Create a workspace-scoped or team-scoped issue label (non-retryable).",
        .safety = .{ .read_only = false, .idempotent = false },
        .fields = &.{
            .{ .name = "name", .kind = .string, .required = true, .description = "Label name." },
            F_TEAM_OPT,
            .{ .name = "color", .kind = .string, .description = "Optional hex color (e.g. #2563EB)." },
            .{ .name = "description", .kind = .string, .description = "Optional label description." },
            F_WORKSPACE,
        },
    },
    .{
        .id = .labels_delete,
        .op_name = "labels.delete",
        .domain = "labels",
        .cli_command = "label delete",
        .mcp_tool = "delete_label",
        .title = "Delete a Linear issue label",
        .description = "Delete an issue label by UUID. Requires confirm=true.",
        .safety = .{ .read_only = false, .destructive = true, .idempotent = false, .confirm_required = true },
        .fields = &.{
            .{ .name = "id", .kind = .string, .required = true, .description = "Label UUID." },
            F_CONFIRM,
            F_WORKSPACE,
        },
    },
    .{
        .id = .milestones_list,
        .op_name = "milestones.list",
        .domain = "milestones",
        .cli_command = "milestones",
        .mcp_tool = "list_milestones",
        .title = "List Linear project milestones",
        .description = "List milestones for a project UUID or across workspace.",
        .safety = .{ .read_only = true },
        .fields = &.{
            .{ .name = "project_id", .kind = .string, .description = "Optional project UUID filter." },
            F_LIMIT_250,
            F_CURSOR,
            F_WORKSPACE,
        },
    },
    .{
        .id = .milestones_create,
        .op_name = "milestones.create",
        .domain = "milestones",
        .cli_command = "milestone create",
        .mcp_tool = "create_milestone",
        .title = "Create a Linear project milestone",
        .description = "Create a milestone on a project UUID (non-retryable).",
        .safety = .{ .read_only = false, .idempotent = false },
        .fields = &.{
            .{ .name = "project_id", .kind = .string, .required = true, .description = "Project UUID." },
            .{ .name = "name", .kind = .string, .required = true, .description = "Milestone name." },
            .{ .name = "description", .kind = .string, .description = "Optional description." },
            .{ .name = "target_date", .kind = .string, .description = "Optional ISO target date (YYYY-MM-DD)." },
            F_WORKSPACE,
        },
    },
    .{
        .id = .documents_list,
        .op_name = "documents.list",
        .domain = "documents",
        .cli_command = "docs",
        .mcp_tool = "list_documents",
        .title = "List Linear documents",
        .description = "List documents with optional project filter and pagination.",
        .safety = .{ .read_only = true },
        .fields = &.{
            .{ .name = "project_id", .kind = .string, .description = "Optional project UUID filter." },
            F_INCLUDE_ARCHIVED,
            F_LIMIT_250,
            F_CURSOR,
            F_WORKSPACE,
        },
    },
    .{
        .id = .documents_get,
        .op_name = "documents.get",
        .domain = "documents",
        .cli_command = "doc view",
        .mcp_tool = "get_document",
        .title = "Get a Linear document by UUID",
        .description = "Fetch a Linear document with content-size policy.",
        .safety = .{ .read_only = true },
        .fields = &.{
            .{ .name = "id", .kind = .string, .required = true, .description = "Document UUID." },
            F_FULL_CONTENT,
            F_MAX_BYTES,
            F_WORKSPACE,
        },
    },
    .{
        .id = .documents_create,
        .op_name = "documents.create",
        .domain = "documents",
        .cli_command = "doc create",
        .mcp_tool = "create_document",
        .title = "Create a Linear document",
        .description = "Create a document scoped to a project_id or issue_id (supports lint_fix; non-retryable).",
        .safety = .{ .read_only = false, .idempotent = false },
        .fields = &.{
            .{ .name = "title", .kind = .string, .required = true, .description = "Document title." },
            .{ .name = "content", .kind = .string, .description = "Markdown document content." },
            .{ .name = "project_id", .kind = .string, .description = "Project UUID scope." },
            .{ .name = "issue_id", .kind = .string, .description = "Issue UUID or identifier scope." },
            F_LINT_FIX,
            F_WORKSPACE,
        },
    },
    .{
        .id = .initiatives_list,
        .op_name = "initiatives.list",
        .domain = "initiatives",
        .cli_command = "initiatives",
        .mcp_tool = "list_initiatives",
        .title = "List Linear initiatives",
        .description = "List workspace initiatives with status, owner, and target date.",
        .safety = .{ .read_only = true },
        .fields = &.{ F_INCLUDE_ARCHIVED, F_LIMIT_250, F_CURSOR, F_WORKSPACE },
    },
    .{
        .id = .initiatives_get,
        .op_name = "initiatives.get",
        .domain = "initiatives",
        .cli_command = "initiative view",
        .mcp_tool = "get_initiative",
        .title = "Get a Linear initiative by UUID",
        .description = "Fetch an initiative and its linked projects using Linear's archive-resilient filter query.",
        .safety = .{ .read_only = true },
        .fields = &.{
            .{ .name = "id", .kind = .string, .required = true, .description = "Initiative UUID." },
            F_WORKSPACE,
        },
    },
    .{
        .id = .relations_create,
        .op_name = "relations.create",
        .domain = "relations",
        .cli_command = "link",
        .mcp_tool = "add_relation",
        .title = "Link two Linear issues",
        .description = "Create a blocks, blocked_by, related, or duplicate relation between two issues (resolves identifiers automatically).",
        .safety = .{ .read_only = false },
        .fields = &.{
            .{ .name = "identifier", .kind = .string, .required = true, .description = "Source issue identifier (TEAM-1) or UUID." },
            .{ .name = "target", .kind = .string, .required = true, .description = "Target issue identifier (TEAM-2) or UUID." },
            .{ .name = "type", .kind = .string, .required = true, .description = "Relation kind: blocks | blocked_by | related | duplicate." },
            F_WORKSPACE,
        },
    },
    .{
        .id = .relations_delete,
        .op_name = "relations.delete",
        .domain = "relations",
        .cli_command = "unlink",
        .mcp_tool = "delete_relation",
        .title = "Delete an issue relation by UUID",
        .description = "Remove an issue relation by relation UUID. Requires confirm=true.",
        .safety = .{ .read_only = false, .destructive = true, .idempotent = false, .confirm_required = true },
        .fields = &.{
            .{ .name = "id", .kind = .string, .required = true, .description = "IssueRelation UUID." },
            F_CONFIRM,
            F_WORKSPACE,
        },
    },
    .{
        .id = .projects_create,
        .op_name = "projects.create",
        .domain = "projects",
        .cli_command = "project create",
        .mcp_tool = "create_project",
        .title = "Create a Linear project",
        .description = "Create a Linear project attached to a team key (non-retryable).",
        .safety = .{ .read_only = false, .idempotent = false },
        .fields = &.{
            F_TEAM_REQ,
            .{ .name = "name", .kind = .string, .required = true, .description = "Project name." },
            .{ .name = "description", .kind = .string, .description = "Short project summary." },
            .{ .name = "content", .kind = .string, .description = "Full project markdown content." },
            .{ .name = "state", .kind = .string, .description = "Optional status name or type (Backlog|Planned|In Progress|Completed|Canceled), resolved to statusId." },
            .{ .name = "status_id", .kind = .string, .description = "Optional Linear ProjectStatus UUID (skips name resolution)." },
            .{ .name = "start_date", .kind = .string, .description = "Optional ISO start date." },
            .{ .name = "target_date", .kind = .string, .description = "Optional ISO target date." },
            F_WORKSPACE,
        },
    },
    .{
        .id = .projects_update,
        .op_name = "projects.update",
        .domain = "projects",
        .cli_command = "project update",
        .mcp_tool = "update_project",
        .title = "Update a Linear project",
        .description = "Update metadata or markdown content on an existing project UUID.",
        .safety = .{ .read_only = false },
        .fields = &.{
            .{ .name = "id", .kind = .string, .required = true, .description = "Project UUID." },
            .{ .name = "name", .kind = .string, .description = "New project name." },
            .{ .name = "description", .kind = .string, .description = "New short summary." },
            .{ .name = "content", .kind = .string, .description = "New markdown content." },
            .{ .name = "state", .kind = .string, .description = "New status name or type (resolved to statusId)." },
            .{ .name = "status_id", .kind = .string, .description = "New Linear ProjectStatus UUID." },
            .{ .name = "start_date", .kind = .string, .description = "New start date." },
            .{ .name = "target_date", .kind = .string, .description = "New target date." },
            F_WORKSPACE,
        },
    },
    .{
        .id = .raw_graphql,
        .op_name = "raw.graphql",
        .domain = "raw",
        .cli_command = "raw",
        .mcp_tool = "raw_graphql",
        .title = "Execute raw Linear GraphQL query or guarded mutation",
        .description = "GraphQL escape hatch. Mutations require allow_mutation=true and confirm=true.",
        .in_core = true,
        .safety = .{ .read_only = false, .idempotent = false, .confirm_required = true },
        .fields = &.{
            .{ .name = "query", .kind = .string, .required = true, .description = "GraphQL document string." },
            .{ .name = "variables", .kind = .any_object, .description = "Optional GraphQL variables object." },
            .{ .name = "allow_mutation", .kind = .boolean, .description = "Explicit opt-in required for GraphQL mutations." },
            F_CONFIRM,
            F_WORKSPACE,
        },
    },
    // --- Progressive compact (3-tool) discovery profile ---
    .{
        .id = .meta_catalog,
        .op_name = "meta.catalog",
        .domain = "meta",
        .cli_command = "help",
        .mcp_tool = "lebop_catalog",
        .title = "List available lebop operations densely",
        .description = "Progressive discovery: returns dense operation catalog filtered by optional domain.",
        .in_compact = true,
        .safety = .{ .read_only = true, .open_world = false },
        .fields = &.{
            .{ .name = "domain", .kind = .string, .description = "Optional domain filter (issues, teams, lint, raw)." },
        },
    },
    .{
        .id = .meta_schema,
        .op_name = "meta.schema",
        .domain = "meta",
        .cli_command = "schema-op",
        .mcp_tool = "lebop_schema",
        .title = "Inspect JSON Schema for one lebop operation",
        .description = "Returns the exact input schema and safety annotations for a named operation or MCP tool.",
        .in_compact = true,
        .safety = .{ .read_only = true, .open_world = false },
        .fields = &.{
            .{ .name = "op", .kind = .string, .required = true, .description = "Operation id (e.g. issues.get) or MCP tool name (e.g. get_issue)." },
        },
    },
    .{
        .id = .meta_call,
        .op_name = "meta.call",
        .domain = "meta",
        .cli_command = "call",
        .mcp_tool = "lebop_call",
        .title = "Invoke any lebop operation by name",
        .description = "Universal typed dispatcher for progressive compact mode with strict schema validation.",
        .in_compact = true,
        .safety = .{ .read_only = false, .idempotent = false },
        .fields = &.{
            .{ .name = "op", .kind = .string, .required = true, .description = "Operation id or MCP tool name." },
            .{ .name = "arguments", .kind = .any_object, .description = "Arguments object validated against the operation schema." },
        },
    },
};

pub const ALL_OPS = BASE_OPS ++ @import("ops_parity_specs.zig").PARITY_OPS;

comptime {
    @setEvalBranchQuota(500_000);
    std.debug.assert(ALL_OPS.len <= std.math.maxInt(u8));
    const op_count = @typeInfo(OpId).@"enum".field_names.len;
    std.debug.assert(ALL_OPS.len == op_count);

    var seen_id: [op_count]bool = @splat(false);
    for (ALL_OPS, 0..) |op, i| {
        const slot = @backingInt(op.id);
        std.debug.assert(!seen_id[slot]);
        seen_id[slot] = true;

        std.debug.assert(op.op_name.len > 0);
        std.debug.assert(op.cli_command.len > 0);
        if (op.id != .notifications_list) {
            std.debug.assert(op.mcp_tool.len > 0);
        }

        for (ALL_OPS[0..i]) |prev| {
            std.debug.assert(!std.mem.eql(u8, prev.op_name, op.op_name));
            std.debug.assert(!std.mem.eql(u8, prev.cli_command, op.cli_command));
            if (op.mcp_tool.len > 0) {
                std.debug.assert(!std.mem.eql(u8, prev.mcp_tool, op.mcp_tool));
                std.debug.assert(!std.mem.eql(u8, prev.op_name, op.mcp_tool));
            }
            if (prev.mcp_tool.len > 0) {
                std.debug.assert(!std.mem.eql(u8, prev.mcp_tool, op.op_name));
            }
        }
    }
    for (seen_id) |present| std.debug.assert(present);
}

const OP_INDEX_MAP = blk: {
    @setEvalBranchQuota(50_000);
    var count: usize = 3;
    for (ALL_OPS) |op| {
        count += 1;
        if (op.mcp_tool.len > 0 and !std.mem.eql(u8, op.mcp_tool, op.op_name)) count += 1;
    }
    var kvs: [count]struct { []const u8, u8 } = undefined;
    var n: usize = 0;
    var viewer_idx: u8 = 0;
    var rel_idx: u8 = 0;
    var plan_idx: u8 = 0;
    for (ALL_OPS, 0..) |op, idx| {
        const idx_u8: u8 = @intCast(idx);
        kvs[n] = .{ op.op_name, idx_u8 };
        n += 1;
        if (op.mcp_tool.len > 0 and !std.mem.eql(u8, op.mcp_tool, op.op_name)) {
            kvs[n] = .{ op.mcp_tool, idx_u8 };
            n += 1;
        }
        if (op.id == .users_viewer) viewer_idx = idx_u8;
        if (op.id == .relations_create) rel_idx = idx_u8;
        if (op.id == .plan_validate) plan_idx = idx_u8;
    }
    kvs[n] = .{ "get_viewer", viewer_idx };
    kvs[n + 1] = .{ "create_relation", rel_idx };
    kvs[n + 2] = .{ "validate_plan", plan_idx };
    std.debug.assert(n + 3 == count);
    break :blk std.StaticStringMap(u8).initComptime(kvs);
};

pub fn findByOpOrTool(name: []const u8) ?*const OpSpec {
    const idx = OP_INDEX_MAP.get(name) orelse return null;
    return &ALL_OPS[idx];
}

pub fn includedInProfile(op: *const OpSpec, profile: Profile) bool {
    if (op.mcp_tool.len == 0) return false;
    return switch (profile) {
        .compact => op.in_compact,
        .core => op.in_core,
        .full => !op.in_compact,
    };
}

/// Emit JSON Schema object for one operation directly from its comptime `FieldSpec` list.
pub fn writeInputSchemaJson(op: *const OpSpec, jw: *std.json.Stringify) !void {
    var ow = json_util.ObjWriter.init(jw);
    try jw.beginObject();
    try ow.kvStr("type", "object");
    try jw.objectField("properties");
    try jw.beginObject();
    for (op.fields) |f| {
        try jw.objectField(f.name);
        try jw.beginObject();
        switch (f.kind) {
            .string => try ow.kvStr("type", "string"),
            .boolean => try ow.kvStr("type", "boolean"),
            .any_object => try ow.kvStr("type", "object"),
            .integer => {
                try ow.kvStr("type", "integer");
                try ow.kvOptInt("minimum", f.bounds.minVal());
                try ow.kvOptInt("maximum", f.bounds.maxVal());
            },
            .string_array => {
                try ow.kvStr("type", "array");
                try ow.kvRaw("items", "{\"type\":\"string\"}");
            },
            .object_array => {
                try ow.kvStr("type", "array");
                try ow.kvRaw("items", "{\"type\":\"object\"}");
            },
            .patch_array => {
                try ow.kvStr("type", "array");
                try ow.kvRaw("items", "{\"type\":\"object\",\"properties\":{\"old\":{\"type\":\"string\"},\"new\":{\"type\":\"string\"},\"replace_all\":{\"type\":\"boolean\"}},\"required\":[\"old\",\"new\"]}");
            },
        }
        try ow.kvStr("description", f.description);
        try jw.endObject();
    }
    try jw.endObject();

    var has_required = false;
    for (op.fields) |f| {
        if (f.required) {
            has_required = true;
            break;
        }
    }
    if (has_required) {
        try jw.objectField("required");
        try jw.beginArray();
        for (op.fields) |f| {
            if (f.required) try jw.write(f.name);
        }
        try jw.endArray();
    }
    try ow.kvBool("additionalProperties", false);
    try jw.endObject();
}

/// Write MCP `tools/list` tool array JSON for the given profile (optionally filtered to read-only).
pub fn writeToolsArrayJson(profile: Profile, read_only_only: bool, jw: *std.json.Stringify) !void {
    try jw.beginArray();
    for (&ALL_OPS) |*op| {
        if (!includedInProfile(op, profile)) continue;
        if (read_only_only and !op.safety.read_only) continue;
        try writeToolEntryJson(op, jw);
    }
    try jw.endArray();
}

pub fn writeToolEntryJson(op: *const OpSpec, jw: *std.json.Stringify) !void {
    var ow = json_util.ObjWriter.init(jw);
    try jw.beginObject();
    try ow.kvStr("name", op.mcp_tool);
    try ow.kvStr("title", op.title);
    try ow.kvStr("description", op.description);
    try jw.objectField("inputSchema");
    try writeInputSchemaJson(op, jw);
    try jw.objectField("annotations");
    try jw.beginObject();
    try ow.kvStr("title", op.title);
    try ow.kvBool("readOnlyHint", op.safety.read_only);
    try ow.kvBool("destructiveHint", op.safety.destructive);
    try ow.kvBool("idempotentHint", op.safety.idempotent);
    try ow.kvBool("openWorldHint", op.safety.open_world);
    try jw.endObject();
    try jw.endObject();
}

fn pushFieldIssue(
    arena: std.mem.Allocator,
    issues: *std.ArrayList(errors.IssueDetail),
    field_name: []const u8,
    code: []const u8,
    message: []const u8,
) !void {
    const p = try arena.alloc([]const u8, 1);
    p[0] = field_name;
    try issues.append(arena, .{ .code = code, .path = p, .message = message });
}

/// Strictly validate `args_val` against `op.fields`:
/// - Rejects non-object arguments
/// - Rejects unknown keys (parity with v0.1.1 `unrecognized_keys`)
/// - Checks required fields, JSON types (including `.number_string` integers), and bounds (`too_small`/`too_big`)
pub fn validateArgs(
    arena: std.mem.Allocator,
    op: *const OpSpec,
    args_val: std.json.Value,
) !?errors.LebopError {
    if (args_val != .object) {
        const issues = try arena.alloc(errors.IssueDetail, 1);
        issues[0] = .{ .code = "invalid_type", .path = &.{}, .message = "Expected arguments to be a JSON object" };
        return errors.invalidArguments(
            try json_util.concatSlices(arena, &.{ "Invalid arguments for tool ", op.mcp_tool }),
            issues,
            "pass a JSON object matching the tool input schema",
        );
    }
    const obj = args_val.object;

    // 1. Check unrecognized keys first (exact parity with envelopeValidator.ts).
    var unknown: std.ArrayList([]const u8) = .empty;
    var kit = obj.iterator();
    while (kit.next()) |entry| {
        const key = entry.key_ptr.*;
        var found = false;
        for (op.fields) |f| {
            if (std.mem.eql(u8, f.name, key)) {
                found = true;
                break;
            }
        }
        if (!found) try unknown.append(arena, key);
    }
    if (unknown.items.len > 0) {
        var list_buf: std.Io.Writer.Allocating = .init(arena);
        for (unknown.items, 0..) |k, i| {
            if (i > 0) try list_buf.writer.writeAll(", ");
            try list_buf.writer.writeByte('"');
            try list_buf.writer.writeAll(k);
            try list_buf.writer.writeByte('"');
        }
        const noun = if (unknown.items.len > 1) "keys" else "key";
        const msg = try json_util.concatSlices(arena, &.{ "Invalid arguments for tool ", op.mcp_tool, ": unrecognized ", noun, " ", list_buf.written() });
        const issues = try arena.alloc(errors.IssueDetail, unknown.items.len);
        for (unknown.items, 0..) |k, i| {
            const p = try arena.alloc([]const u8, 1);
            p[0] = k;
            issues[i] = .{
                .code = "unrecognized_keys",
                .path = p,
                .message = try json_util.concatSlices(arena, &.{ "Unrecognized key: \"", k, "\"" }),
            };
        }
        return errors.invalidArguments(
            msg,
            issues,
            "remove the listed keys (they're not in the tool's input schema). Check for typos / wrong singular-vs-plural.",
        );
    }

    // 2. Check required fields, types, and bounds (zero heap allocations on valid fields!).
    var issues: std.ArrayList(errors.IssueDetail) = .empty;
    for (op.fields) |f| {
        const val = obj.get(f.name) orelse {
            if (f.required) {
                try pushFieldIssue(arena, &issues, f.name, "invalid_type", try json_util.concatSlices(arena, &.{ "Required field \"", f.name, "\" is missing" }));
            }
            continue;
        };
        if (val == .null) {
            if (f.required) {
                try pushFieldIssue(arena, &issues, f.name, "invalid_type", try json_util.concatSlices(arena, &.{ "Required field \"", f.name, "\" cannot be null" }));
            }
            continue;
        }
        switch (f.kind) {
            .string => if (val != .string) {
                try pushFieldIssue(arena, &issues, f.name, "invalid_type", "Expected string");
            },
            .boolean => if (val != .bool) {
                try pushFieldIssue(arena, &issues, f.name, "invalid_type", "Expected boolean");
            },
            .integer => {
                const n = json_util.parseStrictInt(val) orelse {
                    try pushFieldIssue(arena, &issues, f.name, "invalid_type", "Expected integer");
                    continue;
                };
                var num_buf: [24]u8 = undefined;
                if (f.bounds.minVal()) |mn| {
                    if (n < mn) {
                        try pushFieldIssue(arena, &issues, f.name, "too_small", try json_util.concatSlices(arena, &.{ "Number must be >= ", json_util.fmtIntBuf(&num_buf, mn) }));
                    }
                }
                if (f.bounds.maxVal()) |mx| {
                    if (n > mx) {
                        try pushFieldIssue(arena, &issues, f.name, "too_big", try json_util.concatSlices(arena, &.{ "Number must be <= ", json_util.fmtIntBuf(&num_buf, mx) }));
                    }
                }
            },
            .string_array => {
                if (val != .array) {
                    try pushFieldIssue(arena, &issues, f.name, "invalid_type", "Expected array of strings");
                } else {
                    for (val.array.items) |elem| {
                        if (elem != .string) {
                            try pushFieldIssue(arena, &issues, f.name, "invalid_type", "Array elements must be strings");
                            break;
                        }
                    }
                }
            },
            .patch_array => {
                if (val != .array) {
                    try pushFieldIssue(arena, &issues, f.name, "invalid_type", "Expected array of {old, new} objects");
                } else {
                    for (val.array.items) |elem| {
                        if (elem != .object or elem.object.get("old") == null or elem.object.get("new") == null) {
                            try pushFieldIssue(arena, &issues, f.name, "invalid_type", "Each patch must be an object with string fields `old` and `new`");
                            break;
                        }
                    }
                }
            },
            .object_array => {
                if (val != .array) {
                    try pushFieldIssue(arena, &issues, f.name, "invalid_type", "Expected array of objects");
                } else {
                    for (val.array.items) |elem| {
                        if (elem != .object) {
                            try pushFieldIssue(arena, &issues, f.name, "invalid_type", "Array elements must be objects");
                            break;
                        }
                    }
                }
            },
            .any_object => if (val != .object) {
                try pushFieldIssue(arena, &issues, f.name, "invalid_type", "Expected object");
            },
        }
    }

    if (issues.items.len > 0) {
        return errors.invalidArguments(
            try json_util.concatSlices(arena, &.{ "Invalid arguments for tool ", op.mcp_tool }),
            try issues.toOwnedSlice(arena),
            "see `issues` for per-field detail (path + issue code + expected vs received)",
        );
    }
    return null;
}

test "validateArgs rejects unknown keys, floats for integer fields, and enforces bounds" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const op = findByOpOrTool("list_issues").?;

    // Unrecognized key
    const p1 = try json_util.parseValueLeaky(arena, "{\"bogus\":1}");
    const err1 = try validateArgs(arena, op, p1);
    try std.testing.expect(err1 != null);
    try std.testing.expectEqual(errors.Code.invalid_arguments, err1.?.code);
    try std.testing.expectEqualStrings("unrecognized_keys", err1.?.issues[0].code);

    // Priority out of bounds (>4) with parse_numbers=false (.number_string)
    const p2 = try json_util.parseValueLeaky(arena, "{\"priority\":9}");
    const err2 = try validateArgs(arena, op, p2);
    try std.testing.expect(err2 != null);
    try std.testing.expectEqualStrings("too_big", err2.?.issues[0].code);

    // Float rejected for integer field
    const p_flt = try json_util.parseValueLeaky(arena, "{\"priority\":2.5}");
    const err_flt = try validateArgs(arena, op, p_flt);
    try std.testing.expect(err_flt != null);
    try std.testing.expectEqualStrings("invalid_type", err_flt.?.issues[0].code);

    // Valid
    const p3 = try json_util.parseValueLeaky(arena, "{\"team\":\"LEB\",\"limit\":10,\"priority\":2}");
    const err3 = try validateArgs(arena, op, p3);
    try std.testing.expect(err3 == null);
}

test "profile counts enforce exact Core-17, Compact-3, and full 103/103 v0.1.1 parity" {
    var core_count: usize = 0;
    var compact_count: usize = 0;
    var full_count: usize = 0;
    for (&ALL_OPS) |*op| {
        if (includedInProfile(op, .core)) core_count += 1;
        if (includedInProfile(op, .compact)) compact_count += 1;
        if (includedInProfile(op, .full)) full_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 17), core_count);
    try std.testing.expectEqual(@as(usize, 3), compact_count);
    try std.testing.expectEqual(@as(usize, 104), full_count);

    // Assert aliases resolve via comptime StaticStringMap
    try std.testing.expectEqual(OpId.users_viewer, findByOpOrTool("get_viewer").?.id);
    try std.testing.expectEqual(OpId.relations_create, findByOpOrTool("create_relation").?.id);
    try std.testing.expectEqual(OpId.plan_validate, findByOpOrTool("validate_plan").?.id);

    // Assert every single one of the 103 v0.1.1 MCP tool names is present verbatim.
    const v1_tools = [_][]const u8{
        "add_comment",              "add_relation",               "archive_cycle",           "archive_initiative",        "archive_issue",
        "bulk_update_issues",       "cache_gc",                   "cache_status",            "create_document",           "create_initiative",
        "create_initiative_update", "create_issue",               "create_label",            "create_milestone",          "create_project",
        "create_project_update",    "create_view",                "delete_attachment",       "delete_comment",            "delete_label",
        "delete_milestone",         "delete_relation",            "delete_view",             "diff_issue",                "diff_project",
        "explore_linear_workspace", "fetch_linear_workspace",     "get_agent_session",       "get_cycle",                 "get_document",
        "get_initiative",           "get_issue",                  "get_issue_custom_fields", "get_milestone",             "get_project",
        "get_team",                 "get_view",                   "initiative_add_project",  "initiative_remove_project", "link_url_to_issue",
        "lint_files",               "lint_text",                  "list_agent_sessions",     "list_attachments",          "list_comments",
        "list_custom_fields",       "list_cycles",                "list_documents",          "list_initiative_updates",   "list_initiatives",
        "list_issue_history",       "list_issues",                "list_labels",             "list_milestones",           "list_project_updates",
        "list_projects",            "list_relations",             "list_team_members",       "list_teams",                "list_views",
        "list_workflow_states",     "list_workspaces",            "lookup_label_by_name",    "lookup_state_by_name",      "lookup_user_by_email",
        "materialize_view",         "plan_apply",                 "plan_diff",               "plan_lint",                 "plan_pull",
        "plan_validate",            "publish_linear_changes",     "pull_issues",             "pull_project",              "push_changes",
        "raw_graphql",              "refresh_whoami",             "review_linear_changes",   "search_linear",             "set_default_workspace",
        "set_issue_custom_field",   "set_workspace_default_team", "soft_delete_document",    "soft_delete_initiative",    "soft_delete_initiative_update",
        "soft_delete_project",      "soft_delete_project_update", "unarchive_initiative",    "unarchive_issue",           "update_attachment",
        "update_comment",           "update_cycle",               "update_document",         "update_initiative",         "update_initiative_update",
        "update_issue",             "update_label",               "update_milestone",        "update_project",            "update_project_update",
        "update_relations",         "update_view",                "whoami",
    };
    try std.testing.expectEqual(@as(usize, 103), v1_tools.len);
    for (v1_tools) |name| {
        const found = findByOpOrTool(name);
        try std.testing.expect(found != null);
        try std.testing.expectEqualStrings(name, found.?.mcp_tool);
    }
}
