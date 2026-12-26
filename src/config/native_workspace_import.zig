//! Read-only compatibility boundary for an explicit workspace snapshot import.
//! Native does not yet restore the full Classic scene or persist per-head trees.
//! This owns parsed data and late-map claims for a single-output subset. It
//! never applies geometry, changes focus, selects an output or writes a file.
const std = @import("std");
const format = @import("workspace_layout.zig");

pub const max_bytes = 1 << 20;

/// A caller-provided live topology generation and single connected output.
/// The generation must change on topology replacement, even at the same name.
pub const OutputLease = struct {
    head_count: usize,
    name: []const u8,
    generation: u64,
};

pub const Membership = struct {
    workspace: u8,
    order: u64,
};

pub const Claim = union(enum) {
    cancelled,
    unmapped,
    already_claimed,
    unmatched,
    claimed: Membership,
};

pub const Plan = struct {
    allocator: std.mem.Allocator,
    parsed: std.json.Parsed(format.Saved),
    matches: []?u64,
    output_name: []u8,
    output_generation: u64,
    existing: u32 = 0,
    floating: u32 = 0,
    selected: ?u8 = null,
    cancelled: bool = false,

    /// Read from a caller-selected directory and path, with a size bound.
    /// There is no implicit Classic path, fallback, ownership transfer or save.
    /// The caller must verify its live output count/name before admission.
    pub fn load(a: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8, output: OutputLease) !Plan {
        const bytes = dir.readFileAlloc(io, path, a, .limited(max_bytes + 1)) catch |err| switch (err) {
            error.StreamTooLong => return error.SnapshotTooLarge,
            else => return err,
        };
        defer a.free(bytes);
        return fromBytes(a, bytes, output);
    }

    pub fn fromBytes(a: std.mem.Allocator, bytes: []const u8, output: OutputLease) !Plan {
        if (bytes.len > max_bytes) return error.SnapshotTooLarge;
        if (output.head_count != 1 or output.name.len == 0 or std.mem.indexOfScalar(u8, output.name, 0) != null) return error.UnsupportedTopology;
        const parsed = try format.parseStrict(a, bytes);
        errdefer parsed.deinit();
        const saved = parsed.value;
        // Native's per-head trees cannot be flattened into Classic's single
        // workspace tree. No multi-output, companion slot, canvas or scrolling
        // activation is inferred from this snapshot.
        if (saved.version > 3 or saved.mode == .scrolling) return error.UnsupportedLayout;
        var existing: u32 = 0;
        var floating: u32 = 0;
        var selected: ?u8 = null;
        for (saved.workspaces) |slot| {
            if (!std.mem.eql(u8, slot.output, output.name)) return error.UnsupportedTopology;
            if (slot.zones != null or slot.layout == .scrolling or slot.columns.len != 0 or slot.view != 0) return error.UnsupportedLayout;
            const bit = @as(u32, 1) << @intCast(slot.id - 1);
            existing |= bit;
            if (slot.layout == .floating) floating |= bit;
            if (slot.visible) {
                if (selected != null) return error.UnsupportedTopology;
                selected = slot.id;
            }
            // Old tab groups have no native equivalent. Also reject dangling or
            // cross-workspace tree/focus references rather than inventing members.
            for (slot.nodes) |node| {
                if (node.group) return error.UnsupportedLayout;
                if (node.id) |order| if (!contains(saved.windows, slot.id, order)) return error.InvalidLayout;
            }
            if (slot.focus_order) |order| if (!contains(saved.windows, slot.id, order)) return error.InvalidLayout;
        }
        for (saved.windows) |window| {
            if (window.canvas != null or (window.reinsert != null and window.reinsert.?.group)) return error.UnsupportedLayout;
            if (window.app_id.len == 0 or (!std.mem.eql(u8, window.backend, "xdg") and !std.mem.eql(u8, window.backend, "xwayland"))) return error.UnsupportedIdentity;
        }
        const matches = try a.alloc(?u64, saved.windows.len);
        errdefer a.free(matches);
        @memset(matches, null);
        const name = try a.dupe(u8, output.name);
        return .{ .allocator = a, .parsed = parsed, .matches = matches, .output_name = name, .output_generation = output.generation, .existing = existing, .floating = floating, .selected = selected };
    }

    pub fn deinit(self: *Plan) void {
        self.allocator.free(self.matches);
        self.allocator.free(self.output_name);
        self.parsed.deinit();
        self.* = undefined;
    }

    /// This is only admission data: no geometry, focus, stack order or snap
    /// policy has been applied. The saved rows/tree/geometry are unchanged.
    pub fn claim(self: *Plan, output: OutputLease, live_id: u64, identity: format.WindowIdentity) Claim {
        if (!self.revalidate(output)) return .cancelled;
        if (live_id == 0) return .unmapped;
        return switch (format.claimWindow(self.parsed.value.windows, self.matches, live_id, identity)) {
            .already_claimed => .already_claimed,
            .unmatched => .unmatched,
            .claimed => |index| blk: {
                const row = self.parsed.value.windows[index];
                break :blk .{ .claimed = .{ .workspace = row.workspace, .order = row.order } };
            },
        };
    }

    /// A stale lease cannot be renewed. New topology requires another explicit
    /// import, not partial application of this old plan.
    pub fn revalidate(self: *Plan, output: OutputLease) bool {
        if (output.head_count != 1 or output.generation != self.output_generation or
            !std.mem.eql(u8, output.name, self.output_name)) self.cancel();
        return !self.cancelled;
    }

    pub fn pending(self: *const Plan) bool {
        if (self.cancelled) return false;
        for (self.matches) |id| if (id == null) return true;
        return false;
    }

    /// Retire admission on shutdown, topology changes, a user override or
    /// a restore deadline. No new claims after the caller revokes the plan.
    pub fn cancel(self: *Plan) void {
        self.cancelled = true;
    }
};

