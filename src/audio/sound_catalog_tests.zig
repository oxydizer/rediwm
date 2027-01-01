//! Lookup rules against small themes in a private directory.
const std = @import("std");
const catalog = @import("sound_catalog.zig");
const t = std.testing;

/// Two data directories, own before shared, and an executable `paplay`.
const Fixture = struct {
    temp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8 = "",
    environ: std.process.Environ = .empty,

    fn init(self: *Fixture) !void {
        self.* = .{ .temp = t.tmpDir(.{}), .arena = .init(t.allocator) };
        const a = self.arena.allocator();
        self.root = try self.temp.dir.realPathFileAlloc(t.io, ".", a);
        const values = try a.allocSentinel(?[*:0]const u8, 3, null);
        values[0] = try std.fmt.allocPrintSentinel(a, "XDG_DATA_HOME={s}/own", .{self.root}, 0);
        values[1] = try std.fmt.allocPrintSentinel(a, "XDG_DATA_DIRS=relative:{s}/shared:{s}/shared/", .{ self.root, self.root }, 0);
        values[2] = try std.fmt.allocPrintSentinel(a, "PATH={s}/bin", .{self.root}, 0);
        self.environ = .{ .block = .{ .slice = values } };
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.temp.cleanup();
    }

    fn write(self: *Fixture, path: []const u8, data: []const u8) !void {
        try self.temp.dir.createDirPath(t.io, std.fs.path.dirname(path).?);
        try self.temp.dir.writeFile(t.io, .{ .sub_path = path, .data = data });
    }

    fn context(self: *Fixture, theme: []const u8, locale: []const u8) catalog.Context {
        return .{ .io = t.io, .environ = self.environ, .prefs = .{ .theme = theme, .locale = locale } };
    }

    /// What `event` plays, below the fixture's root; null for no sound.
    fn expect(self: *Fixture, wanted: ?[]const u8, theme: []const u8, locale: []const u8, event: catalog.Event) !void {
        const match = try (try catalog.Search.init(self.context(theme, locale), self.arena.allocator())).find(event);
        const path = match.path orelse return t.expectEqual(@as(?[]const u8, null), wanted);
        try t.expectEqualStrings(wanted orelse "no sound", path[self.root.len + 1 ..]);
    }
};

test "event sounds: data directory order, extensions and directories without an index" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.write("shared/sounds/plain/stereo/bell.oga", "");
    try f.expect("shared/sounds/plain/stereo/bell.oga", "plain", "C", .bell);
    try f.write("own/sounds/plain/stereo/bell.wav", "");
    try f.expect("own/sounds/plain/stereo/bell.wav", "plain", "C", .bell);
    try f.write("own/sounds/plain/stereo/bell.ogg", "");
    try f.expect("own/sounds/plain/stereo/bell.ogg", "plain", "C", .bell);
    // The standard names come before the old one.
    try f.write("own/sounds/plain/stereo/bell-terminal.oga", "");
    try f.expect("own/sounds/plain/stereo/bell-terminal.oga", "plain", "C", .bell);
    try f.write("own/sounds/plain/stereo/bell-window-system.oga", "");
    try f.expect("own/sounds/plain/stereo/bell-window-system.oga", "plain", "C", .bell);
    try f.expect(null, "plain", "C", .@"power-plug");
}

test "event sounds: declared directories, output profiles and paths that leave the theme" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.write("shared/sounds/declared/index.theme",
        \\[Sound Theme]
        \\Name=Declared
        \\Directories=surround,common,two/channels,../../../outside
        \\[surround]
        \\OutputProfile=5.1
        \\[two/channels]
        \\OutputProfile=stereo
        \\
    );
    try f.write("shared/sounds/declared/surround/device-added.oga", "");
    try f.write("shared/sounds/declared/stereo/device-added.oga", "");
    try f.write("outside/device-added.oga", "");
    // Neither another profile, an undeclared directory nor a way out.
    try f.expect(null, "declared", "C", .@"device-added");
    try f.write("shared/sounds/declared/common/device-added.oga", "");
    try f.expect("shared/sounds/declared/common/device-added.oga", "declared", "C", .@"device-added");
    try f.write("shared/sounds/declared/two/channels/device-added.oga", "");
    try f.expect("shared/sounds/declared/two/channels/device-added.oga", "declared", "C", .@"device-added");
    // The user's files extend an installed theme that has the index.
    try f.write("own/sounds/declared/two/channels/device-added.wav", "");
    try f.expect("own/sounds/declared/two/channels/device-added.wav", "declared", "C", .@"device-added");
    try f.expect(null, "../declared", "C", .@"device-added");
}

