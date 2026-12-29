//! Backend-neutral Classic lock/greeter focus and key decisions.
//! No editor storage, credentials, account changes, or privileged actions.
const std = @import("std");

pub const focus_account: u8 = 5;
pub const focus_session: u8 = 6;
pub const focus_layout: u8 = 7;

pub const Choices = struct { users: usize, sessions: usize };
pub fn focusOrder(choices: ?Choices, layout_shown: bool, buf: *[7]u8) []const u8 {
    const greeter = choices orelse {
        if (layout_shown) {
            buf[0..6].* = .{ 0, 1, 2, focus_layout, 3, 4 };
            return buf[0..6];
        }
        buf[0..5].* = .{ 0, 1, 2, 3, 4 };
        return buf[0..5];
    };
    var count: usize = 0;
    if (greeter.users > 1) {
        buf[count] = focus_account;
        count += 1;
    }
    for ([_]u8{ 0, 1, 2 }) |field| {
        buf[count] = field;
        count += 1;
    }
    if (greeter.sessions > 1) {
        buf[count] = focus_session;
        count += 1;
    }
    buf[count..][0..2].* = .{ 3, 4 };
    return buf[0 .. count + 2];
}

pub fn moveFocus(order: []const u8, focused: u8, backward: bool) u8 {
    const at = std.mem.indexOfScalar(u8, order, focused) orelse 0;
    return order[(at + if (backward) order.len - 1 else 1) % order.len];
}

pub fn repeats(focused: u8, busy: bool, editing: bool, horizontal: bool) bool {
    if (busy) return false;
    if (focused == 0) return editing;
    if (focused == focus_account or focused == focus_session) return horizontal;
    return false;
}

pub const Action = union(enum) {
    none,
    escape,
    focus: bool,
    choose: struct { target: u8, delta: isize },
    left,
    right,
    home,
    end,
    activate: u8,
    space,
    backspace,
    delete,
    insert,
};

/// Only classification reaches this model. Raw UTF-8 and secret state stay
/// in the caller. The caller also owns the Escape/leave/status side effects.
pub fn keyAction(sym: anytype, focus: u8, busy: bool, prompting: bool, shift: bool, text_allowed: bool) Action {
    // Named through the type: a toolkit may declare its keys as constants.
    const Key = @TypeOf(sym);
    if (sym == Key.Escape) return .escape;
    if (busy) return .none;
    return switch (sym) {
        Key.Tab, Key.ISO_Left_Tab => .{ .focus = shift or sym == Key.ISO_Left_Tab },
        Key.Up, Key.Down => if (!prompting) .{ .choose = .{ .target = focus_account, .delta = if (sym == Key.Up) -1 else 1 } } else .none,
        Key.Left, Key.Right => if (focus == focus_account or focus == focus_session)
            .{ .choose = .{ .target = focus, .delta = if (sym == Key.Left) -1 else 1 } }
        else if (focus == 0)
            (if (sym == Key.Left) .left else .right)
        else
            .none,
        Key.Home => if (focus == 0) .home else .none,
        Key.End => if (focus == 0) .end else .none,
        Key.Return, Key.KP_Enter => .{ .activate = focus },
        Key.space => if (focus != 0) .{ .activate = focus } else .space,
        Key.BackSpace => .backspace,
        Key.Delete => if (focus == 0) .delete else .none,
        else => if (text_allowed) .insert else .none,
    };
}

const TestKey = enum { Escape, Tab, ISO_Left_Tab, Up, Down, Left, Right, Home, End, Return, KP_Enter, space, BackSpace, Delete, other };

fn classicAction(sym: TestKey, focus: u8, busy: bool, prompting: bool, shift: bool, text_allowed: bool) Action {
    if (sym == .Escape) return .escape;
    if (busy) return .none;
    switch (sym) {
        .Tab, .ISO_Left_Tab => return .{ .focus = shift or sym == .ISO_Left_Tab },
        .Up, .Down => if (!prompting) return .{ .choose = .{ .target = 5, .delta = if (sym == .Up) -1 else 1 } },
        .Left, .Right => if (focus == 5 or focus == 6) {
            return .{ .choose = .{ .target = focus, .delta = if (sym == .Left) -1 else 1 } };
        } else if (focus == 0) {
            if (sym == .Left) return .left else return .right;
        },
        .Home => if (focus == 0) return .home,
        .End => if (focus == 0) return .end,
        .Return, .KP_Enter => return .{ .activate = focus },
        .space => {
            if (focus != 0) return .{ .activate = focus } else return .space;
        },
        .BackSpace => return .backspace,
        .Delete => if (focus == 0) return .delete,
        else => if (text_allowed) return .insert,
    }
    return .none;
}

test "Classic navigation choices, actions, busy and prompt semantics" {
    const expected = [_][]const u8{
        &.{ 0, 1, 2, 3, 4 },
        &.{ 0, 1, 2, 7, 3, 4 },
        &.{ 0, 1, 2, 3, 4 },
        &.{ 5, 0, 1, 2, 3, 4 },
        &.{ 0, 1, 2, 6, 3, 4 },
        &.{ 5, 0, 1, 2, 6, 3, 4 },
    };
    const choices = [_]?Choices{ null, null, .{ .users = 1, .sessions = 1 }, .{ .users = 2, .sessions = 1 }, .{ .users = 1, .sessions = 2 }, .{ .users = 2, .sessions = 2 } };
    for (choices, 0..) |choice, i| {
        var buf: [7]u8 = undefined;
        const order = focusOrder(choice, i == 1, &buf);
        try std.testing.expectEqualSlices(u8, expected[i], order);
        for (0..9) |j| for ([_]bool{ false, true }) |backward| {
            const focus: u8 = @intCast(j);
            const at = std.mem.indexOfScalar(u8, expected[i], focus) orelse 0;
            try std.testing.expectEqual(expected[i][(at + if (backward) expected[i].len - 1 else 1) % expected[i].len], moveFocus(order, focus, backward));
        };
    }
    for (std.enums.values(TestKey)) |sym| for (0..9) |j| for ([_]bool{ false, true }) |busy| for ([_]bool{ false, true }) |prompting| for ([_]bool{ false, true }) |shift| for ([_]bool{ false, true }) |text_allowed| {
        const focus: u8 = @intCast(j);
        try std.testing.expectEqualDeep(classicAction(sym, focus, busy, prompting, shift, text_allowed), keyAction(sym, focus, busy, prompting, shift, text_allowed));
        const horizontal = sym == .Left or sym == .Right;
        const expected_repeat = if (busy) false else if (focus == 0) text_allowed else if (focus == 5 or focus == 6) horizontal else false;
        try std.testing.expectEqual(expected_repeat, repeats(focus, busy, text_allowed, horizontal));
    };
}
