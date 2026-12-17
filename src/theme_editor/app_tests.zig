const std = @import("std");
const ui = @import("ui");
const c = @import("c_gfx");
const theme_pack = @import("config").theme_pack;
const app_mod = @import("app.zig");
const App = app_mod.App;

/// An editor over a private data directory: only the embedded packs exist,
/// and saving writes under `tmp`.
fn sandboxEnv(a: std.mem.Allocator, root: []const u8) !std.process.Environ {
    const entries = try a.allocSentinel(?[*:0]const u8, 3, null);
    entries[0] = (try std.fmt.allocPrintSentinel(a, "XDG_DATA_HOME={s}/data", .{root}, 0)).ptr;
    entries[1] = (try std.fmt.allocPrintSentinel(a, "XDG_DATA_DIRS={s}/none", .{root}, 0)).ptr;
    entries[2] = (try std.fmt.allocPrintSentinel(a, "HOME={s}", .{root}, 0)).ptr;
    return .{ .block = .{ .slice = entries } };
}

/// Draws a frame offscreen: every tab must lay out and paint.
fn renderOnce(app: *App) !void {
    const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, app.w, app.h) orelse return error.Surface;
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface) orelse return error.Cairo;
    defer c.cairo_destroy(cr);
    app.render(cr);
}

test "theme editor: a built-in pack saves as a copy, saves in place, then deletes" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ta = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", ta);
    const env = try sandboxEnv(ta, root);

    var app = App.init(io, env);
    app.start("rediwm-light");
    defer app.deinit();
    try std.testing.expectEqualStrings("rediwm-light", app.source.?.meta.id);
    try std.testing.expect(!app.source.?.user_installed);

    // Flat to neumorphic fills in the shapes and suits the shadow colours to
    // the light surface.
    app.setStyle(true);
    try std.testing.expect(app.draft.tokens.relief_depth > 0);
    try std.testing.expectEqual(ui.theme.Relief.raised, app.draft.tokens.button_relief);
    try std.testing.expect(app.draft.tokens.relief_light[3] > 0.5);
    try std.testing.expect(app.unsaved());

    // A built-in pack is saved under a new name.
    app.save();
    try std.testing.expectEqual(app_mod.Prompt.save_as, app.prompt);
    app.prompt_name.clearRetainingCapacity();
    try app.prompt_name.appendSlice(std.heap.c_allocator, "My Light");
    app.confirmPrompt();
    try std.testing.expectEqual(app_mod.Prompt.none, app.prompt);
    try std.testing.expectEqualStrings("my-light", app.source.?.meta.id);
    try std.testing.expect(app.source.?.user_installed and !app.unsaved());
    const saved = (try theme_pack.find(ta, io, env, "/nonexistent/config.toml", "my-light")).?;
    try std.testing.expectEqualStrings("My Light", saved.name);
    try std.testing.expect(saved.tokens.relief_depth > 0);
    try std.testing.expectEqual(ui.theme.Relief.raised, saved.tokens.button_relief);
    // The light pack's other sections came along.
    try std.testing.expectEqual(false, saved.color_scheme.?);

    // Its own pack saves in place, without a prompt.
    app.undo();
    try std.testing.expectEqual(@as(f32, 0), app.draft.tokens.relief_depth);
    app.save();
    try std.testing.expectEqual(app_mod.Prompt.none, app.prompt);
    const again = (try theme_pack.find(ta, io, env, "/nonexistent/config.toml", "my-light")).?;
    try std.testing.expectEqual(@as(f32, 0), again.tokens.relief_depth);

    // Every tab draws.
    for (std.enums.values(app_mod.Tab)) |tab| {
        app.tab = tab;
        app.rebuild_panel = true;
        app.rebuild_chrome = true;
        try renderOnce(&app);
    }

    app.openPrompt(.delete);
    app.confirmPrompt();
    try std.testing.expect((try theme_pack.find(ta, io, env, "/nonexistent/config.toml", "my-light")) == null);
    try std.testing.expect(!app.source.?.user_installed);
}

test "theme editor: the TOML tab applies a valid text and names the line of an error" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try sandboxEnv(arena.allocator(), try tmp.dir.realPathFileAlloc(io, ".", arena.allocator()));

    var app = App.init(io, env);
    app.start("rediwm-dark");
    defer app.deinit();
    app.tab = .toml;
    app.ensure();
    try std.testing.expect(std.mem.indexOf(u8, app.toml.text.items, "[meta]\nformat = 1\nid = \"rediwm-dark\"") != null);
    // A bad value: the draft stays, the status names the line.
    app.toml.set("[meta]\nformat = 1\n[theme]\nfield_relief = \"down\"\n", true);
    app.toml.edited = true;
    app.applyToml();
    try std.testing.expect(app.status_error);
    try std.testing.expect(std.mem.indexOf(u8, app.status.items, "4") != null);
    try std.testing.expect(!app.draft.canUndo());
    // A good one replaces the draft as one undo step.
    app.toml.set("[meta]\nformat = 1\nname = \"Renamed\"\n[theme]\nfield_relief = \"inset\"\nrelief_depth = 1.5\n", true);
    app.toml.edited = true;
    app.applyToml();
    try std.testing.expect(!app.status_error);
    try std.testing.expectEqual(ui.theme.Relief.inset, app.draft.tokens.field_relief);
    try std.testing.expectEqualStrings("Renamed", app.source.?.meta.name);
    app.undo();
    try std.testing.expectEqual(ui.theme.Relief.flat, app.draft.tokens.field_relief);
}
