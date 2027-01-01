//! Shared freedesktop sound theme lookup, independent of either compositor.
//! https://specifications.freedesktop.org/sound-theme/latest/sound_lookup.html
//!
//! Everything here reads the disk: call it from a worker
//! (`event_sounds.zig`, Settings' config lane), never from an event loop.
//! A caller names an event of the fixed catalog, never a file.
const std = @import("std");
const protocol = @import("../ipc/protocol.zig");
const config = @import("config");
const key_file = @import("key_file");
const platform = @import("platform");

/// The sounds RediWM knows. `bell` stands for the standard bell names, which
/// it prefers; `message`, `complete` and `window-attention` are older names.
pub const Event = enum {
    bell,
    @"dialog-information",
    @"dialog-warning",
    @"dialog-error",
    message,
    @"message-new-instant",
    @"message-new-email",
    complete,
    @"service-login",
    @"service-logout",
    @"desktop-login",
    @"desktop-logout",
    @"device-added",
    @"device-removed",
    @"power-plug",
    @"power-unplug",
    @"battery-low",
    @"battery-caution",
    @"audio-volume-change",
    @"window-attention",
    @"screen-lock",
    @"screen-unlock",
    @"window-open",
    @"window-close",
    @"window-maximize",
    @"window-minimize",

    pub fn parse(name: []const u8) ?Event {
        if (std.mem.eql(u8, name, "bell-window-system") or std.mem.eql(u8, name, "bell-terminal")) return .bell;
        return std.meta.stringToEnum(Event, name);
    }
};
pub const event_count = std.enums.values(Event).len;

const player = "paplay";
const extensions = [_][]const u8{ ".oga", ".ogg", ".wav" };
const default_theme = "freedesktop";
const max_index = 64 * 1024;
const max_roots = 32;
const max_themes = 32;
const max_subdirs = 32;
const max_listed = 64;

/// The saved choices. Borrowed; a worker gets its own copy.
pub const Prefs = struct {
    theme: []const u8 = default_theme,
    enabled: bool = true,
    disabled_events: []const []const u8 = &.{},
    /// Where localized sounds are looked up.
    locale: []const u8 = "C",

    pub fn of(cfg: *const config.loader.CompositorConfig, locale: []const u8) Prefs {
        return .{ .theme = cfg.sound_theme, .enabled = cfg.sound_enabled, .disabled_events = cfg.sound_disabled_events, .locale = locale };
    }

    pub fn dupe(self: Prefs, a: std.mem.Allocator) !Prefs {
        const names = try a.alloc([]const u8, self.disabled_events.len);
        for (self.disabled_events, names) |from, *to| to.* = try a.dupe(u8, from);
        return .{ .theme = try a.dupe(u8, self.theme), .enabled = self.enabled, .disabled_events = names, .locale = try a.dupe(u8, self.locale) };
    }

    pub fn allows(self: Prefs, event: Event) bool {
        return self.enabled and !self.mutes(event);
    }

    pub fn mutes(self: Prefs, event: Event) bool {
        for (self.disabled_events) |name| if (Event.parse(name) == event) return true;
        return false;
    }
};

pub const Context = struct {
    io: std.Io,
    environ: std.process.Environ,
    prefs: Prefs,
};

/// A theme or directory name that stays inside its parent.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 128 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    // Installed themes may have a space or an accent in their directory name.
    for (name) |char| if (char < ' ' or char == 0x7f or char == '/' or char == '\\') return false;
    return true;
}

/// A subdirectory from `Directories`: relative, without `..`.
fn validSubdir(path: []const u8) bool {
    if (path.len == 0 or path.len > 256) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (!validName(part)) return false;
    return true;
}

/// The player on `PATH` (the session's, so ports under /usr/local count).
fn playerPath(context: Context, a: std.mem.Allocator) !?[]u8 {
    return config.app_theme.executable(a, context.io, context.environ, player);
}

fn kindOf(context: Context, path: []const u8) ?std.Io.File.Kind {
    const stat = std.Io.Dir.cwd().statFile(context.io, path, .{}) catch return null;
    return stat.kind;
}

