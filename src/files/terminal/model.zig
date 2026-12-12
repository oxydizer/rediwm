//! Session and drawer state, owned by one Files window.
const std = @import("std");
const ui = @import("ui");
pub const c = @import("c_terminal");

// The shared C graphics decoder calls this Zig export in both clients.
comptime {
    _ = @import("graphics_inflate.zig");
}

pub const Point = struct {
    line: i64,
    col: i32,

    pub fn lessThan(self: Point, other: Point) bool {
        return self.line < other.line or (self.line == other.line and self.col < other.col);
    }
};
pub const Selection = struct {
    anchor: Point,
    end: Point,
    pub fn ordered(self: Selection) [2]Point {
        return if (!self.end.lessThan(self.anchor))
            .{ self.anchor, self.end }
        else
            .{ self.end, self.anchor };
    }
    pub fn contains(self: Selection, line: i64, col: i32) bool {
        const span = self.ordered();
        return (line > span[0].line or (line == span[0].line and col >= span[0].col)) and
            (line < span[1].line or (line == span[1].line and col < span[1].col));
    }
};
pub const Drawer = struct {
    session: ?*c.FT = null,
    visible: bool = false,
    requested_height: i32 = 0,
    pixels: i32 = 0,
    glide: ui.anim.Anim = .{},
    active: bool = false,
    resize: ?ui.widgets.splitter.Drag = null,
    directory: ?[:0]u8 = null,
    navigation: ?u32 = null,
    focused: bool = false,
    window_focused: bool = false,
    generation: u64 = std.math.maxInt(u64),
    cell_w: f64 = 9,
    cell_h: f64 = 20,
    ascent: f64 = 15,
    error_message: ?[]const u8 = null,
    selection: ?Selection = null,
    selection_drag: @import("selection.zig").Drag = .{},
    primary_copy_requested: bool = false,
    primary_paste_requested: bool = false,
    mouse_buttons: u8 = 0,
    scroll_drag: ui.widgets.scrollbar.Drag = .{},
    bar: ui.widgets.scrollbar.Appearance = .{},
    observed_offset: i32 = 0,
    /// What the header and scrollbar last showed, so a terminal change
    /// repaints them only when they change (`terminalChanged`).
    painted_label: u64 = 0,
    observed_history: i32 = 0,
    close_at: ?i64 = null,
    close_forced: bool = false,
    preedit: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *Drawer, a: std.mem.Allocator) void {
        if (self.session) |session| c.ft_free(session);
        if (self.directory) |path| a.free(path);
        self.preedit.deinit(a);
        self.* = .{};
    }
};
