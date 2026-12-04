const std = @import("std");
const core = @import("lebop_core");
const native = @import("lebop_native");

pub const ParityParsed = struct {
    op_name: []const u8,
    args_json: []const u8,
};

/// Parse all extended v0.1.1-parity CLI subcommands into canonical `(op_name, args_json)`.
/// Returns `null` if the verb belongs to the core parser in `cli.zig`.
pub fn tryParse(
    arena: std.mem.Allocator,
    io: std.Io,
    cmd: []const u8,
    sub: []const []const u8,
    global_team: ?[]const u8,
) !?ParityParsed {
    if (std.mem.eql(u8, cmd, "unarchive")) {
        var id: ?[]const u8 = null;
        var confirm = false;
        for (sub) |a| {
            if (isYes(a)) confirm = true else if (!isFlag(a) and id == null) id = a else return error.UnknownFlag;
        }
        return .{ .op_name = "issues.unarchive", .args_json = try confirmIdArgs(arena, "identifier", id orelse return error.MissingIdentifier, confirm) };
    }

    if (std.mem.eql(u8, cmd, "bulk")) {
        var ids: std.ArrayList([]const u8) = .empty;
        var priority: ?i64 = null;
        var estimate: ?i64 = null;
        var state_id: ?[]const u8 = null;
        var assignee_id: ?[]const u8 = null;
        var project_id: ?[]const u8 = null;
        var cycle_id: ?[]const u8 = null;
        var due_date: ?[]const u8 = null;
        var j: usize = 0;
        while (j < sub.len) : (j += 1) {
            const a = sub[j];
            if (std.mem.eql(u8, a, "--priority") and j + 1 < sub.len) {
                j += 1;
                priority = try std.fmt.parseInt(i64, sub[j], 10);
            } else if (std.mem.eql(u8, a, "--estimate") and j + 1 < sub.len) {
                j += 1;
                estimate = try std.fmt.parseInt(i64, sub[j], 10);
            } else if (std.mem.eql(u8, a, "--state-id") and j + 1 < sub.len) {
                j += 1;
                state_id = sub[j];
            } else if (std.mem.eql(u8, a, "--assignee-id") and j + 1 < sub.len) {
                j += 1;
                assignee_id = sub[j];
            } else if (std.mem.eql(u8, a, "--project-id") and j + 1 < sub.len) {
                j += 1;
                project_id = sub[j];
            } else if (std.mem.eql(u8, a, "--cycle-id") and j + 1 < sub.len) {
                j += 1;
                cycle_id = sub[j];
            } else if (std.mem.eql(u8, a, "--due-date") and j + 1 < sub.len) {
                j += 1;
                due_date = sub[j];
            } else if (!isFlag(a)) {
                try ids.append(arena, a);
            } else return error.UnknownFlag;
        }
        if (ids.items.len == 0) return error.MissingIdentifier;
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("identifiers");
        try jw.beginArray();
        for (ids.items) |i| try jw.write(i);
        try jw.endArray();
        if (priority) |v| {
            try jw.objectField("priority");
            try jw.write(v);
        }
        if (estimate) |v| {
            try jw.objectField("estimate");
            try jw.write(v);
        }
        try writeOptStr(&jw, "state_id", state_id);
        try writeOptStr(&jw, "assignee_id", assignee_id);
        try writeOptStr(&jw, "project_id", project_id);
        try writeOptStr(&jw, "cycle_id", cycle_id);
        try writeOptStr(&jw, "due_date", due_date);
        try jw.endObject();
        return .{ .op_name = "issues.bulk_update", .args_json = try out.toOwnedSlice() };
    }

    if (std.mem.eql(u8, cmd, "comment") and sub.len >= 1) {
        if (std.mem.eql(u8, sub[0], "update")) {
            var id: ?[]const u8 = null;
            var body: ?[]const u8 = null;
            var lint_fix = false;
            var j: usize = 1;
            while (j < sub.len) : (j += 1) {
                const a = sub[j];
                if ((std.mem.eql(u8, a, "--body") or std.mem.eql(u8, a, "-b")) and j + 1 < sub.len) {
                    j += 1;
                    body = sub[j];
                } else if (std.mem.eql(u8, a, "--lint-fix")) {
                    lint_fix = true;
                } else if (!isFlag(a) and id == null) {
                    id = a;
                } else return error.UnknownFlag;
            }
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(id orelse return error.MissingIdentifier);
            try jw.objectField("body");
            try jw.write(body orelse return error.MissingBody);
            if (lint_fix) {
                try jw.objectField("lint_fix");
                try jw.write(true);
            }
            try jw.endObject();
            return .{ .op_name = "comments.update", .args_json = try out.toOwnedSlice() };
        }
        if (std.mem.eql(u8, sub[0], "delete")) {
            var id: ?[]const u8 = null;
            var confirm = false;
            for (sub[1..]) |a| {
                if (isYes(a)) confirm = true else if (!isFlag(a) and id == null) id = a else return error.UnknownFlag;
            }
            return .{ .op_name = "comments.delete", .args_json = try confirmIdArgs(arena, "id", id orelse return error.MissingIdentifier, confirm) };
        }
    }

    if (std.mem.eql(u8, cmd, "relations")) {
        if (sub.len == 0) return error.MissingIdentifier;
        if (std.mem.eql(u8, sub[0], "update")) {
            var id: ?[]const u8 = null;
            var rtype: ?[]const u8 = null;
            var j: usize = 1;
            while (j < sub.len) : (j += 1) {
                if (std.mem.eql(u8, sub[j], "--type") and j + 1 < sub.len) {
                    j += 1;
                    rtype = sub[j];
                } else if (!isFlag(sub[j]) and id == null) {
                    id = sub[j];
                } else return error.UnknownFlag;
            }
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(id orelse return error.MissingIdentifier);
            try jw.objectField("type");
            try jw.write(rtype orelse "related");
            try jw.endObject();
            return .{ .op_name = "relations.update", .args_json = try out.toOwnedSlice() };
        }
        return .{ .op_name = "relations.list", .args_json = try singleStrArgs(arena, "identifier", sub[0]) };
    }

    if (std.mem.eql(u8, cmd, "attachment")) {
        if (sub.len == 0) return error.MissingSubcommand;
        const act = sub[0];
        const rest = sub[1..];
        if (std.mem.eql(u8, act, "list")) {
            if (rest.len == 0) return error.MissingIdentifier;
            return .{ .op_name = "attachments.list", .args_json = try singleStrArgs(arena, "identifier", rest[0]) };
        }
        if (std.mem.eql(u8, act, "link")) {
            var id: ?[]const u8 = null;
            var url: ?[]const u8 = null;
            var title: ?[]const u8 = null;
            var j: usize = 0;
            while (j < rest.len) : (j += 1) {
                const a = rest[j];
                if (std.mem.eql(u8, a, "--url") and j + 1 < rest.len) {
                    j += 1;
                    url = rest[j];
                } else if (std.mem.eql(u8, a, "--title") and j + 1 < rest.len) {
                    j += 1;
                    title = rest[j];
                } else if (!isFlag(a)) {
                    if (id == null) id = a else if (url == null) url = a else return error.UnknownFlag;
                } else return error.UnknownFlag;
            }
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("identifier");
            try jw.write(id orelse return error.MissingIdentifier);
            try jw.objectField("url");
            try jw.write(url orelse return error.MissingUrl);
            try writeOptStr(&jw, "title", title);
            try jw.endObject();
            return .{ .op_name = "attachments.link_url", .args_json = try out.toOwnedSlice() };
        }
        if (std.mem.eql(u8, act, "update")) {
            var id: ?[]const u8 = null;
            var title: ?[]const u8 = null;
            var subtitle: ?[]const u8 = null;
            var j: usize = 0;
            while (j < rest.len) : (j += 1) {
                const a = rest[j];
                if (std.mem.eql(u8, a, "--title") and j + 1 < rest.len) {
                    j += 1;
                    title = rest[j];
                } else if (std.mem.eql(u8, a, "--subtitle") and j + 1 < rest.len) {
                    j += 1;
                    subtitle = rest[j];
                } else if (!isFlag(a) and id == null) {
                    id = a;
                } else return error.UnknownFlag;
            }
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(id orelse return error.MissingIdentifier);
            try jw.objectField("title");
            try jw.write(title orelse return error.MissingTitle);
            try writeOptStr(&jw, "subtitle", subtitle);
            try jw.endObject();
            return .{ .op_name = "attachments.update", .args_json = try out.toOwnedSlice() };
        }
        if (std.mem.eql(u8, act, "delete")) {
            var id: ?[]const u8 = null;
            var confirm = false;
            for (rest) |a| {
                if (isYes(a)) confirm = true else if (!isFlag(a) and id == null) id = a else return error.UnknownFlag;
            }
            return .{ .op_name = "attachments.delete", .args_json = try confirmIdArgs(arena, "id", id orelse return error.MissingIdentifier, confirm) };
        }
        return error.UnknownSubcommand;
    }

    if (std.mem.eql(u8, cmd, "project") and sub.len >= 1 and (std.mem.eql(u8, sub[0], "soft-delete") or std.mem.eql(u8, sub[0], "delete"))) {
        var id: ?[]const u8 = null;
        var confirm = false;
        for (sub[1..]) |a| {
            if (isYes(a)) confirm = true else if (!isFlag(a) and id == null) id = a else return error.UnknownFlag;
        }
        return .{ .op_name = "projects.delete", .args_json = try confirmIdArgs(arena, "id", id orelse return error.MissingIdentifier, confirm) };
    }

    if (std.mem.eql(u8, cmd, "project-update")) {
        return try parseStatusUpdateCmd(arena, sub, "project_updates", "project_id");
    }

    if (std.mem.eql(u8, cmd, "initiative-update")) {
        return try parseStatusUpdateCmd(arena, sub, "initiative_updates", "initiative_id");
    }

    if (std.mem.eql(u8, cmd, "initiative") and sub.len >= 1) {
        const act = sub[0];
        const rest = sub[1..];
        if (std.mem.eql(u8, act, "create")) {
            var name: ?[]const u8 = null;
            var desc: ?[]const u8 = null;
            var content: ?[]const u8 = null;
            var status: ?[]const u8 = null;
            var target_date: ?[]const u8 = null;
            var j: usize = 0;
            while (j < rest.len) : (j += 1) {
                const a = rest[j];
                if (std.mem.eql(u8, a, "--name") and j + 1 < rest.len) {
                    j += 1;
                    name = rest[j];
                } else if (std.mem.eql(u8, a, "--description") and j + 1 < rest.len) {
                    j += 1;
                    desc = rest[j];
                } else if (std.mem.eql(u8, a, "--content") and j + 1 < rest.len) {
                    j += 1;
                    content = rest[j];
                } else if (std.mem.eql(u8, a, "--status") and j + 1 < rest.len) {
                    j += 1;
                    status = rest[j];
                } else if (std.mem.eql(u8, a, "--target-date") and j + 1 < rest.len) {
                    j += 1;
                    target_date = rest[j];
                } else if (!isFlag(a) and name == null) {
                    name = a;
                } else return error.UnknownFlag;
            }
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("name");
            try jw.write(name orelse return error.MissingName);
            try writeOptStr(&jw, "description", desc);
            try writeOptStr(&jw, "content", content);
            try writeOptStr(&jw, "status", status);
            try writeOptStr(&jw, "target_date", target_date);
            try jw.endObject();
            return .{ .op_name = "initiatives.create", .args_json = try out.toOwnedSlice() };
        }
        if (std.mem.eql(u8, act, "update")) {
            var id: ?[]const u8 = null;
            var name: ?[]const u8 = null;
            var desc: ?[]const u8 = null;
            var content: ?[]const u8 = null;
            var status: ?[]const u8 = null;
            var target_date: ?[]const u8 = null;
            var j: usize = 0;
            while (j < rest.len) : (j += 1) {
                const a = rest[j];
                if (std.mem.eql(u8, a, "--name") and j + 1 < rest.len) {
                    j += 1;
                    name = rest[j];
                } else if (std.mem.eql(u8, a, "--description") and j + 1 < rest.len) {
                    j += 1;
                    desc = rest[j];
                } else if (std.mem.eql(u8, a, "--content") and j + 1 < rest.len) {
                    j += 1;
                    content = rest[j];
                } else if (std.mem.eql(u8, a, "--status") and j + 1 < rest.len) {
                    j += 1;
                    status = rest[j];
                } else if (std.mem.eql(u8, a, "--target-date") and j + 1 < rest.len) {
                    j += 1;
                    target_date = rest[j];
                } else if (!isFlag(a) and id == null) {
                    id = a;
                } else return error.UnknownFlag;
            }
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(id orelse return error.MissingIdentifier);
            try writeOptStr(&jw, "name", name);
            try writeOptStr(&jw, "description", desc);
            try writeOptStr(&jw, "content", content);
            try writeOptStr(&jw, "status", status);
            try writeOptStr(&jw, "target_date", target_date);
            try jw.endObject();
            return .{ .op_name = "initiatives.update", .args_json = try out.toOwnedSlice() };
        }
        if (std.mem.eql(u8, act, "archive") or std.mem.eql(u8, act, "unarchive") or std.mem.eql(u8, act, "soft-delete") or std.mem.eql(u8, act, "delete")) {
            var id: ?[]const u8 = null;
            var confirm = false;
            for (rest) |a| {
                if (isYes(a)) confirm = true else if (!isFlag(a) and id == null) id = a else return error.UnknownFlag;
            }
            const op_n = if (std.mem.eql(u8, act, "archive")) "initiatives.archive" else if (std.mem.eql(u8, act, "unarchive")) "initiatives.unarchive" else "initiatives.delete";
            return .{ .op_name = op_n, .args_json = try confirmIdArgs(arena, "id", id orelse return error.MissingIdentifier, confirm) };
        }
        if (std.mem.eql(u8, act, "add-project") or std.mem.eql(u8, act, "remove-project")) {
            var iid: ?[]const u8 = null;
            var pid: ?[]const u8 = null;
            var confirm = false;
            for (rest) |a| {
                if (isYes(a)) confirm = true else if (!isFlag(a)) {
                    if (iid == null) iid = a else if (pid == null) pid = a else return error.UnknownFlag;
                } else return error.UnknownFlag;
            }
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("initiative_id");
            try jw.write(iid orelse return error.MissingIdentifier);
            try jw.objectField("project_id");
            try jw.write(pid orelse return error.MissingIdentifier);
            if (std.mem.eql(u8, act, "remove-project")) {
                try jw.objectField("confirm");
                try jw.write(confirm);
            }
            try jw.endObject();
            return .{ .op_name = if (std.mem.eql(u8, act, "add-project")) "initiatives.add_project" else "initiatives.remove_project", .args_json = try out.toOwnedSlice() };
        }
    }

    if (std.mem.eql(u8, cmd, "doc") and sub.len >= 1) {
        if (std.mem.eql(u8, sub[0], "update")) {
            var id: ?[]const u8 = null;
            var title: ?[]const u8 = null;
            var content: ?[]const u8 = null;
            var lint_fix = false;
            var j: usize = 1;
            while (j < sub.len) : (j += 1) {
                const a = sub[j];
                if (std.mem.eql(u8, a, "--title") and j + 1 < sub.len) {
                    j += 1;
                    title = sub[j];
                } else if (std.mem.eql(u8, a, "--content") and j + 1 < sub.len) {
                    j += 1;
                    content = sub[j];
                } else if (std.mem.eql(u8, a, "--lint-fix")) {
                    lint_fix = true;
                } else if (!isFlag(a) and id == null) {
                    id = a;
                } else return error.UnknownFlag;
            }
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(id orelse return error.MissingIdentifier);
            try writeOptStr(&jw, "title", title);
            try writeOptStr(&jw, "content", content);
            if (lint_fix) {
                try jw.objectField("lint_fix");
                try jw.write(true);
            }
            try jw.endObject();
            return .{ .op_name = "documents.update", .args_json = try out.toOwnedSlice() };
        }
        if (std.mem.eql(u8, sub[0], "soft-delete") or std.mem.eql(u8, sub[0], "delete")) {
            var id: ?[]const u8 = null;
            var confirm = false;
            for (sub[1..]) |a| {
                if (isYes(a)) confirm = true else if (!isFlag(a) and id == null) id = a else return error.UnknownFlag;
            }
            return .{ .op_name = "documents.delete", .args_json = try confirmIdArgs(arena, "id", id orelse return error.MissingIdentifier, confirm) };
        }
    }

    if (std.mem.eql(u8, cmd, "milestone") and sub.len >= 1) {
        if (std.mem.eql(u8, sub[0], "view") or std.mem.eql(u8, sub[0], "show")) {
            if (sub.len < 2) return error.MissingIdentifier;
            return .{ .op_name = "milestones.get", .args_json = try singleStrArgs(arena, "id", sub[1]) };
        }
        if (std.mem.eql(u8, sub[0], "update")) {
            var id: ?[]const u8 = null;
            var name: ?[]const u8 = null;
            var desc: ?[]const u8 = null;
            var tdate: ?[]const u8 = null;
            var j: usize = 1;
            while (j < sub.len) : (j += 1) {
                const a = sub[j];
                if (std.mem.eql(u8, a, "--name") and j + 1 < sub.len) {
                    j += 1;
                    name = sub[j];
                } else if (std.mem.eql(u8, a, "--description") and j + 1 < sub.len) {
                    j += 1;
                    desc = sub[j];
                } else if (std.mem.eql(u8, a, "--target-date") and j + 1 < sub.len) {
                    j += 1;
                    tdate = sub[j];
                } else if (!isFlag(a) and id == null) {
                    id = a;
                } else return error.UnknownFlag;
            }
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(id orelse return error.MissingIdentifier);
            try writeOptStr(&jw, "name", name);
            try writeOptStr(&jw, "description", desc);
            try writeOptStr(&jw, "target_date", tdate);
            try jw.endObject();
            return .{ .op_name = "milestones.update", .args_json = try out.toOwnedSlice() };
        }
        if (std.mem.eql(u8, sub[0], "delete")) {
            var id: ?[]const u8 = null;
            var confirm = false;
            for (sub[1..]) |a| {
                if (isYes(a)) confirm = true else if (!isFlag(a) and id == null) id = a else return error.UnknownFlag;
            }
            return .{ .op_name = "milestones.delete", .args_json = try confirmIdArgs(arena, "id", id orelse return error.MissingIdentifier, confirm) };
        }
    }

    if (std.mem.eql(u8, cmd, "cycle")) {
        if (sub.len == 0) return error.MissingSubcommand;
        if (std.mem.eql(u8, sub[0], "view") or std.mem.eql(u8, sub[0], "show")) {
            if (sub.len < 2) return error.MissingIdentifier;
            return .{ .op_name = "cycles.get", .args_json = try singleStrArgs(arena, "id", sub[1]) };
        }
        if (std.mem.eql(u8, sub[0], "update")) {
            var id: ?[]const u8 = null;
            var name: ?[]const u8 = null;
            var desc: ?[]const u8 = null;
            var sa: ?[]const u8 = null;
            var ea: ?[]const u8 = null;
            var j: usize = 1;
            while (j < sub.len) : (j += 1) {
                const a = sub[j];
                if (std.mem.eql(u8, a, "--name") and j + 1 < sub.len) {
                    j += 1;
                    name = sub[j];
                } else if (std.mem.eql(u8, a, "--description") and j + 1 < sub.len) {
                    j += 1;
                    desc = sub[j];
                } else if (std.mem.eql(u8, a, "--starts-at") and j + 1 < sub.len) {
                    j += 1;
                    sa = sub[j];
                } else if (std.mem.eql(u8, a, "--ends-at") and j + 1 < sub.len) {
                    j += 1;
                    ea = sub[j];
                } else if (!isFlag(a) and id == null) {
                    id = a;
                } else return error.UnknownFlag;
            }
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(id orelse return error.MissingIdentifier);
            try writeOptStr(&jw, "name", name);
            try writeOptStr(&jw, "description", desc);
            try writeOptStr(&jw, "starts_at", sa);
            try writeOptStr(&jw, "ends_at", ea);
            try jw.endObject();
            return .{ .op_name = "cycles.update", .args_json = try out.toOwnedSlice() };
        }
        if (std.mem.eql(u8, sub[0], "archive")) {
            var id: ?[]const u8 = null;
            var confirm = false;
            for (sub[1..]) |a| {
                if (isYes(a)) confirm = true else if (!isFlag(a) and id == null) id = a else return error.UnknownFlag;
            }
            return .{ .op_name = "cycles.archive", .args_json = try confirmIdArgs(arena, "id", id orelse return error.MissingIdentifier, confirm) };
        }
        return error.UnknownSubcommand;
    }

    if (std.mem.eql(u8, cmd, "label") and sub.len >= 1 and std.mem.eql(u8, sub[0], "update")) {
        var id: ?[]const u8 = null;
        var name: ?[]const u8 = null;
        var color: ?[]const u8 = null;
        var desc: ?[]const u8 = null;
        var j: usize = 1;
        while (j < sub.len) : (j += 1) {
            const a = sub[j];
            if (std.mem.eql(u8, a, "--name") and j + 1 < sub.len) {
                j += 1;
                name = sub[j];
            } else if (std.mem.eql(u8, a, "--color") and j + 1 < sub.len) {
                j += 1;
                color = sub[j];
            } else if (std.mem.eql(u8, a, "--description") and j + 1 < sub.len) {
                j += 1;
                desc = sub[j];
            } else if (!isFlag(a) and id == null) {
                id = a;
            } else return error.UnknownFlag;
        }
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("id");
        try jw.write(id orelse return error.MissingIdentifier);
        try writeOptStr(&jw, "name", name);
        try writeOptStr(&jw, "color", color);
        try writeOptStr(&jw, "description", desc);
        try jw.endObject();
        return .{ .op_name = "labels.update", .args_json = try out.toOwnedSlice() };
    }

    if (std.mem.eql(u8, cmd, "view")) {
        if (sub.len == 0) return .{ .op_name = "views.list", .args_json = "{}" };
        const act = sub[0];
        const rest = sub[1..];
        if (std.mem.eql(u8, act, "list")) return .{ .op_name = "views.list", .args_json = try limitCursorArgs(arena, rest) };
        if (std.mem.eql(u8, act, "show") or std.mem.eql(u8, act, "view")) {
            if (rest.len == 0) return error.MissingIdentifier;
            return .{ .op_name = "views.get", .args_json = try singleStrArgs(arena, "id", rest[0]) };
        }
        if (std.mem.eql(u8, act, "issues") or std.mem.eql(u8, act, "run")) {
            if (rest.len == 0) return error.MissingIdentifier;
            return .{ .op_name = "views.materialize", .args_json = try singleStrArgs(arena, "id", rest[0]) };
        }
        if (std.mem.eql(u8, act, "create") or std.mem.eql(u8, act, "update")) {
            var id: ?[]const u8 = null;
            var name: ?[]const u8 = null;
            var desc: ?[]const u8 = null;
            var shared: ?bool = null;
            var filter_json: ?[]const u8 = null;
            var j: usize = 0;
            while (j < rest.len) : (j += 1) {
                const a = rest[j];
                if (std.mem.eql(u8, a, "--name") and j + 1 < rest.len) {
                    j += 1;
                    name = rest[j];
                } else if (std.mem.eql(u8, a, "--description") and j + 1 < rest.len) {
                    j += 1;
                    desc = rest[j];
                } else if (std.mem.eql(u8, a, "--shared")) {
                    shared = true;
                } else if (std.mem.eql(u8, a, "--filter-json") and j + 1 < rest.len) {
                    j += 1;
                    filter_json = rest[j];
                } else if (!isFlag(a)) {
                    if (std.mem.eql(u8, act, "update") and id == null) id = a else if (name == null) name = a else return error.UnknownFlag;
                } else return error.UnknownFlag;
            }
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            if (std.mem.eql(u8, act, "update")) {
                try jw.objectField("id");
                try jw.write(id orelse return error.MissingIdentifier);
                try writeOptStr(&jw, "name", name);
            } else {
                try jw.objectField("name");
                try jw.write(name orelse return error.MissingName);
            }
            try writeOptStr(&jw, "description", desc);
            if (shared) |s| {
                try jw.objectField("shared");
                try jw.write(s);
            }
            if (filter_json) |fj| {
                try jw.objectField("filter_data");
                try jw.beginWriteRaw();
                try jw.writer.writeAll(fj);
                jw.endWriteRaw();
            }
            try jw.endObject();
            return .{ .op_name = if (std.mem.eql(u8, act, "create")) "views.create" else "views.update", .args_json = try out.toOwnedSlice() };
        }
        if (std.mem.eql(u8, act, "delete")) {
            var id: ?[]const u8 = null;
            var confirm = false;
            for (rest) |a| {
                if (isYes(a)) confirm = true else if (!isFlag(a) and id == null) id = a else return error.UnknownFlag;
            }
            return .{ .op_name = "views.delete", .args_json = try confirmIdArgs(arena, "id", id orelse return error.MissingIdentifier, confirm) };
        }
        return error.UnknownSubcommand;
    }

    if (std.mem.eql(u8, cmd, "agent-session")) {
        if (sub.len == 0 or std.mem.eql(u8, sub[0], "list")) {
            const rest = if (sub.len > 0) sub[1..] else sub;
            return .{ .op_name = "agent_sessions.list", .args_json = try limitCursorArgs(arena, rest) };
        }
        if (std.mem.eql(u8, sub[0], "view") or std.mem.eql(u8, sub[0], "show")) {
            if (sub.len < 2) return error.MissingIdentifier;
            return .{ .op_name = "agent_sessions.get", .args_json = try singleStrArgs(arena, "id", sub[1]) };
        }
        return error.UnknownSubcommand;
    }

    if (std.mem.eql(u8, cmd, "custom-field")) {
        if (sub.len == 0 or std.mem.eql(u8, sub[0], "list")) return .{ .op_name = "custom_fields.list", .args_json = "{}" };
        if (std.mem.eql(u8, sub[0], "get")) {
            if (sub.len < 2) return error.MissingIdentifier;
            return .{ .op_name = "custom_fields.get", .args_json = try singleStrArgs(arena, "identifier", sub[1]) };
        }
        if (std.mem.eql(u8, sub[0], "set")) {
            if (sub.len < 4) return error.InvalidArguments;
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("identifier");
            try jw.write(sub[1]);
            try jw.objectField("field");
            try jw.write(sub[2]);
            try jw.objectField("value");
            try jw.write(sub[3]);
            try jw.endObject();
            return .{ .op_name = "custom_fields.set", .args_json = try out.toOwnedSlice() };
        }
        return error.UnknownSubcommand;
    }

    if (std.mem.eql(u8, cmd, "notifications")) {
        return .{ .op_name = "notifications.list", .args_json = try limitCursorArgs(arena, sub) };
    }

    if (std.mem.eql(u8, cmd, "states")) {
        var tk = global_team;
        var limit: ?i64 = null;
        var j: usize = 0;
        while (j < sub.len) : (j += 1) {
            if (std.mem.eql(u8, sub[j], "--team") and j + 1 < sub.len) {
                j += 1;
                tk = sub[j];
            } else if (std.mem.eql(u8, sub[j], "--limit") and j + 1 < sub.len) {
                j += 1;
                limit = try std.fmt.parseInt(i64, sub[j], 10);
            } else if (!isFlag(sub[j]) and tk == null) {
                tk = sub[j];
            } else return error.UnknownFlag;
        }
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try writeOptStr(&jw, "team", tk);
        if (limit) |l| {
            try jw.objectField("limit");
            try jw.write(l);
        }
        try jw.endObject();
        return .{ .op_name = "teams.workflow_states", .args_json = try out.toOwnedSlice() };
    }

    if (std.mem.eql(u8, cmd, "members")) {
        const tk = if (sub.len > 0 and !isFlag(sub[0])) sub[0] else (global_team orelse return error.MissingTeam);
        return .{ .op_name = "teams.members", .args_json = try singleStrArgs(arena, "team", tk) };
    }

    if (std.mem.eql(u8, cmd, "lookup")) {
        if (sub.len < 2) return error.MissingSubcommand;
        if (std.mem.eql(u8, sub[0], "label")) {
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("name");
            try jw.write(sub[1]);
            try writeOptStr(&jw, "team", global_team);
            try jw.endObject();
            return .{ .op_name = "lookups.label", .args_json = try out.toOwnedSlice() };
        }
        if (std.mem.eql(u8, sub[0], "state")) {
            if (sub.len < 3) return error.InvalidArguments;
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("team");
            try jw.write(sub[1]);
            try jw.objectField("name");
            try jw.write(sub[2]);
            try jw.endObject();
            return .{ .op_name = "lookups.state", .args_json = try out.toOwnedSlice() };
        }
        if (std.mem.eql(u8, sub[0], "user")) {
            return .{ .op_name = "lookups.user", .args_json = try singleStrArgs(arena, "email", sub[1]) };
        }
        return error.UnknownSubcommand;
    }

    if (std.mem.eql(u8, cmd, "push")) {
        var ids: std.ArrayList([]const u8) = .empty;
        var dry_run = false;
        var force = false;
        var confirm = false;
        var lint_fix = false;
        for (sub) |a| {
            if (std.mem.eql(u8, a, "--dry-run")) dry_run = true else if (std.mem.eql(u8, a, "--force")) force = true else if (isYes(a)) confirm = true else if (std.mem.eql(u8, a, "--lint-fix")) lint_fix = true else if (!isFlag(a)) try ids.append(arena, a) else return error.UnknownFlag;
        }
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        if (ids.items.len > 0) {
            try jw.objectField("identifiers");
            try jw.beginArray();
            for (ids.items) |i| try jw.write(i);
            try jw.endArray();
        }
        try jw.objectField("dry_run");
        try jw.write(dry_run);
        try jw.objectField("force");
        try jw.write(force);
        try jw.objectField("confirm");
        try jw.write(confirm);
        try jw.objectField("lint_fix");
        try jw.write(lint_fix);
        try jw.endObject();
        return .{ .op_name = "cache.push", .args_json = try out.toOwnedSlice() };
    }

    if (std.mem.eql(u8, cmd, "cache") and sub.len >= 1 and std.mem.eql(u8, sub[0], "gc")) {
        var dry_run = false;
        var days: i64 = 30;
        var j: usize = 1;
        while (j < sub.len) : (j += 1) {
            if (std.mem.eql(u8, sub[j], "--dry-run")) {
                dry_run = true;
            } else if (std.mem.eql(u8, sub[j], "--max-age-days") and j + 1 < sub.len) {
                j += 1;
                days = try std.fmt.parseInt(i64, sub[j], 10);
            } else return error.UnknownFlag;
        }
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("max_age_days");
        try jw.write(days);
        try jw.objectField("dry_run");
        try jw.write(dry_run);
        try jw.endObject();
        return .{ .op_name = "cache.gc", .args_json = try out.toOwnedSlice() };
    }

    if (std.mem.eql(u8, cmd, "plan") and sub.len >= 2) {
        const act = sub[0];
        const dir = sub[1];
        if (std.mem.eql(u8, act, "lint")) {
            var fix = false;
            for (sub[2..]) |a| if (std.mem.eql(u8, a, "--fix")) {
                fix = true;
            } else return error.UnknownFlag;
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("dir");
            try jw.write(dir);
            try jw.objectField("fix");
            try jw.write(fix);
            try jw.endObject();
            return .{ .op_name = "plan.lint", .args_json = try out.toOwnedSlice() };
        }
        if (std.mem.eql(u8, act, "diff")) {
            return .{ .op_name = "plan.diff", .args_json = try singleStrArgs(arena, "dir", dir) };
        }
        if (std.mem.eql(u8, act, "pull")) {
            var confirm = false;
            for (sub[2..]) |a| if (isYes(a)) {
                confirm = true;
            } else if (!std.mem.eql(u8, a, "--force")) return error.UnknownFlag;
            return .{ .op_name = "plan.pull", .args_json = try confirmIdArgs(arena, "dir", dir, confirm) };
        }
    }

    if (std.mem.eql(u8, cmd, "pull") and sub.len >= 2 and (std.mem.eql(u8, sub[0], "--project") or std.mem.eql(u8, sub[0], "--project-id"))) {
        return .{ .op_name = "pull.project", .args_json = try singleStrArgs(arena, "project_id", sub[1]) };
    }

    if (std.mem.eql(u8, cmd, "diff") and sub.len >= 2 and (std.mem.eql(u8, sub[0], "--project") or std.mem.eql(u8, sub[0], "--project-id"))) {
        return .{ .op_name = "cache.diff_project", .args_json = try singleStrArgs(arena, "project_id", sub[1]) };
    }

    _ = io;
    _ = core;
    _ = native;
    return null;
}