test "event sounds: shorter names, inheritance with a cycle, freedesktop and unthemed fallbacks" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.write("own/sounds/child/index.theme", "[Sound Theme]\nInherits=freedesktop,parent,child,missing\n");
    try f.write("own/sounds/parent/index.theme", "[Sound Theme]\nInherits=grandparent\n");
    try f.write("own/sounds/grandparent/index.theme", "[Sound Theme]\nInherits=child\n");
    try f.write("shared/sounds/battery-low.oga", "");
    try f.expect("shared/sounds/battery-low.oga", "child", "C", .@"battery-low");
    try f.write("shared/sounds/freedesktop/stereo/battery-low.oga", "");
    try f.expect("shared/sounds/freedesktop/stereo/battery-low.oga", "child", "C", .@"battery-low");
    try f.expect("shared/sounds/freedesktop/stereo/battery-low.oga", "not-installed", "C", .@"battery-low");
    // freedesktop is last although it was named first.
    try f.write("own/sounds/grandparent/stereo/battery-low.oga", "");
    try f.expect("own/sounds/grandparent/stereo/battery-low.oga", "child", "C", .@"battery-low");
    // A shorter name of the theme itself comes before its parents.
    try f.write("own/sounds/child/stereo/battery.oga", "");
    try f.expect("own/sounds/child/stereo/battery.oga", "child", "C", .@"battery-low");
}

test "event sounds: languages, and a marker that silences every fallback" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.write("own/sounds/spoken/index.theme", "[Sound Theme]\nInherits=parent\n");
    try f.write("own/sounds/parent/stereo/complete.oga", "");
    try f.write("own/sounds/spoken/stereo/complete.oga", "");
    try f.write("own/sounds/spoken/stereo/C/complete.oga", "");
    try f.expect("own/sounds/spoken/stereo/C/complete.oga", "spoken", "de_AT.UTF-8@euro", .complete);
    try f.write("own/sounds/spoken/stereo/de/complete.oga", "");
    try f.expect("own/sounds/spoken/stereo/de/complete.oga", "spoken", "de_AT.UTF-8@euro", .complete);
    try f.write("own/sounds/spoken/stereo/de_AT/complete.oga", "");
    try f.expect("own/sounds/spoken/stereo/de_AT/complete.oga", "spoken", "de_AT.UTF-8@euro", .complete);
    try f.write("own/sounds/spoken/stereo/de_AT@euro/complete.oga", "");
    try f.expect("own/sounds/spoken/stereo/de_AT@euro/complete.oga", "spoken", "de_AT.UTF-8@euro", .complete);
    try f.expect("own/sounds/spoken/stereo/C/complete.oga", "spoken", "../../parent/stereo", .complete);

    const context = f.context("spoken", "C");
    try f.write("own/sounds/spoken/stereo/C/complete.disabled", "");
    const match = try (try catalog.Search.init(context, f.arena.allocator())).find(.complete);
    try t.expect(match.disabled and match.path == null);
    try t.expectError(error.SoundEventDisabled, blk: {
        try f.write("bin/paplay", "");
        try f.temp.dir.setFilePermissions(t.io, "bin/paplay", .fromMode(0o755), .{});
        break :blk catalog.playbackArgs(context, f.arena.allocator(), .complete, true);
    });
}

test "event sounds: arguments, choices, a missing player and the installed themes" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.write("shared/sounds/zulu/index.theme", "[Sound Theme]\nName=Zulu Bells\n");
    try f.write("own/sounds/alpha beta/index.theme", "[Sound Theme]\n");
    try f.write("own/sounds/hidden/index.theme", "[Sound Theme]\nName=Hidden\nHidden=true\n");
    try f.write("own/sounds/no-index/stereo/bell.oga", "");
    try f.write("shared/sounds/zulu/stereo/bell.oga", "");
    var context = f.context("zulu", "C");
    try t.expectError(error.SoundPlayerUnavailable, catalog.playbackArgs(context, a, .bell, false));
    try f.write("bin/paplay", "");
    try f.temp.dir.setFilePermissions(t.io, "bin/paplay", .fromMode(0o755), .{});
    const argv = try catalog.playbackArgs(context, a, .bell, false);
    try t.expectEqual(5, argv.len);
    try t.expectEqualStrings("--", argv[3]);
    try t.expect(std.mem.endsWith(u8, argv[4], "/shared/sounds/zulu/stereo/bell.oga"));
    try t.expectError(error.SoundEventUnavailable, catalog.playbackArgs(context, a, .complete, false));
    // Either standard name turns the bell off; a preview still plays it.
    context.prefs.disabled_events = &.{"bell-terminal"};
    try t.expectError(error.SoundEventDisabled, catalog.playbackArgs(context, a, .bell, false));
    _ = try catalog.playbackArgs(context, a, .bell, true);
    const listing = try catalog.inspect(context, a);
    try t.expect(listing.player_available and listing.events.len == catalog.event_count);
    try t.expect(listing.events[0].available and !listing.events[0].enabled);

    const themes = try catalog.installed(context, a);
    try t.expectEqual(2, themes.len);
    try t.expectEqualStrings("alpha beta", themes[0].name);
    try t.expectEqualStrings("zulu", themes[1].id);
    try t.expectEqualStrings("Zulu Bells", themes[1].name);
}

