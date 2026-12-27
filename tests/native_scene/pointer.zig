// Replays relative motion, warps, locks and confinement, on a nested seat and
// on a managed one. Expected hashes were recorded from pointer.c at 49a3a2cd.
const std = @import("std");
const c = @import("native_scene");
const trace = @import("trace.zig");
const expect = std.testing.expect;
const Surface = c.struct_surface;
const Seat = c.struct_seat;
const Server = c.struct_server;
const Rules = c.struct_pointer_rules;
const Region = c.pixman_region32_t;
const Resource = trace.Resource;
const Fixed = c.wl_fixed_t;
const recorded: [2]u64 = .{ 712716287365701976, 2605711391101075557 };

const calls = trace.Log(enum { flush, repaint, activity, motion, constrained, state });
const log = calls.log;
const slots = &trace.slots;

// Parent proxies.
const registry = 0;
const relative = 1;
const lock = 2;
const confine = 3;
const region_proxy = 4;
const pointer = 8;
const window = 9;
const compositor = 10;
// Resource slots.
const region_slot = 3;
const pointer_slot = 6;
const relative_manager = 8;
const warp_manager = 9;
const constraint_manager = 10;
const constraint_slot = 12;
const relative_slot = 16;

var server: Server = undefined;
var seat: Seat = undefined;
var surfaces: [3]Surface = undefined;
var regions: [3]Region = undefined;
var clients: [2]u64 align(16) = undefined;
var held: ?*Rules = null;
var hits = true;
var locks: [4]bool = undefined;
var retirement_target: ?*Surface = null;
var retirement_repicks: usize = 0;

export fn seat_pointer_lock_released(target_seat: *Seat) void {
    if (retirement_target) |target| {
        target_seat.hover = target;
        retirement_repicks += 1;
    }
}

export fn nested_flush(_: *Server) void {
    log(.flush, .{});
}
export fn repaint(_: *Server) void {
    log(.repaint, .{});
}
export fn idle_activity(_: *Seat) void {
    log(.activity, .{});
}
export fn seat_motion(_: ?*anyopaque, _: ?*c.struct_wl_pointer, time: u32, x: Fixed, y: Fixed) void {
    log(.motion, .{ time, x, y });
    seat.x = x;
    seat.y = y;
}
export fn output_contains(_: *const Server, x: f64, y: f64) bool {
    return x >= 0 and y >= 0 and x < 300 and y < 300;
}
export fn surface_local(_: *Surface, _: Fixed, _: Fixed, _: bool, sx: *Fixed, sy: *Fixed) bool {
    sx.* = 0;
    sy.* = 0;
    return hits;
}
export fn rules_ref(rules: ?*Rules) ?*Rules {
    if (rules) |shared| shared.refs += 1;
    return rules;
}
export fn rules_drop(rules: ?*Rules) void {
    const shared = rules orelse return;
    shared.refs -= 1;
    if (shared.refs != 0) return;
    c.pixman_region32_fini(&shared.region);
    std.c.free(shared);
}
export fn wl_display_terminate(_: ?*c.struct_wl_display) void {}

fn publish(_: [*c]Server) callconv(.c) bool {
    return true;
}
fn eventArguments(slot: usize, _: u32) usize {
    return if (slot >= relative_slot) 6 else 0;
}
fn requestArguments(proxy: usize, opcode: u32) usize {
    if (proxy == region_proxy and opcode == c.WL_REGION_ADD) return 4;
    if (proxy == lock and opcode == c.ZWP_LOCKED_POINTER_V1_SET_CURSOR_POSITION_HINT) return 2;
    return 0;
}

