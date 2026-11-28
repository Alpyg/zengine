//! AR-free 3D demo: a cube at the origin viewed from a static camera at
//! z = 5. Renders to the swapchain (`renderer.direct`) with no offscreen
//! scene target, so it only needs gfx, transform/render, camera and the
//! shader-backed material path — nothing AR-specific.

const std = @import("std");

const z = @import("z");
const zm = z.zmath;

pub const TestMaterial = z.Material(z.shaders.shader);

// Six faces of a 1x1x1 cube at the origin; each face has its own colour so
// the mesh reads as a cube even with flat per-face shading.
const cube_positions = [_][3]f32{
    // +X
    .{ 0.5, -0.5, -0.5 }, .{ 0.5, 0.5, -0.5 }, .{ 0.5, 0.5, 0.5 }, .{ 0.5, -0.5, 0.5 },
    // -X
    .{ -0.5, -0.5, 0.5 }, .{ -0.5, 0.5, 0.5 }, .{ -0.5, 0.5, -0.5 }, .{ -0.5, -0.5, -0.5 },
    // +Y
    .{ -0.5, 0.5, -0.5 }, .{ -0.5, 0.5, 0.5 }, .{ 0.5, 0.5, 0.5 }, .{ 0.5, 0.5, -0.5 },
    // -Y
    .{ -0.5, -0.5, 0.5 }, .{ -0.5, -0.5, -0.5 }, .{ 0.5, -0.5, -0.5 }, .{ 0.5, -0.5, 0.5 },
    // +Z
    .{ -0.5, -0.5, 0.5 }, .{ 0.5, -0.5, 0.5 }, .{ 0.5, 0.5, 0.5 }, .{ -0.5, 0.5, 0.5 },
    // -Z
    .{ 0.5, -0.5, -0.5 }, .{ -0.5, -0.5, -0.5 }, .{ -0.5, 0.5, -0.5 }, .{ 0.5, 0.5, -0.5 },
};

const cube_colors = [_][3]f32{
    // +X
    .{ 0.94, 0.38, 0.30 }, .{ 0.94, 0.38, 0.30 }, .{ 0.94, 0.38, 0.30 }, .{ 0.94, 0.38, 0.30 },
    // -X
    .{ 0.30, 0.85, 0.85 }, .{ 0.30, 0.85, 0.85 }, .{ 0.30, 0.85, 0.85 }, .{ 0.30, 0.85, 0.85 },
    // +Y
    .{ 0.97, 0.85, 0.30 }, .{ 0.97, 0.85, 0.30 }, .{ 0.97, 0.85, 0.30 }, .{ 0.97, 0.85, 0.30 },
    // -Y
    .{ 0.62, 0.55, 0.95 }, .{ 0.62, 0.55, 0.95 }, .{ 0.62, 0.55, 0.95 }, .{ 0.62, 0.55, 0.95 },
    // +Z
    .{ 0.33, 0.85, 0.45 }, .{ 0.33, 0.85, 0.45 }, .{ 0.33, 0.85, 0.45 }, .{ 0.33, 0.85, 0.45 },
    // -Z
    .{ 0.95, 0.62, 0.25 }, .{ 0.95, 0.62, 0.25 }, .{ 0.95, 0.62, 0.25 }, .{ 0.95, 0.62, 0.25 },
};

const cube_indices = [_]u32{
    0,  1,  2,  0,  2,  3,
    4,  5,  6,  4,  6,  7,
    8,  9,  10, 8,  10, 11,
    12, 13, 14, 12, 14, 15,
    16, 17, 18, 16, 18, 19,
    20, 21, 22, 20, 22, 23,
};

/// Camera transform: eye at (0, 0, 5), looking at the origin, Y is up.
pub const camera_transform = z.Transform.from_mat(
    zm.inverse(zm.lookAtRh(
        zm.f32x4(0.0, 0.0, 5.0, 1.0),
        zm.f32x4(0.0, 0.0, 0.0, 1.0),
        zm.f32x4(0.0, 1.0, 0.0, 0.0),
    )),
);

pub const Setup = z.System(z.Phase.startup, struct {
    pub fn run(
        ecs: *z.Ecs,
        gfx: z.Resource(*z.Gfx),
        materials: z.Resource(*z.Assets(TestMaterial)),
        meshes: z.Resource(*z.Assets(z.Mesh)),
        renderer: z.Resource(*z.Renderer),
    ) void {
        // Fullscreen swapchain target; the engine skips the offscreen scene
        // target and the editor viewport plumbing — one target, no hitches.
        renderer.direct = true;

        const material = TestMaterial.init(gfx, .{}) catch |err|
            std.debug.panic("material init failed: {s}", .{@errorName(err)});
        const material_handle = materials.add(material) catch @panic("OOM");

        const mesh = z.MeshFor(z.shaders.shader).from(
            ecs.allocator,
            .{ .position = &cube_positions, .color = &cube_colors },
            &cube_indices,
        ) catch |err|
            std.debug.panic("cube mesh: {s}", .{@errorName(err)});
        const mesh_handle = meshes.add(mesh) catch @panic("OOM");

        const cube = ecs.new("Cube");
        _ = ecs.add(cube, .{
            z.MeshRef{ .handle = mesh_handle },
            z.MaterialRef(TestMaterial){ .handle = material_handle },
            z.Transform{},
            z.GlobalTransform{},
        });

        const camera = ecs.new("Camera");
        _ = ecs.add(camera, .{
            z.Camera{},
            camera_transform,
            z.GlobalTransform{},
        });
    }
});

pub fn registerAll(ecs: *z.Ecs) void {
    _ = ecs
        .register(z.Phase)
        .register(z.GfxModule)
        .register(z.TransformModule)
        .register(z.RenderModule)
        .register(z.CameraModule)
        .register(@This());
}
