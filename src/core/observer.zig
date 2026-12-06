//! Observers: flecs observer wrappers with per-entity callbacks.
//!
//! `Observer(S)` wraps a struct with a `run` function, like `System`,
//! but instead of iterating query results flecs calls `run` once per matched
//! entity whenever the declared event fires. The event is declared by a
//! `z.On(...)` parameter (Bevy-style triggers):
//!
//! ```zig
//! pub const OnHealthGone = z.Observer(struct {
//!     pub fn run(
//!         e: z.Entity,
//!         health: *Health,
//!         trigger: z.On(z.Delete(Health)),
//!     ) void {
//!         // Deleted component data is still readable here; `e` is the
//!         // deleted entity. (flecs 4.1.5 has no delete event — deletion
//!         // emits OnRemove, see docs/observer-spike.md.)
//!     }
//! });
//! ```
//!
//! `run` parameters, following the same rules as `System`:
//! - exactly one `z.On(...)` trigger parameter is required; it also carries
//!   the matched entity as `trigger.entity`, so `run(ecs, trigger)` is enough
//!   when only the entity is needed;
//! - `*z.Ecs` / `*zflecs.world_t` are passed through;
//! - pointers to `RESOURCE` singletons are bound at registration;
//! - other types with `init(world)` are initialized once;
//! - `z.Entity` receives the matched entity;
//! - component parameters (`T`, `*T`, `*const T`, `?T`, `?*T`,
//!   `?*const T`) are read per entity from the live flecs iterator.
//!
//! Optional registration flags: declare `pub const OBSERVER_FLAGS = .{
//! .global = true, .yield_existing = true };` on the struct.
//!
//! Zig rejects unused function parameters, so a `run` that does not need the
//! trigger must consume it (`_ = trigger;`).
//!
//! flecs 4.1.5 caveat: `OnAdd` is emitted before the new component value is
//! written, so component parameters read uninitialized data during an add.
//! `OnSet` fires after the write (and also fires when a component is first
//! added) — prefer `z.On(z.Set(T))` when the callback needs the value.
//!
//! Relationship triggers scope a relationship instead of a component:
//! `z.On(z.RemoveRel(.child_of))` fires when a `ChildOf` pair is removed from
//! an entity, whatever the target. flecs 4.1.5 observers only match the
//! wildcard pair form, and pair terms carry no field data, so the matched
//! entity is the relationship's subject (see docs/observer-spike.md).
//!
//! The generated callback iterates the observer's live `iter_t` (never
//! creating a new query iterator — that would corrupt dispatch) and wraps
//! the body in `defer_begin`/`defer_end` when the world is not already
//! deferred, so callbacks may mutate the world safely.

const std = @import("std");

const zflecs = @import("zflecs");

const ecs_mod = @import("ecs.zig");
const query_mod = @import("query.zig");
const system_mod = @import("system.zig");

/// Entity handle handed to observer `run` functions.
pub const Entity = zflecs.entity_t;

/// Event kind an observer triggers on.
pub const TriggerKind = enum {
    add,
    remove,
    set,
    delete,
};

/// Relationships observable through relationship triggers (`RemoveRel`).
pub const Rel = enum {
    /// The builtin `ChildOf` (parent) relationship.
    child_of,
};

/// Resolves a `Rel` to its flecs relationship entity.
pub fn relEntity(rel: Rel) zflecs.entity_t {
    return switch (rel) {
        .child_of => zflecs.ChildOf,
    };
}

/// Comptime description of an observer trigger, produced by `On(...)`.
pub const Trigger = struct {
    kind: TriggerKind,
    /// Component the trigger scopes; unused when `rel` is set.
    component: type,
    /// Relationship scoped by a relationship trigger (see `RemoveRel`);
    /// registration builds a wildcard pair term from it instead of a plain
    /// component term.
    rel: ?Rel = null,
};

/// How a component parameter receives its value from the iterator.
pub const ParamForm = enum {
    value,
    ptr_mut,
    ptr_const,
    opt_value,
    opt_ptr_mut,
    opt_ptr_const,
};

