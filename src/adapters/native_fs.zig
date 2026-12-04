const std = @import("std");
const core = @import("lebop_core");

pub const ResolvedAuth = struct {
    token: []const u8,
    workspace: ?[]const u8,
    api_url: []const u8,
};

/// Resolve Linear auth token + workspace slug following lebop's precedence:
/// 1. `~/.lebop/auth.json` (or `$LEBOP_HOME/auth.json`) schema v2 using explicit `--workspace` > `LEBOP_WORKSPACE` > `auth.default` > single entry
/// 2. Env fallback (`LINEAR_API_KEY` / `LEBOP_SANDBOX_TOKEN`) when no auth.json entry matched (great for CI/sandbox smoke!)
pub fn resolveAuth(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    workspace_override: ?[]const u8,
) !ResolvedAuth {
    const api_url = try resolveApiUrl(arena, env);
    const requested_ws = workspace_override orelse env.get("LEBOP_WORKSPACE");

    if (try loadFromAuthJson(arena, io, env, requested_ws)) |found| {
        return .{
            .token = found.token,
            .workspace = found.workspace,
            .api_url = api_url,
        };
    }

    // Env token fallback (matches CI & local sandbox workflows without mutating ~/.lebop).
    if (env.get("LINEAR_API_KEY") orelse env.get("LEBOP_SANDBOX_TOKEN")) |tok| {
        const trimmed = std.mem.trim(u8, tok, " \t\r\n");
        if (trimmed.len > 0) {
            return .{
                .token = try arena.dupe(u8, trimmed),
                .workspace = if (requested_ws) |w| try arena.dupe(u8, w) else env.get("LEBOP_LIVE_WORKSPACE"),
                .api_url = api_url,
            };
        }
    }

    return .{
        .token = "",
        .workspace = requested_ws,
        .api_url = api_url,
    };
}

fn resolveApiUrl(arena: std.mem.Allocator, env: *const std.process.Environ.Map) ![]const u8 {
    const raw = env.get("LEBOP_API_URL") orelse return core.version.DEFAULT_LINEAR_API_URL;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return core.version.DEFAULT_LINEAR_API_URL;

    const allow = env.get("LEBOP_ALLOW_CUSTOM_API_URL") orelse "";
    try validateCustomApiUrl(trimmed, std.mem.eql(u8, allow, "1"));
    return arena.dupe(u8, trimmed);
}

pub fn validateCustomApiUrl(url: []const u8, allow_non_local: bool) !void {
    const uri = std.Uri.parse(url) catch return error.InvalidApiUrl;
    if (!(std.ascii.eqlIgnoreCase(uri.scheme, "https") or std.ascii.eqlIgnoreCase(uri.scheme, "http"))) {
        return error.InvalidApiUrl;
    }
    const host_comp = uri.host orelse return error.InvalidApiUrl;
    const host = switch (host_comp) {
        .raw, .percent_encoded => |s| s,
    };
    const is_local = std.ascii.eqlIgnoreCase(host, "localhost") or
        std.mem.eql(u8, host, "127.0.0.1") or
        std.mem.eql(u8, host, "::1") or
        std.mem.eql(u8, host, "[::1]");
    if (!is_local and !allow_non_local) {
        return error.CustomApiUrlNotAllowed;
    }
}

