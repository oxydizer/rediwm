//! Shared default inheritance for the stacking and tiled shortcut maps.
//! Their factories differ; explicit user bindings always win.
const std = @import("std");
const keys = @import("keybinds.zig");
const slots = @import("shortcut_slots.zig");
const Keybind = keys.Keybind;

fn chord(bind: Keybind) u64 {
    return keys.pack(bind.modifiers, bind.sym);
}

fn isFactoryChord(defaults: []const Keybind, custom: Keybind) bool {
    for (defaults) |bind| {
        if (chord(bind) == chord(custom)) return keys.actionEql(bind.action, custom.action);
    }
    return false;
}

// Only the first two distinct factory chords are default slots. Further
// factory chords are overflow and must survive a slot edit.
fn factorySlot(defaults: []const Keybind, index: usize) bool {
    const action = defaults[index].action;
    var distinct: usize = 0;
    for (defaults[0..index], 0..) |earlier, i| {
        if (!keys.actionEql(earlier.action, action)) continue;
        for (defaults[0..i]) |prior| {
            if (chord(prior) == chord(earlier)) break;
        } else {
            distinct += 1;
        }
        if (distinct >= 2) return false;
    }
    return true;
}

/// Fill absent factory chords without replacing an explicit mapping. A stored
/// action slot assignment is authoritative for *new* inherited chords; an
/// explicit overflow binding remains active. In older files without slot
/// metadata a non-factory mapping for the same action signals a deliberate
/// remap. Do not add that action's omitted factory chords automatically.
/// A legacy omission by itself is ambiguous, so missing defaults otherwise
/// inherit. Settings persists explicit removals as noop tombstones.
pub fn merge(a: std.mem.Allocator, overrides: []const Keybind, defaults: []const Keybind, table: slots.Table) ![]Keybind {
    var list: std.ArrayList(Keybind) = .empty;
    errdefer list.deinit(a);
    try list.appendSlice(a, overrides);
    for (defaults, 0..) |bind, index| {
        const key = chord(bind);
        // Factory precedence is independent of whether an earlier chord was
        // suppressed. A lower priority candidate cannot claim that chord.
        for (defaults[0..index]) |earlier| {
            if (chord(earlier) == key) break;
        } else {
            if (for (overrides) |custom| {
                if (chord(custom) == key) break true;
            } else false) continue;
            if (table.get(bind.action)) |assigned| {
                if (!assigned.contains(key) and factorySlot(defaults, index)) continue;
            } else {
                if (for (overrides) |custom| {
                    if (keys.actionEql(custom.action, bind.action) and !isFactoryChord(defaults, custom)) break true;
                } else false) {
                    if (factorySlot(defaults, index)) continue;
                }
            }
            var inherited = bind;
            inherited.inherited = true;
            try list.append(a, inherited);
        }
    }
    return list.toOwnedSlice(a);
}

fn make(name: []const u8, action: keys.Action) !Keybind {
    const spec = try keys.parseKeybind(name);
    return .{ .modifiers = spec.modifiers, .sym = spec.sym, .action = action };
}

fn contains(binds: []const Keybind, name: []const u8, action: keys.Action) !bool {
    const spec = try make(name, action);
    for (binds) |bind| {
        if (chord(bind) == chord(spec)) return keys.actionEql(bind.action, action);
    }
    return false;
}

test "default inheritance keeps factory family and explicit configured chords" {
    const t = std.testing;
    const a = t.allocator;
    const defaults = [_]Keybind{
        try make("Super+q", .close_window),
        try make("Alt+F4", .close_window),
        try make("Super+f", .toggle_fullscreen),
        try make("Super+m", .toggle_maximize),
    };
    const overrides = [_]Keybind{
        try make("Super+q", .close_window),
        try make("Super+f", .{ .spawn = "custom" }),
        try make("Super+m", .noop),
    };
    const merged = try merge(a, &overrides, &defaults, .{});
    defer a.free(merged);
    try t.expect(try contains(merged, "Alt+F4", .close_window));
    try t.expect(try contains(merged, "Super+q", .close_window));
    try t.expect(try contains(merged, "Super+f", .{ .spawn = "custom" }));
    try t.expect(try contains(merged, "Super+m", .noop));
    try t.expectEqual(@as(usize, 4), merged.len);
}

test "default inheritance protects deliberate slot clears and explicit overflow" {
    const t = std.testing;
    const a = t.allocator;
    const q = try make("Super+q", .close_window);
    const alt = try make("Alt+F4", .close_window);
    const defaults = [_]Keybind{ q, alt, try make("Super+F11", .close_window), try make("Super+f", .toggle_fullscreen) };
    var table: slots.Table = .{};
    defer table.entries.deinit(a);
    try table.put(a, .close_window, .{ .primary = chord(q) });
    const merged = try merge(a, &.{q}, &defaults, table);
    defer a.free(merged);
    try t.expect(!try contains(merged, "Alt+F4", .close_window));
    try t.expect(try contains(merged, "Super+F11", .close_window));
    try t.expect(try contains(merged, "Super+f", .toggle_fullscreen));
    const explicit = try merge(a, &.{ q, alt }, &defaults, table);
    defer a.free(explicit);
    try t.expect(try contains(explicit, "Alt+F4", .close_window));
}

test "default inheritance avoids guessing at legacy explicit action remaps" {
    const t = std.testing;
    const a = t.allocator;
    const custom = try make("Super+F12", .close_window);
    const defaults = [_]Keybind{ try make("Super+q", .close_window), try make("Alt+F4", .close_window), try make("Super+f", .toggle_fullscreen) };
    const merged = try merge(a, &.{custom}, &defaults, .{});
    defer a.free(merged);
    try t.expect(try contains(merged, "Super+F12", .close_window));
    try t.expect(!try contains(merged, "Super+q", .close_window));
    try t.expect(!try contains(merged, "Alt+F4", .close_window));
    try t.expect(try contains(merged, "Super+f", .toggle_fullscreen));
}

test "default inheritance preserves first factory route on overlapping chords" {
    const t = std.testing;
    const a = t.allocator;
    const first = try make("Super+c", .close_window);
    const second = try make("Super+c", .toggle_fullscreen);
    var table: slots.Table = .{};
    defer table.entries.deinit(a);
    try table.put(a, .close_window, .{});
    const merged = try merge(a, &.{}, &.{ first, second }, table);
    defer a.free(merged);
    try t.expectEqual(@as(usize, 0), merged.len);
}
