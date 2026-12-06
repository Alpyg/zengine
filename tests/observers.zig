//! Observer facade tests. Uses the engine like a consumer: `@import("z")`
//! only. Semantics follow docs/observer-spike.md (no delete event in flecs
//! 4.1.5; `z.Delete` maps to OnRemove; deleting an observer entity
//! finalizes it).

const std = @import("std");
const z = @import("z");

fn newEcs() *z.Ecs {
    const ecs = z.Ecs.init(std.testing.allocator);
    return ecs;
}

test "observer fires on component add with correct count" {
    const state = struct { var hits: u32 = 0; };

    const E = struct {
        pub const Pos = struct {
            pub const COMPONENT = {};
            x: i32 = 0,
        };

        // NOTE: flecs 4.1.5 emits OnAdd before the new value is written, so
        // component params are unreliable here; use z.On(z.Set(T)) to read
        // data (OnSet also fires on add, after the write).
        pub const WatchPos = z.Observer(struct {
            pub fn run(e: z.Entity, trigger: z.On(z.Add(Pos))) void {
                _ = e;
                _ = trigger;
                state.hits += 1;
            }
        });
    };

    var ecs = newEcs();
    defer ecs.deinit();
    _ = ecs.register(E);

    state.hits = 0;
    const a = ecs.new("a");
    _ = ecs.add(a, E.Pos{ .x = 7 });
    try std.testing.expectEqual(@as(u32, 1), state.hits);

    // A second entity fires again; counts are per invocation.
    const b = ecs.new("b");
    _ = ecs.add(b, E.Pos{ .x = 3 });
    try std.testing.expectEqual(@as(u32, 2), state.hits);
}

test "OnSet scoped to one component fires only for that component's sets" {
    const state = struct { var vel_sets: u32 = 0; };

    const E = struct {
        pub const Pos = struct {
            pub const COMPONENT = {};
            x: i32 = 0,
        };
        pub const Vel = struct {
            pub const COMPONENT = {};
            x: i32 = 0,
        };

        pub const WatchVel = z.Observer(struct {
            pub fn run(v: *Vel, trigger: z.On(z.Set(Vel))) void {
                _ = v;
                _ = trigger;
                state.vel_sets += 1;
            }
        });
    };

    var ecs = newEcs();
    defer ecs.deinit();
    _ = ecs.register(E);

    state.vel_sets = 0;
    const e = ecs.new("e");

    // Adding Pos must not fire; setting Pos repeatedly must not fire.
    _ = ecs.add(e, E.Pos{ .x = 1 });
    _ = zflecs_set(ecs, e, E.Pos, .{ .x = 2 });
    _ = zflecs_set(ecs, e, E.Pos, .{ .x = 3 });
    try std.testing.expectEqual(@as(u32, 0), state.vel_sets);

    // flecs also emits OnSet when a component is first added, so the first
    // Vel add fires once; every later set fires again.
    _ = ecs.add(e, E.Vel{ .x = 10 });
    try std.testing.expectEqual(@as(u32, 1), state.vel_sets);
    _ = zflecs_set(ecs, e, E.Vel, .{ .x = 11 });
    _ = zflecs_set(ecs, e, E.Vel, .{ .x = 12 });
    try std.testing.expectEqual(@as(u32, 3), state.vel_sets);
}

fn zflecs_set(ecs: *z.Ecs, entity: z.zflecs.entity_t, comptime T: type, val: T) void {
    _ = z.zflecs.set(ecs.world, entity, T, val);
}

test "delete observer: component values readable, entity correct" {
    const state = struct {
        var last_entity: z.zflecs.entity_t = 0;
        var last_hp: u32 = 0;
        var hits: u32 = 0;
    };

    const E = struct {
        pub const Health = struct {
            pub const COMPONENT = {};
            hp: u32 = 0,
        };

        pub const WatchDeath = z.Observer(struct {
            pub fn run(e: z.Entity, health: *Health, trigger: z.On(z.Delete(Health))) void {
                _ = trigger;
                state.last_entity = e;
                state.last_hp = health.hp;
                state.hits += 1;
            }
        });
    };

    var ecs = newEcs();
    defer ecs.deinit();
    _ = ecs.register(E);

    state.hits = 0;
    const e = ecs.new("doomed");
    _ = ecs.add(e, E.Health{ .hp = 42 });
    try std.testing.expectEqual(@as(u32, 0), state.hits);

    z.zflecs.delete(ecs.world, e);
    try std.testing.expectEqual(@as(u32, 1), state.hits);
    try std.testing.expectEqual(e, state.last_entity);
    try std.testing.expectEqual(@as(u32, 42), state.last_hp);
}

