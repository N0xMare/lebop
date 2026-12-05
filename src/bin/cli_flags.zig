const std = @import("std");
const core = @import("lebop_core");
const ju = core.json_util;

pub const FlagKind = enum {
    str,
    file_str,
    int,
    bool_true,
    bool_false,
    str_array,
    json_obj,
    noop,
};

pub const FlagSpec = struct {
    long: []const u8,
    short: ?[]const u8 = null,
    alias: ?[]const u8 = null,
    field: []const u8,
    kind: FlagKind,
    required: bool = false,
    default_bool: ?bool = null,
    default_int: ?i64 = null,
    default_str: ?[]const u8 = null,

    pub fn matches(self: FlagSpec, arg: []const u8) bool {
        if (std.mem.eql(u8, arg, self.long)) return true;
        if (self.short) |s| if (std.mem.eql(u8, arg, s)) return true;
        if (self.alias) |a| if (std.mem.eql(u8, arg, a)) return true;
        return false;
    }
};

pub const PosSpec = struct {
    field: []const u8,
    required: bool = true,
};

pub const SubMode = enum {
    /// Top-level command with no subcommand (e.g. `list`, `archive`, `teams`).
    none,
    /// Requires `sub` or `sub_alias` as `args[0]` (e.g. `comment add`, `milestone delete`).
    required,
    /// Matches `sub`/`sub_alias`, OR matches when `args.len == 0` (e.g. `auth`, `view`, `agent-session`, `custom-field`).
    default_empty,
    /// Matches `sub`/`sub_alias` (consuming `args[0]`), OR falls back passing all `args` (e.g. `project <ID>`, `team <KEY>`, `relations <ID>`).
    optional,
};

pub const CmdSpec = struct {
    cmd: []const u8,
    cmd_alias: ?[]const u8 = null,
    sub: ?[]const u8 = null,
    sub_alias: ?[]const u8 = null,
    sub_mode: SubMode = .none,
    op_name: []const u8,
    pos: []const PosSpec = &.{},
    variadic_field: ?[]const u8 = null,
    variadic_required: bool = false,
    flags: []const FlagSpec = &.{},
    team_field: ?[]const u8 = null,
    team_env_fallback: bool = false,
    team_required: bool = false,
    force_local: bool = false,

    fn cmdMatches(self: CmdSpec, name: []const u8) bool {
        if (std.mem.eql(u8, self.cmd, name)) return true;
        if (self.cmd_alias) |a| if (std.mem.eql(u8, a, name)) return true;
        return false;
    }

    fn subMatches(self: CmdSpec, name: []const u8) bool {
        if (self.sub) |s| if (std.mem.eql(u8, s, name)) return true;
        if (self.sub_alias) |a| if (std.mem.eql(u8, a, name)) return true;
        return false;
    }
};

pub const DeclarativeResult = struct {
    op_name: []const u8,
    args_json: []const u8,
    force_local: bool = false,
};

// ---------------------------------------------------------------------------
// Shared comptime FlagSpecs & PosSpecs
// ---------------------------------------------------------------------------

pub const F_TEAM: FlagSpec = .{ .long = "--team", .field = "team", .kind = .str };
pub const F_LIMIT: FlagSpec = .{ .long = "--limit", .short = "-n", .field = "limit", .kind = .int };
pub const F_CURSOR: FlagSpec = .{ .long = "--cursor", .field = "cursor", .kind = .str };
pub const F_ALL_TEAMS: FlagSpec = .{ .long = "--all-teams", .field = "all_teams", .kind = .bool_true };
pub const F_ARCHIVED: FlagSpec = .{ .long = "--include-archived", .field = "include_archived", .kind = .bool_true };
pub const F_LINT_FIX: FlagSpec = .{ .long = "--lint-fix", .field = "lint_fix", .kind = .bool_true };
pub const F_CONFIRM: FlagSpec = .{ .long = "--yes", .short = "-y", .alias = "--confirm", .field = "confirm", .kind = .bool_true, .default_bool = false };
pub const F_CONFIRM_OPT: FlagSpec = .{ .long = "--yes", .short = "-y", .alias = "--confirm", .field = "confirm", .kind = .bool_true };
pub const F_DRY_RUN: FlagSpec = .{ .long = "--dry-run", .field = "dry_run", .kind = .bool_true, .default_bool = false };
pub const F_FULL: FlagSpec = .{ .long = "--full-content", .field = "full_content", .kind = .bool_true, .default_bool = false };
pub const F_MAX_BYTES: FlagSpec = .{ .long = "--max-bytes", .field = "max_bytes", .kind = .int };
pub const F_NAME: FlagSpec = .{ .long = "--name", .field = "name", .kind = .str };
pub const F_NAME_REQ: FlagSpec = .{ .long = "--name", .field = "name", .kind = .str, .required = true };
pub const F_TITLE: FlagSpec = .{ .long = "--title", .short = "-t", .field = "title", .kind = .str };
pub const F_TITLE_REQ: FlagSpec = .{ .long = "--title", .short = "-t", .field = "title", .kind = .str, .required = true };
pub const F_DESC: FlagSpec = .{ .long = "--description", .short = "-d", .field = "description", .kind = .str };
pub const F_DESC_FILE: FlagSpec = .{ .long = "--description-file", .field = "description", .kind = .file_str };
pub const F_BODY: FlagSpec = .{ .long = "--body", .short = "-b", .field = "body", .kind = .str };
pub const F_BODY_REQ: FlagSpec = .{ .long = "--body", .short = "-b", .field = "body", .kind = .str, .required = true };
pub const F_BODY_FILE: FlagSpec = .{ .long = "--body-file", .field = "body", .kind = .file_str };
pub const F_CONTENT: FlagSpec = .{ .long = "--content", .field = "content", .kind = .str };
pub const F_CONTENT_FILE: FlagSpec = .{ .long = "--content-file", .field = "content", .kind = .file_str };
pub const F_STATE: FlagSpec = .{ .long = "--state", .field = "state", .kind = .str };
pub const F_STATE_ID: FlagSpec = .{ .long = "--state-id", .field = "state_id", .kind = .str };
pub const F_STATUS: FlagSpec = .{ .long = "--status", .field = "status", .kind = .str };
pub const F_STATUS_ID: FlagSpec = .{ .long = "--status-id", .field = "status_id", .kind = .str };
pub const F_HEALTH: FlagSpec = .{ .long = "--health", .field = "health", .kind = .str };
pub const F_PRIORITY: FlagSpec = .{ .long = "--priority", .short = "-p", .field = "priority", .kind = .int };
pub const F_ESTIMATE: FlagSpec = .{ .long = "--estimate", .field = "estimate", .kind = .int };
pub const F_DUE_DATE: FlagSpec = .{ .long = "--due-date", .field = "due_date", .kind = .str };
pub const F_START_DATE: FlagSpec = .{ .long = "--start-date", .field = "start_date", .kind = .str };
pub const F_TARGET_DATE: FlagSpec = .{ .long = "--target-date", .field = "target_date", .kind = .str };
pub const F_STARTS_AT: FlagSpec = .{ .long = "--starts-at", .field = "starts_at", .kind = .str };
pub const F_ENDS_AT: FlagSpec = .{ .long = "--ends-at", .field = "ends_at", .kind = .str };
pub const F_COLOR: FlagSpec = .{ .long = "--color", .field = "color", .kind = .str };
pub const F_ICON: FlagSpec = .{ .long = "--icon", .field = "icon", .kind = .str };
pub const F_PROJECT: FlagSpec = .{ .long = "--project", .field = "project", .kind = .str };
pub const F_PROJECT_ID: FlagSpec = .{ .long = "--project-id", .field = "project_id", .kind = .str };
pub const F_PROJECT_ID_REQ: FlagSpec = .{ .long = "--project-id", .field = "project_id", .kind = .str, .required = true };
pub const F_INITIATIVE_ID: FlagSpec = .{ .long = "--initiative-id", .field = "initiative_id", .kind = .str };
pub const F_PARENT_ID: FlagSpec = .{ .long = "--parent-id", .field = "parent_id", .kind = .str };
pub const F_OWNER_ID: FlagSpec = .{ .long = "--owner-id", .field = "owner_id", .kind = .str };
pub const F_TEAM_ID: FlagSpec = .{ .long = "--team-id", .field = "team_id", .kind = .str };
pub const F_ISSUE_ID: FlagSpec = .{ .long = "--issue-id", .short = "--issue", .field = "issue_id", .kind = .str };
pub const F_ASSIGNEE_ID: FlagSpec = .{ .long = "--assignee-id", .field = "assignee_id", .kind = .str };
pub const F_CYCLE_ID: FlagSpec = .{ .long = "--cycle-id", .field = "cycle_id", .kind = .str };
pub const F_SHARED: FlagSpec = .{ .long = "--shared", .field = "shared", .kind = .bool_true };
pub const F_FILTER_DATA: FlagSpec = .{ .long = "--filter-json", .short = "--filter-data", .field = "filter_data", .kind = .json_obj };
pub const F_FIELDS: FlagSpec = .{ .long = "--fields", .field = "fields", .kind = .str };
pub const F_FRESH: FlagSpec = .{ .long = "--fresh", .field = "fresh", .kind = .bool_true };

