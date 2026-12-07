const std = @import("std");
const version = @import("version.zig");
const errors = @import("errors.zig");
const content_size = @import("content_size.zig");
const ops = @import("ops.zig");
const lint = @import("lint.zig");
const diff_mod = @import("diff.zig");
const graphql = @import("graphql.zig");
const rate_limit = @import("rate_limit.zig");
const ops_projects = @import("ops_projects.zig");
const ops_social = @import("ops_social.zig");
const ports = @import("ports.zig");
const json_util = @import("json_util.zig");

const g = graphql.minifyGql;

pub const DomainAction = union(enum) {
    graphql: struct {
        query: []const u8,
        vars_json: ?[]const u8,
        retryable: bool,
        stage: u8,
    },
    done: struct {
        is_error: bool,
        json: []const u8,
    },
};

fn gql(query: []const u8, vars_json: ?[]const u8, retryable: bool, stage: u8) DomainAction {
    return .{ .graphql = .{ .query = query, .vars_json = vars_json, .retryable = retryable, .stage = stage } };
}

fn doneOk(json: []const u8) DomainAction {
    return .{ .done = .{ .is_error = false, .json = json } };
}

fn doneErr(arena: std.mem.Allocator, is_mcp: bool, code: errors.Code, msg: []const u8, hint: ?[]const u8) !DomainAction {
    return .{ .done = .{ .is_error = true, .json = try makeErrJson(arena, !is_mcp, code, msg, hint) } };
}

// ---------------------------------------------------------------------------
// Declarative Tables (replaces 2,700+ LOC of repetitive switch arms)
// ---------------------------------------------------------------------------

const ConfirmMutSpec = struct {
    op: ops.OpId,
    arg_key: []const u8 = "id",
    tool_label: []const u8,
    mut_field: []const u8,
    query: []const u8,
    retryable: bool,
};

fn confirmMut(
    comptime op: ops.OpId,
    comptime arg_key: []const u8,
    comptime tool_label: []const u8,
    comptime mut_field: []const u8,
    comptime retryable: bool,
) ConfirmMutSpec {
    return .{
        .op = op,
        .arg_key = arg_key,
        .tool_label = tool_label,
        .mut_field = mut_field,
        .query = "mutation M($id:String!){" ++ mut_field ++ "(id:$id){success}}",
        .retryable = retryable,
    };
}

const CONFIRM_MUTS = [_]ConfirmMutSpec{
    confirmMut(.issues_unarchive, "identifier", "unarchive_issue", "issueUnarchive", true),
    confirmMut(.comments_delete, "id", "delete_comment", "commentDelete", false),
    confirmMut(.attachments_delete, "id", "delete_attachment", "attachmentDelete", false),
    confirmMut(.projects_delete, "id", "soft_delete_project", "projectDelete", false),
    confirmMut(.project_updates_delete, "id", "soft_delete_project_update", "projectUpdateArchive", false),
    confirmMut(.initiatives_archive, "id", "archive_initiative", "initiativeArchive", true),
    confirmMut(.initiatives_unarchive, "id", "unarchive_initiative", "initiativeUnarchive", true),
    confirmMut(.initiatives_delete, "id", "soft_delete_initiative", "initiativeDelete", false),
    confirmMut(.initiative_updates_delete, "id", "soft_delete_initiative_update", "initiativeUpdateArchive", false),
    confirmMut(.documents_delete, "id", "soft_delete_document", "documentDelete", false),
    confirmMut(.milestones_delete, "id", "delete_milestone", "projectMilestoneDelete", false),
    confirmMut(.cycles_archive, "id", "archive_cycle", "cycleArchive", true),
    confirmMut(.views_delete, "id", "delete_view", "customViewDelete", false),
    confirmMut(.labels_delete, "id", "delete_label", "issueLabelDelete", false),
    confirmMut(.relations_delete, "id", "delete_relation", "issueRelationDelete", false),
};

const SingleGetSpec = struct {
    op: ops.OpId,
    root_field: []const u8,
    out_key: []const u8,
    query: []const u8,
};

const SINGLE_GETS = [_]SingleGetSpec{
    .{
        .op = .milestones_get,
        .root_field = "projectMilestone",
        .out_key = "milestone",
        .query = g(
            \\query GetMilestone($id: String!) {
            \\  projectMilestone(id: $id) {
            \\    id name description targetDate sortOrder
            \\    project { id name }
            \\    issues(first: 50) { nodes { id identifier title state { name } } }
            \\  }
            \\}
        ),
    },
    .{
        .op = .cycles_get,
        .root_field = "cycle",
        .out_key = "cycle",
        .query = g(
            \\query GetCycle($id: String!) {
            \\  cycle(id: $id) {
            \\    id number name description startsAt endsAt completedAt progress
            \\    team { id key name }
            \\    issues(first: 50) { nodes { id identifier title state { name } } }
            \\  }
            \\}
        ),
    },
    .{
        .op = .views_get,
        .root_field = "customView",
        .out_key = "view",
        .query = g(
            \\query GetView($id: String!) {
            \\  customView(id: $id) {
            \\    id name description icon color shared filterData updatedAt
            \\    owner { id name email }
            \\    team { id key name }
            \\  }
            \\}
        ),
    },
    .{
        .op = .agent_sessions_get,
        .root_field = "agentSession",
        .out_key = "agent_session",
        .query = g(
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
        ),
    },
};

const ListFilterKind = enum { none, empty_obj, project_id, initiative_id, cycles, labels, team_key };

const ListSpec = struct {
    op: ops.OpId,
    conn_field: []const u8,
    out_key: []const u8,
    default_limit: i64 = 50,
    allow_archived: bool = false,
    filter: ListFilterKind = .none,
    query: []const u8,
};

const LIST_OPS = [_]ListSpec{
    .{
        .op = .users_list,
        .conn_field = "users",
        .out_key = "users",
        .query = g("query ListUsers($first: Int!, $after: String) { users(first: $first, after: $after) { nodes { id name displayName email active admin } pageInfo { hasNextPage endCursor } } }"),
    },
    .{
        .op = .views_list,
        .conn_field = "customViews",
        .out_key = "views",
        .query = g("query ListViews($first: Int!, $after: String) { customViews(first: $first, after: $after) { nodes { id name description icon color shared updatedAt owner { id name email } } pageInfo { hasNextPage endCursor } } }"),
    },
    .{
        .op = .notifications_list,
        .conn_field = "notifications",
        .out_key = "notifications",
        .default_limit = 25,
        .query = g("query ListNotifications($first: Int!, $after: String) { notifications(first: $first, after: $after) { nodes { id type readAt createdAt ... on IssueNotification { issue { id identifier title } } ... on ProjectNotification { project { id name } } } pageInfo { hasNextPage endCursor } } }"),
    },
    .{
        .op = .initiatives_list,
        .conn_field = "initiatives",
        .out_key = "initiatives",
        .allow_archived = true,
        .filter = .empty_obj,
        .query = g("query ListInitiatives($filter: InitiativeFilter, $first: Int!, $after: String, $includeArchived: Boolean) { initiatives(filter: $filter, first: $first, after: $after, includeArchived: $includeArchived) { nodes { id name description status color icon url targetDate archivedAt owner { id name email } } pageInfo { hasNextPage endCursor } } }"),
    },
    .{
        .op = .milestones_list,
        .conn_field = "projectMilestones",
        .out_key = "milestones",
        .filter = .project_id,
        .query = g("query ListMilestones($filter: ProjectMilestoneFilter, $first: Int!, $after: String) { projectMilestones(filter: $filter, first: $first, after: $after) { nodes { id name description targetDate sortOrder archivedAt project { id name } } pageInfo { hasNextPage endCursor } } }"),
    },
    .{
        .op = .documents_list,
        .conn_field = "documents",
        .out_key = "documents",
        .allow_archived = true,
        .filter = .project_id,
        .query = g("query ListDocuments($filter: DocumentFilter, $first: Int!, $after: String, $includeArchived: Boolean) { documents(filter: $filter, first: $first, after: $after, includeArchived: $includeArchived) { nodes { id title slugId icon url updatedAt archivedAt project { id name } issue { id identifier title } creator { id name email } } pageInfo { hasNextPage endCursor } } }"),
    },
    .{
        .op = .project_updates_list,
        .conn_field = "projectUpdates",
        .out_key = "project_updates",
        .default_limit = 25,
        .allow_archived = true,
        .filter = .project_id,
        .query = g("query ListProjectUpdates($filter: ProjectUpdateFilter, $first: Int!, $after: String, $includeArchived: Boolean) { projectUpdates(filter: $filter, first: $first, after: $after, includeArchived: $includeArchived) { nodes { id body health url createdAt updatedAt archivedAt project { id name } user { id name email } } pageInfo { hasNextPage endCursor } } }"),
    },
    .{
        .op = .initiative_updates_list,
        .conn_field = "initiativeUpdates",
        .out_key = "initiative_updates",
        .default_limit = 25,
        .allow_archived = true,
        .filter = .initiative_id,
        .query = g("query ListInitiativeUpdates($filter: InitiativeUpdateFilter, $first: Int!, $after: String, $includeArchived: Boolean) { initiativeUpdates(filter: $filter, first: $first, after: $after, includeArchived: $includeArchived) { nodes { id body health url createdAt updatedAt archivedAt initiative { id name } user { id name email } } pageInfo { hasNextPage endCursor } } }"),
    },
    .{
        .op = .cycles_list,
        .conn_field = "cycles",
        .out_key = "cycles",
        .allow_archived = true,
        .filter = .cycles,
        .query = g("query ListCycles($filter: CycleFilter, $first: Int!, $after: String, $includeArchived: Boolean) { cycles(filter: $filter, first: $first, after: $after, includeArchived: $includeArchived) { nodes { id name description number startsAt endsAt completedAt archivedAt isActive isNext isPast isFuture isPrevious team { id key name } } pageInfo { hasNextPage endCursor } } }"),
    },
    .{
        .op = .labels_list,
        .conn_field = "issueLabels",
        .out_key = "labels",
        .default_limit = 100,
        .filter = .labels,
        .query = g("query ListLabels($filter: IssueLabelFilter, $first: Int!, $after: String) { issueLabels(filter: $filter, first: $first, after: $after) { nodes { id name color description team { id key name } } pageInfo { hasNextPage endCursor } } }"),
    },
    .{
        .op = .workflow_states_list,
        .conn_field = "workflowStates",
        .out_key = "states",
        .default_limit = 100,
        .filter = .team_key,
        .query = g("query ListWorkflowStates($filter: WorkflowStateFilter, $first: Int!) { workflowStates(filter: $filter, first: $first) { nodes { id name type color position team { id key name } } } }"),
    },
};