test "observer may mutate the world (defer wrapping)" {
    const state = struct {
        var victim: z.zflecs.entity_t = 0;
        var fresh: z.zflecs.entity_t = 0;
        var hits: u32 = 0;
    };

    const E = struct {
        pub const Health = struct {
            pub const COMPONENT = {};
            hp: u32 = 0,
        };
        pub const Marker = struct {
            pub const COMPONENT = {};
        };
        pub const Vel = struct {
            pub const COMPONENT = {};
            x: i32 = 0,
        };

        // Mutates during dispatch: adds a tag + component to a fresh
        // entity and deletes another entity. Safe because the callback
        // body is defer-wrapped. NOTE: do not add/remove components on
        // the event's own entity — flecs 4.1.5 aborts on same-entity
        // table transitions mid-event.
        pub const Mutator = z.Observer(struct {
            pub fn run(e: z.Entity, ecs_: *z.Ecs, trigger: z.On(z.Add(Health))) void {
                _ = trigger;
                _ = e;
                state.hits += 1;
                const fresh = z.zflecs.new_entity(ecs_.world, "fresh");
                state.fresh = fresh;
                z.zflecs.add(ecs_.world, fresh, Marker);
                _ = zflecs_set(ecs_, fresh, Vel, .{ .x = 5 });
                z.zflecs.delete(ecs_.world, state.victim);
            }
        });
    };

    var ecs = newEcs();
    defer ecs.deinit();
    _ = ecs.register(E);

    state.hits = 0;
    state.victim = ecs.new("victim");
    _ = ecs.add(state.victim, E.Vel{ .x = 1 });

    const e = ecs.new("main");
    _ = ecs.add(e, E.Health{ .hp = 9 });

    // The observer's mutations flushed when dispatch ended.
    try std.testing.expectEqual(@as(u32, 1), state.hits);
    try std.testing.expect(z.zflecs.has_id(ecs.world, state.fresh, z.zflecs.id(E.Marker)));
    try std.testing.expect(!z.zflecs.is_valid(ecs.world, state.victim));
}

test "two observers on the same event both fire" {
    const state = struct { var a: u32 = 0; var b: u32 = 0; };

    const E = struct {
        pub const Pos = struct {
            pub const COMPONENT = {};
            x: i32 = 0,
        };

        pub const WatchA = z.Observer(struct {
            pub fn run(_: z.Entity, trigger: z.On(z.Add(Pos))) void {
                _ = trigger;
                state.a += 1;
            }
        });
        pub const WatchB = z.Observer(struct {
            pub fn run(_: z.Entity, trigger: z.On(z.Add(Pos))) void {
                _ = trigger;
                state.b += 1;
            }
        });
    };

    var ecs = newEcs();
    defer ecs.deinit();
    _ = ecs.register(E);

    const e = ecs.new("e");
    _ = ecs.add(e, E.Pos{ .x = 1 });
    try std.testing.expectEqual(@as(u32, 1), state.a);
    try std.testing.expectEqual(@as(u32, 1), state.b);
}

test "observer registered in a module scope is removed by deinitModule(.unload)" {
    const state = struct { var hits: u32 = 0; };

    const M = struct {
        pub const Marker = struct {
            pub const COMPONENT = {};
        };

        pub const Watch = z.Observer(struct {
            pub fn run(_: z.Entity, trigger: z.On(z.Remove(Marker))) void {
                _ = trigger;
                state.hits += 1;
            }
        });
    };

    var ecs = newEcs();
    defer ecs.deinit();

    const handle = ecs.beginModule("observer-test");
    _ = ecs.register(M);
    ecs.endModule();

    state.hits = 0;
    const a = ecs.new("a");
    _ = ecs.add(a, M.Marker{});
    z.zflecs.delete(ecs.world, a); // deletion emits OnRemove
    try std.testing.expectEqual(@as(u32, 1), state.hits);

    // Unload deletes the observer entity (spike Q1: this finalizes it).
    ecs.deinitModule(handle, .unload);

    const b = ecs.new("b");
    _ = ecs.add(b, M.Marker{});
    z.zflecs.delete(ecs.world, b);
    try std.testing.expectEqual(@as(u32, 1), state.hits);

    // Re-registering the same observer type under a fresh scope works:
    // the stable name is free again after the entity deletion.
    const handle2 = ecs.beginModule("observer-test-2");
    _ = ecs.register(M);
    ecs.endModule();

    const c = ecs.new("c");
    _ = ecs.add(c, M.Marker{});
    z.zflecs.delete(ecs.world, c);
    try std.testing.expectEqual(@as(u32, 2), state.hits);

    ecs.deinitModule(handle2, .unload);
}

