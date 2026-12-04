const std = @import("std");
const version = @import("version.zig");
const errors = @import("errors.zig");
const ops = @import("ops.zig");
const lint = @import("lint.zig");
const rate_limit = @import("rate_limit.zig");
const dom = @import("ops_domain.zig");

const UNARCHIVE_ISSUE_MUTATION =
    \\mutation IssueUnarchive($id: String!) {
    \\  issueUnarchive(id: $id) { success }
    \\}
;

const BULK_UPDATE_MUTATION =
    \\mutation IssueBatchUpdate($ids: [UUID!]!, $input: IssueUpdateInput!) {
    \\  issueBatchUpdate(ids: $ids, input: $input) {
    \\    success
    \\    issues { id identifier title updatedAt state { name } }
    \\  }
    \\}
;

const UPDATE_COMMENT_MUTATION =
    \\mutation CommentUpdate($id: String!, $input: CommentUpdateInput!) {
    \\  commentUpdate(id: $id, input: $input) {
    \\    success
    \\    comment { id body url updatedAt }
    \\  }
    \\}
;

const DELETE_COMMENT_MUTATION =
    \\mutation CommentDelete($id: String!) {
    \\  commentDelete(id: $id) { success }
    \\}
;

const LIST_RELATIONS_QUERY =
    \\query ListRelations($id: String!) {
    \\  issue(id: $id) {
    \\    id identifier
    \\    relations(first: 100) { nodes { id type relatedIssue { id identifier title } } }
    \\    inverseRelations(first: 100) { nodes { id type issue { id identifier title } } }
    \\  }
    \\}
;

const UPDATE_RELATION_MUTATION =
    \\mutation UpdateRelation($id: String!, $input: IssueRelationUpdateInput!) {
    \\  issueRelationUpdate(id: $id, input: $input) {
    \\    success
    \\    issueRelation { id type issue { id identifier } relatedIssue { id identifier } }
    \\  }
    \\}
;

const LIST_ATTACHMENTS_QUERY =
    \\query ListAttachments($id: String!) {
    \\  issue(id: $id) {
    \\    id identifier
    \\    attachments(first: 100) { nodes { id title subtitle url sourceType metadata createdAt updatedAt creator { id name email } } }
    \\  }
    \\}
;

const RESOLVE_ISSUE_ID_QUERY =
    \\query ResolveIssueId($id: String!) {
    \\  issue(id: $id) { id identifier }
    \\}
;

const LINK_URL_MUTATION =
    \\mutation LinkUrl($issueId: String!, $url: String!, $title: String) {
    \\  attachmentLinkURL(issueId: $issueId, url: $url, title: $title) {
    \\    success
    \\    attachment { id title url sourceType }
    \\  }
    \\}
;

const UPDATE_ATTACHMENT_MUTATION =
    \\mutation UpdateAttachment($id: String!, $input: AttachmentUpdateInput!) {
    \\  attachmentUpdate(id: $id, input: $input) {
    \\    success
    \\    attachment { id title subtitle url updatedAt }
    \\  }
    \\}
;

const DELETE_ATTACHMENT_MUTATION =
    \\mutation DeleteAttachment($id: String!) {
    \\  attachmentDelete(id: $id) { success }
    \\}
;

const UPDATE_DOCUMENT_MUTATION =
    \\mutation UpdateDocument($id: String!, $input: DocumentUpdateInput!) {
    \\  documentUpdate(id: $id, input: $input) {
    \\    success
    \\    document { id title url updatedAt }
    \\  }
    \\}
;

const DELETE_DOCUMENT_MUTATION =
    \\mutation DeleteDocument($id: String!) {
    \\  documentDelete(id: $id) { success }
    \\}
;

const GET_MILESTONE_QUERY =
    \\query GetMilestone($id: String!) {
    \\  projectMilestone(id: $id) {
    \\    id name description targetDate sortOrder
    \\    project { id name }
    \\    issues(first: 50) { nodes { id identifier title state { name } } }
    \\  }
    \\}
;

const UPDATE_MILESTONE_MUTATION =
    \\mutation UpdateMilestone($id: String!, $input: ProjectMilestoneUpdateInput!) {
    \\  projectMilestoneUpdate(id: $id, input: $input) {
    \\    success
    \\    projectMilestone { id name description targetDate }
    \\  }
    \\}
;