const InputFieldKind = enum { str, lint_str, bool_val, obj_val };

const InputFieldMap = struct {
    arg: []const u8,
    gql: []const u8,
    kind: InputFieldKind = .str,
    required: bool = false,
    default_str: ?[]const u8 = null,
};

const MappedMutSpec = struct {
    op: ops.OpId,
    id_arg: ?[]const u8 = null,
    mut_field: []const u8,
    entity_field: []const u8,
    out_key: []const u8,
    retryable: bool,
    empty_msg: []const u8 = "no update fields provided",
    query: []const u8,
    fields: []const InputFieldMap,
};

const MAPPED_MUTS = [_]MappedMutSpec{
    .{
        .op = .comments_update,
        .id_arg = "id",
        .mut_field = "commentUpdate",
        .entity_field = "comment",
        .out_key = "comment",
        .retryable = true,
        .query = g("mutation CommentUpdate($id: String!, $input: CommentUpdateInput!) { commentUpdate(id: $id, input: $input) { success comment { id body url updatedAt } } }"),
        .fields = &.{.{ .arg = "body", .gql = "body", .kind = .lint_str, .required = true }},
    },
    .{
        .op = .relations_update,
        .id_arg = "id",
        .mut_field = "issueRelationUpdate",
        .entity_field = "issueRelation",
        .out_key = "relation",
        .retryable = true,
        .query = g("mutation UpdateRelation($id: String!, $input: IssueRelationUpdateInput!) { issueRelationUpdate(id: $id, input: $input) { success issueRelation { id type issue { id identifier } relatedIssue { id identifier } } } }"),
        .fields = &.{.{ .arg = "type", .gql = "type", .default_str = "related" }},
    },
    .{
        .op = .attachments_update,
        .id_arg = "id",
        .mut_field = "attachmentUpdate",
        .entity_field = "attachment",
        .out_key = "attachment",
        .retryable = true,
        .query = g("mutation UpdateAttachment($id: String!, $input: AttachmentUpdateInput!) { attachmentUpdate(id: $id, input: $input) { success attachment { id title subtitle url updatedAt } } }"),
        .fields = &.{
            .{ .arg = "title", .gql = "title", .required = true },
            .{ .arg = "subtitle", .gql = "subtitle" },
        },
    },
    .{
        .op = .documents_update,
        .id_arg = "id",
        .mut_field = "documentUpdate",
        .entity_field = "document",
        .out_key = "document",
        .retryable = true,
        .empty_msg = "no document update fields provided",
        .query = g("mutation UpdateDocument($id: String!, $input: DocumentUpdateInput!) { documentUpdate(id: $id, input: $input) { success document { id title url updatedAt } } }"),
        .fields = &.{
            .{ .arg = "title", .gql = "title" },
            .{ .arg = "content", .gql = "content", .kind = .lint_str },
        },
    },
    .{
        .op = .milestones_create,
        .mut_field = "projectMilestoneCreate",
        .entity_field = "projectMilestone",
        .out_key = "milestone",
        .retryable = false,
        .query = g("mutation CreateMilestone($input: ProjectMilestoneCreateInput!) { projectMilestoneCreate(input: $input) { success projectMilestone { id name description targetDate sortOrder archivedAt project { id name } } } }"),
        .fields = &.{
            .{ .arg = "project_id", .gql = "projectId", .required = true },
            .{ .arg = "name", .gql = "name", .required = true },
            .{ .arg = "description", .gql = "description" },
            .{ .arg = "target_date", .gql = "targetDate" },
        },
    },
    .{
        .op = .milestones_update,
        .id_arg = "id",
        .mut_field = "projectMilestoneUpdate",
        .entity_field = "projectMilestone",
        .out_key = "milestone",
        .retryable = true,
        .empty_msg = "no milestone update fields provided",
        .query = g("mutation UpdateMilestone($id: String!, $input: ProjectMilestoneUpdateInput!) { projectMilestoneUpdate(id: $id, input: $input) { success projectMilestone { id name description targetDate } } }"),
        .fields = &.{
            .{ .arg = "name", .gql = "name" },
            .{ .arg = "description", .gql = "description" },
            .{ .arg = "target_date", .gql = "targetDate" },
        },
    },
    .{
        .op = .cycles_update,
        .id_arg = "id",
        .mut_field = "cycleUpdate",
        .entity_field = "cycle",
        .out_key = "cycle",
        .retryable = true,
        .empty_msg = "no cycle update fields provided",
        .query = g("mutation UpdateCycle($id: String!, $input: CycleUpdateInput!) { cycleUpdate(id: $id, input: $input) { success cycle { id number name description startsAt endsAt } } }"),
        .fields = &.{
            .{ .arg = "name", .gql = "name" },
            .{ .arg = "description", .gql = "description" },
            .{ .arg = "starts_at", .gql = "startsAt" },
            .{ .arg = "ends_at", .gql = "endsAt" },
        },
    },
    .{
        .op = .labels_update,
        .id_arg = "id",
        .mut_field = "issueLabelUpdate",
        .entity_field = "issueLabel",
        .out_key = "label",
        .retryable = true,
        .empty_msg = "no label update fields provided",
        .query = g("mutation UpdateLabel($id: String!, $input: IssueLabelUpdateInput!) { issueLabelUpdate(id: $id, input: $input) { success issueLabel { id name color description } } }"),
        .fields = &.{
            .{ .arg = "name", .gql = "name" },
            .{ .arg = "color", .gql = "color" },
            .{ .arg = "description", .gql = "description" },
        },
    },
    .{
        .op = .project_updates_create,
        .mut_field = "projectUpdateCreate",
        .entity_field = "projectUpdate",
        .out_key = "project_update",
        .retryable = false,
        .query = g("mutation CreateProjectUpdate($input: ProjectUpdateCreateInput!) { projectUpdateCreate(input: $input) { success projectUpdate { id body health url createdAt project { id name } } } }"),
        .fields = &.{
            .{ .arg = "project_id", .gql = "projectId", .required = true },
            .{ .arg = "body", .gql = "body", .kind = .lint_str, .required = true },
            .{ .arg = "health", .gql = "health" },
        },
    },
    .{
        .op = .project_updates_update,
        .id_arg = "id",
        .mut_field = "projectUpdateUpdate",
        .entity_field = "projectUpdate",
        .out_key = "project_update",
        .retryable = true,
        .empty_msg = "provide body and/or health to update",
        .query = g("mutation UpdateProjectUpdate($id: String!, $input: ProjectUpdateUpdateInput!) { projectUpdateUpdate(id: $id, input: $input) { success projectUpdate { id body health url updatedAt } } }"),
        .fields = &.{
            .{ .arg = "body", .gql = "body", .kind = .lint_str },
            .{ .arg = "health", .gql = "health" },
        },
    },
    .{
        .op = .initiatives_create,
        .mut_field = "initiativeCreate",
        .entity_field = "initiative",
        .out_key = "initiative",
        .retryable = false,
        .query = g("mutation CreateInitiative($input: InitiativeCreateInput!) { initiativeCreate(input: $input) { success initiative { id name description status url targetDate } } }"),
        .fields = &.{
            .{ .arg = "name", .gql = "name", .required = true },
            .{ .arg = "description", .gql = "description" },
            .{ .arg = "content", .gql = "content" },
            .{ .arg = "status", .gql = "status" },
            .{ .arg = "target_date", .gql = "targetDate" },
            .{ .arg = "owner_id", .gql = "ownerId" },
            .{ .arg = "color", .gql = "color" },
            .{ .arg = "icon", .gql = "icon" },
        },
    },
    .{
        .op = .initiatives_update,
        .id_arg = "id",
        .mut_field = "initiativeUpdate",
        .entity_field = "initiative",
        .out_key = "initiative",
        .retryable = true,
        .empty_msg = "no initiative update fields provided",
        .query = g("mutation UpdateInitiative($id: String!, $input: InitiativeUpdateInput!) { initiativeUpdate(id: $id, input: $input) { success initiative { id name description status url targetDate updatedAt } } }"),
        .fields = &.{
            .{ .arg = "name", .gql = "name" },
            .{ .arg = "description", .gql = "description" },
            .{ .arg = "content", .gql = "content" },
            .{ .arg = "status", .gql = "status" },
            .{ .arg = "target_date", .gql = "targetDate" },
            .{ .arg = "owner_id", .gql = "ownerId" },
        },
    },
    .{
        .op = .initiatives_add_project,
        .mut_field = "initiativeToProjectCreate",
        .entity_field = "initiativeToProject",
        .out_key = "link",
        .retryable = true,
        .query = g("mutation InitiativeAddProject($input: InitiativeToProjectCreateInput!) { initiativeToProjectCreate(input: $input) { success initiativeToProject { id initiative { id name } project { id name } } } }"),
        .fields = &.{
            .{ .arg = "initiative_id", .gql = "initiativeId", .required = true },
            .{ .arg = "project_id", .gql = "projectId", .required = true },
        },
    },
    .{
        .op = .initiative_updates_create,
        .mut_field = "initiativeUpdateCreate",
        .entity_field = "initiativeUpdate",
        .out_key = "initiative_update",
        .retryable = false,
        .query = g("mutation CreateInitiativeUpdate($input: InitiativeUpdateCreateInput!) { initiativeUpdateCreate(input: $input) { success initiativeUpdate { id body health url createdAt initiative { id name } } } }"),
        .fields = &.{
            .{ .arg = "initiative_id", .gql = "initiativeId", .required = true },
            .{ .arg = "body", .gql = "body", .kind = .lint_str, .required = true },
            .{ .arg = "health", .gql = "health" },
        },
    },
    .{
        .op = .initiative_updates_update,
        .id_arg = "id",
        .mut_field = "initiativeUpdateUpdate",
        .entity_field = "initiativeUpdate",
        .out_key = "initiative_update",
        .retryable = true,
        .empty_msg = "provide body and/or health to update",
        .query = g("mutation UpdateInitiativeUpdate($id: String!, $input: InitiativeUpdateUpdateInput!) { initiativeUpdateUpdate(id: $id, input: $input) { success initiativeUpdate { id body health url updatedAt } } }"),
        .fields = &.{
            .{ .arg = "body", .gql = "body", .kind = .lint_str },
            .{ .arg = "health", .gql = "health" },
        },
    },
    .{
        .op = .views_create,
        .mut_field = "customViewCreate",
        .entity_field = "customView",
        .out_key = "view",
        .retryable = false,
        .query = g("mutation CreateView($input: CustomViewCreateInput!) { customViewCreate(input: $input) { success customView { id name description shared } } }"),
        .fields = &.{
            .{ .arg = "name", .gql = "name", .required = true },
            .{ .arg = "description", .gql = "description" },
            .{ .arg = "team_id", .gql = "teamId" },
            .{ .arg = "shared", .gql = "shared", .kind = .bool_val },
            .{ .arg = "filter_data", .gql = "filterData", .kind = .obj_val },
        },
    },
    .{
        .op = .views_update,
        .id_arg = "id",
        .mut_field = "customViewUpdate",
        .entity_field = "customView",
        .out_key = "view",
        .retryable = true,
        .empty_msg = "no view update fields provided",
        .query = g("mutation UpdateView($id: String!, $input: CustomViewUpdateInput!) { customViewUpdate(id: $id, input: $input) { success customView { id name description shared updatedAt } } }"),
        .fields = &.{
            .{ .arg = "name", .gql = "name" },
            .{ .arg = "description", .gql = "description" },
            .{ .arg = "shared", .gql = "shared", .kind = .bool_val },
            .{ .arg = "filter_data", .gql = "filterData", .kind = .obj_val },
        },
    },
};