pub const POS_ID: []const PosSpec = &.{.{ .field = "id" }};
pub const POS_IDENT: []const PosSpec = &.{.{ .field = "identifier" }};
const POS_DIR: []const PosSpec = &.{.{ .field = "dir" }};
const POS_NAME: []const PosSpec = &.{.{ .field = "name" }};
const POS_TEAM_OPT: []const PosSpec = &.{.{ .field = "team", .required = false }};
const FL_CONFIRM: []const FlagSpec = &.{F_CONFIRM};
const FL_PAGE: []const FlagSpec = &.{ F_LIMIT, F_CURSOR };

// ---------------------------------------------------------------------------
// Unified Declarative Command Table (core + all v0.1.1 parity + local ops)
// ---------------------------------------------------------------------------

pub const CMD_TABLE = [_]CmdSpec{
    // --- Teams & Users ---
    .{ .cmd = "teams", .op_name = "teams.list" },
    .{ .cmd = "team", .sub = "view", .sub_alias = "show", .sub_mode = .optional, .op_name = "teams.get", .pos = POS_TEAM_OPT, .flags = &.{F_TEAM}, .team_field = "team", .team_required = true },
    .{ .cmd = "states", .op_name = "teams.workflow_states", .pos = POS_TEAM_OPT, .flags = &.{ F_TEAM, F_LIMIT }, .team_field = "team" },
    .{ .cmd = "members", .op_name = "teams.members", .pos = POS_TEAM_OPT, .flags = &.{F_TEAM}, .team_field = "team", .team_required = true },
    .{ .cmd = "whoami", .op_name = "users.viewer" },
    .{ .cmd = "users", .op_name = "users.list", .flags = FL_PAGE },

    // --- Issues ---
    .{
        .cmd = "list",
        .op_name = "issues.list",
        .team_field = "team",
        .flags = &.{
            F_TEAM,
            F_ALL_TEAMS,
            F_STATE,
            .{ .long = "--state-type", .field = "state_type", .kind = .str },
            F_PROJECT,
            F_PROJECT_ID,
            .{ .long = "--assignee", .field = "assignee", .kind = .str },
            .{ .long = "--unassigned", .field = "unassigned", .kind = .bool_true },
            F_PRIORITY,
            .{ .long = "--search", .field = "search", .kind = .str },
            F_ARCHIVED,
            F_LIMIT,
            F_CURSOR,
            F_FIELDS,
            F_FRESH,
            .{ .long = "--label", .field = "label", .kind = .str_array },
        },
    },
    .{
        .cmd = "new",
        .cmd_alias = "create",
        .op_name = "issues.create",
        .pos = &.{.{ .field = "title" }},
        .team_field = "team",
        .team_env_fallback = true,
        .team_required = true,
        .flags = &.{
            F_TEAM,
            F_TITLE,
            F_DESC,
            F_DESC_FILE,
            F_STATE,
            F_STATE_ID,
            F_PROJECT,
            F_PROJECT_ID,
            F_PRIORITY,
            F_ESTIMATE,
            F_DUE_DATE,
            F_PARENT_ID,
            .{ .long = "--label", .field = "labels", .kind = .str_array },
            F_LINT_FIX,
        },
    },
    .{ .cmd = "archive", .op_name = "issues.archive", .pos = POS_IDENT, .flags = FL_CONFIRM },
    .{ .cmd = "unarchive", .op_name = "issues.unarchive", .pos = POS_IDENT, .flags = FL_CONFIRM },
    .{
        .cmd = "bulk",
        .op_name = "issues.bulk_update",
        .variadic_field = "identifiers",
        .variadic_required = true,
        .flags = &.{ F_PRIORITY, F_ESTIMATE, F_STATE_ID, F_ASSIGNEE_ID, F_PROJECT_ID, F_CYCLE_ID, F_DUE_DATE },
    },

    // --- Comments ---
    .{ .cmd = "comment", .sub = "list", .sub_mode = .required, .op_name = "comments.list", .pos = POS_IDENT, .flags = FL_PAGE },
    .{
        .cmd = "comment",
        .sub = "add",
        .sub_mode = .required,
        .op_name = "comments.add",
        .pos = &.{ .{ .field = "identifier" }, .{ .field = "body" } },
        .flags = &.{ F_BODY, F_BODY_FILE, F_PARENT_ID, F_LINT_FIX },
    },
    .{ .cmd = "comment", .sub = "update", .sub_mode = .required, .op_name = "comments.update", .pos = POS_ID, .flags = &.{ F_BODY_REQ, F_BODY_FILE, F_LINT_FIX } },
    .{ .cmd = "comment", .sub = "delete", .sub_mode = .required, .op_name = "comments.delete", .pos = POS_ID, .flags = FL_CONFIRM },

    // --- Relations & Attachments ---
    .{ .cmd = "relations", .sub = "update", .sub_mode = .required, .op_name = "relations.update", .pos = POS_ID, .flags = &.{.{ .long = "--type", .field = "type", .kind = .str, .default_str = "related" }} },
    .{ .cmd = "relations", .sub = "list", .sub_mode = .optional, .op_name = "relations.list", .pos = POS_IDENT },
    .{ .cmd = "unlink", .op_name = "relations.delete", .pos = POS_ID, .flags = FL_CONFIRM },
    .{ .cmd = "attachment", .sub = "list", .sub_mode = .required, .op_name = "attachments.list", .pos = POS_IDENT },
    .{
        .cmd = "attachment",
        .sub = "link",
        .sub_mode = .required,
        .op_name = "attachments.link_url",
        .pos = &.{ .{ .field = "identifier" }, .{ .field = "url" } },
        .flags = &.{ .{ .long = "--url", .field = "url", .kind = .str }, F_TITLE },
    },
    .{
        .cmd = "attachment",
        .sub = "update",
        .sub_mode = .required,
        .op_name = "attachments.update",
        .pos = POS_ID,
        .flags = &.{ F_TITLE_REQ, .{ .long = "--subtitle", .field = "subtitle", .kind = .str } },
    },
    .{ .cmd = "attachment", .sub = "delete", .sub_mode = .required, .op_name = "attachments.delete", .pos = POS_ID, .flags = FL_CONFIRM },

    // --- Projects & Project Updates ---
    .{ .cmd = "projects", .op_name = "projects.list", .team_field = "team", .flags = &.{ F_TEAM, F_ALL_TEAMS, F_STATE, F_ARCHIVED, F_LIMIT, F_CURSOR } },
    .{
        .cmd = "project",
        .sub = "create",
        .sub_mode = .required,
        .op_name = "projects.create",
        .pos = POS_NAME,
        .team_field = "team",
        .team_env_fallback = true,
        .team_required = true,
        .flags = &.{ F_TEAM, F_NAME, F_DESC, F_DESC_FILE, F_CONTENT, F_CONTENT_FILE, F_STATE, F_STATUS_ID, F_START_DATE, F_TARGET_DATE },
    },
    .{
        .cmd = "project",
        .sub = "update",
        .sub_mode = .required,
        .op_name = "projects.update",
        .pos = POS_ID,
        .flags = &.{ F_NAME, F_DESC, F_DESC_FILE, F_CONTENT, F_CONTENT_FILE, F_STATE, F_STATUS_ID, F_START_DATE, F_TARGET_DATE },
    },
    .{ .cmd = "project", .sub = "soft-delete", .sub_alias = "delete", .sub_mode = .required, .op_name = "projects.delete", .pos = POS_ID, .flags = FL_CONFIRM },
    .{ .cmd = "project", .sub = "view", .sub_alias = "show", .sub_mode = .optional, .op_name = "projects.get", .pos = POS_ID, .flags = &.{ F_FULL, F_MAX_BYTES } },
    .{ .cmd = "project-update", .sub = "list", .sub_mode = .required, .op_name = "project_updates.list", .pos = &.{.{ .field = "project_id", .required = false }}, .flags = &.{ F_PROJECT_ID, F_ARCHIVED, F_LIMIT, F_CURSOR } },
    .{ .cmd = "project-update", .sub = "create", .sub_mode = .required, .op_name = "project_updates.create", .pos = &.{.{ .field = "project_id" }}, .flags = &.{ F_PROJECT_ID, F_BODY_REQ, F_BODY_FILE, F_HEALTH, F_LINT_FIX } },
    .{ .cmd = "project-update", .sub = "update", .sub_mode = .required, .op_name = "project_updates.update", .pos = POS_ID, .flags = &.{ F_BODY, F_BODY_FILE, F_HEALTH, F_LINT_FIX } },
    .{ .cmd = "project-update", .sub = "soft-delete", .sub_alias = "delete", .sub_mode = .required, .op_name = "project_updates.delete", .pos = POS_ID, .flags = FL_CONFIRM },

    // --- Initiatives & Initiative Updates ---
    .{ .cmd = "initiatives", .op_name = "initiatives.list", .flags = &.{ F_ARCHIVED, F_LIMIT, F_CURSOR } },
    .{
        .cmd = "initiative",
        .sub = "create",
        .sub_mode = .required,
        .op_name = "initiatives.create",
        .pos = POS_NAME,
        .flags = &.{ F_NAME, F_DESC, F_DESC_FILE, F_CONTENT, F_CONTENT_FILE, F_STATUS, F_TARGET_DATE, F_OWNER_ID, F_COLOR, F_ICON },
    },
    .{
        .cmd = "initiative",
        .sub = "update",
        .sub_mode = .required,
        .op_name = "initiatives.update",
        .pos = POS_ID,
        .flags = &.{ F_NAME, F_DESC, F_DESC_FILE, F_CONTENT, F_CONTENT_FILE, F_STATUS, F_TARGET_DATE, F_OWNER_ID },
    },
    .{ .cmd = "initiative", .sub = "archive", .sub_mode = .required, .op_name = "initiatives.archive", .pos = POS_ID, .flags = FL_CONFIRM },
    .{ .cmd = "initiative", .sub = "unarchive", .sub_mode = .required, .op_name = "initiatives.unarchive", .pos = POS_ID, .flags = FL_CONFIRM },
    .{ .cmd = "initiative", .sub = "soft-delete", .sub_alias = "delete", .sub_mode = .required, .op_name = "initiatives.delete", .pos = POS_ID, .flags = FL_CONFIRM },
    .{ .cmd = "initiative", .sub = "add-project", .sub_mode = .required, .op_name = "initiatives.add_project", .pos = &.{ .{ .field = "initiative_id" }, .{ .field = "project_id" } } },
    .{ .cmd = "initiative", .sub = "remove-project", .sub_mode = .required, .op_name = "initiatives.remove_project", .pos = &.{ .{ .field = "initiative_id" }, .{ .field = "project_id" } }, .flags = FL_CONFIRM },
    .{ .cmd = "initiative", .sub = "view", .sub_alias = "show", .sub_mode = .optional, .op_name = "initiatives.get", .pos = POS_ID },
    .{ .cmd = "initiative-update", .sub = "list", .sub_mode = .required, .op_name = "initiative_updates.list", .pos = &.{.{ .field = "initiative_id", .required = false }}, .flags = &.{ F_INITIATIVE_ID, F_ARCHIVED, F_LIMIT, F_CURSOR } },
    .{ .cmd = "initiative-update", .sub = "create", .sub_mode = .required, .op_name = "initiative_updates.create", .pos = &.{.{ .field = "initiative_id" }}, .flags = &.{ F_INITIATIVE_ID, F_BODY_REQ, F_BODY_FILE, F_HEALTH, F_LINT_FIX } },
    .{ .cmd = "initiative-update", .sub = "update", .sub_mode = .required, .op_name = "initiative_updates.update", .pos = POS_ID, .flags = &.{ F_BODY, F_BODY_FILE, F_HEALTH, F_LINT_FIX } },
    .{ .cmd = "initiative-update", .sub = "soft-delete", .sub_alias = "delete", .sub_mode = .required, .op_name = "initiative_updates.delete", .pos = POS_ID, .flags = FL_CONFIRM },

    // --- Cycles, Labels, Milestones, Documents ---
    .{ .cmd = "cycles", .op_name = "cycles.list", .team_field = "team", .flags = &.{ F_TEAM, .{ .long = "--active", .field = "active", .kind = .bool_true }, F_ARCHIVED, F_LIMIT, F_CURSOR } },
    .{ .cmd = "cycle", .sub = "view", .sub_alias = "show", .sub_mode = .required, .op_name = "cycles.get", .pos = POS_ID },
    .{ .cmd = "cycle", .sub = "update", .sub_mode = .required, .op_name = "cycles.update", .pos = POS_ID, .flags = &.{ F_NAME, F_DESC, F_DESC_FILE, F_STARTS_AT, F_ENDS_AT } },
    .{ .cmd = "cycle", .sub = "archive", .sub_mode = .required, .op_name = "cycles.archive", .pos = POS_ID, .flags = FL_CONFIRM },
    .{ .cmd = "labels", .op_name = "labels.list", .team_field = "team", .flags = &.{ F_TEAM, .{ .long = "--workspace-only", .field = "workspace_only", .kind = .bool_true }, F_LIMIT, F_CURSOR } },
    .{ .cmd = "label", .sub = "create", .sub_mode = .required, .op_name = "labels.create", .pos = POS_NAME, .team_field = "team", .flags = &.{ F_TEAM, F_NAME, F_COLOR, F_DESC } },
    .{ .cmd = "label", .sub = "update", .sub_mode = .required, .op_name = "labels.update", .pos = POS_ID, .flags = &.{ F_NAME, F_COLOR, F_DESC } },
    .{ .cmd = "label", .sub = "delete", .sub_mode = .required, .op_name = "labels.delete", .pos = POS_ID, .flags = FL_CONFIRM },
    .{ .cmd = "milestones", .op_name = "milestones.list", .pos = &.{.{ .field = "project_id", .required = false }}, .flags = &.{ F_PROJECT_ID, F_LIMIT, F_CURSOR } },
    .{ .cmd = "milestone", .sub = "view", .sub_alias = "show", .sub_mode = .required, .op_name = "milestones.get", .pos = POS_ID },
    .{ .cmd = "milestone", .sub = "create", .sub_mode = .required, .op_name = "milestones.create", .pos = POS_NAME, .flags = &.{ F_PROJECT_ID_REQ, F_NAME, F_DESC, F_DESC_FILE, F_TARGET_DATE } },
    .{ .cmd = "milestone", .sub = "update", .sub_mode = .required, .op_name = "milestones.update", .pos = POS_ID, .flags = &.{ F_NAME, F_DESC, F_DESC_FILE, F_TARGET_DATE } },
    .{ .cmd = "milestone", .sub = "delete", .sub_mode = .required, .op_name = "milestones.delete", .pos = POS_ID, .flags = FL_CONFIRM },
    .{ .cmd = "docs", .op_name = "documents.list", .flags = &.{ F_PROJECT_ID, F_ARCHIVED, F_LIMIT, F_CURSOR } },
    .{ .cmd = "doc", .sub = "view", .sub_alias = "show", .sub_mode = .required, .op_name = "documents.get", .pos = POS_ID, .flags = &.{ F_FULL, F_MAX_BYTES } },
    .{ .cmd = "doc", .sub = "create", .sub_mode = .required, .op_name = "documents.create", .pos = &.{.{ .field = "title" }}, .flags = &.{ F_TITLE, F_CONTENT, F_CONTENT_FILE, F_PROJECT_ID, F_ISSUE_ID, F_LINT_FIX } },
    .{ .cmd = "doc", .sub = "update", .sub_mode = .required, .op_name = "documents.update", .pos = POS_ID, .flags = &.{ F_TITLE, F_CONTENT, F_CONTENT_FILE, F_LINT_FIX } },
    .{ .cmd = "doc", .sub = "soft-delete", .sub_alias = "delete", .sub_mode = .required, .op_name = "documents.delete", .pos = POS_ID, .flags = FL_CONFIRM },

    // --- Saved Views, Agent Sessions, Custom Fields, Notifications, Lookups ---
    .{ .cmd = "view", .sub = "list", .sub_mode = .default_empty, .op_name = "views.list", .flags = FL_PAGE },
    .{ .cmd = "view", .sub = "show", .sub_alias = "view", .sub_mode = .required, .op_name = "views.get", .pos = POS_ID },
    .{ .cmd = "view", .sub = "issues", .sub_alias = "run", .sub_mode = .required, .op_name = "views.materialize", .pos = POS_ID, .flags = FL_PAGE },
    .{ .cmd = "view", .sub = "create", .sub_mode = .required, .op_name = "views.create", .pos = POS_NAME, .flags = &.{ F_NAME, F_DESC, F_TEAM_ID, F_SHARED, F_FILTER_DATA } },
    .{ .cmd = "view", .sub = "update", .sub_mode = .required, .op_name = "views.update", .pos = &.{ .{ .field = "id" }, .{ .field = "name", .required = false } }, .flags = &.{ F_NAME, F_DESC, F_SHARED, F_FILTER_DATA } },
    .{ .cmd = "view", .sub = "delete", .sub_mode = .required, .op_name = "views.delete", .pos = POS_ID, .flags = FL_CONFIRM },
    .{ .cmd = "agent-session", .sub = "list", .sub_mode = .default_empty, .op_name = "agent_sessions.list", .flags = &.{ F_STATUS, F_ISSUE_ID, F_LIMIT, F_CURSOR } },
    .{ .cmd = "agent-session", .sub = "view", .sub_alias = "show", .sub_mode = .required, .op_name = "agent_sessions.get", .pos = POS_ID },
    .{ .cmd = "custom-field", .sub = "list", .sub_mode = .default_empty, .op_name = "custom_fields.list", .flags = &.{ F_TEAM_ID, F_LIMIT } },
    .{ .cmd = "custom-field", .sub = "get", .sub_mode = .required, .op_name = "custom_fields.get", .pos = POS_IDENT },
    .{ .cmd = "custom-field", .sub = "set", .sub_mode = .required, .op_name = "custom_fields.set", .pos = &.{ .{ .field = "identifier" }, .{ .field = "field" }, .{ .field = "value" } } },
    .{ .cmd = "notifications", .op_name = "notifications.list", .flags = FL_PAGE },
    .{ .cmd = "lookup", .sub = "label", .sub_mode = .required, .op_name = "lookups.label", .pos = POS_NAME, .team_field = "team", .flags = &.{F_TEAM} },
    .{ .cmd = "lookup", .sub = "state", .sub_mode = .required, .op_name = "lookups.state", .pos = &.{ .{ .field = "team" }, .{ .field = "name" } }, .team_field = "team", .flags = &.{F_TEAM} },
    .{ .cmd = "lookup", .sub = "user", .sub_mode = .required, .op_name = "lookups.user", .pos = &.{.{ .field = "email" }} },

    // --- Search, History, Workspace, Raw, Meta ---
    .{ .cmd = "search", .op_name = "search.linear", .pos = &.{.{ .field = "query" }}, .team_field = "team", .flags = &.{ F_TEAM, F_LIMIT } },
    .{ .cmd = "history", .op_name = "history.list", .pos = POS_IDENT, .flags = &.{ .{ .long = "--since", .field = "since", .kind = .str }, F_LIMIT, F_CURSOR } },
    .{ .cmd = "workspace", .sub = "explore", .sub_mode = .required, .op_name = "workspace.explore", .pos = &.{.{ .field = "path", .required = false }}, .team_field = "team", .flags = &.{ F_TEAM, .{ .long = "--query", .field = "query", .kind = .str }, F_LIMIT, F_CURSOR } },
    .{ .cmd = "workspace", .sub = "fetch", .sub_mode = .required, .op_name = "workspace.fetch", .pos = &.{.{ .field = "path" }}, .flags = &.{ F_FULL, F_MAX_BYTES } },
    .{
        .cmd = "raw",
        .op_name = "raw.graphql",
        .pos = &.{.{ .field = "query" }},
        .flags = &.{
            .{ .long = "--variables", .field = "variables", .kind = .json_obj },
            .{ .long = "--allow-mutation", .field = "allow_mutation", .kind = .bool_true },
            F_CONFIRM_OPT,
        },
    },
    .{ .cmd = "schema-op", .op_name = "meta.schema", .pos = &.{.{ .field = "op" }} },

    // --- Cache, Plan, Local Auth & Config ---
    .{
        .cmd = "push",
        .op_name = "cache.push",
        .variadic_field = "identifiers",
        .flags = &.{
            F_DRY_RUN,
            .{ .long = "--force", .field = "force", .kind = .bool_true, .default_bool = false },
            F_CONFIRM,
            .{ .long = "--lint-fix", .field = "lint_fix", .kind = .bool_true, .default_bool = false },
        },
    },
    .{
        .cmd = "cache",
        .sub = "gc",
        .sub_mode = .required,
        .op_name = "cache.gc",
        .flags = &.{
            .{ .long = "--max-age-days", .field = "max_age_days", .kind = .int, .default_int = 30 },
            F_DRY_RUN,
        },
    },
    .{ .cmd = "plan", .sub = "lint", .sub_mode = .required, .op_name = "plan.lint", .pos = POS_DIR, .flags = &.{.{ .long = "--fix", .field = "fix", .kind = .bool_true, .default_bool = false }}, .force_local = true },
    .{ .cmd = "plan", .sub = "diff", .sub_mode = .required, .op_name = "plan.diff", .pos = POS_DIR, .force_local = true },
    .{ .cmd = "plan", .sub = "pull", .sub_mode = .required, .op_name = "plan.pull", .pos = POS_DIR, .flags = &.{ F_CONFIRM, .{ .long = "--force", .field = "", .kind = .noop } }, .force_local = true },
    .{ .cmd = "plan", .sub = "apply", .sub_mode = .required, .op_name = "plan.apply", .pos = POS_DIR, .flags = &.{ F_DRY_RUN, F_CONFIRM }, .force_local = true },
    .{ .cmd = "auth", .sub = "status", .sub_alias = "list", .sub_mode = .default_empty, .op_name = "auth.list_workspaces", .force_local = true },
    .{ .cmd = "auth", .sub = "switch", .sub_mode = .required, .op_name = "auth.set_default_workspace", .pos = &.{.{ .field = "slug" }}, .force_local = true },
    .{ .cmd = "auth", .sub = "whoami", .sub_mode = .required, .op_name = "auth.refresh_whoami", .flags = &.{.{ .long = "--refresh", .field = "", .kind = .noop }} },
    .{ .cmd = "config", .sub = "set-team", .sub_mode = .required, .op_name = "config.set_workspace_default_team", .pos = &.{ .{ .field = "workspace_slug" }, .{ .field = "team" } }, .team_field = "team", .team_required = true, .force_local = true },
};

