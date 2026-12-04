//! Audio demo: three logical channels (monsters, passive, weather) driven by
//! the engine's audio module.
//!
//! The UI exposes:
//! - a master volume slider (scales everything through the engine's master
//!   sound group),
//! - one volume slider per channel,
//! - a clip browser listing every file in `assets/audio/` with a channel
//!   dropdown and a play button.
//!
//! Playback itself is entirely the engine's job: pressing play spawns a
//! `Clip`/`Channel` entity and the audio module's systems handle the rest.

const std = @import("std");
const z = @import("z");
const zgui = z.zgui;
const zsdl = z.zsdl;

/// Logical channels bound into the engine's audio module.
pub const Channels = enum { monsters, passive, weather };
pub const AudioModule = z.Audio(Channels);

/// Directory scanned for clips at startup. Relative to the process cwd, which
/// is the repo root when launched via `zig build audio-demo-run`.
const audio_dir = "assets/audio";

/// Demo state: scanned files plus the UI's live values.
pub const Demo = struct {
    pub const RESOURCE = {};

    pub const File = struct {
        name: []const u8,
        handle: z.AudioSamples.Handle,
    };

    files: []File = &.{},
    /// Zero-separated file names for the combo widget.
    items: [:0]const u8 = "",
    selected: i32 = 0,
    channel: Channels = .monsters,
    master_volume: f32 = 1.0,
    channel_volumes: [@typeInfo(Channels).@"enum".field_names.len]f32 = @splat(1.0),
    allocator: std.mem.Allocator = undefined,

    pub fn deinit(self: *Demo) void {
        for (self.files) |file| self.allocator.free(file.name);
        self.allocator.free(self.files);
        self.allocator.free(self.items);
    }
};

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    var app = z.Ecs.init(allocator);
    defer app.deinit();

    _ = app.register(z.Phase)
        .register(z.GfxModule)
        .register(z.TimeModule)
        .register(z.FpsModule)
        .register(z.GuiModule)
        .register(z.InputModule)
        .register(AudioModule);

    // Insert the demo resource before registering the module: `register`
    // preserves an existing singleton instead of creating an empty one.
    _ = app.insert(try scanAudioFiles(app, init.io, allocator));
    _ = app.register(@This());

    app.run();
}

/// Lists `assets/audio/`, registers every audio file with the engine's sample
/// pool and collects the names for the combo widget.
fn scanAudioFiles(app: *z.Ecs, io: std.Io, allocator: std.mem.Allocator) !Demo {
    var demo = Demo{};

    var dir = std.Io.Dir.cwd().openDir(io, audio_dir, .{ .iterate = true }) catch |err| {
        std.log.warn("audio demo: cannot open '{s}': {s}", .{ audio_dir, @errorName(err) });
        return demo;
    };
    defer dir.close(io);

    const samples = z.zflecs.singleton_get_mut(app.world, z.AudioSamples).?;

    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(allocator);
    var files: std.ArrayListUnmanaged(Demo.File) = .empty;
    defer files.deinit(allocator);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !hasAudioExtension(entry.name)) continue;

        const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ audio_dir, entry.name });
        defer allocator.free(path);

        const handle = try samples.add(z.AudioSample.init(allocator, path, 0));
        try files.append(allocator, .{
            .name = try allocator.dupe(u8, entry.name),
            .handle = handle,
        });

        try names.appendSlice(allocator, entry.name);
        try names.append(allocator, 0);
    }

    demo.items = try names.toOwnedSliceSentinel(allocator, 0);
    demo.files = try files.toOwnedSlice(allocator);
    demo.allocator = allocator;
    return demo;
}

fn hasAudioExtension(name: []const u8) bool {
    const extensions = .{ ".mp3", ".wav", ".ogg", ".flac", ".mod", ".xm" };
    inline for (extensions) |ext| {
        if (std.mem.endsWith(u8, name, ext)) return true;
    }
    return false;
}

/// System: clears the swapchain before the UI is drawn. The engine's ImGui
/// render pass uses `.load`, so the demo owns the background clear.
pub const ClearSwapchain = z.System(z.Phase.post_render, struct {
    pub fn run(gfx: z.Resource(z.Gfx)) void {
        const cmd = gfx.cmd orelse return;
        const texture = gfx.swapchain_texture orelse return;

        var color_target = zsdl.GPUColorTargetInfo{
            .texture = texture,
            .mip_level = 0,
            .layer_or_depth_plane = 0,
            .clear_color = .{ .r = 0.12, .g = 0.12, .b = 0.15, .a = 1.0 },
            .load_op = .clear,
            .store_op = .store,
            .cycle = true,
        };
        const render_pass = zsdl.beginGPURenderPass(cmd, @ptrCast(&color_target), 1, null);
        zsdl.endGPURenderPass(render_pass);
    }
});

/// System: draws the mixer window — master + per-channel volume sliders and
/// the clip browser. Volume changes are pushed straight into the engine's
/// `Player` sound groups; playback is spawned as ECS entities.
pub const MixerUi = z.System(z.Phase.pre_render, struct {
    pub fn run(
        ecs: *z.Ecs,
        input: z.Resource(*z.Input),
        demo: z.Resource(*Demo),
        player: z.Resource(*AudioModule.Player),
    ) void {
        if (!z.GuiModule.isFrameStarted()) return;

        if (input.getKey(.escape).just_pressed) {
            input.toggleCursor();
        }

        if (!zgui.begin("Audio", .{})) return;
        defer zgui.end();

        // Master volume: scales every channel through the master sound group.
        _ = zgui.sliderFloat("Master", .{
            .v = &demo.master_volume,
            .min = 0.0,
            .max = 1.0,
        });
        player.setMasterVolume(demo.master_volume);

        zgui.separatorText("Channels");

        inline for (@typeInfo(Channels).@"enum".field_names, 0..) |name, i| {
            const label = comptime std.fmt.comptimePrint("{s}", .{name});
            _ = zgui.sliderFloat(label, .{
                .v = &demo.channel_volumes[i],
                .min = 0.0,
                .max = 1.0,
            });
            player.setChannelVolume(@fromBackingInt(@intCast(i)), demo.channel_volumes[i]);
        }

        zgui.separatorText("Clips");

        if (demo.files.len == 0) {
            zgui.text("No audio files found in {s}/", .{audio_dir});
        } else {
            _ = zgui.combo("File", .{
                .current_item = &demo.selected,
                .items_separated_by_zeros = demo.items,
            });
            _ = zgui.comboFromEnum("Channel", &demo.channel);

            if (zgui.button("Play", .{})) {
                playClip(ecs, demo);
            }
        }
    }
});

/// Spawns a oneshot clip entity for the selected file; the engine's audio
/// systems take it from there.
fn playClip(ecs: *z.Ecs, demo: *const Demo) void {
    if (demo.selected < 0 or demo.selected >= demo.files.len) return;

    const file = demo.files[@intCast(demo.selected)];
    const entity = ecs.new("Clip");
    _ = ecs.add(entity, .{
        AudioModule.Clip{ .handle = file.handle },
        AudioModule.Channel{ .channel = demo.channel },
        AudioModule.Oneshot{},
    });
}