fn parseStatusUpdateCmd(
    arena: std.mem.Allocator,
    sub: []const []const u8,
    domain: []const u8,
    parent_field: []const u8,
) !ParityParsed {
    if (sub.len == 0) return error.MissingSubcommand;
    const act = sub[0];
    const rest = sub[1..];
    if (std.mem.eql(u8, act, "list")) {
        var pid: ?[]const u8 = null;
        var limit: ?i64 = null;
        var j: usize = 0;
        while (j < rest.len) : (j += 1) {
            if ((std.mem.eql(u8, rest[j], "--project-id") or std.mem.eql(u8, rest[j], "--initiative-id")) and j + 1 < rest.len) {
                j += 1;
                pid = rest[j];
            } else if (std.mem.eql(u8, rest[j], "--limit") and j + 1 < rest.len) {
                j += 1;
                limit = try std.fmt.parseInt(i64, rest[j], 10);
            } else if (!isFlag(rest[j]) and pid == null) {
                pid = rest[j];
            } else return error.UnknownFlag;
        }
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try writeOptStr(&jw, parent_field, pid);
        if (limit) |l| {
            try jw.objectField("limit");
            try jw.write(l);
        }
        try jw.endObject();
        return .{ .op_name = try std.fmt.allocPrint(arena, "{s}.list", .{domain}), .args_json = try out.toOwnedSlice() };
    }
    if (std.mem.eql(u8, act, "create") or std.mem.eql(u8, act, "update")) {
        var id: ?[]const u8 = null;
        var body: ?[]const u8 = null;
        var health: ?[]const u8 = null;
        var lint_fix = false;
        var j: usize = 0;
        while (j < rest.len) : (j += 1) {
            const a = rest[j];
            if ((std.mem.eql(u8, a, "--body") or std.mem.eql(u8, a, "-b")) and j + 1 < rest.len) {
                j += 1;
                body = rest[j];
            } else if (std.mem.eql(u8, a, "--health") and j + 1 < rest.len) {
                j += 1;
                health = rest[j];
            } else if (std.mem.eql(u8, a, "--lint-fix")) {
                lint_fix = true;
            } else if (!isFlag(a) and id == null) {
                id = a;
            } else return error.UnknownFlag;
        }
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField(if (std.mem.eql(u8, act, "create")) parent_field else "id");
        try jw.write(id orelse return error.MissingIdentifier);
        if (std.mem.eql(u8, act, "create")) {
            try jw.objectField("body");
            try jw.write(body orelse return error.MissingBody);
        } else {
            try writeOptStr(&jw, "body", body);
        }
        try writeOptStr(&jw, "health", health);
        if (lint_fix) {
            try jw.objectField("lint_fix");
            try jw.write(true);
        }
        try jw.endObject();
        return .{ .op_name = try std.fmt.allocPrint(arena, "{s}.{s}", .{ domain, act }), .args_json = try out.toOwnedSlice() };
    }
    if (std.mem.eql(u8, act, "soft-delete") or std.mem.eql(u8, act, "delete")) {
        var id: ?[]const u8 = null;
        var confirm = false;
        for (rest) |a| {
            if (isYes(a)) confirm = true else if (!isFlag(a) and id == null) id = a else return error.UnknownFlag;
        }
        return .{ .op_name = try std.fmt.allocPrint(arena, "{s}.delete", .{domain}), .args_json = try confirmIdArgs(arena, "id", id orelse return error.MissingIdentifier, confirm) };
    }
    return error.UnknownSubcommand;
}