// ---------------------------------------------------------------------------
// Declarative Command Matcher & Flag Parser
// ---------------------------------------------------------------------------

pub fn tryParseDeclarative(
    arena: std.mem.Allocator,
    io: ?std.Io,
    cmd: []const u8,
    sub: []const []const u8,
    global_team: ?[]const u8,
    env_team: ?[]const u8,
) !?DeclarativeResult {
    var cmd_known = false;

    // Pass 1: exact match (top-level .none or explicit subcommand name/alias).
    for (&CMD_TABLE) |*spec| {
        if (!spec.cmdMatches(cmd)) continue;
        cmd_known = true;
        if (spec.sub_mode == .none) {
            return try parseDeclarativeCmd(arena, io, sub, global_team, env_team, spec);
        }
        if (sub.len > 0 and spec.subMatches(sub[0])) {
            return try parseDeclarativeCmd(arena, io, sub[1..], global_team, env_team, spec);
        }
    }

    // Pass 2: fallback match (.default_empty when no subargs, or .optional passing all subargs).
    if (cmd_known) {
        for (&CMD_TABLE) |*spec| {
            if (!spec.cmdMatches(cmd)) continue;
            if (spec.sub_mode == .default_empty and sub.len == 0) {
                return try parseDeclarativeCmd(arena, io, sub, global_team, env_team, spec);
            }
            if (spec.sub_mode == .optional) {
                return try parseDeclarativeCmd(arena, io, sub, global_team, env_team, spec);
            }
        }
        return if (sub.len == 0) error.MissingSubcommand else error.UnknownSubcommand;
    }

    return null;
}

