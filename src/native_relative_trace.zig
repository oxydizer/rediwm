// Opt-in, bounded relative pointer diagnostics. The event loop owns all
// observations. Normal operation does not allocate, log or schedule a wake.
const std = @import("std");

pub const Kind = enum {
    source_open,
    source_constrained,
    wire_open,
    wire_constrained,
    absolute_open,
    absolute_constrained,
    absolute_input,
    focus,
    constraint,
};

const Budget = struct {
    counts: [std.enums.values(Kind).len]u64 = @splat(0),
    sequence: u64 = 0,

    fn limit(kind: Kind) u64 {
        return switch (kind) {
            .source_open, .wire_open => 256,
            .source_constrained, .wire_constrained => 1024,
            .absolute_open, .absolute_constrained, .absolute_input, .focus, .constraint => 128,
        };
    }

    fn observe(self: *Budget, kind: Kind) ?u64 {
        const index = @backingInt(kind);
        self.sequence +|= 1;
        self.counts[index] +|= 1;
        return if (self.counts[index] <= limit(kind)) self.sequence else null;
    }
};

pub var enabled = false;
var budget: Budget = .{};

pub fn configure() void {
    enabled = if (std.c.getenv("REDIWM_NATIVE_RELATIVE_TRACE")) |value|
        std.mem.eql(u8, std.mem.span(value), "1")
    else
        false;
    budget = .{};
    if (enabled) std.debug.print("clint-relative-trace enabled=1 fixed_unit=256\n", .{});
}

pub fn report() void {
    if (!enabled) return;
    inline for (std.enums.values(Kind)) |kind| {
        const count = budget.counts[@backingInt(kind)];
        std.debug.print("clint-relative-summary kind={s} count={d} detail={d}\n", .{ @tagName(kind), count, @min(count, Budget.limit(kind)) });
    }
    enabled = false;
}

// Do not trace input on a locked desktop, or ordinary desktop motion with
// no relative-pointer listener. A constraint request can precede a listener.
pub fn allowed(seat: anytype) bool {
    return enabled and seat.server.*.locker == null;
}

pub fn interested(seat: anytype) bool {
    if (!allowed(seat)) return false;
    return seat.protocols.active != null or seat.protocols.receivers.next != &seat.protocols.receivers;
}

pub fn surfaceId(surface: anytype) u64 {
    const value = switch (@typeInfo(@TypeOf(surface))) {
        .optional => surface orelse return 0,
        .pointer => |pointer| if (pointer.size == .c) surface orelse return 0 else surface,
        else => @compileError("expected a surface pointer"),
    };
    return if (value.*.root == null) 0 else value.*.root.*.map_id;
}

pub fn preferredScale(seat: anytype) u32 {
    return if (seat.hover != null) seat.hover.*.preferred_scale else 0;
}

// The physical output containing the pointer, in the same 120ths of a
// scale used by the preferred-scale protocol. The surface value can be zero
// if that client never subscribed to fractional scale.
pub fn outputScale(seat: anytype) u32 {
    const x: i64 = seat.x;
    const y: i64 = seat.y;
    for (seat.server.*.heads[0..seat.server.*.head_count]) |head| {
        const box = head.box;
        const left = @as(i64, box.x) * 256;
        const top = @as(i64, box.y) * 256;
        if (x >= left and x < left + @as(i64, box.width) * 256 and
            y >= top and y < top + @as(i64, box.height) * 256)
            return head.mode.scale;
    }
    return 0;
}

pub fn sourceKind(seat: anytype) Kind {
    return if (seat.protocols.active == null) .source_open else .source_constrained;
}

pub fn absoluteKind(seat: anytype) Kind {
    return if (seat.protocols.active == null) .absolute_open else .absolute_constrained;
}

pub fn wireKind(seat: anytype) Kind {
    return if (seat.protocols.active == null) .wire_open else .wire_constrained;
}

// Each call site checks allowed/interested before collecting any details.
// Format strings are literals and no client strings, keyboard data, device
// names or addresses are recorded.
pub fn note(kind: Kind, comptime format: []const u8, args: anytype) void {
    if (!enabled) return;
    const order = budget.observe(kind) orelse return;
    std.debug.print("clint-relative order={d} kind={s} " ++ format ++ "\n", .{ order, @tagName(kind) } ++ args);
}

test "relative trace caps each class independently and counts omitted samples" {
    var samples: Budget = .{};
    for (0..260) |index| {
        const order = samples.observe(.source_open);
        if (index < 256) {
            try std.testing.expectEqual(@as(u64, @intCast(index + 1)), order.?);
        } else try std.testing.expect(order == null);
    }
    try std.testing.expectEqual(@as(u64, 261), samples.observe(.source_constrained).?);
    for (0..1023) |_| try std.testing.expect(samples.observe(.source_constrained) != null);
    try std.testing.expect(samples.observe(.source_constrained) == null);
    try std.testing.expectEqual(@as(u64, 1286), samples.observe(.wire_constrained).?);
    try std.testing.expectEqual(@as(u64, 260), samples.counts[@backingInt(Kind.source_open)]);
    try std.testing.expectEqual(@as(u64, 1025), samples.counts[@backingInt(Kind.source_constrained)]);
    samples.sequence = std.math.maxInt(u64);
    samples.counts[@backingInt(Kind.constraint)] = std.math.maxInt(u64);
    try std.testing.expect(samples.observe(.constraint) == null);
    try std.testing.expectEqual(std.math.maxInt(u64), samples.sequence);
    try std.testing.expectEqual(std.math.maxInt(u64), samples.counts[@backingInt(Kind.constraint)]);
}

test "relative trace only observes unlocked desktop sessions with a listener or constraint" {
    const List = extern struct { next: [*c]@This() };
    const Server = extern struct { locker: ?*u8 };
    const Protocols = extern struct { active: ?*u8, receivers: List };
    const Seat = extern struct { server: [*c]Server, protocols: Protocols };
    var server: Server = .{ .locker = null };
    var seat: Seat = .{ .server = &server, .protocols = .{ .active = null, .receivers = undefined } };
    seat.protocols.receivers.next = &seat.protocols.receivers;
    enabled = false;
    defer enabled = false;
    try std.testing.expect(!interested(&seat));
    enabled = true;
    try std.testing.expect(!interested(&seat));
    var dummy: u8 = 0;
    seat.protocols.active = &dummy;
    try std.testing.expect(interested(&seat));
    server.locker = &dummy;
    try std.testing.expect(!interested(&seat));
    server.locker = null;
    seat.protocols.active = null;
    var listener: List = .{ .next = null };
    seat.protocols.receivers.next = &listener;
    try std.testing.expect(interested(&seat));
}

test "relative trace surface tokens handle both optional and C pointers" {
    const Surface = extern struct { root: [*c]@This(), map_id: u64 };
    var surface: Surface = .{ .root = null, .map_id = 37 };
    surface.root = &surface;
    const c_ptr: [*c]Surface = &surface;
    const opt_ptr: ?*Surface = &surface;
    try std.testing.expectEqual(@as(u64, 37), surfaceId(c_ptr));
    try std.testing.expectEqual(@as(u64, 37), surfaceId(opt_ptr));
    try std.testing.expectEqual(@as(u64, 37), surfaceId(&surface));
    try std.testing.expectEqual(@as(u64, 0), surfaceId(@as([*c]Surface, null)));
    try std.testing.expectEqual(@as(u64, 0), surfaceId(@as(?*Surface, null)));
}