/// Component parameter description used to build query terms and to read
/// values from the live iterator.
pub const ComponentParam = struct {
    /// Declared parameter type (possibly optional/pointer).
    param_type: type,
    /// Unwrapped component type.
    base: type,
    /// How the parameter receives its value.
    form: ParamForm,
    /// Index of the component's term in the observer query.
    term: usize,
};

/// Runtime type handed to `run` as the trigger parameter: the comptime
/// `TRIGGER` descriptor plus the matched entity.
fn TriggerValue(comptime trigger: Trigger) type {
    return struct {
        pub const TRIGGER = trigger;

        /// The entity the event fired for. For relationship triggers this is
        /// the pair's subject (e.g. the child whose `ChildOf` was removed).
        entity: Entity,
    };
}

fn TriggerType(comptime kind: TriggerKind, comptime T: type) type {
    return TriggerValue(Trigger{ .kind = kind, .component = T });
}

/// Trigger: fires when `T` is added to an entity.
pub fn Add(comptime T: type) type {
    return TriggerType(.add, T);
}

/// Trigger: fires when `T` is removed from an entity.
pub fn Remove(comptime T: type) type {
    return TriggerType(.remove, T);
}

/// Trigger: fires when `T` is set (mutated) on an entity.
pub fn Set(comptime T: type) type {
    return TriggerType(.set, T);
}

/// Trigger: fires when an entity holding `T` is deleted. flecs 4.1.5 has no
/// dedicated delete event (EcsOnDelete is a cleanup trait): deleting an
/// entity emits `OnRemove`, so this maps to it.
pub fn Delete(comptime T: type) type {
    return TriggerType(.delete, T);
}

/// Trigger: fires when the given relationship is removed from an entity,
/// regardless of target. flecs 4.1.5 observers only match the wildcard pair
/// form (`docs/observer-spike.md` Q3), and pair terms carry no field data, so
/// the matched entity is the relationship's subject — e.g. the child whose
/// `ChildOf` was just removed.
pub fn RemoveRel(comptime rel: Rel) type {
    return TriggerValue(Trigger{ .kind = .remove, .component = void, .rel = rel });
}

/// Declares the event an observer `run` fires on: `z.On(z.Set(Transform))`.
/// A bare component type means `z.Add(T)`.
pub fn On(comptime T: type) type {
    if (@typeInfo(T) == .@"struct" and @hasDecl(T, "TRIGGER")) return T;
    if (@typeInfo(T) != .@"struct") {
        @compileError("z.On expects a trigger (z.Add/z.Remove/z.Set/z.Delete/z.RemoveRel) or a component type, got " ++ @typeName(T));
    }
    return Add(T);
}

/// Resolves a trigger kind to its flecs event entity.
pub fn eventEntity(kind: TriggerKind) zflecs.entity_t {
    return switch (kind) {
        .add => zflecs.OnAdd,
        .remove, .delete => zflecs.OnRemove,
        .set => zflecs.OnSet,
    };
}

/// Observer registration flags.
pub const Flags = struct {
    /// Observe every matching entity, not just events on new ones.
    global: bool = false,
    /// Generate events for entities that already match at registration.
    yield_existing: bool = false,
};