fn loadFromAuthJson(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    requested_ws: ?[]const u8,
) !?struct { token: []const u8, workspace: ?[]const u8 } {
    const lebop_home = if (env.get("LEBOP_HOME")) |h|
        h
    else if (env.get("HOME")) |home|
        try std.fmt.allocPrint(arena, "{s}/.lebop", .{home})
    else
        return null;

    const auth_path = try std.fmt.allocPrint(arena, "{s}/auth.json", .{lebop_home});
    const raw = std.Io.Dir.cwd().readFileAlloc(io, auth_path, arena, .limited(1024 * 1024)) catch return null;

    const parsed = std.json.parseFromSlice(std.json.Value, arena, raw, .{}) catch return null;
    if (parsed.value != .object) return null;
    const root = parsed.value.object;

    // v2 multi-workspace schema
    if (root.get("workspaces")) |ws_val| {
        if (ws_val != .object) return null;
        const workspaces = ws_val.object;
        const default_ws = getStr(root, "default");
        const target_slug: ?[]const u8 = requested_ws orelse default_ws orelse blk: {
            if (workspaces.count() == 1) {
                var it = workspaces.iterator();
                if (it.next()) |e| break :blk e.key_ptr.*;
            }
            break :blk null;
        };
        if (target_slug) |slug| {
            if (workspaces.get(slug)) |entry| {
                if (entry == .object) {
                    if (getStr(entry.object, "token")) |tok| {
                        return .{
                            .token = try arena.dupe(u8, tok),
                            .workspace = try arena.dupe(u8, slug),
                        };
                    }
                }
            }
        }
        return null;
    }

    // Legacy v1 single-workspace fallback
    if (getStr(root, "token")) |tok| {
        return .{ .token = try arena.dupe(u8, tok), .workspace = requested_ws };
    }
    return null;
}

pub fn resolveLebopHome(arena: std.mem.Allocator, env: *const std.process.Environ.Map) !?[]const u8 {
    if (env.get("LEBOP_HOME")) |h| {
        if (h.len > 0) return try arena.dupe(u8, h);
    }
    if (env.get("HOME")) |home| {
        if (home.len > 0) return try std.fmt.allocPrint(arena, "{s}/.lebop", .{home});
    }
    return null;
}

/// Inspect local auth configuration without ever printing secret token values.
pub fn inspectAuthStatusJson(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    workspace_override: ?[]const u8,
) ![]u8 {
    const resolved = resolveAuth(arena, io, env, workspace_override) catch ResolvedAuth{
        .token = "",
        .workspace = workspace_override,
        .api_url = core.version.DEFAULT_LINEAR_API_URL,
    };
    const source: []const u8 = if (resolved.token.len == 0)
        "none"
    else if (try loadFromAuthJson(arena, io, env, workspace_override orelse env.get("LEBOP_WORKSPACE")) != null)
        "auth.json"
    else
        "env";

    var ws_names: std.ArrayList([]const u8) = .empty;
    var default_ws: ?[]const u8 = null;
    if (try resolveLebopHome(arena, env)) |lh| {
        const auth_path = try std.fmt.allocPrint(arena, "{s}/auth.json", .{lh});
        if (std.Io.Dir.cwd().readFileAlloc(io, auth_path, arena, .limited(1024 * 1024))) |raw| {
            if (std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{})) |val| {
                if (val == .object) {
                    default_ws = getStr(val.object, "default");
                    if (val.object.get("workspaces")) |wv| {
                        if (wv == .object) {
                            var it = wv.object.iterator();
                            while (it.next()) |e| try ws_names.append(arena, e.key_ptr.*);
                        }
                    }
                }
            } else |_| {}
        } else |_| {}
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("schema_version");
    try jw.write(core.version.SCHEMA_VERSION);
    try jw.objectField("authenticated");
    try jw.write(resolved.token.len > 0);
    try jw.objectField("source");
    try jw.write(source);
    try jw.objectField("workspace");
    if (resolved.workspace) |w| try jw.write(w) else try jw.write(null);
    try jw.objectField("default_workspace");
    if (default_ws) |d| try jw.write(d) else try jw.write(null);
    try jw.objectField("api_url");
    try jw.write(resolved.api_url);
    try jw.objectField("workspaces");
    try jw.beginArray();
    for (ws_names.items) |w| try jw.write(w);
    try jw.endArray();
    try jw.endObject();
    return out.toOwnedSlice();
}

/// Surgically patch default_team in `~/.lebop/config.yaml` while preserving comments and formatting.
pub fn patchConfigDefaultTeam(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    workspace_slug: []const u8,
    team_key: []const u8,
) ![]const u8 {
    const lh = (try resolveLebopHome(arena, env)) orelse return error.NoLebopHome;
    const cfg_path = try std.fmt.allocPrint(arena, "{s}/config.yaml", .{lh});
    const existing = std.Io.Dir.cwd().readFileAlloc(io, cfg_path, arena, .limited(2 * 1024 * 1024)) catch "";
    const patched = try core.yaml.patchWorkspaceDefaultTeam(arena, existing, workspace_slug, team_key);
    try writeFileAtomic(io, cfg_path, patched);
    return cfg_path;
}

