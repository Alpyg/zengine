//! Audio module smoke test: exercises the module's registration and the
//! spawn system — gracefully continues when a clip's sound can't be created.
//! Spawns use a nonexistent file so the engine doesn't need real audio.

const std = @import("std");
const z = @import("z");
const AudioModule = z.AudioWith(enum { main, music, effects }, true);

test "audio module initializes and spawn system continues gracefully" {
    var ecs = z.Ecs.init(std.testing.allocator);
    defer ecs.deinit();

    _ = ecs.register(z.Phase).register(AudioModule);

    // Player resource is anchored with an engine + one group per channel.
    const player = z.zflecs.singleton_get(ecs.world, AudioModule.Player).?;
    try std.testing.expect(@intFromPtr(player.engine) != 0);
    for (player.groups) |group| {
        try std.testing.expect(group != null);
    }

    // Assets pool singleton registered by the module.
    const assets = z.zflecs.singleton_get_mut(ecs.world, AudioModule.Samples).?;

    // A sample pointing at a nonexistent file.
    const sample = z.AudioSample.init(std.testing.allocator, "tests/.nonexistent.wav", 8_000);
    const handle = assets.add(sample) catch @panic("OOM");

    const entity = ecs.new("Test Clip");
    _ = ecs.add(entity, .{
        AudioModule.Clip{ .handle = handle },
        AudioModule.Channel{ .channel = .effects },
        AudioModule.Oneshot{},
    });

    ecs.progress();

    // The spawn system ran; since the sample is unreadable the clip has no
    // sound. Spawning must not crash.
    const clip = z.zflecs.get(ecs.world, entity, AudioModule.Clip).?;
    try std.testing.expect(clip.sound == null);
}