extern "c" fn mkfifo([*:0]const u8, std.c.mode_t) c_int;

test "event sounds: an index or a sound that is no regular file is passed over, never waited for" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const at = struct {
        fn at(arena: std.mem.Allocator, root: []const u8, path: []const u8) ![:0]u8 {
            return std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ root, path }, 0);
        }
    }.at;
    const good = "[Sound Theme]\nName=Good\nDirectories=kept\n";
    // Nobody writes to the pipes, so opening one to read would last forever.
    for ([_][]const u8{ "pipe", "link-to-pipe", "folder", "large", "dangling" }) |name| {
        try f.temp.dir.createDirPath(t.io, try std.fmt.allocPrint(a, "own/sounds/{s}", .{name}));
        try f.write(try std.fmt.allocPrint(a, "shared/sounds/{s}/index.theme", .{name}), good);
        try f.write(try std.fmt.allocPrint(a, "shared/sounds/{s}/kept/bell.oga", .{name}), "");
    }
    try t.expectEqual(0, mkfifo(try at(a, f.root, "own/sounds/pipe/index.theme"), 0o600));
    try f.temp.dir.symLink(t.io, "../pipe/index.theme", "own/sounds/link-to-pipe/index.theme", .{});
    try f.temp.dir.createDirPath(t.io, "own/sounds/folder/index.theme");
    const filler: [64 * 1024]u8 = @splat('#');
    try f.write("own/sounds/large/index.theme", "[Sound Theme]\nName=Large\n" ++ filler);
    try f.temp.dir.symLink(t.io, "nothing", "own/sounds/dangling/index.theme", .{});
    // The index of the next data directory counts, as if this one had none.
    for ([_][]const u8{ "pipe", "link-to-pipe", "folder", "large", "dangling" }) |name|
        try f.expect(try std.fmt.allocPrint(a, "shared/sounds/{s}/kept/bell.oga", .{name}), name, "C", .bell);

    // An index with nothing in it, and one that is not text, are plain themes.
    try f.write("own/sounds/garbled/index.theme", "\x00\xff[[Sound Theme\nDirectories=../..,/,\x01\n=\n[Sound Theme]\nInherits=/etc,..,\xff\x00\n");
    try f.write("own/sounds/garbled/stereo/bell.oga", "");
    try f.expect("own/sounds/garbled/stereo/bell.oga", "garbled", "C", .bell);

    // A linked index is read, and linked sounds play: both stay regular files.
    try f.write("elsewhere/index.theme", "[Sound Theme]\nName=Linked\nDirectories=set\n");
    try f.write("elsewhere/bell.oga", "");
    try f.temp.dir.createDirPath(t.io, "own/sounds/linked/set");
    try f.temp.dir.symLink(t.io, "../../../elsewhere/index.theme", "own/sounds/linked/index.theme", .{});
    try f.temp.dir.symLink(t.io, "../../../../elsewhere/bell.oga", "own/sounds/linked/set/bell-window-system.wav", .{});
    try t.expectEqual(0, mkfifo(try at(a, f.root, "own/sounds/linked/set/bell-window-system.oga"), 0o600));
    try f.temp.dir.createDirPath(t.io, "own/sounds/linked/set/bell-window-system.ogg");
    try t.expectEqual(0, mkfifo(try at(a, f.root, "own/sounds/linked/set/bell-window-system.disabled"), 0o600));
    try f.expect("own/sounds/linked/set/bell-window-system.wav", "linked", "C", .bell);

    // Settings lists every theme that has a readable index somewhere.
    const themes = try catalog.installed(f.context("linked", "C"), a);
    try t.expectEqual(7, themes.len);
    try t.expectEqualStrings("Linked", themes[6].name);
    for (themes[1..6]) |theme| try t.expectEqualStrings("Good", theme.name);
}
