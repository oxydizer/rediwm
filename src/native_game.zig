//! Whether a window is a game, by the rule of `output/game.zig`: fullscreen,
//! as asked and before the client follows, or a borderless window that fills
//! its display by its own doing: not maximized, tiled or placed by a layout.
const c = @import("native_scene");

pub fn isGame(window: *c.struct_surface) bool {
    if (window.fullscreen) return true;
    if (window.maximized or window.tile != 0 or window.automatic_box.width != 0) return false;
    const box = c.window_bounds(window);
    const server = window.server;
    for (server.*.heads[0..server.*.head_count]) |*head| {
        const display = head.box;
        if (display.width > 0 and box.x == display.x and box.y == display.y and box.width == display.width and box.height == display.height) return true;
    }
    return false;
}