pub const ParsedVal = union(enum) {
    str: []const u8,
    int: i64,
    boolean: bool,
    json_val: std.json.Value,
    str_list: std.ArrayList([]const u8),
};

pub const ParsedArgs = struct {
    values: std.StringArrayHashMapUnmanaged(ParsedVal) = .empty,
    variadic: std.ArrayList([]const u8) = .empty,

    pub fn takeStr(self: *ParsedArgs, key: []const u8) ?[]const u8 {
        const kv = self.values.fetchOrderedRemove(key) orelse return null;
        return if (kv.value == .str) kv.value.str else null;
    }

    pub fn takeInt(self: *ParsedArgs, key: []const u8) ?i64 {
        const kv = self.values.fetchOrderedRemove(key) orelse return null;
        return if (kv.value == .int) kv.value.int else null;
    }

    pub fn takeBool(self: *ParsedArgs, key: []const u8) ?bool {
        const kv = self.values.fetchOrderedRemove(key) orelse return null;
        return if (kv.value == .boolean) kv.value.boolean else null;
    }

    pub fn putStr(self: *ParsedArgs, arena: std.mem.Allocator, key: []const u8, val: []const u8) !void {
        try self.values.put(arena, key, .{ .str = val });
    }

    pub fn putBool(self: *ParsedArgs, arena: std.mem.Allocator, key: []const u8, val: bool) !void {
        try self.values.put(arena, key, .{ .boolean = val });
    }

    pub fn writeFields(self: *const ParsedArgs, ow: *ju.ObjWriter, variadic_field: ?[]const u8) !void {
        if (variadic_field) |vf| {
            if (self.variadic.items.len > 0) try ow.kvStrArr(vf, self.variadic.items);
        }
        var it = self.values.iterator();
        while (it.next()) |entry| {
            const k = entry.key_ptr.*;
            switch (entry.value_ptr.*) {
                .str => |s| try ow.kvStr(k, s),
                .int => |n| try ow.kvInt(k, n),
                .boolean => |b| try ow.kvBool(k, b),
                .json_val => |v| try ow.kvVal(k, v),
                .str_list => |lst| try ow.kvStrArr(k, lst.items),
            }
        }
    }

    pub fn toJsonAlloc(self: *const ParsedArgs, arena: std.mem.Allocator, variadic_field: ?[]const u8) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        var ow = ju.ObjWriter.init(&jw);
        try jw.beginObject();
        try self.writeFields(&ow, variadic_field);
        try jw.endObject();
        return out.toOwnedSlice();
    }
};

