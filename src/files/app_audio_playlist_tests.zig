//! Tests for the queue as the sidebar's persistent region: region routing,
//! explicit focus and the hidden-target exclusion (layout consolidation,
//! Batch C).

const std = @import("std");
const App = @import("app.zig").App;
const bar = @import("app_audio_bar.zig");
const playlist = @import("app_audio_playlist.zig");
const bar_tests = @import("app_audio_bar_tests.zig");
const places = App.places;
const c = @import("c_gfx");

const geometryApp = bar_tests.geometryApp;

test "the queue fills the region without the eight-row cap" {
    var app = geometryApp(true);
    app.audio_bar.playlist_open = true;
    // A tall window: the old popover capped at eight rows.
    app.h = 800;
    try std.testing.expect(playlist.rows(&app) >= 9);
    // The space is the only cap: a short window shows what fits.
    app.h = 240;
    try std.testing.expect(playlist.rows(&app) <= 1);
    app.h = 640;
    try std.testing.expect(playlist.rows(&app) >= 1);
}

test "the queue takes and restores explicit keyboard focus" {
    var app = geometryApp(true);
    app.focus = .location_bar;
    playlist.toggle(&app);
    try std.testing.expect(app.audio_bar.playlist_open);
    try std.testing.expectEqual(App_model_Focus.playlist, app.focus);
    try std.testing.expectEqual(App_model_Focus.location_bar, app.audio_bar.focus_restore);
    // Closing restores what was there before.
    playlist.toggle(&app);
    try std.testing.expect(!app.audio_bar.playlist_open);
    try std.testing.expectEqual(App_model_Focus.location_bar, app.focus);
}

const App_model_Focus = @import("app_model.zig").Focus;

test "queue keys consume only what they handle" {
    var app = geometryApp(true);
    app.audio_bar.playlist_open = true;
    app.focus = .playlist;
    // No queue: navigation falls through, Escape still closes.
    try std.testing.expectEqual(@as(bool, false), playlist.key(&app, c.XKB_KEY_Down));
    try std.testing.expectEqual(@as(bool, false), playlist.key(&app, c.XKB_KEY_Return));
    try std.testing.expectEqual(@as(bool, true), playlist.key(&app, c.XKB_KEY_Escape));
    try std.testing.expect(!app.audio_bar.playlist_open);
    try std.testing.expectEqual(App_model_Focus.file_view, app.focus);
    // Without the queue's focus, keys are not consumed even in playlist mode.
    app.audio_bar.playlist_open = true;
    app.focus = .file_view;
    try std.testing.expectEqual(@as(bool, false), playlist.key(&app, c.XKB_KEY_Down));
}

test "queue presses route by region and take focus" {
    var app = geometryApp(true);
    app.audio_bar.playlist_open = true;
    // Inside the region: consumed, and the press takes the queue's focus.
    app.mouse_x = 100;
    app.mouse_y = 300;
    try std.testing.expectEqual(@as(bool, true), playlist.button(&app, 0x110, true));
    try std.testing.expectEqual(App_model_Focus.playlist, app.focus);
    // Outside the region: not consumed, nothing closes.
    app.mouse_x = 600;
    app.mouse_y = 300;
    try std.testing.expectEqual(@as(bool, false), playlist.button(&app, 0x110, true));
    try std.testing.expect(app.audio_bar.playlist_open);
    // The mode off: nothing is consumed anywhere.
    app.audio_bar.playlist_open = false;
    app.mouse_x = 100;
    try std.testing.expectEqual(@as(bool, false), playlist.button(&app, 0x110, true));
}

test "hidden sidebar targets take no input while the queue shows" {
    var app = geometryApp(true);
    app.h = 540;
    // Row 0 (Home) answers in normal mode: the point the geometry pin and
    // tests/files_controls.py use.
    app.mouse_x = 70;
    app.mouse_y = 137;
    const home = app.placeAt(app.mouse_x, app.mouse_y);
    try std.testing.expect(home != null);
    // The queue replaces the rows: the same point answers nothing.
    app.audio_bar.playlist_open = true;
    try std.testing.expectEqual(@as(?usize, null), app.placeAt(app.mouse_x, app.mouse_y));
    try std.testing.expectEqual(@as(?usize, null), app.pinSlotAt(app.mouse_x, app.mouse_y));
    try std.testing.expectEqual(@as(?usize, null), app.gitRowAt(app.mouse_x, app.mouse_y));
    try std.testing.expect(!app.trashDropAt(app.mouse_x, app.mouse_y));
    // The section's own header hits stay inert too (their dispatch is
    // gated; the geometry helper itself still answers).
    // And the divider keeps working (the pane stays resizable).
    try std.testing.expect(app.overSidebarDivider(@as(f64, @floatFromInt(app.sidebarWidth())), 300));
}

test "the queue clamps after size and section changes" {
    var app = geometryApp(true);
    app.audio_bar.playlist_open = true;
    app.audio_bar.playlist_first = 999;
    playlist.clampScroll(&app);
    try std.testing.expectEqual(@as(usize, 0), app.audio_bar.playlist_first);
    // A resize re-clamps through stepLayout; the mode and the queue's
    // selection survive.
    app.audio_bar.playlist_first = 4;
    app.resize(700, 500);
    try std.testing.expectEqual(@as(usize, 0), app.audio_bar.playlist_first);
    try std.testing.expect(app.audio_bar.playlist_open);
}

test "the normal sidebar state survives a queue round trip" {
    var app = geometryApp(true);
    app.sidebar_scroll = 40;
    app.sidebar_expanded = .{ false, true, false };
    playlist.toggle(&app);
    playlist.toggle(&app);
    try std.testing.expectEqual(@as(i32, 40), app.sidebar_scroll);
    try std.testing.expectEqual(@as([3]bool, .{ false, true, false }), app.sidebar_expanded);
}

test "file selection is independent of the queue's selection" {
    var app = geometryApp(true);
    app.audio_bar.playlist_open = true;
    app.audio_bar.playlist_selected = 7;
    // A file-row selection change never touches the queue, and the queue's
    // hover never selects files.
    try app.items.append(app.allocator, .{
        .name = "file.txt",
        .path = "/tmp/file.txt",
        .is_dir = false,
        .is_symlink = false,
        .is_broken = false,
        .bytes = 0,
        .mtime = 0,
        .icon_name = "",
    });
    app.selectIndex(0);
    try std.testing.expect(app.items.items[0].selected);
    try std.testing.expectEqual(@as(usize, 7), app.audio_bar.playlist_selected);
    // The fixture has no deinit: return what the test allocated.
    app.items.clearAndFree(app.allocator);
}