/// `<data dir>/sounds` in XDG order, absolute and without repeats.
fn roots(context: Context, a: std.mem.Allocator) ![]const []const u8 {
    var result: std.ArrayList([]const u8) = .empty;
    // The specification treats an empty variable as an unset one.
    const own = context.environ.getPosix("XDG_DATA_HOME") orelse "";
    if (own.len > 0) {
        try addRoot(&result, a, own);
    } else if (context.environ.getPosix("HOME")) |home| {
        if (std.fs.path.isAbsolute(home)) try addRoot(&result, a, try std.fmt.allocPrint(a, "{s}/.local/share", .{home}));
    }
    const listed = context.environ.getPosix("XDG_DATA_DIRS") orelse "";
    var dirs = std.mem.splitScalar(u8, if (listed.len > 0) listed else "/usr/local/share:/usr/share", ':');
    while (dirs.next()) |dir| try addRoot(&result, a, dir);
    return result.items;
}

fn addRoot(result: *std.ArrayList([]const u8), a: std.mem.Allocator, dir: []const u8) !void {
    if (!std.fs.path.isAbsolute(dir) or result.items.len == max_roots) return;
    const base = std.mem.trimEnd(u8, dir, "/");
    const path = try std.fmt.allocPrint(a, "{s}/sounds", .{base});
    for (result.items) |known| if (std.mem.eql(u8, known, path)) return;
    try result.append(a, path);
}

/// `xx_YY@mod`, `xx_YY`, `xx`, `C`, then the files without a language.
fn locales(a: std.mem.Allocator, raw: []const u8) ![]const []const u8 {
    var result: std.ArrayList([]const u8) = .empty;
    const at = std.mem.indexOfScalar(u8, raw, '@');
    const modifier = if (at) |i| raw[i..] else "";
    const base = std.mem.sliceTo(raw[0 .. at orelse raw.len], '.');
    const language = std.mem.sliceTo(base, '_');
    const full = try std.fmt.allocPrint(a, "{s}{s}", .{ base, modifier });
    for ([_][]const u8{ full, base, language, "C" }) |name| {
        if (!validName(name)) continue;
        for (result.items) |known| {
            if (std.mem.eql(u8, known, name)) break;
        } else try result.append(a, name);
    }
    try result.append(a, "");
    return result.items;
}

/// Where one theme keeps sounds, in lookup order.
const Place = struct {
    path: []const u8,
    /// Existing language directories of `path`, then `path` itself.
    languages: []const []const u8,
};

const Theme = struct {
    places: []const Place = &.{},
    parents: []const []const u8 = &.{},
};

/// The themes to search, one after another. Reading the indexes once serves
/// every event of a listing.
pub const Search = struct {
    context: Context,
    a: std.mem.Allocator,
    themes: []const Theme,

    pub fn init(context: Context, a: std.mem.Allocator) !Search {
        const bases = try roots(context, a);
        const languages = try locales(a, context.prefs.locale);
        var themes: std.ArrayList(Theme) = .empty;
        var seen: std.ArrayList([]const u8) = .empty;
        if (validName(context.prefs.theme)) try visit(context, a, bases, languages, context.prefs.theme, &seen, &themes);
        // Last among the themes, wherever a parent named it.
        try visitOne(context, a, bases, languages, default_theme, &seen, &themes, true);
        // Sounds outside any theme.
        var loose: std.ArrayList(Place) = .empty;
        for (bases) |base| try addPlace(context, a, &loose, base, languages);
        try themes.append(a, .{ .places = loose.items });
        return .{ .context = context, .a = a, .themes = themes.items };
    }

    fn visit(context: Context, a: std.mem.Allocator, bases: []const []const u8, languages: []const []const u8, name: []const u8, seen: *std.ArrayList([]const u8), themes: *std.ArrayList(Theme)) !void {
        return visitOne(context, a, bases, languages, name, seen, themes, std.mem.eql(u8, name, default_theme) and seen.items.len == 0);
    }

    /// Parents follow their theme, each before the next one. `seen` ends
    /// cycles and bounds the depth.
    fn visitOne(context: Context, a: std.mem.Allocator, bases: []const []const u8, languages: []const []const u8, name: []const u8, seen: *std.ArrayList([]const u8), themes: *std.ArrayList(Theme), with_default: bool) std.mem.Allocator.Error!void {
        if (!with_default and std.mem.eql(u8, name, default_theme)) return;
        if (seen.items.len == max_themes) return;
        for (seen.items) |known| if (std.mem.eql(u8, known, name)) return;
        try seen.append(a, name);
        const theme = try loadTheme(context, a, bases, languages, name);
        try themes.append(a, theme);
        for (theme.parents) |parent| try visitOne(context, a, bases, languages, parent, seen, themes, false);
    }

    /// The first file or marker wins, so `<name>.disabled` silences an event
    /// that a parent theme has a sound for. Only regular files are offered to
    /// the player, but it opens the path itself: one replaced by a pipe in
    /// between holds that player until the service's limit, never a worker.
    pub fn find(self: Search, event: Event) !Match {
        const names = try namesOf(self.a, event);
        for (self.themes) |theme| for (theme.places) |place| for (names) |name| for (place.languages) |dir| {
            const base = try std.fmt.allocPrint(self.a, "{s}/{s}", .{ dir, name });
            if (kindOf(self.context, try std.fmt.allocPrint(self.a, "{s}.disabled", .{base})) == .file) return .{ .disabled = true };
            for (extensions) |extension| {
                const path = try std.fmt.allocPrint(self.a, "{s}{s}", .{ base, extension });
                if (kindOf(self.context, path) == .file) return .{ .path = path };
            }
        };
        return .{};
    }
};

