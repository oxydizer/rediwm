//! Where Xcursor themes are found, and what spawned clients are told.
//!
//! The build installs the phinger-cursors themes into `share/icons` next to
//! `bin/` (zig-out/ or /usr/local), which is not on libXcursor's default
//! path. `init` prepends it to XCURSOR_PATH for this process (wlroots' and
//! Xwayland's loaders) and remembers the value for children.
const std = @import("std");
const i18n = @import("i18n");
const hypr_theme = @import("hyprcursor/theme.zig");
const hypr_meta = @import("hyprcursor/meta.zig");

/// The config value that follows the system cursor theme.
pub const system_theme = @import("ui").xcursor.Theme.system_theme;

/// libXcursor's search path when XCURSOR_PATH is unset, plus /usr/local.
const default_path = @import("ui").xcursor.Theme.default_path;

var search_path: ?[:0]u8 = null;
/// RediWM's own `share/icons`; its themes list first in the picker.
var bundled_dir: ?[]u8 = null;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

pub fn init(allocator: std.mem.Allocator, io: std.Io) void {
    if (search_path != null) return;
    const exe_dir = std.process.executableDirPathAlloc(io, allocator) catch return;
    defer allocator.free(exe_dir);
    const icons = std.fs.path.resolve(allocator, &.{ exe_dir, "..", "share", "icons" }) catch return;
    if (bundled_dir) |old| allocator.free(old);
    bundled_dir = icons;
    const inherited = if (std.c.getenv("XCURSOR_PATH")) |value| std.mem.span(value) else default_path;
    const user_icons = if (std.c.getenv("XDG_DATA_HOME")) |data| std.fmt.allocPrint(allocator, "{s}/icons", .{std.mem.span(data)}) catch return else allocator.dupe(u8, "~/.local/share/icons") catch return;
    defer allocator.free(user_icons);
    const value = std.fmt.allocPrintSentinel(allocator, "{s}:{s}:{s}", .{ icons, user_icons, inherited }, 0) catch return;
    if (setenv("XCURSOR_PATH", value.ptr, 1) != 0) {
        allocator.free(value);
        return;
    }
    search_path = value;
}

pub fn deinit(allocator: std.mem.Allocator) void {
    if (search_path) |path| allocator.free(path);
    search_path = null;
    if (bundled_dir) |dir| allocator.free(dir);
    bundled_dir = null;
}

/// XCURSOR_PATH to hand children, or null to leave theirs alone.
pub fn childSearchPath() ?[]const u8 {
    return search_path;
}

/// The theme name wlroots should load: null means its default search
/// (XCURSOR_THEME, then "default").
pub fn managerTheme(name: []const u8) ?[]const u8 {
    if (name.len == 0 or std.mem.eql(u8, name, system_theme)) return null;
    return name;
}

pub const Format = enum { system, xcursor, hyprcursor };

pub const Theme = struct {
    /// Directory name. `default` is the system Xcursor alias.
    id: []const u8,
    /// Manifest name, or `Name=` from an Xcursor index.theme, else the id.
    label: []const u8,
    /// Built with RediWM (share/icons next to the binary).
    bundled: bool = false,
    format: Format = .xcursor,
};

pub const Choice = struct {
    id: []const u8,
    format: Format,
};

// Shared exact-ID registry: also used by non-compositor drag previews.
const cursor_variants = @import("cursor_variants.zig");
pub const Family = cursor_variants.Family;
pub const Appearance = cursor_variants.Appearance;
pub const Hand = cursor_variants.Hand;
pub const Variant = cursor_variants.Variant;
const family_entries = cursor_variants.entries;

pub fn familyLabel(family: Family) []const u8 {
    return switch (family) {
        .phinger => "RediWM Default",
        .neumorph => "Phinger Cursors Neumorph",
    };
}

/// Exact-ID registry: a third-party theme with a similar display name is
/// never silently folded into a bundled family.
pub fn variantFor(id: []const u8) ?Variant {
    return cursor_variants.variantFor(id);
}

