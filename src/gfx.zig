//! SDL3 GPU context: owns the device, window, swapchain and the per-frame
//! command buffer. One command buffer is acquired in `Phase.pre_render`, drawn into
//! during `Phase.render`, submitted in `Phase.post_render` and cleaned up in
//! `Phase.last`.

const std = @import("std");
const builtin = @import("builtin");

const zsdl = @import("zsdl");

const z = @import("root.zig");

var window_name: [:0]const u8 = "ZEngine";

/// Subphases inside `Phase.post_render`, chained in this order.
pub const PostRenderPhase = enum {
    pub const PHASE = .{ .parent = z.Phase.post_render };

    /// Swapchain background clear, skipped when a scene pass already cleared
    /// the swapchain this frame (direct mode).
    clear,
    /// ImGui draw-data encoding into the swapchain.
    imgui,
    /// Command-buffer submission.
    submit,
};

pub const Gfx = struct {
    pub const RESOURCE = {};

    /// Format used by all depth-stencil targets.
    pub const depth_format: zsdl.GPUTextureFormat = .d32_float;

    device: *zsdl.GPUDevice = undefined,
    window: *zsdl.Window = undefined,

    /// Command buffer for the current frame; null between frames.
    cmd: ?*zsdl.GPUCommandBuffer = null,

    /// Swapchain texture acquired for the current frame.
    swapchain_texture: ?*zsdl.GPUTexture = null,
    swapchain_format: zsdl.GPUTextureFormat = undefined,
    swapchain_w: u32 = 0,
    swapchain_h: u32 = 0,

    /// Background color used by the swapchain clear system.
    clear_color: zsdl.FColor = .{ .r = 0.12, .g = 0.12, .b = 0.15, .a = 1.0 },
    /// Set by a render pass that cleared the swapchain (direct mode); the
    /// clear system skips the frame in that case.
    swapchain_cleared: bool = false,

    /// Transfer buffers used by asset uploads. They cannot be released until
    /// the command buffer that references them has been submitted.
    deferred_transfer_buffers: std.ArrayListUnmanaged(*zsdl.GPUTransferBuffer) = .empty,

    allocator: std.mem.Allocator = undefined,

    /// Initializes SDL, creates the GPU device and window, claims the window
    /// for the device and registers this as a resource.
    pub fn init(ecs: *z.Ecs) Gfx {
        var self = Gfx{};
        self.allocator = ecs.allocator;

        zsdl.init(.{ .audio = false, .video = true }) catch {
            std.debug.panic("Failed to init sdl: {any}", .{zsdl.getError().?});
        };
        errdefer zsdl.quit();

        const num_drivers = zsdl.getNumGPUDrivers();
        std.log.info("Available GPU drivers: {d}", .{num_drivers});
        var i: i32 = 0;
        while (i < num_drivers) : (i += 1) {
            std.log.info("  Driver {d}: {s}", .{ i, zsdl.getGPUDriver(i) });
        }

        self.device = zsdl.createGPUDevice(.{ .spirv = true }, true, null) catch {
            std.debug.panic("Failed to init Device: {s}", .{zsdl.getError().?});
        };
        self.window = zsdl.createWindow(window_name, 1280, 720, .{
            .vulkan = true,
            // Android is always fullscreen; desktop keeps a normal window so
            // the same renderer can be exercised without a device.
            .fullscreen = builtin.target.abi == .android,
        }) catch {
            std.debug.panic("Failed to init Window: {s}", .{zsdl.getError().?});
        };
        zsdl.claimWindowForGPUDevice(self.device, self.window) catch {
            std.debug.panic("Failed to claim Window for Device: {s}", .{zsdl.getError().?});
        };

        self.swapchain_format = zsdl.getGPUSwapchainTextureFormat(self.device, self.window);

        return self;
    }

    /// Waits for the GPU to go idle, releases deferred transfers and destroys
    /// the window, device and SDL.
    pub fn deinit(self: *Gfx) void {
        zsdl.waitForGPUIdle(self.device) catch {};
        self.releaseDeferredTransfers();
        self.deferred_transfer_buffers.deinit(self.allocator);

        zsdl.releaseWindowFromGPUDevice(self.device, self.window);
        zsdl.destroyWindow(self.window);
        zsdl.destroyGPUDevice(self.device);
        zsdl.quit();
    }

    /// Keeps an upload buffer alive until the current command buffer is
    /// submitted.
    pub fn deferTransferBuffer(self: *Gfx, buffer: *zsdl.GPUTransferBuffer) !void {
        try self.deferred_transfer_buffers.append(self.allocator, buffer);
    }

    /// Releases all deferred transfer buffers. Called after submission.
    pub fn releaseDeferredTransfers(self: *Gfx) void {
        for (self.deferred_transfer_buffers.items) |buffer| {
            zsdl.releaseGPUTransferBuffer(self.device, buffer);
        }
        self.deferred_transfer_buffers.clearRetainingCapacity();
    }
};

