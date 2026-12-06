//! Dirty-marking transform propagation tests. Uses the engine like a
//! consumer: `@import("z")` only. Observers mark `DirtyGlobalTransform`,
//! `PropagateParentTransform` clears it and cascades it to children; the
//! propagation count is observed with a test-only `OnRemove` watcher.

const std = @import("std");
const z = @import("z");
const zflecs = z.zflecs;
const zm = z.zmath;

/// Counts `DirtyGlobalTransform` removals: one per propagated entity.
const PropCounter = struct {
    pub var count: u32 = 0;

    pub const Watch = z.Observer(struct {
        pub fn run(_: z.Entity, trigger: z.On(z.Remove(z.DirtyGlobalTransform))) void {
            _ = trigger;
            count += 1;
        }
    });
};

fn newEcs() *z.Ecs {
    PropCounter.count = 0;
    const ecs = z.Ecs.init(std.testing.allocator);
    _ = ecs.register(z.Phase);
    _ = ecs.register(z.TransformModule);
    _ = ecs.register(PropCounter);
    return ecs;
}

fn isDirty(ecs: *z.Ecs, e: z.Entity) bool {
    return zflecs.has_id(ecs.world, e, zflecs.id(z.DirtyGlobalTransform));
}

fn globalTranslation(ecs: *z.Ecs, e: z.Entity) zm.Vec {
    return zflecs.get(ecs.world, e, z.GlobalTransform).?.translation();
}

fn expectVec(expected: zm.Vec, actual: zm.Vec) !void {
    inline for (0..4) |i| {
        try std.testing.expectEqual(expected[i], actual[i]);
    }
}

/// Progresses until no entity in `entities` is dirty any more. Propagation is
/// eventually consistent, so a cascade may need several passes; the cap keeps
/// a regression from looping forever.
fn settle(ecs: *z.Ecs, entities: []const z.Entity) !void {
    for (0..10) |_| {
        var any_dirty = false;
        for (entities) |e| {
            if (isDirty(ecs, e)) {
                any_dirty = true;
                break;
            }
        }
        if (!any_dirty) return;
        ecs.progress();
    }
    return error.DidNotSettle;
}

test "setting transform marks dirty and one propagation clears it" {
    const ecs = newEcs();
    defer ecs.deinit();

    const e = ecs.new("e");
    _ = ecs.add(e, z.Transform{ .translation = .{ 1, 2, 3, 1 } });

    // The add observer gave the entity its `GlobalTransform` and marked it.
    try std.testing.expect(zflecs.get(ecs.world, e, z.GlobalTransform) != null);
    try std.testing.expect(isDirty(ecs, e));

    ecs.progress();

    try std.testing.expect(!isDirty(ecs, e));
    try std.testing.expectEqual(@as(u32, 1), PropCounter.count);
    try expectVec(.{ 1, 2, 3, 1 }, globalTranslation(ecs, e));
}

test "setting transform twice in one frame propagates once" {
    const ecs = newEcs();
    defer ecs.deinit();

    const e = ecs.new("e");
    _ = ecs.add(e, z.Transform{ .translation = .{ 1, 0, 0, 1 } });
    _ = zflecs.set(ecs.world, e, z.Transform, .{ .translation = .{ 5, 0, 0, 1 } });

    try std.testing.expect(isDirty(ecs, e));

    ecs.progress();

    try std.testing.expect(!isDirty(ecs, e));
    try std.testing.expectEqual(@as(u32, 1), PropCounter.count);
    try expectVec(.{ 5, 0, 0, 1 }, globalTranslation(ecs, e));
}

test "changing the root propagates to all descendants" {
    const ecs = newEcs();
    defer ecs.deinit();

    const root = ecs.new("root");
    _ = ecs.add(root, z.Transform{ .translation = .{ 0, 0, 0, 1 } });
    const child = ecs.new("child");
    _ = ecs.add(child, z.Transform{ .translation = .{ 0, 5, 0, 1 } });
    const grand = ecs.new("grand");
    _ = ecs.add(grand, z.Transform{ .translation = .{ 0, 0, 2, 1 } });

    _ = zflecs.add_pair(ecs.world, child, zflecs.ChildOf, root);
    _ = zflecs.add_pair(ecs.world, grand, zflecs.ChildOf, child);

    const entities = [_]z.Entity{ root, child, grand };
    try settle(ecs, &entities);
    try expectVec(.{ 0, 5, 2, 1 }, globalTranslation(ecs, grand));

    // Move the root: the dirty tag must cascade back down to the grandchild.
    _ = zflecs.set(ecs.world, root, z.Transform, .{ .translation = .{ 100, 0, 0, 1 } });
    try settle(ecs, &entities);

    try expectVec(.{ 100, 0, 0, 1 }, globalTranslation(ecs, root));
    try expectVec(.{ 100, 5, 0, 1 }, globalTranslation(ecs, child));
    try expectVec(.{ 100, 5, 2, 1 }, globalTranslation(ecs, grand));
}