/// Choose a concrete installed variant, preferring native Hyprcursor over
/// the Xcursor companion when both are present. Missing variants are null.
pub fn choiceForVariant(themes: []const Theme, wanted: Variant) ?Choice {
    // Explicit registry order is the artwork preference. A compiled native
    // match wins over its Xcursor companion, but does not displace an
    // intentionally preferred different artwork variant.
    for (family_entries) |entry| {
        if (!std.meta.eql(entry.variant, wanted)) continue;
        var fallback: ?Choice = null;
        for (themes) |candidate| {
            if (!std.mem.eql(u8, candidate.id, entry.id)) continue;
            const choice: Choice = .{ .id = candidate.id, .format = candidate.format };
            if (candidate.format == .hyprcursor) return choice;
            if (fallback == null) fallback = choice;
        }
        if (fallback) |choice| return choice;
    }
    return null;
}

/// Select a family without silently choosing an unrelated installed theme.
/// The active appearance and handedness win when that variant is available.
pub fn choiceForFamily(themes: []const Theme, family: Family, preferred: ?Variant) ?Choice {
    if (preferred) |current| {
        if (choiceForVariant(themes, .{ .family = family, .appearance = current.appearance, .hand = current.hand })) |choice| return choice;
    }
    for ([_]Appearance{ .light, .dark }) |appearance| {
        for ([_]Hand{ .right, .left }) |hand| {
            if (choiceForVariant(themes, .{ .family = family, .appearance = appearance, .hand = hand })) |choice| return choice;
        }
    }
    return null;
}

/// One entry per known family, plus individual entries for unrecognized
/// themes. The identity remains a concrete Choice when not grouped.
pub const PickerOption = union(enum) {
    family: Family,
    concrete: Choice,

    pub fn label(self: PickerOption, themes: []const Theme) []const u8 {
        return switch (self) {
            .family => |family| familyLabel(family),
            .concrete => |choice| blk: {
                const index = indexOf(themes, choice) orelse break :blk choice.id;
                break :blk themes[index].label;
            },
        };
    }
};

/// Keep both views in the section arena. A capability change can arrive
/// while an old selector still borrows its labels and indices.
pub const PickerCache = struct {
    pub const View = struct {
        themes: []const Theme = &.{},
        options: []const PickerOption = &.{},
    };
    views: [2]?View = .{ null, null },

    pub fn get(self: *PickerCache, arena: std.mem.Allocator, installed: []const Theme, available: bool) !View {
        const slot = &self.views[@intFromBool(available)];
        if (slot.*) |cached| return cached;
        var themes = installed;
        if (!available) {
            const filtered = try arena.alloc(Theme, installed.len);
            var count: usize = 0;
            for (installed) |item| {
                if (item.format == .hyprcursor) continue;
                filtered[count] = item;
                count += 1;
            }
            themes = filtered[0..count];
        }
        const view = View{ .themes = themes, .options = try pickerOptions(arena, themes) };
        slot.* = view;
        return view;
    }

    pub fn current(self: *const PickerCache, available: bool, control_id: usize) ?View {
        if (control_id != @intFromBool(available)) return null;
        return self.views[control_id];
    }
};

pub fn pickerOptions(arena: std.mem.Allocator, themes: []const Theme) ![]PickerOption {
    var options: std.ArrayList(PickerOption) = .empty;
    errdefer options.deinit(arena);
    for (themes) |installed| {
        if (variantFor(installed.id)) |variant| {
            var known = false;
            for (options.items) |option| {
                switch (option) {
                    .family => |family| {
                        if (family == variant.family) known = true;
                    },
                    .concrete => {},
                }
            }
            if (!known) try options.append(arena, .{ .family = variant.family });
        } else {
            try options.append(arena, .{ .concrete = .{ .id = installed.id, .format = installed.format } });
        }
    }
    return try options.toOwnedSlice(arena);
}

pub fn pickerIndex(options: []const PickerOption, active: Choice) ?usize {
    const active_variant = variantFor(active.id);
    for (options, 0..) |option, i| {
        switch (option) {
            .family => |family| {
                if (active_variant) |variant| {
                    if (variant.family == family) return i;
                }
            },
            .concrete => |choice| {
                if (choice.format == active.format and std.mem.eql(u8, choice.id, active.id)) return i;
            },
        }
    }
    return null;
}