/// Read all `.md` files in `dir_path` into `VirtualFile[]` for pure Sans-IO `plan.validate`.
pub fn readPlanDir(arena: std.mem.Allocator, io: std.Io, dir_path: []const u8) ![]core.plan.VirtualFile {
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var files: std.ArrayList(core.plan.VirtualFile) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.ascii.endsWithIgnoreCase(entry.name, ".md")) continue;
        const name_copy = try arena.dupe(u8, entry.name);
        const content = try dir.readFileAlloc(io, entry.name, arena, .limited(2 * 1024 * 1024));
        try files.append(arena, .{ .name = name_copy, .content = content });
    }
    return files.toOwnedSlice(arena);
}

fn cacheIssuesRoot(arena: std.mem.Allocator, env: *const std.process.Environ.Map, workspace: ?[]const u8) !?[]const u8 {
    const lh = (try resolveLebopHome(arena, env)) orelse return null;
    const ws = sanitizePathSeg(workspace orelse "default");
    return try std.fmt.allocPrint(arena, "{s}/cache/{s}/issues", .{ lh, ws });
}

fn sanitizePathSeg(s: []const u8) []const u8 {
    if (s.len == 0 or s.len > 128) return "default";
    for (s) |ch| {
        const ok = std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_';
        if (!ok) return "default";
    }
    return s;
}

/// Persist issues returned by `pull.issues` into `~/.lebop/cache/<ws>/issues/<ID>/`.
pub fn writePullCache(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    workspace: ?[]const u8,
    payload_json: []const u8,
) !usize {
    const root = (try cacheIssuesRoot(arena, env, workspace)) orelse return 0;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, payload_json, .{}) catch return 0;
    if (parsed != .object) return 0;
    const issues_v = parsed.object.get("issues") orelse return 0;
    if (issues_v != .array) return 0;

    var written: usize = 0;
    for (issues_v.array.items) |iss| {
        if (iss != .object) continue;
        const meta = iss.object.get("metadata") orelse continue;
        if (meta != .object) continue;
        const ident = getStr(meta.object, "identifier") orelse continue;
        if (!core.graphql.isSafeIssueIdentifier(ident)) continue;

        const issue_dir = try std.fmt.allocPrint(arena, "{s}/{s}", .{ root, ident });
        var meta_out: std.Io.Writer.Allocating = .init(arena);
        try std.json.Stringify.value(meta, .{ .whitespace = .indent_2 }, &meta_out.writer);
        try writeFileAtomic(io, try std.fmt.allocPrint(arena, "{s}/metadata.json", .{issue_dir}), meta_out.written());

        const desc = getStr(iss.object, "description") orelse "";
        try writeFileAtomic(io, try std.fmt.allocPrint(arena, "{s}/description.md", .{issue_dir}), desc);

        if (iss.object.get("comments")) |cv| {
            var c_out: std.Io.Writer.Allocating = .init(arena);
            try std.json.Stringify.value(cv, .{ .whitespace = .indent_2 }, &c_out.writer);
            try writeFileAtomic(io, try std.fmt.allocPrint(arena, "{s}/comments.json", .{issue_dir}), c_out.written());
        }
        written += 1;
    }
    return written;
}

