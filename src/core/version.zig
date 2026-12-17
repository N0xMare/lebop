pub const VERSION: []const u8 = "0.2.2";
pub const SCHEMA_VERSION: u32 = 2;
pub const MCP_PROTOCOL_VERSION: []const u8 = "2025-11-25";
pub const MCP_MODERN_PROTOCOL_VERSION: []const u8 = "2026-07-28";
const MODERN_VERSIONS_ARR = [_][]const u8{MCP_MODERN_PROTOCOL_VERSION};
const LEGACY_VERSIONS_ARR = [_][]const u8{ MCP_PROTOCOL_VERSION, "2025-06-18", "2025-03-26", "2024-11-05" };
const ALL_VERSIONS_ARR = MODERN_VERSIONS_ARR ++ LEGACY_VERSIONS_ARR;

pub const SUPPORTED_MODERN_VERSIONS: []const []const u8 = &MODERN_VERSIONS_ARR;
pub const SUPPORTED_LEGACY_VERSIONS: []const []const u8 = &LEGACY_VERSIONS_ARR;
pub const SUPPORTED_ALL_VERSIONS: []const []const u8 = &ALL_VERSIONS_ARR;
pub const DEFAULT_DISCOVERY_TTL_MS: u32 = 3_600_000;
pub const DEFAULT_LINEAR_API_URL: []const u8 = "https://api.linear.app/graphql";
pub const DEFAULT_CONTENT_MAX_BYTES: usize = 65_536;