pub fn parseValues(
    arena: std.mem.Allocator,
    io: ?std.Io,
    args: []const []const u8,
    global_team: ?[]const u8,
    env_team: ?[]const u8,
    spec: *const CmdSpec,
) !ParsedArgs {
    var out_args: ParsedArgs = .{};

    var j: usize = 0;
    while (j < args.len) : (j += 1) {
        const a = args[j];
        if (findFlag(spec.flags, a)) |fl| {
            switch (fl.kind) {
                .noop => {},
                .bool_true => try out_args.values.put(arena, fl.field, .{ .boolean = true }),
                .bool_false => try out_args.values.put(arena, fl.field, .{ .boolean = false }),
                .str => try out_args.values.put(arena, fl.field, .{ .str = try nextFlagVal(args, &j) }),
                .file_str => {
                    const raw_path = try nextFlagVal(args, &j);
                    const path = if (raw_path.len > 1 and raw_path[0] == '@') raw_path[1..] else raw_path;
                    const content = try readFileLimited(arena, io orelse return error.NoIo, path);
                    try out_args.values.put(arena, fl.field, .{ .str = content });
                },
                .int => {
                    const n = try std.fmt.parseInt(i64, try nextFlagVal(args, &j), 10);
                    try out_args.values.put(arena, fl.field, .{ .int = n });
                },
                .str_array => {
                    const v = try nextFlagVal(args, &j);
                    const gop = try out_args.values.getOrPut(arena, fl.field);
                    if (!gop.found_existing) gop.value_ptr.* = .{ .str_list = .empty };
                    try gop.value_ptr.str_list.append(arena, v);
                },
                .json_obj => {
                    const raw_arg = try nextFlagVal(args, &j);
                    const json_src = if (raw_arg.len > 1 and raw_arg[0] == '@')
                        try readFileLimited(arena, io orelse return error.NoIo, raw_arg[1..])
                    else
                        raw_arg;
                    const parsed = ju.parseValueLeaky(arena, json_src) catch return error.InvalidJson;
                    if (parsed != .object) return error.InvalidJson;
                    try out_args.values.put(arena, fl.field, .{ .json_val = parsed });
                },
            }
        } else if (std.mem.startsWith(u8, a, "-")) {
            return error.UnknownFlag;
        } else if (spec.variadic_field != null) {
            try out_args.variadic.append(arena, a);
        } else {
            var placed = false;
            for (spec.pos) |p| {
                if (!out_args.values.contains(p.field)) {
                    // When a global `--team` was already supplied and this positional is the team field,
                    // pre-seed it with `global_team` so subsequent positionals (e.g. `lookup state --team LEB "In Progress"`)
                    // bind to the remaining positional slots instead of overwriting `team`.
                    if (spec.team_field) |tf| {
                        if (global_team != null and std.mem.eql(u8, p.field, tf)) {
                            try out_args.values.put(arena, tf, .{ .str = global_team.? });
                            continue;
                        }
                    }
                    try out_args.values.put(arena, p.field, .{ .str = a });
                    placed = true;
                    break;
                }
            }
            if (!placed) return error.UnknownFlag;
        }
    }

    if (spec.team_field) |tf| {
        if (!out_args.values.contains(tf)) {
            if (global_team) |gt| {
                try out_args.values.put(arena, tf, .{ .str = gt });
            } else if (spec.team_env_fallback) {
                if (env_team) |et| try out_args.values.put(arena, tf, .{ .str = et });
            }
        }
        if (spec.team_required and !out_args.values.contains(tf)) return error.MissingTeam;
    }

    if (spec.variadic_field != null and spec.variadic_required and out_args.variadic.items.len == 0) {
        return error.MissingIdentifier;
    }

    for (spec.pos) |p| {
        if (p.required and !out_args.values.contains(p.field)) return missingFieldError(p.field);
    }

    for (spec.flags) |fl| {
        if (fl.field.len == 0) continue;
        if (!out_args.values.contains(fl.field)) {
            if (fl.default_bool) |db| {
                try out_args.values.put(arena, fl.field, .{ .boolean = db });
            } else if (fl.default_int) |di| {
                try out_args.values.put(arena, fl.field, .{ .int = di });
            } else if (fl.default_str) |ds| {
                try out_args.values.put(arena, fl.field, .{ .str = ds });
            } else if (fl.required) {
                return missingFieldError(fl.field);
            }
        }
    }

    return out_args;
}

