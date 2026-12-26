//! Repaints everything the compositor draws after `theme.global` changed
//! without a config reload (IPC, an updated theme pack).
const Server = @import("../Server.zig");
const theme = @import("ui").theme;

pub fn refresh(server: *Server, taskbar_geometry: bool) void {
    @import("app_colors.zig").sync(server);
    server.saveLoginTheme();
    if (server.desktop) |desktop| desktop.themeChanged();
    @import("ui").text.setFontPreferences(theme.global.font, theme.global.mono_font, theme.global.font_rendering);
    if (taskbar_geometry) server.refreshTaskbarsGeometry() else server.refreshTaskbars();
    var iterator = server.world.toplevels.iterator(.forward);
    while (iterator.next()) |toplevel| {
        toplevel.refreshTheme();
        if (toplevel.isMaximized()) {
            if (toplevel.resolveTargetOutput()) |out| toplevel.setMaximizedOn(out);
        }
    }
    if (server.input.open_start_menu) |menu| {
        menu.buildTree();
        menu.relayout();
    }
}
