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
//! Sound routing: every channel group is a child of one master group, so
//! `Player.setMasterVolume` scales all channels at once and
//! `Player.setChannelVolume` scales a single channel. The effective volume of
//! a sound is `sound volume (Clip.Channel) * channel group * master group`.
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

        /// Singleton: the zaudio engine, one master SoundGroup and one
        /// SoundGroup per channel value (children of the master group).
        pub const Player = struct {
            pub const RESOURCE = {};

            engine: *zaudio.Engine,
            /// Root group; its volume scales every channel.
            master: *zaudio.SoundGroup,
            groups: [num_channels]?*zaudio.SoundGroup,
            /// Last applied master volume (groups start at 1.0).
            master_volume: f32 = 1.0,
            /// Last applied per-channel volumes.
            channel_volumes: [num_channels]f32 = @splat(1.0),
            allocator: std.mem.Allocator = undefined,
            /// All sounds spawned through this module, in spawn order.
            /// Destroyed on shutdown so a still-playing clip can't leak
            /// zaudio's tracked allocations (the engine only frees sounds
            /// it inlined itself).
            sounds: std.ArrayListUnmanaged(*zaudio.Sound) = .empty,

            /// Registers a spawned sound for shutdown-time cleanup.
            pub fn registerSound(self: *Player, sound: *zaudio.Sound) void {
                self.sounds.append(self.allocator, sound) catch return;
            }

            /// Removes a sound that has already been destroyed.
            pub fn unregisterSound(self: *Player, sound: *zaudio.Sound) void {
                const idx = std.mem.indexOfScalar(
                    *zaudio.Sound,
                    self.sounds.items,
                    sound,
                ) orelse return;
                _ = self.sounds.swapRemove(idx);
            }

            pub fn group(self: *Player, channel: Channels) ?*zaudio.SoundGroup {
                return self.groups[@backingInt(channel)];
            }

            /// Scales the output of every channel at once.
            pub fn setMasterVolume(self: *Player, volume: f32) void {
                self.master_volume = volume;
                zaudio.SoundGroup.setVolume(self.master, volume);
            }

            /// Scales one channel; combined with the master volume.
            pub fn setChannelVolume(self: *Player, channel: Channels, volume: f32) void {
                self.channel_volumes[@backingInt(channel)] = volume;
                if (self.group(channel)) |g| {
                    zaudio.SoundGroup.setVolume(g, volume);
                }
            }

            pub fn init(ecs: *z.Ecs) Player {
                zaudio.init(ecs.allocator);

                // The sample pool must exist before any system adds clips.
                if (!ecs.hasResource(Samples)) {
                    _ = ecs.insert(Samples.init(ecs.allocator));
                }

                var engine_config = zaudio.Engine.Config.init();
                engine_config.no_device = if (no_device) .true32 else .false32;
                engine_config.channels = 2;
                engine_config.sample_rate = 48000;
                const engine = zaudio.Engine.create(engine_config) catch |err| {
                    std.debug.panic("Failed to create zaudio engine: {s}", .{@errorName(err)});
                };

                const master = engine.createSoundGroup(.{}, null) catch |err| {
                    std.debug.panic("Failed to create master SoundGroup: {s}", .{@errorName(err)});
                };

                var groups: [num_channels]?*zaudio.SoundGroup = @splat(null);
                for (0..num_channels) |idx| {
                    groups[idx] = engine.createSoundGroup(.{}, master) catch |err| {
                        std.debug.panic("Failed to create SoundGroup[{d}]: {s}", .{
                            idx, @errorName(err),
                        });
                    };
                }

                return .{
                    .engine = engine,
                    .master = master,
                    .groups = groups,
                    .allocator = ecs.allocator,
                };
            }

            pub fn deinit(self: *Player, _: *z.Ecs) void {
                // Destroy any still-playing sounds first; the engine will
                // not do this for sounds it didn't inline itself.
                for (self.sounds.items) |sound| {
                    sound.stop() catch {};
                    sound.destroy();
                }
                self.sounds.deinit(self.allocator);

                for (self.groups) |group_opt| {
                    if (group_opt) |g| {
                        zaudio.SoundGroup.destroy(g);
                    }
                }
                zaudio.SoundGroup.destroy(self.master);
                // Destroying the engine stops and frees every sound still
                // playing (zaudio.deinit asserts a zero allocation count).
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
                    player.registerSound(sound);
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
                    player.unregisterSound(sound);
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

