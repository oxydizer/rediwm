//! MIME icons and application associations. File types and their icons come
//! from `mime_db` (shared-mime-info read directly); applications and defaults
//! use the native MIME catalog and writer shared with Desktop and Settings.
//! Application activation and process launches use the shared native opener.
//! Icon candidates run on the directory worker; application snapshots belong
//! to the Open With dialog. Neither owns the UI icon cache.
const std = @import("std");
const mime_db = @import("../mime_db.zig");
const mime_handlers = @import("../mime_handlers.zig");
const exec_parser = @import("../start_menu/exec.zig");
const native_open = @import("../start_menu/open_files.zig");
const collation = @import("collation.zig");
const Allocator = std.mem.Allocator;

pub const Resolver = struct {
    // Candidate lists belong to the listing snapshot. The native application
    // catalog is private worker scratch and is discarded after the scan.
    allocator: Allocator,
    io: std.Io,
    environ: std.process.Environ,
    scratch: std.heap.ArenaAllocator,
    catalog: ?mime_handlers.Catalog = null,
    catalog_attempted: bool = false,
    by_type: std.StringHashMapUnmanaged([]const []const u8) = .empty,

    pub fn init(allocator: Allocator, io: std.Io, environ: std.process.Environ) Resolver {
        return .{ .allocator = allocator, .io = io, .environ = environ, .scratch = std.heap.ArenaAllocator.init(std.heap.c_allocator) };
    }

    pub fn deinit(self: *Resolver) void {
        self.scratch.deinit();
        self.* = undefined;
    }

    fn associatedIcon(self: *Resolver, kind: []const u8) ?[]const u8 {
        const mem = self.scratch.allocator();
        if (!self.catalog_attempted) {
            self.catalog_attempted = true;
            self.catalog = mime_handlers.Catalog.load(mem, self.io, self.environ) catch null;
        }
        const catalog = if (self.catalog) |*value| value else return null;
        const choices = catalog.handlers(mem, self.io, self.environ, kind) catch return null;
        const app = choices.first() orelse return null;
        const icon = app.icon orelse return null;
        return if (icon.len != 0) icon else null;
    }

    fn candidatesFor(self: *Resolver, kind: []const u8, mime_icons: []const []const u8) ![]const []const u8 {
        if (self.by_type.get(kind)) |cached| return cached;
        var names: std.ArrayList([]const u8) = .empty;
        try appendMimeIcons(self.allocator, &names, mime_icons, true);
        if (self.associatedIcon(kind)) |icon| {
            try appendApplicationIcon(self.allocator, &names, icon);
        }
        try appendMimeIcons(self.allocator, &names, mime_icons, false);
        const result = try names.toOwnedSlice(self.allocator);
        try self.by_type.put(self.allocator, kind, result);
        return result;
    }

    pub fn candidates(self: *Resolver, filename: [:0]const u8) ![]const []const u8 {
        // Filename globs come from shared-mime-info, including app-installed
        // types such as OpenSCAD. Never read arbitrary file contents here.
        const kind = mime_db.guess(filename);
        if (self.by_type.get(kind)) |cached| return cached;
        var buffer: mime_db.IconBuffer = .{};
        return self.candidatesFor(kind, mime_db.iconNames(kind, &buffer));
    }
};

/// The names a themed GIO icon for the type would carry: each name, then each
/// again with a "-symbolic" suffix as a last resort.
fn appendMimeIcons(a: Allocator, names: *std.ArrayList([]const u8), mime_icons: []const []const u8, specific_only: bool) !void {
    for (mime_icons) |name| {
        if (specific_only and genericDocument(name)) continue;
        try appendName(a, names, name);
    }
    for (mime_icons) |name| {
        if (specific_only and genericDocument(name)) continue;
        const symbolic = try std.fmt.allocPrint(a, "{s}-symbolic", .{name});
        defer a.free(symbolic);
        try appendName(a, names, symbolic);
    }
}