fn setup(local: bool) !void {
    trace.reset();
    trace.event_arguments = eventArguments;
    trace.request_arguments = requestArguments;
    trace.interfaces[1..8].* = .{
        &c.zwp_relative_pointer_v1_interface,         &c.zwp_locked_pointer_v1_interface,
        &c.zwp_confined_pointer_v1_interface,         &c.wl_region_interface,
        &c.zwp_relative_pointer_manager_v1_interface, &c.zwp_pointer_constraints_v1_interface,
        &c.wp_pointer_warp_v1_interface,
    };
    server = .{ .publish = publish };
    seat = .{ .server = &server };
    c.wl_list_init(&seat.protocols.receivers);
    c.wl_list_init(&seat.pointers);
    held = null;
    hits = true;
    for (&surfaces, &regions, 0..) |*surface, *region, i| {
        surface.* = .{ .server = &server, .root = surface };
        surface.base = &slots[i].resource;
        surface.visual.box = .{ .x = 20, .y = 30, .width = 100, .height = 90 };
        c.pixman_region32_init_rect(&surface.input, 10, 10, 60, 60);
        c.pixman_region32_init_rect(region, @intCast(i * 20), 0, 30, 80);
        slots[i].data = surface;
        slots[i].resource.client = @ptrCast(&clients[i / 2]);
        slots[region_slot + i].data = region;
    }
    // The last region has a hole, so confinement clamps to one rectangle.
    _ = c.pixman_region32_union_rect(&regions[2], &regions[2], 0, 40, 100, 20);
    for (0..2) |i| {
        slots[pointer_slot + i].data = &seat;
        slots[pointer_slot + i].resource.client = @ptrCast(&clients[i]);
    }
    if (local) {
        try expect(c.pointer_local_init(&seat) and c.pointer_local_init(&seat));
    } else {
        seat.pointer = trace.proxy(c.struct_wl_pointer, pointer);
        seat.protocols.window = trace.proxy(c.struct_wl_surface, window);
        seat.protocols.compositor = trace.proxy(c.struct_wl_compositor, compositor);
        const names = [_][*:0]const u8{ "wl_output", "wp_pointer_warp_v1", "zwp_pointer_constraints_v1", "zwp_relative_pointer_manager_v1", "wp_pointer_warp_v1" };
        for (names, 5..) |name, id| c.pointer_bind(&seat, trace.proxy(c.struct_wl_registry, registry), @intCast(id), name);
    }
    try expect(server.failed == 0 and trace.wire.count(.global) % 3 == 0);
    trace.bindGlobal(&c.zwp_relative_pointer_manager_v1_interface, &clients[0], &seat, 1, relative_manager);
    trace.bindGlobal(&c.wp_pointer_warp_v1_interface, &clients[0], &seat, 1, warp_manager);
    trace.bindGlobal(&c.zwp_pointer_constraints_v1_interface, &clients[0], &seat, 1, constraint_manager);
}

fn constrain(random: std.Random, i: usize) void {
    // A second request on the same surface is an error while the first lives.
    var id: usize = constraint_slot + i;
    if (slots[id].requests != null) id = constraint_slot + 3;
    if (slots[id].requests != null) return;
    const requests = slots[constraint_manager].as(c.struct_zwp_pointer_constraints_v1_interface);
    locks[id - constraint_slot] = random.boolean();
    const create = if (locks[id - constraint_slot]) requests.lock_pointer else requests.confine_pointer;
    const region: Resource = if (random.boolean()) &slots[region_slot + random.uintLessThan(usize, 3)].resource else null;
    create.?(@ptrCast(&clients[i / 2]), &slots[constraint_manager].resource, @intCast(id), surfaces[i].base, &slots[pointer_slot + i / 2].resource, region, 1 + random.uintLessThan(u32, 2));
}

fn edit(random: std.Random, id: usize) void {
    if (slots[id].requests == null) return;
    const resource = &slots[id].resource;
    const region: Resource = if (random.boolean()) &slots[region_slot + random.uintLessThan(usize, 3)].resource else null;
    if (!locks[id - constraint_slot]) return slots[id].as(c.struct_zwp_confined_pointer_v1_interface).set_region.?(null, resource, region);
    const requests = slots[id].as(c.struct_zwp_locked_pointer_v1_interface);
    if (random.boolean()) return requests.set_region.?(null, resource, region);
    requests.set_cursor_position_hint.?(null, resource, random.intRangeAtMost(i32, -3000, 40000), random.intRangeAtMost(i32, -3000, 40000));
}