/// Installed Xcursor themes (directories on XCURSOR_PATH with a `cursors/`
/// subdirectory): the system entry, then RediWM's bundled themes, then the
/// rest, each group sorted by label. First path
/// wins for a duplicate name, as for the loaders. Allocated in `arena`.
pub fn list(arena: std.mem.Allocator, io: std.Io) ![]Theme {
    var themes: std.ArrayList(Theme) = .empty;
    try themes.append(arena, .{ .id = system_theme, .label = i18n.tr("System default"), .format = .system });
    const path = if (std.c.getenv("XCURSOR_PATH")) |value| std.mem.span(value) else default_path;
    const home = if (std.c.getenv("HOME")) |h| std.mem.span(h) else "";
    var dirs = std.mem.splitScalar(u8, path, ':');
    while (dirs.next()) |raw| {
        if (raw.len == 0) continue;
        const base = if (raw[0] == '~') try std.fmt.allocPrint(arena, "{s}{s}", .{ home, raw[1..] }) else raw;
        const bundled = if (bundled_dir) |dir| std.mem.eql(u8, std.mem.trimEnd(u8, base, "/"), dir) else false;
        var dir = std.Io.Dir.cwd().openDir(io, base, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var entries = dir.iterate();
        while (entries.next(io) catch null) |entry| {
            // "default" is the system alias that the first entry already covers.
            if (std.mem.eql(u8, entry.name, system_theme) or entry.name[0] == '.') continue;
            if (std.mem.indexOfAny(u8, entry.name, "\"\\") != null) continue;
            if (indexOf(themes.items, .{ .id = entry.name, .format = .xcursor }) != null) continue;
            const cursors = try std.fmt.allocPrint(arena, "{s}/{s}/cursors", .{ base, entry.name });
            var cursors_dir = std.Io.Dir.cwd().openDir(io, cursors, .{}) catch continue;
            cursors_dir.close(io);
            const id = try arena.dupe(u8, entry.name);
            const index_path = try std.fmt.allocPrint(arena, "{s}/{s}/index.theme", .{ base, entry.name });
            const index = @import("platform").fs.readRegular(arena, index_path, 64 << 10, true) catch "";
            try themes.append(arena, .{ .id = id, .label = themeName(index) orelse id, .bundled = bundled, .format = .xcursor });
        }
    }
    try appendHyprcursorThemes(arena, io, &themes);
    std.mem.sort(Theme, themes.items[1..], {}, struct {
        fn lessThan(_: void, left: Theme, right: Theme) bool {
            if (left.bundled != right.bundled) return left.bundled;
            return std.ascii.lessThanIgnoreCase(left.label, right.label);
        }
    }.lessThan);
    disambiguate(arena, themes.items);
    return themes.items;
}

/// What the cursor picker should show. A non-empty Hyprcursor id wins, including
/// when its files are missing and the companion is on screen.
pub fn choiceFor(xcursor_id: []const u8, hypr_id: []const u8) Choice {
    if (hypr_id.len > 0) return .{ .id = hypr_id, .format = .hyprcursor };
    if (managerTheme(xcursor_id) == null) return .{ .id = system_theme, .format = .system };
    return .{ .id = xcursor_id, .format = .xcursor };
}

pub fn indexOf(themes: []const Theme, choice: Choice) ?usize {
    for (themes, 0..) |theme, i| {
        if (theme.format == choice.format and std.mem.eql(u8, theme.id, choice.id)) return i;
    }
    return null;
}

/// First matching Hyprcursor directory, in the same order as the picker.
/// The caller frees the path.
pub fn hyprcursorPath(allocator: std.mem.Allocator, io: std.Io, id: []const u8) !?[]u8 {
    if (!validHyprId(id)) return null;
    var roots: std.ArrayList([]u8) = .empty;
    defer {
        for (roots.items) |root| allocator.free(root);
        roots.deinit(allocator);
    }
    try collectHyprRoots(allocator, &roots);
    for (roots.items) |root| {
        const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ root, id });
        if (std.Io.Dir.cwd().openDir(io, path, .{ .follow_symlinks = false })) |dir| {
            defer dir.close(io);
            if (hypr_theme.hasManifest(io, dir)) return path;
        } else |_| {}
        allocator.free(path);
    }
    return null;
}

