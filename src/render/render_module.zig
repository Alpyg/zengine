//! Render module: GPU mesh cache and the per-material draw systems.
//!
//! Per-camera render targets live in `render_targets.zig`: the
//! `RenderTarget` component, the `RenderTargets` resource and the
//! `ClearTargets` system. A camera is an entity with `Camera` and
//! `RenderTarget`; each frame every material's draw system walks all cameras,
//! opens a render pass on that camera's target and draws every matching
//! entity.

const std = @import("std");

const zsdl = @import("zsdl");
const zm = @import("zmath");

const z = @import("../root.zig");
const targets_mod = @import("render_targets.zig");

const Mesh = z.Mesh;
const GpuMesh = z.GpuMesh;

/// Namespace registered with `ecs.register(...)`: the shared resources and
/// the systems that upload and prune meshes.
pub const RenderModule = @This();

/// Re-exports so the registration walker (which traverses this namespace)
/// registers the phase set, the target-clearing system and the resources.
pub const RenderPhase = targets_mod.RenderPhase;
pub const RenderTarget = targets_mod.RenderTarget;
pub const RenderTargets = targets_mod.RenderTargets;
pub const ClearTargets = targets_mod.ClearTargets;

/// Component referring to a CPU mesh asset. The render module uploads it once
/// the asset appears in `Assets(Mesh)`.
pub const MeshRef = struct {
    pub const COMPONENT = {};
    handle: z.Assets(Mesh).Handle,
};

/// Component referring to a material asset of type `M`.
pub fn MaterialRef(comptime M: type) type {
    return struct {
        pub const COMPONENT = {};
        handle: z.Assets(M).Handle,
    };
}

/// GPU-side meshes, keyed by the full asset handle id (index + cycle).
pub const RenderMeshes = struct {
    pub const RESOURCE = {};

    map: std.AutoHashMapUnmanaged(u64, GpuMesh) = .{},
    allocator: std.mem.Allocator,

    pub fn init(ecs: *z.Ecs) RenderMeshes {
        if (!ecs.hasResource(z.Assets(Mesh)))
            _ = ecs.insert(z.Assets(Mesh).init(ecs.allocator));
        return .{ .allocator = ecs.allocator };
    }

    pub fn deinit(self: *RenderMeshes, ecs: *z.Ecs) void {
        const gfx: *const z.Gfx = z.zflecs.singleton_get(ecs.world, z.Gfx).?;
        var it = self.map.valueIterator();
        while (it.next()) |gpu| {
            zsdl.releaseGPUBuffer(gfx.device, gpu.vertex_buffer);
            zsdl.releaseGPUBuffer(gfx.device, gpu.index_buffer);
        }
        self.map.deinit(self.allocator);
    }

    pub fn get(self: *RenderMeshes, handle: z.Assets(Mesh).Handle) ?*GpuMesh {
        return self.map.getPtr(handle.id);
    }

    pub fn contains(self: *const RenderMeshes, handle: z.Assets(Mesh).Handle) bool {
        return self.map.contains(handle.id);
    }

    pub fn put(self: *RenderMeshes, handle: z.Assets(Mesh).Handle, gpu: GpuMesh) !void {
        try self.map.put(self.allocator, handle.id, gpu);
    }
};

/// Uploads any mesh assets added to `Assets(Mesh)`.
pub const UploadSetupMeshes = z.System(z.Phase.pre_render, struct {
    pub fn run(
        gfx: z.Resource(*z.Gfx),
        meshes: z.Resource(*z.Assets(Mesh)),
        render_meshes: z.Resource(*RenderMeshes),
    ) void {
        const cmd = gfx.cmd orelse return;

        while (meshes.popPending()) |handle| {
            if (render_meshes.contains(handle)) continue;

            const mesh = meshes.getColumnsIfLive(handle) orelse continue;
            const gpu = mesh.upload(gfx, cmd) catch |err| {
                std.log.err("Failed to upload mesh: {s}", .{@errorName(err)});
                continue;
            };

            render_meshes.put(handle, gpu) catch |err| {
                std.log.err("Failed to cache GPU mesh: {s}", .{@errorName(err)});
                zsdl.releaseGPUBuffer(gfx.device, gpu.vertex_buffer);
                zsdl.releaseGPUBuffer(gfx.device, gpu.index_buffer);
            };
        }
    }
});