// ---------------------------------------------------------------------------
// Custom GraphQL Documents (comptime-minified)
// ---------------------------------------------------------------------------

const VIEWER_QUERY = g("query Viewer { viewer { id name displayName email active admin } organization { id name urlKey } }");
const CREATE_LABEL_MUTATION = g("mutation CreateLabel($input: IssueLabelCreateInput!) { issueLabelCreate(input: $input) { success issueLabel { id name color description team { id key name } } } }");
const GET_DOCUMENT_QUERY = g("query GetDocument($id: String!) { document(id: $id) { id title slugId icon url content updatedAt archivedAt project { id name } issue { id identifier title } creator { id name email } } }");
const CREATE_DOCUMENT_MUTATION = g("mutation CreateDocument($input: DocumentCreateInput!) { documentCreate(input: $input) { success document { id title slugId icon url content archivedAt project { id name } issue { id identifier title } creator { id name email } } } }");
const GET_INITIATIVE_BY_FILTER_QUERY = g("query GetInitiative($id: ID!) { initiatives(filter: { id: { eq: $id } }, includeArchived: true, first: 1) { nodes { id name description content status color icon url targetDate archivedAt owner { id name email } projects(first: 50) { nodes { id name status { id name type } } } } } }");
const LIST_INITIATIVE_TO_PROJECTS_QUERY = g("query ListInitiativeToProjects($first: Int!) { initiativeToProjects(first: $first) { nodes { id initiative { id } project { id } } } }");
const INITIATIVE_REMOVE_PROJECT_MUTATION = g("mutation InitiativeRemoveProject($id: String!) { initiativeToProjectDelete(id: $id) { success } }");
const CREATE_RELATION_MUTATION = g("mutation CreateRelation($input: IssueRelationCreateInput!) { issueRelationCreate(input: $input) { success issueRelation { id type issue { id identifier } relatedIssue { id identifier } } } }");
const CREATE_PROJECT_MUTATION = g("mutation CreateProject($input: ProjectCreateInput!) { projectCreate(input: $input) { success project { id name description status { id name type } url startDate targetDate } } }");
const UPDATE_PROJECT_MUTATION = g("mutation UpdateProject($id: String!, $input: ProjectUpdateInput!) { projectUpdate(id: $id, input: $input) { success project { id name description status { id name type } url startDate targetDate updatedAt } } }");
const BULK_UPDATE_MUTATION = g("mutation IssueBatchUpdate($ids: [UUID!]!, $input: IssueUpdateInput!) { issueBatchUpdate(ids: $ids, input: $input) { success issues { id identifier title updatedAt state { name } } } }");
const LIST_RELATIONS_QUERY = g("query ListRelations($id: String!) { issue(id: $id) { id identifier relations(first: 100) { nodes { id type relatedIssue { id identifier title } } } inverseRelations(first: 100) { nodes { id type issue { id identifier title } } } } }");
const LIST_ATTACHMENTS_QUERY = g("query ListAttachments($id: String!) { issue(id: $id) { id identifier attachments(first: 100) { nodes { id title subtitle url sourceType metadata createdAt updatedAt creator { id name email } } } } }");
const LINK_URL_MUTATION = g("mutation LinkUrl($issueId: String!, $url: String!, $title: String) { attachmentLinkURL(issueId: $issueId, url: $url, title: $title) { success attachment { id title url sourceType } } }");
const MATERIALIZE_VIEW_QUERY = g("query MaterializeView($id: String!, $first: Int!, $after: String) { customView(id: $id) { id issues(first: $first, after: $after) { nodes { id identifier title priority url updatedAt state { name type } assignee { name email } } pageInfo { hasNextPage endCursor } } } }");
const LIST_AGENT_SESSIONS_QUERY = g("query ListAgentSessions($first: Int!, $after: String) { agentSessions(first: $first, after: $after) { nodes { id status createdAt updatedAt endedAt issue { id identifier title } creator { id name email } } pageInfo { hasNextPage endCursor } } }");
const LIST_TEAM_MEMBERS_QUERY = g("query ListTeamMembers($key: String!) { teams(filter: { key: { eq: $key } }, first: 1) { nodes { id key name members(first: 250) { nodes { id name displayName email active admin } } } } }");
const LOOKUP_LABEL_QUERY = g("query LookupLabel($filter: IssueLabelFilter, $first: Int!) { issueLabels(filter: $filter, first: $first) { nodes { id name color description team { id key } } } }");
const LOOKUP_STATE_QUERY = g("query LookupState($filter: WorkflowStateFilter, $first: Int!) { workflowStates(filter: $filter, first: $first) { nodes { id name type color position team { id key name } } } }");
const LOOKUP_USER_QUERY = g("query LookupUser($email: String!) { users(filter: { email: { eqIgnoreCase: $email } }, first: 5) { nodes { id name displayName email active admin } } }");
const PULL_PROJECT_QUERY = g("query PullProject($id: String!, $first: Int!) { project(id: $id) { id name description content icon status { id name type } url startDate targetDate updatedAt issues(first: $first) { nodes { id identifier title description priority estimate dueDate url updatedAt state { id name type } assignee { name email } labels { nodes { name } } } } } }");
const DIFF_ISSUE_QUERY = g("query DiffIssueRemote($id: String!) { issue(id: $id) { id identifier title description updatedAt } }");
const DIFF_PROJECT_QUERY = g("query DiffProjectRemote($id: String!) { project(id: $id) { id name description content updatedAt } }");

// ---------------------------------------------------------------------------
// Comptime O(1) Dispatch Table (zero linear scans across 47 declarative ops)
// ---------------------------------------------------------------------------

const DispatchKind = enum(u8) {
    custom = 0,
    confirm_mut = 1,
    single_get = 2,
    list_op = 3,
    mapped_mut = 4,
};

const DispatchEntry = packed struct(u16) {
    kind: DispatchKind = .custom,
    index: u8 = 0,
};

const DISPATCH_TABLE: [@typeInfo(ops.OpId).@"enum".field_names.len]DispatchEntry = blk: {
    @setEvalBranchQuota(20_000);
    std.debug.assert(CONFIRM_MUTS.len <= std.math.maxInt(u8));
    std.debug.assert(SINGLE_GETS.len <= std.math.maxInt(u8));
    std.debug.assert(LIST_OPS.len <= std.math.maxInt(u8));
    std.debug.assert(MAPPED_MUTS.len <= std.math.maxInt(u8));

    var table: [@typeInfo(ops.OpId).@"enum".field_names.len]DispatchEntry = @splat(.{});
    for (CONFIRM_MUTS, 0..) |spec, i| {
        const slot = @backingInt(spec.op);
        if (table[slot].kind != .custom) @compileError("duplicate OpId in CONFIRM_MUTS");
        table[slot] = .{ .kind = .confirm_mut, .index = @intCast(i) };
    }
    for (SINGLE_GETS, 0..) |spec, i| {
        const slot = @backingInt(spec.op);
        if (table[slot].kind != .custom) @compileError("OpId collision in SINGLE_GETS");
        table[slot] = .{ .kind = .single_get, .index = @intCast(i) };
    }
    for (LIST_OPS, 0..) |spec, i| {
        const slot = @backingInt(spec.op);
        if (table[slot].kind != .custom) @compileError("OpId collision in LIST_OPS");
        table[slot] = .{ .kind = .list_op, .index = @intCast(i) };
    }
    for (MAPPED_MUTS, 0..) |spec, i| {
        const slot = @backingInt(spec.op);
        if (table[slot].kind != .custom) @compileError("OpId collision in MAPPED_MUTS");
        table[slot] = .{ .kind = .mapped_mut, .index = @intCast(i) };
    }
    break :blk table;
};

// ---------------------------------------------------------------------------
// Unified Entry Points (`noinline` keeps Wasm `Session.step` small!)
// ---------------------------------------------------------------------------