test "observer component params: mutable, const and optional forms" {
    const state = struct {
        var vel_x: i32 = -1;
        var mana: ?u32 = null;
        var hits: u32 = 0;
    };

    const E = struct {
        pub const Pos = struct {
            pub const COMPONENT = {};
            x: i32 = 0,
        };
        pub const Vel = struct {
            pub const COMPONENT = {};
            x: i32 = 0,
        };
        pub const Mana = struct {
            pub const COMPONENT = {};
            mp: u32 = 0,
        };

        pub const Watch = z.Observer(struct {
            pub fn run(
                pos: *Pos, // mutable: writes persist
                vel: *const Vel, // const read
                mana: ?Mana, // optional: null when absent
                trigger: z.On(z.Set(Pos)),
            ) void {
                _ = trigger;
                state.hits += 1;
                state.vel_x = vel.x;
                state.mana = if (mana) |m| m.mp else null;
                pos.x = 101; // absolute write: idempotent across refires
            }
        });
    };

    var ecs = newEcs();
    defer ecs.deinit();
    _ = ecs.register(E);

    // Entity with Pos + Vel, no Mana. OnSet also fires on add, after the
    // value is written (unlike OnAdd, see module docs).
    state.hits = 0;
    const a = ecs.new("a");
    _ = ecs.add(a, .{ E.Vel{ .x = 3 }, E.Pos{ .x = 1 } });
    try std.testing.expect(state.hits >= 1);
    try std.testing.expectEqual(@as(i32, 3), state.vel_x);
    try std.testing.expectEqual(@as(?u32, null), state.mana);
    // Mutable write through the observer persisted.
    const pos = z.zflecs.get(ecs.world, a, E.Pos).?;
    try std.testing.expectEqual(@as(i32, 101), pos.x);

    // Entity with Mana: optional param receives the value.
    state.hits = 0;
    const b = ecs.new("b");
    _ = ecs.add(b, .{ E.Vel{ .x = 5 }, E.Mana{ .mp = 7 }, E.Pos{ .x = 0 } });
    try std.testing.expect(state.hits >= 1);
    try std.testing.expectEqual(@as(?u32, 7), state.mana);
}

test "observer flags and bare On(T) mean OnAdd" {
    const state = struct { var hits: u32 = 0; };

    const E = struct {
        pub const Tag = struct {
            pub const COMPONENT = {};
        };

        pub const OBSERVER_FLAGS = .{ .global = true };

        pub const Bare = z.Observer(struct {
            pub fn run(_: z.Entity, trigger: z.On(Tag)) void {
                _ = trigger;
                state.hits += 1;
            }
        });
    };

    var ecs = newEcs();
    defer ecs.deinit();
    _ = ecs.register(E);

    const e = ecs.new("e");
    _ = ecs.add(e, E.Tag{});
    try std.testing.expectEqual(@as(u32, 1), state.hits);
}
test "trigger carries the matched entity" {
    const state = struct {
        var last: ?z.Entity = null;
        var hits: u32 = 0;
    };

    const E = struct {
        pub const Pos = struct {
            pub const COMPONENT = {};
            x: i32 = 0,
        };

        pub const WatchPos = z.Observer(struct {
            pub fn run(trigger: z.On(z.Add(Pos))) void {
                state.last = trigger.entity;
                state.hits += 1;
            }
        });
    };

    var ecs = newEcs();
    defer ecs.deinit();
    _ = ecs.register(E);

    state.hits = 0;
    state.last = null;

    const a = ecs.new("a");
    _ = ecs.add(a, E.Pos{ .x = 1 });
    try std.testing.expectEqual(@as(u32, 1), state.hits);
    try std.testing.expectEqual(a, state.last.?);

    const b = ecs.new("b");
    _ = ecs.add(b, E.Pos{ .x = 2 });
    try std.testing.expectEqual(@as(u32, 2), state.hits);
    try std.testing.expectEqual(b, state.last.?);
}
