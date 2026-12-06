//! Local and world-space transforms for the ECS.
//!
//! `Transform` stores an entity's position, rotation and scale relative to its
//! parent (or to the world when it has no parent). `GlobalTransform` caches the
//! resulting world-space matrix, which is consumed by rendering and camera
//! systems.
//!
//! Propagation is dirty-driven instead of a full per-frame scan. Observers add
//! the zero-sized `DirtyGlobalTransform` tag when a `Transform` is added or
//! set, and when a `ChildOf` relationship is removed (which orphans or
//! reparents the entity); `PropagateParentTransform` (`Phase.post_update`)
//! then recomputes `GlobalTransform` only for tagged entities and marks their
//! children, so the change cascades down the hierarchy.
//!
//! Propagation is eventually consistent: an entity is settled with the parent
//! value that exists when it is visited, so a parent whose `Transform` is set
//! after its children were already processed re-marks them and they settle on
//! the next propagation pass. A hierarchy of depth `n` therefore settles in
//! at most `n + 1` passes after the last write.
//!
//! Writes through `Ecs.add` / `zflecs.set` signal themselves automatically.
//! In-place writes through a mutable query field (e.g.
//! `transform.translation += ...`) are invisible to flecs, so code that does
//! them must signal the change with `zflecs.modified(world, entity, Transform)`
//! to keep `GlobalTransform` up to date.
//!
//! Vectors follow zmath's row-vector convention: a point is transformed as
//! `p' = p * S * R * T`, so the composed local matrix is `S * R * T`. The
//! engine uses a right-handed basis where -Z is forward, +X is right and +Y is
//! up.

const zm = @import("zmath");

const z = @import("root.zig");
const zflecs = @import("zflecs");

/// Component: local transform, relative to its parent.
pub const Transform = struct {
    pub const COMPONENT = {};
    const Self = @This();

    /// Position in parent space.
    translation: zm.Vec = .{ 0, 0, 0, 1 },

    /// Orientation as a unit quaternion.
    rotation: zm.Quat = zm.qidentity(),

    /// Non-uniform scale. Negative scale is not supported by `from_mat`.
    scale: zm.Vec = .{ 1, 1, 1, 1 },

    /// Composes the local-to-parent matrix `S * R * T`.
    pub inline fn mat(self: *const Self) zm.Mat {
        const T = zm.translationV(self.translation);
        const R = zm.quatToMat(self.rotation);
        const S = zm.scalingV(self.scale);

        return zm.mul(S, zm.mul(R, T));
    }

    /// Decomposes a TRS matrix into a `Transform`.
    ///
    /// The scale is read as the length of each of the first three basis rows,
    /// and the translation is read from the last row (`m[3]`). The matrix must
    /// not contain shear, and all scale components must be positive.
    pub inline fn from_mat(m: zm.Mat) Self {
        const scale = zm.f32x4(
            zm.length3(m[0])[0],
            zm.length3(m[1])[0],
            zm.length3(m[2])[0],
            0.0,
        );

        const rotation_mat = zm.Mat{
            m[0] / zm.splat(zm.Vec, scale[0]),
            m[1] / zm.splat(zm.Vec, scale[1]),
            m[2] / zm.splat(zm.Vec, scale[2]),
            .{ 0, 0, 0, 1 },
        };

        return Self{
            .translation = m[3],
            .rotation = zm.quatFromMat(rotation_mat),
            .scale = scale,
        };
    }

    /// Normalized -Z axis of the rotated frame: the direction the entity faces
    /// in parent space. Scale is not applied.
    pub inline fn forward(self: *const Self) zm.Vec {
        return -zm.normalize3(zm.rotate(self.rotation, zm.Vec{ 0, 0, 1, 0 }));
    }

    /// Normalized +X axis of the rotated frame: the entity's right direction in
    /// parent space. Scale is not applied.
    pub inline fn right(self: *const Self) zm.Vec {
        return zm.normalize3(zm.rotate(self.rotation, zm.Vec{ 1, 0, 0, 0 }));
    }

    /// Normalized +Y axis of the rotated frame: the entity's up direction in
    /// parent space. Scale is not applied.
    pub inline fn up(self: *const Self) zm.Vec {
        return zm.normalize3(zm.rotate(self.rotation, zm.Vec{ 0, 1, 0, 0 }));
    }
};

/// Component: an entity's cached world-space transform.
///
/// Written by `PropagateParentTransform`; treated as read-only by consumers
/// such as the renderer and camera. The matrix is a full TRS world matrix, so
/// the accessors decompose it on demand.
pub const GlobalTransform = struct {
    /// Marks this struct as a component for `ecs.register`.
    pub const COMPONENT = {};
    const Self = @This();

    /// World-space TRS matrix. Holds no meaningful value until
    /// `PropagateParentTransform` has run at least once.
    transform: zm.Mat = undefined,

    /// World-space position, taken from the matrix's translation row.
    pub inline fn translation(self: *const Self) zm.Vec {
        return self.transform[3];
    }

    /// World-space orientation, extracted from the matrix with the scale
    /// removed. The result is a quaternion even though it is returned as a
    /// `zm.Vec` (zmath's quaternion type). Assumes a matrix without shear and
    /// with positive scale.
    pub inline fn rotation(self: *const Self) zm.Vec {
        const s = self.scale();
        const rotation_mat = zm.Mat{
            self.transform[0] / zm.splat(zm.Vec, s[0]),
            self.transform[1] / zm.splat(zm.Vec, s[1]),
            self.transform[2] / zm.splat(zm.Vec, s[2]),
            .{ 0, 0, 0, 1 },
        };
        return zm.quatFromMat(rotation_mat);
    }

    /// World-space scale, taken as the length of each of the first three basis
    /// rows.
    pub inline fn scale(self: *const Self) zm.Vec {
        return zm.f32x4(
            zm.length3(self.transform[0])[0],
            zm.length3(self.transform[1])[0],
            zm.length3(self.transform[2])[0],
            0.0,
        );
    }

    /// Normalized world-space -Z axis (forward direction).
    pub inline fn forward(self: *const Self) zm.Vec {
        return -zm.normalize3(self.transform[2]);
    }

    /// Normalized world-space +X axis (right direction).
    pub inline fn right(self: *const Self) zm.Vec {
        return zm.normalize3(self.transform[0]);
    }

    /// Normalized world-space +Y axis (up direction).
    pub inline fn up(self: *const Self) zm.Vec {
        return zm.normalize3(self.transform[1]);
    }
};

