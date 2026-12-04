const std = @import("std");

pub const demo_name = "audio-demo";

pub fn build(b: *std.Build, options: anytype, mod: anytype, deps: anytype) ?*std.Build.Step.Compile {
    _ = deps;
    if (options.target.result.abi == .android) return null;
    const exe = b.addExecutable(.{
        .name = "audio-demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("demos/audio/src/audio.zig"),
            .target = options.target,
            .optimize = options.optimize,
            .strip = false,
            .imports = &.{
                .{ .name = "z", .module = mod },
            },
        }),
    });

    return exe;
}
