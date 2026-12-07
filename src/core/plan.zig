const std = @import("std");
const json_util = @import("json_util.zig");
const yaml = @import("yaml.zig");
const lint = @import("lint.zig");
const graphql = @import("graphql.zig");

pub const VirtualFile = struct {
    name: []const u8,
    content: []const u8,
};

pub const PlanIssue = struct {
    slug: []const u8,
    file_name: []const u8,
    title: []const u8,
    linear_id: ?[]const u8 = null,
    parent: ?[]const u8 = null,
    state: ?[]const u8 = null,
    priority: ?i64 = null,
    estimate: ?i64 = null,
    labels: []const []const u8 = &.{},
    blocks: []const []const u8 = &.{},
    blocked_by: []const []const u8 = &.{},
    related: []const []const u8 = &.{},
    body: []const u8 = "",
};

pub const PlanValidation = struct {
    valid: bool,
    project_name: ?[]const u8 = null,
    team: ?[]const u8 = null,
    project_linear_id: ?[]const u8 = null,
    issues: []PlanIssue = &.{},
    topo_order: [][]const u8 = &.{},
    errors: [][]const u8 = &.{},
    lint_warnings: usize = 0,
};

/// Parse and validate a declarative plan directory from virtual files (`_project.md` + `*.md`).
/// Pure Sans-IO: works identically on native filesystem dirs and Cloudflare DO virtual bundles!
pub fn validatePlan(arena: std.mem.Allocator, files: []const VirtualFile) !PlanValidation {
    var errs: std.ArrayList([]const u8) = .empty;
    var project_file: ?VirtualFile = null;
    var issue_files: std.ArrayList(VirtualFile) = .empty;

    for (files) |f| {
        if (std.mem.eql(u8, f.name, "_project.md")) {
            project_file = f;
        } else if (isDocSkipFile(f.name)) {
            continue;
        } else if (std.ascii.endsWithIgnoreCase(f.name, ".md")) {
            try issue_files.append(arena, f);
        }
    }

    var res = PlanValidation{ .valid = false };
    var lint_total: usize = 0;

    if (project_file) |pf| {
        if (yaml.splitFrontmatter(arena, pf.content)) |sp| {
            const fm = sp.frontmatter.object;
            res.project_name = json_util.getStr(fm, "name");
            res.team = json_util.getStr(fm, "team");
            res.project_linear_id = json_util.getStr(fm, "linear_id");
            if (res.project_name == null or res.project_name.?.len == 0) {
                try errs.append(arena, "_project.md: missing required frontmatter field `name`");
            }
            if (res.team == null or res.team.?.len == 0) {
                try errs.append(arena, "_project.md: missing required frontmatter field `team`");
            }
            const lr = try lint.lintMarkdown(arena, sp.body, false);
            lint_total += lr.warnings.len;
        } else |_| {
            try errs.append(arena, "_project.md: invalid or missing YAML frontmatter");
        }
    } else {
        try errs.append(arena, "plan directory missing required `_project.md`");
    }

    var issues: std.ArrayList(PlanIssue) = .empty;
    var slug_map = std.StringHashMapUnmanaged(usize){};

    for (issue_files.items) |f| {
        std.debug.assert(f.name.len >= 3);
        const sp = yaml.splitFrontmatter(arena, f.content) catch {
            try errs.append(arena, try json_util.concatSlices(arena, &.{ f.name, ": invalid or missing YAML frontmatter" }));
            continue;
        };
        const fm = sp.frontmatter.object;
        const title = json_util.getStr(fm, "title") orelse "";
        if (title.len == 0) {
            try errs.append(arena, try json_util.concatSlices(arena, &.{ f.name, ": missing required frontmatter field `title`" }));
            continue;
        }
        const default_slug = f.name[0 .. f.name.len - 3];
        const slug = json_util.getStr(fm, "slug") orelse default_slug;
        if (slug_map.contains(slug)) {
            try errs.append(arena, try json_util.concatSlices(arena, &.{ f.name, ": duplicate issue slug `", slug, "`" }));
            continue;
        }
        try slug_map.put(arena, slug, issues.items.len);

        const lr = try lint.lintMarkdown(arena, sp.body, false);
        lint_total += lr.warnings.len;

        try issues.append(arena, .{
            .slug = slug,
            .file_name = f.name,
            .title = title,
            .linear_id = json_util.getStr(fm, "linear_id"),
            .parent = json_util.getStr(fm, "parent"),
            .state = json_util.getStr(fm, "state"),
            .priority = json_util.getInt(fm, "priority"),
            .estimate = json_util.getInt(fm, "estimate"),
            .labels = try getStrArray(arena, fm, "labels"),
            .blocks = try getStrArray(arena, fm, "blocks"),
            .blocked_by = try getStrArray(arena, fm, "blocked_by"),
            .related = try getStrArray(arena, fm, "related"),
            .body = sp.body,
        });
    }

    // Validate all parent + relation references (must be local slug or external TEAM-NN/UUID).
    for (issues.items) |iss| {
        if (iss.parent) |p| {
            if (std.mem.eql(u8, p, iss.slug)) {
                try errs.append(arena, try json_util.concatSlices(arena, &.{ iss.file_name, ": issue cannot be its own parent" }));
            } else if (!slug_map.contains(p) and !graphql.isSafeIssueIdentifier(p)) {
                try errs.append(arena, try json_util.concatSlices(arena, &.{ iss.file_name, ": unresolved parent ref `", p, "`" }));
            }
        }
        const rel_lists = [_][]const []const u8{ iss.blocks, iss.blocked_by, iss.related };
        for (rel_lists) |rlist| {
            for (rlist) |ref| {
                if (std.mem.eql(u8, ref, iss.slug)) {
                    try errs.append(arena, try json_util.concatSlices(arena, &.{ iss.file_name, ": self-relation to `", ref, "`" }));
                } else if (!slug_map.contains(ref) and !graphql.isSafeIssueIdentifier(ref)) {
                    try errs.append(arena, try json_util.concatSlices(arena, &.{ iss.file_name, ": unresolved link ref `", ref, "`" }));
                }
            }
        }
    }

    // Kahn topological sort on parent edges (parents must be created before sub-issues).
    var indeg = try arena.alloc(usize, issues.items.len);
    @memset(indeg, 0);
    for (issues.items, 0..) |iss, idx| {
        if (iss.parent) |p| {
            if (slug_map.contains(p)) indeg[idx] += 1;
        }
    }

    var queue: std.ArrayList(usize) = .empty;
    for (indeg, 0..) |deg, idx| {
        if (deg == 0) try queue.append(arena, idx);
    }

    var order: std.ArrayList([]const u8) = .empty;
    var q_head: usize = 0;
    while (q_head < queue.items.len) : (q_head += 1) {
        std.debug.assert(q_head < issues.items.len);
        const u = queue.items[q_head];
        const u_slug = issues.items[u].slug;
        try order.append(arena, u_slug);
        for (issues.items, 0..) |iss, v| {
            if (iss.parent) |p| {
                if (std.mem.eql(u8, p, u_slug)) {
                    std.debug.assert(indeg[v] > 0);
                    indeg[v] -= 1;
                    if (indeg[v] == 0) try queue.append(arena, v);
                }
            }
        }
    }
    std.debug.assert(order.items.len <= issues.items.len);

    if (order.items.len < issues.items.len) {
        try errs.append(arena, "parent cycle detected among plan issues");
    }

    res.issues = try issues.toOwnedSlice(arena);
    res.topo_order = try order.toOwnedSlice(arena);
    res.errors = try errs.toOwnedSlice(arena);
    res.lint_warnings = lint_total;
    res.valid = res.errors.len == 0;
    std.debug.assert(res.valid == (res.errors.len == 0));
    return res;
}