fn genericDocument(name: []const u8) bool {
    const base = if (std.mem.endsWith(u8, name, "-symbolic")) name[0 .. name.len - "-symbolic".len] else name;
    return std.mem.eql(u8, base, "text-x-generic") or std.mem.eql(u8, base, "application-x-generic") or std.mem.eql(u8, base, "application-octet-stream");
}

fn appendName(a: Allocator, names: *std.ArrayList([]const u8), name: []const u8) !void {
    for (names.items) |existing| if (std.mem.eql(u8, existing, name)) return;
    try names.append(a, try a.dupe(u8, name));
}

fn appendApplicationIcon(a: Allocator, names: *std.ArrayList([]const u8), icon: []const u8) !void {
    if (icon.len == 0) return;
    try appendName(a, names, icon);
    if (std.fs.path.isAbsolute(icon)) return;
    if (std.mem.endsWith(u8, icon, "-symbolic")) {
        try appendName(a, names, icon[0 .. icon.len - "-symbolic".len]);
    } else {
        const symbolic = try std.fmt.allocPrint(a, "{s}-symbolic", .{icon});
        defer a.free(symbolic);
        try appendName(a, names, symbolic);
    }
}

pub fn dupeCandidates(a: Allocator, names: []const []const u8) ![]const []const u8 {
    const result = try a.alloc([]const u8, names.len);
    for (names, 0..) |name, i| result[i] = try a.dupe(u8, name);
    return result;
}

const log = std.log.scoped(.files);

/// Bounded launch failure detail for the status bar and log.
pub const Why = struct {
    buf: [240]u8 = undefined,
    len: usize = 0,

    pub fn text(self: *const Why) []const u8 {
        return self.buf[0..self.len];
    }

    fn take(self: *Why, err: anyerror) void {
        const message = @errorName(err);
        self.len = @min(message.len, self.buf.len);
        @memcpy(self.buf[0..self.len], message[0..self.len]);
    }
};