fn appendHyprcursorThemes(arena: std.mem.Allocator, io: std.Io, themes: *std.ArrayList(Theme)) !void {
    var roots: std.ArrayList([]u8) = .empty;
    defer roots.deinit(arena);
    try collectHyprRoots(arena, &roots);
    for (roots.items) |root| {
        const bundled = if (bundled_dir) |dir| std.mem.eql(u8, std.mem.trimEnd(u8, root, "/"), dir) else false;
        var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var entries = dir.iterate();
        while (entries.next(io) catch null) |entry| {
            if (entry.kind != .directory or !validHyprId(entry.name)) continue;
            if (indexOf(themes.items, .{ .id = entry.name, .format = .hyprcursor }) != null) continue;
            const theme_dir = dir.openDir(io, entry.name, .{ .follow_symlinks = false }) catch continue;
            defer theme_dir.close(io);
            if (!hypr_theme.hasManifest(io, theme_dir)) continue;
            const id = try arena.dupe(u8, entry.name);
            const label = hyprLabel(arena, io, theme_dir) orelse id;
            try themes.append(arena, .{ .id = id, .label = label, .bundled = bundled, .format = .hyprcursor });
        }
    }
}

fn collectHyprRoots(allocator: std.mem.Allocator, roots: *std.ArrayList([]u8)) !void {
    if (bundled_dir) |dir| try appendRoot(allocator, roots, dir);
    const home = if (std.c.getenv("HOME")) |value| std.mem.span(value) else "";
    if (std.c.getenv("XDG_DATA_HOME")) |value| {
        const path = try std.fmt.allocPrint(allocator, "{s}/icons", .{std.mem.span(value)});
        defer allocator.free(path);
        try appendRoot(allocator, roots, path);
    } else if (home.len > 0) {
        const path = try std.fmt.allocPrint(allocator, "{s}/.local/share/icons", .{home});
        defer allocator.free(path);
        try appendRoot(allocator, roots, path);
    }
    if (home.len > 0) {
        const path = try std.fmt.allocPrint(allocator, "{s}/.icons", .{home});
        defer allocator.free(path);
        try appendRoot(allocator, roots, path);
    }
    const data_dirs = if (std.c.getenv("XDG_DATA_DIRS")) |value| std.mem.span(value) else "/usr/local/share:/usr/share";
    var dirs = std.mem.splitScalar(u8, data_dirs, ':');
    while (dirs.next()) |entry| {
        if (entry.len == 0) continue;
        const path = try std.fmt.allocPrint(allocator, "{s}/icons", .{entry});
        defer allocator.free(path);
        try appendRoot(allocator, roots, path);
    }
}

fn appendRoot(allocator: std.mem.Allocator, roots: *std.ArrayList([]u8), path: []const u8) !void {
    const trimmed = std.mem.trimEnd(u8, path, "/");
    if (trimmed.len == 0) return;
    for (roots.items) |have| if (std.mem.eql(u8, have, trimmed)) return;
    try roots.append(allocator, try allocator.dupe(u8, trimmed));
}

fn validHyprId(id: []const u8) bool {
    return id.len != 0 and id[0] != '.' and std.mem.indexOfAny(u8, id, "/\r\n\"") == null and hypr_meta.safeRelative(id);
}

fn hyprLabel(arena: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) ?[]u8 {
    const manifest = hypr_theme.readManifest(arena, io, dir) catch return null;
    defer hypr_meta.deinitManifest(arena, manifest);
    if (manifest.name.len == 0) return null;
    return arena.dupe(u8, manifest.name) catch null;
}

fn disambiguate(arena: std.mem.Allocator, themes: []Theme) void {
    for (themes, 0..) |theme, index| {
        if (!labelCollides(themes, index)) continue;
        themes[index].label = switch (theme.format) {
            .system => std.fmt.allocPrint(arena, "{s} ({s})", .{ theme.label, i18n.tr("System") }) catch continue,
            .xcursor => std.fmt.allocPrint(arena, "{s} ({s})", .{ theme.label, i18n.tr("Xcursor") }) catch continue,
            .hyprcursor => std.fmt.allocPrint(arena, "{s} ({s})", .{ theme.label, i18n.tr("Hyprcursor") }) catch continue,
        };
    }
    for (themes, 0..) |theme, index| {
        if (!labelCollides(themes, index)) continue;
        themes[index].label = std.fmt.allocPrint(arena, "{s}, {s}", .{ theme.label, theme.id }) catch continue;
    }
}