fn isFlag(a: []const u8) bool {
    return std.mem.startsWith(u8, a, "-");
}

fn isYes(a: []const u8) bool {
    return std.mem.eql(u8, a, "--yes") or std.mem.eql(u8, a, "--confirm");
}

fn singleStrArgs(arena: std.mem.Allocator, key: []const u8, val: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField(key);
    try jw.write(val);
    try jw.endObject();
    return out.toOwnedSlice();
}

fn confirmIdArgs(arena: std.mem.Allocator, key: []const u8, val: []const u8, confirm: bool) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField(key);
    try jw.write(val);
    try jw.objectField("confirm");
    try jw.write(confirm);
    try jw.endObject();
    return out.toOwnedSlice();
}

fn limitCursorArgs(arena: std.mem.Allocator, rest: []const []const u8) ![]u8 {
    var limit: ?i64 = null;
    var cursor: ?[]const u8 = null;
    var j: usize = 0;
    while (j < rest.len) : (j += 1) {
        if (std.mem.eql(u8, rest[j], "--limit") and j + 1 < rest.len) {
            j += 1;
            limit = try std.fmt.parseInt(i64, rest[j], 10);
        } else if (std.mem.eql(u8, rest[j], "--cursor") and j + 1 < rest.len) {
            j += 1;
            cursor = rest[j];
        } else return error.UnknownFlag;
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    if (limit) |l| {
        try jw.objectField("limit");
        try jw.write(l);
    }
    try writeOptStr(&jw, "cursor", cursor);
    try jw.endObject();
    return out.toOwnedSlice();
}

fn writeOptStr(jw: *std.json.Stringify, key: []const u8, val: ?[]const u8) !void {
    if (val) |v| {
        try jw.objectField(key);
        try jw.write(v);
    }
}