pub noinline fn start(
    arena: std.mem.Allocator,
    op_id: ops.OpId,
    args: std.json.ObjectMap,
    is_mcp: bool,
    workspace: ?[]const u8,
) !DomainAction {
    const entry = DISPATCH_TABLE[@backingInt(op_id)];
    switch (entry.kind) {
        .confirm_mut => {
            const spec = CONFIRM_MUTS[entry.index];
            std.debug.assert(spec.op == op_id);
            if (!(json_util.getBool(args, "confirm") orelse false)) {
                return doneErr(arena, is_mcp, .validation_error, try json_util.concatSlices(arena, &.{ spec.tool_label, " requires confirm=true" }), "pass --yes / confirm=true");
            }
            return gql(spec.query, try json_util.idVarsJson(arena, json_util.getStr(args, spec.arg_key) orelse ""), spec.retryable, 0);
        },
        .single_get => {
            const spec = SINGLE_GETS[entry.index];
            std.debug.assert(spec.op == op_id);
            return gql(spec.query, try json_util.idVarsJson(arena, json_util.getStr(args, "id") orelse ""), true, 0);
        },
        .list_op => {
            const spec = LIST_OPS[entry.index];
            std.debug.assert(spec.op == op_id);
            return gql(spec.query, try buildListVars(arena, args, spec), true, 0);
        },
        .mapped_mut => {
            const spec = MAPPED_MUTS[entry.index];
            std.debug.assert(spec.op == op_id);
            const vars = try buildMappedInputVars(arena, args, spec) orelse {
                return doneErr(arena, is_mcp, .validation_error, spec.empty_msg, null);
            };
            return gql(spec.query, vars, spec.retryable, 0);
        },
        .custom => {},
    }

    // 5. Custom domain operations
    switch (op_id) {
        .users_viewer, .auth_refresh_whoami => return gql(VIEWER_QUERY, null, true, 0),
        .teams_get => {
            const team = std.mem.trim(u8, json_util.getStr(args, "team") orelse "", " \t\r\n");
            if (team.len == 0) return doneErr(arena, is_mcp, .validation_error, "team key is required", null);
            return gql(ops_projects.RESOLVE_TEAM_BY_KEY_QUERY, try keyVarsJson(arena, try json_util.toUpper(arena, team)), true, 0);
        },
        .documents_get => return gql(GET_DOCUMENT_QUERY, try json_util.idVarsJson(arena, json_util.getStr(args, "id") orelse ""), true, 0),
        .documents_create => {
            const proj_id = json_util.getStr(args, "project_id");
            const issue_id = json_util.getStr(args, "issue_id");
            if (proj_id == null and issue_id == null) {
                return doneErr(arena, is_mcp, .validation_error, "create_document requires project_id or issue_id", "pass --project-id or --issue");
            }
            if (issue_id) |iid| {
                const norm = try normalizeId(arena, iid);
                if (!graphql.isUuid(norm)) {
                    if (!graphql.isSafeIssueIdentifier(norm)) {
                        return doneErr(arena, is_mcp, .validation_error, "invalid issue_id", "expected TEAM-123 or UUID");
                    }
                    return gql(ops_social.RESOLVE_ISSUE_ID_QUERY, try json_util.idVarsJson(arena, norm), true, 1);
                }
            }
            return gql(CREATE_DOCUMENT_MUTATION, try buildCreateDocumentVars(arena, args, issue_id), false, 2);
        },
        .initiatives_get => return gql(GET_INITIATIVE_BY_FILTER_QUERY, try json_util.idVarsJson(arena, json_util.getStr(args, "id") orelse ""), true, 0),
        .initiatives_remove_project => {
            if (!(json_util.getBool(args, "confirm") orelse false)) {
                return doneErr(arena, is_mcp, .validation_error, "initiative_remove_project requires confirm=true", "pass --yes / confirm=true");
            }
            return gql(LIST_INITIATIVE_TO_PROJECTS_QUERY, "{\"first\":250}", true, 1);
        },
        .labels_create => {
            const name = std.mem.trim(u8, json_util.getStr(args, "name") orelse "", " \t\r\n");
            if (name.len == 0) return doneErr(arena, is_mcp, .validation_error, "label name cannot be empty", null);
            if (json_util.getStr(args, "team")) |t| {
                if (t.len > 0) {
                    return gql(ops_projects.RESOLVE_TEAM_ID_QUERY, try keyVarsJson(arena, try json_util.toUpper(arena, t)), true, 1);
                }
            }
            return gql(CREATE_LABEL_MUTATION, try buildCreateLabelVars(arena, args, null), false, 2);
        },
        .projects_create => {
            const team = std.mem.trim(u8, json_util.getStr(args, "team") orelse "", " \t\r\n");
            const name = std.mem.trim(u8, json_util.getStr(args, "name") orelse "", " \t\r\n");
            if (team.len == 0 or name.len == 0) return doneErr(arena, is_mcp, .validation_error, "team and project name are required", null);
            const needs_statuses = json_util.getStr(args, "status_id") == null and json_util.getStr(args, "state") != null;
            const q = if (needs_statuses) ops_projects.RESOLVE_TEAM_AND_PROJECT_STATUSES_QUERY else ops_projects.RESOLVE_TEAM_ID_QUERY;
            return gql(q, try keyVarsJson(arena, try json_util.toUpper(arena, team)), true, 1);
        },
        .projects_update => {
            if (json_util.getStr(args, "status_id") == null and json_util.getStr(args, "state") != null) {
                return gql(ops_projects.PROJECT_STATUSES_QUERY, null, true, 1);
            }
            const vars = try buildUpdateProjectVars(arena, args, json_util.getStr(args, "status_id")) orelse {
                return doneErr(arena, is_mcp, .validation_error, "no project update fields provided", null);
            };
            return gql(UPDATE_PROJECT_MUTATION, vars, true, 2);
        },
        .relations_create => {
            const src = try normalizeId(arena, json_util.getStr(args, "identifier") orelse "");
            const dst = try normalizeId(arena, json_util.getStr(args, "target") orelse "");
            const rel_type = json_util.getStr(args, "type") orelse "";
            if (!graphql.isSafeIssueIdentifier(src) or !graphql.isSafeIssueIdentifier(dst)) {
                return doneErr(arena, is_mcp, .validation_error, "invalid source or target issue identifier", "expected TEAM-123 or UUID");
            }
            if (!std.mem.eql(u8, rel_type, "blocks") and !std.mem.eql(u8, rel_type, "blocked_by") and !std.mem.eql(u8, rel_type, "related") and !std.mem.eql(u8, rel_type, "duplicate")) {
                return doneErr(arena, is_mcp, .validation_error, "unsupported relation type", "pick one of: blocks, blocked_by, related, duplicate");
            }
            if (graphql.isUuid(src) and graphql.isUuid(dst)) {
                return gql(CREATE_RELATION_MUTATION, try buildCreateRelationVars(arena, src, dst, rel_type), true, 2);
            }
            const q = try json_util.concatSlices(arena, &.{ "query ResolveRelIssues{src:issue(id:\"", src, "\"){id} dst:issue(id:\"", dst, "\"){id}}" });
            return gql(q, null, true, 1);
        },
        .issues_bulk_update => {
            const items = json_util.getArr(args, "identifiers") orelse return doneErr(arena, is_mcp, .validation_error, "identifiers array is required", null);
            if (items.len == 0 or items.len > ports.MAX_BATCH_SIZE) return doneErr(arena, is_mcp, .validation_error, "identifiers must have 1..50 items", null);
            if (!hasBulkUpdateFields(args)) return doneErr(arena, is_mcp, .validation_error, "no bulk update fields provided", null);

            // Fast 1-RTT path when all identifiers are already UUIDs (e.g. DO mirror pre-resolved)!
            var all_uuids = true;
            var uuids: std.ArrayList([]const u8) = .empty;
            for (items) |item| {
                if (item != .string) continue;
                if (graphql.isUuid(item.string)) {
                    try uuids.append(arena, item.string);
                } else {
                    all_uuids = false;
                }
            }
            if (all_uuids and uuids.items.len > 0) {
                const vars = (try buildBulkUpdateVars(arena, args, uuids.items)).?;
                return gql(BULK_UPDATE_MUTATION, vars, true, 2);
            }

            var qb: std.Io.Writer.Allocating = .init(arena);
            var num_buf: [24]u8 = undefined;
            try qb.writer.writeAll("query BulkResolve{");
            for (items, 0..) |item, i| {
                if (item != .string) continue;
                const q_id = try json_util.jsonQuote(arena, item.string);
                try qb.writer.writeAll(" i");
                try qb.writer.writeAll(json_util.fmtUintBuf(&num_buf, i));
                try qb.writer.writeAll(":issue(id:");
                try qb.writer.writeAll(q_id);
                try qb.writer.writeAll("){id}");
            }
            try qb.writer.writeByte('}');
            return gql(qb.written(), null, true, 1);
        },
        .relations_list => return gql(LIST_RELATIONS_QUERY, try json_util.idVarsJson(arena, json_util.getStr(args, "identifier") orelse ""), true, 0),
        .attachments_list => return gql(LIST_ATTACHMENTS_QUERY, try json_util.idVarsJson(arena, json_util.getStr(args, "identifier") orelse ""), true, 0),
        .attachments_link_url => {
            const raw_id = try normalizeId(arena, json_util.getStr(args, "identifier") orelse "");
            if (graphql.isUuid(raw_id)) {
                return gql(LINK_URL_MUTATION, try buildLinkUrlVars(arena, args, raw_id), true, 2);
            }
            return gql(ops_social.RESOLVE_ISSUE_ID_QUERY, try json_util.idVarsJson(arena, raw_id), true, 1);
        },
        .views_materialize => {
            var vo: std.Io.Writer.Allocating = .init(arena);
            var vw: std.json.Stringify = .{ .writer = &vo.writer };
            var ow = json_util.ObjWriter.init(&vw);
            try vw.beginObject();
            try ow.kvStr("id", json_util.getStr(args, "id") orelse "");
            try ow.kvInt("first", @max(@as(i64, 1), @min(json_util.getInt(args, "limit") orelse 50, 250)));
            try ow.kvOptStr("after", json_util.getStr(args, "cursor"));
            try vw.endObject();
            return gql(MATERIALIZE_VIEW_QUERY, vo.written(), true, 0);
        },
        .agent_sessions_list => return gql(LIST_AGENT_SESSIONS_QUERY, try json_util.pageVarsJson(arena, @max(@as(i64, 1), @min(json_util.getInt(args, "limit") orelse 25, 250)), json_util.getStr(args, "cursor"), null), true, 0),
        .team_members_list => return gql(LIST_TEAM_MEMBERS_QUERY, try keyVarsJson(arena, try json_util.toUpper(arena, json_util.getStr(args, "team") orelse "")), true, 0),
        .lookup_label => {
            var vo: std.Io.Writer.Allocating = .init(arena);
            var vw: std.json.Stringify = .{ .writer = &vo.writer };
            var ow = json_util.ObjWriter.init(&vw);
            try vw.beginObject();
            try ow.kvInt("first", 50);
            try vw.objectField("filter");
            try vw.beginObject();
            try ow.kvEqIgnoreCaseFilter("name", json_util.getStr(args, "name") orelse "");
            try vw.endObject();
            try vw.endObject();
            return gql(LOOKUP_LABEL_QUERY, vo.written(), true, 0);
        },
        .lookup_state => {
            var vo: std.Io.Writer.Allocating = .init(arena);
            var vw: std.json.Stringify = .{ .writer = &vo.writer };
            var ow = json_util.ObjWriter.init(&vw);
            try vw.beginObject();
            try ow.kvInt("first", 25);
            try vw.objectField("filter");
            try vw.beginObject();
            try ow.kvEqIgnoreCaseFilter("name", json_util.getStr(args, "name") orelse "");
            if (json_util.getStr(args, "team")) |tk| {
                try ow.kvNestedEqFilter("team", "key", try json_util.toUpper(arena, tk));
            }
            try vw.endObject();
            try vw.endObject();
            return gql(LOOKUP_STATE_QUERY, vo.written(), true, 0);
        },
        .lookup_user => {
            var vo: std.Io.Writer.Allocating = .init(arena);
            var vw: std.json.Stringify = .{ .writer = &vo.writer };
            var ow = json_util.ObjWriter.init(&vw);
            try vw.beginObject();
            try ow.kvStr("email", json_util.getStr(args, "email") orelse "");
            try vw.endObject();
            return gql(LOOKUP_USER_QUERY, vo.written(), true, 0);
        },
        .pull_project => {
            var vo: std.Io.Writer.Allocating = .init(arena);
            var vw: std.json.Stringify = .{ .writer = &vo.writer };
            var ow = json_util.ObjWriter.init(&vw);
            try vw.beginObject();
            try ow.kvStr("id", json_util.getStr(args, "project_id") orelse "");
            try ow.kvInt("first", @max(@as(i64, 1), @min(json_util.getInt(args, "limit") orelse 100, 250)));
            try vw.endObject();
            return gql(PULL_PROJECT_QUERY, vo.written(), true, 0);
        },
        .cache_diff_issue => return gql(DIFF_ISSUE_QUERY, try json_util.idVarsJson(arena, json_util.getStr(args, "identifier") orelse ""), true, 0),
        .cache_diff_project => return gql(DIFF_PROJECT_QUERY, try json_util.idVarsJson(arena, json_util.getStr(args, "project_id") orelse ""), true, 0),
        .plan_lint => return execPlanLint(arena, args, is_mcp),
        .auth_list_workspaces => {
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            var ow = json_util.ObjWriter.init(&jw);
            try json_util.EnvelopeBuilder.begin(&jw, true);
            try jw.objectField("workspaces");
            try jw.beginArray();
            if (workspace) |ws| try jw.write(ws);
            try jw.endArray();
            try ow.kvNullStr("default", workspace);
            try json_util.EnvelopeBuilder.end(&jw);
            return doneOk(out.written());
        },
        .custom_fields_list, .custom_fields_get, .custom_fields_set => {
            return doneErr(arena, is_mcp, .validation_error, "Linear public GraphQL API does not currently expose issueFields/custom field roots on this workspace", "verify workspace custom field API availability via `raw_graphql` or Linear changelog");
        },
        .plan_apply, .plan_diff, .plan_pull, .cache_push, .cache_gc, .lint_files, .auth_set_default_workspace, .config_set_workspace_default_team => {
            return doneErr(arena, is_mcp, .validation_error, "local filesystem/config operation requires native CLI or local stdio MCP host", "in remote/Cloudflare mode use stateless alternatives (`lint_text`, `review_linear_changes`, `publish_linear_changes`, `update_issue`)");
        },
        else => return doneErr(arena, is_mcp, .validation_error, "unsupported operation", null),
    }
}

