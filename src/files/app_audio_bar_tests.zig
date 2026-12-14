//! Tests for the sidebar player section: geometry, hit testing and the
//! playback-independent file viewport (layout consolidation, Batch B).

const std = @import("std");
const App = @import("app.zig").App;
const bar = @import("app_audio_bar.zig");
const playlist = @import("app_audio_playlist.zig");
const preferences = @import("preferences.zig");

/// Geometry only: the link handle is never touched, so a dangling one makes
/// the section visible without a bus. Do not call deinit on this app.
pub fn geometryApp(playing: bool) App {
    var app = App{
        .allocator = std.testing.allocator,
        .io = undefined,
        .environ = undefined,
        .theme_cfg = undefined,
        .worker = undefined,
        .history = .{ .allocator = std.testing.allocator, .current = "/" },
        .home_dir = "/",
        .items_arena = undefined,
    };
    app.w = 960;
    app.h = 640;
    if (playing) {
        app.audio_link = .{ .handle = undefined };
        app.audio_state.status = .playing;
        app.audio_state.can_next = true;
        app.audio_state.can_previous = true;
        app.audio_state.length_us = 120_000_000;
        const path = "/home/anon/Music/song.wav";
        @memcpy(app.audio_state.path[0..path.len], path);
    }
    return app;
}

test "playback never moves the file viewport" {
    // At 700 px the old toolbar bar took its own 44 px row below the header
    // while playing; the sidebar section must not change contentTop.
    var app = geometryApp(false);
    app.w = 700;
    try std.testing.expectEqual(@as(i32, 82), app.contentTop());
    var playing = geometryApp(true);
    playing.w = 700;
    try std.testing.expectEqual(@as(i32, 82), playing.contentTop());
    try std.testing.expectEqual(playing.contentTop(), app.contentTop());
    // Narrow windows keep their doubled action row; playback adds nothing.
    for ([_]i32{ 360, 417, 599 }) |width| {
        playing.w = width;
        try std.testing.expectEqual(@as(i32, 122), playing.contentTop());
    }
    // The sidebar row pitch no longer flips with playback either.
    playing.w = 960;
    playing.h = 592;
    const pitch = playing.placeTargetStep();
    playing.audio_state.status = .none;
    try std.testing.expectEqual(pitch, playing.placeTargetStep());
}

test "the player section sits at the sidebar's bottom edge" {
    var app = geometryApp(true);
    try std.testing.expectEqual(@as(i32, bar.expanded_height), bar.sectionHeight(&app));
    const expanded = bar.rect(&app).?;
    try std.testing.expectEqual(@as(f64, 0), expanded.x);
    try std.testing.expectEqual(@as(f64, @floatFromInt(app.h - bar.expanded_height)), expanded.y);
    try std.testing.expectEqual(@as(f64, @floatFromInt(app.sidebarWidth())), expanded.w);
    app.audio_bar.expanded = false;
    try std.testing.expectEqual(@as(i32, bar.collapsed_height), bar.sectionHeight(&app));
    const collapsed = bar.rect(&app).?;
    try std.testing.expectEqual(@as(f64, @floatFromInt(app.h - bar.collapsed_height)), collapsed.y);
    try std.testing.expectEqual(collapsed.h, @as(f64, @floatFromInt(bar.collapsed_height)));
    // No playback, or no sidebar: no section, no viewport change.
    app.audio_state.status = .none;
    try std.testing.expectEqual(@as(i32, 0), bar.sectionHeight(&app));
    try std.testing.expect(bar.rect(&app) == null);
    app.audio_state.status = .playing;
    app.sidebar_px = 0;
    try std.testing.expectEqual(@as(i32, 0), app.sidebarWidth());
    try std.testing.expectEqual(@as(i32, 0), bar.sectionHeight(&app));
    try std.testing.expect(bar.rect(&app) == null);
}