fn parentEvent(random: std.Random) void {
    const start = random.uintLessThan(u32, 3) != 0;
    if (trace.proxies[lock].alive) {
        const events = trace.listener(c.struct_zwp_locked_pointer_v1_listener, lock);
        (if (start) events.locked else events.unlocked).?(trace.proxies[lock].data, null);
    } else if (trace.proxies[confine].alive) {
        const events = trace.listener(c.struct_zwp_confined_pointer_v1_listener, confine);
        (if (start) events.confined else events.unconfined).?(trace.proxies[confine].data, null);
    }
    if (trace.proxies[relative].alive)
        trace.listener(c.struct_zwp_relative_pointer_v1_listener, relative).relative_motion.?(&seat, null, 0, random.int(u16), 256, -512, 7, random.int(i8));
}

fn step(random: std.Random, local: bool) void {
    const i = random.uintLessThan(usize, 3);
    const surface = &surfaces[i];
    switch (random.uintLessThan(u32, 24)) {
        0...4 => {
            var x: Fixed = random.intRangeAtMost(i32, 0, 40000);
            var y: Fixed = random.intRangeAtMost(i32, 0, 40000);
            const moves = c.pointer_constrain(&seat, &x, &y);
            log(.constrained, .{ moves, x, y });
            if (moves) {
                seat.x = x;
                seat.y = y;
            }
        },
        5, 6 => constrain(random, i),
        7 => {
            const id = constraint_slot + random.uintLessThan(usize, 4);
            if (slots[id].requests != null) trace.wl_resource_destroy(&slots[id].resource);
        },
        8, 9 => edit(random, constraint_slot + random.uintLessThan(usize, 4)),
        10, 11 => if (surface.constraint != null) {
            // A commit applies pending rules; a queued one keeps a reference.
            rules_drop(surface.pointer_rules);
            surface.pointer_rules = rules_ref(surface.pending_rules);
            rules_drop(held);
            held = if (random.boolean()) rules_ref(surface.pending_rules) else null;
        },
        12, 13 => if (!local) parentEvent(random) else c.pointer_relative(&seat, random.int(u40), 1.5, -2, 0.25, 9),
        14 => {
            const id = relative_slot + random.uintLessThan(usize, 2);
            if (slots[id].requests != null) return trace.wl_resource_destroy(&slots[id].resource);
            const requests = slots[relative_manager].as(c.struct_zwp_relative_pointer_manager_v1_interface);
            requests.get_relative_pointer.?(@ptrCast(&clients[id - relative_slot]), &slots[relative_manager].resource, @intCast(id), &slots[pointer_slot + id - relative_slot].resource);
        },
        15 => {
            seat.cursor.child_serial = random.int(u1);
            slots[warp_manager].as(c.struct_wp_pointer_warp_v1_interface).warp_pointer.?(null, null, surface.base, &slots[pointer_slot].resource, random.intRangeAtMost(i32, -9000, 40000), 900, 1);
        },
        16 => if (random.uintLessThan(u32, 4) == 0) slots[i].destroyed(),
        17 => {
            surface.visual.box.x = random.int(i6);
            surface.limited = random.boolean();
            hits = random.uintLessThan(u32, 4) != 0;
        },
        18 => server.publish = if (random.uintLessThan(u32, 4) == 0) null else publish,
        19 => if (!local) {
            seat.pointer = if (random.uintLessThan(u32, 3) == 0) null else trace.proxy(c.struct_wl_pointer, pointer);
            // A real seat drops its constraint before the device goes away.
            if (seat.pointer == null) seat.inside = false;
        },
        20, 21 => {
            seat.hover = if (random.uintLessThan(u32, 5) == 0) null else surface;
            seat.focus = if (random.uintLessThan(u32, 5) == 0) &surfaces[0] else seat.hover;
            seat.inside = seat.pointer != null or local;
            seat.active = true;
        },
        else => switch (random.uintLessThan(u32, 12)) {
            0 => seat.active = random.boolean(),
            1 => server.locker = &server.guard,
            2 => seat.transfer = @ptrCast(&clients),
            3 => seat.grab.target = surface,
            4 => seat.touch.emulating = true,
            else => {
                server.locker = null;
                seat.transfer = null;
                seat.grab.target = null;
                seat.touch.emulating = false;
            },
        },
    }
    c.pointer_sync(&seat);
}

fn record() void {
    log(.state, .{ seat.x, seat.y, seat.protocols.active != null, seat.protocols.relative != null });
    for (&surfaces) |*surface| {
        const pending = surface.pending_rules;
        log(.state, .{ surface.constraint != null, surface.constraint_generation, seat.protocols.active != null and seat.protocols.active == surface.constraint });
        if (pending != null) log(.state, .{ pending.*.refs, pending.*.generation, pending.*.limited, pending.*.hint, pending.*.x });
    }
}

