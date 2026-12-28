//! One open-application drill selection model for Classic and Clint.
//! Hosts provide the currently displayed windows and explicitly supported
//! actions. A model never launches, focuses, closes, or moves a window itself.
//! Stable identities survive a rebuild without turning a vanished window
//! into the action row now occupying its former position.
const std = @import("std");

pub const Action = enum { new_window, move_here, toggle_split, close_all };
pub const Selection = union(enum) { window: u64, action: Action };
pub const Direction = enum { previous, next, first, last };
pub const max_id_len = 512;

pub const Drill = struct {
    id_buf: [max_id_len]u8 = undefined,
    id_len: usize = 0,
    selected: Selection,
    // Classic may hide a window as soon as its actual close action is sent.
    // Clint has no close control on the drill yet; the same list stays empty.
    closing: [16]u64 = @splat(0),

    pub fn init(id: []const u8, first: u64) ?Drill {
        if (id.len == 0 or id.len > max_id_len or first == 0) return null;
        var result: Drill = .{ .id_len = id.len, .selected = .{ .window = first } };
        @memcpy(result.id_buf[0..id.len], id);
        return result;
    }

    pub fn desktopId(self: *const Drill) []const u8 {
        return self.id_buf[0..self.id_len];
    }

    pub fn isClosing(self: *const Drill, window: u64) bool {
        return window != 0 and std.mem.indexOfScalar(u64, &self.closing, window) != null;
    }

    pub fn markClosing(self: *Drill, window: u64) void {
        if (window == 0 or self.isClosing(window)) return;
        for (&self.closing) |*slot| if (slot.* == 0) {
            slot.* = window;
            return;
        };
        self.closing[0] = window;
    }

    pub fn resultIndex(self: *const Drill, results: anytype) ?usize {
        for (results, 0..) |result, i| {
            if (result.app_entry != null and std.mem.eql(u8, result.id, self.desktopId())) return i;
        }
        return null;
    }

    /// Return the displayed position of the stable selection. If the
    /// selected item vanished, choose the first remaining window, never a
    /// launch/close action that happened to slide under an old row index.
    fn selectionPosition(self: *const Drill, windows: anytype, actions: anytype) ?usize {
        switch (self.selected) {
            .window => |id| for (windows, 0..) |row, i| {
                if (windowId(row) == id) return i;
            },
            .action => |action| for (actions, 0..) |row, i| {
                if (actionId(row) == action) return windows.len + i;
            },
        }
        return null;
    }

    pub fn position(self: *const Drill, windows: anytype, actions: anytype) usize {
        return self.selectionPosition(windows, actions) orelse 0;
    }

    pub const Intent = union(enum) { focus: usize, action: usize };

    /// A stale selection is not permission to activate another row. Only
    /// reconcile can pick a new window after a rebuild.
    pub fn activation(self: *const Drill, windows: anytype, actions: anytype) ?Intent {
        if (windows.len == 0) return null;
        const index = self.selectionPosition(windows, actions) orelse return null;
        if (index < windows.len) return .{ .focus = index };
        return .{ .action = index - windows.len };
    }

    pub fn selectIndex(self: *Drill, index: usize, windows: anytype, actions: anytype) bool {
        const next: Selection = if (index < windows.len)
            .{ .window = windowId(windows[index]) }
        else if (index - windows.len < actions.len)
            .{ .action = actionId(actions[index - windows.len]) }
        else
            return false;
        if (std.meta.eql(self.selected, next)) return false;
        self.selected = next;
        return true;
    }

    /// Call with the newly prepared model before exposing its painted rows.
    /// A host closes the drill when no windows remain; never silently switch
    /// the selection to a launch action in that case.
    pub fn reconcile(self: *Drill, windows: anytype, actions: anytype) usize {
        if (windows.len == 0) return 0;
        const index = self.position(windows, actions);
        _ = self.selectIndex(index, windows, actions);
        return index;
    }

    pub fn navigate(self: *Drill, direction: Direction, windows: anytype, actions: anytype) bool {
        if (windows.len == 0) return false;
        const current = self.position(windows, actions);
        const last = windows.len + actions.len - 1;
        const next: usize = switch (direction) {
            .previous => current -| 1,
            .next => @min(current + 1, last),
            .first => 0,
            .last => last,
        };
        return self.selectIndex(next, windows, actions);
    }
};

// Classic stores window IDs; the native adapter also carries the exact raw
// app identity needed by its trusted seat/workspace activation route.
fn windowId(row: anytype) u64 {
    return if (@TypeOf(row) == u64) row else row.id;
}

// A view row carries the shared Action plus its translated label. A host
// with one supported action may provide a slice of Action directly.
fn actionId(row: anytype) Action {
    return if (@TypeOf(row) == Action) row else row.action;
}