/// Scan `~/.lebop/cache/<ws>/issues/*/metadata.json` and detect local `description.md` edits via SHA-256.
pub fn scanCacheSnapshotsJson(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    workspace: ?[]const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginArray();

    const root = (try cacheIssuesRoot(arena, env, workspace)) orelse {
        try jw.endArray();
        return out.toOwnedSlice();
    };
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch {
        try jw.endArray();
        return out.toOwnedSlice();
    };
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        if (!core.graphql.isSafeIssueIdentifier(entry.name)) continue;

        const meta_rel = try std.fmt.allocPrint(arena, "{s}/metadata.json", .{entry.name});
        const meta_raw = dir.readFileAlloc(io, meta_rel, arena, .limited(512 * 1024)) catch continue;
        const meta_val = std.json.parseFromSliceLeaky(std.json.Value, arena, meta_raw, .{}) catch continue;
        if (meta_val != .object) continue;

        const srv = meta_val.object.get("_server") orelse continue;
        if (srv != .object) continue;
        const updated_at = getStr(srv.object, "updated_at") orelse "";
        const expected_hash = getStr(srv.object, "description_hash") orelse "";

        var local_modified = false;
        const desc_rel = try std.fmt.allocPrint(arena, "{s}/description.md", .{entry.name});
        if (dir.readFileAlloc(io, desc_rel, arena, .limited(4 * 1024 * 1024))) |desc_bytes| {
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(desc_bytes, &digest, .{});
            const hex = std.fmt.bytesToHex(digest, .lower);
            if (expected_hash.len > 0 and !std.mem.eql(u8, &hex, expected_hash)) {
                local_modified = true;
            }
        } else |_| {}

        try jw.beginObject();
        try jw.objectField("identifier");
        try jw.write(entry.name);
        try jw.objectField("updated_at");
        try jw.write(updated_at);
        try jw.objectField("local_modified");
        try jw.write(local_modified);
        try jw.endObject();
    }
    try jw.endArray();
    return out.toOwnedSlice();
}

pub fn readCachedDescription(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    workspace: ?[]const u8,
    identifier: []const u8,
) !?[]u8 {
    if (!core.graphql.isSafeIssueIdentifier(identifier)) return null;
    const root = (try cacheIssuesRoot(arena, env, workspace)) orelse return null;
    const p = try std.fmt.allocPrint(arena, "{s}/{s}/description.md", .{ root, identifier });
    return std.Io.Dir.cwd().readFileAlloc(io, p, arena, .limited(4 * 1024 * 1024)) catch null;
}

pub fn readCachedProjectContent(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    workspace: ?[]const u8,
    project_id: []const u8,
) !?[]u8 {
    const lh = (try resolveLebopHome(arena, env)) orelse return null;
    const ws = sanitizePathSeg(workspace orelse "default");
    const safe_pid = sanitizePathSeg(project_id);
    const p = try std.fmt.allocPrint(arena, "{s}/cache/{s}/projects/{s}/content.md", .{ lh, ws, safe_pid });
    return std.Io.Dir.cwd().readFileAlloc(io, p, arena, .limited(4 * 1024 * 1024)) catch null;
}

pub fn writePullProjectCache(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    workspace: ?[]const u8,
    payload_json: []const u8,
) !usize {
    const lh = (try resolveLebopHome(arena, env)) orelse return 0;
    const ws = sanitizePathSeg(workspace orelse "default");
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, payload_json, .{}) catch return 0;
    if (parsed != .object) return 0;
    var written: usize = 0;
    if (parsed.object.get("project")) |pv| {
        if (pv == .object) {
            if (getStr(pv.object, "id")) |pid| {
                const safe_pid = sanitizePathSeg(pid);
                const pdir = try std.fmt.allocPrint(arena, "{s}/cache/{s}/projects/{s}", .{ lh, ws, safe_pid });
                const content = getStr(pv.object, "content") orelse getStr(pv.object, "description") orelse "";
                try writeFileAtomic(io, try std.fmt.allocPrint(arena, "{s}/content.md", .{pdir}), content);
                written += 1;
            }
        }
    }
    if (parsed.object.get("issues")) |iv| {
        if (iv == .array) {
            const root = try std.fmt.allocPrint(arena, "{s}/cache/{s}/issues", .{ lh, ws });
            for (iv.array.items) |iss| {
                if (iss != .object) continue;
                const ident = getStr(iss.object, "identifier") orelse continue;
                if (!core.graphql.isSafeIssueIdentifier(ident)) continue;
                const idir = try std.fmt.allocPrint(arena, "{s}/{s}", .{ root, ident });
                const desc = getStr(iss.object, "description") orelse "";
                try writeFileAtomic(io, try std.fmt.allocPrint(arena, "{s}/description.md", .{idir}), desc);
                var digest: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(desc, &digest, .{});
                const hex = std.fmt.bytesToHex(digest, .lower);
                const updated_at = getStr(iss.object, "updatedAt") orelse "";
                const meta_json = try std.fmt.allocPrint(arena, "{{\"identifier\":\"{s}\",\"_server\":{{\"updated_at\":\"{s}\",\"description_hash\":\"{s}\"}}}}\n", .{ ident, updated_at, &hex });
                try writeFileAtomic(io, try std.fmt.allocPrint(arena, "{s}/metadata.json", .{idir}), meta_json);
                written += 1;
            }
        }
    }
    return written;
}