test "pointer protocols replay the recorded order and geometry in both modes" {
    var found: [2]u64 = undefined;
    for ([_]bool{ false, true }, &found) |local, *result| {
        try setup(local);
        var prng = std.Random.DefaultPrng.init(541);
        for (0..40_000) |_| {
            step(prng.random(), local);
            record();
        }
        for (constraint_slot..relative_slot + 2) |id| {
            if (slots[id].requests != null) trace.wl_resource_destroy(&slots[id].resource);
        }
        rules_drop(held);
        try expect(seat.protocols.active == null and seat.protocols.relative == null);
        c.pointer_finish(&seat);
        for (&surfaces, &regions) |*surface, *region| {
            try expect(surface.pointer_rules == null and surface.pending_rules == null);
            c.pixman_region32_fini(&surface.input);
            c.pixman_region32_fini(region);
        }
        result.* = trace.hash;
    }
    try calls.expectComplete();
    for (recorded, found) |expected, hash| try std.testing.expectEqual(expected, hash);
}

test "locked relative pointer forwards independent fractional deltas and full microsecond timestamp exactly once" {
    try setup(true);
    defer {
        for (constraint_slot..relative_slot + 2) |id| {
            if (slots[id].requests != null) trace.wl_resource_destroy(&slots[id].resource);
        }
        c.pointer_finish(&seat);
        for (&surfaces, &regions) |*surface, *region| {
            c.pixman_region32_fini(&surface.input);
            c.pixman_region32_fini(region);
        }
    }
    seat.active = true;
    seat.inside = true;
    seat.hover = &surfaces[0];
    seat.focus = &surfaces[0];
    seat.x = c.wl_fixed_from_int(35);
    seat.y = c.wl_fixed_from_int(45);
    const manager = &slots[constraint_manager].resource;
    const requests = slots[constraint_manager].as(c.struct_zwp_pointer_constraints_v1_interface);
    requests.lock_pointer.?(@ptrCast(&clients[0]), manager, constraint_slot, surfaces[0].base, &slots[pointer_slot].resource, null, c.ZWP_POINTER_CONSTRAINTS_V1_LIFETIME_PERSISTENT);
    const relative_requests = slots[relative_manager].as(c.struct_zwp_relative_pointer_manager_v1_interface);
    relative_requests.get_relative_pointer.?(@ptrCast(&clients[0]), &slots[relative_manager].resource, relative_slot, &slots[pointer_slot].resource);
    // A second client's relative object must receive nothing.
    trace.bindGlobal(&c.zwp_relative_pointer_manager_v1_interface, &clients[1], &seat, 1, 11);
    slots[11].as(c.struct_zwp_relative_pointer_manager_v1_interface).get_relative_pointer.?(@ptrCast(&clients[1]), &slots[11].resource, relative_slot + 1, &slots[pointer_slot + 1].resource);
    try expect(c.pointer_holds_focus(&seat));
    // Two v5+ pointers belong to the focused client; a third is v4, and
    // another client's pointer must receive nothing. No cursor image exists.
    for ([_]usize{ pointer_slot, pointer_slot + 1, constraint_slot + 2, constraint_slot + 3 }, [_]c_int{ 9, 9, 5, 4 }, [_]usize{ 0, 1, 0, 0 }) |id, version, client_index| {
        slots[id].version = version;
        slots[id].resource.client = @ptrCast(&clients[client_index]);
        c.wl_list_insert(&seat.pointers, c.wl_resource_get_link(&slots[id].resource));
    }
    const before = trace.wire.count(.event);
    trace.hash = 0;
    c.pointer_relative(&seat, 0x0000000190abcdef, 1.25, -2.75, -0.5, 3.125);
    const actual = trace.hash;
    try expect(trace.wire.count(.event) == before + 3);
    // Exact protocol event fields, independently specified in 24.8 units.
    // The trace records the six variadic wire arguments as signed C ints.
    trace.hash = 0;
    trace.mix("activity", .{});
    trace.mix("event", .{ relative_slot, c.ZWP_RELATIVE_POINTER_V1_RELATIVE_MOTION });
    for ([_]i32{ 1, @bitCast(@as(u32, 0x90abcdef)), 320, -704, -128, 800 }) |argument|
        trace.mix("argument", .{argument});
    trace.mix("event", .{ constraint_slot + 2, c.WL_POINTER_FRAME });
    trace.mix("event", .{ pointer_slot, c.WL_POINTER_FRAME });
    try std.testing.expectEqual(trace.hash, actual);
    // Multiple relative objects still produce only one frame per pointer.
    relative_requests.get_relative_pointer.?(@ptrCast(&clients[0]), &slots[relative_manager].resource, relative_slot + 2, &slots[pointer_slot].resource);
    const multiple_before = trace.wire.count(.event);
    c.pointer_relative(&seat, 0x0000000190abcdff, 1, 2, 3, 4);
    try expect(trace.wire.count(.event) == multiple_before + 4);
    trace.wl_resource_destroy(&slots[relative_slot + 2].resource);
    var x = seat.x + c.wl_fixed_from_int(8);
    var y = seat.y - c.wl_fixed_from_int(7);
    try expect(!c.pointer_constrain(&seat, &x, &y));
    try expect(seat.x == c.wl_fixed_from_int(35) and seat.y == c.wl_fixed_from_int(45));
    seat.focus = &surfaces[1];
    c.pointer_sync(&seat);
    try expect(seat.protocols.active == null and !c.pointer_holds_focus(&seat));
    const open_before = trace.wire.count(.event);
    c.pointer_relative(&seat, 0x0000000190abce00, 1, 2, 3, 4);
    // An open relative sample must not add a frame before its absolute path.
    try expect(trace.wire.count(.event) == open_before + 1);
    seat.focus = &surfaces[0];
    c.pointer_sync(&seat);
    try expect(c.pointer_holds_focus(&seat));
    // A confirmed lock without a relative listener has nothing to frame.
    trace.wl_resource_destroy(&slots[relative_slot].resource);
    const empty_before = trace.wire.count(.event);
    c.pointer_relative(&seat, 0x0000000190abce01, 1, 2, 3, 4);
    try expect(trace.wire.count(.event) == empty_before);
    slots[0].destroyed();
    try expect(seat.protocols.active == null and !c.pointer_holds_focus(&seat));
}

