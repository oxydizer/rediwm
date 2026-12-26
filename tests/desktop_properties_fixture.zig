//! Noninstalled compositor for the desktop Properties worker lifetime test.
const std = @import("std");
const c = @import("c_gfx");

pub const main = @import("rediwm").main;

pub const DesktopPropertiesFixture = struct {
    pub fn open(desktop: anytype) !void {
        const environ = desktop.server.environ;
        const mode = environ.getPosix("REDIWM_TEST_DESKTOP_PROPERTIES_LIFECYCLE") orelse return error.MissingMode;
        const path = environ.getPosix("REDIWM_TEST_DESKTOP_PROPERTIES_FIXTURE") orelse return error.MissingFixture;
        const executor = try desktop.ensurePropertiesExecutor();
        // Leave queued metadata for Desktop.destroy to cancel in paused mode.
        if (std.mem.eql(u8, mode, "paused")) {
            _ = c.pthread_mutex_lock(&executor.mutex);
            executor.paused = true;
            _ = c.pthread_mutex_unlock(&executor.mutex);
        } else if (!std.mem.eql(u8, mode, "active")) return error.InvalidMode;
        try desktop.app.properties_dialog.open(executor, &.{path}, null);
    }
};