pub fn listCacheMarkdownPaths(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    workspace: ?[]const u8,
) ![][]const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    const root = (try cacheIssuesRoot(arena, env, workspace)) orelse return paths.toOwnedSlice(arena);
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return paths.toOwnedSlice(arena);
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        if (!core.graphql.isSafeIssueIdentifier(entry.name)) continue;
        try paths.append(arena, try std.fmt.allocPrint(arena, "{s}/{s}/description.md", .{ root, entry.name }));
    }
    return paths.toOwnedSlice(arena);
}

pub fn deleteCleanCacheEntries(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    workspace: ?[]const u8,
    dry_run: bool,
) ![][]const u8 {
    var pruned: std.ArrayList([]const u8) = .empty;
    const root = (try cacheIssuesRoot(arena, env, workspace)) orelse return pruned.toOwnedSlice(arena);
    const snap_json = try scanCacheSnapshotsJson(arena, io, env, workspace);
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, snap_json, .{}) catch return pruned.toOwnedSlice(arena);
    if (parsed != .array) return pruned.toOwnedSlice(arena);
    for (parsed.array.items) |item| {
        if (item != .object) continue;
        const mod = if (item.object.get("local_modified")) |v| (v == .bool and v.bool) else false;
        if (mod) continue; // Never delete dirty user edits!
        const ident = getStr(item.object, "identifier") orelse continue;
        if (!core.graphql.isSafeIssueIdentifier(ident)) continue;
        try pruned.append(arena, ident);
        if (!dry_run) {
            const p = try std.fmt.allocPrint(arena, "{s}/{s}", .{ root, ident });
            std.Io.Dir.cwd().deleteTree(io, p) catch {};
        }
    }
    return pruned.toOwnedSlice(arena);
}

pub fn replaceMarkdownBodyPreservingFrontmatter(arena: std.mem.Allocator, existing: []const u8, new_body: []const u8) ![]u8 {
    if (!std.mem.startsWith(u8, existing, "---\n") and !std.mem.startsWith(u8, existing, "---\r\n")) {
        return arena.dupe(u8, new_body);
    }
    const after_open: usize = if (std.mem.startsWith(u8, existing, "---\r\n")) 5 else 4;
    const close_rel = std.mem.find(u8, existing[after_open..], "\n---") orelse return arena.dupe(u8, new_body);
    var header_end = after_open + close_rel + 4;
    while (header_end < existing.len and (existing[header_end] == '\r' or existing[header_end] == '\n')) : (header_end += 1) {}
    return std.fmt.allocPrint(arena, "{s}\n{s}", .{ existing[0..header_end], new_body });
}

pub fn savePublishReview(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    review_id: []const u8,
    review_json: []const u8,
) !void {
    const lh = (try resolveLebopHome(arena, env)) orelse return;
    const safe_id = sanitizePathSeg(review_id);
    const path = try std.fmt.allocPrint(arena, "{s}/publish-reviews/{s}.json", .{ lh, safe_id });
    try writeFileAtomic(io, path, review_json);
}

pub fn loadPublishReviewChangesJson(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    review_id: []const u8,
) !?[]u8 {
    const lh = (try resolveLebopHome(arena, env)) orelse return null;
    const safe_id = sanitizePathSeg(review_id);
    const path = try std.fmt.allocPrint(arena, "{s}/publish-reviews/{s}.json", .{ lh, safe_id });
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(4 * 1024 * 1024)) catch return null;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch return null;
    if (parsed != .object) return null;
    const changes = parsed.object.get("changes") orelse return null;
    var out: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(changes, .{}, &out.writer);
    return try out.toOwnedSlice();
}