test "the sidebar viewport gives up the section's height" {
    var idle = geometryApp(false);
    const idle_view = idle.sidebarViewport();
    var playing = geometryApp(true);
    const busy_view = playing.sidebarViewport();
    try std.testing.expectEqual(idle_view.h - @as(f64, @floatFromInt(bar.expanded_height)), busy_view.h);
    try std.testing.expectEqual(idle_view.y, busy_view.y);
    // Collapsed returns most of the room.
    playing.audio_bar.expanded = false;
    const collapsed_view = playing.sidebarViewport();
    try std.testing.expectEqual(idle_view.h - @as(f64, @floatFromInt(bar.collapsed_height)), collapsed_view.h);
}

test "expanded controls fit the sidebar without overlap and hit-test back" {
    for ([_]i32{ 160, 176, 208, 260, 480 }) |sidebar_px| {
        var app = geometryApp(true);
        app.w = @max(2 * sidebar_px, 960);
        app.h = 640;
        app.sidebar_requested = sidebar_px;
        app.sidebar_px = sidebar_px;
        const area = bar.rect(&app).?;
        var seen: usize = 0;
        for (0..bar.count) |index| {
            const id: bar.Id = @fromBackingInt(@intCast(index));
            const widget = bar.controlRect(&app, id) orelse continue;
            seen += 1;
            // Inside the section, and round-trips through the hit test.
            try std.testing.expect(widget.x >= area.x);
            try std.testing.expect(widget.y >= area.y);
            try std.testing.expect(widget.x + widget.w <= area.x + area.w);
            try std.testing.expect(widget.y + widget.h <= area.y + area.h);
            try std.testing.expectEqual(index, bar.hit(&app, widget.x + widget.w / 2, widget.y + widget.h / 2).?);
            // No control overlaps another.
            for (index + 1..bar.count) |other| {
                const other_widget = bar.controlRect(&app, @fromBackingInt(@intCast(other))) orelse continue;
                try std.testing.expect(widget.x + widget.w <= other_widget.x or
                    other_widget.x + other_widget.w <= widget.x or
                    widget.y + widget.h <= other_widget.y or
                    other_widget.y + other_widget.h <= widget.y);
            }
        }
        // Expanded: all eight controls (play is on the controls row).
        try std.testing.expectEqual(bar.count, seen);
        // Collapsed: play, playlist and expand only.
        app.audio_bar.expanded = false;
        try std.testing.expectEqual(@as(?usize, null), bar.hit(&app, area.x + area.w / 2, area.y + area.h + 4));
        try std.testing.expect(bar.controlRect(&app, .slider) == null);
        try std.testing.expect(bar.controlRect(&app, .stop) == null);
        try std.testing.expect(bar.controlRect(&app, .previous) == null);
        try std.testing.expect(bar.controlRect(&app, .play) != null);
        try std.testing.expect(bar.controlRect(&app, .playlist) != null);
        try std.testing.expect(bar.controlRect(&app, .expand) != null);
    }
}

test "the status bar carries playlist access while the sidebar is hidden" {
    var app = geometryApp(true);
    // The sidebar shows: no media segment.
    try std.testing.expect(app.statusMediaRect() == null);
    // Hidden (the auto width under 500 px): the icon sits in the footer.
    app.sidebar_px = 0;
    try std.testing.expectEqual(@as(i32, 0), app.sidebarWidth());
    const area = app.statusMediaRect().?;
    try std.testing.expectEqual(@as(f64, 2), area.x);
    try std.testing.expectEqual(@as(f64, @floatFromInt(app.h - app.footerHeight() + 3)), area.y);
    // No playback, no segment either.
    app.audio_state.status = .none;
    try std.testing.expect(app.statusMediaRect() == null);
    app.audio_state.status = .playing;
    // The icon hover keys and opens the sidebar in playlist mode.
    app.mouse_x = area.x + 10;
    app.mouse_y = area.y + 10;
    try std.testing.expectEqual(@as(usize, 950), app.hoverKey());
    @import("app_audio_playlist.zig").openFromStatus(&app);
    try std.testing.expect(app.sidebar_media_reveal);
    try std.testing.expectEqual(@as(i32, 160), app.sidebarTargetWidth());
    try std.testing.expect(app.audio_bar.playlist_open);
    try std.testing.expect(app.audio_bar.expanded);
    // The glide brings the pane and the section back.
    app.stepLayout(0);
    app.stepLayout(1_000_000);
    try std.testing.expect(app.sidebarWidth() > 0);
    try std.testing.expect(@import("app_audio_bar.zig").sectionVisible(&app));
    // Widening past the auto-hide width releases the reveal.
    app.resize(700, 600);
    try std.testing.expect(!app.sidebar_media_reveal);
    try std.testing.expectEqual(@as(i32, 208), app.sidebarTargetWidth());
}

