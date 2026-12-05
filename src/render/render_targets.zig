//! Per-camera render targets: the `RenderTarget` component declaring where a
//! camera draws, the `RenderTargets` resource owning the GPU color/depth
//! textures, and the `ClearTargets` system that clears offscreen targets once
//! per frame.
//!
//! A camera is an entity with `Camera` and `RenderTarget`. Each frame every
//! material's draw system walks all cameras and opens a render pass on that
//! camera's target (an offscreen texture pair or the swapchain). Offscreen
//! targets are cleared by `ClearTargets` here; later passes `.load` instead of
//! re-clearing.

const std = @import("std");

const zsdl = @import("zsdl");
const zflecs = @import("zflecs");

const z = @import("../root.zig");

/// Subphases inside `Phase.render`, chained in this order.
pub const RenderPhase = enum {
    pub const PHASE = .{ .parent = z.Phase.render };

    /// Clears every offscreen render target.
    begin,
    /// Opaque geometry draws.
    render,
    /// Blended draws.
    transparent,
};

/// Component on a camera entity: where that camera draws to.
pub const RenderTarget = struct {
    pub const COMPONENT = {};

    pub const Kind = enum {
        /// Draw straight into the swapchain. With several direct cameras
        /// only the first one's output reaches the screen; the rest load
        /// on top of it.
        direct,
        /// Draw into an offscreen color/depth pair owned by `RenderTargets`.
        offscreen,
    };

    kind: Kind = .offscreen,

    /// Offscreen resolution. `0` falls back to the swapchain size.
    width: u32 = 0,
    height: u32 = 0,
};

