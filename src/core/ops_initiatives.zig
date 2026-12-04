const std = @import("std");
const version = @import("version.zig");
const errors = @import("errors.zig");
const ops = @import("ops.zig");
const lint = @import("lint.zig");
const rate_limit = @import("rate_limit.zig");
const dom = @import("ops_domain.zig");

const DELETE_PROJECT_MUTATION =
    \\mutation ProjectDelete($id: String!) {
    \\  projectDelete(id: $id) { success }
    \\}
;

const LIST_PROJECT_UPDATES_QUERY =
    \\query ListProjectUpdates($filter: ProjectUpdateFilter, $first: Int!, $after: String, $includeArchived: Boolean) {
    \\  projectUpdates(filter: $filter, first: $first, after: $after, includeArchived: $includeArchived) {
    \\    nodes { id body health url createdAt updatedAt archivedAt project { id name } user { id name email } }
    \\    pageInfo { hasNextPage endCursor }
    \\  }
    \\}
;

const CREATE_PROJECT_UPDATE_MUTATION =
    \\mutation CreateProjectUpdate($input: ProjectUpdateCreateInput!) {
    \\  projectUpdateCreate(input: $input) {
    \\    success
    \\    projectUpdate { id body health url createdAt project { id name } }
    \\  }
    \\}
;

const UPDATE_PROJECT_UPDATE_MUTATION =
    \\mutation UpdateProjectUpdate($id: String!, $input: ProjectUpdateUpdateInput!) {
    \\  projectUpdateUpdate(id: $id, input: $input) {
    \\    success
    \\    projectUpdate { id body health url updatedAt }
    \\  }
    \\}
;

const ARCHIVE_PROJECT_UPDATE_MUTATION =
    \\mutation ArchiveProjectUpdate($id: String!) {
    \\  projectUpdateArchive(id: $id) { success }
    \\}
;

const CREATE_INITIATIVE_MUTATION =
    \\mutation CreateInitiative($input: InitiativeCreateInput!) {
    \\  initiativeCreate(input: $input) {
    \\    success
    \\    initiative { id name description status url targetDate }
    \\  }
    \\}
;

const UPDATE_INITIATIVE_MUTATION =
    \\mutation UpdateInitiative($id: String!, $input: InitiativeUpdateInput!) {
    \\  initiativeUpdate(id: $id, input: $input) {
    \\    success
    \\    initiative { id name description status url targetDate updatedAt }
    \\  }
    \\}
;

const ARCHIVE_INITIATIVE_MUTATION =
    \\mutation ArchiveInitiative($id: String!) {
    \\  initiativeArchive(id: $id) { success }
    \\}
;

const UNARCHIVE_INITIATIVE_MUTATION =
    \\mutation UnarchiveInitiative($id: String!) {
    \\  initiativeUnarchive(id: $id) { success }
    \\}
;

const DELETE_INITIATIVE_MUTATION =
    \\mutation DeleteInitiative($id: String!) {
    \\  initiativeDelete(id: $id) { success }
    \\}
;

const INITIATIVE_ADD_PROJECT_MUTATION =
    \\mutation InitiativeAddProject($input: InitiativeToProjectCreateInput!) {
    \\  initiativeToProjectCreate(input: $input) {
    \\    success
    \\    initiativeToProject { id initiative { id name } project { id name } }
    \\  }
    \\}
;

const LIST_INITIATIVE_TO_PROJECTS_QUERY =
    \\query ListInitiativeToProjects($first: Int!) {
    \\  initiativeToProjects(first: $first) {
    \\    nodes { id initiative { id } project { id } }
    \\  }
    \\}
;

const INITIATIVE_REMOVE_PROJECT_MUTATION =
    \\mutation InitiativeRemoveProject($id: String!) {
    \\  initiativeToProjectDelete(id: $id) { success }
    \\}
;

const LIST_INITIATIVE_UPDATES_QUERY =
    \\query ListInitiativeUpdates($filter: InitiativeUpdateFilter, $first: Int!, $after: String, $includeArchived: Boolean) {
    \\  initiativeUpdates(filter: $filter, first: $first, after: $after, includeArchived: $includeArchived) {
    \\    nodes { id body health url createdAt updatedAt archivedAt initiative { id name } user { id name email } }
    \\    pageInfo { hasNextPage endCursor }
    \\  }
    \\}