pub noinline fn finish(
    arena: std.mem.Allocator,
    op_id: ops.OpId,
    stage: u8,
    args: std.json.ObjectMap,
    parsed: std.json.Value,
    is_mcp: bool,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) !DomainAction {
    const entry = DISPATCH_TABLE[@backingInt(op_id)];
    switch (entry.kind) {
        .confirm_mut => {
            const spec = CONFIRM_MUTS[entry.index];
            std.debug.assert(spec.op == op_id);
            return formatMutation(arena, parsed, spec.mut_field, null, "", is_mcp, telemetry, workspace);
        },
        .single_get => {
            const spec = SINGLE_GETS[entry.index];
            std.debug.assert(spec.op == op_id);
            return formatSingle(arena, parsed, spec.root_field, spec.out_key, is_mcp, telemetry, workspace);
        },
        .list_op => {
            const spec = LIST_OPS[entry.index];
            std.debug.assert(spec.op == op_id);
            return formatConnection(arena, parsed, &.{ "data", spec.conn_field }, spec.out_key, telemetry, workspace);
        },
        .mapped_mut => {
            const spec = MAPPED_MUTS[entry.index];
            std.debug.assert(spec.op == op_id);
            return formatMutation(arena, parsed, spec.mut_field, spec.entity_field, spec.out_key, is_mcp, telemetry, workspace);
        },
        .custom => {},
    }

    // 5. Custom domain finishers
    switch (op_id) {
        .users_viewer, .auth_refresh_whoami => {
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            var ow = json_util.ObjWriter.init(&jw);
            try json_util.EnvelopeBuilder.begin(&jw, true);
            try ow.kvVal("viewer", json_util.getPathVal(parsed, &.{ "data", "viewer" }) orelse .null);
            try ow.kvVal("organization", json_util.getPathVal(parsed, &.{ "data", "organization" }) orelse .null);
            try telemetry.writeMetaJson(workspace, &jw);
            try json_util.EnvelopeBuilder.end(&jw);
            return doneOk(out.written());
        },
        .teams_get => {
            const nodes = getPathArr(parsed, &.{ "data", "teams", "nodes" }) orelse &.{};
            if (nodes.len == 0 or nodes[0] != .object) {
                return doneErr(arena, is_mcp, .not_found, try json_util.concatSlices(arena, &.{ "team not found: ", json_util.getStr(args, "team") orelse "" }), "run `lebop teams` to list available team keys");
            }
            const t = nodes[0];
            const to = t.object;
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            var ow = json_util.ObjWriter.init(&jw);
            try json_util.EnvelopeBuilder.begin(&jw, true);
            try jw.objectField("team");
            try jw.beginObject();
            try ow.kvStr("id", json_util.getStr(to, "id") orelse "");
            try ow.kvStr("key", json_util.getStr(to, "key") orelse "");
            try ow.kvStr("name", json_util.getStr(to, "name") orelse "");
            try jw.objectField("states");
            try writeValArr(&jw, getPathArr(t, &.{ "states", "nodes" }));
            try jw.objectField("labels");
            try writeValArr(&jw, getPathArr(t, &.{ "labels", "nodes" }));
            try jw.objectField("projects");
            try writeValArr(&jw, getPathArr(t, &.{ "projects", "nodes" }));
            try jw.endObject();
            try telemetry.writeMetaJson(workspace, &jw);
            try json_util.EnvelopeBuilder.end(&jw);
            return doneOk(out.written());
        },
        .documents_get => {
            const doc = json_util.getPathObj(parsed, &.{ "data", "document" }) orelse {
                return doneErr(arena, is_mcp, .not_found, try json_util.concatSlices(arena, &.{ "document not found: ", json_util.getStr(args, "id") orelse "" }), "run `lebop docs` to discover document UUIDs");
            };
            const full_c = json_util.getBool(args, "full_content") orelse false;
            const max_b: ?usize = json_util.getPositiveUsize(args, "max_bytes");
            const applied = content_size.applyPolicy(json_util.getStr(doc, "content") orelse "", full_c, max_b);
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            var ow = json_util.ObjWriter.init(&jw);
            try json_util.EnvelopeBuilder.begin(&jw, true);
            try jw.objectField("document");
            try jw.beginObject();
            try ow.kvStr("id", json_util.getStr(doc, "id") orelse "");
            try ow.kvStr("title", json_util.getStr(doc, "title") orelse "");
            try ow.kvStr("url", json_util.getStr(doc, "url") orelse "");
            try ow.kvStr("updated_at", json_util.getStr(doc, "updatedAt") orelse "");
            try ow.kvVal("project", doc.get("project") orelse .null);
            try ow.kvVal("issue", doc.get("issue") orelse .null);
            try ow.kvStr("content", applied.value);
            try jw.endObject();
            try jw.objectField("content");
            try jw.beginObject();
            try ow.kvBool("content_truncated", applied.truncated);
            try ow.kvUsize("content_original_bytes", applied.original_bytes);
            try ow.kvUsize("content_limit_bytes", applied.limit_bytes);
            try jw.endObject();
            try telemetry.writeMetaJson(workspace, &jw);
            try json_util.EnvelopeBuilder.end(&jw);
            return doneOk(out.written());
        },
        .documents_create => {
            if (stage == 1) {
                const uid = json_util.getPathStr(parsed, &.{ "data", "issue", "id" }) orelse return doneErr(arena, is_mcp, .not_found, "issue not found", null);
                return gql(CREATE_DOCUMENT_MUTATION, try buildCreateDocumentVars(arena, args, uid), false, 2);
            }
            return formatMutation(arena, parsed, "documentCreate", "document", "document", is_mcp, telemetry, workspace);
        },
        .initiatives_get => {
            const nodes = getPathArr(parsed, &.{ "data", "initiatives", "nodes" }) orelse &.{};
            if (nodes.len == 0 or nodes[0] != .object) {
                return doneErr(arena, is_mcp, .not_found, try json_util.concatSlices(arena, &.{ "initiative not found: ", json_util.getStr(args, "id") orelse "" }), "run `lebop initiatives` to list initiative UUIDs");
            }
            return wrapSingleVal(arena, "initiative", nodes[0], telemetry, workspace);
        },
        .initiatives_remove_project => {
            if (stage == 1) {
                const nodes = getPathArr(parsed, &.{ "data", "initiativeToProjects", "nodes" }) orelse &.{};
                const want_i = json_util.getStr(args, "initiative_id") orelse "";
                const want_p = json_util.getStr(args, "project_id") orelse "";
                for (nodes) |n| {
                    if (n != .object) continue;
                    const iid = json_util.getPathStr(n, &.{ "initiative", "id" }) orelse "";
                    const pid = json_util.getPathStr(n, &.{ "project", "id" }) orelse "";
                    if (std.mem.eql(u8, iid, want_i) and std.mem.eql(u8, pid, want_p)) {
                        return gql(INITIATIVE_REMOVE_PROJECT_MUTATION, try json_util.idVarsJson(arena, json_util.getStr(n.object, "id") orelse ""), true, 2);
                    }
                }
                return doneErr(arena, is_mcp, .not_found, "project is not linked to that initiative", null);
            }
            return formatMutation(arena, parsed, "initiativeToProjectDelete", null, "", is_mcp, telemetry, workspace);
        },
        .labels_create => {
            if (stage == 1) {
                const nodes = getPathArr(parsed, &.{ "data", "teams", "nodes" }) orelse &.{};
                if (nodes.len == 0 or nodes[0] != .object) return doneErr(arena, is_mcp, .not_found, "team not found", "run `lebop teams` to list team keys");
                return gql(CREATE_LABEL_MUTATION, try buildCreateLabelVars(arena, args, json_util.getStr(nodes[0].object, "id")), false, 2);
            }
            return formatMutation(arena, parsed, "issueLabelCreate", "issueLabel", "label", is_mcp, telemetry, workspace);
        },
        .projects_create => {
            if (stage == 1) {
                const nodes = getPathArr(parsed, &.{ "data", "teams", "nodes" }) orelse &.{};
                if (nodes.len == 0 or nodes[0] != .object) return doneErr(arena, is_mcp, .not_found, "team not found", "run `lebop teams`");
                const team_id = json_util.getStr(nodes[0].object, "id") orelse "";
                var status_id = json_util.getStr(args, "status_id");
                if (status_id == null) {
                    if (json_util.getStr(args, "state")) |st| {
                        status_id = ops_projects.resolveProjectStatusId(parsed, st) orelse {
                            return doneErr(arena, is_mcp, .validation_error, try json_util.concatSlices(arena, &.{ "unknown project status: ", st }), "use one of Backlog, Planned, In Progress, Completed, Canceled or pass status_id");
                        };
                    }
                }
                return gql(CREATE_PROJECT_MUTATION, try buildCreateProjectVars(arena, args, team_id, status_id), false, 2);
            }
            return formatMutation(arena, parsed, "projectCreate", "project", "project", is_mcp, telemetry, workspace);
        },
        .projects_update => {
            if (stage == 1) {
                const wanted = json_util.getStr(args, "state") orelse "";
                const sid = ops_projects.resolveProjectStatusId(parsed, wanted) orelse {
                    return doneErr(arena, is_mcp, .validation_error, try json_util.concatSlices(arena, &.{ "unknown project status: ", wanted }), "use one of Backlog, Planned, In Progress, Completed, Canceled or pass status_id");
                };
                const vars = try buildUpdateProjectVars(arena, args, sid) orelse {
                    return doneErr(arena, is_mcp, .validation_error, "no project update fields provided", null);
                };
                return gql(UPDATE_PROJECT_MUTATION, vars, true, 2);
            }
            return formatMutation(arena, parsed, "projectUpdate", "project", "project", is_mcp, telemetry, workspace);
        },
        .relations_create => {
            if (stage == 1) {
                const src_uuid = json_util.getPathStr(parsed, &.{ "data", "src", "id" });
                const dst_uuid = json_util.getPathStr(parsed, &.{ "data", "dst", "id" });
                if (src_uuid == null or dst_uuid == null) return doneErr(arena, is_mcp, .not_found, "source or target issue not found", "verify both issue identifiers exist");
                return gql(CREATE_RELATION_MUTATION, try buildCreateRelationVars(arena, src_uuid.?, dst_uuid.?, json_util.getStr(args, "type") orelse "related"), true, 2);
            }
            return formatMutation(arena, parsed, "issueRelationCreate", "issueRelation", "relation", is_mcp, telemetry, workspace);
        },
        .issues_bulk_update => {
            if (stage == 1) {
                const data_obj = json_util.getPathObj(parsed, &.{"data"}) orelse return doneErr(arena, is_mcp, .not_found, "failed to resolve issue identifiers", null);
                var uuids: std.ArrayList([]const u8) = .empty;
                var it = data_obj.iterator();
                while (it.next()) |e| {
                    if (e.value_ptr.* == .object) {
                        if (json_util.getStr(e.value_ptr.*.object, "id")) |uid| try uuids.append(arena, uid);
                    }
                }
                if (uuids.items.len == 0) return doneErr(arena, is_mcp, .not_found, "none of the identifiers resolved to existing issues", null);
                const vars = try buildBulkUpdateVars(arena, args, uuids.items) orelse return doneErr(arena, is_mcp, .validation_error, "no bulk update fields provided", null);
                return gql(BULK_UPDATE_MUTATION, vars, true, 2);
            }
            return formatMutation(arena, parsed, "issueBatchUpdate", "issues", "issues", is_mcp, telemetry, workspace);
        },
        .relations_list => {
            const iss = json_util.getPathVal(parsed, &.{ "data", "issue" });
            if (iss == null or iss.? != .object) return doneErr(arena, is_mcp, .not_found, "issue not found", null);
            const rels = getPathArr(iss.?, &.{ "relations", "nodes" }) orelse &.{};
            const invs = getPathArr(iss.?, &.{ "inverseRelations", "nodes" }) orelse &.{};
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            var ow = json_util.ObjWriter.init(&jw);
            try json_util.EnvelopeBuilder.begin(&jw, true);
            try ow.kvStr("identifier", json_util.getStr(iss.?.object, "identifier") orelse "");
            try ow.kvUsize("count", rels.len + invs.len);
            try jw.objectField("relations");
            try writeValArr(&jw, rels);
            try jw.objectField("inverse_relations");
            try writeValArr(&jw, invs);
            try telemetry.writeMetaJson(workspace, &jw);
            try json_util.EnvelopeBuilder.end(&jw);
            return doneOk(out.written());
        },
        .attachments_list => {
            const iss = json_util.getPathVal(parsed, &.{ "data", "issue" });
            if (iss == null or iss.? != .object) return doneErr(arena, is_mcp, .not_found, "issue not found", null);
            const atts = getPathArr(iss.?, &.{ "attachments", "nodes" }) orelse &.{};
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            var ow = json_util.ObjWriter.init(&jw);
            try json_util.EnvelopeBuilder.begin(&jw, true);
            try ow.kvStr("identifier", json_util.getStr(iss.?.object, "identifier") orelse "");
            try ow.kvUsize("count", atts.len);
            try jw.objectField("attachments");
            try writeValArr(&jw, atts);
            try telemetry.writeMetaJson(workspace, &jw);
            try json_util.EnvelopeBuilder.end(&jw);
            return doneOk(out.written());
        },
        .attachments_link_url => {
            if (stage == 1) {
                const uid = json_util.getPathStr(parsed, &.{ "data", "issue", "id" }) orelse return doneErr(arena, is_mcp, .not_found, "issue not found", null);
                return gql(LINK_URL_MUTATION, try buildLinkUrlVars(arena, args, uid), true, 2);
            }
            return formatMutation(arena, parsed, "attachmentLinkURL", "attachment", "attachment", is_mcp, telemetry, workspace);
        },
        .views_materialize => {
            const cv = json_util.getPathObj(parsed, &.{ "data", "customView" }) orelse return doneErr(arena, is_mcp, .not_found, "custom view not found", null);
            _ = cv;
            return formatConnection(arena, parsed, &.{ "data", "customView", "issues" }, "issues", telemetry, workspace);
        },
        .agent_sessions_list => {
            const nodes = getPathArr(parsed, &.{ "data", "agentSessions", "nodes" }) orelse &.{};
            const want_status = json_util.getStr(args, "status");
            const want_issue = json_util.getStr(args, "issue_id");
            var filtered: std.ArrayList(std.json.Value) = .empty;
            for (nodes) |n| {
                if (n != .object) continue;
                if (want_status) |ws| {
                    if (!std.ascii.eqlIgnoreCase(json_util.getStr(n.object, "status") orelse "", ws)) continue;
                }
                if (want_issue) |wi| {
                    const iid = json_util.getPathStr(n, &.{ "issue", "id" }) orelse "";
                    const ident = json_util.getPathStr(n, &.{ "issue", "identifier" }) orelse "";
                    if (!std.mem.eql(u8, iid, wi) and !std.ascii.eqlIgnoreCase(ident, wi)) continue;
                }
                try filtered.append(arena, n);
            }
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            var ow = json_util.ObjWriter.init(&jw);
            try json_util.EnvelopeBuilder.begin(&jw, true);
            try ow.kvUsize("count", filtered.items.len);
            try jw.objectField("agent_sessions");
            try writeValArr(&jw, filtered.items);
            try telemetry.writeMetaJson(workspace, &jw);
            try json_util.EnvelopeBuilder.end(&jw);
            return doneOk(out.written());
        },
        .team_members_list => {
            const tnodes = getPathArr(parsed, &.{ "data", "teams", "nodes" }) orelse &.{};
            if (tnodes.len == 0 or tnodes[0] != .object) return doneErr(arena, is_mcp, .not_found, "team not found", null);
            const members = getPathArr(tnodes[0], &.{ "members", "nodes" }) orelse &.{};
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            var ow = json_util.ObjWriter.init(&jw);
            try json_util.EnvelopeBuilder.begin(&jw, true);
            try ow.kvStr("team", json_util.getStr(tnodes[0].object, "key") orelse "");
            try ow.kvUsize("count", members.len);
            try jw.objectField("members");
            try writeValArr(&jw, members);
            try telemetry.writeMetaJson(workspace, &jw);
            try json_util.EnvelopeBuilder.end(&jw);
            return doneOk(out.written());
        },
        .lookup_label => {
            const nodes = getPathArr(parsed, &.{ "data", "issueLabels", "nodes" }) orelse &.{};
            const want = json_util.getStr(args, "name") orelse "";
            const team_opt = json_util.getStr(args, "team");
            for (nodes) |n| {
                if (n != .object) continue;
                const nm = json_util.getStr(n.object, "name") orelse continue;
                if (!std.ascii.eqlIgnoreCase(nm, want)) continue;
                if (team_opt) |tk| {
                    if (json_util.getPathStr(n, &.{ "team", "key" })) |ntk| {
                        if (!std.ascii.eqlIgnoreCase(ntk, tk)) continue;
                    }
                }
                return wrapSingleVal(arena, "label", n, telemetry, workspace);
            }
            return doneErr(arena, is_mcp, .not_found, try json_util.concatSlices(arena, &.{ "label not found: ", want }), null);
        },
        .lookup_state => {
            const nodes = getPathArr(parsed, &.{ "data", "workflowStates", "nodes" }) orelse &.{};
            const want = json_util.getStr(args, "name") orelse "";
            for (nodes) |n| {
                if (n != .object) continue;
                const nm = json_util.getStr(n.object, "name") orelse continue;
                if (!std.ascii.eqlIgnoreCase(nm, want)) continue;
                return wrapSingleVal(arena, "state", n, telemetry, workspace);
            }
            return doneErr(arena, is_mcp, .not_found, try json_util.concatSlices(arena, &.{ "workflow state not found: ", want }), null);
        },
        .lookup_user => {
            const nodes = getPathArr(parsed, &.{ "data", "users", "nodes" }) orelse &.{};
            if (nodes.len == 0) return doneErr(arena, is_mcp, .not_found, "user not found for email", null);
            return wrapSingleVal(arena, "user", nodes[0], telemetry, workspace);
        },
        .pull_project => {
            const proj = json_util.getPathVal(parsed, &.{ "data", "project" });
            if (proj == null or proj.? != .object) return doneErr(arena, is_mcp, .not_found, "project not found", null);
            const issues = getPathArr(proj.?, &.{ "issues", "nodes" }) orelse &.{};
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            var ow = json_util.ObjWriter.init(&jw);
            try json_util.EnvelopeBuilder.begin(&jw, true);
            try ow.kvVal("project", proj.?);
            try ow.kvUsize("count", issues.len);
            try jw.objectField("issues");
            try writeValArr(&jw, issues);
            try telemetry.writeMetaJson(workspace, &jw);
            try json_util.EnvelopeBuilder.end(&jw);
            return doneOk(out.written());
        },
        .cache_diff_issue => {
            const iss = json_util.getPathObj(parsed, &.{ "data", "issue" }) orelse return doneErr(arena, is_mcp, .not_found, "issue not found", null);
            const remote = json_util.getStr(iss, "description") orelse "";
            const local = json_util.getStr(args, "local_description") orelse remote;
            const patch_opt = try diff_mod.createUnifiedPatch(arena, "remote", "local", remote, local, null, null, 3);
            return formatDiffEnvelope(arena, "identifier", json_util.getStr(iss, "identifier") orelse "", patch_opt, telemetry, workspace);
        },
        .cache_diff_project => {
            const proj = json_util.getPathObj(parsed, &.{ "data", "project" }) orelse return doneErr(arena, is_mcp, .not_found, "project not found", null);
            const remote = json_util.getStr(proj, "content") orelse json_util.getStr(proj, "description") orelse "";
            const local = json_util.getStr(args, "local_content") orelse remote;
            const patch_opt = try diff_mod.createUnifiedPatch(arena, "remote", "local", remote, local, null, null, 3);
            return formatDiffEnvelope(arena, "project_id", json_util.getStr(proj, "id") orelse "", patch_opt, telemetry, workspace);
        },
        else => return doneErr(arena, is_mcp, .validation_error, "unexpected domain finish", null),
    }
}