test "unhinted destruction, parent unlock and nested anchor hint repick before the next relative event" {
    const Retirement = enum { local, parent, nested_hint };
    for ([_]Retirement{ .local, .parent, .nested_hint }) |mode| {
        const local = mode == .local;
        try setup(local);
        defer {
            retirement_target = null;
            for (constraint_slot..relative_slot + 2) |id| {
                if (slots[id].requests != null) trace.wl_resource_destroy(&slots[id].resource);
            }
            c.pointer_finish(&seat);
            for (&surfaces, &regions) |*surface, *region| {
                c.pixman_region32_fini(&surface.input);
                c.pixman_region32_fini(region);
            }
        }
        seat.active = true;
        seat.inside = true;
        seat.hover = &surfaces[0];
        seat.focus = &surfaces[0];
        seat.x = c.wl_fixed_from_int(35);
        seat.y = c.wl_fixed_from_int(45);
        const manager = &slots[constraint_manager].resource;
        slots[constraint_manager].as(c.struct_zwp_pointer_constraints_v1_interface).lock_pointer.?(@ptrCast(&clients[0]), manager, constraint_slot, surfaces[0].base, &slots[pointer_slot].resource, null, c.ZWP_POINTER_CONSTRAINTS_V1_LIFETIME_PERSISTENT);
        if (!local) trace.listener(c.struct_zwp_locked_pointer_v1_listener, lock).locked.?(trace.proxies[lock].data, null);
        try expect(c.pointer_holds_focus(&seat));
        slots[relative_manager].as(c.struct_zwp_relative_pointer_manager_v1_interface).get_relative_pointer.?(@ptrCast(&clients[0]), &slots[relative_manager].resource, relative_slot, &slots[pointer_slot].resource);
        trace.bindGlobal(&c.zwp_relative_pointer_manager_v1_interface, &clients[1], &seat, 1, 11);
        slots[11].as(c.struct_zwp_relative_pointer_manager_v1_interface).get_relative_pointer.?(@ptrCast(&clients[1]), &slots[11].resource, relative_slot + 1, &slots[pointer_slot + 1].resource);
        // The scene now hits another client, although the lock has retained
        // the original hover. A real release must repick now, not on motion.
        retirement_target = &surfaces[2];
        const repicks = retirement_repicks;
        const motions = calls.count(.motion);
        if (mode == .nested_hint) {
            // Commit the existing anchor as the cursor hint. The parent
            // may apply this without sending any new absolute motion.
            slots[constraint_slot].as(c.struct_zwp_locked_pointer_v1_interface).set_cursor_position_hint.?(null, &slots[constraint_slot].resource, c.wl_fixed_from_int(15), c.wl_fixed_from_int(15));
            rules_drop(surfaces[0].pointer_rules);
            surfaces[0].pointer_rules = rules_ref(surfaces[0].pending_rules);
        }
        if (mode == .parent) {
            trace.listener(c.struct_zwp_locked_pointer_v1_listener, lock).unlocked.?(trace.proxies[lock].data, null);
        } else {
            trace.wl_resource_destroy(&slots[constraint_slot].resource);
        }
        try expect(retirement_repicks == repicks + 1 and seat.hover == retirement_target.? and seat.protocols.active == null);
        try expect(calls.count(.motion) == motions and seat.x == c.wl_fixed_from_int(35) and seat.y == c.wl_fixed_from_int(45));
        const before = trace.wire.count(.event);
        trace.hash = 0;
        if (local) {
            c.pointer_relative(&seat, 0x0000000190abcdef, 1.25, -2.75, -0.5, 3.125);
        } else {
            trace.listener(c.struct_zwp_relative_pointer_v1_listener, relative).relative_motion.?(&seat, null, 1, 0x90abcdef, 320, -704, -128, 800);
        }
        const actual = trace.hash;
        try expect(trace.wire.count(.event) == before + 1);
        trace.hash = 0;
        trace.mix("activity", .{});
        trace.mix("event", .{ relative_slot + 1, c.ZWP_RELATIVE_POINTER_V1_RELATIVE_MOTION });
        for ([_]i32{ 1, @bitCast(@as(u32, 0x90abcdef)), 320, -704, -128, 800 }) |argument|
            trace.mix("argument", .{argument});
        try std.testing.expectEqual(trace.hash, actual);
    }
}