pub fn parseDeclarativeCmd(
    arena: std.mem.Allocator,
    io: ?std.Io,
    args: []const []const u8,
    global_team: ?[]const u8,
    env_team: ?[]const u8,
    spec: *const CmdSpec,
) !DeclarativeResult {
    const parsed = try parseValues(arena, io, args, global_team, env_team, spec);
    return .{
        .op_name = spec.op_name,
        .args_json = try parsed.toJsonAlloc(arena, spec.variadic_field),
        .force_local = spec.force_local,
    };
}

pub fn nextFlagVal(args: []const []const u8, idx: *usize) ![]const u8 {
    if (idx.* + 1 >= args.len) return error.MissingFlagValue;
    idx.* += 1;
    return args[idx.*];
}

pub fn readFileLimited(arena: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(4 * 1024 * 1024));
}

fn findFlag(flags: []const FlagSpec, arg: []const u8) ?FlagSpec {
    for (flags) |fl| {
        if (fl.matches(arg)) return fl;
    }
    return null;
}

fn missingFieldError(field: []const u8) anyerror {
    if (std.mem.eql(u8, field, "team")) return error.MissingTeam;
    if (std.mem.eql(u8, field, "title")) return error.MissingTitle;
    if (std.mem.eql(u8, field, "name")) return error.MissingName;
    if (std.mem.eql(u8, field, "body")) return error.MissingBody;
    if (std.mem.eql(u8, field, "url")) return error.MissingUrl;
    if (std.mem.eql(u8, field, "query")) return error.MissingQuery;
    if (std.mem.eql(u8, field, "review_id")) return error.MissingReviewId;
    if (std.mem.eql(u8, field, "content_hash")) return error.MissingContentHash;
    if (std.mem.eql(u8, field, "path") or std.mem.eql(u8, field, "dir")) return error.MissingPath;
    return error.MissingIdentifier;
}

