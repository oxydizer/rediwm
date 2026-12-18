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
const app_layout = @import("app_layout.zig");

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

test "the queue card's close button restores the sidebar without touching playback" {
    var app = geometryApp(true);
    app.audio_bar.playlist_open = true;
    app.focus = .playlist;
    app.audio_bar.focus_restore = .file_view;
    const close = playlist.closeRect(&app).?;
    const area = playlist.damageArea(&app);
    // The lock slot: the header band's right end, inside the region.
    try std.testing.expectEqual(@as(f64, 24), close.w);
    try std.testing.expectEqual(@as(f64, 24), close.h);
    try std.testing.expect(close.y >= area.y and close.y + close.h <= area.y + 32);
    try std.testing.expect(close.x + close.w <= @as(f64, @floatFromInt(app.sidebarWidth())) - 8);
    // The hover cursor answers over it.
    app.mouse_x = close.x + 12;
    app.mouse_y = close.y + 12;
    try std.testing.expectEqualStrings("pointer", playlist.cursor(&app).?);
    // One click closes the queue and restores the focus it took; the
    // playback state survives untouched.
    try std.testing.expectEqual(@as(bool, true), playlist.button(&app, 0x110, true));
    try std.testing.expect(!app.audio_bar.playlist_open);
    try std.testing.expectEqual(App_model_Focus.file_view, app.focus);
    try std.testing.expect(app.audio_state.status == .playing);
    // A press elsewhere in the header band consumes without closing.
    app.audio_bar.playlist_open = true;
    app.focus = .playlist;
    app.mouse_x = area.x + 40;
    app.mouse_y = area.y + 16;
    try std.testing.expectEqual(@as(bool, true), playlist.button(&app, 0x110, true));
    try std.testing.expect(app.audio_bar.playlist_open);
}

test "the queue's row budget is the card below its header band" {
    var app = geometryApp(true);
    app.audio_bar.playlist_open = true;
    const area = playlist.damageArea(&app);
    // The heading is the sidebar header height; every visible row fits
    // under it inside the region, and one more would not.
    const shown = playlist.rows(&app);
    const used: f64 = 32 + 6 + @as(f64, @floatFromInt(shown * 32));
    try std.testing.expect(used <= area.h);
    try std.testing.expect(used + 32 > area.h);
}

test "the status bar's left playlist segment yields to the right count" {
    var app = geometryApp(true);
    // The queue closed: no segment, whatever the source.
    try std.testing.expect(app_layout.playlistStatusGeometry(&app, "/music", 222, 560) == null);
    app.audio_bar.playlist_open = true;
    // No source, no segment.
    try std.testing.expect(app_layout.playlistStatusGeometry(&app, "", 222, 560) == null);
    const segment = app_layout.playlistStatusGeometry(&app, "/home/anon/Music", 222, 560).?;
    try std.testing.expectEqual(@as(f64, 222), segment.icon_x);
    try std.testing.expect(segment.text_x > segment.icon_x);
    try std.testing.expectEqual(@as(f64, 560), segment.text_x + segment.text_w);
    // Not enough space before the count: hide instead of covering it.
    try std.testing.expect(app_layout.playlistStatusGeometry(&app, "/home/anon/Music", 174, 219) == null);
    const short = app_layout.playlistStatusGeometry(&app, "/home/anon/Music", 174, 220).?;
    try std.testing.expectEqual(@as(f64, 24), short.text_w);
}

test "search status criteria yield from text to hover icons to nothing without shifting the count" {
    const footer = @import("app_search_footer.zig");
    const Kind = @import("search_filters.zig").Kind;
    const kinds = [_]Kind{ .location, .modified, .size };
    const status_box = @import("header.zig").Rect{ .x = 174, .y = 500, .w = 400, .h = 26 };
    const count = footer.countRect(status_box, 542, 74);
    try std.testing.expectEqual(@as(f64, 530), count.x + count.w);
    try std.testing.expectEqual(@as(f64, 456), count.x);
    const wide = footer.criteriaGeometry(count, 222, 150, &kinds).?;
    try std.testing.expectEqual(@as(f64, 294), wide.summary);
    const tight = footer.criteriaGeometry(count, 384, 150, &kinds).?.icons;
    try std.testing.expectEqual(@as(f64, 384), tight.x);
    try std.testing.expectEqualSlices(Kind, &kinds, tight.kinds[0..tight.len]);
    try std.testing.expectEqual(@as(f64, 444), tight.rect(2).x + tight.rect(2).w);
    try std.testing.expect(footer.criteriaGeometry(count, 385, 150, &kinds) == null);
    const clamped = footer.countRect(status_box, 542, 500);
    try std.testing.expectEqual(@as(f64, 188), clamped.x);
    try std.testing.expectEqual(@as(f64, 530), clamped.x + clamped.w);
}

test "search status count distinguishes pending and partial zero matches" {
    const footer = @import("app_search_footer.zig");
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("0 matches", footer.matchCount(&buf, 0, .complete));
    try std.testing.expectEqualStrings("1 match", footer.matchCount(&buf, 1, .complete));
    try std.testing.expectEqualStrings("0 matches · Searching…", footer.matchCount(&buf, 0, .pending));
    try std.testing.expectEqualStrings("0 matches · Partial results", footer.matchCount(&buf, 0, .partial));
}