;

const CREATE_INITIATIVE_UPDATE_MUTATION =
    \\mutation CreateInitiativeUpdate($input: InitiativeUpdateCreateInput!) {
    \\  initiativeUpdateCreate(input: $input) {
    \\    success
    \\    initiativeUpdate { id body health url createdAt initiative { id name } }
    \\  }
    \\}
;

const UPDATE_INITIATIVE_UPDATE_MUTATION =
    \\mutation UpdateInitiativeUpdate($id: String!, $input: InitiativeUpdateUpdateInput!) {
    \\  initiativeUpdateUpdate(id: $id, input: $input) {
    \\    success
    \\    initiativeUpdate { id body health url updatedAt }
    \\  }
    \\}
;

const ARCHIVE_INITIATIVE_UPDATE_MUTATION =
    \\mutation ArchiveInitiativeUpdate($id: String!) {
    \\  initiativeUpdateArchive(id: $id) { success }
    \\}
;

pub fn start(
    arena: std.mem.Allocator,
    op_id: ops.OpId,
    args: std.json.ObjectMap,
    is_mcp: bool,
) !?dom.DomainAction {
    switch (op_id) {
        .projects_delete => {
            if (!(dom.getBool(args, "confirm") orelse false)) {
                return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .validation_error, "soft_delete_project requires confirm=true", "pass --yes / confirm=true") } };
            }
            return dom.gql(DELETE_PROJECT_MUTATION, try dom.idVars(arena, dom.getStr(args, "id") orelse ""), false, 0);
        },
        .project_updates_list => {
            var vo: std.Io.Writer.Allocating = .init(arena);
            var vw: std.json.Stringify = .{ .writer = &vo.writer };
            try vw.beginObject();
            try vw.objectField("first");
            try vw.write(dom.getInt(args, "limit") orelse 25);
            if (dom.getStr(args, "cursor")) |c| {
                try vw.objectField("after");
                try vw.write(c);
            }
            if (dom.getBool(args, "include_archived")) |ia| {
                try vw.objectField("includeArchived");
                try vw.write(ia);
            }
            if (dom.getStr(args, "project_id")) |pid| {
                try vw.objectField("filter");
                try vw.beginObject();
                try vw.objectField("project");
                try vw.beginObject();
                try vw.objectField("id");
                try vw.beginObject();
                try vw.objectField("eq");
                try vw.write(pid);
                try vw.endObject();
                try vw.endObject();
                try vw.endObject();
            }
            try vw.endObject();
            return dom.gql(LIST_PROJECT_UPDATES_QUERY, vo.written(), true, 0);
        },
        .project_updates_create => {
            var body = dom.getStr(args, "body") orelse "";
            if (dom.getBool(args, "lint_fix") orelse false) {
                const lr = try lint.lintMarkdown(arena, body, true);
                if (lr.fixed_text) |ft| body = ft;
            }
            var vo: std.Io.Writer.Allocating = .init(arena);
            var vw: std.json.Stringify = .{ .writer = &vo.writer };
            try vw.beginObject();
            try vw.objectField("input");
            try vw.beginObject();
            try vw.objectField("projectId");
            try vw.write(dom.getStr(args, "project_id") orelse "");
            try vw.objectField("body");
            try vw.write(body);
            if (dom.getStr(args, "health")) |h| {
                try vw.objectField("health");
                try vw.write(h);
            }
            try vw.endObject();
            try vw.endObject();
            return dom.gql(CREATE_PROJECT_UPDATE_MUTATION, vo.written(), false, 0);
        },
        .project_updates_update => {
            var vo: std.Io.Writer.Allocating = .init(arena);
            var vw: std.json.Stringify = .{ .writer = &vo.writer };
            try vw.beginObject();
            try vw.objectField("id");
            try vw.write(dom.getStr(args, "id") orelse "");
            try vw.objectField("input");
            try vw.beginObject();
            var n: usize = 0;
            if (dom.getStr(args, "body")) |raw_b| {
                var b = raw_b;
                if (dom.getBool(args, "lint_fix") orelse false) {
                    const lr = try lint.lintMarkdown(arena, b, true);
                    if (lr.fixed_text) |ft| b = ft;
                }
                try vw.objectField("body");
                try vw.write(b);
                n += 1;
            }
            if (dom.getStr(args, "health")) |h| {
                try vw.objectField("health");
                try vw.write(h);
                n += 1;
            }
            try vw.endObject();
            try vw.endObject();
            if (n == 0) return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .validation_error, "provide body and/or health to update", null) } };
            return dom.gql(UPDATE_PROJECT_UPDATE_MUTATION, vo.written(), true, 0);
        },
        .project_updates_delete => {
            if (!(dom.getBool(args, "confirm") orelse false)) {
                return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .validation_error, "soft_delete_project_update requires confirm=true", "pass --yes / confirm=true") } };
            }
            return dom.gql(ARCHIVE_PROJECT_UPDATE_MUTATION, try dom.idVars(arena, dom.getStr(args, "id") orelse ""), false, 0);
        },
        .initiatives_create => {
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
            if (dom.getStr(args, "content")) |v| {
                try vw.objectField("content");
                try vw.write(v);
            }
            if (dom.getStr(args, "status")) |v| {
                try vw.objectField("status");
                try vw.write(v);
            }
            if (dom.getStr(args, "target_date")) |v| {
                try vw.objectField("targetDate");
                try vw.write(v);
            }
            if (dom.getStr(args, "owner_id")) |v| {
                try vw.objectField("ownerId");
                try vw.write(v);
            }
            if (dom.getStr(args, "color")) |v| {
                try vw.objectField("color");
                try vw.write(v);
            }
            if (dom.getStr(args, "icon")) |v| {
                try vw.objectField("icon");
                try vw.write(v);
            }
            try vw.endObject();
            try vw.endObject();
            return dom.gql(CREATE_INITIATIVE_MUTATION, vo.written(), false, 0);
        },
        .initiatives_update => {
            var vo: std.Io.Writer.Allocating = .init(arena);
            var vw: std.json.Stringify = .{ .writer = &vo.writer };
            try vw.beginObject();
            try vw.objectField("id");
            try vw.write(dom.getStr(args, "id") orelse "");
            try vw.objectField("input");
            try vw.beginObject();
            var n: usize = 0;
            const pairs = [_]struct { arg: []const u8, gql: []const u8 }{
                .{ .arg = "name", .gql = "name" },
                .{ .arg = "description", .gql = "description" },
                .{ .arg = "content", .gql = "content" },
                .{ .arg = "status", .gql = "status" },
                .{ .arg = "target_date", .gql = "targetDate" },
                .{ .arg = "owner_id", .gql = "ownerId" },
            };
            for (pairs) |p| {
                if (dom.getStr(args, p.arg)) |v| {
                    try vw.objectField(p.gql);
                    try vw.write(v);
                    n += 1;
                }
            }
            try vw.endObject();
            try vw.endObject();
            if (n == 0) return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .validation_error, "no initiative update fields provided", null) } };
            return dom.gql(UPDATE_INITIATIVE_MUTATION, vo.written(), true, 0);
        },
        .initiatives_archive => {
            if (!(dom.getBool(args, "confirm") orelse false)) return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .validation_error, "archive_initiative requires confirm=true", "pass --yes / confirm=true") } };
            return dom.gql(ARCHIVE_INITIATIVE_MUTATION, try dom.idVars(arena, dom.getStr(args, "id") orelse ""), true, 0);
        },
        .initiatives_unarchive => {
            if (!(dom.getBool(args, "confirm") orelse false)) return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .validation_error, "unarchive_initiative requires confirm=true", "pass --yes / confirm=true") } };
            return dom.gql(UNARCHIVE_INITIATIVE_MUTATION, try dom.idVars(arena, dom.getStr(args, "id") orelse ""), true, 0);
        },
        .initiatives_delete => {
            if (!(dom.getBool(args, "confirm") orelse false)) return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .validation_error, "soft_delete_initiative requires confirm=true", "pass --yes / confirm=true") } };
            return dom.gql(DELETE_INITIATIVE_MUTATION, try dom.idVars(arena, dom.getStr(args, "id") orelse ""), false, 0);
        },
        .initiatives_add_project => {
            var vo: std.Io.Writer.Allocating = .init(arena);
            var vw: std.json.Stringify = .{ .writer = &vo.writer };
            try vw.beginObject();
            try vw.objectField("input");
            try vw.beginObject();
            try vw.objectField("initiativeId");
            try vw.write(dom.getStr(args, "initiative_id") orelse "");
            try vw.objectField("projectId");
            try vw.write(dom.getStr(args, "project_id") orelse "");
            try vw.endObject();
            try vw.endObject();
            return dom.gql(INITIATIVE_ADD_PROJECT_MUTATION, vo.written(), true, 0);
        },
        .initiatives_remove_project => {
            if (!(dom.getBool(args, "confirm") orelse false)) return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .validation_error, "initiative_remove_project requires confirm=true", "pass --yes / confirm=true") } };
            return dom.gql(LIST_INITIATIVE_TO_PROJECTS_QUERY, "{\"first\":250}", true, 1);
        },
        .initiative_updates_list => {
            var vo: std.Io.Writer.Allocating = .init(arena);
            var vw: std.json.Stringify = .{ .writer = &vo.writer };
            try vw.beginObject();
            try vw.objectField("first");
            try vw.write(dom.getInt(args, "limit") orelse 25);
            if (dom.getStr(args, "cursor")) |c| {
                try vw.objectField("after");
                try vw.write(c);
            }
            if (dom.getBool(args, "include_archived")) |ia| {
                try vw.objectField("includeArchived");
                try vw.write(ia);
            }
            if (dom.getStr(args, "initiative_id")) |iid| {
                try vw.objectField("filter");
                try vw.beginObject();
                try vw.objectField("initiative");
                try vw.beginObject();
                try vw.objectField("id");
                try vw.beginObject();
                try vw.objectField("eq");
                try vw.write(iid);
                try vw.endObject();
                try vw.endObject();
                try vw.endObject();
            }
            try vw.endObject();
            return dom.gql(LIST_INITIATIVE_UPDATES_QUERY, vo.written(), true, 0);
        },
        .initiative_updates_create => {
            var body = dom.getStr(args, "body") orelse "";
            if (dom.getBool(args, "lint_fix") orelse false) {
                const lr = try lint.lintMarkdown(arena, body, true);
                if (lr.fixed_text) |ft| body = ft;
            }
            var vo: std.Io.Writer.Allocating = .init(arena);
            var vw: std.json.Stringify = .{ .writer = &vo.writer };
            try vw.beginObject();
            try vw.objectField("input");
            try vw.beginObject();
            try vw.objectField("initiativeId");
            try vw.write(dom.getStr(args, "initiative_id") orelse "");
            try vw.objectField("body");
            try vw.write(body);
            if (dom.getStr(args, "health")) |h| {
                try vw.objectField("health");
                try vw.write(h);
            }
            try vw.endObject();
            try vw.endObject();
            return dom.gql(CREATE_INITIATIVE_UPDATE_MUTATION, vo.written(), false, 0);
        },
        .initiative_updates_update => {
            var vo: std.Io.Writer.Allocating = .init(arena);
            var vw: std.json.Stringify = .{ .writer = &vo.writer };
            try vw.beginObject();
            try vw.objectField("id");
            try vw.write(dom.getStr(args, "id") orelse "");
            try vw.objectField("input");
            try vw.beginObject();
            var n: usize = 0;
            if (dom.getStr(args, "body")) |raw_b| {
                var b = raw_b;
                if (dom.getBool(args, "lint_fix") orelse false) {
                    const lr = try lint.lintMarkdown(arena, b, true);
                    if (lr.fixed_text) |ft| b = ft;
                }
                try vw.objectField("body");
                try vw.write(b);
                n += 1;
            }
            if (dom.getStr(args, "health")) |h| {
                try vw.objectField("health");
                try vw.write(h);
                n += 1;
            }
            try vw.endObject();
            try vw.endObject();
            if (n == 0) return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .validation_error, "provide body and/or health to update", null) } };
            return dom.gql(UPDATE_INITIATIVE_UPDATE_MUTATION, vo.written(), true, 0);
        },
        .initiative_updates_delete => {
            if (!(dom.getBool(args, "confirm") orelse false)) return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .validation_error, "soft_delete_initiative_update requires confirm=true", "pass --yes / confirm=true") } };
            return dom.gql(ARCHIVE_INITIATIVE_UPDATE_MUTATION, try dom.idVars(arena, dom.getStr(args, "id") orelse ""), false, 0);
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
        .projects_delete => return try dom.formatMutation(arena, body, "projectDelete", null, "", is_mcp, telemetry, workspace),
        .project_updates_list => return try dom.formatConnection(arena, body, "projectUpdates", "project_updates", is_mcp, telemetry, workspace),
        .project_updates_create => return try dom.formatMutation(arena, body, "projectUpdateCreate", "projectUpdate", "project_update", is_mcp, telemetry, workspace),
        .project_updates_update => return try dom.formatMutation(arena, body, "projectUpdateUpdate", "projectUpdate", "project_update", is_mcp, telemetry, workspace),
        .project_updates_delete => return try dom.formatMutation(arena, body, "projectUpdateArchive", null, "", is_mcp, telemetry, workspace),
        .initiatives_create => return try dom.formatMutation(arena, body, "initiativeCreate", "initiative", "initiative", is_mcp, telemetry, workspace),
        .initiatives_update => return try dom.formatMutation(arena, body, "initiativeUpdate", "initiative", "initiative", is_mcp, telemetry, workspace),
        .initiatives_archive => return try dom.formatMutation(arena, body, "initiativeArchive", null, "", is_mcp, telemetry, workspace),
        .initiatives_unarchive => return try dom.formatMutation(arena, body, "initiativeUnarchive", null, "", is_mcp, telemetry, workspace),
        .initiatives_delete => return try dom.formatMutation(arena, body, "initiativeDelete", null, "", is_mcp, telemetry, workspace),
        .initiatives_add_project => return try dom.formatMutation(arena, body, "initiativeToProjectCreate", "initiativeToProject", "link", is_mcp, telemetry, workspace),
        .initiatives_remove_project => {
            if (stage == 1) {
                const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
                const nodes = dom.getNestedArr(parsed, &.{ "data", "initiativeToProjects", "nodes" }) orelse &.{};
                const want_i = dom.getStr(args, "initiative_id") orelse "";
                const want_p = dom.getStr(args, "project_id") orelse "";
                for (nodes) |n| {
                    if (n != .object) continue;
                    const iid = dom.getNestedStr(n, &.{ "initiative", "id" }) orelse "";
                    const pid = dom.getNestedStr(n, &.{ "project", "id" }) orelse "";
                    if (std.mem.eql(u8, iid, want_i) and std.mem.eql(u8, pid, want_p)) {
                        const link_id = dom.getStr(n.object, "id") orelse "";
                        return dom.gql(INITIATIVE_REMOVE_PROJECT_MUTATION, try dom.idVars(arena, link_id), true, 2);
                    }
                }
                return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .not_found, "project is not linked to that initiative", null) } };
            }
            return try dom.formatMutation(arena, body, "initiativeToProjectDelete", null, "", is_mcp, telemetry, workspace);
        },
        .initiative_updates_list => return try dom.formatConnection(arena, body, "initiativeUpdates", "initiative_updates", is_mcp, telemetry, workspace),
        .initiative_updates_create => return try dom.formatMutation(arena, body, "initiativeUpdateCreate", "initiativeUpdate", "initiative_update", is_mcp, telemetry, workspace),
        .initiative_updates_update => return try dom.formatMutation(arena, body, "initiativeUpdateUpdate", "initiativeUpdate", "initiative_update", is_mcp, telemetry, workspace),
        .initiative_updates_delete => return try dom.formatMutation(arena, body, "initiativeUpdateArchive", null, "", is_mcp, telemetry, workspace),
        else => return null,
    }
}