test "removing the parent re-settles the child as root" {
    const ecs = newEcs();
    defer ecs.deinit();

    const parent = ecs.new("parent");
    _ = ecs.add(parent, z.Transform{ .translation = .{ 10, 0, 0, 1 } });
    const child = ecs.new("child");
    _ = ecs.add(child, z.Transform{ .translation = .{ 1, 2, 3, 1 } });
    _ = zflecs.add_pair(ecs.world, child, zflecs.ChildOf, parent);

    const entities = [_]z.Entity{ parent, child };
    try settle(ecs, &entities);
    try expectVec(.{ 11, 2, 3, 1 }, globalTranslation(ecs, child));

    // The relationship observer marks the orphaned child dirty.
    _ = zflecs.remove_pair(ecs.world, child, zflecs.ChildOf, parent);
    try std.testing.expect(isDirty(ecs, child));

    ecs.progress();

    try std.testing.expect(!isDirty(ecs, child));
    try expectVec(.{ 1, 2, 3, 1 }, globalTranslation(ecs, child));
}

test "reparenting re-settles the child under the new parent" {
    const ecs = newEcs();
    defer ecs.deinit();

    const old_parent = ecs.new("old_parent");
    _ = ecs.add(old_parent, z.Transform{ .translation = .{ 10, 0, 0, 1 } });
    const new_parent = ecs.new("new_parent");
    _ = ecs.add(new_parent, z.Transform{ .translation = .{ 0, 0, 100, 1 } });
    const child = ecs.new("child");
    _ = ecs.add(child, z.Transform{ .translation = .{ 1, 2, 3, 1 } });
    _ = zflecs.add_pair(ecs.world, child, zflecs.ChildOf, old_parent);

    const entities = [_]z.Entity{ old_parent, new_parent, child };
    try settle(ecs, &entities);
    try expectVec(.{ 11, 2, 3, 1 }, globalTranslation(ecs, child));

    // Reparenting is remove + add; the removal marks the child dirty.
    _ = zflecs.remove_pair(ecs.world, child, zflecs.ChildOf, old_parent);
    _ = zflecs.add_pair(ecs.world, child, zflecs.ChildOf, new_parent);
    try std.testing.expect(isDirty(ecs, child));

    try settle(ecs, &entities);

    try expectVec(.{ 1, 2, 103, 1 }, globalTranslation(ecs, child));
}

test "in-place transform writes propagate only when signalled" {
    const ecs = newEcs();
    defer ecs.deinit();

    const e = ecs.new("e");
    _ = ecs.add(e, z.Transform{ .translation = .{ 1, 0, 0, 1 } });
    ecs.progress();
    try std.testing.expectEqual(@as(u32, 1), PropCounter.count);

    // An in-place write without a signal is invisible to flecs: no
    // propagation, the world transform stays stale.
    zflecs.get_mut(ecs.world, e, z.Transform).?.translation = .{ 9, 0, 0, 1 };
    ecs.progress();
    try std.testing.expectEqual(@as(u32, 1), PropCounter.count);
    try expectVec(.{ 1, 0, 0, 1 }, globalTranslation(ecs, e));

    // Signalling the change (the `zflecs.modified` contract) re-marks it.
    zflecs.modified(ecs.world, e, z.Transform);
    ecs.progress();
    try std.testing.expectEqual(@as(u32, 2), PropCounter.count);
    try expectVec(.{ 9, 0, 0, 1 }, globalTranslation(ecs, e));
}

test "an entity without transform writes propagates zero times after the first" {
    const ecs = newEcs();
    defer ecs.deinit();

    const e = ecs.new("e");
    _ = ecs.add(e, z.Transform{ .translation = .{ 1, 1, 1, 1 } });

    ecs.progress(); // The one and only propagation.
    try std.testing.expectEqual(@as(u32, 1), PropCounter.count);
    try std.testing.expect(!isDirty(ecs, e));

    for (0..3) |_| ecs.progress();
    try std.testing.expectEqual(@as(u32, 1), PropCounter.count);
    try expectVec(.{ 1, 1, 1, 1 }, globalTranslation(ecs, e));
}