/// A dialog-owned snapshot: directory rescans cannot change its launch targets.
pub const Applications = struct {
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(Entry) = .empty,
    paths: []const [:0]const u8 = &.{},
    content_type: [:0]const u8 = "application/octet-stream",
    same_type: bool = true,
    recommended: usize = 0,
    pub const Entry = struct {
        name: []const u8,
        id: []const u8 = "",
        sort_key: []const u8 = "",
        icons: []const []const u8,
        is_default: bool,
    };

    pub fn forPaths(allocator: Allocator, paths: []const []const u8) !Applications {
        var self: Applications = .{ .arena = std.heap.ArenaAllocator.init(allocator) };
        errdefer self.deinit();
        const a = self.arena.allocator();
        const owned = try a.alloc([:0]const u8, paths.len);
        for (paths, 0..) |path, i| {
            owned[i] = try a.dupeSentinel(u8, path, 0);
            const kind = mime_db.guess(owned[i]);
            if (i == 0) self.content_type = try a.dupeSentinel(u8, kind, 0) else if (!std.mem.eql(u8, self.content_type, kind)) self.same_type = false;
        }
        self.paths = owned;
        return self;
    }

    pub fn init(allocator: Allocator, paths: []const []const u8, locale_name: []const u8) !Applications {
        const env: std.process.Environ = .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
        var threaded: std.Io.Threaded = .init_single_threaded;
        return discover(allocator, threaded.io(), env, paths, locale_name);
    }

    /// Both hosts use this same native catalog snapshot. Keep only owned
    /// display data and desktop IDs in the dialog, not discovery scratch.
    pub fn discover(allocator: Allocator, io: std.Io, env: std.process.Environ, paths: []const []const u8, locale_name: []const u8) !Applications {
        var self = try forPaths(allocator, paths);
        errdefer self.deinit();
        var scratch = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        const catalog = try mime_handlers.Catalog.load(a, io, env);
        const choices = if (self.same_type) try catalog.handlers(a, io, env, self.content_type) else mime_handlers.Choices{};
        for (choices.list.values(), 0..) |item, i| try self.appendNative(item, i == 0);
        self.recommended = self.entries.items.len;
        for (catalog.entries.values()) |*item| {
            if (item.visible and !choices.list.contains(item.app.id)) try self.appendNative(item, false);
        }
        try self.sortOthers(locale_name);
        return self;
    }

    fn appendNative(self: *Applications, item: *const mime_handlers.Handler, is_default: bool) !void {
        const app = item.app;
        if (!app.dbus_activatable and exec_parser.fileArguments(app.exec) == .none) return;
        const a = self.arena.allocator();
        var icons: std.ArrayList([]const u8) = .empty;
        if (app.icon) |icon| try appendApplicationIcon(a, &icons, icon);
        try self.entries.append(a, .{
            .name = try a.dupe(u8, app.name),
            .id = try a.dupe(u8, app.id),
            .icons = try icons.toOwnedSlice(a),
            .is_default = is_default,
        });
    }

    pub fn sortOthers(self: *Applications, locale_name: []const u8) !void {
        const a = self.arena.allocator();
        var locale = collation.Locale.init(locale_name) orelse collation.Locale.init("C").?;
        defer locale.deinit();
        for (self.entries.items) |*entry| entry.sort_key = try locale.key(a, entry.name);
        std.mem.sort(Entry, self.entries.items[self.recommended..], {}, struct {
            fn less(_: void, a_entry: Entry, b_entry: Entry) bool {
                return collation.order(a_entry.sort_key, b_entry.sort_key, a_entry.name, b_entry.name, "", "") == .lt;
            }
        }.less);
    }

    pub fn deinit(self: *Applications) void {
        self.arena.deinit();
    }

    /// Creates an owned launch request that can safely cross a worker boundary.
    /// The request owns its application ID and paths. It never borrows this
    /// dialog's snapshot or allocator; launch re-resolves the selected ID.
    pub fn launchIntent(self: *const Applications, index: usize, remember: bool) !LaunchIntent {
        if (index >= self.entries.items.len) return error.InvalidApplication;
        const allocator = std.heap.c_allocator;
        const paths = try allocator.alloc([:0]const u8, self.paths.len);
        errdefer allocator.free(paths);
        var copied: usize = 0;
        errdefer for (paths[0..copied]) |path| allocator.free(path);
        for (self.paths, 0..) |path, i| {
            paths[i] = try allocator.dupeSentinel(u8, path, 0);
            copied += 1;
        }
        const content_type = try allocator.dupeSentinel(u8, self.content_type, 0);
        errdefer allocator.free(content_type);
        return .{
            .allocator = allocator,
            .id = try allocator.dupe(u8, self.entries.items[index].id),
            .paths = paths,
            .content_type = content_type,
            .same_type = self.same_type,
            .remember = remember and self.same_type,
        };
    }
};

/// A self-contained launch request. Its application ID and paths
/// remain valid after the picker or discovery snapshot has been destroyed.
pub const LaunchIntent = struct {
    allocator: Allocator,
    id: []const u8,
    paths: []const [:0]const u8,
    content_type: [:0]const u8,
    same_type: bool,
    remember: bool,

    pub fn deinit(self: *LaunchIntent) void {
        self.allocator.free(self.id);
        for (self.paths) |path| self.allocator.free(path);
        self.allocator.free(self.paths);
        self.allocator.free(self.content_type);
        self.* = undefined;
    }

    /// Runs on the host's worker thread. A successful open followed by a
    /// failed default update returns DefaultFailed, preserving Files semantics.
    pub fn execute(self: *const LaunchIntent, host: native_open.Host, why: *Why) !void {
        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const catalog = try mime_handlers.Catalog.load(a, host.io, host.environ);
        const item = catalog.entries.getPtr(self.id) orelse return error.InvalidApplication;
        var started: native_open.Started = .{};
        native_open.open(host, a, &item.app, self.paths, &started) catch |err| {
            why.take(err);
            log.warn("could not open with {s}: {s}", .{ item.app.name, why.text() });
            return error.LaunchFailed;
        };
        // Any persistence error after a successful launch is partial success.
        if (self.remember) mime_handlers.saveOpenWith(host.io, host.environ, self.id, self.content_type) catch return error.DefaultFailed;
    }
};