// ---------------------------------------------------------------------------
// Shared Non-Inlined Builders & Formatters
// ---------------------------------------------------------------------------

noinline fn buildListVars(arena: std.mem.Allocator, args: std.json.ObjectMap, spec: ListSpec) ![]const u8 {
    var vo: std.Io.Writer.Allocating = .init(arena);
    var vw: std.json.Stringify = .{ .writer = &vo.writer };
    var ow = json_util.ObjWriter.init(&vw);
    try vw.beginObject();
    try ow.kvInt("first", @max(@as(i64, 1), @min(json_util.getInt(args, "limit") orelse spec.default_limit, 250)));
    try ow.kvOptStr("after", json_util.getStr(args, "cursor"));
    if (spec.allow_archived) try ow.kvOptBool("includeArchived", json_util.getBool(args, "include_archived"));

    switch (spec.filter) {
        .none => {},
        .empty_obj => try ow.kvRaw("filter", "{}"),
        .project_id => {
            try vw.objectField("filter");
            try vw.beginObject();
            if (json_util.getStr(args, "project_id")) |pid| try ow.kvNestedEqFilter("project", "id", pid);
            try vw.endObject();
        },
        .initiative_id => {
            if (json_util.getStr(args, "initiative_id")) |iid| {
                try vw.objectField("filter");
                try vw.beginObject();
                try ow.kvNestedEqFilter("initiative", "id", iid);
                try vw.endObject();
            }
        },
        .team_key => {
            if (json_util.getStr(args, "team")) |tk| {
                if (tk.len > 0) {
                    try vw.objectField("filter");
                    try vw.beginObject();
                    try ow.kvNestedEqFilter("team", "key", try json_util.toUpper(arena, tk));
                    try vw.endObject();
                }
            }
        },
        .cycles => {
            try vw.objectField("filter");
            try vw.beginObject();
            if (json_util.getStr(args, "team")) |t| {
                if (t.len > 0) try ow.kvNestedEqFilter("team", "key", try json_util.toUpper(arena, t));
            }
            if (json_util.getBool(args, "active") orelse false) {
                try vw.objectField("isActive");
                try vw.beginObject();
                try ow.kvBool("eq", true);
                try vw.endObject();
            }
            try vw.endObject();
        },
        .labels => {
            try vw.objectField("filter");
            try vw.beginObject();
            if (json_util.getBool(args, "workspace_only") orelse false) {
                try ow.kvRaw("team", "{\"null\":true}");
            } else if (json_util.getStr(args, "team")) |t| {
                if (t.len > 0) {
                    try vw.objectField("or");
                    try vw.beginArray();
                    try vw.beginObject();
                    try ow.kvNestedEqFilter("team", "key", try json_util.toUpper(arena, t));
                    try vw.endObject();
                    try vw.beginObject();
                    try ow.kvRaw("team", "{\"null\":true}");
                    try vw.endObject();
                    try vw.endArray();
                }
            }
            try vw.endObject();
        },
    }
    try vw.endObject();
    return vo.written();
}

