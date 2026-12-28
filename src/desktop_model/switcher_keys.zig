//! Configured focus shortcuts and navigation of an already open switcher.
//! The host retains binding lookup, inhibitor state and all event delivery.
const std = @import("std");

pub fn previous(action: anytype) ?bool {
    return switch (action) {
        .focus_next => false,
        .focus_prev => true,
        else => null,
    };
}

pub const Cycle = struct {
    reverse: bool,
    use_alt: bool,
    requires_open: bool,
};

pub fn cycle(binding: anytype, alt: bool, ctrl: bool, inhibited: bool, client_tabs: bool) ?Cycle {
    if (!alt and !ctrl) return null;
    return .{
        .reverse = previous(binding orelse return null) orelse return null,
        .use_alt = alt,
        .requires_open = inhibited or client_tabs,
    };
}

pub const Navigation = struct {
    dismiss: bool,
    accept: bool,
    above_tab: ?bool,
    window: ?bool,
    row: ?bool,
};

/// Physical KEY_GRAVE and the translated symbol are independent. A remap
/// can cause both steps, in that order. Optional booleans mean reverse.
pub fn navigation(comptime Sym: type, sym: Sym, code: u32, shift: bool) Navigation {
    return .{
        .dismiss = sym == Sym.Escape,
        .accept = sym == Sym.Return,
        .above_tab = if (code == 41) shift else null,
        .window = if (sym == Sym.Up or sym == Sym.Down) sym == Sym.Up else null,
        .row = if (sym == Sym.Left or sym == Sym.Right) sym == Sym.Left else null,
    };
}

test "focus shortcut preserves the client's tab cycle and prefers Alt" {
    const Action = enum { focus_next, focus_prev, other };
    const next: ?Action = .focus_next;
    try std.testing.expect(cycle(next, false, false, false, false) == null);
    try std.testing.expect(cycle(@as(?Action, .other), true, false, false, false) == null);
    try std.testing.expect(cycle(next, false, true, false, true).?.requires_open);
    const step = cycle(@as(?Action, .focus_prev), true, true, true, false).?;
    try std.testing.expect(step.requires_open and step.reverse and step.use_alt);
}

test "physical grave retains its independent step when remapped" {
    const Sym = enum { Escape, Return, Up, Down, Left, Right };
    const nav = navigation(Sym, .Down, 41, true);
    try std.testing.expect(nav.above_tab.? and !nav.window.? and nav.row == null);
}
