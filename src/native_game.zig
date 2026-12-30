//! Whether a window is a game, by the rule of `output/game.zig`: fullscreen,
//! as asked and before the client follows, or a borderless window that fills
//! its display by its own doing: not maximized, tiled or placed by a layout.
const c = @import("native_scene");

pub fn isGame(window: *c.struct_surface) bool {
    if (window.fullscreen) return true;
    if (window.maximized or window.tile != 0 or window.automatic_box.width != 0) return false;
    const server = window.server;
    for (server.*.heads[0..server.*.head_count]) |*head| if (fills(window, head)) return true;
    return false;
}

fn fills(window: *c.struct_surface, head: *const c.struct_output_head) bool {
    const box = c.window_bounds(window);
    const display = head.box;
    return display.width > 0 and box.x == display.x and box.y == display.y and box.width == display.width and box.height == display.height;
}

/// The window that has the keyboard, or whose dialog has it, if it is a game
/// on this display as its frames show it: `game.window` of the classic session.
/// For the refresh rate and for tearing.
pub fn shown(server: *c.struct_server, head: *const c.struct_output_head) ?*c.struct_surface {
    if (server.locker != null) return null;
    const seat = server.seat orelse return null;
    const window: *c.struct_surface = @constCast(c.window_owner(seat.*.focus orelse return null) orelse return null);
    return if (!window.minimized and !window.desktop_hidden and covers(window, head)) window else null;
}

fn covers(window: *c.struct_surface, head: *const c.struct_output_head) bool {
    if (c.window_fullscreen(window)) {
        const area = c.output_area(window, true);
        return area.x == head.box.x and area.y == head.box.y;
    }
    return !window.fullscreen and isGame(window) and fills(window, head) and @import("native_band.zig").displayedFrame(window) == null;
}
