//! Settings and child environment established before native desktop workers start.
const std = @import("std");
const config = @import("config");
const i18n = @import("i18n");
const a = std.heap.c_allocator;

pub fn loadPreferences(env: std.process.Environ, io: std.Io) ?config.loader.Config {
    const path = config.path.resolvePath(env, a) catch return null;
    defer a.free(path);
    std.Io.Dir.cwd().access(io, path, .{}) catch return null;
    return config.loader.load(path, a, io, env) catch null;
}

fn region(prefs: ?*const config.loader.Config) config.loader.RegionConfig {
    return if (prefs) |loaded| loaded.region else .{};
}

pub fn applyRegion(env: std.process.Environ, prefs: ?*const config.loader.Config) void {
    const selected = region(prefs);
    _ = i18n.setLanguage(i18n.chosen(selected.language, env), &@import("ui").text.canDraw);
    if (selected.timezone.len != 0) {
        @import("config_runtime/region.zig").applyTimezone(a, selected.timezone, env.getPosix("TZ")) catch |err|
            std.log.warn("native desktop timezone: {t}", .{err});
    }
}

pub fn childEnvironment(env: std.process.Environ, prefs: ?*const config.loader.Config, socket: []const u8, managed: bool, app_scopes: bool) !std.process.Environ.Map {
    var child = try env.createMap(a);
    errdefer child.deinit();
    try @import("child_env.zig").apply(&child, .{
        .wayland_display = socket,
        .region = region(prefs),
        .input_method = if (managed and prefs != null) prefs.?.input_method.env else .none,
        .app_scopes = app_scopes,
    });
    _ = child.swapRemove("REDIWM_SOCKET");
    _ = child.swapRemove("REDIWM_NATIVE_BENCH_FD");
    _ = child.swapRemove("REDIWM_NATIVE_BENCH_PID");
    @import("session/native_launch.zig").clearSelectors(&child);
    return child;
}

test "native autostart children inherit region and scope policy" {
    var prefs = try config.loader.parse(std.testing.allocator,
        \\[region]
        \\timezone = "Pacific/Auckland"
        \\language = "de_DE.UTF-8"
        \\formats = "en_NZ.UTF-8"
    , "config.toml");
    defer prefs.deinit();
    var env = try childEnvironment(.empty, &prefs, "native-child", true, true);
    defer env.deinit();
    try std.testing.expectEqualStrings("native-child", env.get("WAYLAND_DISPLAY").?);
    try std.testing.expectEqualStrings("Pacific/Auckland", env.get("TZ").?);
    try std.testing.expectEqualStrings("de_DE.UTF-8", env.get("LC_MESSAGES").?);
    try std.testing.expectEqualStrings("en_NZ.UTF-8", env.get("LC_TIME").?);
    try std.testing.expectEqualStrings("1", env.get("REDIWM_APP_SCOPES").?);
}
