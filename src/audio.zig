//! Audio module: one zaudio engine (miniaudio) per game driving ECS-spawned
//! clips. The `Audio(Channels)` / `AudioWith(Channels, no_device)` functions
//! bind a logical channel enum (e.g. `.Main`, `.Music`, `.Effects`) into the
//! engine:
//!
//! - `Player` - singleton resource owning the engine and one SoundGroup per
//!   channel value.
//! - `Assets` - singleton pool of `Sample` metadata (owned path + nominal
//!   rate). `Clip.handle` references a live entry in it.
//! - `Clip` / `Channel` - components driving playback.
//! - `Oneshot` - zero-sized tag. When the clip ends, the clip-end event is
//!   sent and the entity is destroyed by the `AudioCheck` system.
//! - `ClipEndedEvent` - event queue sent once per finished clip.
//!
//! Subphases inside `Phase.audio`:
//!   start - spawns zaudio sounds for fresh `Clip` entities
//!   done  - applies live volume, sends end events, destroys finished sounds
//!
//! Rendering is deliberately untouched: audio is detached from the GPU frame.

const std = @import("std");
const zaudio = @import("zaudio");
const zflecs = @import("zflecs");
const z = @import("root.zig");

/// Subphases inside `Phase.audio`.
pub const Phase = enum {
    pub const PHASE = .{ .parent = z.Phase.audio };

    start,
    done,
};

/// Owned path + nominal rate. Allocated and freed by the `Assets` pool.
pub const Sample = struct {
    /// Owned, null-terminated clip path.
    path: [:0]u8,
    /// Sample rate of the clip; 0 means "derive on playback".
    sample_rate: u32 = 0,
    allocator: std.mem.Allocator = undefined,

    pub fn init(allocator: std.mem.Allocator, path_bytes: []const u8, sample_rate: u32) Sample {
        const owned = allocator.dupeSentinel(u8, path_bytes, 0) catch @panic("OOM");
        return .{ .path = owned, .sample_rate = sample_rate, .allocator = allocator };
    }

    pub fn deinit(self: *Sample) void {
        self.allocator.free(self.path);
    }
};

/// Singleton pool of `Sample` metadata. Wraps `z.Assets(Sample)`.
pub const Samples = z.Assets(Sample);

pub fn Audio(comptime Channels: type) type {
    return AudioWith(Channels, false);
}