/// Releases GPU meshes whose CPU asset was removed from `Assets(Mesh)`.
pub const PruneMeshes = z.System(z.Phase.pre_render, struct {
    pub fn run(
        gfx: z.Resource(*z.Gfx),
        meshes: z.Resource(*z.Assets(Mesh)),
        render_meshes: z.Resource(*RenderMeshes),
    ) void {
        while (meshes.popRemoved()) |handle| {
            const gpu = render_meshes.get(handle) orelse continue;
            zsdl.releaseGPUBuffer(gfx.device, gpu.vertex_buffer);
            zsdl.releaseGPUBuffer(gfx.device, gpu.index_buffer);
            _ = render_meshes.map.remove(handle.id);
        }
    }
});

/// Draws every entity that has a `MeshRef` and a `MaterialRef(M)`, once per
/// camera that has a `RenderTarget`.
pub fn DrawMaterial(comptime M: type) type {
    return z.System(targets_mod.RenderPhase.render, struct {
        pub fn run(
            gfx: z.Resource(*z.Gfx),
            materials: z.Resource(*z.Assets(M)),
            render_meshes: z.Resource(*RenderMeshes),
            targets: z.Resource(*RenderTargets),
            q_camera: z.Query(.{ z.Camera, targets_mod.RenderTarget }, .{}),
            q: z.Query(.{ z.GlobalTransform, MeshRef, MaterialRef(M) }, .{}),
        ) void {
            const cmd = gfx.cmd orelse return;

            var vertex_bindings = [_]zsdl.GPUBufferBinding{.{
                .buffer = undefined,
                .offset = 0,
            }};

            var cam_it = q_camera.iter();
            while (cam_it.next()) |cam_tuple| {
                const camera: *const z.Camera = cam_tuple[0];
                const target = cam_tuple[1].*;
                const entity = cam_it.entity();

                const pass = targets.beginPass(gfx, entity, target) orelse continue;

                var obj_it = q.iter();
                while (obj_it.next()) |obj| {
                    const transform: *const z.GlobalTransform = obj[0];
                    const mesh_ref: *const MeshRef = obj[1];
                    const material_ref: *const MaterialRef(M) = obj[2];

                    const gpu_mesh = render_meshes.get(mesh_ref.handle) orelse continue;

                    if (@hasDecl(M, "vertex_stride") and gpu_mesh.vertex_stride != M.vertex_stride) {
                        std.log.warn("Mesh/material vertex stride mismatch; skipping draw", .{});
                        continue;
                    }

                    const object_to_clip = zm.transpose(zm.mul(transform.transform, camera.world_clip));

                    if (@hasField(M.Uniforms, "object_to_clip")) {
                        var uniforms = materials.pool.getColumnAssumeLive(material_ref.handle, .uniforms);
                        @field(uniforms, "object_to_clip") = object_to_clip;
                        if (@hasField(M.Uniforms, "object_to_world")) {
                            // Column-vector convention matches `object_to_clip`.
                            @field(uniforms, "object_to_world") = zm.transpose(transform.transform);
                        }
                        materials.pool.setColumnAssumeLive(material_ref.handle, .uniforms, uniforms);
                    }

                    const material = materials.pool.getColumnsAssumeLive(material_ref.handle);
                    material.bind(pass);
                    material.pushUniforms(cmd);

                    vertex_bindings[0].buffer = gpu_mesh.vertex_buffer;
                    const index_binding = zsdl.GPUBufferBinding{
                        .buffer = gpu_mesh.index_buffer,
                        .offset = 0,
                    };

                    zsdl.bindGPUVertexBuffers(pass, 0, &vertex_bindings, 1);
                    zsdl.bindGPUIndexBuffer(pass, &index_binding, .size_32bit);
                    zsdl.drawGPUIndexedPrimitives(pass, gpu_mesh.index_count, 1, 0, 0, 0);
                }
                obj_it.deinit();

                zsdl.endGPURenderPass(pass);
            }
            cam_it.deinit();
        }
    });
}