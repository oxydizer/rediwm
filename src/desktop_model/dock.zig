//! What the dock shows: which windows it lists, which button each belongs to,
//! the order of the buttons, how many fit, and how pinning changes the saved
//! list. Hosts own the application catalog, the settings, drawing and input.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const max_items = 64;
/// Applications pinned to the dock by dragging them from the start menu.
pub const max_pins = 16;

pub const Shortcut = enum { applications, files, terminal, settings, trash };
pub const Shortcuts = std.EnumSet(Shortcut);

/// Whether the dock lists an open window. With workspaces, each display's
/// dock has its own windows.
pub fn lists(window: struct { visible: bool, skips_taskbar: bool, workspaces: bool, on_output: bool }) bool {
    return window.visible and !window.skips_taskbar and (!window.workspaces or window.on_output);
}

/// A listed window.
pub const Window = struct {
    id: u64,
    focused: bool,
    minimized: bool,
    /// The pin whose application it is.
    pin: ?usize,
    /// The shortcuts whose application it is; not needed for a pinned one.
    shortcuts: Shortcuts,
    /// Its application, or empty when it names none.
    app: []const u8,

    /// Whether it stands for its application instead of `held`: the focused
    /// window, then one that is not minimized, then the first.
    fn beats(window: Window, held: ?Window) bool {
        const other = held orelse return true;
        return !other.focused and (window.focused or (other.minimized and !window.minimized));
    }
};

pub const Button = struct {
    shortcut: ?Shortcut = null,
    pin: ?usize = null,
    /// The window it stands for; 0 when the application has none.
    id: u64 = 0,
    /// Open windows of that application.
    windows: usize = 0,
};

pub const Contents = struct {
    buttons: []Button,
    /// The button of the first pin, where a drop before every pin lands.
    pin_base: usize,
    /// Windows with a button of their own, and the first one that shows.
    windows: usize,
    offset: usize,
};

/// The dock's buttons, left to right: launchers, pins, the other windows,
/// then settings and the trash. Every running application shows: on its pin,
/// on its shortcut, or as windows of its own. A removed shortcut is only a
/// launcher gone. `shown` has the shortcuts that show, `windows` are most
/// recent first, and `capacity` limits the windows with their own button.
/// The result and the working memory belong to `arena`.
pub fn contents(arena: Allocator, windows: []const Window, shown: Shortcuts, pins: usize, capacity: usize, offset: usize) !Contents {
    const Group = struct {
        front: ?Window = null,
        count: usize = 0,

        fn add(group: *@This(), window: Window) void {
            group.count += 1;
            if (window.beats(group.front)) group.front = window;
        }
        fn button(group: @This(), shortcut: ?Shortcut, pin: ?usize) Button {
            return .{ .shortcut = shortcut, .pin = pin, .id = if (group.front) |window| window.id else 0, .windows = group.count };
        }
    };
    var launched: std.EnumArray(Shortcut, Group) = .initFill(.{});
    const pinned = try arena.alloc(Group, pins);
    @memset(pinned, .{});
    var others: std.ArrayList(Window) = .empty;
    var counts: std.StringHashMapUnmanaged(usize) = .empty;
    each: for (windows) |window| {
        if (window.pin) |pin| {
            pinned[pin].add(window);
            continue;
        }
        for ([_]Shortcut{ .files, .terminal, .settings }) |shortcut| {
            if (!shown.contains(shortcut) or !window.shortcuts.contains(shortcut)) continue;
            launched.getPtr(shortcut).add(window);
            continue :each;
        }
        try others.append(arena, window);
        if (window.app.len == 0) continue;
        const count = try counts.getOrPutValue(arena, window.app, 0);
        count.value_ptr.* += 1;
    }
    // By age, so that focusing a window does not move its button.
    std.mem.sort(Window, others.items, {}, struct {
        fn less(_: void, left: Window, right: Window) bool {
            return left.id < right.id;
        }
    }.less);

    var buttons: std.ArrayList(Button) = .empty;
    for ([_]Shortcut{ .applications, .files, .terminal }) |shortcut| {
        if (shown.contains(shortcut)) try buttons.append(arena, launched.get(shortcut).button(shortcut, null));
    }
    const pin_base = buttons.items.len;
    for (pinned, 0..) |group, pin| try buttons.append(arena, group.button(null, pin));
    const first = @min(offset, others.items.len -| capacity);
    for (others.items[first..][0..@min(capacity, others.items.len)]) |window| {
        try buttons.append(arena, .{ .id = window.id, .windows = counts.get(window.app) orelse 1 });
    }
    for ([_]Shortcut{ .settings, .trash }) |shortcut| {
        if (shown.contains(shortcut)) try buttons.append(arena, launched.get(shortcut).button(shortcut, null));
    }
    return .{ .buttons = buttons.items, .pin_base = pin_base, .windows = others.items.len, .offset = first };
}

/// How many windows fit beside `fixed` other buttons on a display edge
/// `length` long, with buttons `step` apart and `padding` at either end.
pub fn windowCapacity(length: i32, fixed: usize, padding: i32, step: i32) usize {
    return @intCast(@min(max_items - fixed, @max(0, @divTrunc(length - padding * 2 - 16, step) - @as(i32, @intCast(fixed)))));
}

/// A button across rebuilds. `pin` identifies the pinned application; 0 for none.
pub const Identity = struct {
    shortcut: ?Shortcut = null,
    pin: u64 = 0,
    id: u64 = 0,

    /// Whether it is the button `before` was, so an animation continues. A
    /// shortcut or pin stays itself when its representative window changes.
    pub fn continues(now: Identity, before: Identity) bool {
        return before.shortcut == now.shortcut and before.pin == now.pin and (now.shortcut != null or now.pin != 0 or before.id == now.id);
    }
};

