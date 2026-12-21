//! MIME icons and application associations. File types and their icons come
//! from `mime_db` (shared-mime-info read directly); applications and defaults
//! use GIO discovery and launch; remembered defaults use the native XDG
//! writer shared with the desktop and Settings.
//! Icon candidates run on the directory worker; application snapshots belong
//! to the Open With dialog. Neither owns the UI icon cache.
const std = @import("std");
const key_file = @import("key_file");
const mime_db = @import("../mime_db.zig");
const mime_handlers = @import("../mime_handlers.zig");
const collation = @import("collation.zig");
const Allocator = std.mem.Allocator;

// GLib headers cannot be translated by Zig; declare the stable GIO ABI only.
extern fn g_app_info_get_default_for_type(content_type: [*:0]const u8, must_support_uris: c_int) ?*anyopaque;
extern fn g_app_info_get_icon(app: *anyopaque) ?*anyopaque;
extern fn g_themed_icon_get_type() usize;
extern fn g_file_icon_get_type() usize;
extern fn g_type_check_instance_is_a(instance: *anyopaque, gtype: usize) c_int;
extern fn g_themed_icon_get_names(icon: *anyopaque) [*:null]const ?[*:0]const u8;
extern fn g_file_icon_get_file(icon: *anyopaque) *anyopaque;
extern fn g_file_get_path(file: *anyopaque) ?[*:0]u8;
extern fn g_object_unref(object: *anyopaque) void;
extern fn g_free(memory: ?*anyopaque) void;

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
            // Desktop entries provide a themed name or an absolute path.
            // Preserve a regular/symbolic fallback for a themed icon.
            try appendName(self.allocator, &names, icon);
            if (!std.fs.path.isAbsolute(icon)) {
                if (std.mem.endsWith(u8, icon, "-symbolic")) {
                    try appendName(self.allocator, &names, icon[0 .. icon.len - "-symbolic".len]);
                } else {
                    const symbolic = try std.fmt.allocPrint(self.scratch.allocator(), "{s}-symbolic", .{icon});
                    try appendName(self.allocator, &names, symbolic);
                }
            }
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