test "stable window survives reorder and earlier removal in both adapter shapes" {
    const t = std.testing;
    var drill = Drill.init("example.desktop", 42).?;
    const Classic = [_]u64{ 23, 42, 71 };
    const Pick = struct { id: u64, app_id: []const u8 };
    const Native = [_]Pick{ .{ .id = 71, .app_id = "example" }, .{ .id = 42, .app_id = "example" } };
    const actions = [_]Action{.new_window};
    try t.expectEqual(@as(usize, 1), drill.reconcile(&Classic, &actions));
    try t.expectEqual(@as(usize, 1), drill.reconcile(&Native, &actions));
    try t.expectEqual(@as(usize, 0), drill.reconcile(Native[1..], &actions));
    try t.expectEqual(Selection{ .window = 42 }, drill.selected);
}

test "removed window falls back to a live window, not its former action index" {
    var drill = Drill.init("example.desktop", 42).?;
    const actions = [_]Action{ .new_window, .close_all };
    const windows = [_]u64{23};
    try std.testing.expectEqual(@as(usize, 0), drill.reconcile(&windows, &actions));
    try std.testing.expectEqual(Selection{ .window = 23 }, drill.selected);
    const empty = [_]u64{};
    try std.testing.expectEqual(@as(usize, 0), drill.reconcile(&empty, &actions));
    try std.testing.expect(!drill.navigate(.last, &empty, &actions));
    try std.testing.expectEqual(Selection{ .window = 23 }, drill.selected);
}

test "real Classic action inventory and native New Window preserve stable action identity" {
    const t = std.testing;
    var drill = Drill.init("example.desktop", 23).?;
    const ActionRow = struct { action: Action, label: []const u8 };
    const classic = [_]ActionRow{ .{ .action = .new_window, .label = "New" }, .{ .action = .move_here, .label = "Move" }, .{ .action = .close_all, .label = "Close" } };
    const native = [_]Action{.new_window};
    const windows = [_]u64{ 23, 42 };
    try t.expect(drill.navigate(.last, &windows, &classic));
    try t.expectEqual(Selection{ .action = .close_all }, drill.selected);
    try t.expectEqual(@as(usize, 4), drill.reconcile(&windows, &classic));
    try t.expectEqual(@as(usize, 0), drill.reconcile(&windows, &native));
    try t.expect(drill.navigate(.last, &windows, &native));
    try t.expectEqual(Selection{ .action = .new_window }, drill.selected);
    try t.expectEqual(@as(usize, 3), drill.reconcile(&[_]u64{ 71, 23, 42 }, &native));
    try t.expect(!drill.navigate(.next, &windows, &native));
    try t.expect(drill.navigate(.first, &windows, &native));
    try t.expect(!drill.navigate(.previous, &windows, &native));
}

test "drill identities are bounded without truncation and closing IDs stay stable" {
    const t = std.testing;
    const too_long: [max_id_len + 1]u8 = @splat('x');
    try t.expect(Drill.init(&too_long, 1) == null);
    try t.expect(Drill.init("example", 0) == null);
    try t.expect(Drill.init("", 1) == null);
    var drill = Drill.init("example.desktop", 1).?;
    try t.expectEqualStrings("example.desktop", drill.desktopId());
    try t.expect(!drill.isClosing(0));
    drill.markClosing(42);
    drill.markClosing(42);
    try t.expect(drill.isClosing(42));
    try t.expect(!drill.isClosing(23));
}

test "result lookup and activation keep the stable identity across removal" {
    const t = std.testing;
    var raw = [_]u8{ 'a', '.', 'd' };
    var drill = Drill.init(&raw, 42).?;
    raw[0] = 'b';
    const Result = struct { id: []const u8, app_entry: ?u8 };
    const results = [_]Result{ .{ .id = "a.d", .app_entry = null }, .{ .id = "different", .app_entry = 1 }, .{ .id = "a.d", .app_entry = 1 } };
    try t.expectEqual(@as(?usize, 2), drill.resultIndex(&results));
    const actions = [_]Action{ .new_window, .close_all };
    try t.expectEqual(Drill.Intent{ .focus = 1 }, drill.activation(&[_]u64{ 23, 42 }, &actions).?);
    try t.expect(drill.activation(&[_]u64{23}, &actions) == null);
    try t.expectEqual(@as(usize, 0), drill.reconcile(&[_]u64{23}, &actions));
    try t.expectEqual(Drill.Intent{ .focus = 0 }, drill.activation(&[_]u64{23}, &actions).?);
    try t.expect(drill.navigate(.last, &[_]u64{23}, &actions));
    try t.expectEqual(Drill.Intent{ .action = 1 }, drill.activation(&[_]u64{23}, &actions).?);
    try t.expect(drill.activation(&[_]u64{23}, &[_]Action{.new_window}) == null);
    try t.expect(drill.activation(&[_]u64{}, &actions) == null);
}
