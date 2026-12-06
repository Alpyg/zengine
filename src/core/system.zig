//! Wraps a plain `run` function into a flecs system with pre-bound arguments.
//!
//! At registration time `init` walks the function's parameters and fills a
//! static argument tuple: `*Ecs` and `*world_t` are passed through, while any
//! other parameter type with an `init(world)` method (resources, queries,
//! event writers) is initialized once. The generated `run` simply forwards the
//! stored tuple to the user function.
//!
//! The first argument is either a top-level `Phase` value or a custom set enum
//! value registered through `Ecs.register` (a type with a `PHASE` marker).

const std = @import("std");

const zflecs = @import("zflecs");

const phase_mod = @import("phase.zig");

/// How one `run` parameter is provided by the engine. Used by observer
/// (`Observer`) argument binding; `System.init` keeps an equivalent
/// if/else chain because Zig only branch-elides direct type comparisons.
pub const ParamKind = enum {
    /// `*z.Ecs`
    ecs,
    /// `*zflecs.world_t`
    world,
    /// Pointer to a `RESOURCE` singleton.
    resource,
    /// A struct type with an `init(world)` method.
    init_value,
    /// `zflecs.entity_t` (observers receive the matched entity).
    entity,
    /// Not engine-provided (components, filters, ...).
    none,
};

/// Classifies one parameter type of a `run` function. `EcsPtr` is the
/// engine `*z.Ecs` type as seen by the caller.
pub fn classifyParam(comptime PT: type, comptime EcsPtr: type) ParamKind {
    if (PT == EcsPtr) return .ecs;
    if (PT == *zflecs.world_t) return .world;
    if (PT == zflecs.entity_t) return .entity;
    if (@typeInfo(PT) == .pointer) {
        const ptr = @typeInfo(PT).pointer;
        if (ptr.size == .one and
            @typeInfo(ptr.child) == .@"struct" and
            @hasDecl(ptr.child, "RESOURCE"))
        {
            return .resource;
        }
        return .none;
    }
    if (@typeInfo(PT) == .@"struct" and @hasDecl(PT, "init")) return .init_value;
    return .none;
}

pub fn System(phase_value: anytype, comptime S: anytype) type {
    const param_types = @typeInfo(@TypeOf(S.run)).@"fn".param_types;

    return struct {
        pub const Name = @typeName(S);

        /// The phase or custom set value this system belongs to.
        pub const phase = phase_value;

        pub fn phaseEntity(ecs: anytype) zflecs.entity_t {
            return phase_mod.resolve(ecs, phase);
        }

        const ArgsTupleType = std.meta.ArgsTuple(@TypeOf(S.run));
        var args_tuple: ArgsTupleType = undefined;

        /// Initializes the argument tuple. Called once by `Ecs.register`.
        pub fn init(ecs: anytype) void {
            inline for (param_types, 0..) |param_type, i| {
                const pt = param_type orelse continue;

                // Systems may ask for the owning `*z.Ecs` or the raw flecs world.
                // Everything else is initialized through its own `init(world)`
                // (e.g. `Resource(T)`, `Query(...)`, `Event(T).Writer`).
                if (pt == @TypeOf(ecs)) {
                    args_tuple[i] = ecs;
                } else if (pt == @TypeOf(ecs.world)) {
                    args_tuple[i] = ecs.world;
                } else if (@typeInfo(pt) == .pointer) {
                    const ptr = @typeInfo(pt).pointer;
                    if (ptr.size != .one) {
                        @compileError("System pointer argument `" ++ @typeName(pt) ++
                            "` must be a single-item pointer");
                    }
                    if (@typeInfo(ptr.child) != .@"struct" or !@hasDecl(ptr.child, "RESOURCE")) {
                        @compileError("System pointer argument `" ++ @typeName(pt) ++
                            "` must point to a RESOURCE type (use z.Resource(...))");
                    }

                    args_tuple[i] = if (ptr.attrs.@"const")
                        zflecs.singleton_get(ecs.world, ptr.child).?
                    else
                        zflecs.singleton_get_mut(ecs.world, ptr.child).?;
                } else if (@typeInfo(pt) == .@"struct" and @hasDecl(pt, "init")) {
                    args_tuple[i] = pt.init(ecs.world);
                }
            }
        }

        /// Deinitializes any argument type that exposes `deinit`.
        pub fn deinit() void {
            const fields = @typeInfo(ArgsTupleType).@"struct";
            inline for (fields.field_names, fields.field_types) |arg_name, arg_type| {
                if (@typeInfo(arg_type) == .@"struct" and @hasDecl(arg_type, "deinit")) {
                    @field(args_tuple, arg_name).deinit();
                }
            }
        }

        /// Flecs system entry point.
        pub fn run(_: *zflecs.iter_t) void {
            @call(.auto, S.run, args_tuple);
        }
    };
}
