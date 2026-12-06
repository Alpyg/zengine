//! Public API surface. Re-exports the vendored libraries, the ECS, the engine
//! modules and their components/resources so demos can `@import("z")` only.

pub const zflecs = @import("zflecs");
pub const zgui = @import("zgui");
pub const zmath = @import("zmath");
pub const zsdl = @import("zsdl");
pub const zstbi = @import("zstbi");

/// Compile-time embedded SPIR-V shaders
pub const shaders = @import("shaders");

/// Dynamic module ABI (`z.hot.ModuleDesc`, `z.hot.descriptor`).
pub const hot = @import("hot/module.zig");

// Ecs
pub const Ecs = @import("core/ecs.zig");
pub const Assets = Ecs.Assets;
pub const Event = Ecs.Event;
pub const Observer = Ecs.Observer;
pub const Parent = Ecs.Parent;
pub const Phase = Ecs.Phase;
pub const Query = Ecs.Query;
pub const Resource = Ecs.Resource;
pub const System = Ecs.System;
pub const With = Ecs.With;
pub const Without = Ecs.Without;

// Observers (`z.Observer(struct { pub fn run(...) void { ... } })`)
const observer = @import("core/observer.zig");
pub const On = observer.On;
pub const Add = observer.Add;
pub const Remove = observer.Remove;
pub const Set = observer.Set;
pub const Delete = observer.Delete;
pub const RemoveRel = observer.RemoveRel;
pub const Rel = observer.Rel;
pub const Entity = observer.Entity;

// Engine namespaces (register with `ecs.register(T)`)
pub const CameraModule = @import("camera.zig");
pub const FpsModule = @import("fps.zig");
pub const GfxModule = @import("gfx.zig");
pub const GuiModule = @import("gui.zig");
pub const InputModule = @import("input.zig");
pub const TimeModule = @import("time.zig");
pub const TransformModule = @import("transform.zig");

// Components and Resources
pub const Camera = CameraModule.Camera;
pub const Fps = FpsModule.Fps;
pub const Gfx = GfxModule.Gfx;
pub const PostRenderPhase = GfxModule.PostRenderPhase;
pub const DirtyGlobalTransform = TransformModule.DirtyGlobalTransform;
pub const GlobalTransform = TransformModule.GlobalTransform;
pub const Input = InputModule.Input;
pub const Name = TransformModule.Name;
pub const Time = TimeModule.Time;
pub const Transform = TransformModule.Transform;

const render = @import("render/render.zig");
pub const Material = render.material.Material;
pub const GpuMesh = render.mesh.GpuMesh;
pub const Mesh = render.mesh.Mesh;
pub const MeshFor = render.mesh.MeshFor;
pub const MaterialRef = render.render_module.MaterialRef;
pub const MeshRef = render.render_module.MeshRef;
pub const RenderMeshes = render.render_module.RenderMeshes;
pub const RenderModule = render.render_module.RenderModule;
pub const RenderPhase = render.render_targets.RenderPhase;
pub const RenderTarget = render.render_targets.RenderTarget;
pub const RenderTargets = render.render_targets.RenderTargets;

// Audio module
const audio = @import("audio.zig");
pub const Audio = audio.Audio;
pub const AudioWith = audio.AudioWith;
pub const AudioSample = audio.Sample;
pub const AudioSamples = audio.Samples;
pub const AudioPhase = audio.Phase;