noinline fn buildMappedInputVars(arena: std.mem.Allocator, args: std.json.ObjectMap, spec: MappedMutSpec) !?[]const u8 {
    var vo: std.Io.Writer.Allocating = .init(arena);
    var vw: std.json.Stringify = .{ .writer = &vo.writer };
    var ow = json_util.ObjWriter.init(&vw);
    try vw.beginObject();
    if (spec.id_arg) |ik| try ow.kvStr("id", json_util.getStr(args, ik) orelse "");
    try vw.objectField("input");
    try vw.beginObject();
    var count: usize = 0;
    const do_lint = json_util.getBool(args, "lint_fix") orelse false;
    for (spec.fields) |f| {
        switch (f.kind) {
            .str => {
                if (json_util.getStr(args, f.arg)) |v| {
                    try ow.kvStr(f.gql, v);
                    count += 1;
                } else if (f.default_str) |def| {
                    try ow.kvStr(f.gql, def);
                    count += 1;
                } else if (f.required) {
                    try ow.kvStr(f.gql, "");
                    count += 1;
                }
            },
            .lint_str => {
                if (json_util.getStr(args, f.arg)) |raw| {
                    var s = raw;
                    if (do_lint) {
                        const lr = try lint.lintMarkdown(arena, s, true);
                        if (lr.fixed_text) |ft| s = ft;
                    }
                    try ow.kvStr(f.gql, s);
                    count += 1;
                } else if (f.required) {
                    try ow.kvStr(f.gql, "");
                    count += 1;
                }
            },
            .bool_val => {
                if (json_util.getBool(args, f.arg)) |b| {
                    try ow.kvBool(f.gql, b);
                    count += 1;
                }
            },
            .obj_val => {
                if (args.get(f.arg)) |v| {
                    if (v == .object) {
                        try ow.kvVal(f.gql, v);
                        count += 1;
                    }
                }
            },
        }
    }
    try vw.endObject();
    try vw.endObject();
    if (spec.id_arg != null and count == 0) return null;
    return vo.written();
}

noinline fn buildCreateDocumentVars(arena: std.mem.Allocator, args: std.json.ObjectMap, resolved_issue_uuid: ?[]const u8) ![]const u8 {
    var content = json_util.getStr(args, "content");
    if (content) |c| {
        if (json_util.getBool(args, "lint_fix") orelse false) {
            const res = try lint.lintMarkdown(arena, c, true);
            if (res.fixed_text) |ft| content = ft;
        }
    }
    var vo: std.Io.Writer.Allocating = .init(arena);
    var vw: std.json.Stringify = .{ .writer = &vo.writer };
    var ow = json_util.ObjWriter.init(&vw);
    try vw.beginObject();
    try vw.objectField("input");
    try vw.beginObject();
    try ow.kvStr("title", json_util.getStr(args, "title") orelse "");
    try ow.kvOptStr("content", content);
    try ow.kvOptStr("projectId", json_util.getStr(args, "project_id"));
    try ow.kvOptStr("issueId", resolved_issue_uuid);
    try vw.endObject();
    try vw.endObject();
    return vo.written();
}

noinline fn buildCreateLabelVars(arena: std.mem.Allocator, args: std.json.ObjectMap, team_id: ?[]const u8) ![]const u8 {
    var vo: std.Io.Writer.Allocating = .init(arena);
    var vw: std.json.Stringify = .{ .writer = &vo.writer };
    var ow = json_util.ObjWriter.init(&vw);
    try vw.beginObject();
    try vw.objectField("input");
    try vw.beginObject();
    try ow.kvStr("name", json_util.getStr(args, "name") orelse "");
    try ow.kvOptStr("teamId", team_id);
    try ow.kvOptStr("color", json_util.getStr(args, "color"));
    try ow.kvOptStr("description", json_util.getStr(args, "description"));
    try vw.endObject();
    try vw.endObject();
    return vo.written();
}

noinline fn buildCreateProjectVars(arena: std.mem.Allocator, args: std.json.ObjectMap, team_id: []const u8, status_id: ?[]const u8) ![]const u8 {
    var vo: std.Io.Writer.Allocating = .init(arena);
    var vw: std.json.Stringify = .{ .writer = &vo.writer };
    var ow = json_util.ObjWriter.init(&vw);
    try vw.beginObject();
    try vw.objectField("input");
    try vw.beginObject();
    try ow.kvStr("name", json_util.getStr(args, "name") orelse "");
    try ow.kvStrArr("teamIds", &.{team_id});
    try ow.kvOptStr("description", json_util.getStr(args, "description"));
    try ow.kvOptStr("content", json_util.getStr(args, "content"));
    try ow.kvOptStr("statusId", status_id);
    try ow.kvOptStr("startDate", json_util.getStr(args, "start_date"));
    try ow.kvOptStr("targetDate", json_util.getStr(args, "target_date"));
    try vw.endObject();
    try vw.endObject();
    return vo.written();
}

noinline fn buildUpdateProjectVars(arena: std.mem.Allocator, args: std.json.ObjectMap, status_id: ?[]const u8) !?[]const u8 {
    var vo: std.Io.Writer.Allocating = .init(arena);
    var vw: std.json.Stringify = .{ .writer = &vo.writer };
    var ow = json_util.ObjWriter.init(&vw);
    try vw.beginObject();
    try ow.kvStr("id", json_util.getStr(args, "id") orelse "");
    try vw.objectField("input");
    try vw.beginObject();
    var n: usize = 0;
    const pairs = [_]struct { a: []const u8, g: []const u8 }{
        .{ .a = "name", .g = "name" },
        .{ .a = "description", .g = "description" },
        .{ .a = "content", .g = "content" },
        .{ .a = "start_date", .g = "startDate" },
        .{ .a = "target_date", .g = "targetDate" },
    };
    for (pairs) |p| {
        if (json_util.getStr(args, p.a)) |v| {
            try ow.kvStr(p.g, v);
            n += 1;
        }
    }
    if (status_id) |sid| {
        try ow.kvStr("statusId", sid);
        n += 1;
    }
    try vw.endObject();
    try vw.endObject();
    if (n == 0) return null;
    return vo.written();
}

noinline fn buildCreateRelationVars(arena: std.mem.Allocator, src_uuid: []const u8, dst_uuid: []const u8, rel_type: []const u8) ![]const u8 {
    const is_blocked_by = std.mem.eql(u8, rel_type, "blocked_by");
    var vo: std.Io.Writer.Allocating = .init(arena);
    var vw: std.json.Stringify = .{ .writer = &vo.writer };
    var ow = json_util.ObjWriter.init(&vw);
    try vw.beginObject();
    try vw.objectField("input");
    try vw.beginObject();
    try ow.kvStr("issueId", if (is_blocked_by) dst_uuid else src_uuid);
    try ow.kvStr("relatedIssueId", if (is_blocked_by) src_uuid else dst_uuid);
    try ow.kvStr("type", if (is_blocked_by) "blocks" else rel_type);
    try vw.endObject();
    try vw.endObject();
    return vo.written();
}

