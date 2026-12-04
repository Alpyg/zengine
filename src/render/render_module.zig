//! Render module: GPU mesh cache, offscreen scene target, scene pass systems
//! and the per-material draw systems.
//!
//! The `RenderModule` namespace registers the shared resources and the
//! upload/pass systems; each `Material(S, U).Module` adds the assets and draw
//! system for one material type.

const std = @import("std");

const zsdl = @import("zsdl");
const zm = @import("zmath");

const z = @import("../root.zig");

pub const Mesh = z.Mesh;
pub const GpuMesh = z.GpuMesh;

/// Subphases inside `Phase.render`, chained in this order.
pub const RenderPhase = enum {
    pub const PHASE = .{ .parent = z.Phase.render };

    /// GPU uploads that must happen before a render pass is open.
    prepare,
    /// Opens the scene render pass.
    begin,
    /// Background draws (for example a camera passthrough quad) that cover the
    /// cleared target before opaque geometry.
    background,
    /// Opaque geometry draws.
    render,
    /// Blended draws.
    transparent,
    /// Closes the scene render pass.
    end,
};

pub const RenderModule = @This();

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

/// Frame-level render state shared by all material systems.
pub const Renderer = struct {
    pub const RESOURCE = {};

    pass: ?*zsdl.GPURenderPass = null,

    /// When true the scene pass renders straight into the swapchain and no
    /// offscreen color target is created. Used by fullscreen apps such as
    /// Android AR, where the editor viewport is not needed.
    direct: bool = false,

    /// Offscreen color target that ImGui displays inside the scene viewport.
    scene_color: ?*zsdl.GPUTexture = null,
    /// Depth target for the offscreen scene pass.
    scene_depth: ?*zsdl.GPUTexture = null,
    scene_w: u32 = 0,
    scene_h: u32 = 0,

    scene_sampler: ?*zsdl.GPUSampler = null,
    /// Stable storage for the ImGui texture id. The SDL3 GPU backend treats
    /// ImTextureID as a pointer to an SDL_GPUTextureSamplerBinding.
    scene_binding: *zsdl.GPUTextureSamplerBinding,

    clear_color: zsdl.FColor = .{ .r = 0.05, .g = 0.05, .b = 0.08, .a = 1.0 },

    allocator: std.mem.Allocator,

    pub fn init(ecs: *z.Ecs) Renderer {
        const binding = ecs.allocator.create(zsdl.GPUTextureSamplerBinding) catch @panic("OOM");
        binding.* = .{
            .texture = undefined,
            .sampler = undefined,
        };

        return .{
            .scene_binding = binding,
            .allocator = ecs.allocator,
        };
    }

    pub fn deinit(self: *Renderer, ecs: *z.Ecs) void {
        const gfx: *const z.Gfx = z.zflecs.singleton_get(ecs.world, z.Gfx).?;
        const device = gfx.device;

        if (self.scene_color) |texture| {
            zsdl.releaseGPUTexture(device, texture);
            self.scene_color = null;
        }
        if (self.scene_depth) |texture| {
            zsdl.releaseGPUTexture(device, texture);
            self.scene_depth = null;
        }
        if (self.scene_sampler) |sampler| {
            zsdl.releaseGPUSampler(device, sampler);
            self.scene_sampler = null;
        }
        self.allocator.destroy(self.scene_binding);
    }

    /// Binding passed to ImGui as the texture id for the scene image.
    pub fn sceneBinding(self: *Renderer) *zsdl.GPUTextureSamplerBinding {
        return self.scene_binding;
    }

    fn ensureSampler(self: *Renderer, gfx: *z.Gfx) bool {
        if (self.scene_sampler != null) return true;

        self.scene_sampler = zsdl.createGPUSampler(gfx.device, &.{
            .min_filter = .linear,
            .mag_filter = .linear,
            .mipmap_mode = .linear,
            .address_mode_u = .clamp_to_edge,
            .address_mode_v = .clamp_to_edge,
            .address_mode_w = .clamp_to_edge,
            .mip_lod_bias = 0,
            .max_anisotropy = 1,
            .compare_op = .never,
            .min_lod = 0,
            .max_lod = 0,
            .enable_anisotropy = false,
            .enable_compare = false,
        }) catch {
            std.log.err("createGPUSampler(scene) failed: {s}", .{zsdl.getError() orelse "unknown"});
            return false;
        };

        return true;
    }

    /// Creates or recreates the depth target used by a direct-to-swapchain
    /// pass. `scene_w`/`scene_h` track the target size.
    pub fn ensureDepthTarget(self: *Renderer, gfx: *z.Gfx, width: u32, height: u32) bool {
        if (width == 0 or height == 0) return false;
        if (self.scene_depth != null and self.scene_w == width and self.scene_h == height) {
            return true;
        }

        if (self.scene_depth) |texture| {
            zsdl.releaseGPUTexture(gfx.device, texture);
            self.scene_depth = null;
        }

        const depth = zsdl.createGPUTexture(gfx.device, &.{
            .type = .texturetype_2d,
            .format = z.Gfx.depth_format,
            .usage = .{ .depth_stencil_target = true },
            .width = width,
            .height = height,
            .layer_count_or_depth = 1,
            .num_levels = 1,
            .sample_count = .samplecount_1,
        }) catch {
            std.log.err("createGPUTexture(scene depth) failed: {s}", .{zsdl.getError() orelse "unknown"});
            return false;
        };

        self.scene_depth = depth;
        self.scene_w = width;
        self.scene_h = height;
        return true;
    }

    /// Creates or recreates the offscreen color/depth targets when the size
    /// changes. Returns false on allocation failure or a zero-sized viewport.
    pub fn ensureSceneTarget(self: *Renderer, gfx: *z.Gfx, width: u32, height: u32) bool {
        if (width == 0 or height == 0) return false;

        if (self.scene_color != null and
            self.scene_depth != null and
            self.scene_w == width and
            self.scene_h == height)
        {
            return true;
        }

        if (self.scene_color) |texture| {
            zsdl.releaseGPUTexture(gfx.device, texture);
            self.scene_color = null;
        }
        if (self.scene_depth) |texture| {
            zsdl.releaseGPUTexture(gfx.device, texture);
            self.scene_depth = null;
        }

        const color = zsdl.createGPUTexture(gfx.device, &.{
            .type = .texturetype_2d,
            .format = gfx.swapchain_format,
            .usage = .{ .color_target = true, .sampler = true },
            .width = width,
            .height = height,
            .layer_count_or_depth = 1,
            .num_levels = 1,
            .sample_count = .samplecount_1,
        }) catch {
            std.log.err("createGPUTexture(scene color) failed: {s}", .{zsdl.getError() orelse "unknown"});
            return false;
        };

        const depth = zsdl.createGPUTexture(gfx.device, &.{
            .type = .texturetype_2d,
            .format = z.Gfx.depth_format,
            .usage = .{ .depth_stencil_target = true },
            .width = width,
            .height = height,
            .layer_count_or_depth = 1,
            .num_levels = 1,
            .sample_count = .samplecount_1,
        }) catch {
            std.log.err("createGPUTexture(scene depth) failed: {s}", .{zsdl.getError() orelse "unknown"});
            zsdl.releaseGPUTexture(gfx.device, color);
            return false;
        };

        if (!self.ensureSampler(gfx)) {
            zsdl.releaseGPUTexture(gfx.device, color);
            zsdl.releaseGPUTexture(gfx.device, depth);
            return false;
        }

        self.scene_color = color;
        self.scene_depth = depth;
        self.scene_w = width;
        self.scene_h = height;

        self.scene_binding.texture = color;
        self.scene_binding.sampler = self.scene_sampler.?;

        return true;
    }

    /// Begins the scene render pass. In direct mode the target is the swapchain
    /// texture; otherwise it is the offscreen target used by the editor.
    /// Returns false if the targets or command buffer are not ready.
    pub fn begin(self: *Renderer, gfx: *z.Gfx) bool {
        const cmd = gfx.cmd orelse return false;

        const color = if (self.direct) blk: {
            if (!self.ensureDepthTarget(gfx, gfx.swapchain_w, gfx.swapchain_h)) return false;
            const texture = gfx.swapchain_texture orelse return false;
            // The pass clears the swapchain itself; the engine's swapchain
            // clear system must not wipe it afterwards.
            gfx.swapchain_cleared = true;
            break :blk texture;
        } else self.scene_color orelse return false;

        const depth = self.scene_depth orelse return false;
        if (self.scene_w == 0 or self.scene_h == 0) return false;

        const color_targets = [_]zsdl.GPUColorTargetInfo{.{
            .texture = color,
            .mip_level = 0,
            .layer_or_depth_plane = 0,
            .clear_color = self.clear_color,
            .load_op = .clear,
            .store_op = .store,
            .cycle = true,
        }};

        const depth_target = zsdl.GPUDepthStencilTargetInfo{
            .texture = depth,
            .clear_depth = 1.0,
            .load_op = .clear,
            .store_op = .store,
            .stencil_load_op = .dont_care,
            .stencil_store_op = .dont_care,
            .cycle = true,
            .clear_stencil = 0,
        };

        self.pass = zsdl.beginGPURenderPass(cmd, &color_targets, color_targets.len, &depth_target);
        return true;
    }

    /// Ends the scene render pass, if one is active.
    pub fn end(self: *Renderer) void {
        if (self.pass) |pass| {
            zsdl.endGPURenderPass(pass);
            self.pass = null;
        }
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

            render_meshes.put(handle, gpu) catch @panic("OOM");
        }
    }
});