fn labelCollides(themes: []const Theme, index: usize) bool {
    for (themes, 0..) |other, other_index| {
        if (other_index != index and std.ascii.eqlIgnoreCase(other.label, themes[index].label)) return true;
    }
    return false;
}

/// `Name=` in the `[Icon Theme]` group.
fn themeName(index: []const u8) ?[]const u8 {
    var pairs = @import("key_file").entries(index, "Icon Theme");
    while (pairs.next()) |pair| {
        if (std.mem.eql(u8, pair.key, "Name") and pair.value.len > 0) return pair.value;
    }
    return null;
}

fn containsDir(path: []const u8, dir: []const u8) bool {
    var parts = std.mem.splitScalar(u8, path, ':');
    while (parts.next()) |entry| {
        if (std.mem.eql(u8, std.mem.trimEnd(u8, entry, "/"), dir)) return true;
    }
    return false;
}

test "system theme keeps wlroots' default lookup" {
    try std.testing.expectEqual(@as(?[]const u8, null), managerTheme("default"));
    try std.testing.expectEqual(@as(?[]const u8, null), managerTheme(""));
    try std.testing.expectEqualStrings("phinger-cursors-dark", managerTheme("phinger-cursors-dark").?);
}

test "search path entries match with or without a trailing slash" {
    try std.testing.expect(containsDir("/a/share/icons/:/usr/share/icons", "/a/share/icons"));
    try std.testing.expect(!containsDir("/a/share/icons2", "/a/share/icons"));
}

test "theme names come from the Icon Theme group only" {
    try std.testing.expectEqualStrings("Phinger Cursors (dark)", themeName("[Icon Theme]\nName=Phinger Cursors (dark)\nComment=x\n").?);
    try std.testing.expectEqualStrings("Real", themeName("[Other]\nName=Wrong\n[Icon Theme]\nName[de]=Nein\nName = Real\n").?);
    try std.testing.expectEqual(@as(?[]const u8, null), themeName("[Icon Theme]\nInherits=Adwaita\n"));
}

test "known cursor families use explicit variant metadata" {
    for (family_entries) |entry| {
        const actual = variantFor(entry.id) orelse return error.TestUnexpectedResult;
        try std.testing.expect(std.meta.eql(entry.variant, actual));
    }
    try std.testing.expect(variantFor("phinger-cursors-neumorph-dark-left-custom") == null);
    try std.testing.expect(variantFor("another-phinger-cursors-dark") == null);
    try std.testing.expect(variantFor("Adwaita") == null);
}

test "variant selection prefers Hyprcursor and never substitutes another variant" {
    const themes = [_]Theme{
        .{ .id = "default", .label = "System", .format = .system },
        .{ .id = "phinger-cursors-neumorph-dark-left", .label = "Neumorph X", .format = .xcursor },
        .{ .id = "phinger-cursors-neumorph-dark", .label = "Neumorph Dark", .format = .hyprcursor },
        .{ .id = "phinger-cursors-neumorph-dark-left", .label = "Neumorph H", .format = .hyprcursor },
    };
    const wanted: Variant = .{ .family = .neumorph, .appearance = .dark, .hand = .left };
    const chosen = choiceForVariant(&themes, wanted) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(Format.hyprcursor, chosen.format);
    try std.testing.expectEqualStrings("phinger-cursors-neumorph-dark-left", chosen.id);
    try std.testing.expect(choiceForVariant(&themes, .{ .family = .neumorph, .appearance = .light, .hand = .left }) == null);
    const xonly = choiceForVariant(themes[0..2], wanted) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(Format.xcursor, xonly.format);
}

test "picker collapses known cursor variants and keeps third-party choices" {
    const a = std.testing.allocator;
    const themes = [_]Theme{
        .{ .id = "default", .label = "System", .format = .system },
        .{ .id = "phinger-cursors-neumorph-light", .label = "Neumorph Light", .format = .xcursor },
        .{ .id = "phinger-cursors-neumorph-light", .label = "Neumorph Light (Hypr)", .format = .hyprcursor },
        .{ .id = "phinger-cursors-neumorph-dark-left", .label = "Neumorph Dark Left", .format = .xcursor },
        .{ .id = "third-party-neumorph", .label = "Other Neumorph", .format = .xcursor },
    };
    const options = try pickerOptions(a, &themes);
    defer a.free(options);
    try std.testing.expectEqual(@as(usize, 3), options.len);
    try std.testing.expectEqual(@as(?usize, 1), pickerIndex(options, .{ .id = "phinger-cursors-neumorph-dark-left", .format = .xcursor }));
    try std.testing.expectEqual(@as(?usize, 2), pickerIndex(options, .{ .id = "third-party-neumorph", .format = .xcursor }));
    try std.testing.expectEqualStrings("Phinger Cursors Neumorph", options[1].label(&themes));
    try std.testing.expectEqualStrings("Other Neumorph", options[2].label(&themes));
}