pub fn AudioWith(comptime Channels: type, comptime no_device: bool) type {
    const num_channels = @typeInfo(Channels).@"enum".field_names.len;

    return struct {
        /// Subphases inside `Phase.audio`. Alias of the module-level enum so
        /// the walker registers the phase set.
        pub const Phase = @import("audio.zig").Phase;

        /// Value-typed alias for the logical channel set.
        pub const ChannelsValue = Channels;

        /// Singleton: the zaudio engine and one SoundGroup per channel value.
        pub const Player = struct {
            pub const RESOURCE = {};

            engine: *zaudio.Engine,
            groups: [num_channels]?*zaudio.SoundGroup,
            allocator: std.mem.Allocator = undefined,

            pub fn group(self: *Player, channel: Channels) ?*zaudio.SoundGroup {
                return self.groups[@backingInt(channel)];
            }

            pub fn init(ecs: *z.Ecs) Player {
                zaudio.init(ecs.allocator);

                var engine_config = zaudio.Engine.Config.init();
                engine_config.no_device = if (no_device) .true32 else .false32;
                engine_config.channels = 2;
                engine_config.sample_rate = 48000;
                const engine = zaudio.Engine.create(engine_config) catch |err| {
                    std.debug.panic("Failed to create zaudio engine: {s}", .{@errorName(err)});
                };

                var groups: [num_channels]?*zaudio.SoundGroup = @splat(null);
                for (0..num_channels) |idx| {
                    groups[idx] = engine.createSoundGroup(.{}, null) catch |err| {
                        std.debug.panic("Failed to create SoundGroup[{d}]: {s}", .{
                            idx, @errorName(err),
                        });
                    };
                }

                return .{
                    .engine = engine,
                    .groups = groups,
                    .allocator = ecs.allocator,
                };
            }

            pub fn deinit(self: *Player, _: *z.Ecs) void {
                for (self.groups) |group_opt| {
                    if (group_opt) |g| {
                        zaudio.SoundGroup.destroy(g);
                    }
                }
                zaudio.Engine.destroy(self.engine);
                zaudio.deinit();
            }
        };

        pub const Clip = struct {
            pub const COMPONENT = {};

            handle: Samples.Handle,
            loop: bool = false,
            /// Runtime-set on end; prevents respawn.
            ended: bool = false,
            sound: ?*zaudio.Sound = null,
        };

        pub const Channel = struct {
            pub const COMPONENT = {};

            channel: Channels = undefined,
            volume: f32 = 1.0,
        };

        pub const Oneshot = struct {
            pub const COMPONENT = {};
        };

        /// Payload for the clip-end event.
        pub const ClipEndedPayload = struct {
            entity: u64,
        };

        pub const ClipEndedEvent = z.Event(ClipEndedPayload);

        /// System: spawns a zaudio sound per fresh `Clip`.
        pub const AudioSpawn = z.System(@import("audio.zig").Phase.start, struct {
            pub fn run(
                player: z.Resource(*Player),
                assets: z.Resource(*Samples),
                q: z.Query(.{ *Clip, *Channel }, .{}),
            ) void {
                var it = q.iter();
                defer it.deinit();
                while (it.next()) |obj| {
                    const clip: *Clip = obj[0];
                    const chan: *Channel = obj[1];
                    if (clip.sound != null or clip.ended) continue;

                    const sample = assets.getColumnsIfLive(clip.handle) orelse {
                        std.log.debug("Clip: dead handle {x}", .{clip.handle.id});
                        continue;
                    };

                    const group = player.group(chan.channel) orelse {
                        std.log.err("Clip: missing SoundGroup for channel #{d}", .{@backingInt(chan.channel)});
                        continue;
                    };

                    const sound = player.engine.createSoundFromFile(
                        sample.path,
                        .{
                            .flags = .{ .looping = clip.loop },
                            .sgroup = group,
                        },
                    ) catch |err| {
                        std.log.debug("Clip: createSoundFromFile failed: {s}", .{@errorName(err)});
                        continue;
                    };

                    sound.setVolume(chan.volume);
                    sound.start() catch |err| {
                        std.log.err("Clip: sound.start failed: {s}", .{@errorName(err)});
                        sound.destroy();
                        continue;
                    };

                    clip.sound = sound;
                }
            }
        });

        /// System: updates live volumes, sends end events, destroys finished
        /// oneshot entities.
        pub const AudioCheck = z.System(@import("audio.zig").Phase.done, struct {
            pub fn run(
                ecs: *z.Ecs,
                player: z.Resource(*Player),
                events: z.Event(ClipEndedPayload).Writer,
                q: z.Query(.{ *Clip, *Channel }, .{}),
            ) void {
                _ = player;
                const allocator = ecs.allocator;
                var ended_entities: std.ArrayListUnmanaged(u64) = .empty;
                defer ended_entities.deinit(allocator);

                var it = q.iter();
                defer it.deinit();
                while (it.next()) |obj| {
                    const clip: *Clip = obj[0];
                    const chan: *Channel = obj[1];
                    if (clip.sound == null or clip.ended) continue;

                    const sound = clip.sound orelse continue;

                    sound.setVolume(chan.volume);
                    if (!sound.isAtEnd()) continue;

                    sound.stop() catch {};
                    sound.destroy();
                    clip.sound = null;
                    clip.ended = true;

                    const raw_it = it.it;
                    const entity_rows = raw_it.entities();
                    const entity_id: u64 = entity_rows[it.index - 1];

                    events.send(.{ .entity = entity_id }) catch {};

                    if (zflecs.has_id(ecs.world, entity_id, zflecs.id(Oneshot))) {
                        ended_entities.append(allocator, entity_id) catch {};
                    }
                }

                for (ended_entities.items) |entity_id| {
                    zflecs.delete(ecs.world, entity_id);
                }
            }
        });
    };
}
