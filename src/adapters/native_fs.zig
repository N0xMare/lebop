const std = @import("std");
const core = @import("lebop_core");

pub const ResolvedAuth = struct {
    token: []const u8,
    workspace: ?[]const u8,
    api_url: []const u8,
};

pub const CacheSnapshot = struct {
    identifier: []const u8,
    updated_at: []const u8,
    local_modified: bool,
};

const AuthMatch = struct {
    token: []const u8,
    workspace: ?[]const u8,
};

pub const ExplicitOpts = struct {
    /// Explicit lebop home directory (equivalent to `LEBOP_HOME`; takes priority over `home_dir`).
    lebop_home: ?[]const u8 = null,
    /// User home directory (equivalent to `HOME`; resolves to `<home_dir>/.lebop` when `lebop_home` is null).
    home_dir: ?[]const u8 = null,
    /// Fallback API token (equivalent to `LINEAR_API_KEY` / `LEBOP_SANDBOX_TOKEN`).
    env_api_key: ?[]const u8 = null,
    /// Default workspace slug override (equivalent to `LEBOP_WORKSPACE`).
    env_workspace: ?[]const u8 = null,
    /// Fallback workspace slug when using `env_api_key` (equivalent to `LEBOP_LIVE_WORKSPACE`).
    env_live_workspace: ?[]const u8 = null,
    /// Custom GraphQL API URL override (equivalent to `LEBOP_API_URL`).
    env_api_url: ?[]const u8 = null,
    /// Allow non-localhost custom API URLs (equivalent to `LEBOP_ALLOW_CUSTOM_API_URL=1`).
    allow_custom_api_url: bool = false,
    /// Explicit config file path override (defaults to `<lebop_home>/config.yaml`).
    env_config_path: ?[]const u8 = null,
    /// Explicit cache root override (defaults to `<lebop_home>/cache`).
    env_cache_dir: ?[]const u8 = null,
};