fn contains(windows: []const format.Window, workspace: u8, order: u64) bool {
    for (windows) |window| if (window.workspace == workspace and window.order == order) return true;
    return false;
}

const lease: OutputLease = .{ .head_count = 1, .name = "eDP-1", .generation = 7 };
const example =
    \\{"version":3,"mode":"tiling","workspaces":[
    \\ {"id":1,"output":"eDP-1","visible":true,"focus_order":20,
    \\  "nodes":[{"axis":"horizontal","ratio":0.6},{"id":10},{"id":20}]},
    \\ {"id":3,"output":"eDP-1","layout":"floating"}],
    \\ "windows":[
    \\ {"app_id":"editor","title":"first","workspace":1,"order":10,"geometry":{"x":1,"y":2,"width":300,"height":200}},
    \\ {"app_id":"editor","title":"second","workspace":1,"order":20,"geometry":{"x":3,"y":4,"width":400,"height":200}},
    \\ {"app_id":"editor","title":"second","backend":"xwayland","instance":"term","workspace":3,"order":30,"geometry":{"x":5,"y":6,"width":200,"height":100}}]}
;

test "native import loads explicit file, preserves bytes and claims stable membership" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "layout.json", .data = example });
    var plan = try Plan.load(a, io, tmp.dir, "layout.json", lease);
    defer plan.deinit();
    try std.testing.expectEqual(@as(u32, 0b101), plan.existing);
    try std.testing.expectEqual(@as(u32, 0b100), plan.floating);
    try std.testing.expectEqual(@as(?u8, 1), plan.selected);
    try std.testing.expectEqual(@as(f64, 0.6), plan.parsed.value.workspaces[0].nodes[0].ratio);
    try std.testing.expectEqual(@as(?u64, 20), plan.parsed.value.workspaces[0].focus_order);
    const second: format.WindowIdentity = .{ .app_id = "editor", .backend = "xdg", .title = "second", .instance = "" };
    try std.testing.expect(plan.pending());
    try std.testing.expectEqual(Claim.unmapped, plan.claim(lease, 0, second));
    try std.testing.expectEqual(Claim{ .claimed = .{ .workspace = 1, .order = 20 } }, plan.claim(lease, 100, second));
    try std.testing.expectEqual(Claim.already_claimed, plan.claim(lease, 100, .{ .app_id = "editor", .backend = "xdg", .title = "first", .instance = "" }));
    try std.testing.expectEqual(Claim{ .claimed = .{ .workspace = 3, .order = 30 } }, plan.claim(lease, 200, .{ .app_id = "editor", .backend = "xwayland", .title = "second", .instance = "term" }));
    try std.testing.expectEqual(Claim{ .claimed = .{ .workspace = 1, .order = 10 } }, plan.claim(lease, 300, .{ .app_id = "editor", .backend = "xdg", .title = "renamed", .instance = "" }));
    try std.testing.expectEqual(Claim.unmatched, plan.claim(lease, 400, second));
    try std.testing.expect(!plan.pending());
    const after = try tmp.dir.readFileAlloc(io, "layout.json", a, .limited(max_bytes));
    defer a.free(after);
    try std.testing.expectEqualStrings(example, after);
}