/// Format `plan.validate` envelope JSON from `PlanValidation`.
pub noinline fn formatValidationJson(arena: std.mem.Allocator, v: PlanValidation) ![]const u8 {
    std.debug.assert(v.valid == (v.errors.len == 0));
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = json_util.ObjWriter.init(&jw);
    try json_util.EnvelopeBuilder.begin(&jw, true);
    try ow.kvBool("valid", v.valid);
    try ow.kvNullStr("project_name", v.project_name);
    try ow.kvNullStr("team", v.team);
    try ow.kvUsize("issue_count", v.issues.len);
    try ow.kvUsize("lint_warnings", v.lint_warnings);
    try ow.kvStrArr("topo_order", v.topo_order);
    try ow.kvStrArr("errors", v.errors);
    try json_util.EnvelopeBuilder.end(&jw);
    return out.written();
}

fn isDocSkipFile(name: []const u8) bool {
    const skip = [_][]const u8{ "README.md", "README.txt", "CHANGELOG.md", "NOTES.md" };
    for (skip) |s| {
        if (std.ascii.eqlIgnoreCase(name, s)) return true;
    }
    return false;
}

fn getStrArray(arena: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8) ![]const []const u8 {
    const v = obj.get(key) orelse return &.{};
    if (v != .array) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (v.array.items) |elem| {
        if (elem == .string) try out.append(arena, elem.string);
    }
    return out.toOwnedSlice(arena);
}

test "validatePlan sorts parents topologically and catches cycles & unresolved refs" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const files = [_]VirtualFile{
        .{ .name = "_project.md", .content = "---\nname: Billing v2\nteam: LEB\n---\n\nProject spec.\n" },
        .{ .name = "impl.md", .content = "---\ntitle: Implement\nparent: epic\nblocks: [LEB-10]\n---\n\nBody.\n" },
        .{ .name = "epic.md", .content = "---\ntitle: Epic\n---\n\nTop-level.\n" },
        .{ .name = "README.md", .content = "Human notes ignored." },
    };

    const v = try validatePlan(arena, &files);
    try std.testing.expect(v.valid);
    try std.testing.expectEqual(@as(usize, 2), v.topo_order.len);
    try std.testing.expectEqualStrings("epic", v.topo_order[0]);
    try std.testing.expectEqualStrings("impl", v.topo_order[1]);
    const vjson = try formatValidationJson(arena, v);
    try std.testing.expect(std.mem.startsWith(u8, vjson, "{\"schema_version\":2,\"ok\":true,\"valid\":true,"));
    try std.testing.expect(std.mem.find(u8, vjson, "\"topo_order\":[\"epic\",\"impl\"]") != null);

    // Cycle detection
    const cyclic = [_]VirtualFile{
        .{ .name = "_project.md", .content = "---\nname: Bad\nteam: LEB\n---\n" },
        .{ .name = "a.md", .content = "---\ntitle: A\nparent: b\n---\n" },
        .{ .name = "b.md", .content = "---\ntitle: B\nparent: a\n---\n" },
    };
    const v2 = try validatePlan(arena, &cyclic);
    try std.testing.expect(!v2.valid);
    try std.testing.expect(v2.errors.len > 0);
}
