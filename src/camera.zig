//! Camera component and the system that derives its matrices from the world
//! transform.

const std = @import("std");

const zm = @import("zmath");

const z = @import("root.zig");

/// Component: perspective camera parameters and derived matrices.
pub const Camera = struct {
    pub const COMPONENT = {};
    const Self = @This();

    /// Vertical field of view in radians.
    v_fov: f32 = 0.25 * std.math.pi,

    /// Near clipping plane distance.
    z_near: f32 = 0.001,

    /// Far clipping plane distance.
    z_far: f32 = 200.0,

    /// Transforms world-space coordinates to view (camera) space.
    /// Typically the inverse of the camera's world transform matrix.
    world_view: zm.Mat = undefined,

    /// Transforms view-space coordinates to clip-space using a perspective projection.
    /// Based on the vertical FOV, aspect ratio and near/far clip planes.
    view_clip: zm.Mat = undefined,

    /// Optional pre-computed projection matrix (row-vector form) supplied by an
    /// external camera provider, e.g. ARCore. When set, it replaces the
    /// `v_fov`-based perspective projection.
    projection_override: ?zm.Mat = null,

    /// Full transformation from world-space to clip-space:
    /// world_clip = world_view * view_clip
    world_clip: zm.Mat = undefined,

    /// Recomputes all camera matrices based on the given transform and viewport size.
    /// - `transform`: The camera's world transform (position + orientation).
    /// - `aspect_ratio`: Framebuffer aspect ratio.
    pub fn calculate_matrices(self: *Self, transform: *const z.GlobalTransform, aspect_ratio: f32) void {
        self.world_view = zm.inverse(transform.transform);

        self.view_clip = self.projection_override orelse zm.perspectiveFovRh(
            self.v_fov,
            aspect_ratio,
            self.z_near,
            self.z_far,
        );

        self.world_clip = zm.mul(self.world_view, self.view_clip);
    }
};

/// System: updates every camera's matrices from its world transform and its
/// render target's aspect ratio.
pub const UpdateCameraMatricesSystem = z.System(z.Phase.pre_render, struct {
    pub fn run(
        gfx: z.Resource(*z.Gfx),
        q_camera: z.Query(.{ *z.Camera, z.GlobalTransform, z.RenderTarget }, .{}),
    ) void {
        var camera_it = q_camera.iter();
        while (camera_it.next()) |camera_tuple| {
            var camera: *z.Camera, const transform: *const z.GlobalTransform, const target: *const z.RenderTarget = camera_tuple;

            const size = z.RenderTargets.sizeOf(gfx, target.*);
            if (size[0] == 0 or size[1] == 0) continue;

            const aspect_ratio =
                @as(f32, @floatFromInt(size[0])) /
                @as(f32, @floatFromInt(size[1]));

            camera.calculate_matrices(transform, aspect_ratio);
        }
    }
});