/// An explicit rival for a bundled app must be present and usable in the
/// user's own MIME configuration, not merely first in the system catalog.
pub fn hasExplicitDefault(path: []const u8, bundled_id: []const u8) bool {
    const env: std.process.Environ = .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
    var threaded: std.Io.Threaded = .init_single_threaded;
    return mime_handlers.hasUserAlternative(threaded.io(), env, mime_db.guess(path), bundled_id) catch false;
}

fn nativeDefaultId(a: Allocator, io: std.Io, env: std.process.Environ, kind: []const u8) ![]const u8 {
    const catalog = try mime_handlers.Catalog.load(a, io, env);
    const choices = try catalog.handlers(a, io, env, kind);
    return (choices.first() orelse return error.NoDefaultApplication).id;
}

/// Launch through exactly the same MIME default that Open With displays.
pub fn launchDefault(host: native_open.Host, path: []const u8, why: *Why) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const catalog = try mime_handlers.Catalog.load(a, host.io, host.environ);
    const choices = try catalog.handlers(a, host.io, host.environ, mime_db.guess(path));
    const app = choices.first() orelse return error.NoDefaultApplication;
    var started: native_open.Started = .{};
    native_open.open(host, a, app, &.{path}, &started) catch |err| {
        why.take(err);
        return error.LaunchFailed;
    };
}

/// Keep the bundled PDF viewer fallback, but honor an explicit alternative.
pub fn hasAlternativeDefault(path: []const u8, bundled_id: []const u8) bool {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const env: std.process.Environ = .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
    var threaded: std.Io.Threaded = .init_single_threaded;
    const id = nativeDefaultId(arena.allocator(), threaded.io(), env, mime_db.guess(path)) catch return false;
    return !std.mem.eql(u8, id, bundled_id);
}

test "native listing icons retain MIME and application precedence after catalog retirement" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var values: [4:null]?[*:0]const u8 = undefined;
    inline for (.{ "XDG_CONFIG_HOME={s}", "XDG_CONFIG_DIRS={s}/missing", "XDG_DATA_HOME={s}/user", "XDG_DATA_DIRS={s}/system" }, 0..) |pattern, i| {
        values[i] = (try std.fmt.allocPrintSentinel(a, pattern, .{root}, 0)).ptr;
    }
    const env: std.process.Environ = .{ .block = .{ .slice = &values } };
    try tmp.dir.createDirPath(io, "user/applications");
    try tmp.dir.writeFile(io, .{ .sub_path = "user/applications/chosen.desktop", .data = "[Desktop Entry]\nType=Application\nName=Chosen\nIcon=chosen-tool\nExec=/bin/true %F\nMimeType=application/x-fixture;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "user/applications/other.desktop", .data = "[Desktop Entry]\nType=Application\nName=Other\nIcon=other-tool\nExec=/bin/true %F\nMimeType=application/x-fixture;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "mimeapps.list", .data = "[Default Applications]\napplication/x-fixture=chosen.desktop;\n" });
    var resolver = Resolver.init(a, io, env);
    const icons = try resolver.candidatesFor("application/x-fixture", &.{ "specific-file", "application-x-generic" });
    const fallback = try resolver.candidatesFor("application/x-unknown-fixture", &.{"application-x-generic"});
    try testing.expectEqual(icons.ptr, (try resolver.candidatesFor("application/x-fixture", &.{})).ptr);
    resolver.deinit();
    // Returned strings must remain valid when worker scratch is destroyed.
    const expected = [_][]const u8{ "specific-file", "specific-file-symbolic", "chosen-tool", "chosen-tool-symbolic", "application-x-generic", "application-x-generic-symbolic" };
    try testing.expectEqual(expected.len, icons.len);
    for (expected, icons) |want, got| try testing.expectEqualStrings(want, got);
    try testing.expectEqualStrings("application-x-generic", fallback[0]);
}