/// GPU color/depth targets for camera entities, keyed by entity. Created on
/// demand by `beginPass` when a camera draws.
pub const RenderTargets = struct {
    pub const RESOURCE = {};

    pub const Target = struct {
        /// Color target. `null` for direct targets (the swapchain is used).
        color: ?*zsdl.GPUTexture = null,
        depth: *zsdl.GPUTexture = undefined,
        /// Stable storage for the ImGui texture id (offscreen targets only).
        binding: ?*zsdl.GPUTextureSamplerBinding = null,
        w: u32 = 0,
        h: u32 = 0,
        /// True once the target has been cleared this frame; later passes
        /// `.load` instead of clearing again.
        cleared: bool = false,
    };

    map: std.AutoHashMapUnmanaged(zflecs.entity_t, Target) = .{},
    allocator: std.mem.Allocator,

    pub fn init(ecs: *z.Ecs) RenderTargets {
        return .{ .allocator = ecs.allocator };
    }

    pub fn deinit(self: *RenderTargets, ecs: *z.Ecs) void {
        const gfx: *const z.Gfx = z.zflecs.singleton_get(ecs.world, z.Gfx).?;
        var it = self.map.valueIterator();
        while (it.next()) |t| {
            if (t.color) |color| zsdl.releaseGPUTexture(gfx.device, color);
            zsdl.releaseGPUTexture(gfx.device, t.depth);
            if (t.binding) |binding| self.allocator.destroy(binding);
        }
        self.map.deinit(self.allocator);
    }

    /// Resolves the resolution a render target draws at: the configured
    /// offscreen size, or the swapchain size when unset or direct.
    pub fn sizeOf(gfx: *z.Gfx, target: RenderTarget) [2]u32 {
        if (target.kind == .offscreen and target.width > 0 and target.height > 0) {
            return .{ target.width, target.height };
        }
        return .{ gfx.swapchain_w, gfx.swapchain_h };
    }

    /// ImGui texture binding for a camera's offscreen target. The SDL3 GPU
    /// backend treats ImTextureID as a pointer to a `GPUTextureSamplerBinding`.
    pub fn bindingFor(self: *RenderTargets, entity: zflecs.entity_t) ?*zsdl.GPUTextureSamplerBinding {
        const t = self.map.getPtr(entity) orelse return null;
        if (t.color == null) return null;
        return t.binding;
    }

    /// Ensures the GPU targets for a camera exist at the requested size,
    /// recreating them when the size changes. Returns null on allocation
    /// failure or a zero-sized resolution.
    ///
    /// Idempotent: callers that consume a target's binding (e.g. the editor
    /// drawing it as an ImGui image) should call this before grabbing the
    /// binding, so the binding is never freed between capture and use.
    pub fn ensure(self: *RenderTargets, gfx: *z.Gfx, entity: zflecs.entity_t, target: RenderTarget) ?*Target {
        const size = RenderTargets.sizeOf(gfx, target);
        if (size[0] == 0 or size[1] == 0) return null;

        if (self.map.getPtr(entity)) |existing| {
            if (existing.w == size[0] and existing.h == size[1]) return existing;
            releaseTarget(gfx, self.allocator, existing);
            _ = self.map.remove(entity);
        }

        var t = Target{};

        if (target.kind == .offscreen) {
            t.binding = self.allocator.create(zsdl.GPUTextureSamplerBinding) catch return null;
            t.binding.?.* = .{ .texture = undefined, .sampler = undefined };

            t.color = createTexture(gfx, &.{
                .type = .texturetype_2d,
                .format = gfx.swapchain_format,
                .usage = .{ .color_target = true, .sampler = true },
                .width = size[0],
                .height = size[1],
                .layer_count_or_depth = 1,
                .num_levels = 1,
                .sample_count = .samplecount_1,
            }) orelse {
                self.allocator.destroy(t.binding.?);
                return null;
            };

            const sampler = zsdl.createGPUSampler(gfx.device, &.{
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
                zsdl.releaseGPUTexture(gfx.device, t.color.?);
                self.allocator.destroy(t.binding.?);
                return null;
            };

            t.binding.?.texture = t.color.?;
            t.binding.?.sampler = sampler;
        }

        t.depth = createTexture(gfx, &.{
            .type = .texturetype_2d,
            .format = z.Gfx.depth_format,
            .usage = .{ .depth_stencil_target = true },
            .width = size[0],
            .height = size[1],
            .layer_count_or_depth = 1,
            .num_levels = 1,
            .sample_count = .samplecount_1,
        }) orelse {
            if (t.color) |color| zsdl.releaseGPUTexture(gfx.device, color);
            if (t.binding) |binding| self.allocator.destroy(binding);
            return null;
        };

        t.w = size[0];
        t.h = size[1];

        self.map.put(self.allocator, entity, t) catch {
            releaseTarget(gfx, self.allocator, &t);
            return null;
        };
        return self.map.getPtr(entity);
    }

    /// Opens a render pass for a camera's target. Direct cameras draw into
    /// the swapchain; the first direct pass of the frame clears it and later
    /// ones load on top. Offscreen targets are cleared by `ClearTargets` and
    /// loaded here.
    pub fn beginPass(
        self: *RenderTargets,
        gfx: *z.Gfx,
        entity: zflecs.entity_t,
        target: RenderTarget,
    ) ?*zsdl.GPURenderPass {
        const cmd = gfx.cmd orelse return null;
        const t = self.ensure(gfx, entity, target) orelse return null;

        var color = if (target.kind == .direct)
            colorTargetInfo(gfx.swapchain_texture orelse return null, gfx.clear_color, gfx.swapchain_cleared)
        else
            colorTargetInfo(t.color.?, gfx.clear_color, t.cleared);
        if (target.kind == .direct) gfx.swapchain_cleared = true;

        const depth = depthTargetInfo(t.depth, t.cleared);
        t.cleared = true;

        return zsdl.beginGPURenderPass(cmd, &color, 1, &depth);
    }
};

/// Color target info for a texture that was already cleared (or not) this
/// frame.
fn colorTargetInfo(color: *zsdl.GPUTexture, clear_color: zsdl.FColor, cleared: bool) zsdl.GPUColorTargetInfo {
    return .{
        .texture = color,
        .mip_level = 0,
        .layer_or_depth_plane = 0,
        .clear_color = clear_color,
        .load_op = if (cleared) .load else .clear,
        .store_op = .store,
        .cycle = !cleared,
    };
}

/// Depth target info for a texture that was already cleared (or not) this
/// frame.
fn depthTargetInfo(depth: *zsdl.GPUTexture, cleared: bool) zsdl.GPUDepthStencilTargetInfo {
    return .{
        .texture = depth,
        .clear_depth = 1.0,
        .load_op = if (cleared) .load else .clear,
        .store_op = .store,
        .stencil_load_op = .dont_care,
        .stencil_store_op = .dont_care,
        .cycle = !cleared,
        .clear_stencil = 0,
    };
}

/// System: clears every offscreen render target once per frame so per-material
/// passes can `.load` instead of clearing again. Direct targets are marked
/// uncleared; their first pass of the frame clears them. Targets whose
/// camera entity no longer has a `RenderTarget` are released.
pub const ClearTargets = z.System(RenderPhase.begin, struct {
    pub fn run(
        ecs: *z.Ecs,
        gfx: z.Resource(*z.Gfx),
        targets: z.Resource(*RenderTargets),
    ) void {
        // Drop targets of dead or re-tagged cameras.
        var map_it = targets.map.iterator();
        while (map_it.next()) |entry| {
            const alive = z.zflecs.get(ecs.world, entry.key_ptr.*, RenderTarget) != null;
            if (!alive) {
                releaseTarget(gfx, targets.allocator, entry.value_ptr);
                _ = targets.map.remove(entry.key_ptr.*);
            }
        }

        const cmd = gfx.cmd orelse return;

        var it = targets.map.valueIterator();
        while (it.next()) |t| {
            if (t.color == null) {
                t.cleared = false;
                continue;
            }

            const color = colorTargetInfo(t.color.?, gfx.clear_color, false);
            const depth = depthTargetInfo(t.depth, false);

            const pass = zsdl.beginGPURenderPass(cmd, &color, 1, &depth);
            zsdl.endGPURenderPass(pass);
            t.cleared = true;
        }
    }
});

fn createTexture(gfx: *z.Gfx, desc: *const zsdl.GPUTextureCreateInfo) ?*zsdl.GPUTexture {
    const texture = zsdl.createGPUTexture(gfx.device, desc) catch {
        std.log.err("createGPUTexture failed: {s}", .{zsdl.getError() orelse "unknown"});
        return null;
    };
    return texture;
}

fn releaseTarget(gfx: *z.Gfx, allocator: std.mem.Allocator, t: *RenderTargets.Target) void {
    if (t.color) |color| zsdl.releaseGPUTexture(gfx.device, color);
    zsdl.releaseGPUTexture(gfx.device, t.depth);
    if (t.binding) |binding| allocator.destroy(binding);
}