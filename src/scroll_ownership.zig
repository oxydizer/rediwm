//! Scrolling workspace membership and stacking. The host resolves parents,
//! workspace mode, app policy, identity and effective pinning on demand.
const std = @import("std");

pub const Layer = enum(u8) { background, strip, floating, foreground, pinned };

pub fn Policy(comptime Window: type, comptime Host: type) type {
    return struct {
        /// Whether the strip places `top`.
        pub fn isMember(top: *const Window) bool {
            if (top.minimized or !Host.inStripMode(top)) return false;
            return if (top.fullscreen or top.maximized) top.scroll_cover else top.auto_target != null;
        }

        pub fn managesCover(top: *Window) bool {
            return top.in_world and Host.inStripMode(top) and
                !Host.floating(top) and top.tile == null and !Host.dialog(top);
        }

        /// The strip member a window belongs to: itself, or the owner its dialogs
        /// move with.
        pub fn memberOf(top: *Window) ?*Window {
            var current = top;
            for (0..max_owners) |_| {
                if (isMember(current)) return current;
                current = Host.parent(current) orelse return null;
            }
            return null;
        }

        /// Dialogs stay in the same layer as their covering owner.
        pub fn coveringWindow(top: *Window) ?*Window {
            var current = top;
            var cover: ?*Window = null;
            for (0..max_owners) |_| {
                if (current.maximized or current.fullscreen) cover = current;
                current = Host.parent(current) orelse break;
            }
            return cover;
        }

        pub fn layer(top: *Window, foreground: ?*Window) Layer {
            if (Host.pinned(top)) return .pinned;
            if (coveringWindow(top)) |cover| return if (cover == foreground) .foreground else .background;
            if (isMember(top)) return .strip;
            return .floating;
        }
    };
}

const max_owners = 32;

test "nearest member carries a dialog while the outer cover decides stacking" {
    const Window = struct {
        owner: ?*@This() = null,
        minimized: bool = false,
        fullscreen: bool = false,
        maximized: bool = false,
        scroll_cover: bool = false,
        auto_target: ?u8 = null,
        pin: bool = false,

        pub fn parent(w: *@This()) ?*@This() {
            return w.owner;
        }
        pub fn pinned(w: *@This()) bool {
            return w.pin;
        }
        pub fn inStripMode(_: *const @This()) bool {
            return true;
        }
    };
    const rules = Policy(Window, Window);
    var outer: Window = .{ .fullscreen = true };
    var inner: Window = .{ .owner = &outer, .maximized = true, .scroll_cover = true };
    var child: Window = .{ .owner = &inner };
    try std.testing.expect(rules.memberOf(&child) == &inner);
    try std.testing.expect(rules.coveringWindow(&child) == &outer);
    try std.testing.expect(rules.layer(&child, &inner) == .background);
    try std.testing.expect(rules.layer(&child, &outer) == .foreground);
    child.pin = true;
    try std.testing.expect(rules.layer(&child, null) == .pinned);
    inner.minimized = true;
    try std.testing.expect(rules.memberOf(&child) == null);
    outer.owner = &child;
    try std.testing.expect(rules.memberOf(&child) == null);
}