/// The nearest gap between buttons to `along`, as a position among `pins`:
/// buttons sit one `step` apart after `padding`, the first pin at button `base`.
pub fn slotFor(along: f64, padding: i32, step: i32, base: usize, pins: usize) usize {
    const gap = @round((along - @as(f64, @floatFromInt(padding))) / @as(f64, @floatFromInt(step)));
    return @intFromFloat(std.math.clamp(gap - @as(f64, @floatFromInt(base)), 0, @as(f64, @floatFromInt(pins))));
}

/// Whether dropping pin `from` in the gap before pin `slot` changes nothing:
/// the gaps on either side of the pin itself.
pub fn staysPut(from: usize, slot: usize) bool {
    return slot == from or slot == from + 1;
}

/// Whether the saved list `saved` has room for `id` and lacks it.
pub fn takesPin(saved: []const []const u8, id: []const u8) bool {
    if (saved.len >= max_pins) return false;
    for (saved) |other| if (std.mem.eql(u8, other, id)) return false;
    return true;
}

/// `saved` with entry `moving` before entry `before`, or last. Pins no longer
/// installed, which the dock does not show, keep their places around it.
pub fn withMoved(allocator: Allocator, saved: []const []const u8, moving: usize, before: ?usize) ![]const []const u8 {
    const items = try allocator.alloc([]const u8, saved.len);
    var list: std.ArrayList([]const u8) = .initBuffer(items);
    for (saved, 0..) |id, i| {
        if (i == moving) continue;
        if (before == i) list.appendAssumeCapacity(saved[moving]);
        list.appendAssumeCapacity(id);
    }
    if (list.items.len < saved.len) list.appendAssumeCapacity(saved[moving]);
    return items;
}

/// `saved` with a copy of `id` before entry `before`, or last.
pub fn withAdded(allocator: Allocator, saved: []const []const u8, id: []const u8, before: ?usize) ![]const []const u8 {
    const at = before orelse saved.len;
    const items = try allocator.alloc([]const u8, saved.len + 1);
    @memcpy(items[0..at], saved[0..at]);
    items[at] = try allocator.dupe(u8, id);
    @memcpy(items[at + 1 ..], saved[at..]);
    return items;
}

/// `saved` without `id`, or null when it is not there.
pub fn without(allocator: Allocator, saved: []const []const u8, id: []const u8) !?[]const []const u8 {
    const items = try allocator.alloc([]const u8, saved.len);
    var list: std.ArrayList([]const u8) = .initBuffer(items);
    for (saved) |other| if (!std.mem.eql(u8, other, id)) list.appendAssumeCapacity(other);
    return if (list.items.len == saved.len) null else list.items;
}

const testing = std.testing;

fn testWindow(id: u64, app: []const u8) Window {
    return .{ .id = id, .focused = false, .minimized = false, .pin = null, .shortcuts = .empty, .app = app };
}

test "windows land on their pin, then their shortcut, then a button of their own" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var pinned = testWindow(9, "mail");
    pinned.pin = 1;
    var files = testWindow(8, "files");
    files.shortcuts.insert(.files);
    var minimized = files;
    minimized.id = 3;
    minimized.minimized = true;
    const windows = [_]Window{ testWindow(7, "draw"), minimized, pinned, files, testWindow(4, "draw"), testWindow(5, "") };
    const all: Shortcuts = .full;
    const got = try contents(arena.allocator(), &windows, all, 2, 2, 5);
    try testing.expectEqualDeep(&[_]Button{
        .{ .shortcut = .applications },
        .{ .shortcut = .files, .id = 8, .windows = 2 },
        .{ .shortcut = .terminal },
        .{ .pin = 0 },
        .{ .pin = 1, .id = 9, .windows = 1 },
        .{ .id = 5, .windows = 1 },
        .{ .id = 7, .windows = 2 },
        .{ .shortcut = .settings },
        .{ .shortcut = .trash },
    }, got.buttons);
    try testing.expectEqual(@as(usize, 3), got.pin_base);
    try testing.expectEqual(@as(usize, 1), got.offset);
    // Without its launcher, a running application is an ordinary button.
    const bare = try contents(arena.allocator(), windows[3..4], .empty, 0, 10, 0);
    try testing.expectEqualDeep(&[_]Button{.{ .id = 8, .windows = 1 }}, bare.buttons);
}

test "moving and adding pins keeps entries the dock does not show" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const saved = [_][]const u8{ "a", "gone", "b", "c" };
    try testing.expectEqualDeep(&[_][]const u8{ "c", "a", "gone", "b" }, try withMoved(a, &saved, 3, 0));
    try testing.expectEqualDeep(&[_][]const u8{ "gone", "b", "c", "a" }, try withMoved(a, &saved, 0, null));
    try testing.expectEqualDeep(&[_][]const u8{ "a", "gone", "new", "b", "c" }, try withAdded(a, &saved, "new", 2));
    try testing.expectEqualDeep(&[_][]const u8{ "a", "gone", "c" }, (try without(a, &saved, "b")).?);
    try testing.expect(try without(a, &saved, "new") == null);
    try testing.expect(takesPin(&saved, "new") and !takesPin(&saved, "gone"));
}

test "a full edge leaves no room for windows" {
    try testing.expectEqual(@as(usize, 0), windowCapacity(300, 6, 12, 56));
    try testing.expectEqual(@as(usize, 2), windowCapacity(500, 6, 12, 56));
    try testing.expectEqual(@as(usize, max_items - 6), windowCapacity(100_000, 6, 12, 56));
}