/// A MIME type as a C string for GIO calls; types longer than the buffer
/// cannot be real and simply have no application lookup.
const TypeZ = struct {
    buf: [256]u8,

    fn set(self: *TypeZ, mime: []const u8) ?[*:0]const u8 {
        if (mime.len >= self.buf.len) return null;
        @memcpy(self.buf[0..mime.len], mime);
        self.buf[mime.len] = 0;
        return @ptrCast(&self.buf);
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

fn appendIcon(a: Allocator, names: *std.ArrayList([]const u8), icon: *anyopaque, specific_only: bool) !void {
    if (g_type_check_instance_is_a(icon, g_themed_icon_get_type()) != 0) {
        const candidates = g_themed_icon_get_names(icon);
        var i: usize = 0;
        while (candidates[i]) |candidate| : (i += 1) {
            const name = std.mem.span(candidate);
            if (specific_only and genericDocument(name)) continue;
            try appendName(a, names, name);
        }
    } else if (g_type_check_instance_is_a(icon, g_file_icon_get_type()) != 0) {
        const path = g_file_get_path(g_file_icon_get_file(icon)) orelse return;
        defer g_free(path);
        try appendName(a, names, std.mem.span(path));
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

pub fn dupeCandidates(a: Allocator, names: []const []const u8) ![]const []const u8 {
    const result = try a.alloc([]const u8, names.len);
    for (names, 0..) |name, i| result[i] = try a.dupe(u8, name);
    return result;
}

const List = extern struct {
    data: *anyopaque,
    next: ?*List = null,
    prev: ?*List = null,
};
extern fn g_list_free(list: ?*List) void;
extern fn g_object_ref(object: *anyopaque) *anyopaque;
extern fn g_app_info_get_all() ?*List;
extern fn g_app_info_get_all_for_type(content_type: [*:0]const u8) ?*List;
extern fn g_app_info_equal(a: *anyopaque, b: *anyopaque) c_int;
extern fn g_app_info_should_show(app: *anyopaque) c_int;
extern fn g_app_info_get_display_name(app: *anyopaque) [*:0]const u8;
extern fn g_app_info_supports_files(app: *anyopaque) c_int;
extern fn g_app_info_supports_uris(app: *anyopaque) c_int;
extern fn g_file_new_for_path(path: [*:0]const u8) *anyopaque;
extern fn g_app_info_launch(app: *anyopaque, files: ?*List, context: ?*anyopaque, err: ?*?*GError) c_int;

const GError = extern struct { domain: u32, code: c_int, message: ?[*:0]const u8 };
extern fn g_error_free(err: *GError) void;

const log = std.log.scoped(.files);

/// Why a launch failed, in GLib's words ("Failed to execute child process
/// …"), for the status bar and the log.
pub const Why = struct {
    buf: [240]u8 = undefined,
    len: usize = 0,

    pub fn text(self: *const Why) []const u8 {
        return self.buf[0..self.len];
    }

    fn take(self: *Why, err: ?*GError) void {
        const failure = err orelse return;
        defer g_error_free(failure);
        const message = std.mem.span(failure.message orelse return);
        var length = @min(message.len, self.buf.len);
        while (length > 0 and length < message.len and message[length] & 0xc0 == 0x80) length -= 1;
        @memcpy(self.buf[0..length], message[0..length]);
        self.len = length;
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
    // Files retains GIO objects. Desktop owns only arena-backed desktop IDs.
    refs: ?Refs = null,
    const Refs = struct {
        retain: *const fn (*anyopaque) callconv(.c) *anyopaque,
        release: *const fn (*anyopaque) callconv(.c) void,
    };

    pub const Entry = struct {
        app: ?*anyopaque = null,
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
        var self = try forPaths(allocator, paths);
        errdefer self.deinit();
        self.refs = .{ .retain = g_object_ref, .release = g_object_unref };
        const default = if (self.same_type) g_app_info_get_default_for_type(self.content_type, 0) else null;
        defer if (default) |app| g_object_unref(app);
        if (default) |app| try self.append(app, default, false);
        if (self.same_type) try self.appendList(g_app_info_get_all_for_type(self.content_type), default, false);
        self.recommended = self.entries.items.len;
        try self.appendList(g_app_info_get_all(), default, true);
        try self.sortOthers(locale_name);
        return self;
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

    fn appendList(self: *Applications, list: ?*List, default: ?*anyopaque, visible_only: bool) !void {
        defer {
            var node = list;
            while (node) |iterator| : (node = iterator.next) g_object_unref(iterator.data);
            g_list_free(list);
        }
        var node = list;
        while (node) |iterator| : (node = iterator.next) try self.append(iterator.data, default, visible_only);
    }

    fn append(self: *Applications, app: *anyopaque, default: ?*anyopaque, visible_only: bool) !void {
        if ((visible_only and g_app_info_should_show(app) == 0) or
            (g_app_info_supports_files(app) == 0 and g_app_info_supports_uris(app) == 0)) return;
        for (self.entries.items) |entry| if (g_app_info_equal(app, entry.app.?) != 0) return;
        const a = self.arena.allocator();
        var names: std.ArrayList([]const u8) = .empty;
        if (g_app_info_get_icon(app)) |icon| try appendIcon(a, &names, icon, false);
        try self.entries.append(a, .{
            .app = app,
            .name = try a.dupe(u8, std.mem.span(g_app_info_get_display_name(app))),
            .id = if (g_app_info_get_id(app)) |id| try a.dupe(u8, std.mem.span(id)) else "",
            .icons = try names.toOwnedSlice(a),
            .is_default = if (default) |current| g_app_info_equal(app, current) != 0 else false,
        });
        _ = g_object_ref(app);
    }

    pub fn deinit(self: *Applications) void {
        if (self.refs) |refs| for (self.entries.items) |entry| refs.release(entry.app.?);
        self.arena.deinit();
    }

    /// Creates an owned launch request that can safely cross a worker boundary.
    /// The request owns its application ID, optional GIO reference and paths. It never borrows
    /// this dialog's snapshot or allocator.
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
            .refs = self.refs,
            .app = if (self.refs) |refs| refs.retain(self.entries.items[index].app.?) else null,
            .paths = paths,
            .content_type = content_type,
            .same_type = self.same_type,
            .remember = remember and self.same_type,
        };
    }

    pub fn launch(self: *Applications, index: usize, remember: bool) !void {
        var intent = try self.launchIntent(index, remember);
        defer intent.deinit();
        var why: Why = .{};
        try intent.execute(&why);
    }
};

/// A self-contained launch request. Its application ID and paths
/// remain valid after the picker or discovery snapshot has been destroyed.
pub const LaunchIntent = struct {
    allocator: Allocator,
    app: ?*anyopaque,
    refs: ?Applications.Refs,
    id: []const u8,
    paths: []const [:0]const u8,
    content_type: [:0]const u8,
    same_type: bool,
    remember: bool,

    pub fn deinit(self: *LaunchIntent) void {
        if (self.refs) |refs| refs.release(self.app.?);
        self.allocator.free(self.id);
        for (self.paths) |path| self.allocator.free(path);
        self.allocator.free(self.paths);
        self.allocator.free(self.content_type);
        self.* = undefined;
    }

    /// Runs on the host's worker thread. A successful open followed by a
    /// failed default update returns DefaultFailed, preserving Files semantics.
    pub fn execute(self: *const LaunchIntent, why: *Why) !void {
        const app = self.app orelse return error.InvalidApplication;
        const files = try self.allocator.alloc(List, self.paths.len);
        defer self.allocator.free(files);
        for (self.paths, 0..) |path, i| files[i] = .{
            .data = g_file_new_for_path(path),
            .next = if (i + 1 < files.len) &files[i + 1] else null,
            .prev = if (i > 0) &files[i - 1] else null,
        };
        defer for (files) |file| g_object_unref(file.data);
        var err: ?*GError = null;
        if (g_app_info_launch(app, if (files.len > 0) &files[0] else null, null, &err) == 0) {
            why.take(err);
            log.warn("could not open with {s}: {s}", .{ std.mem.span(g_app_info_get_display_name(app)), why.text() });
            return error.LaunchFailed;
        }
        // Any persistence error after a successful launch is partial success.
        if (self.remember) saveDefaultForType(self.id, self.content_type) catch return error.DefaultFailed;
    }
};

fn userMimeApps(arena: Allocator) !key_file.MimeApps {
    const env: std.process.Environ = .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
    var threaded: std.Io.Threaded = .init_single_threaded;
    return mime_handlers.readUser(arena, threaded.io(), env);
}

fn saveDefaultForType(id: []const u8, content_type: [:0]const u8) !void {
    if (id.len == 0) return error.DefaultFailed;
    const env: std.process.Environ = .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
    var threaded: std.Io.Threaded = .init_single_threaded;
    // Native writer updates MIME aliases in one atomic transaction.
    return mime_handlers.saveOpenWith(threaded.io(), env, id, content_type);
}

extern fn g_app_info_get_id(app: *anyopaque) ?[*:0]const u8;

/// Whether the user chose, in their own mimeapps.list, a default application
/// for this file's type other than `bundled_id`. GIO's own default also names
/// whatever happens to be installed first, which is not a choice: a bundled
/// app that has no explicit rival keeps its files.
pub fn hasExplicitDefault(path: []const u8, bundled_id: []const u8) bool {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const file = userMimeApps(arena.allocator()) catch return false;
    const content_type = mime_db.guess(path);
    var defaults = file.entries(.defaults);
    while (defaults.next()) |pair| {
        if (!mime_db.equals(pair.key, content_type)) continue;
        const chosen = key_file.MimeApps.preferred(arena.allocator(), .{ .raw = pair.value }, bundled_id, installed) catch return false;
        if (!std.mem.eql(u8, chosen.?, bundled_id)) return true;
    }
    return false;
}

extern fn g_desktop_app_info_new(desktop_id: [*:0]const u8) ?*anyopaque;

fn installed(id: []const u8) bool {
    const id_z = std.heap.c_allocator.dupeSentinel(u8, id, 0) catch return false;
    defer std.heap.c_allocator.free(id_z);
    const app = g_desktop_app_info_new(id_z) orelse return false;
    g_object_unref(app);
    return true;
}

/// Launch through the same MIME default that Open With displays. A URI-based
/// launch can pick the handler for file:// instead of the file's content type.
/// A failed launch leaves GLib's reason in `why`.
pub fn launchDefault(path: []const u8, why: *Why) !void {
    const filename = try std.heap.c_allocator.dupeSentinel(u8, path, 0);
    defer std.heap.c_allocator.free(filename);
    var app = try DefaultApplication.resolve(filename);
    defer app.deinit();
    try app.launch(filename, why);
}

/// Owned MIME default, independent of the host's launch and placement policy.
pub const DefaultApplication = struct {
    handle: *anyopaque,

    pub fn resolve(filename: [:0]const u8) !DefaultApplication {
        var kind: TypeZ = undefined;
        const content_type = kind.set(mime_db.guess(filename)) orelse return error.NoDefaultApplication;
        return .{ .handle = g_app_info_get_default_for_type(content_type, 0) orelse return error.NoDefaultApplication };
    }

    pub fn deinit(self: *DefaultApplication) void {
        g_object_unref(self.handle);
        self.* = undefined;
    }

    pub fn launch(self: *const DefaultApplication, filename: [:0]const u8, why: *Why) !void {
        const file = g_file_new_for_path(filename);
        defer g_object_unref(file);
        var files: List = .{ .data = file };
        var err: ?*GError = null;
        if (g_app_info_launch(self.handle, &files, null, &err) == 0) {
            why.take(err);
            return error.LaunchFailed;
        }
    }
};

/// Keep the bundled PDF viewer fallback, but honor an explicit alternative.
pub fn hasAlternativeDefault(path: []const u8, bundled_id: []const u8) bool {
    const filename = std.heap.c_allocator.dupeSentinel(u8, path, 0) catch return false;
    defer std.heap.c_allocator.free(filename);
    var kind: TypeZ = undefined;
    const content_type = kind.set(mime_db.guess(filename)) orelse return false;
    const app = g_app_info_get_default_for_type(content_type, 0) orelse return false;
    defer g_object_unref(app);
    const id = g_app_info_get_id(app) orelse return true;
    return !std.mem.eql(u8, std.mem.span(id), bundled_id);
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
