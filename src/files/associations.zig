//! MIME icons and application associations. File types and their icons come
//! from `mime_db` (shared-mime-info read directly); applications and defaults
//! go through the system GIO database so every other program agrees.
//! Icon candidates run on the directory worker; application snapshots belong
//! to the Open With dialog. Neither owns the UI icon cache.
const std = @import("std");
const mime_db = @import("../mime_db.zig");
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
    // All storage, including cached candidate lists, belongs to the snapshot.
    allocator: Allocator,
    by_type: std.StringHashMapUnmanaged([]const []const u8) = .empty,

    pub fn candidates(self: *Resolver, filename: [:0]const u8) ![]const []const u8 {
        // Filename globs come from shared-mime-info, including app-installed
        // types such as OpenSCAD. Never read arbitrary file contents here.
        const key = mime_db.guess(filename);
        if (self.by_type.get(key)) |cached| return cached;
        var names: std.ArrayList([]const u8) = .empty;
        var buffer: mime_db.IconBuffer = .{};
        const mime_icons = mime_db.iconNames(key, &buffer);
        // A specific file icon wins. A plain document fallback must not hide
        // the icon of the user's associated application.
        try appendMimeIcons(self.allocator, &names, mime_icons, true);
        var type_z: TypeZ = undefined;
        if (type_z.set(key)) |content_type| if (g_app_info_get_default_for_type(content_type, 0)) |app| {
            defer g_object_unref(app);
            if (g_app_info_get_icon(app)) |icon| try appendIcon(self.allocator, &names, icon, false);
        };
        try appendMimeIcons(self.allocator, &names, mime_icons, false);
        const result = try names.toOwnedSlice(self.allocator);
        try self.by_type.put(self.allocator, try self.allocator.dupe(u8, key), result);
        return result;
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
extern fn g_app_info_set_as_default_for_type(app: *anyopaque, content_type: [*:0]const u8, err: ?*?*anyopaque) c_int;
extern fn g_get_user_config_dir() [*:0]const u8;
extern fn g_key_file_new() *anyopaque;
extern fn g_key_file_unref(key_file: *anyopaque) void;
extern fn g_key_file_load_from_file(key_file: *anyopaque, filename: [*:0]const u8, flags: c_int, err: ?*?*anyopaque) c_int;
extern fn g_key_file_get_keys(key_file: *anyopaque, group: [*:0]const u8, length: ?*usize, err: ?*?*anyopaque) ?[*:null]?[*:0]u8;
extern fn g_strfreev(strings: ?[*:null]?[*:0]u8) void;
extern fn g_file_new_for_path(path: [*:0]const u8) *anyopaque;
extern fn g_app_info_launch(app: *anyopaque, files: ?*List, context: ?*anyopaque, err: ?*?*GError) c_int;

// GIO retains child ownership (no G_SPAWN_DO_NOT_REAP_CHILD).
pub const LaunchObserver = *const fn (*anyopaque, c_int, ?*anyopaque) callconv(.c) void;
extern fn g_desktop_app_info_get_type() usize;
extern fn g_file_get_uri(file: *anyopaque) ?[*:0]u8;
extern fn g_desktop_app_info_launch_uris_as_manager(app: *anyopaque, uris: ?*List, context: ?*anyopaque, flags: c_uint, child_setup: ?*const fn (?*anyopaque) callconv(.c) void, child_data: ?*anyopaque, observer: ?LaunchObserver, observer_data: ?*anyopaque, err: ?*?*GError) c_int;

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

    pub const Entry = struct {
        app: *anyopaque,
        name: []const u8,
        id: []const u8 = "",
        sort_key: []const u8 = "",
        icons: []const []const u8,
        is_default: bool,
    };

    pub fn init(allocator: Allocator, paths: []const []const u8, locale_name: []const u8) !Applications {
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
        const default = if (self.same_type) g_app_info_get_default_for_type(self.content_type, 0) else null;
        defer if (default) |app| g_object_unref(app);
        if (default) |app| try self.append(app, default, false);
        if (self.same_type) try self.appendList(g_app_info_get_all_for_type(self.content_type), default, false);
        self.recommended = self.entries.items.len;
        try self.appendList(g_app_info_get_all(), default, true);
        var locale = collation.Locale.init(locale_name) orelse collation.Locale.init("C").?;
        defer locale.deinit();
        for (self.entries.items) |*entry| entry.sort_key = try locale.key(a, entry.name);
        std.mem.sort(Entry, self.entries.items[self.recommended..], {}, struct {
            fn less(_: void, a_entry: Entry, b_entry: Entry) bool {
                return collation.order(a_entry.sort_key, b_entry.sort_key, a_entry.name, b_entry.name, "", "") == .lt;
            }
        }.less);
        return self;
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
        for (self.entries.items) |entry| if (g_app_info_equal(app, entry.app) != 0) return;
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
        for (self.entries.items) |entry| g_object_unref(entry.app);
        self.arena.deinit();
    }

    fn saveDefault(self: *Applications, app: *anyopaque) !void {
        // GIO merges aliases in file order when reading defaults, but its
        // setter updates only the exact key. An older video/x-matroska entry
        // can therefore override a newly saved video/matroska preference.
        const a = self.arena.child_allocator;
        const filename = try std.fmt.allocPrintSentinel(a, "{s}/mimeapps.list", .{g_get_user_config_dir()}, 0);
        defer a.free(filename);
        const key_file = g_key_file_new();
        defer g_key_file_unref(key_file);
        if (g_key_file_load_from_file(key_file, filename, 0, null) != 0) {
            if (g_key_file_get_keys(key_file, "Default Applications", null, null)) |keys| {
                defer g_strfreev(keys);
                var i: usize = 0;
                while (keys[i]) |key| : (i += 1) {
                    if (std.mem.eql(u8, std.mem.span(key), self.content_type)) continue;
                    if (!mime_db.equals(std.mem.span(key), self.content_type)) continue;
                    if (g_app_info_set_as_default_for_type(app, key, null) == 0) return error.DefaultFailed;
                }
            }
        }
        if (g_app_info_set_as_default_for_type(app, self.content_type, null) == 0) return error.DefaultFailed;
    }

    /// Creates an owned launch request that can safely cross a worker boundary.
    /// The request holds its own GIO reference and path copies; it does not borrow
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
            .app = g_object_ref(self.entries.items[index].app),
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

/// A self-contained launch request. Its GIO application reference and paths
/// remain valid after the picker or discovery snapshot has been destroyed.
pub const LaunchIntent = struct {
    allocator: Allocator,
    app: *anyopaque,
    paths: []const [:0]const u8,
    content_type: [:0]const u8,
    same_type: bool,
    remember: bool,

    pub fn deinit(self: *LaunchIntent) void {
        g_object_unref(self.app);
        for (self.paths) |path| self.allocator.free(path);
        self.allocator.free(self.paths);
        self.allocator.free(self.content_type);
        self.* = undefined;
    }

    pub fn appId(self: *const LaunchIntent) []const u8 {
        const value = g_app_info_get_id(self.app) orelse return "";
        return std.fs.path.stem(std.mem.span(value));
    }

    /// Runs on the host's worker thread. A successful open followed by a
    /// failed default update returns DefaultFailed, preserving Files semantics.
    pub fn execute(self: *const LaunchIntent, why: *Why) !void {
        return self.executeObserved(null, null, why);
    }

    /// Like execute, but reports child PIDs for Desktop's app-scope placement.
    /// D-Bus-activated applications may legitimately produce no PID.
    pub fn executeObserved(self: *const LaunchIntent, observer: ?LaunchObserver, observer_data: ?*anyopaque, why: *Why) !void {
        const files = try self.allocator.alloc(List, self.paths.len);
        defer self.allocator.free(files);
        for (self.paths, 0..) |path, i| files[i] = .{
            .data = g_file_new_for_path(path),
            .next = if (i + 1 < files.len) &files[i + 1] else null,
            .prev = if (i > 0) &files[i - 1] else null,
        };
        defer for (files) |file| g_object_unref(file.data);
        var err: ?*GError = null;
        if (observer != null and g_type_check_instance_is_a(self.app, g_desktop_app_info_get_type()) != 0) {
            const uris = try self.allocator.alloc(List, files.len);
            defer self.allocator.free(uris);
            var uri_count: usize = 0;
            defer for (uris[0..uri_count]) |uri| g_free(uri.data);
            for (files, 0..) |file, i| {
                const uri = g_file_get_uri(file.data) orelse return error.LaunchFailed;
                uris[i] = .{
                    .data = @ptrCast(uri),
                    .next = if (i + 1 < uris.len) &uris[i + 1] else null,
                    .prev = if (i > 0) &uris[i - 1] else null,
                };
                uri_count += 1;
            }
            if (g_desktop_app_info_launch_uris_as_manager(self.app, if (uris.len > 0) &uris[0] else null, null, 0, null, null, observer, observer_data, &err) == 0) {
                why.take(err);
                return error.LaunchFailed;
            }
        } else if (g_app_info_launch(self.app, if (files.len > 0) &files[0] else null, null, &err) == 0) {
            why.take(err);
            log.warn("could not open with {s}: {s}", .{ std.mem.span(g_app_info_get_display_name(self.app)), why.text() });
            return error.LaunchFailed;
        }
        // Any persistence error after a successful launch is partial success.
        if (self.remember) saveDefaultForType(self.allocator, self.app, self.content_type) catch return error.DefaultFailed;
    }
};

fn saveDefaultForType(allocator: Allocator, app: *anyopaque, content_type: [:0]const u8) !void {
    // GIO merges aliases in file order when reading defaults, but its setter
    // updates only the exact key. Update every existing MIME alias as well.
    const filename = try std.fmt.allocPrintSentinel(allocator, "{s}/mimeapps.list", .{g_get_user_config_dir()}, 0);
    defer allocator.free(filename);
    const key_file = g_key_file_new();
    defer g_key_file_unref(key_file);
    if (g_key_file_load_from_file(key_file, filename, 0, null) != 0) {
        if (g_key_file_get_keys(key_file, "Default Applications", null, null)) |keys| {
            defer g_strfreev(keys);
            var i: usize = 0;
            while (keys[i]) |key| : (i += 1) {
                if (std.mem.eql(u8, std.mem.span(key), content_type)) continue;
                if (!mime_db.equals(std.mem.span(key), content_type)) continue;
                if (g_app_info_set_as_default_for_type(app, key, null) == 0) return error.DefaultFailed;
            }
        }
    }
    if (g_app_info_set_as_default_for_type(app, content_type, null) == 0) return error.DefaultFailed;
}

extern fn g_app_info_get_id(app: *anyopaque) ?[*:0]const u8;
extern fn g_key_file_get_string(key_file: *anyopaque, group: [*:0]const u8, key: [*:0]const u8, err: ?*?*anyopaque) ?[*:0]u8;

/// Whether the user chose, in their own mimeapps.list, a default application
/// for this file's type other than `bundled_id`. GIO's own default also names
/// whatever happens to be installed first, which is not a choice: a bundled
/// app that has no explicit rival keeps its files.
pub fn hasExplicitDefault(path: []const u8, bundled_id: []const u8) bool {
    const filename = std.heap.c_allocator.dupeSentinel(u8, path, 0) catch return false;
    defer std.heap.c_allocator.free(filename);
    const content_type = mime_db.guess(filename);
    const list = std.fmt.allocPrintSentinel(std.heap.c_allocator, "{s}/mimeapps.list", .{g_get_user_config_dir()}, 0) catch return false;
    defer std.heap.c_allocator.free(list);
    const key_file = g_key_file_new();
    defer g_key_file_unref(key_file);
    if (g_key_file_load_from_file(key_file, list, 0, null) == 0) return false;
    const keys = g_key_file_get_keys(key_file, "Default Applications", null, null) orelse return false;
    defer g_strfreev(keys);
    var i: usize = 0;
    while (keys[i]) |key| : (i += 1) {
        if (!mime_db.equals(std.mem.span(key), content_type)) continue;
        const value = g_key_file_get_string(key_file, "Default Applications", key, null) orelse continue;
        defer g_free(value);
        if (choosesOther(std.mem.span(value), bundled_id, installed)) return true;
    }
    return false;
}

/// Whether a `mimeapps.list` value (desktop ids, preferred first) picks an
/// app other than `bundled_id`. Like GIO, it skips ids no longer installed:
/// an app the user chose and then removed is no choice now, and with every
/// listed app gone the bundled one keeps the file.
pub fn choosesOther(value: []const u8, bundled_id: []const u8, isInstalled: *const fn ([]const u8) bool) bool {
    var ids = std.mem.tokenizeScalar(u8, value, ';');
    while (ids.next()) |raw| {
        const id = std.mem.trim(u8, raw, " \t");
        if (id.len == 0) continue;
        if (std.mem.eql(u8, id, bundled_id)) return false;
        if (isInstalled(id)) return true;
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

test "a removed app in mimeapps.list is no choice; the first installed one is" {
    const fake = struct {
        fn isInstalled(id: []const u8) bool {
            return std.mem.eql(u8, id, "vim.desktop") or std.mem.eql(u8, id, "rediwm-editor.desktop");
        }
    }.isInstalled;
    const bundled = "rediwm-editor.desktop";
    try std.testing.expect(!choosesOther("org.gnome.TextEditor.desktop;", bundled, fake));
    try std.testing.expect(!choosesOther("org.gnome.TextEditor.desktop;rediwm-editor.desktop;", bundled, fake));
    try std.testing.expect(choosesOther("org.gnome.TextEditor.desktop;vim.desktop;", bundled, fake));
    try std.testing.expect(!choosesOther("rediwm-editor.desktop;vim.desktop", bundled, fake));
    try std.testing.expect(!choosesOther("", bundled, fake));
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

    pub fn id(self: *const DefaultApplication) []const u8 {
        const value = g_app_info_get_id(self.handle) orelse return "";
        return std.fs.path.stem(std.mem.span(value));
    }

    pub fn deinit(self: *DefaultApplication) void {
        g_object_unref(self.handle);
        self.* = undefined;
    }

    /// Observe newly spawned PIDs without acquiring ownership. D-Bus
    /// activation may succeed without invoking the observer.
    pub fn launchObserved(self: *const DefaultApplication, filename: [:0]const u8, observer: LaunchObserver, data: ?*anyopaque, why: *Why) !void {
        if (g_type_check_instance_is_a(self.handle, g_desktop_app_info_get_type()) == 0)
            return self.launch(filename, why);
        const file = g_file_new_for_path(filename);
        defer g_object_unref(file);
        const uri = g_file_get_uri(file) orelse return error.LaunchFailed;
        defer g_free(uri);
        var uris: List = .{ .data = @ptrCast(uri) };
        var err: ?*GError = null;
        if (g_desktop_app_info_launch_uris_as_manager(self.handle, &uris, null, 0, null, null, observer, data, &err) == 0) {
            why.take(err);
            return error.LaunchFailed;
        }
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
