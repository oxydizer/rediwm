//! Opt-in test adapter for externally supplied touchpad momentum. No loader
//! work occurs without an explicit absolute library name. The model sees
//! logical pixels that have already been delivered to the one shell target.
const std = @import("std");

pub const Api = struct {
    library: std.DynLib,
    state: *anyopaque,
    destroy: *const fn (*anyopaque) callconv(.c) void,
    reset: *const fn (*anyopaque) callconv(.c) void,
    observe: *const fn (*anyopaque, u64, f64, f64) callconv(.c) void,
    end: *const fn (*anyopaque, u64) callconv(.c) c_int,
    tick: *const fn (*anyopaque, u64, *f64, *f64) callconv(.c) c_int,

    pub fn open(path: []const u8) !Api {
        if (path.len == 0 or path[0] != '/') return error.AbsolutePathRequired;
        var library = try std.DynLib.open(path);
        errdefer library.close();
        const abi = library.lookup(*const fn () callconv(.c) u32, "rediwm_tpp_abi") orelse return error.MissingSymbol;
        if (abi() != 1) return error.UnsupportedAbi;
        const create = library.lookup(*const fn () callconv(.c) ?*anyopaque, "rediwm_tpp_create") orelse return error.MissingSymbol;
        const destroy = library.lookup(@FieldType(Api, "destroy"), "rediwm_tpp_destroy") orelse return error.MissingSymbol;
        const reset = library.lookup(@FieldType(Api, "reset"), "rediwm_tpp_reset") orelse return error.MissingSymbol;
        const observe = library.lookup(@FieldType(Api, "observe"), "rediwm_tpp_observe") orelse return error.MissingSymbol;
        const end = library.lookup(@FieldType(Api, "end"), "rediwm_tpp_end") orelse return error.MissingSymbol;
        const tick = library.lookup(@FieldType(Api, "tick"), "rediwm_tpp_tick") orelse return error.MissingSymbol;
        return .{ .library = library, .state = create() orelse return error.CreateFailed, .destroy = destroy, .reset = reset, .observe = observe, .end = end, .tick = tick };
    }

    pub fn deinit(self: *Api) void {
        self.destroy(self.state);
        self.library.close();
    }
};

/// The identity of the physical pad, current seat/layout, popup incarnation
/// and exact retained widget tree. Pointer motion also revokes the lease.
pub const Scope = struct {
    device: usize,
    epoch: u64,
    layout: u64,
    popup: u64,
    tree: u64,
    geometry: u64,
    panel: u32,
    x: i32,
    y: i32,

    pub fn matches(self: Scope, other: Scope) bool {
        return std.meta.eql(self, other);
    }
};

/// Libinput can end one axis before another. Keep the raw contact's axis
/// occupancy even when DWT suppresses the sequence, so a new target cannot
/// inherit the tail of that same gesture. Index 0 is vertical, index 1 horizontal.
pub const Frame = struct {
    before: u2,
    after: u2,
    values: [2]?f64,

    pub fn from(before: u2, values: [2]?f64) Frame {
        var after = before;
        inline for (0..2) |i| {
            if (values[i]) |value| {
                const bit: u2 = @as(u2, 1) << i;
                if (value == 0) after &= ~bit else after |= bit;
            }
        }
        return .{ .before = before, .after = after, .values = values };
    }

    pub fn begins(self: Frame) bool {
        return self.before == 0 and self.after != 0;
    }

    pub fn ends(self: Frame) bool {
        return self.before != 0 and self.after == 0;
    }

    pub fn admitted(self: Frame, axes: [2]bool) bool {
        var present = false;
        for (self.values, axes) |value, allowed| {
            if (value) |delta| {
                present = true;
                if (!allowed or !std.math.isFinite(delta)) return false;
            }
        }
        return present;
    }
};

/// The ABI supplies its final delta even when a tick ends. Reject non-finite
/// or implausible output rather than narrowing it into a widget coordinate.
pub fn validTick(status: c_int, dx: f64, dy: f64) bool {
    return (status == 0 or status == 1) and std.math.isFinite(dx) and std.math.isFinite(dy) and dx == 0 and @abs(dy) <= 4096;
}

test "a raw finger sequence ends only after both axes stop and cannot be partially admitted" {
    const t = std.testing;
    const first = Frame.from(0, .{ 2, 3 });
    try t.expect(first.begins() and !first.ends());
    try t.expect(first.admitted(.{ true, true }));
    try t.expect(!first.admitted(.{ true, false }));
    const partial = Frame.from(first.after, .{ 0, null });
    try t.expect(!partial.begins() and !partial.ends());
    try t.expect(partial.admitted(.{ true, false }));
    const last = Frame.from(partial.after, .{ null, 0 });
    try t.expect(last.ends());
    try t.expect(!Frame.from(0, .{ 0, 0 }).ends());
    try t.expect(!Frame.from(0, .{ std.math.nan(f64), null }).admitted(.{ true, false }));
}

test "scope rejects a new device, epoch, layout, panel, popup, tree, geometry or pointer location" {
    const t = std.testing;
    const scope: Scope = .{ .device = 1, .epoch = 2, .layout = 3, .popup = 4, .tree = 5, .geometry = 6, .panel = 1, .x = 7, .y = 8 };
    try t.expect(scope.matches(scope));
    inline for (.{ "device", "epoch", "layout", "popup", "tree", "geometry", "panel", "x", "y" }) |name| {
        var changed = scope;
        @field(changed, name) += 1;
        try t.expect(!scope.matches(changed));
    }
}

test "loader refuses an implicit search and invalid tick output is fail closed" {
    const t = std.testing;
    try t.expectError(error.AbsolutePathRequired, Api.open(""));
    try t.expectError(error.AbsolutePathRequired, Api.open("librediwm_tpp.so"));
    try t.expect(validTick(0, 0, 1.25));
    try t.expect(validTick(1, 0, -2));
    try t.expect(!validTick(-1, 0, 1));
    try t.expect(!validTick(1, 1, 1));
    try t.expect(!validTick(1, 0, std.math.inf(f64)));
    try t.expect(!validTick(1, 0, 4097));
}