fn hasBulkUpdateFields(args: std.json.ObjectMap) bool {
    const keys = [_][]const u8{ "priority", "estimate", "state_id", "assignee_id", "project_id", "cycle_id", "due_date" };
    for (keys) |k| {
        if (args.get(k)) |v| if (v != .null) return true;
    }
    return false;
}

noinline fn buildBulkUpdateVars(arena: std.mem.Allocator, args: std.json.ObjectMap, uuids: []const []const u8) !?[]const u8 {
    var vo: std.Io.Writer.Allocating = .init(arena);
    var vw: std.json.Stringify = .{ .writer = &vo.writer };
    var ow = json_util.ObjWriter.init(&vw);
    try vw.beginObject();
    try ow.kvStrArr("ids", uuids);
    try vw.objectField("input");
    try vw.beginObject();
    var n: usize = 0;
    if (json_util.getInt(args, "priority")) |v| {
        try ow.kvInt("priority", v);
        n += 1;
    }
    if (json_util.getInt(args, "estimate")) |v| {
        try ow.kvInt("estimate", v);
        n += 1;
    }
    const spairs = [_]struct { a: []const u8, g: []const u8 }{
        .{ .a = "state_id", .g = "stateId" },
        .{ .a = "assignee_id", .g = "assigneeId" },
        .{ .a = "project_id", .g = "projectId" },
        .{ .a = "cycle_id", .g = "cycleId" },
        .{ .a = "due_date", .g = "dueDate" },
    };
    for (spairs) |p| {
        if (json_util.getStr(args, p.a)) |v| {
            try ow.kvStr(p.g, v);
            n += 1;
        }
    }
    try vw.endObject();
    try vw.endObject();
    if (n == 0) return null;
    return vo.written();
}

noinline fn buildLinkUrlVars(arena: std.mem.Allocator, args: std.json.ObjectMap, issue_uuid: []const u8) ![]const u8 {
    var vo: std.Io.Writer.Allocating = .init(arena);
    var vw: std.json.Stringify = .{ .writer = &vo.writer };
    var ow = json_util.ObjWriter.init(&vw);
    try vw.beginObject();
    try ow.kvStr("issueId", issue_uuid);
    try ow.kvStr("url", json_util.getStr(args, "url") orelse "");
    try ow.kvOptStr("title", json_util.getStr(args, "title"));
    try vw.endObject();
    return vo.written();
}

noinline fn execPlanLint(arena: std.mem.Allocator, args: std.json.ObjectMap, is_mcp: bool) !DomainAction {
    const items = json_util.getArr(args, "files") orelse {
        return doneErr(arena, is_mcp, .validation_error, "plan_lint requires `files` (or `dir` on native host)", "pass `files: [{name, content}]` in remote/Wasm mode, or run locally via CLI/stdio MCP");
    };
    const do_fix = json_util.getBool(args, "fix") orelse false;
    var total_warns: usize = 0;
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = json_util.ObjWriter.init(&jw);
    try json_util.EnvelopeBuilder.begin(&jw, true);
    try jw.objectField("results");
    try jw.beginArray();
    for (items) |elem| {
        if (elem != .object) continue;
        const lr = try lint.lintMarkdown(arena, json_util.getStr(elem.object, "content") orelse "", do_fix);
        total_warns += lr.warnings.len;
        try jw.beginObject();
        try ow.kvStr("name", json_util.getStr(elem.object, "name") orelse "");
        try ow.kvUsize("warning_count", lr.warnings.len);
        try ow.kvUsize("fixed_count", lr.fixed_count);
        try ow.kvOptStr("fixed_content", lr.fixed_text);
        try jw.endObject();
    }
    try jw.endArray();
    try ow.kvUsize("total_warnings", total_warns);
    try json_util.EnvelopeBuilder.end(&jw);
    return doneOk(out.written());
}

pub noinline fn formatMutation(
    arena: std.mem.Allocator,
    parsed: std.json.Value,
    mutation_field: []const u8,
    entity_field: ?[]const u8,
    out_key: []const u8,
    is_mcp: bool,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) !DomainAction {
    const res = json_util.getPathObj(parsed, &.{ "data", mutation_field }) orelse {
        return doneErr(arena, is_mcp, .validation_error, try json_util.concatSlices(arena, &.{ mutation_field, " returned empty payload" }), null);
    };
    if (!(json_util.getBool(res, "success") orelse false)) {
        return doneErr(arena, is_mcp, .validation_error, try json_util.concatSlices(arena, &.{ "Linear rejected ", mutation_field }), null);
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = json_util.ObjWriter.init(&jw);
    try json_util.EnvelopeBuilder.begin(&jw, true);
    try ow.kvBool("success", true);
    if (entity_field) |ef| {
        if (res.get(ef)) |ev| try ow.kvVal(out_key, ev);
    }
    try telemetry.writeMetaJson(workspace, &jw);
    try json_util.EnvelopeBuilder.end(&jw);
    return doneOk(out.written());
}

pub noinline fn formatConnection(
    arena: std.mem.Allocator,
    parsed: std.json.Value,
    conn_path: []const []const u8,
    out_key: []const u8,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) !DomainAction {
    const conn = json_util.getPathVal(parsed, conn_path);
    const nodes = if (conn) |c| getPathArr(c, &.{"nodes"}) orelse &.{} else &.{};
    const has_more = if (conn) |c| (if (json_util.getPathVal(c, &.{ "pageInfo", "hasNextPage" })) |v| (if (v == .bool) v.bool else false) else false) else false;
    const end_cursor = if (conn) |c| json_util.getPathStr(c, &.{ "pageInfo", "endCursor" }) else null;
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = json_util.ObjWriter.init(&jw);
    try json_util.EnvelopeBuilder.begin(&jw, true);
    try ow.kvUsize("count", nodes.len);
    try ow.kvBool("has_more", has_more);
    try ow.kvNullStr("next_cursor", if (has_more) end_cursor else null);
    try jw.objectField(out_key);
    try writeValArr(&jw, nodes);
    try telemetry.writeMetaJson(workspace, &jw);
    try json_util.EnvelopeBuilder.end(&jw);
    return doneOk(out.written());
}

noinline fn formatSingle(
    arena: std.mem.Allocator,
    parsed: std.json.Value,
    root_field: []const u8,
    out_key: []const u8,
    is_mcp: bool,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) !DomainAction {
    const val = json_util.getPathVal(parsed, &.{ "data", root_field });
    if (val == null or val.? != .object) {
        return doneErr(arena, is_mcp, .not_found, try json_util.concatSlices(arena, &.{ out_key, " not found" }), null);
    }
    return wrapSingleVal(arena, out_key, val.?, telemetry, workspace);
}

noinline fn wrapSingleVal(
    arena: std.mem.Allocator,
    out_key: []const u8,
    val: std.json.Value,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) !DomainAction {
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = json_util.ObjWriter.init(&jw);
    try json_util.EnvelopeBuilder.begin(&jw, true);
    try ow.kvVal(out_key, val);
    try telemetry.writeMetaJson(workspace, &jw);
    try json_util.EnvelopeBuilder.end(&jw);
    return doneOk(out.written());
}

noinline fn formatDiffEnvelope(
    arena: std.mem.Allocator,
    id_key: []const u8,
    id_val: []const u8,
    patch_opt: ?[]const u8,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) !DomainAction {
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = json_util.ObjWriter.init(&jw);
    try json_util.EnvelopeBuilder.begin(&jw, true);
    try ow.kvStr(id_key, id_val);
    try ow.kvBool("changed", patch_opt != null);
    try ow.kvStr("diff", patch_opt orelse "");
    try telemetry.writeMetaJson(workspace, &jw);
    try json_util.EnvelopeBuilder.end(&jw);
    return doneOk(out.written());
}

fn keyVarsJson(arena: std.mem.Allocator, key: []const u8) ![]const u8 {
    var vo: std.Io.Writer.Allocating = .init(arena);
    var vw: std.json.Stringify = .{ .writer = &vo.writer };
    var ow = json_util.ObjWriter.init(&vw);
    try vw.beginObject();
    try ow.kvStr("key", key);
    try vw.endObject();
    return vo.written();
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

fn writeValArr(jw: *std.json.Stringify, items_opt: ?[]const std.json.Value) !void {
    try jw.beginArray();
    if (items_opt) |items| {
        for (items) |it| try json_util.writeValue(jw, it);
    }
    try jw.endArray();
}

fn makeErrJson(arena: std.mem.Allocator, include_ok: bool, code: errors.Code, msg: []const u8, hint: ?[]const u8) ![]const u8 {
    if (include_ok) return json_util.errJson(arena, code, msg, hint);
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = json_util.ObjWriter.init(&jw);
    try jw.beginObject();
    try ow.kvUsize("schema_version", version.SCHEMA_VERSION);
    try jw.objectField("error");
    try errors.writeErrorObjectJson(errors.make(code, msg, hint), &jw);
    try jw.endObject();
    return out.written();
}

test "ops_domain formatConnection and formatMutation preserve schema_version 2" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const p1 = try json_util.parseValueLeaky(arena, "{\"data\":{\"users\":{\"nodes\":[{\"id\":\"u1\",\"name\":\"Ada\"}],\"pageInfo\":{\"hasNextPage\":false,\"endCursor\":null}}}}");
    const list_act = try formatConnection(arena, p1, &.{ "data", "users" }, "users", .{}, "ws");
    try std.testing.expect(!list_act.done.is_error);
    try std.testing.expect(std.mem.startsWith(u8, list_act.done.json, "{\"schema_version\":2,"));
    try std.testing.expect(std.mem.find(u8, list_act.done.json, "\"Ada\"") != null);
    try std.testing.expect(std.mem.find(u8, list_act.done.json, "\"next_cursor\":null") != null);

    const p2 = try json_util.parseValueLeaky(arena, "{\"data\":{\"issueLabelCreate\":{\"success\":true,\"issueLabel\":{\"id\":\"l1\",\"name\":\"bug\"}}}}");
    const mut_act = try formatMutation(arena, p2, "issueLabelCreate", "issueLabel", "label", false, .{}, "ws");
    try std.testing.expect(!mut_act.done.is_error);
    try std.testing.expect(std.mem.find(u8, mut_act.done.json, "\"bug\"") != null);
}
