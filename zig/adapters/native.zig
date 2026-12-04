const std = @import("std");

pub const http = @import("native_http.zig");
pub const fs = @import("native_fs.zig");

test {
    std.testing.refAllDecls(@This());
}