/// Generates an observer type from `S`, a struct with a `run` function.
/// Optional registration flags are read from `S.OBSERVER_FLAGS` (see the
/// module header).
pub fn Observer(comptime S: type) type {
    validateFlags(S);

    const RunFn = @TypeOf(S.run);
    if (@typeInfo(RunFn) != .@"fn") {
        @compileError("Observer `" ++ @typeName(S) ++ "` must declare `pub fn run(...)`");
    }
    const param_types = @typeInfo(RunFn).@"fn".param_types;
    const EcsPtr = *ecs_mod.Ecs;

    // -- comptime parameter analysis --------------------------------------
    const Slot = enum { trigger, ecs, world, resource, init_value, entity, component, skip };

    comptime var trig_opt: ?Trigger = null;
    comptime var kinds: [param_types.len]Slot = undefined;
    comptime var comp_params: [param_types.len]ComponentParam = undefined;
    comptime var comp_count: usize = 0;
    comptime var trig_is_param = false;

    inline for (param_types, 0..) |PT_opt, i| {
        const PT = PT_opt orelse {
            kinds[i] = .skip; // comptime-only parameter
            continue;
        };
        if (@typeInfo(PT) == .@"struct" and @hasDecl(PT, "TRIGGER")) {
            if (trig_opt != null) {
                @compileError("Observer `" ++ @typeName(S) ++ "` must declare exactly one z.On(...) parameter");
            }
            trig_opt = PT.TRIGGER;
            kinds[i] = .trigger;
            continue;
        }

        const kind = system_mod.classifyParam(PT, EcsPtr);
        switch (kind) {
            .ecs => kinds[i] = .ecs,
            .world => kinds[i] = .world,
            .resource => kinds[i] = .resource,
            .init_value => kinds[i] = .init_value,
            .entity => kinds[i] = .entity,
            .none => {
                // Component parameter: value, pointer or optional around a
                // component type.
                const field = query_mod.parseQueryField(PT);
                if (@typeInfo(field.component) != .@"struct") {
                    @compileError("Observer parameter `" ++ @typeName(PT) ++
                        "` must be a component, z.Entity, *z.Ecs, a RESOURCE pointer or a type with init(world)");
                }
                kinds[i] = .component;
                comp_params[i] = .{
                    .param_type = PT,
                    .base = field.component,
                    .form = classifyForm(PT),
                    .term = comp_count,
                };
                comp_count += 1;
            },
        }
    }

    if (trig_opt == null) {
        @compileError("Observer `" ++ @typeName(S) ++ "` must declare exactly one z.On(...) parameter");
    }
    const trig = trig_opt.?;

    // The trigger component shares its query term with a component parameter
    // when one declares the same type; otherwise registration appends a term.
    comptime var is_param = false;
    inline for (kinds, comp_params) |kind, cp| {
        if (kind == .component) {
            if (cp.base == trig.component) is_param = true;
        }
    }
    trig_is_param = is_param;

    // NOTE: returned as an anonymous struct literal (not via a named local)
    // so `@typeName` is unique per instantiation — observer entity names
    // hash it, and a shared name would make registration skip duplicates.
    return struct {
        /// Registration marker: types with `OBSERVER` + `run` are observers.
        pub const OBSERVER = {};

        /// Observer registration flags.
        pub const flags: Flags = .{
            .global = flagValue(S, "global"),
            .yield_existing = flagValue(S, "yield_existing"),
        };

        /// Trigger (event kind + scoped component).
        pub const trigger = trig;

        /// Whether the trigger component is already one of the component
        /// parameters; if so, registration does not append an extra query
        /// term for it.
        pub const trigger_is_param = trig_is_param;

        /// Per-parameter slot classification (parallel to `run` params).
        pub const param_kinds = kinds;

        /// Component parameter descriptions (parallel to `run` params; only
        /// valid where `param_kinds[i] == .component`). Term order equals
        /// parameter order.
        pub const component_params = comp_params;

        /// The user's `run` function (registration marker).
        pub const run = S.run;

        const ArgsTuple = std.meta.ArgsTuple(@TypeOf(S.run));
        var args: ArgsTuple = undefined;

        /// Initializes the engine-provided arguments. Called once by
        /// `Ecs.register`; component/entity arguments are filled per entity
        /// inside `callback`. (if/else chain so only the taken branch is
        /// type-checked against the argument tuple field.)
        pub fn init(ecs: anytype) void {
            inline for (param_types, param_kinds, 0..) |PT, kind, i| {
                if (kind == .ecs) {
                    args[i] = ecs;
                } else if (kind == .world) {
                    args[i] = ecs.world;
                } else if (kind == .resource) {
                    const ptr = @typeInfo(PT).pointer;
                    args[i] = if (ptr.attrs.@"const")
                        zflecs.singleton_get(ecs.world, ptr.child).?
                    else
                        zflecs.singleton_get_mut(ecs.world, ptr.child).?;
                } else if (kind == .init_value) {
                    args[i] = PT.init(ecs.world);
                }
            }
        }

        /// Deinitializes any argument type that exposes `deinit`.
        pub fn deinit() void {
            const fields = @typeInfo(ArgsTuple).@"struct";
            inline for (fields.field_names, fields.field_types) |arg_name, arg_type| {
                if (@typeInfo(arg_type) == .@"struct" and @hasDecl(arg_type, "deinit")) {
                    @field(args, arg_name).deinit();
                }
            }
        }

        /// Flecs observer entry point: forwards each matched entity to `S.run`.
        pub fn callback(it: *zflecs.iter_t) callconv(.c) void {
            // Observers may mutate the world. flecs already defers dispatch
            // in most cases; wrap the body when it does not, so mutations
            // flush at a safe point instead of mid-callback.
            if (zflecs.defer_begin(it.world)) {
                defer {
                    _ = zflecs.defer_end(it.world);
                }
            }

            const rows = it.count();
            var row: usize = 0;
            while (row < rows) : (row += 1) {
                inline for (param_kinds, 0..) |kind, i| {
                    if (kind == .trigger) {
                        args[i] = .{ .entity = it.entities_[row] };
                    } else if (kind == .entity) {
                        args[i] = it.entities_[row];
                    } else if (kind == .component) {
                        bindComponent(&args, i, component_params[i], it, row);
                    }
                }
                @call(.auto, S.run, args);
            }
        }
    };
}