/// Decoupled native filesystem & environment store.
///
/// Embedders can initialize a `Store` explicitly via `initExplicit` without touching process
/// `cwd()` or constructing a `std.process.Environ.Map`; CLI/MCP binaries can use `fromEnviron`.
pub const Store = struct {
    io: std.Io,
    cwd: std.Io.Dir,
    lebop_home: ?[]const u8 = null,
    home_dir: ?[]const u8 = null,
    env_api_key: ?[]const u8 = null,
    env_workspace: ?[]const u8 = null,
    env_live_workspace: ?[]const u8 = null,
    env_api_url: ?[]const u8 = null,
    allow_custom_api_url: bool = false,
    env_config_path: ?[]const u8 = null,
    env_cache_dir: ?[]const u8 = null,

    pub fn fromEnviron(io: std.Io, env: *const std.process.Environ.Map) Store {
        const allow_raw = env.get("LEBOP_ALLOW_CUSTOM_API_URL") orelse "";
        return .{
            .io = io,
            .cwd = std.Io.Dir.cwd(),
            .lebop_home = env.get("LEBOP_HOME"),
            .home_dir = env.get("HOME"),
            .env_api_key = env.get("LINEAR_API_KEY") orelse env.get("LEBOP_SANDBOX_TOKEN"),
            .env_workspace = env.get("LEBOP_WORKSPACE"),
            .env_live_workspace = env.get("LEBOP_LIVE_WORKSPACE"),
            .env_api_url = env.get("LEBOP_API_URL"),
            .allow_custom_api_url = std.mem.eql(u8, allow_raw, "1"),
            .env_config_path = env.get("LEBOP_CONFIG_PATH"),
            .env_cache_dir = env.get("LEBOP_CACHE_DIR"),
        };
    }

    pub fn initExplicit(io: std.Io, base_dir: std.Io.Dir, opts: ExplicitOpts) Store {
        return .{
            .io = io,
            .cwd = base_dir,
            .lebop_home = opts.lebop_home,
            .home_dir = opts.home_dir,
            .env_api_key = opts.env_api_key,
            .env_workspace = opts.env_workspace,
            .env_live_workspace = opts.env_live_workspace,
            .env_api_url = opts.env_api_url,
            .allow_custom_api_url = opts.allow_custom_api_url,
            .env_config_path = opts.env_config_path,
            .env_cache_dir = opts.env_cache_dir,
        };
    }

    pub fn resolveLebopHome(self: Store, arena: std.mem.Allocator) !?[]const u8 {
        if (self.lebop_home) |h| {
            if (h.len > 0) return try arena.dupe(u8, h);
        }
        if (self.home_dir) |home| {
            if (home.len > 0) return try core.json_util.concatSlices(arena, &.{ home, "/.lebop" });
        }
        return null;
    }

    pub fn resolveConfigPath(self: Store, arena: std.mem.Allocator) !?[]const u8 {
        if (self.env_config_path) |p| {
            if (p.len > 0) return try arena.dupe(u8, p);
        }
        const lh = (try self.resolveLebopHome(arena)) orelse return null;
        return try core.json_util.concatSlices(arena, &.{ lh, "/config.yaml" });
    }

    fn cacheBaseDir(self: Store, arena: std.mem.Allocator) !?[]const u8 {
        if (self.env_cache_dir) |d| {
            if (d.len > 0) return try arena.dupe(u8, d);
        }
        const lh = (try self.resolveLebopHome(arena)) orelse return null;
        return try core.json_util.concatSlices(arena, &.{ lh, "/cache" });
    }

    fn cacheIssuesRoot(self: Store, arena: std.mem.Allocator, workspace: ?[]const u8) !?[]const u8 {
        const base = (try self.cacheBaseDir(arena)) orelse return null;
        const ws = sanitizePathSeg(workspace orelse "default");
        return try core.json_util.concatSlices(arena, &.{ base, "/", ws, "/issues" });
    }

    fn cacheProjectsRoot(self: Store, arena: std.mem.Allocator, workspace: ?[]const u8) !?[]const u8 {
        const base = (try self.cacheBaseDir(arena)) orelse return null;
        const ws = sanitizePathSeg(workspace orelse "default");
        return try core.json_util.concatSlices(arena, &.{ base, "/", ws, "/projects" });
    }

    pub fn resolveApiUrl(self: Store, arena: std.mem.Allocator) ![]const u8 {
        const raw = self.env_api_url orelse return core.version.DEFAULT_LINEAR_API_URL;
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) return core.version.DEFAULT_LINEAR_API_URL;
        try validateCustomApiUrl(trimmed, self.allow_custom_api_url);
        return arena.dupe(u8, trimmed);
    }

    fn resolveEnvFallbackAuth(
        self: Store,
        arena: std.mem.Allocator,
        requested_ws: ?[]const u8,
    ) !?AuthMatch {
        if (self.env_api_key) |tok| {
            const trimmed = std.mem.trim(u8, tok, " \t\r\n");
            if (trimmed.len > 0) {
                return .{
                    .token = try arena.dupe(u8, trimmed),
                    .workspace = if (requested_ws) |w|
                        try arena.dupe(u8, w)
                    else if (self.env_live_workspace) |lw|
                        try arena.dupe(u8, lw)
                    else
                        null,
                };
            }
        }
        return null;
    }

    fn readAuthJsonObject(self: Store, arena: std.mem.Allocator) !?std.json.ObjectMap {
        const lebop_home = (try self.resolveLebopHome(arena)) orelse return null;
        const auth_path = try core.json_util.concatSlices(arena, &.{ lebop_home, "/auth.json" });
        const raw = self.cwd.readFileAlloc(self.io, auth_path, arena, .limited(1024 * 1024)) catch return null;
        const val = core.json_util.parseValueLeaky(arena, raw) catch return null;
        return if (val == .object) val.object else null;
    }

    fn loadFromAuthJson(
        self: Store,
        arena: std.mem.Allocator,
        requested_ws: ?[]const u8,
    ) !?AuthMatch {
        const root = (try self.readAuthJsonObject(arena)) orelse return null;
        return matchAuthFromRoot(arena, root, requested_ws);
    }

    /// Resolve Linear auth token + workspace slug following lebop's precedence:
    /// 1. `~/.lebop/auth.json` (or `$LEBOP_HOME/auth.json`) schema v2 using explicit `--workspace` > `LEBOP_WORKSPACE` > `auth.default` > single entry
    /// 2. Env fallback (`LINEAR_API_KEY` / `LEBOP_SANDBOX_TOKEN`) when no auth.json entry matched (great for CI/sandbox smoke!)
    pub fn resolveAuth(
        self: Store,
        arena: std.mem.Allocator,
        workspace_override: ?[]const u8,
    ) !ResolvedAuth {
        const api_url = try self.resolveApiUrl(arena);
        const requested_ws = workspace_override orelse self.env_workspace;

        if (try self.loadFromAuthJson(arena, requested_ws)) |found| {
            return .{
                .token = found.token,
                .workspace = found.workspace,
                .api_url = api_url,
            };
        }

        if (try self.resolveEnvFallbackAuth(arena, requested_ws)) |found| {
            return .{
                .token = found.token,
                .workspace = found.workspace,
                .api_url = api_url,
            };
        }

        return .{
            .token = "",
            .workspace = requested_ws,
            .api_url = api_url,
        };
    }

    /// Inspect local auth configuration without ever printing secret token values.
    /// Reads and parses `auth.json` at most once.
    pub fn inspectAuthStatusJson(
        self: Store,
        arena: std.mem.Allocator,
        workspace_override: ?[]const u8,
    ) ![]u8 {
        const api_url = self.resolveApiUrl(arena) catch core.version.DEFAULT_LINEAR_API_URL;
        const requested_ws = workspace_override orelse self.env_workspace;

        var ws_names: std.ArrayList([]const u8) = .empty;
        var default_ws: ?[]const u8 = null;
        var matched_file: ?AuthMatch = null;

        if (try self.readAuthJsonObject(arena)) |root| {
            default_ws = core.json_util.getStr(root, "default");
            if (core.json_util.getObj(root, "workspaces")) |workspaces| {
                var it = workspaces.iterator();
                while (it.next()) |e| try ws_names.append(arena, e.key_ptr.*);
            }
            matched_file = try matchAuthFromRoot(arena, root, requested_ws);
        }

        var token: []const u8 = "";
        var workspace: ?[]const u8 = requested_ws;
        var source: []const u8 = "none";

        if (matched_file) |found| {
            token = found.token;
            workspace = found.workspace;
            if (found.token.len > 0) source = "auth.json";
        } else if (try self.resolveEnvFallbackAuth(arena, requested_ws)) |found| {
            token = found.token;
            workspace = found.workspace;
            source = "env";
        }

        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        var ow = core.json_util.ObjWriter.init(&jw);
        try jw.beginObject();
        try ow.kvUsize("schema_version", core.version.SCHEMA_VERSION);
        try ow.kvBool("authenticated", token.len > 0);
        try ow.kvStr("source", source);
        try ow.kvNullStr("workspace", workspace);
        try ow.kvNullStr("default_workspace", default_ws);
        try ow.kvStr("api_url", api_url);
        try ow.kvStrArr("workspaces", ws_names.items);
        try jw.endObject();
        return out.toOwnedSlice();
    }

    pub fn readConfig(self: Store, arena: std.mem.Allocator) !?[]u8 {
        const cfg_path = (try self.resolveConfigPath(arena)) orelse return null;
        return self.cwd.readFileAlloc(self.io, cfg_path, arena, .limited(2 * 1024 * 1024)) catch null;
    }

    pub fn writeConfig(self: Store, arena: std.mem.Allocator, content: []const u8) ![]const u8 {
        const cfg_path = (try self.resolveConfigPath(arena)) orelse return error.NoLebopHome;
        try self.writeFileAtomic(cfg_path, content);
        return cfg_path;
    }

    /// Surgically patch default_team in `config.yaml` while preserving comments and formatting.
    pub fn patchConfigDefaultTeam(
        self: Store,
        arena: std.mem.Allocator,
        workspace_slug: []const u8,
        team_key: []const u8,
    ) ![]const u8 {
        const cfg_path = (try self.resolveConfigPath(arena)) orelse return error.NoLebopHome;
        const existing = self.cwd.readFileAlloc(self.io, cfg_path, arena, .limited(2 * 1024 * 1024)) catch "";
        const patched = try core.yaml.patchWorkspaceDefaultTeam(arena, existing, workspace_slug, team_key);
        try self.writeFileAtomic(cfg_path, patched);
        return cfg_path;
    }

    /// Read all `.md` files in `dir_path` into `VirtualFile[]` for pure Sans-IO `plan.validate`.
    pub fn readPlanDir(self: Store, arena: std.mem.Allocator, dir_path: []const u8) ![]core.plan.VirtualFile {
        var dir = try self.cwd.openDir(self.io, dir_path, .{ .iterate = true });
        defer dir.close(self.io);
        var files: std.ArrayList(core.plan.VirtualFile) = .empty;
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .file) continue;
            if (!std.ascii.endsWithIgnoreCase(entry.name, ".md")) continue;
            const name_copy = try arena.dupe(u8, entry.name);
            const content = try dir.readFileAlloc(self.io, entry.name, arena, .limited(2 * 1024 * 1024));
            try files.append(arena, .{ .name = name_copy, .content = content });
        }
        return files.toOwnedSlice(arena);
    }

    /// Persist issues returned by `pull.issues` into `<cache>/<ws>/issues/<ID>/`.
    /// Creates the shared issues root once before the loop and records `(size, mtime_ns)` for
    /// `description.md` in `_server` to enable O(1) `stat`-based clean checks in `scanCacheSnapshots`.
    pub fn writePullCache(
        self: Store,
        arena: std.mem.Allocator,
        workspace: ?[]const u8,
        payload_json: []const u8,
    ) !usize {
        const root = (try self.cacheIssuesRoot(arena, workspace)) orelse return 0;
        const parsed = core.json_util.parseValueLeaky(arena, payload_json) catch return 0;
        if (parsed != .object) return 0;
        const issues = core.json_util.getArr(parsed.object, "issues") orelse return 0;
        if (issues.len == 0) return 0;

        var root_dir = try self.cwd.createDirPathOpen(self.io, root, .{});
        defer root_dir.close(self.io);

        var written: usize = 0;
        for (issues) |iss| {
            if (iss != .object) continue;
            const meta = iss.object.get("metadata") orelse continue;
            if (meta != .object) continue;
            const ident = core.json_util.getStr(meta.object, "identifier") orelse continue;
            if (!core.graphql.isSafeIssueIdentifier(ident)) continue;

            var issue_dir = try root_dir.createDirPathOpen(self.io, ident, .{});
            defer issue_dir.close(self.io);

            const desc = core.json_util.getStr(iss.object, "description") orelse "";
            try writeFileAtomicInDir(self.io, issue_dir, "description.md", desc, false, false);

            var meta_to_write = meta;
            if (issue_dir.statFile(self.io, "description.md", .{})) |st| {
                if (core.json_util.getObj(meta.object, "_server")) |srv_orig| {
                    if (core.json_util.getStr(srv_orig, "description_hash")) |h| {
                        if (h.len > 0) {
                            var srv_copy = try srv_orig.clone(arena);
                            try srv_copy.put(arena, "description_size", .{
                                .number_string = try std.fmt.allocPrint(arena, "{d}", .{st.size}),
                            });
                            try srv_copy.put(arena, "description_mtime_ns", .{
                                .number_string = try std.fmt.allocPrint(arena, "{d}", .{st.mtime.nanoseconds}),
                            });
                            var meta_copy = try meta.object.clone(arena);
                            try meta_copy.put(arena, "_server", .{ .object = srv_copy });
                            meta_to_write = .{ .object = meta_copy };
                        }
                    }
                }
            } else |_| {}

            const meta_bytes = try core.json_util.writeValueAlloc(arena, meta_to_write, .{ .whitespace = .indent_2 });
            try writeFileAtomicInDir(self.io, issue_dir, "metadata.json", meta_bytes, false, false);

            if (iss.object.get("comments")) |cv| {
                const c_bytes = try core.json_util.writeValueAlloc(arena, cv, .{ .whitespace = .indent_2 });
                try writeFileAtomicInDir(self.io, issue_dir, "comments.json", c_bytes, false, false);
            }
            written += 1;
        }
        return written;
    }

    /// Scan `<cache>/<ws>/issues/*/metadata.json` and detect local `description.md` edits.
    /// Uses an O(1) `(size, mtime_ns)` `stat` fast-path when recorded in `_server` and falls back
    /// to reading and SHA-256 hashing `description.md` whenever metadata differs or is absent.
    pub fn scanCacheSnapshots(
        self: Store,
        arena: std.mem.Allocator,
        workspace: ?[]const u8,
    ) ![]CacheSnapshot {
        var snaps: std.ArrayList(CacheSnapshot) = .empty;
        const root = (try self.cacheIssuesRoot(arena, workspace)) orelse return snaps.toOwnedSlice(arena);
        var dir = self.cwd.openDir(self.io, root, .{ .iterate = true }) catch return snaps.toOwnedSlice(arena);
        defer dir.close(self.io);

        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .directory) continue;
            if (!core.graphql.isSafeIssueIdentifier(entry.name)) continue;

            const meta_rel = try core.json_util.concatSlices(arena, &.{ entry.name, "/metadata.json" });
            const meta_raw = dir.readFileAlloc(self.io, meta_rel, arena, .limited(512 * 1024)) catch continue;
            const meta_val = core.json_util.parseValueLeaky(arena, meta_raw) catch continue;
            if (meta_val != .object) continue;

            const srv = core.json_util.getObj(meta_val.object, "_server") orelse continue;
            const updated_at = core.json_util.getStr(srv, "updated_at") orelse "";
            const expected_hash = core.json_util.getStr(srv, "description_hash") orelse "";
            const expected_size = getU64(srv, "description_size");
            const expected_mtime_ns = getI96(srv, "description_mtime_ns");

            var local_modified = false;
            const desc_rel = try core.json_util.concatSlices(arena, &.{ entry.name, "/description.md" });

            var fast_path_clean = false;
            if (expected_hash.len > 0 and expected_size != null and expected_mtime_ns != null) {
                if (dir.statFile(self.io, desc_rel, .{})) |st| {
                    if (st.size == expected_size.? and st.mtime.nanoseconds == expected_mtime_ns.?) {
                        fast_path_clean = true;
                    }
                } else |_| {}
            }

            if (!fast_path_clean) {
                if (dir.readFileAlloc(self.io, desc_rel, arena, .limited(4 * 1024 * 1024))) |desc_bytes| {
                    var digest: [32]u8 = undefined;
                    std.crypto.hash.sha2.Sha256.hash(desc_bytes, &digest, .{});
                    const hex = std.fmt.bytesToHex(digest, .lower);
                    if (expected_hash.len > 0 and !std.mem.eql(u8, &hex, expected_hash)) {
                        local_modified = true;
                    }
                } else |_| {}
            }

            try snaps.append(arena, .{
                .identifier = try arena.dupe(u8, entry.name),
                .updated_at = updated_at,
                .local_modified = local_modified,
            });
        }
        return snaps.toOwnedSlice(arena);
    }

    /// Serialize `scanCacheSnapshots` as JSON for `cache.status` arguments.
    pub fn scanCacheSnapshotsJson(
        self: Store,
        arena: std.mem.Allocator,
        workspace: ?[]const u8,
    ) ![]u8 {
        const snaps = try self.scanCacheSnapshots(arena, workspace);
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        var ow = core.json_util.ObjWriter.init(&jw);
        try jw.beginArray();
        for (snaps) |snap| {
            try jw.beginObject();
            try ow.kvStr("identifier", snap.identifier);
            try ow.kvStr("updated_at", snap.updated_at);
            try ow.kvBool("local_modified", snap.local_modified);
            try jw.endObject();
        }
        try jw.endArray();
        return out.toOwnedSlice();
    }

    pub fn readCachedDescription(
        self: Store,
        arena: std.mem.Allocator,
        workspace: ?[]const u8,
        identifier: []const u8,
    ) !?[]u8 {
        if (!core.graphql.isSafeIssueIdentifier(identifier)) return null;
        const root = (try self.cacheIssuesRoot(arena, workspace)) orelse return null;
        const p = try core.json_util.concatSlices(arena, &.{ root, "/", identifier, "/description.md" });
        return self.cwd.readFileAlloc(self.io, p, arena, .limited(4 * 1024 * 1024)) catch null;
    }

    pub fn readCachedProjectContent(
        self: Store,
        arena: std.mem.Allocator,
        workspace: ?[]const u8,
        project_id: []const u8,
    ) !?[]u8 {
        const root = (try self.cacheProjectsRoot(arena, workspace)) orelse return null;
        const safe_pid = sanitizePathSeg(project_id);
        const p = try core.json_util.concatSlices(arena, &.{ root, "/", safe_pid, "/content.md" });
        return self.cwd.readFileAlloc(self.io, p, arena, .limited(4 * 1024 * 1024)) catch null;
    }

    pub fn writePullProjectCache(
        self: Store,
        arena: std.mem.Allocator,
        workspace: ?[]const u8,
        payload_json: []const u8,
    ) !usize {
        const parsed = core.json_util.parseValueLeaky(arena, payload_json) catch return 0;
        if (parsed != .object) return 0;
        var written: usize = 0;

        if (core.json_util.getObj(parsed.object, "project")) |po| {
            if (core.json_util.getStr(po, "id")) |pid| {
                if (try self.cacheProjectsRoot(arena, workspace)) |proot| {
                    const safe_pid = sanitizePathSeg(pid);
                    const pdir_path = try core.json_util.concatSlices(arena, &.{ proot, "/", safe_pid });
                    var pdir = try self.cwd.createDirPathOpen(self.io, pdir_path, .{});
                    defer pdir.close(self.io);
                    const content = core.json_util.getStr(po, "content") orelse core.json_util.getStr(po, "description") orelse "";
                    try writeFileAtomicInDir(self.io, pdir, "content.md", content, false, false);
                    written += 1;
                }
            }
        }

        if (core.json_util.getArr(parsed.object, "issues")) |issues| {
            if (issues.len > 0) {
                if (try self.cacheIssuesRoot(arena, workspace)) |root| {
                    var root_dir = try self.cwd.createDirPathOpen(self.io, root, .{});
                    defer root_dir.close(self.io);

                    for (issues) |iss| {
                        if (iss != .object) continue;
                        const ident = core.json_util.getStr(iss.object, "identifier") orelse continue;
                        if (!core.graphql.isSafeIssueIdentifier(ident)) continue;

                        var issue_dir = try root_dir.createDirPathOpen(self.io, ident, .{});
                        defer issue_dir.close(self.io);

                        const desc = core.json_util.getStr(iss.object, "description") orelse "";
                        try writeFileAtomicInDir(self.io, issue_dir, "description.md", desc, false, false);

                        const desc_stat: ?std.Io.File.Stat = issue_dir.statFile(self.io, "description.md", .{}) catch null;

                        var digest: [32]u8 = undefined;
                        std.crypto.hash.sha2.Sha256.hash(desc, &digest, .{});
                        const hex = std.fmt.bytesToHex(digest, .lower);
                        const updated_at = core.json_util.getStr(iss.object, "updatedAt") orelse "";

                        var meta_out: std.Io.Writer.Allocating = .init(arena);
                        var mw: std.json.Stringify = .{ .writer = &meta_out.writer };
                        var mow = core.json_util.ObjWriter.init(&mw);
                        try mw.beginObject();
                        try mow.kvStr("identifier", ident);
                        try mw.objectField("_server");
                        try mw.beginObject();
                        try mow.kvStr("updated_at", updated_at);
                        try mow.kvStr("description_hash", &hex);
                        if (desc_stat) |st| {
                            var size_buf: [32]u8 = undefined;
                            var mtime_buf: [48]u8 = undefined;
                            try mow.kvRaw("description_size", std.fmt.bufPrint(&size_buf, "{d}", .{st.size}) catch "0");
                            try mow.kvRaw("description_mtime_ns", std.fmt.bufPrint(&mtime_buf, "{d}", .{st.mtime.nanoseconds}) catch "0");
                        }
                        try mw.endObject();
                        try mw.endObject();
                        try meta_out.writer.writeByte('\n');
                        try writeFileAtomicInDir(self.io, issue_dir, "metadata.json", meta_out.written(), false, false);
                        written += 1;
                    }
                }
            }
        }
        return written;
    }

    pub fn listCacheMarkdownPaths(
        self: Store,
        arena: std.mem.Allocator,
        workspace: ?[]const u8,
    ) ![][]const u8 {
        var paths: std.ArrayList([]const u8) = .empty;
        const root = (try self.cacheIssuesRoot(arena, workspace)) orelse return paths.toOwnedSlice(arena);
        var dir = self.cwd.openDir(self.io, root, .{ .iterate = true }) catch return paths.toOwnedSlice(arena);
        defer dir.close(self.io);
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .directory) continue;
            if (!core.graphql.isSafeIssueIdentifier(entry.name)) continue;
            try paths.append(arena, try core.json_util.concatSlices(arena, &.{ root, "/", entry.name, "/description.md" }));
        }
        return paths.toOwnedSlice(arena);
    }

    /// Evict clean cached issue entries older than `max_age_days * 86_400` seconds.
    /// When `max_age_days == 0`, evicts all clean cached entries regardless of age.
    /// Dirty entries (`local_modified == true`) are never deleted.
    pub fn gcCache(
        self: Store,
        arena: std.mem.Allocator,
        workspace: ?[]const u8,
        max_age_days: u64,
        dry_run: bool,
    ) ![][]const u8 {
        const now_ns = std.Io.Clock.real.now(self.io).nanoseconds;
        return self.gcCacheAt(arena, workspace, max_age_days, dry_run, now_ns);
    }

    /// Deterministic-clock variant of `gcCache` using an explicit `now_ns` (UTC epoch nanoseconds).
    pub fn gcCacheAt(
        self: Store,
        arena: std.mem.Allocator,
        workspace: ?[]const u8,
        max_age_days: u64,
        dry_run: bool,
        now_ns: i96,
    ) ![][]const u8 {
        var pruned: std.ArrayList([]const u8) = .empty;
        const root = (try self.cacheIssuesRoot(arena, workspace)) orelse return pruned.toOwnedSlice(arena);
        const snaps = try self.scanCacheSnapshots(arena, workspace);
        if (snaps.len == 0) return pruned.toOwnedSlice(arena);

        var dir = self.cwd.openDir(self.io, root, .{}) catch return pruned.toOwnedSlice(arena);
        defer dir.close(self.io);

        const ns_per_day: i128 = @as(i128, 86_400) * std.time.ns_per_s;
        const cutoff_ns: i128 = if (max_age_days > 0)
            @as(i128, now_ns) - (@as(i128, max_age_days) * ns_per_day)
        else
            0;

        for (snaps) |snap| {
            if (snap.local_modified) continue; // Never delete dirty user edits!
            if (!core.graphql.isSafeIssueIdentifier(snap.identifier)) continue;

            if (max_age_days > 0) {
                const entry_mtime = statIssueEntryMtimeNs(self.io, dir, arena, snap.identifier) orelse continue;
                if (@as(i128, entry_mtime) >= cutoff_ns) continue;
            }

            try pruned.append(arena, snap.identifier);
            if (!dry_run) {
                dir.deleteTree(self.io, snap.identifier) catch {};
            }
        }
        return pruned.toOwnedSlice(arena);
    }

    pub fn deleteCleanCacheEntries(
        self: Store,
        arena: std.mem.Allocator,
        workspace: ?[]const u8,
        dry_run: bool,
    ) ![][]const u8 {
        return self.gcCache(arena, workspace, 0, dry_run);
    }

    pub fn savePublishReview(
        self: Store,
        arena: std.mem.Allocator,
        review_id: []const u8,
        review_json: []const u8,
    ) !void {
        const lh = (try self.resolveLebopHome(arena)) orelse return;
        const safe_id = sanitizePathSeg(review_id);
        const path = try core.json_util.concatSlices(arena, &.{ lh, "/publish-reviews/", safe_id, ".json" });
        try self.writeFileAtomic(path, review_json);
    }

    pub fn loadPublishReviewChangesJson(
        self: Store,
        arena: std.mem.Allocator,
        review_id: []const u8,
    ) !?[]u8 {
        const lh = (try self.resolveLebopHome(arena)) orelse return null;
        const safe_id = sanitizePathSeg(review_id);
        const path = try core.json_util.concatSlices(arena, &.{ lh, "/publish-reviews/", safe_id, ".json" });
        const raw = self.cwd.readFileAlloc(self.io, path, arena, .limited(4 * 1024 * 1024)) catch return null;
        const parsed = core.json_util.parseValueLeaky(arena, raw) catch return null;
        if (parsed != .object) return null;
        const changes = parsed.object.get("changes") orelse return null;
        return try core.json_util.writeValueAlloc(arena, changes, .{});
    }

    /// Persist or update a workspace PAT token in `<lebop_home>/auth.json` (schema v2) with atomic 0600 permissions.
    pub fn saveAuthWorkspaceToken(
        self: Store,
        arena: std.mem.Allocator,
        workspace_slug: []const u8,
        token: []const u8,
        make_default: bool,
    ) ![]const u8 {
        const lh = (try self.resolveLebopHome(arena)) orelse return error.NoLebopHome;
        const auth_path = try core.json_util.concatSlices(arena, &.{ lh, "/auth.json" });

        var existing_default: ?[]const u8 = null;
        var entries = std.StringHashMapUnmanaged([]const u8){};

        if (self.cwd.readFileAlloc(self.io, auth_path, arena, .limited(1024 * 1024))) |raw| {
            if (core.json_util.parseValueLeaky(arena, raw)) |val| {
                if (val == .object) {
                    existing_default = core.json_util.getStr(val.object, "default");
                    if (core.json_util.getObj(val.object, "workspaces")) |workspaces| {
                        var it = workspaces.iterator();
                        while (it.next()) |e| {
                            if (e.value_ptr.* == .object) {
                                if (core.json_util.getStr(e.value_ptr.object, "token")) |t| {
                                    try entries.put(arena, e.key_ptr.*, t);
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
        var ow = core.json_util.ObjWriter.init(&jw);
        try jw.beginObject();
        try ow.kvUsize("version", 2);
        try ow.kvStr("default", chosen_default);
        try jw.objectField("workspaces");
        try jw.beginObject();
        var it = entries.iterator();
        while (it.next()) |e| {
            try jw.objectField(e.key_ptr.*);
            try jw.beginObject();
            try ow.kvStr("token", e.value_ptr.*);
            try jw.endObject();
        }
        try jw.endObject();
        try jw.endObject();
        try out.writer.writeByte('\n');

        try self.writeFileAtomicMode(auth_path, out.written(), true);
        return auth_path;
    }

    /// Switch the default workspace in `<lebop_home>/auth.json` without modifying stored tokens.
    pub fn switchAuthDefaultWorkspace(
        self: Store,
        arena: std.mem.Allocator,
        workspace_slug: []const u8,
    ) ![]const u8 {
        const lh = (try self.resolveLebopHome(arena)) orelse return error.NoLebopHome;
        const auth_path = try core.json_util.concatSlices(arena, &.{ lh, "/auth.json" });
        const raw = self.cwd.readFileAlloc(self.io, auth_path, arena, .limited(1024 * 1024)) catch return error.AuthFileNotFound;
        const val = core.json_util.parseValueLeaky(arena, raw) catch return error.InvalidAuthFile;
        if (val != .object) return error.InvalidAuthFile;
        const wv = val.object.get("workspaces") orelse return error.WorkspaceNotFound;
        if (wv != .object or wv.object.get(workspace_slug) == null) return error.WorkspaceNotFound;

        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
        var ow = core.json_util.ObjWriter.init(&jw);
        try jw.beginObject();
        try ow.kvUsize("version", 2);
        try ow.kvStr("default", workspace_slug);
        try ow.kvVal("workspaces", wv);
        try jw.endObject();
        try out.writer.writeByte('\n');

        try self.writeFileAtomicMode(auth_path, out.written(), true);
        return auth_path;
    }

    /// Surgically insert or update `linear_id: <ID>` inside a markdown plan file's YAML frontmatter.
    pub fn upsertFrontmatterLinearId(
        self: Store,
        arena: std.mem.Allocator,
        file_path: []const u8,
        linear_id: []const u8,
    ) !void {
        const raw = try self.cwd.readFileAlloc(self.io, file_path, arena, .limited(2 * 1024 * 1024));
        const patched = try patchFrontmatterLinearIdAlloc(arena, raw, linear_id);
        try self.writeFileAtomic(file_path, patched);
    }

    pub fn writeFileAtomic(self: Store, path: []const u8, data: []const u8) !void {
        return self.writeFileAtomicMode(path, data, false);
    }

    pub fn writeFileAtomicMode(self: Store, path: []const u8, data: []const u8, mode_0600: bool) !void {
        return writeFileAtomicInDir(self.io, self.cwd, path, data, mode_0600, true);
    }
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
    return Store.fromEnviron(io, env).resolveAuth(arena, workspace_override);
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

fn matchAuthFromRoot(
    arena: std.mem.Allocator,
    root: std.json.ObjectMap,
    requested_ws: ?[]const u8,
) !?AuthMatch {
    // v2 multi-workspace schema
    if (core.json_util.getObj(root, "workspaces")) |workspaces| {
        const default_ws = core.json_util.getStr(root, "default");
        const target_slug: ?[]const u8 = requested_ws orelse default_ws orelse blk: {
            if (workspaces.count() == 1) {
                var it = workspaces.iterator();
                if (it.next()) |e| break :blk e.key_ptr.*;
            }
            break :blk null;
        };
        if (target_slug) |slug| {
            if (core.json_util.getObj(workspaces, slug)) |entry| {
                if (core.json_util.getStr(entry, "token")) |tok| {
                    return .{
                        .token = try arena.dupe(u8, tok),
                        .workspace = try arena.dupe(u8, slug),
                    };
                }
            }
        }
        return null;
    }

    // Legacy v1 single-workspace fallback
    if (core.json_util.getStr(root, "token")) |tok| {
        return .{ .token = try arena.dupe(u8, tok), .workspace = requested_ws };
    }
    return null;
}

fn getU64(obj: std.json.ObjectMap, key: []const u8) ?u64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |n| if (n >= 0) @intCast(n) else null,
        .number_string, .string => |s| std.fmt.parseInt(u64, s, 10) catch null,
        else => null,
    };
}

fn getI96(obj: std.json.ObjectMap, key: []const u8) ?i96 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |n| n,
        .number_string, .string => |s| std.fmt.parseInt(i96, s, 10) catch null,
        else => null,
    };
}

fn statIssueEntryMtimeNs(io: std.Io, root_dir: std.Io.Dir, arena: std.mem.Allocator, ident: []const u8) ?i96 {
    const meta_rel = core.json_util.concatSlices(arena, &.{ ident, "/metadata.json" }) catch return null;
    const desc_rel = core.json_util.concatSlices(arena, &.{ ident, "/description.md" }) catch return null;
    const meta_mtime: ?i96 = if (root_dir.statFile(io, meta_rel, .{})) |st| st.mtime.nanoseconds else |_| null;
    const desc_mtime: ?i96 = if (root_dir.statFile(io, desc_rel, .{})) |st| st.mtime.nanoseconds else |_| null;
    if (meta_mtime != null and desc_mtime != null) {
        return @max(meta_mtime.?, desc_mtime.?);
    }
    return meta_mtime orelse desc_mtime;
}

pub fn resolveLebopHome(arena: std.mem.Allocator, env: *const std.process.Environ.Map) !?[]const u8 {
    if (env.get("LEBOP_HOME")) |h| {
        if (h.len > 0) return try arena.dupe(u8, h);
    }
    if (env.get("HOME")) |home| {
        if (home.len > 0) return try core.json_util.concatSlices(arena, &.{ home, "/.lebop" });
    }
    return null;
}

/// Inspect local auth configuration without ever printing secret token values.
/// Reads and parses `~/.lebop/auth.json` at most once.
pub fn inspectAuthStatusJson(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    workspace_override: ?[]const u8,
) ![]u8 {
    return Store.fromEnviron(io, env).inspectAuthStatusJson(arena, workspace_override);
}

/// Surgically patch default_team in `~/.lebop/config.yaml` while preserving comments and formatting.
pub fn patchConfigDefaultTeam(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    workspace_slug: []const u8,
    team_key: []const u8,
) ![]const u8 {
    return Store.fromEnviron(io, env).patchConfigDefaultTeam(arena, workspace_slug, team_key);
}

/// Read all `.md` files in `dir_path` into `VirtualFile[]` for pure Sans-IO `plan.validate`.
pub fn readPlanDir(arena: std.mem.Allocator, io: std.Io, dir_path: []const u8) ![]core.plan.VirtualFile {
    return Store.initExplicit(io, std.Io.Dir.cwd(), .{}).readPlanDir(arena, dir_path);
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
    return Store.fromEnviron(io, env).writePullCache(arena, workspace, payload_json);
}

/// Scan `~/.lebop/cache/<ws>/issues/*/metadata.json` and detect local `description.md` edits via stat fast-path + SHA-256 fallback.
pub fn scanCacheSnapshots(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    workspace: ?[]const u8,
) ![]CacheSnapshot {
    return Store.fromEnviron(io, env).scanCacheSnapshots(arena, workspace);
}

/// Serialize `scanCacheSnapshots` as JSON for `cache.status` arguments.
pub fn scanCacheSnapshotsJson(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    workspace: ?[]const u8,
) ![]u8 {
    return Store.fromEnviron(io, env).scanCacheSnapshotsJson(arena, workspace);
}

pub fn readCachedDescription(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    workspace: ?[]const u8,
    identifier: []const u8,
) !?[]u8 {
    return Store.fromEnviron(io, env).readCachedDescription(arena, workspace, identifier);
}

pub fn readCachedProjectContent(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    workspace: ?[]const u8,
    project_id: []const u8,
) !?[]u8 {
    return Store.fromEnviron(io, env).readCachedProjectContent(arena, workspace, project_id);
}

pub fn writePullProjectCache(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    workspace: ?[]const u8,
    payload_json: []const u8,
) !usize {
    return Store.fromEnviron(io, env).writePullProjectCache(arena, workspace, payload_json);
}

pub fn listCacheMarkdownPaths(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    workspace: ?[]const u8,
) ![][]const u8 {
    return Store.fromEnviron(io, env).listCacheMarkdownPaths(arena, workspace);
}

pub fn deleteCleanCacheEntries(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    workspace: ?[]const u8,
    dry_run: bool,
) ![][]const u8 {
    return Store.fromEnviron(io, env).gcCache(arena, workspace, 0, dry_run);
}

pub fn gcCacheWithAge(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    workspace: ?[]const u8,
    max_age_days: u64,
    dry_run: bool,
) ![][]const u8 {
    return Store.fromEnviron(io, env).gcCache(arena, workspace, max_age_days, dry_run);
}

pub fn replaceMarkdownBodyPreservingFrontmatter(arena: std.mem.Allocator, existing: []const u8, new_body: []const u8) ![]u8 {
    if (!std.mem.startsWith(u8, existing, "---\n") and !std.mem.startsWith(u8, existing, "---\r\n")) {
        return arena.dupe(u8, new_body);
    }
    const after_open: usize = if (std.mem.startsWith(u8, existing, "---\r\n")) 5 else 4;
    const close_rel = std.mem.find(u8, existing[after_open..], "\n---") orelse return arena.dupe(u8, new_body);
    var header_end = after_open + close_rel + 4;
    while (header_end < existing.len and (existing[header_end] == '\r' or existing[header_end] == '\n')) : (header_end += 1) {}
    return core.json_util.concatSlices(arena, &.{ existing[0..header_end], "\n", new_body });
}

pub fn savePublishReview(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    review_id: []const u8,
    review_json: []const u8,
) !void {
    return Store.fromEnviron(io, env).savePublishReview(arena, review_id, review_json);
}

pub fn loadPublishReviewChangesJson(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    review_id: []const u8,
) !?[]u8 {
    return Store.fromEnviron(io, env).loadPublishReviewChangesJson(arena, review_id);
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
    return Store.fromEnviron(io, env).saveAuthWorkspaceToken(arena, workspace_slug, token, make_default);
}

/// Switch the default workspace in `~/.lebop/auth.json` without modifying stored tokens.
pub fn switchAuthDefaultWorkspace(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    workspace_slug: []const u8,
) ![]const u8 {
    return Store.fromEnviron(io, env).switchAuthDefaultWorkspace(arena, workspace_slug);
}

/// Surgically insert or update `linear_id: <ID>` inside a markdown plan file's YAML frontmatter.
pub fn upsertFrontmatterLinearId(
    arena: std.mem.Allocator,
    io: std.Io,
    file_path: []const u8,
    linear_id: []const u8,
) !void {
    return Store.initExplicit(io, std.Io.Dir.cwd(), .{}).upsertFrontmatterLinearId(arena, file_path, linear_id);
}

pub fn patchFrontmatterLinearIdAlloc(arena: std.mem.Allocator, content: []const u8, linear_id: []const u8) ![]u8 {
    if (!std.mem.startsWith(u8, content, "---\n") and !std.mem.startsWith(u8, content, "---\r\n")) {
        return core.json_util.concatSlices(arena, &.{ "---\nlinear_id: ", linear_id, "\n---\n", content });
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
            try out.writer.writeAll("linear_id: ");
            try out.writer.writeAll(linear_id);
            replaced = true;
        } else {
            try out.writer.writeAll(line);
        }
    }
    if (!replaced) {
        if (fm_slice.len > 0) try out.writer.writeByte('\n');
        try out.writer.writeAll("linear_id: ");
        try out.writer.writeAll(linear_id);
    }
    try out.writer.writeAll(rest);
    return out.toOwnedSlice();
}

/// Write a file atomically via Zig 0.17.1 `Dir.createFileAtomic` (for `--content-file`).
pub fn writeFileAtomic(io: std.Io, path: []const u8, data: []const u8) !void {
    return writeFileAtomicMode(io, path, data, false);
}

pub fn writeFileAtomicMode(io: std.Io, path: []const u8, data: []const u8, mode_0600: bool) !void {
    return writeFileAtomicInDir(io, std.Io.Dir.cwd(), path, data, mode_0600, true);
}

fn writeFileAtomicInDir(
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    data: []const u8,
    mode_0600: bool,
    ensure_parent: bool,
) !void {
    if (ensure_parent) {
        if (std.fs.path.dirname(path)) |parent| {
            if (parent.len > 0 and !std.mem.eql(u8, parent, ".")) {
                dir.createDirPath(io, parent) catch {};
            }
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

test "inspectAuthStatusJson single-read and scanCacheSnapshots/deleteCleanCacheEntries zero-JSON round-trip" {
    std.testing.refAllDecls(@This());

    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();
    const io = std.testing.io;

    const stamp: u64 = @intCast(@abs(std.Io.Clock.awake.now(io).nanoseconds));
    const tmp_home = try std.fmt.allocPrint(arena, "/tmp/lebop-native-fs-test-{d}", .{stamp});
    defer std.Io.Dir.cwd().deleteTree(io, tmp_home) catch {};
    try std.Io.Dir.cwd().createDirPath(io, tmp_home);

    var env = std.process.Environ.Map.init(arena);
    try env.put("LEBOP_HOME", tmp_home);

    // Save two workspaces, switch default, and inspect auth status in a single read
    _ = try saveAuthWorkspaceToken(arena, io, &env, "ws-alpha", "lin_api_secret_alpha", true);
    _ = try saveAuthWorkspaceToken(arena, io, &env, "ws-beta", "lin_api_secret_beta", false);
    _ = try switchAuthDefaultWorkspace(arena, io, &env, "ws-beta");

    const status_json = try inspectAuthStatusJson(arena, io, &env, null);
    try std.testing.expect(std.mem.find(u8, status_json, "lin_api_secret") == null);
    const parsed_st = try core.json_util.parseValueLeaky(arena, status_json);
    try std.testing.expectEqual(@as(?bool, true), core.json_util.getBool(parsed_st.object, "authenticated"));
    try std.testing.expectEqualStrings("auth.json", core.json_util.getStr(parsed_st.object, "source").?);
    try std.testing.expectEqualStrings("ws-beta", core.json_util.getStr(parsed_st.object, "workspace").?);
    try std.testing.expectEqualStrings("ws-beta", core.json_util.getStr(parsed_st.object, "default_workspace").?);

    // Seed two cached issues: LEB-1 clean, LEB-2 locally modified
    const pull_payload =
        \\{"issues":[
        \\  {"metadata":{"identifier":"LEB-1","_server":{"updated_at":"2026-01-01T00:00:00Z","description_hash":"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"}},"description":"hello"},
        \\  {"metadata":{"identifier":"LEB-2","_server":{"updated_at":"2026-01-02T00:00:00Z","description_hash":"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"}},"description":"hello"}
        \\]}
    ;
    const written = try writePullCache(arena, io, &env, "ws-beta", pull_payload);
    try std.testing.expectEqual(@as(usize, 2), written);

    // Mutate LEB-2 description locally so its SHA-256 differs from "hello"
    const dirty_path = try core.json_util.concatSlices(arena, &.{ tmp_home, "/cache/ws-beta/issues/LEB-2/description.md" });
    try writeFileAtomic(io, dirty_path, "locally edited");

    const snaps = try scanCacheSnapshots(arena, io, &env, "ws-beta");
    try std.testing.expectEqual(@as(usize, 2), snaps.len);
    var saw_clean = false;
    var saw_dirty = false;
    for (snaps) |s| {
        if (std.mem.eql(u8, s.identifier, "LEB-1")) {
            try std.testing.expect(!s.local_modified);
            saw_clean = true;
        } else if (std.mem.eql(u8, s.identifier, "LEB-2")) {
            try std.testing.expect(s.local_modified);
            saw_dirty = true;
        }
    }
    try std.testing.expect(saw_clean and saw_dirty);

    // GC prunes only clean LEB-1 and keeps dirty LEB-2
    const pruned = try deleteCleanCacheEntries(arena, io, &env, "ws-beta", false);
    try std.testing.expectEqual(@as(usize, 1), pruned.len);
    try std.testing.expectEqualStrings("LEB-1", pruned[0]);

    const after_gc = try scanCacheSnapshots(arena, io, &env, "ws-beta");
    try std.testing.expectEqual(@as(usize, 1), after_gc.len);
    try std.testing.expectEqualStrings("LEB-2", after_gc[0].identifier);
}

test "Store.initExplicit works relative to base_dir without Environ.Map" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();
    const io = std.testing.io;

    const stamp: u64 = @intCast(@abs(std.Io.Clock.awake.now(io).nanoseconds));
    const tmp_root = try std.fmt.allocPrint(arena, "/tmp/lebop-store-explicit-{d}", .{stamp});
    defer std.Io.Dir.cwd().deleteTree(io, tmp_root) catch {};
    var base_dir = try std.Io.Dir.cwd().createDirPathOpen(io, tmp_root, .{});
    defer base_dir.close(io);

    const store = Store.initExplicit(io, base_dir, .{
        .lebop_home = "home",
        .env_api_key = "  lin_api_explicit_fallback  ",
        .env_workspace = "ws-explicit",
        .env_api_url = "http://127.0.0.1:4100/graphql",
        .env_config_path = "custom/config.yaml",
        .env_cache_dir = "custom-cache",
    });

    // Env fallback auth works without any auth.json or Environ.Map
    const fallback = try store.resolveAuth(arena, null);
    try std.testing.expectEqualStrings("lin_api_explicit_fallback", fallback.token);
    try std.testing.expectEqualStrings("ws-explicit", fallback.workspace.?);
    try std.testing.expectEqualStrings("http://127.0.0.1:4100/graphql", fallback.api_url);

    // Saving auth.json overrides fallback and resolves cleanly relative to base_dir
    _ = try store.saveAuthWorkspaceToken(arena, "ws-explicit", "lin_api_from_file", true);
    const from_file = try store.resolveAuth(arena, null);
    try std.testing.expectEqualStrings("lin_api_from_file", from_file.token);
    try std.testing.expectEqualStrings("ws-explicit", from_file.workspace.?);

    // Config patch & read operate on env_config_path inside base_dir
    const cfg_path = try store.patchConfigDefaultTeam(arena, "ws-explicit", "ENG");
    try std.testing.expectEqualStrings("custom/config.yaml", cfg_path);
    const cfg_raw = (try store.readConfig(arena)).?;
    try std.testing.expect(std.mem.find(u8, cfg_raw, "ws-explicit: ENG") != null);

    // Frontmatter writeback operates relative to base_dir
    try store.writeFileAtomic("plans/epic.md", "---\ntitle: Epic\n---\n\nBody.\n");
    try store.upsertFrontmatterLinearId(arena, "plans/epic.md", "ENG-77");
    const plan_files = try store.readPlanDir(arena, "plans");
    try std.testing.expectEqual(@as(usize, 1), plan_files.len);
    try std.testing.expect(std.mem.find(u8, plan_files[0].content, "linear_id: ENG-77") != null);
}

test "scanCacheSnapshots stat fast-path skips hashing on clean match and falls back on mtime/size change" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();
    const io = std.testing.io;

    const stamp: u64 = @intCast(@abs(std.Io.Clock.awake.now(io).nanoseconds));
    const tmp_root = try std.fmt.allocPrint(arena, "/tmp/lebop-stat-fastpath-{d}", .{stamp});
    defer std.Io.Dir.cwd().deleteTree(io, tmp_root) catch {};
    var base_dir = try std.Io.Dir.cwd().createDirPathOpen(io, tmp_root, .{});
    defer base_dir.close(io);

    const store = Store.initExplicit(io, base_dir, .{ .lebop_home = "lebop" });

    const pull_payload =
        \\{"issues":[
        \\  {"metadata":{"identifier":"LEB-10","_server":{"updated_at":"2026-01-01T00:00:00Z","description_hash":"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"}},"description":"hello"},
        \\  {"metadata":{"identifier":"LEB-11","_server":{"updated_at":"2026-01-02T00:00:00Z","description_hash":"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"}},"description":"hello"}
        \\]}
    ;
    try std.testing.expectEqual(@as(usize, 2), try store.writePullCache(arena, "ws-fast", pull_payload));

    // Verify writePullCache persisted description_size and description_mtime_ns inside _server
    const meta10_path = "lebop/cache/ws-fast/issues/LEB-10/metadata.json";
    const meta10_raw = try base_dir.readFileAlloc(io, meta10_path, arena, .limited(64 * 1024));
    const meta10_val = try core.json_util.parseValueLeaky(arena, meta10_raw);
    const srv10 = core.json_util.getObj(meta10_val.object, "_server").?;
    const rec_size = getU64(srv10, "description_size").?;
    const rec_mtime = getI96(srv10, "description_mtime_ns").?;
    try std.testing.expectEqual(@as(u64, 5), rec_size);
    try std.testing.expect(rec_mtime > 0);

    // Replace description_hash in LEB-10 metadata.json with a bogus hash while preserving
    // exact (description_size, description_mtime_ns). A clean scan proves the O(1) stat
    // fast-path skipped reading & SHA-256 hashing description.md!
    const bogus_meta = try std.fmt.allocPrint(
        arena,
        \\{{"identifier":"LEB-10","_server":{{"updated_at":"2026-01-01T00:00:00Z","description_hash":"0000000000000000000000000000000000000000000000000000000000000000","description_size":{d},"description_mtime_ns":{d}}}}}
    ,
        .{ rec_size, rec_mtime },
    );
    try store.writeFileAtomic(meta10_path, bogus_meta);

    // Also make LEB-11 a legacy metadata.json without description_size/description_mtime_ns
    // and edit its description.md to prove fallback SHA-256 dirty detection works.
    try store.writeFileAtomic("lebop/cache/ws-fast/issues/LEB-11/metadata.json",
        \\{"identifier":"LEB-11","_server":{"updated_at":"2026-01-02T00:00:00Z","description_hash":"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"}}
    );
    try store.writeFileAtomic("lebop/cache/ws-fast/issues/LEB-11/description.md", "edited body");

    const snaps1 = try store.scanCacheSnapshots(arena, "ws-fast");
    try std.testing.expectEqual(@as(usize, 2), snaps1.len);
    for (snaps1) |s| {
        if (std.mem.eql(u8, s.identifier, "LEB-10")) {
            try std.testing.expect(!s.local_modified);
        } else if (std.mem.eql(u8, s.identifier, "LEB-11")) {
            try std.testing.expect(s.local_modified);
        }
    }

    // Bump LEB-10 description.md mtime by +2 seconds -> fast-path misses, SHA-256 fallback runs
    // and detects mismatch against bogus hash!
    const desc10_path = "lebop/cache/ws-fast/issues/LEB-10/description.md";
    var desc10_file = try base_dir.openFile(io, desc10_path, .{ .mode = .read_write });
    defer desc10_file.close(io);
    try desc10_file.setTimestamps(io, .{
        .modify_timestamp = .{ .new = std.Io.Timestamp.fromNanoseconds(rec_mtime + 2 * std.time.ns_per_s) },
    });

    const snaps2 = try store.scanCacheSnapshots(arena, "ws-fast");
    var leb10_dirty = false;
    for (snaps2) |s| {
        if (std.mem.eql(u8, s.identifier, "LEB-10")) leb10_dirty = s.local_modified;
    }
    try std.testing.expect(leb10_dirty);
}

test "gcCache respects max_age_days retention vs eviction and preserves dirty entries" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();
    const io = std.testing.io;

    const stamp: u64 = @intCast(@abs(std.Io.Clock.awake.now(io).nanoseconds));
    const tmp_root = try std.fmt.allocPrint(arena, "/tmp/lebop-gc-age-{d}", .{stamp});
    defer std.Io.Dir.cwd().deleteTree(io, tmp_root) catch {};
    var base_dir = try std.Io.Dir.cwd().createDirPathOpen(io, tmp_root, .{});
    defer base_dir.close(io);

    const store = Store.initExplicit(io, base_dir, .{ .lebop_home = "lebop" });

    const pull_payload =
        \\{"issues":[
        \\  {"metadata":{"identifier":"LEB-20","_server":{"updated_at":"2026-01-01T00:00:00Z","description_hash":"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"}},"description":"hello"},
        \\  {"metadata":{"identifier":"LEB-21","_server":{"updated_at":"2026-01-02T00:00:00Z","description_hash":"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"}},"description":"hello"},
        \\  {"metadata":{"identifier":"LEB-22","_server":{"updated_at":"2026-01-03T00:00:00Z","description_hash":"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"}},"description":"hello"}
        \\]}
    ;
    try std.testing.expectEqual(@as(usize, 3), try store.writePullCache(arena, "ws-gc", pull_payload));

    // Make LEB-22 dirty
    try store.writeFileAtomic("lebop/cache/ws-gc/issues/LEB-22/description.md", "dirty local edits");

    const now_ns = std.Io.Clock.real.now(io).nanoseconds;
    const ns_per_day: i96 = @as(i96, 86_400) * std.time.ns_per_s;
    const old_ts = std.Io.Timestamp.fromNanoseconds(now_ns - 45 * ns_per_day);
    const fresh_ts = std.Io.Timestamp.fromNanoseconds(now_ns - 5 * ns_per_day);

    // Backdate LEB-20 (clean, 45d old) and LEB-22 (dirty, 45d old); keep LEB-21 recent (5d old)
    inline for (.{
        .{ "lebop/cache/ws-gc/issues/LEB-20/metadata.json", old_ts },
        .{ "lebop/cache/ws-gc/issues/LEB-20/description.md", old_ts },
        .{ "lebop/cache/ws-gc/issues/LEB-21/metadata.json", fresh_ts },
        .{ "lebop/cache/ws-gc/issues/LEB-21/description.md", fresh_ts },
        .{ "lebop/cache/ws-gc/issues/LEB-22/metadata.json", old_ts },
        .{ "lebop/cache/ws-gc/issues/LEB-22/description.md", old_ts },
    }) |pair| {
        var f = try base_dir.openFile(io, pair[0], .{ .mode = .read_write });
        defer f.close(io);
        try f.setTimestamps(io, .{ .modify_timestamp = .{ .new = pair[1] } });
    }

    // Dry run with max_age_days=30 reports only old clean LEB-20 and deletes nothing
    const dry_pruned = try store.gcCache(arena, "ws-gc", 30, true);
    try std.testing.expectEqual(@as(usize, 1), dry_pruned.len);
    try std.testing.expectEqualStrings("LEB-20", dry_pruned[0]);
    try std.testing.expectEqual(@as(usize, 3), (try store.scanCacheSnapshots(arena, "ws-gc")).len);

    // Real GC with max_age_days=30 evicts LEB-20, retains recent LEB-21 and dirty old LEB-22
    const pruned_30 = try store.gcCache(arena, "ws-gc", 30, false);
    try std.testing.expectEqual(@as(usize, 1), pruned_30.len);
    try std.testing.expectEqualStrings("LEB-20", pruned_30[0]);
    try std.testing.expectEqual(@as(usize, 2), (try store.scanCacheSnapshots(arena, "ws-gc")).len);

    // GC with max_age_days=0 evicts remaining clean LEB-21, still preserves dirty LEB-22
    const pruned_0 = try store.gcCache(arena, "ws-gc", 0, false);
    try std.testing.expectEqual(@as(usize, 1), pruned_0.len);
    try std.testing.expectEqualStrings("LEB-21", pruned_0[0]);

    const remaining = try store.scanCacheSnapshots(arena, "ws-gc");
    try std.testing.expectEqual(@as(usize, 1), remaining.len);
    try std.testing.expectEqualStrings("LEB-22", remaining[0].identifier);
    try std.testing.expect(remaining[0].local_modified);
}

/// Resolve Cloudflare Access Service Token secret from `CF_ACCESS_CLIENT_SECRET`
/// or a 0600 file path in `CF_ACCESS_CLIENT_SECRET_FILE` (bounded to 4 KiB, trimmed).
pub fn resolveCfAccessSecret(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
) ?[]const u8 {
    if (env.get("CF_ACCESS_CLIENT_SECRET")) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len > 0) return trimmed;
    }
    const path = env.get("CF_ACCESS_CLIENT_SECRET_FILE") orelse return null;
    const trimmed_path = std.mem.trim(u8, path, " \t\r\n");
    if (trimmed_path.len == 0) return null;
    return readSecretFileAt(arena, io, std.Io.Dir.cwd(), trimmed_path);
}

fn readSecretFileAt(
    arena: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
) ?[]const u8 {
    const content = dir.readFileAlloc(io, path, arena, .limited(4096)) catch return null;
    const trimmed = std.mem.trim(u8, content, " \t\r\n");
    if (trimmed.len == 0) return null;
    return trimmed;
}

test "readSecretFileAt reads and trims file-backed CF Access secret" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_impl = std.heap.ArenaAllocator.init(gpa);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    try tmp.dir.writeFile(io, .{ .sub_path = "cf_secret", .data = "  sec_file_value_123 \n" });
    const got = readSecretFileAt(arena, io, tmp.dir, "cf_secret").?;
    try std.testing.expectEqualStrings("sec_file_value_123", got);
    try std.testing.expect(readSecretFileAt(arena, io, tmp.dir, "does_not_exist") == null);
}