test "family selection retains appearance and hand when available" {
    const themes = [_]Theme{
        .{ .id = "phinger-cursors-neumorph-light", .label = "Light" },
        .{ .id = "phinger-cursors-neumorph-dark-left", .label = "Dark Left", .format = .hyprcursor },
    };
    const selected = choiceForFamily(&themes, .neumorph, .{ .family = .phinger, .appearance = .dark, .hand = .left }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("phinger-cursors-neumorph-dark-left", selected.id);
    const fallback = choiceForFamily(&themes, .neumorph, null) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("phinger-cursors-neumorph-light", fallback.id);
    try std.testing.expect(choiceForFamily(&themes, .phinger, null) == null);
}

test "approved inverted dark-left theme wins over the original artwork" {
    const themes = [_]Theme{
        .{ .id = "phinger-cursors-neumorph-dark-left", .label = "Original", .format = .hyprcursor },
        .{ .id = "phinger-neumorph-dark-left-inverted-hybrid", .label = "Approved inverted", .format = .xcursor },
    };
    const wanted: Variant = .{ .family = .neumorph, .appearance = .dark, .hand = .left };
    const chosen = choiceForVariant(&themes, wanted) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("phinger-neumorph-dark-left-inverted-hybrid", chosen.id);
    try std.testing.expectEqual(Format.xcursor, chosen.format);
}

test "native settings cursor picker switches capability without reusing stale options" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const light = "phinger-cursors-neumorph-light";
    const installed = [_]Theme{
        .{ .id = "Adwaita", .label = "Adwaita" },
        .{ .id = light, .label = "Light X" },
        .{ .id = light, .label = "Light H", .format = .hyprcursor },
        .{ .id = "phinger-cursors-neumorph-dark", .label = "Dark H", .format = .hyprcursor },
        .{ .id = "phinger-cursors-neumorph-light-left", .label = "Left H", .format = .hyprcursor },
        .{ .id = "other", .label = "Other H", .format = .hyprcursor },
    };
    const preferred = variantFor("Adwaita");
    var cache: PickerCache = .{};
    const full = try cache.get(a, &installed, true);
    const hypr = choiceForFamily(full.themes, .neumorph, preferred).?;
    try t.expect(hypr.format == .hyprcursor and std.mem.eql(u8, light, hypr.id));
    try t.expect(indexOf(full.themes, .{ .id = hypr.id, .format = .xcursor }) != null);
    try t.expectEqual(@as(usize, 3), full.options.len);
    const nested = try cache.get(a, &installed, false);
    try t.expect(cache.current(false, 1) == null and cache.current(true, 0) == null);
    try t.expectEqual(@as(usize, 2), nested.options.len);
    const companion = choiceForFamily(nested.themes, .neumorph, preferred).?;
    try t.expect(companion.format == .xcursor and std.mem.eql(u8, light, companion.id));
    try t.expectEqual(@as(?usize, 1), pickerIndex(nested.options, companion));
    try t.expect(pickerIndex(nested.options, .{ .id = "other", .format = .hyprcursor }) == null);
    for (installed[3..5]) |item| {
        const variant = variantFor(item.id).?;
        try t.expect(choiceForVariant(full.themes, variant).?.format == .hyprcursor);
        try t.expect(choiceForVariant(nested.themes, variant) == null);
    }
    const restored = try cache.get(a, &installed, true);
    try t.expect(restored.options.ptr == full.options.ptr);
    var only_hypr: PickerCache = .{};
    const none = try only_hypr.get(a, installed[2..], false);
    try t.expect(none.options.len == 0 and choiceForFamily(none.themes, .neumorph, preferred) == null);
}