/// System: acquires the frame's command buffer and swapchain texture. Skipped
/// swapchain acquisition (e.g. minimized window) yields a zero-sized swapchain.
pub const PreRender = z.System(z.Phase.pre_render, struct {
    pub fn run(gfx: z.Resource(*Gfx)) void {
        gfx.cmd = zsdl.acquireGPUCommandBuffer(gfx.device) catch |err| {
            std.log.err("Could not acquire GPU Command Buffer: {s}", .{@errorName(err)});
            return;
        };

        // Swapchain format can change on resize or surface reconfiguration
        // (esp. Android), so refresh it every frame.
        gfx.swapchain_format = zsdl.getGPUSwapchainTextureFormat(gfx.device, gfx.window);

        zsdl.waitAndAcquireGPUSwapchainTexture(
            gfx.cmd.?,
            gfx.window,
            &gfx.swapchain_texture,
            &gfx.swapchain_w,
            &gfx.swapchain_h,
        ) catch |err| {
            // Happens while the window is minimized or while an Android
            // activity is paused; skip the frame instead of tearing down.
            std.log.warn("Could not acquire swapchain: {s}", .{@errorName(err)});
            zsdl.cancelGPUCommandBuffer(gfx.cmd.?) catch {};
            gfx.cmd = null;
            gfx.swapchain_texture = null;
            gfx.swapchain_w = 0;
            gfx.swapchain_h = 0;
            return;
        };

        gfx.swapchain_cleared = false;
    }
});

/// System: clears the swapchain to `Gfx.clear_color` before ImGui draws into
/// it. Skipped when a scene pass already cleared the swapchain this frame.
pub const Clear = z.System(PostRenderPhase.clear, struct {
    pub fn run(gfx: z.Resource(*z.Gfx)) void {
        if (gfx.swapchain_cleared) return;

        const cmd = gfx.cmd orelse return;
        const texture = gfx.swapchain_texture orelse return;

        const color_target = zsdl.GPUColorTargetInfo{
            .texture = texture,
            .mip_level = 0,
            .layer_or_depth_plane = 0,
            .clear_color = gfx.clear_color,
            .load_op = .clear,
            .store_op = .store,
            .cycle = true,
        };
        const render_pass = zsdl.beginGPURenderPass(
            cmd,
            &[_]zsdl.GPUColorTargetInfo{color_target},
            1,
            null,
        );
        zsdl.endGPURenderPass(render_pass);
    }
});

/// System: submits the frame's command buffer.
pub const Submit = z.System(PostRenderPhase.submit, struct {
    pub fn run(gfx: z.Resource(z.Gfx)) void {
        const cmd = gfx.cmd orelse return;

        _ = zsdl.submitGPUCommandBuffer(cmd) catch {
            std.debug.panic("Could not submit GPU Command Buffer: {s}", .{zsdl.getError().?});
        };
    }
});

/// System: end-of-frame cleanup. Releases deferred transfer buffers and clears
/// per-frame GPU state.
pub const Cleanup = z.System(z.Phase.last, struct {
    pub fn run(gfx: z.Resource(*z.Gfx)) void {
        gfx.releaseDeferredTransfers();
        gfx.cmd = null;
        gfx.swapchain_texture = null;
        gfx.swapchain_cleared = false;
    }
});
