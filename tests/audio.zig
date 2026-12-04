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
    const assets = z.zflecs.singleton_get_mut(ecs.world, z.AudioSamples).?;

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

// Regression test: sounds spawned via `createSoundFromFile` are not tracked
// by the engine (it only frees sounds it inlined itself), so a clip still
// playing at shutdown would leave zaudio's allocation counter non-zero and
// trip the assert in `zaudio.deinit`. `Player.deinit` must destroy every
// registered sound.
test "player deinit destroys still-playing sounds" {
    var ecs = z.Ecs.init(std.testing.allocator);
    defer ecs.deinit();

    _ = ecs.register(z.Phase).register(AudioModule);

    const player = z.zflecs.singleton_get_mut(ecs.world, AudioModule.Player).?;

    const assets = z.zflecs.singleton_get_mut(ecs.world, z.AudioSamples).?;
    const handle = try assets.add(z.AudioSample.init(
        std.testing.allocator,
        "assets/audio/bruh-sound-effect_WstdzdM.mp3",
        0,
    ));

    const sound = try player.engine.createSoundFromFile(
        assets.getColumnsIfLive(handle).?.path,
        .{ .sgroup = player.group(.main).? },
    );
    sound.start() catch {};
    player.registerSound(sound);

    // The deferred `ecs.deinit()` runs `Player.deinit`; it must destroy the
    // still-playing sound instead of leaking it.
}

// Device-enabled variant: reproduces the demo's shutdown exactly.
test "player deinit with real device and playing clip" {
    const DeviceModule = z.AudioWith(enum { main, music, effects }, false);

    var ecs = z.Ecs.init(std.testing.allocator);
    defer ecs.deinit();

    _ = ecs.register(z.Phase).register(DeviceModule);

    const player = z.zflecs.singleton_get_mut(ecs.world, DeviceModule.Player).?;

    const assets = z.zflecs.singleton_get_mut(ecs.world, z.AudioSamples).?;
    const handle = try assets.add(z.AudioSample.init(
        std.testing.allocator,
        "assets/audio/bruh-sound-effect_WstdzdM.mp3",
        0,
    ));

    const sound = try player.engine.createSoundFromFile(
        assets.getColumnsIfLive(handle).?.path,
        .{ .sgroup = player.group(.main).? },
    );
    sound.start() catch {};
    player.registerSound(sound);
}