test "native import refuses mismatched topology and unsupported schema fields" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.UnsupportedTopology, Plan.fromBytes(a, example, .{ .head_count = 2, .name = "eDP-1", .generation = 7 }));
    try std.testing.expectError(error.UnsupportedTopology, Plan.fromBytes(a, example, .{ .head_count = 1, .name = "DP-1", .generation = 7 }));
    try std.testing.expectError(error.UnsupportedTopology, Plan.fromBytes(a, "{\"workspaces\":[{\"id\":1,\"output\":\"eDP-1\",\"visible\":true},{\"id\":2,\"output\":\"eDP-1\",\"visible\":true}],\"windows\":[]}", lease));
    try std.testing.expectError(error.UnsupportedTopology, Plan.fromBytes(a, "{\"workspaces\":[{\"id\":1,\"output\":\"eDP-1\"},{\"id\":2,\"output\":\"DP-1\"}],\"windows\":[]}", lease));
    try std.testing.expectError(error.UnsupportedLayout, Plan.fromBytes(a, "{\"mode\":\"scrolling\",\"workspaces\":[{\"id\":1,\"output\":\"eDP-1\"}],\"windows\":[]}", lease));
    try std.testing.expectError(error.UnsupportedLayout, Plan.fromBytes(a, "{\"version\":4,\"workspaces\":[{\"id\":1,\"output\":\"eDP-1\"}],\"windows\":[]}", lease));
    const unknown = "{\"workspaces\":[{\"id\":1,\"output\":\"eDP-1\",\"future_layout\":true}],\"windows\":[]}";
    if (Plan.fromBytes(a, unknown, lease)) |unexpected| {
        var admitted = unexpected;
        defer admitted.deinit();
        return error.TestExpectedError;
    } else |err| try std.testing.expect(err == error.UnknownField);
    // Classic compatibility is intentionally unchanged.
    var tolerant = try format.parse(a, unknown);
    defer tolerant.deinit();
    try std.testing.expectEqual(@as(usize, 1), tolerant.value.workspaces.len);
}

test "native import refuses unsafe saved references and retires late maps" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidLayout, Plan.fromBytes(a, "{\"workspaces\":[{\"id\":1,\"output\":\"eDP-1\",\"nodes\":[{\"id\":22}]}],\"windows\":[]}", lease));
    try std.testing.expectError(error.InvalidLayout, Plan.fromBytes(a, "{\"workspaces\":[{\"id\":1,\"output\":\"eDP-1\",\"focus_order\":22}],\"windows\":[]}", lease));
    try std.testing.expectError(error.UnsupportedLayout, Plan.fromBytes(a, "{\"workspaces\":[{\"id\":1,\"output\":\"eDP-1\",\"nodes\":[{\"id\":22,\"group\":true}]}],\"windows\":[]}", lease));
    var plan = try Plan.fromBytes(a, example, lease);
    defer plan.deinit();
    const identity: format.WindowIdentity = .{ .app_id = "editor", .backend = "xdg", .title = "first", .instance = "" };
    try std.testing.expectEqual(Claim{ .claimed = .{ .workspace = 1, .order = 10 } }, plan.claim(lease, 1, identity));
    try std.testing.expect(plan.pending());
    plan.cancel();
    try std.testing.expect(!plan.pending());
    try std.testing.expectEqual(Claim.cancelled, plan.claim(lease, 2, identity));
    try std.testing.expectEqualSlices(?u64, &.{ 1, null, null }, plan.matches);
}

