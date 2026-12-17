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

test "theme editor: a click on another theme in the scheme picker opens it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try sandboxEnv(arena.allocator(), try tmp.dir.realPathFileAlloc(io, ".", arena.allocator()));

    var app = App.init(io, env);
    app.start("rediwm-dark");
    defer app.deinit();
    try renderOnce(&app);
    const left_button: u32 = 0x110;
    const picker = for (app.chrome_widgets.items) |*widget| {
        if (widget.kind == .select) break widget;
    } else return error.NoSchemePicker;
    const other = 1 - picker.kind.select.selected.?;
    const wanted = app.list[other].id;
    // Open the list.
    const cx: f64 = picker.computed_x + picker.computed_width / 2;
    const cy: f64 = picker.computed_y + picker.computed_height / 2;
    app.handleMotion(cx, cy);
    app.handleButton(left_button, true);
    app.handleButton(left_button, false);
    try renderOnce(&app);
    const open_picker = for (app.chrome_widgets.items) |*widget| {
        if (widget.kind == .select) break widget;
    } else return error.NoSchemePicker;
    try std.testing.expect(open_picker.kind.select.open);
    // Click the other theme's row: it lies over the panel, which must not
    // take the click.
    const list = ui.widgets.select.popupBounds(open_picker);
    const row = @as(f32, @floatFromInt(other - open_picker.kind.select.first_visible));
    const ox: f64 = list.x + list.w / 2;
    const oy: f64 = list.y + ui.widgets.select.padding + (row + 0.5) * ui.widgets.select.rowHeight();
    try std.testing.expect(app.inPanel(@floatCast(ox), @floatCast(oy)));
    app.handleMotion(ox, oy);
    app.handleButton(left_button, true);
    app.handleButton(left_button, false);
    try std.testing.expectEqualStrings(wanted, app.source.?.meta.id);
    try std.testing.expect(!app.draft.canUndo());
}

test "theme editor: closing with unsaved changes asks; the dial turns the light" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try sandboxEnv(arena.allocator(), try tmp.dir.realPathFileAlloc(io, ".", arena.allocator()));

    var app = App.init(io, env);
    app.start("rediwm-light");
    defer app.deinit();
    const user_theme = ui.theme.global;
    try renderOnce(&app);

    // Up from the centre is 90°; near the upper left snaps to 135°.
    const dial = app.dialGeometry();
    const left_button: u32 = 0x110;
    app.handleMotion(dial.x, dial.y - 20);
    app.handleButton(left_button, true);
    try std.testing.expectEqual(@as(f32, 90), app.draft.tokens.relief_light_angle);
    app.handleMotion(dial.x - 20, dial.y - 21.5);
    try std.testing.expectEqual(@as(f32, 135), app.draft.tokens.relief_light_angle);
    app.handleButton(left_button, false);
    try std.testing.expect(!app.dial_drag);
    try std.testing.expectEqual(@as(usize, 1), app.draft.undo_steps.items.len);

    // The draft's own font is lent to the preview and given back.
    try app.draft.setText("font", "\"Draft Sans\"", 99_999);
    try renderOnce(&app);
    try std.testing.expectEqualStrings(user_theme.font, ui.theme.global.font);

    app.requestClose();
    try std.testing.expect(!app.closed);
    try std.testing.expectEqual(app_mod.Prompt.close, app.prompt);
    try renderOnce(&app);
    app.confirmPrompt();
    try std.testing.expect(app.closed);
}

test "theme editor: a colour row's swatch opens the picker, which edits the draft live" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try sandboxEnv(arena.allocator(), try tmp.dir.realPathFileAlloc(io, ".", arena.allocator()));

    var app = App.init(io, env);
    app.start("rediwm-dark");
    defer app.deinit();
    app.tab = .item;
    app.item = .palette;
    app.rebuild_panel = true;
    try renderOnce(&app);
    const left_button: u32 = 0x110;
    // The accent row's swatch.
    const row = for (app.panel.tokens.items) |ref| {
        if (std.mem.eql(u8, ui.theme_catalogue.entries[ref.index].key, "accent")) break ref;
    } else return error.NoAccentRow;
    const swatch = row.swatch.?;
    app.handleMotion(swatch.computed_x + swatch.computed_width / 2, swatch.computed_y + swatch.computed_height / 2);
    app.handleButton(left_button, true);
    app.handleButton(left_button, false);
    const pick = app.picker orelse return error.PickerDidNotOpen;
    try std.testing.expect(!pick.box.contains(swatch.computed_x, swatch.computed_y));
    try renderOnce(&app);

    // Drag from the top left (white) to the bottom (black): live, one undo step.
    const layout = ui.widgets.color_picker.Layout.of(pick.box);
    app.handleMotion(layout.square.x + 1, layout.square.y + 1);
    app.handleButton(left_button, true);
    try std.testing.expect(app.draft.tokens.accent[0] > 0.99 and app.draft.tokens.accent[2] > 0.99);
    app.handleMotion(layout.square.x + layout.square.w / 2, layout.square.y + layout.square.h);
    app.handleButton(left_button, false);
    try std.testing.expect(app.draft.tokens.accent[0] < 0.01);
    try std.testing.expectEqual(@as(usize, 1), app.draft.undo_steps.items.len);
    // The row's hex field followed; typing there moves the picker.
    app.panel.refresh();
    try std.testing.expectEqualStrings("#000000", row.field.?.kind.text_input.value);
    app.draft.setColor("accent", .{ 0, 1, 0, 1 }, 1);
    app.draftChanged(false);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0 / 3.0), app.picker.?.state.hsva.h, 0.001);

    // Its own hex field: click it, select all, type; Escape leaves the field.
    try renderOnce(&app);
    try std.testing.expectEqualStrings("#00ff00", app.picker_field.kind.text_input.value);
    const hex = layout.hex;
    app.handleMotion(hex.x + hex.w / 2, hex.y + hex.h / 2);
    app.handleButton(left_button, true);
    app.handleButton(left_button, false);
    try std.testing.expect(app.picker_input.focused != null);
    app.ctrl = true;
    app.handleKey(c.XKB_KEY_a, "");
    app.ctrl = false;
    for ("#ff0000") |char| app.handleKey(char, &.{char});
    try std.testing.expect(std.meta.eql(app.draft.tokens.accent, [4]f32{ 1, 0, 0, 1 }));
    try std.testing.expectApproxEqAbs(@as(f32, 0), app.picker.?.state.hsva.h, 0.001);
    app.handleKey(c.XKB_KEY_Escape, "");
    try std.testing.expect(app.picker != null and app.picker_input.focused == null);

    // A click outside closes it and does nothing else; undo goes back.
    app.handleMotion(2, 2);
    app.handleButton(left_button, true);
    app.handleButton(left_button, false);
    try std.testing.expect(app.picker == null);
    while (app.draft.undo()) {}
    try std.testing.expect(!app.draft.modified("accent"));
}