// ---------------------------------------------------------------------------
// Unit Tests
// ---------------------------------------------------------------------------

test "missing flag value returns error.MissingFlagValue" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    try std.testing.expectError(
        error.MissingFlagValue,
        tryParseDeclarative(arena, null, "list", &.{"--limit"}, null, null),
    );
    try std.testing.expectError(
        error.MissingFlagValue,
        tryParseDeclarative(arena, null, "comment", &.{ "add", "LEB-1", "-b" }, null, null),
    );
    try std.testing.expectError(
        error.MissingFlagValue,
        tryParseDeclarative(arena, null, "view", &.{ "create", "MyView", "--filter-json" }, null, null),
    );
}

test "confirm-ID commands emit exact confirm boolean" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const a1 = (try tryParseDeclarative(arena, null, "archive", &.{"LEB-42"}, null, null)).?;
    try std.testing.expectEqualStrings("issues.archive", a1.op_name);
    const v1 = try ju.parseValueLeaky(arena, a1.args_json);
    try std.testing.expectEqualStrings("LEB-42", ju.getStr(v1.object, "identifier").?);
    try std.testing.expectEqual(@as(?bool, false), ju.getBool(v1.object, "confirm"));

    const a2 = (try tryParseDeclarative(arena, null, "unarchive", &.{ "LEB-42", "-y" }, null, null)).?;
    try std.testing.expectEqualStrings("issues.unarchive", a2.op_name);
    const v2 = try ju.parseValueLeaky(arena, a2.args_json);
    try std.testing.expectEqual(@as(?bool, true), ju.getBool(v2.object, "confirm"));

    const a3 = (try tryParseDeclarative(arena, null, "comment", &.{ "delete", "cid-1", "--yes" }, null, null)).?;
    try std.testing.expectEqualStrings("comments.delete", a3.op_name);
    const v3 = try ju.parseValueLeaky(arena, a3.args_json);
    try std.testing.expectEqualStrings("cid-1", ju.getStr(v3.object, "id").?);
    try std.testing.expectEqual(@as(?bool, true), ju.getBool(v3.object, "confirm"));

    const a4 = (try tryParseDeclarative(arena, null, "project", &.{ "soft-delete", "pid-9", "--confirm" }, null, null)).?;
    try std.testing.expectEqualStrings("projects.delete", a4.op_name);
    const v4 = try ju.parseValueLeaky(arena, a4.args_json);
    try std.testing.expectEqualStrings("pid-9", ju.getStr(v4.object, "id").?);
    try std.testing.expectEqual(@as(?bool, true), ju.getBool(v4.object, "confirm"));
}