test "the queue region is the sidebar's viewport above the section" {
    var app = geometryApp(true);
    app.audio_bar.playlist_open = true;
    try std.testing.expect(playlist.isOpen(&app));
    const area = playlist.damageArea(&app);
    const section = bar.rect(&app).?;
    // The queue replaces the sidebar's upper content region: it spans the
    // viewport and ends above the player section.
    try std.testing.expectEqual(@as(f64, 0), area.x);
    try std.testing.expectEqual(@as(f64, @floatFromInt(app.contentTop())), area.y);
    try std.testing.expect(area.y + area.h <= section.y);
    try std.testing.expectEqual(@as(f64, @floatFromInt(app.sidebarWidth())), area.w);
    // The section hidden means no queue, whatever the flag says.
    app.sidebar_px = 0;
    try std.testing.expect(!playlist.isOpen(&app));
    try std.testing.expectEqual(@as(f64, 0), playlist.damageArea(&app).w);
}

test "preferences v7 keeps the player expansion and older files still load" {
    const allocator = std.testing.allocator;
    var name_buf: [64]u8 = undefined;
    const file = try std.fmt.bufPrint(&name_buf, "/tmp/opencode-rediwm-prefs-{d}.tmp", .{@import("c_gfx").getpid()});
    defer std.Io.Dir.cwd().deleteFile(std.testing.io, file) catch {};

    const saved = preferences.Preferences{
        .list = true,
        .sort = 3,
        .unpinned_places = 2,
        .git_view = false,
        .terminal_height = 1234,
        .search_recursive = true,
        .player_expanded = false,
    };
    try saved.save(allocator, std.testing.io, file);
    const loaded = preferences.Preferences.load(allocator, std.testing.io, file);
    try std.testing.expectEqual(saved, loaded);

    // A v6 file (no expansion byte) loads with the expanded default and
    // keeps every field it always had.
    const v6 = [_]u8{ '6', 1, 3, 2, 0, 0xd2, 0x04, 0, 0, 1, 1, '\n' };
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = file, .data = &v6 });
    const older = preferences.Preferences.load(allocator, std.testing.io, file);
    try std.testing.expect(older.player_expanded);
    try std.testing.expect(older.list);
    try std.testing.expectEqual(@as(u8, 3), older.sort);
    try std.testing.expectEqual(@as(u8, 2), older.unpinned_places);
    try std.testing.expect(!older.git_view);
    try std.testing.expectEqual(@as(u32, 1234), older.terminal_height);
    try std.testing.expect(older.search_recursive);

    // Out-of-range expansion bytes and a missing newline fall back wholesale.
    const bad_expansion = [_]u8{ '7', 1, 3, 2, 0, 0, 0, 0, 0, 1, 1, 2, '\n' };
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = file, .data = &bad_expansion });
    try std.testing.expectEqual(preferences.Preferences{}, preferences.Preferences.load(allocator, std.testing.io, file));
    const bad_ending = [_]u8{ '7', 1, 3, 2, 0, 0, 0, 0, 0, 1, 1, 1, ' ' };
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = file, .data = &bad_ending });
    try std.testing.expectEqual(preferences.Preferences{}, preferences.Preferences.load(allocator, std.testing.io, file));
}
