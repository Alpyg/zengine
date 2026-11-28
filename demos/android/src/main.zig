const std = @import("std");

const z = @import("z");
const app = @import("app.zig");

/// Keep engine/app diagnostics visible in release Android builds.
pub const std_options: std.Options = .{ .log_level = .info };

pub fn main() !void {
    run(std.heap.c_allocator);
}

/// SDL3's Android activity calls this symbol on its native thread once the
/// surface is ready. The desktop executable also exports it harmlessly.
pub export fn SDL_main(argc: c_int, argv: [*c][*c]u8) callconv(.c) c_int {
    _ = argc;
    _ = argv;
    run(std.heap.c_allocator);
    return 0;
}

fn run(allocator: std.mem.Allocator) void {
    var ecs = z.Ecs.init(allocator);
    defer ecs.deinit();

    app.registerAll(ecs);
    ecs.run();
}