pub const Match = struct { path: ?[]const u8 = null, disabled: bool = false };

/// The event's names in a theme: the exact ones, then without the last part.
fn namesOf(a: std.mem.Allocator, event: Event) ![]const []const u8 {
    var result: std.ArrayList([]const u8) = .empty;
    if (event == .bell) {
        try result.appendSlice(a, &.{ "bell-window-system", "bell-terminal", "bell-window" });
    }
    var name: []const u8 = @tagName(event);
    while (true) {
        try result.append(a, name);
        name = name[0 .. std.mem.lastIndexOfScalar(u8, name, '-') orelse break];
    }
    return result.items;
}

fn addPlace(context: Context, a: std.mem.Allocator, places: *std.ArrayList(Place), path: []const u8, languages: []const []const u8) !void {
    if (kindOf(context, path) != .directory) return;
    var found: std.ArrayList([]const u8) = .empty;
    for (languages) |language| {
        if (language.len == 0) {
            try found.append(a, path);
            continue;
        }
        const dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ path, language });
        if (kindOf(context, dir) == .directory) try found.append(a, dir);
    }
    try places.append(a, .{ .path = path, .languages = found.items });
}

/// The first index that can be read, in data directory order. One that is a
/// pipe, a device, a directory or too long counts as missing.
fn readIndex(a: std.mem.Allocator, bases: []const []const u8, name: []const u8) !?[]const u8 {
    for (bases) |base| if (try readOneIndex(a, base, name)) |index| return index;
    return null;
}