/// Component: tag marking an entity's `GlobalTransform` as stale.
///
/// Added by the `MarkTransformDirty` and `InitGlobalTransform` observers when
/// a `Transform` is added or set, by `MarkOrphanDirty` when a `ChildOf`
/// relationship is removed, and by `PropagateParentTransform` for the children
/// of every entity it propagates. The propagation system removes the tag after
/// recomputing the entity's world transform.
pub const DirtyGlobalTransform = struct {
    pub const COMPONENT = {};
};

/// Component: human-readable name attached to an entity.
pub const Name = struct {
    pub const COMPONENT = {};

    /// Borrowed string. The caller must keep the backing memory alive for as
    /// long as the entity holds this component.
    value: []const u8,
};

/// Adds `DirtyGlobalTransform` to `e` unless it is already dirty. flecs adds
/// are idempotent; the check keeps repeat events from queueing redundant
/// operations.
fn markTransformDirty(world: *zflecs.world_t, e: z.Entity) void {
    if (!zflecs.has_id(world, e, zflecs.id(DirtyGlobalTransform))) {
        zflecs.add(world, e, DirtyGlobalTransform);
    }
}

/// Observer: mark `DirtyGlobalTransform` when `Transform` is set. `OnSet`
/// also fires on the first add, so a fresh entity gets its initial
/// propagation.
pub const MarkTransformDirty = z.Observer(struct {
    pub fn run(ecs: *z.Ecs, trigger: z.On(z.Set(Transform))) void {
        markTransformDirty(ecs.world, trigger.entity);
    }
});

/// Observer: give a freshly added `Transform` the `GlobalTransform` the
/// propagation system requires, and mark it for the initial propagation.
/// `OnAdd` fires before the value is written, but the callback only adds
/// tags and never reads `Transform`.
pub const InitGlobalTransform = z.Observer(struct {
    pub fn run(ecs: *z.Ecs, trigger: z.On(z.Add(Transform))) void {
        const e = trigger.entity;
        if (!zflecs.has_id(ecs.world, e, zflecs.id(GlobalTransform))) {
            zflecs.add(ecs.world, e, GlobalTransform);
        }
        markTransformDirty(ecs.world, e);
    }
});

/// Observer: when a `ChildOf` relationship is removed the entity is orphaned
/// or reparented — mark it dirty so it re-settles under its new or absent
/// parent. Deleting a parent deletes its children with it, so there is no
/// orphan to re-settle in that case.
pub const MarkOrphanDirty = z.Observer(struct {
    pub fn run(ecs: *z.Ecs, trigger: z.On(z.RemoveRel(.child_of))) void {
        markTransformDirty(ecs.world, trigger.entity);
    }
});

/// Marks all direct children of `parent` with `DirtyGlobalTransform` so their
/// world transforms re-settle after the parent changed.
fn markChildrenDirty(world: *zflecs.world_t, parent: z.Entity) void {
    var it = zflecs.children(world, parent);
    while (zflecs.children_next(&it)) {
        const rows: usize = @intCast(it.count());
        for (0..rows) |row| {
            zflecs.add(world, it.entities_[row], DirtyGlobalTransform);
        }
    }
}

/// System: recomputes `GlobalTransform` for entities tagged
/// `DirtyGlobalTransform` and, when present, composes it from the parent's
/// value reached through zflecs' `ChildOf` cascade. After propagating an
/// entity it removes the tag and marks its children dirty, so the change
/// cascades down the hierarchy.
///
/// Runs in `Phase.post_update`, after gameplay systems have updated local
/// transforms and before rendering reads world transforms. Propagation is
/// eventually consistent: an entity is settled with the parent value that
/// exists when it is visited, so a parent set after its children were already
/// processed re-marks them and they settle on the next pass.
pub const PropagateParentTransform = z.System(z.Phase.post_update, struct {
    pub fn run(
        q: z.Query(.{ z.Transform, *z.GlobalTransform, ?z.Parent(z.GlobalTransform) }, .{z.With(z.DirtyGlobalTransform)}),
        ecs: *z.Ecs,
    ) void {
        var it = q.iter();
        while (it.next()) |transforms| {
            const transform: *const z.Transform, var global: *z.GlobalTransform, const parent: ?*const z.GlobalTransform = transforms;
            const e = it.entity();

            if (parent) |p| {
                global.transform = zm.mul(p.transform, transform.mat());
            } else {
                global.transform = transform.mat();
            }

            zflecs.remove(ecs.world, e, DirtyGlobalTransform);
            markChildrenDirty(ecs.world, e);
        }
    }
});