test "native import bounded input and version-two floating compatibility" {
    const a = std.testing.allocator;
    const oversized = try a.alloc(u8, max_bytes + 1);
    defer a.free(oversized);
    try std.testing.expectError(error.SnapshotTooLarge, Plan.fromBytes(a, oversized, lease));
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    @memset(oversized, ' ');
    try tmp.dir.writeFile(io, .{ .sub_path = "oversized.json", .data = oversized });
    try std.testing.expectError(error.SnapshotTooLarge, Plan.load(a, io, tmp.dir, "oversized.json", lease));
    var legacy = try Plan.fromBytes(a, "{\"version\":2,\"workspaces\":[{\"id\":32,\"output\":\"eDP-1\",\"automatic\":false}],\"windows\":[]}", lease);
    defer legacy.deinit();
    try std.testing.expectEqual(@as(u32, 1) << 31, legacy.existing);
    try std.testing.expectEqual(legacy.existing, legacy.floating);
    try std.testing.expectEqual(@as(?u8, null), legacy.selected);
    try std.testing.expect(!legacy.pending());
}

test "native import cancels on same-name output replacement and rejects unsupported payloads" {
    const a = std.testing.allocator;
    var plan = try Plan.fromBytes(a, example, lease);
    defer plan.deinit();
    const identity: format.WindowIdentity = .{ .app_id = "editor", .backend = "xdg", .title = "first", .instance = "" };
    const replacement: OutputLease = .{ .head_count = 1, .name = "eDP-1", .generation = 8 };
    try std.testing.expectEqual(Claim.cancelled, plan.claim(replacement, 1, identity));
    try std.testing.expectEqual(Claim.cancelled, plan.claim(lease, 1, identity));
    try std.testing.expectEqualSlices(?u64, &.{ null, null, null }, plan.matches);
    try std.testing.expectError(error.UnsupportedLayout, Plan.fromBytes(a, "{\"workspaces\":[{\"id\":1,\"output\":\"eDP-1\",\"layout\":\"scrolling\"}],\"windows\":[]}", lease));
    try std.testing.expectError(error.UnsupportedLayout, Plan.fromBytes(a, "{\"workspaces\":[{\"id\":1,\"output\":\"eDP-1\",\"columns\":[{\"members\":[{\"id\":1}]}]}],\"windows\":[]}", lease));
    const canvas = "{\"workspaces\":[{\"id\":1,\"output\":\"eDP-1\"}],\"windows\":[{\"app_id\":\"app\",\"workspace\":1,\"order\":1,\"geometry\":{\"x\":0,\"y\":0,\"width\":10,\"height\":10},\"canvas\":{\"geometry\":{\"x\":0,\"y\":0,\"width\":10,\"height\":10}}}]}";
    try std.testing.expectError(error.UnsupportedLayout, Plan.fromBytes(a, canvas, lease));
    const anonymous = "{\"workspaces\":[{\"id\":1,\"output\":\"eDP-1\"}],\"windows\":[{\"app_id\":\"\",\"workspace\":1,\"order\":1,\"geometry\":{\"x\":0,\"y\":0,\"width\":10,\"height\":10}}]}";
    try std.testing.expectError(error.UnsupportedIdentity, Plan.fromBytes(a, anonymous, lease));
}