const DELETE_MILESTONE_MUTATION =
    \\mutation DeleteMilestone($id: String!) {
    \\  projectMilestoneDelete(id: $id) { success }
    \\}
;

const GET_CYCLE_QUERY =
    \\query GetCycle($id: String!) {
    \\  cycle(id: $id) {
    \\    id number name description startsAt endsAt completedAt progress
    \\    team { id key name }
    \\    issues(first: 50) { nodes { id identifier title state { name } } }
    \\  }
    \\}
;

const UPDATE_CYCLE_MUTATION =
    \\mutation UpdateCycle($id: String!, $input: CycleUpdateInput!) {
    \\  cycleUpdate(id: $id, input: $input) {
    \\    success
    \\    cycle { id number name description startsAt endsAt }
    \\  }
    \\}
;

const ARCHIVE_CYCLE_MUTATION =
    \\mutation ArchiveCycle($id: String!) {
    \\  cycleArchive(id: $id) { success }
    \\}
;

const UPDATE_LABEL_MUTATION =
    \\mutation UpdateLabel($id: String!, $input: IssueLabelUpdateInput!) {
    \\  issueLabelUpdate(id: $id, input: $input) {
    \\    success
    \\    issueLabel { id name color description }
    \\  }
    \\}
;

pub fn start(
    arena: std.mem.Allocator,
    op_id: ops.OpId,
    args: std.json.ObjectMap,
    is_mcp: bool,
) !?dom.DomainAction {
    switch (op_id) {
        .issues_unarchive => {
            if (!(dom.getBool(args, "confirm") orelse false)) return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .validation_error, "unarchive_issue requires confirm=true", "pass --yes / confirm=true") } };
            return dom.gql(UNARCHIVE_ISSUE_MUTATION, try dom.idVars(arena, dom.getStr(args, "identifier") orelse ""), true, 0);
        },
        .issues_bulk_update => {
            const ids_val = args.get("identifiers") orelse return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .validation_error, "identifiers array is required", null) } };
            if (ids_val != .array or ids_val.array.items.len == 0 or ids_val.array.items.len > 50) {
                return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .validation_error, "identifiers must have 1..50 items", null) } };
            }
            // Resolve identifiers (like TEAM-1) to UUIDs in one aliased query first!
            var qb: std.Io.Writer.Allocating = .init(arena);
            try qb.writer.writeAll("query BulkResolve {\n");
            for (ids_val.array.items, 0..) |item, i| {
                if (item != .string) continue;
                var q_id: std.Io.Writer.Allocating = .init(arena);
                try std.json.Stringify.encodeJsonString(item.string, .{}, &q_id.writer);
                try qb.writer.print("  i{d}: issue(id: {s}) {{ id identifier }}\n", .{ i, q_id.written() });
            }
            try qb.writer.writeAll("}\n");
            return dom.gql(qb.written(), null, true, 1);
        },
        .comments_update => {
            var b = dom.getStr(args, "body") orelse "";
            if (dom.getBool(args, "lint_fix") orelse false) {
                const lr = try lint.lintMarkdown(arena, b, true);
                if (lr.fixed_text) |ft| b = ft;
            }
            var vo: std.Io.Writer.Allocating = .init(arena);
            var vw: std.json.Stringify = .{ .writer = &vo.writer };
            try vw.beginObject();
            try vw.objectField("id");
            try vw.write(dom.getStr(args, "id") orelse "");
            try vw.objectField("input");
            try vw.beginObject();
            try vw.objectField("body");
            try vw.write(b);
            try vw.endObject();
            try vw.endObject();
            return dom.gql(UPDATE_COMMENT_MUTATION, vo.written(), true, 0);
        },
        .comments_delete => {
            if (!(dom.getBool(args, "confirm") orelse false)) return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .validation_error, "delete_comment requires confirm=true", "pass --yes / confirm=true") } };
            return dom.gql(DELETE_COMMENT_MUTATION, try dom.idVars(arena, dom.getStr(args, "id") orelse ""), false, 0);
        },
        .relations_list => return dom.gql(LIST_RELATIONS_QUERY, try dom.idVars(arena, dom.getStr(args, "identifier") orelse ""), true, 0),
        .relations_update => {
            var vo: std.Io.Writer.Allocating = .init(arena);
            var vw: std.json.Stringify = .{ .writer = &vo.writer };
            try vw.beginObject();
            try vw.objectField("id");
            try vw.write(dom.getStr(args, "id") orelse "");
            try vw.objectField("input");
            try vw.beginObject();
            try vw.objectField("type");
            try vw.write(dom.getStr(args, "type") orelse "related");
            try vw.endObject();
            try vw.endObject();
            return dom.gql(UPDATE_RELATION_MUTATION, vo.written(), true, 0);
        },
        .attachments_list => return dom.gql(LIST_ATTACHMENTS_QUERY, try dom.idVars(arena, dom.getStr(args, "identifier") orelse ""), true, 0),
        .attachments_link_url => return dom.gql(RESOLVE_ISSUE_ID_QUERY, try dom.idVars(arena, dom.getStr(args, "identifier") orelse ""), true, 1),
        .attachments_update => {
            var vo: std.Io.Writer.Allocating = .init(arena);
            var vw: std.json.Stringify = .{ .writer = &vo.writer };
            try vw.beginObject();
            try vw.objectField("id");
            try vw.write(dom.getStr(args, "id") orelse "");
            try vw.objectField("input");
            try vw.beginObject();
            try vw.objectField("title");
            try vw.write(dom.getStr(args, "title") orelse "");
            if (dom.getStr(args, "subtitle")) |s| {
                try vw.objectField("subtitle");
                try vw.write(s);
            }
            try vw.endObject();
            try vw.endObject();
            return dom.gql(UPDATE_ATTACHMENT_MUTATION, vo.written(), true, 0);
        },
        .attachments_delete => {
            if (!(dom.getBool(args, "confirm") orelse false)) return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .validation_error, "delete_attachment requires confirm=true", "pass --yes / confirm=true") } };
            return dom.gql(DELETE_ATTACHMENT_MUTATION, try dom.idVars(arena, dom.getStr(args, "id") orelse ""), false, 0);
        },
        .documents_update => {
            var vo: std.Io.Writer.Allocating = .init(arena);
            var vw: std.json.Stringify = .{ .writer = &vo.writer };
            try vw.beginObject();
            try vw.objectField("id");
            try vw.write(dom.getStr(args, "id") orelse "");
            try vw.objectField("input");
            try vw.beginObject();
            var n: usize = 0;
            if (dom.getStr(args, "title")) |t| {
                try vw.objectField("title");
                try vw.write(t);
                n += 1;
            }
            if (dom.getStr(args, "content")) |raw_c| {
                var c = raw_c;
                if (dom.getBool(args, "lint_fix") orelse false) {
                    const lr = try lint.lintMarkdown(arena, c, true);
                    if (lr.fixed_text) |ft| c = ft;
                }
                try vw.objectField("content");
                try vw.write(c);
                n += 1;
            }
            try vw.endObject();
            try vw.endObject();
            if (n == 0) return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .validation_error, "no document update fields provided", null) } };
            return dom.gql(UPDATE_DOCUMENT_MUTATION, vo.written(), true, 0);
        },
        .documents_delete => {
            if (!(dom.getBool(args, "confirm") orelse false)) return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .validation_error, "soft_delete_document requires confirm=true", "pass --yes / confirm=true") } };
            return dom.gql(DELETE_DOCUMENT_MUTATION, try dom.idVars(arena, dom.getStr(args, "id") orelse ""), false, 0);
        },
        .milestones_get => return dom.gql(GET_MILESTONE_QUERY, try dom.idVars(arena, dom.getStr(args, "id") orelse ""), true, 0),
        .milestones_update => {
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
            if (dom.getStr(args, "target_date")) |v| {
                try vw.objectField("targetDate");
                try vw.write(v);
                n += 1;
            }
            try vw.endObject();
            try vw.endObject();
            if (n == 0) return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .validation_error, "no milestone update fields provided", null) } };
            return dom.gql(UPDATE_MILESTONE_MUTATION, vo.written(), true, 0);
        },
        .milestones_delete => {
            if (!(dom.getBool(args, "confirm") orelse false)) return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .validation_error, "delete_milestone requires confirm=true", "pass --yes / confirm=true") } };
            return dom.gql(DELETE_MILESTONE_MUTATION, try dom.idVars(arena, dom.getStr(args, "id") orelse ""), false, 0);
        },
        .cycles_get => return dom.gql(GET_CYCLE_QUERY, try dom.idVars(arena, dom.getStr(args, "id") orelse ""), true, 0),
        .cycles_update => {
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
                .{ .arg = "starts_at", .gql = "startsAt" },
                .{ .arg = "ends_at", .gql = "endsAt" },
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
            if (n == 0) return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .validation_error, "no cycle update fields provided", null) } };
            return dom.gql(UPDATE_CYCLE_MUTATION, vo.written(), true, 0);
        },
        .cycles_archive => {
            if (!(dom.getBool(args, "confirm") orelse false)) return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .validation_error, "archive_cycle requires confirm=true", "pass --yes / confirm=true") } };
            return dom.gql(ARCHIVE_CYCLE_MUTATION, try dom.idVars(arena, dom.getStr(args, "id") orelse ""), true, 0);
        },
        .labels_update => {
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
            if (dom.getStr(args, "color")) |v| {
                try vw.objectField("color");
                try vw.write(v);
                n += 1;
            }
            if (dom.getStr(args, "description")) |v| {
                try vw.objectField("description");
                try vw.write(v);
                n += 1;
            }
            try vw.endObject();
            try vw.endObject();
            if (n == 0) return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .validation_error, "no label update fields provided", null) } };
            return dom.gql(UPDATE_LABEL_MUTATION, vo.written(), true, 0);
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
        .issues_unarchive => return try dom.formatMutation(arena, body, "issueUnarchive", null, "", is_mcp, telemetry, workspace),
        .issues_bulk_update => {
            if (stage == 1) {
                const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
                const data_v = dom.getNested(parsed, &.{"data"}) orelse return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .not_found, "failed to resolve issue identifiers", null) } };
                if (data_v != .object) return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .not_found, "invalid bulk resolve response", null) } };
                var uuids: std.ArrayList([]const u8) = .empty;
                var it = data_v.object.iterator();
                while (it.next()) |e| {
                    if (e.value_ptr.* == .object) {
                        if (dom.getStr(e.value_ptr.*.object, "id")) |uid| try uuids.append(arena, uid);
                    }
                }
                if (uuids.items.len == 0) return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .not_found, "none of the identifiers resolved to existing issues", null) } };
                var vo: std.Io.Writer.Allocating = .init(arena);
                var vw: std.json.Stringify = .{ .writer = &vo.writer };
                try vw.beginObject();
                try vw.objectField("ids");
                try vw.beginArray();
                for (uuids.items) |u| try vw.write(u);
                try vw.endArray();
                try vw.objectField("input");
                try vw.beginObject();
                var n: usize = 0;
                if (dom.getInt(args, "priority")) |v| {
                    try vw.objectField("priority");
                    try vw.write(v);
                    n += 1;
                }
                if (dom.getInt(args, "estimate")) |v| {
                    try vw.objectField("estimate");
                    try vw.write(v);
                    n += 1;
                }
                const spairs = [_]struct { arg: []const u8, gql: []const u8 }{
                    .{ .arg = "state_id", .gql = "stateId" },
                    .{ .arg = "assignee_id", .gql = "assigneeId" },
                    .{ .arg = "project_id", .gql = "projectId" },
                    .{ .arg = "cycle_id", .gql = "cycleId" },
                    .{ .arg = "due_date", .gql = "dueDate" },
                };
                for (spairs) |p| {
                    if (dom.getStr(args, p.arg)) |v| {
                        try vw.objectField(p.gql);
                        try vw.write(v);
                        n += 1;
                    }
                }
                try vw.endObject();
                try vw.endObject();
                if (n == 0) return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .validation_error, "no bulk update fields provided", null) } };
                return dom.gql(BULK_UPDATE_MUTATION, vo.written(), true, 2);
            }
            return try dom.formatMutation(arena, body, "issueBatchUpdate", "issues", "issues", is_mcp, telemetry, workspace);
        },
        .comments_update => return try dom.formatMutation(arena, body, "commentUpdate", "comment", "comment", is_mcp, telemetry, workspace),
        .comments_delete => return try dom.formatMutation(arena, body, "commentDelete", null, "", is_mcp, telemetry, workspace),
        .relations_list => {
            const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
            const iss = dom.getNested(parsed, &.{ "data", "issue" }) orelse return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .not_found, "issue not found", null) } };
            if (iss != .object) return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .not_found, "issue not found", null) } };
            const rels = dom.getNestedArr(iss, &.{ "relations", "nodes" }) orelse &.{};
            const invs = dom.getNestedArr(iss, &.{ "inverseRelations", "nodes" }) orelse &.{};
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("schema_version");
            try jw.write(version.SCHEMA_VERSION);
            try jw.objectField("identifier");
            try jw.write(dom.getStr(iss.object, "identifier") orelse "");
            try jw.objectField("count");
            try jw.write(rels.len + invs.len);
            try jw.objectField("relations");
            try jw.beginArray();
            for (rels) |r| try jw.write(r);
            try jw.endArray();
            try jw.objectField("inverse_relations");
            try jw.beginArray();
            for (invs) |r| try jw.write(r);
            try jw.endArray();
            try telemetry.writeMetaJson(workspace, &jw);
            try jw.endObject();
            return .{ .done = .{ .is_error = false, .json = out.written() } };
        },
        .relations_update => return try dom.formatMutation(arena, body, "issueRelationUpdate", "issueRelation", "relation", is_mcp, telemetry, workspace),
        .attachments_list => {
            const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
            const iss = dom.getNested(parsed, &.{ "data", "issue" }) orelse return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .not_found, "issue not found", null) } };
            if (iss != .object) return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .not_found, "issue not found", null) } };
            const atts = dom.getNestedArr(iss, &.{ "attachments", "nodes" }) orelse &.{};
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("schema_version");
            try jw.write(version.SCHEMA_VERSION);
            try jw.objectField("identifier");
            try jw.write(dom.getStr(iss.object, "identifier") orelse "");
            try jw.objectField("count");
            try jw.write(atts.len);
            try jw.objectField("attachments");
            try jw.beginArray();
            for (atts) |a| try jw.write(a);
            try jw.endArray();
            try telemetry.writeMetaJson(workspace, &jw);
            try jw.endObject();
            return .{ .done = .{ .is_error = false, .json = out.written() } };
        },
        .attachments_link_url => {
            if (stage == 1) {
                const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
                const uid = dom.getNestedStr(parsed, &.{ "data", "issue", "id" }) orelse return .{ .done = .{ .is_error = true, .json = try dom.errJson(arena, !is_mcp, .not_found, "issue not found", null) } };
                var vo: std.Io.Writer.Allocating = .init(arena);
                var vw: std.json.Stringify = .{ .writer = &vo.writer };
                try vw.beginObject();
                try vw.objectField("issueId");
                try vw.write(uid);
                try vw.objectField("url");
                try vw.write(dom.getStr(args, "url") orelse "");
                if (dom.getStr(args, "title")) |t| {
                    try vw.objectField("title");
                    try vw.write(t);
                }
                try vw.endObject();
                return dom.gql(LINK_URL_MUTATION, vo.written(), true, 2);
            }
            return try dom.formatMutation(arena, body, "attachmentLinkURL", "attachment", "attachment", is_mcp, telemetry, workspace);
        },
        .attachments_update => return try dom.formatMutation(arena, body, "attachmentUpdate", "attachment", "attachment", is_mcp, telemetry, workspace),
        .attachments_delete => return try dom.formatMutation(arena, body, "attachmentDelete", null, "", is_mcp, telemetry, workspace),
        .documents_update => return try dom.formatMutation(arena, body, "documentUpdate", "document", "document", is_mcp, telemetry, workspace),
        .documents_delete => return try dom.formatMutation(arena, body, "documentDelete", null, "", is_mcp, telemetry, workspace),
        .milestones_get => return try dom.formatSingle(arena, body, "projectMilestone", "milestone", is_mcp, telemetry, workspace),
        .milestones_update => return try dom.formatMutation(arena, body, "projectMilestoneUpdate", "projectMilestone", "milestone", is_mcp, telemetry, workspace),
        .milestones_delete => return try dom.formatMutation(arena, body, "projectMilestoneDelete", null, "", is_mcp, telemetry, workspace),
        .cycles_get => return try dom.formatSingle(arena, body, "cycle", "cycle", is_mcp, telemetry, workspace),
        .cycles_update => return try dom.formatMutation(arena, body, "cycleUpdate", "cycle", "cycle", is_mcp, telemetry, workspace),
        .cycles_archive => return try dom.formatMutation(arena, body, "cycleArchive", null, "", is_mcp, telemetry, workspace),
        .labels_update => return try dom.formatMutation(arena, body, "issueLabelUpdate", "issueLabel", "label", is_mcp, telemetry, workspace),
        else => return null,
    }
}