/// Persist or update a workspace PAT token in `~/.lebop/auth.json` (schema v2) with atomic 0600 permissions.
pub fn saveAuthWorkspaceToken(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    workspace_slug: []const u8,
    token: []const u8,
    make_default: bool,
) ![]const u8 {
    const lh = (try resolveLebopHome(arena, env)) orelse return error.NoLebopHome;
    const auth_path = try std.fmt.allocPrint(arena, "{s}/auth.json", .{lh});

    var existing_default: ?[]const u8 = null;
    var entries = std.StringHashMapUnmanaged([]const u8){};

    if (std.Io.Dir.cwd().readFileAlloc(io, auth_path, arena, .limited(1024 * 1024))) |raw| {
        if (std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{})) |val| {
            if (val == .object) {
                existing_default = getStr(val.object, "default");
                if (val.object.get("workspaces")) |wv| {
                    if (wv == .object) {
                        var it = wv.object.iterator();
                        while (it.next()) |e| {
                            if (e.value_ptr.* == .object) {
                                if (getStr(e.value_ptr.object, "token")) |t| {
                                    try entries.put(arena, e.key_ptr.*, t);
                                }
                            }
                        }
                    }
                }
            }
        } else |_| {}
    } else |_| {}

    try entries.put(arena, workspace_slug, token);
    const chosen_default = if (make_default or existing_default == null) workspace_slug else existing_default.?;

    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    try jw.beginObject();
    try jw.objectField("version");
    try jw.write(@as(u8, 2));
    try jw.objectField("default");
    try jw.write(chosen_default);
    try jw.objectField("workspaces");
    try jw.beginObject();
    var it = entries.iterator();
    while (it.next()) |e| {
        try jw.objectField(e.key_ptr.*);
        try jw.beginObject();
        try jw.objectField("token");
        try jw.write(e.value_ptr.*);
        try jw.endObject();
    }
    try jw.endObject();
    try jw.endObject();
    try out.writer.writeByte('\n');

    try writeFileAtomicMode(io, auth_path, out.written(), true);
    return auth_path;
}

/// Switch the default workspace in `~/.lebop/auth.json` without modifying stored tokens.
pub fn switchAuthDefaultWorkspace(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    workspace_slug: []const u8,
) ![]const u8 {
    const lh = (try resolveLebopHome(arena, env)) orelse return error.NoLebopHome;
    const auth_path = try std.fmt.allocPrint(arena, "{s}/auth.json", .{lh});
    const raw = std.Io.Dir.cwd().readFileAlloc(io, auth_path, arena, .limited(1024 * 1024)) catch return error.AuthFileNotFound;
    const val = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch return error.InvalidAuthFile;
    if (val != .object) return error.InvalidAuthFile;
    const wv = val.object.get("workspaces") orelse return error.WorkspaceNotFound;
    if (wv != .object or wv.object.get(workspace_slug) == null) return error.WorkspaceNotFound;

    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    try jw.beginObject();
    try jw.objectField("version");
    try jw.write(@as(u8, 2));
    try jw.objectField("default");
    try jw.write(workspace_slug);
    try jw.objectField("workspaces");
    try jw.write(wv);
    try jw.endObject();
    try out.writer.writeByte('\n');

    try writeFileAtomicMode(io, auth_path, out.written(), true);
    return auth_path;
}

/// Surgically insert or update `linear_id: <ID>` inside a markdown plan file's YAML frontmatter.
pub fn upsertFrontmatterLinearId(
    arena: std.mem.Allocator,
    io: std.Io,
    file_path: []const u8,
    linear_id: []const u8,
) !void {
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, file_path, arena, .limited(2 * 1024 * 1024));
    const patched = try patchFrontmatterLinearIdAlloc(arena, raw, linear_id);
    try writeFileAtomic(io, file_path, patched);
}