fn validateFlags(comptime S: type) void {
    if (!@hasDecl(S, "OBSERVER_FLAGS")) return;
    const F = @TypeOf(S.OBSERVER_FLAGS);
    const info = @typeInfo(F);
    if (info != .@"struct" or info.@"struct".is_tuple) {
        @compileError("OBSERVER_FLAGS must be a struct, e.g. .{ .global = true }");
    }
    inline for (info.@"struct".fields) |field| {
        if (!std.mem.eql(u8, field.name, "global") and
            !std.mem.eql(u8, field.name, "yield_existing"))
        {
            @compileError("Unknown observer flag `" ++ field.name ++ "` (expected `global` or `yield_existing`)");
        }
    }
}

fn flagValue(comptime S: type, comptime name: []const u8) bool {
    if (@hasDecl(S, "OBSERVER_FLAGS") and
        @hasField(@TypeOf(S.OBSERVER_FLAGS), name))
    {
        return @field(S.OBSERVER_FLAGS, name);
    }
    return false;
}

fn classifyForm(comptime PT: type) ParamForm {
    const info = @typeInfo(PT);
    if (info == .optional) {
        const child = info.optional.child;
        if (@typeInfo(child) == .pointer) {
            return if (@typeInfo(child).pointer.attrs.@"const") .opt_ptr_const else .opt_ptr_mut;
        }
        return .opt_value;
    }
    if (info == .pointer) {
        return if (info.pointer.attrs.@"const") .ptr_const else .ptr_mut;
    }
    return .value;
}

/// Fills one component argument from the live iterator.
fn bindComponent(
    args_ptr: anytype,
    comptime arg_index: usize,
    comptime cp: ComponentParam,
    it: *zflecs.iter_t,
    row: usize,
) void {
    const field = zflecs.field(it, cp.base, @intCast(cp.term));
    switch (comptime cp.form) {
        .value => {
            const slice = field orelse @panic("observer component field not materialized");
            args_ptr[arg_index] = slice[row];
        },
        .ptr_mut => {
            const slice = field orelse @panic("observer component field not materialized");
            args_ptr[arg_index] = &slice[row];
        },
        .ptr_const => {
            const slice = field orelse @panic("observer component field not materialized");
            args_ptr[arg_index] = &slice[row];
        },
        .opt_value => {
            args_ptr[arg_index] = if (field) |slice|
                (if (row < slice.len) slice[row] else null)
            else
                null;
        },
        .opt_ptr_mut, .opt_ptr_const => {
            if (field) |slice| {
                if (row < slice.len) {
                    const ptr: *cp.base = &slice[row];
                    args_ptr[arg_index] = if (comptime cp.form == .opt_ptr_mut)
                        ptr
                    else
                        @as(*const cp.base, ptr);
                } else {
                    args_ptr[arg_index] = null;
                }
            } else {
                args_ptr[arg_index] = null;
            }
        },
    }
}