test "shared Open With discovery keeps recommended and visible others, owns launch intent" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var values: [4:null]?[*:0]const u8 = undefined;
    inline for (.{ "XDG_CONFIG_HOME={s}", "XDG_CONFIG_DIRS={s}/missing", "XDG_DATA_HOME={s}/user", "XDG_DATA_DIRS={s}/system" }, 0..) |pattern, i| {
        values[i] = (try std.fmt.allocPrintSentinel(a, pattern, .{root}, 0)).ptr;
    }
    const env: std.process.Environ = .{ .block = .{ .slice = &values } };
    try tmp.dir.createDirPath(io, "user/applications");
    const path = "/tmp/fixture-native-open-with.unknown-extension";
    const kind = mime_db.guess(path);
    for ([_]struct { id: []const u8, name: []const u8 }{
        .{ .id = "chosen", .name = "Chosen" },
        .{ .id = "second", .name = "Second" },
    }) |item| {
        const filename = try std.fmt.allocPrint(a, "user/applications/{s}.desktop", .{item.id});
        const contents = try std.fmt.allocPrint(a, "[Desktop Entry]\nType=Application\nName={s}\nIcon=tool\nExec=/bin/true %F\nMimeType={s};\n", .{ item.name, kind });
        try tmp.dir.writeFile(io, .{ .sub_path = filename, .data = contents });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "user/applications/other.desktop", .data = "[Desktop Entry]\nType=Application\nName=Other\nExec=/bin/true %U\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "user/applications/hidden.desktop", .data = "[Desktop Entry]\nType=Application\nName=Hidden\nExec=/bin/true %U\nNoDisplay=true\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "user/applications/no-args.desktop", .data = "[Desktop Entry]\nType=Application\nName=No Args\nExec=/bin/true\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "mimeapps.list", .data = try std.fmt.allocPrint(a, "[Default Applications]\n{s}=missing.desktop;chosen.desktop;\n", .{kind}) });
    var picker = try Applications.discover(testing.allocator, io, env, &.{path}, "C");
    try testing.expectEqual(@as(usize, 2), picker.recommended);
    try testing.expectEqual(@as(usize, 3), picker.entries.items.len);
    try testing.expectEqualStrings("chosen.desktop", picker.entries.items[0].id);
    try testing.expect(picker.entries.items[0].is_default);
    try testing.expectEqualStrings("other.desktop", picker.entries.items[2].id);
    var intent = try picker.launchIntent(0, true);
    picker.deinit();
    defer intent.deinit();
    try testing.expectEqualStrings("chosen.desktop", intent.id);
    try testing.expectEqualStrings(path, intent.paths[0]);
    try testing.expect(intent.remember);
    try testing.expectEqualStrings("chosen.desktop", try nativeDefaultId(a, io, env, kind));
    try testing.expect(try mime_handlers.hasUserAlternative(io, env, kind, "bundled.desktop"));
    try testing.expect(!try mime_handlers.hasUserAlternative(io, env, kind, "chosen.desktop"));

    var mixed = try Applications.discover(testing.allocator, io, env, &.{ path, "/tmp/fixture-folder/" }, "C");
    defer mixed.deinit();
    try testing.expect(!mixed.same_type);
    try testing.expectEqual(@as(usize, 0), mixed.recommended);
    var mixed_intent = try mixed.launchIntent(0, true);
    defer mixed_intent.deinit();
    try testing.expect(!mixed_intent.remember and mixed_intent.paths.len == 2);
}