pub fn patchFrontmatterLinearIdAlloc(arena: std.mem.Allocator, content: []const u8, linear_id: []const u8) ![]u8 {
    if (!std.mem.startsWith(u8, content, "---\n") and !std.mem.startsWith(u8, content, "---\r\n")) {
        return std.fmt.allocPrint(arena, "---\nlinear_id: {s}\n---\n{s}", .{ linear_id, content });
    }
    const after_open = if (std.mem.startsWith(u8, content, "---\r\n")) @as(usize, 5) else @as(usize, 4);
    const close_rel = std.mem.find(u8, content[after_open..], "\n---") orelse return arena.dupe(u8, content);
    const fm_slice = content[after_open .. after_open + close_rel];
    const rest = content[after_open + close_rel ..]; // starts with "\n---..."

    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll("---\n");
    var replaced = false;
    var lines = std.mem.splitScalar(u8, fm_slice, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.writer.writeByte('\n');
        first = false;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "linear_id:")) {
            try out.writer.print("linear_id: {s}", .{linear_id});
            replaced = true;
        } else {
            try out.writer.writeAll(line);
        }
    }
    if (!replaced) {
        if (fm_slice.len > 0) try out.writer.writeByte('\n');
        try out.writer.print("linear_id: {s}", .{linear_id});
    }
    try out.writer.writeAll(rest);
    return out.toOwnedSlice();
}

/// Write a file atomically via Zig 0.17.1 `Dir.createFileAtomic` (for `--content-file`).
pub fn writeFileAtomic(io: std.Io, path: []const u8, data: []const u8) !void {
    return writeFileAtomicMode(io, path, data, false);
}

pub fn writeFileAtomicMode(io: std.Io, path: []const u8, data: []const u8, mode_0600: bool) !void {
    const dir = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |parent| {
        if (parent.len > 0) {
            dir.createDirPath(io, parent) catch {};
        }
    }
    const perms: std.Io.File.Permissions = if (mode_0600 and @import("builtin").os.tag != .windows)
        .fromMode(0o600)
    else
        .default_file;
    var atomic = try dir.createFileAtomic(io, path, .{ .replace = true, .permissions = perms });
    defer atomic.deinit(io);
    var buf: [4096]u8 = undefined;
    var w = atomic.file.writerStreaming(io, &buf);
    try w.interface.writeAll(data);
    try w.interface.flush();
    try atomic.replace(io);
}

fn getStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

test "validateCustomApiUrl enforces strict hostname parsing (no substring bypass)" {
    try validateCustomApiUrl("http://localhost:8787/graphql", false);
    try validateCustomApiUrl("http://127.0.0.1:4000/graphql", false);
    try validateCustomApiUrl("http://[::1]:4000/graphql", false);
    try std.testing.expectError(error.CustomApiUrlNotAllowed, validateCustomApiUrl("https://evil.com/?q=://localhost", false));
    try std.testing.expectError(error.CustomApiUrlNotAllowed, validateCustomApiUrl("https://localhost.evil.com/graphql", false));
    try std.testing.expectError(error.InvalidApiUrl, validateCustomApiUrl("file:///etc/passwd", true));
    try validateCustomApiUrl("https://custom.example.com/graphql", true);
}

test "patchFrontmatterLinearIdAlloc inserts and updates linear_id preserving body" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const doc1 = "---\ntitle: Epic\n# keep comment\n---\n\nBody text.\n";
    const p1 = try patchFrontmatterLinearIdAlloc(arena, doc1, "LEB-42");
    try std.testing.expect(std.mem.find(u8, p1, "linear_id: LEB-42\n---") != null);
    try std.testing.expect(std.mem.find(u8, p1, "# keep comment") != null);
    try std.testing.expect(std.mem.endsWith(u8, p1, "\n\nBody text.\n"));

    const p2 = try patchFrontmatterLinearIdAlloc(arena, p1, "LEB-99");
    try std.testing.expect(std.mem.find(u8, p2, "linear_id: LEB-99") != null);
    try std.testing.expect(std.mem.find(u8, p2, "LEB-42") == null);
}