test "valid committed local unlock hint keeps the existing position path" {
    try setup(true);
    defer {
        retirement_target = null;
        if (slots[constraint_slot].requests != null) trace.wl_resource_destroy(&slots[constraint_slot].resource);
        c.pointer_finish(&seat);
        for (&surfaces, &regions) |*surface, *region| {
            c.pixman_region32_fini(&surface.input);
            c.pixman_region32_fini(region);
        }
    }
    seat.active = true;
    seat.inside = true;
    seat.hover = &surfaces[0];
    seat.focus = &surfaces[0];
    seat.x = c.wl_fixed_from_int(35);
    seat.y = c.wl_fixed_from_int(45);
    slots[constraint_manager].as(c.struct_zwp_pointer_constraints_v1_interface).lock_pointer.?(@ptrCast(&clients[0]), &slots[constraint_manager].resource, constraint_slot, surfaces[0].base, &slots[pointer_slot].resource, null, c.ZWP_POINTER_CONSTRAINTS_V1_LIFETIME_PERSISTENT);
    slots[constraint_slot].as(c.struct_zwp_locked_pointer_v1_interface).set_cursor_position_hint.?(null, &slots[constraint_slot].resource, c.wl_fixed_from_int(5), c.wl_fixed_from_int(7));
    // Commit the pending hint snapshot, as the transaction path would.
    rules_drop(surfaces[0].pointer_rules);
    surfaces[0].pointer_rules = rules_ref(surfaces[0].pending_rules);
    retirement_target = &surfaces[2];
    const repicks = retirement_repicks;
    const motions = calls.count(.motion);
    trace.wl_resource_destroy(&slots[constraint_slot].resource);
    try expect(retirement_repicks == repicks and calls.count(.motion) == motions + 1);
    try expect(seat.x == c.wl_fixed_from_int(25) and seat.y == c.wl_fixed_from_int(37));
}
