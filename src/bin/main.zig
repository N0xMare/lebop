const std = @import("std");
const cli = @import("cli.zig");

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const result = try cli.run(init.gpa, init.io, init.environ_map, args);
    return result.exit_code;
}

test {
    _ = cli;
    _ = @import("cli_flags.zig");
    _ = @import("mcp_stdio.zig");
    _ = @import("local_ops.zig");
}