/// System: in direct mode, publishes the swapchain size before camera matrices
/// are calculated and makes sure the depth target matches.
pub const PrepareTarget = z.System(z.Phase.pre_render, struct {
    pub fn run(
        gfx: z.Resource(*z.Gfx),
        renderer: z.Resource(*Renderer),
    ) void {
        if (!renderer.direct) return;
        if (gfx.swapchain_w == 0 or gfx.swapchain_h == 0) return;
        renderer.scene_w = gfx.swapchain_w;
        renderer.scene_h = gfx.swapchain_h;
        _ = renderer.ensureDepthTarget(gfx, gfx.swapchain_w, gfx.swapchain_h);
    }
});

/// System: opens the scene render pass into the offscreen target.
pub const BeginScene = z.System(RenderPhase.begin, struct {
    pub fn run(
        gfx: z.Resource(*z.Gfx),
        renderer: z.Resource(*Renderer),
    ) void {
        _ = renderer.begin(gfx);
    }
});

/// System: closes the scene render pass.
pub const EndScene = z.System(RenderPhase.end, struct {
    pub fn run(renderer: z.Resource(*Renderer)) void {
        renderer.end();
    }
});

/// Draws every entity that has a `MeshRef` and a `MaterialRef(M)`, in the
/// `RenderPhase.render` subphase.
pub fn DrawMaterial(comptime M: type) type {
    return z.System(RenderPhase.render, struct {
        pub fn run(
            gfx: z.Resource(z.Gfx),
            materials: z.Resource(*z.Assets(M)),
            render_meshes: z.Resource(*RenderMeshes),
            renderer: z.Resource(*Renderer),
            q_camera: z.Query(.{ z.Camera, z.GlobalTransform }, .{}),
            q: z.Query(.{ z.GlobalTransform, MeshRef, MaterialRef(M) }, .{}),
        ) void {
            const cmd = gfx.cmd orelse return;
            const pass = renderer.pass orelse return;

            var camera_it = q_camera.iter();
            defer camera_it.deinit();
            const camera_tuple = camera_it.next() orelse return;
            const camera: *const z.Camera = camera_tuple[0];

            var it = q.iter();
            while (it.next()) |obj| {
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

                const vertex_bindings = [_]zsdl.GPUBufferBinding{.{
                    .buffer = gpu_mesh.vertex_buffer,
                    .offset = 0,
                }};
                const index_binding = zsdl.GPUBufferBinding{
                    .buffer = gpu_mesh.index_buffer,
                    .offset = 0,
                };

                zsdl.bindGPUVertexBuffers(pass, 0, &vertex_bindings, 1);
                zsdl.bindGPUIndexBuffer(pass, &index_binding, .size_32bit);
                zsdl.drawGPUIndexedPrimitives(pass, gpu_mesh.index_count, 1, 0, 0, 0);
            }
        }
    });
}