/// Distributions link indexes, so links count, but only to a regular file.
fn readOneIndex(a: std.mem.Allocator, base: []const u8, name: []const u8) !?[]const u8 {
    const path = try std.fmt.allocPrint(a, "{s}/{s}/index.theme", .{ base, name });
    return platform.fs.readRegular(a, path, max_index, true) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

const Subdir = struct { path: []const u8, profile: []const u8 };

fn loadTheme(context: Context, a: std.mem.Allocator, bases: []const []const u8, languages: []const []const u8, name: []const u8) std.mem.Allocator.Error!Theme {
    var subdirs: std.ArrayList(Subdir) = .empty;
    var parents: std.ArrayList([]const u8) = .empty;
    if (try readIndex(a, bases, name)) |index| {
        var listed = std.mem.tokenizeAny(u8, key_file.get(index, "Sound Theme", "Directories") orelse "", ",;");
        while (listed.next()) |raw| {
            const path = std.mem.trimEnd(u8, std.mem.trim(u8, raw, " \t\r"), "/");
            if (!validSubdir(path) or subdirs.items.len == max_subdirs) continue;
            const profile = key_file.get(index, std.mem.trim(u8, raw, " \t\r"), "OutputProfile") orelse key_file.get(index, path, "OutputProfile") orelse "";
            try subdirs.append(a, .{ .path = path, .profile = std.mem.trim(u8, profile, " \t\r") });
        }
        // Commas in the specification; older code here also took spaces.
        var inherited = std.mem.tokenizeAny(u8, key_file.get(index, "Sound Theme", "Inherits") orelse "", ",;");
        while (inherited.next()) |raw| {
            const parent = std.mem.trim(u8, raw, " \t\r");
            if (validName(parent)) try parents.append(a, parent);
        }
    }
    // A bare directory of sounds, as RediWM always accepted.
    if (subdirs.items.len == 0) try subdirs.appendSlice(a, &.{ .{ .path = "stereo", .profile = "stereo" }, .{ .path = "", .profile = "" } });

    var places: std.ArrayList(Place) = .empty;
    // Desktop events play in stereo; surround-only directories never match.
    for ([_][]const u8{ "stereo", "" }) |profile| for (subdirs.items) |subdir| {
        if (!std.mem.eql(u8, subdir.profile, profile)) continue;
        for (bases) |base| {
            const path = if (subdir.path.len > 0) try std.fmt.allocPrint(a, "{s}/{s}/{s}", .{ base, name, subdir.path }) else try std.fmt.allocPrint(a, "{s}/{s}", .{ base, name });
            try addPlace(context, a, &places, path, languages);
        }
    };
    return .{ .places = places.items, .parents = parents.items };
}

pub fn inspect(context: Context, a: std.mem.Allocator) !protocol.SoundsResult {
    const search = try Search.init(context, a);
    const rows = try a.alloc(protocol.SoundEventData, event_count);
    for (std.enums.values(Event), rows) |event, *row| {
        const match = try search.find(event);
        row.* = .{ .name = @tagName(event), .enabled = context.prefs.allows(event) and !match.disabled, .available = match.path != null, .path = match.path };
    }
    return .{ .theme = context.prefs.theme, .enabled = context.prefs.enabled, .player_available = (try playerPath(context, a)) != null, .events = rows };
}

pub const Failure = error{ SoundPlayerUnavailable, SoundEventDisabled, SoundEventUnavailable };

/// Builds an argv, never a shell command. `audition` plays an event the user
/// has turned off, for a preview; a theme's marker still silences it.
pub fn playbackArgs(context: Context, a: std.mem.Allocator, event: Event, audition: bool) ![]const []const u8 {
    if (!audition and !context.prefs.allows(event)) return error.SoundEventDisabled;
    const player_path = try playerPath(context, a) orelse return error.SoundPlayerUnavailable;
    const match = try (try Search.init(context, a)).find(event);
    if (match.disabled) return error.SoundEventDisabled;
    const path = match.path orelse return error.SoundEventUnavailable;
    const args = try a.alloc([]const u8, 5);
    args[0..5].* = .{ player_path, "--client-name=RediWM", "--property=media.role=event", "--", path };
    return args;
}

pub const Installed = struct { id: []const u8, name: []const u8 };

/// Themes with an index, by name. A theme in an earlier root hides a later
/// one of the same id.
pub fn installed(context: Context, a: std.mem.Allocator) ![]const Installed {
    var result: std.ArrayList(Installed) = .empty;
    for (try roots(context, a)) |base| {
        var dir = std.Io.Dir.cwd().openDir(context.io, base, .{ .iterate = true }) catch continue;
        defer dir.close(context.io);
        var entries = dir.iterate();
        next: while (entries.next(context.io) catch null) |entry| {
            if (result.items.len == max_listed) break;
            if ((entry.kind != .directory and entry.kind != .sym_link and entry.kind != .unknown) or !validName(entry.name)) continue;
            for (result.items) |known| if (std.mem.eql(u8, known.id, entry.name)) continue :next;
            const index = try readOneIndex(a, base, entry.name) orelse continue;
            if (std.mem.eql(u8, key_file.get(index, "Sound Theme", "Hidden") orelse "", "true")) continue;
            const id = try a.dupe(u8, entry.name);
            const title = std.mem.trim(u8, key_file.get(index, "Sound Theme", "Name") orelse "", " \t\r");
            const usable = title.len > 0 and title.len <= 128 and std.unicode.utf8ValidateSlice(title);
            try result.append(a, .{ .id = id, .name = if (usable) title else id });
        }
    }
    std.mem.sort(Installed, result.items, {}, struct {
        fn less(_: void, left: Installed, right: Installed) bool {
            return std.ascii.lessThanIgnoreCase(left.name, right.name);
        }
    }.less);
    return result.items;
}

test {
    _ = @import("sound_catalog_tests.zig");
}