test "multi-word subcommands and local auth/config/plan routing" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const pu = (try tryParseDeclarative(arena, null, "project-update", &.{ "create", "proj-1", "-b", "On track", "--health", "onTrack", "--lint-fix" }, null, null)).?;
    try std.testing.expectEqualStrings("project_updates.create", pu.op_name);
    const puv = try ju.parseValueLeaky(arena, pu.args_json);
    try std.testing.expectEqualStrings("proj-1", ju.getStr(puv.object, "project_id").?);
    try std.testing.expectEqualStrings("On track", ju.getStr(puv.object, "body").?);
    try std.testing.expectEqualStrings("onTrack", ju.getStr(puv.object, "health").?);
    try std.testing.expectEqual(@as(?bool, true), ju.getBool(puv.object, "lint_fix"));

    const iap = (try tryParseDeclarative(arena, null, "initiative", &.{ "add-project", "init-1", "proj-2" }, null, null)).?;
    try std.testing.expectEqualStrings("initiatives.add_project", iap.op_name);
    const iapv = try ju.parseValueLeaky(arena, iap.args_json);
    try std.testing.expectEqualStrings("init-1", ju.getStr(iapv.object, "initiative_id").?);
    try std.testing.expectEqualStrings("proj-2", ju.getStr(iapv.object, "project_id").?);

    const vi = (try tryParseDeclarative(arena, null, "view", &.{ "issues", "view-7", "-n", "25" }, null, null)).?;
    try std.testing.expectEqualStrings("views.materialize", vi.op_name);
    const viv = try ju.parseValueLeaky(arena, vi.args_json);
    try std.testing.expectEqualStrings("view-7", ju.getStr(viv.object, "id").?);
    try std.testing.expectEqual(@as(?i64, 25), ju.getInt(viv.object, "limit"));

    const ls = (try tryParseDeclarative(arena, null, "lookup", &.{ "state", "LEB", "In Progress" }, null, null)).?;
    try std.testing.expectEqualStrings("lookups.state", ls.op_name);
    const lsv = try ju.parseValueLeaky(arena, ls.args_json);
    try std.testing.expectEqualStrings("LEB", ju.getStr(lsv.object, "team").?);
    try std.testing.expectEqualStrings("In Progress", ju.getStr(lsv.object, "name").?);

    // Also works when global `--team LEB` was stripped before command parsing (`lebop lookup state --team LEB "In Progress"`).
    const ls_gt = (try tryParseDeclarative(arena, null, "lookup", &.{ "state", "In Progress" }, "LEB", null)).?;
    try std.testing.expectEqualStrings("lookups.state", ls_gt.op_name);
    const lsv_gt = try ju.parseValueLeaky(arena, ls_gt.args_json);
    try std.testing.expectEqualStrings("LEB", ju.getStr(lsv_gt.object, "team").?);
    try std.testing.expectEqualStrings("In Progress", ju.getStr(lsv_gt.object, "name").?);

    const pa = (try tryParseDeclarative(arena, null, "plan", &.{ "apply", "./plans/p1", "--dry-run" }, null, null)).?;
    try std.testing.expectEqualStrings("plan.apply", pa.op_name);
    try std.testing.expect(pa.force_local);
    const pav = try ju.parseValueLeaky(arena, pa.args_json);
    try std.testing.expectEqualStrings("./plans/p1", ju.getStr(pav.object, "dir").?);
    try std.testing.expectEqual(@as(?bool, true), ju.getBool(pav.object, "dry_run"));
    try std.testing.expectEqual(@as(?bool, false), ju.getBool(pav.object, "confirm"));

    const auth_bare = (try tryParseDeclarative(arena, null, "auth", &.{}, null, null)).?;
    try std.testing.expectEqualStrings("auth.list_workspaces", auth_bare.op_name);
    try std.testing.expect(auth_bare.force_local);

    const cfg = (try tryParseDeclarative(arena, null, "config", &.{ "set-team", "my-ws", "LEB" }, null, null)).?;
    try std.testing.expectEqualStrings("config.set_workspace_default_team", cfg.op_name);
    try std.testing.expect(cfg.force_local);
    const cfgv = try ju.parseValueLeaky(arena, cfg.args_json);
    try std.testing.expectEqualStrings("my-ws", ju.getStr(cfgv.object, "workspace_slug").?);
    try std.testing.expectEqualStrings("LEB", ju.getStr(cfgv.object, "team").?);
}

test "every CMD_TABLE op and field name matches core.ops schema" {
    for (&CMD_TABLE) |*spec| {
        const op = core.ops.findByOpOrTool(spec.op_name) orelse {
            std.debug.print("unknown op in CMD_TABLE: {s}\n", .{spec.op_name});
            return error.TestUnexpectedResult;
        };
        for (spec.pos) |p| try expectOpHasField(op, p.field);
        if (spec.variadic_field) |vf| try expectOpHasField(op, vf);
        if (spec.team_field) |tf| try expectOpHasField(op, tf);
        for (spec.flags) |fl| {
            if (fl.kind == .noop or fl.field.len == 0) continue;
            try expectOpHasField(op, fl.field);
        }
    }
}

fn expectOpHasField(op: *const core.ops.OpSpec, field: []const u8) !void {
    for (op.fields) |f| {
        if (std.mem.eql(u8, f.name, field)) return;
    }
    std.debug.print("CMD_TABLE field '{s}' missing from op '{s}'\n", .{ field, op.op_name });
    return error.TestUnexpectedResult;
}
