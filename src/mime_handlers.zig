//! Freedesktop application defaults for Desktop and Settings. All input and
//! returned strings belong to the caller's arena. Scan only on a worker.
const std = @import("std");
const ini = @import("key_file");
const mime = @import("mime_db.zig");
const apps = @import("start_menu/applications.zig");
const scan = @import("start_menu/scan.zig");
const A = std.mem.Allocator;
const eq = std.mem.eql;
const limit = 16 * 1024 * 1024;
var writes: std.Io.Mutex = .init;

pub const Handler = struct {
    app: apps.AppEntry,
    visible: bool,
    types: ini.List,
    fn supports(self: Handler, kind: []const u8, parents: bool) bool {
        var types = self.types;
        while (types.nextRaw()) |item| {
            if (if (parents) mime.isA(kind, item) else mime.equals(kind, item)) return true;
        }
        return false;
    }
};

fn home(a: A, env: std.process.Environ) ![]const u8 {
    if (env.getPosix("XDG_CONFIG_HOME")) |dir| if (std.fs.path.isAbsolute(dir)) return dir;
    return std.fs.path.join(a, &.{ env.getPosix("HOME") orelse return error.NoHome, ".config" });
}

fn read(a: A, io: std.Io, path: []const u8) !ini.MimeApps {
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(limit)) catch |err| switch (err) {
        error.FileNotFound => return .{ .content = "" },
        else => return err,
    };
    if (std.mem.indexOfScalar(u8, data, 0) != null) return error.InvalidMimeApps;
    return .{ .content = data };
}

pub fn readUser(a: A, io: std.Io, env: std.process.Environ) !ini.MimeApps {
    const path = try std.fs.path.join(a, &.{ try home(a, env), "mimeapps.list" });
    return read(a, io, path);
}

const Preferences = struct {
    defaults: std.ArrayList([]const u8) = .empty,
    added: std.ArrayList([]const u8) = .empty,
    removed: std.StringHashMapUnmanaged(void) = .empty,
    user_count: usize = 0,

    fn include(self: *Preferences, a: A, io: std.Io, path: []const u8, kind: []const u8, user: bool, desktop: bool) !void {
        const file = read(a, io, path) catch return;
        for ([_]ini.MimeApps.Group{ .defaults, .added, .removed }) |group| {
            if (desktop and group != .defaults) continue;
            var entries = file.entries(group);
            while (entries.next()) |entry| {
                if (!mime.equals(entry.key, kind)) continue;
                var ids: ini.List = .{ .raw = entry.value };
                while (try ids.next(a)) |raw| {
                    const id = std.mem.trim(u8, raw, " \t");
                    if (id.len == 0 or self.removed.contains(id)) continue;
                    switch (group) {
                        .defaults => {
                            try self.defaults.append(a, id);
                            if (user) self.user_count = self.defaults.items.len;
                        },
                        .added => try self.added.append(a, id),
                        .removed => try self.removed.put(a, id, {}),
                    }
                }
            }
        }
    }
    fn load(a: A, io: std.Io, env: std.process.Environ, kind: []const u8) !Preferences {
        var dirs: std.ArrayList([]const u8) = .empty;
        try dirs.append(a, try home(a, env));
        var configs = std.mem.tokenizeScalar(u8, env.getPosix("XDG_CONFIG_DIRS") orelse "/etc/xdg", ':');
        while (configs.next()) |dir| try dirs.append(a, dir);
        try dirs.appendSlice(a, try apps.resolveApplicationDirs(a, env));
        var result: Preferences = .{};
        for (dirs.items, 0..) |dir, index| {
            if (!std.fs.path.isAbsolute(dir)) continue;
            var desktops = std.mem.tokenizeScalar(u8, env.getPosix("XDG_CURRENT_DESKTOP") orelse "", ':');
            while (desktops.next()) |desktop| {
                if (std.mem.indexOfScalar(u8, desktop, '/') != null) continue;
                const path = try std.fmt.allocPrint(a, "{s}/{s}-mimeapps.list", .{ dir, try std.ascii.allocLowerString(a, desktop) });
                try result.include(a, io, path, kind, index == 0, true);
            }
            try result.include(a, io, try std.fs.path.join(a, &.{ dir, "mimeapps.list" }), kind, index == 0, false);
        }
        return result;
    }
};

pub fn browser(a: A, io: std.Io, env: std.process.Environ, entries: []const apps.AppEntry) ?*const apps.AppEntry {
    const prefs = Preferences.load(a, io, env, "x-scheme-handler/https") catch return null;
    for (prefs.defaults.items) |id| for (entries) |*entry| {
        if (eq(u8, id, entry.id)) return entry;
    };
    return null;
}

pub const Catalog = struct {
    entries: std.StringArrayHashMapUnmanaged(Handler) = .empty,
    pub fn load(a: A, io: std.Io, env: std.process.Environ) !Catalog {
        var result: Catalog = .{};
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var paths: std.StringHashMapUnmanaged(void) = .empty;
        const locale = apps.catalogLocale(@import("i18n").resolve("", env));
        for (try apps.resolveApplicationDirs(a, env)) |dir| {
            if (!std.fs.path.isAbsolute(dir)) continue;
            var sources: std.ArrayList(@import("start_menu/catalog_cache.zig").SourceIdent) = .empty;
            try scan.walkSources(a, io, dir, &sources, &paths);
            @import("start_menu/catalog_cache.zig").sortSources(sources.items);
            for (sources.items) |source| {
                const id = try a.dupe(u8, source.path[dir.len + 1 ..]);
                std.mem.replaceScalar(u8, id, '/', '-');
                if ((try seen.getOrPut(a, id)).found_existing) continue;
                const parsed = (apps.readLauncher(a, io, source.path, locale) catch continue) orelse continue;
                if (parsed.hidden or (parsed.exec == null and !parsed.dbus_activatable)) continue;
                if (parsed.try_exec) |exe| if (!apps.checkTryExec(exe, env)) continue;
                try result.entries.put(a, id, .{
                    .app = apps.AppEntry.fromDesktop(id, source.path, parsed),
                    .visible = parsed.visibleIn(env.getPosix("XDG_CURRENT_DESKTOP")),
                    .types = parsed.mime_types,
                });
            }
        }
        return result;
    }

    pub fn handlers(self: *const Catalog, a: A, io: std.Io, env: std.process.Environ, kind: []const u8) !Choices {
        const prefs = try Preferences.load(a, io, env, kind);
        var result: Choices = .{};
        for (prefs.defaults.items, 0..) |id, index| {
            if (self.entries.getPtr(id)) |entry| {
                try result.list.put(a, id, entry);
                result.explicit = index < prefs.user_count;
                break;
            }
        }
        for (prefs.added.items) |id| if (self.entries.getPtr(id)) |entry| {
            try result.list.put(a, id, entry);
        };
        for ([_]bool{ false, true }) |parents| for (self.entries.values()) |*entry| {
            if (!prefs.removed.contains(entry.app.id) and entry.supports(kind, parents)) try result.list.put(a, entry.app.id, entry);
        };
        return result;
    }
};

pub const Choices = struct {
    list: std.StringArrayHashMapUnmanaged(*const Handler) = .empty,
    explicit: bool = false,
    pub fn first(self: Choices) ?*const apps.AppEntry {
        if (self.list.count() == 0) return null;
        return &self.list.values()[0].app;
    }
};

/// Match Files' bundled-app override policy against only the user's own MIME
/// file. The bundled app remains the fallback even without a desktop entry.
pub fn hasUserAlternative(io: std.Io, env: std.process.Environ, kind: []const u8, bundled: []const u8) !bool {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const file = try readUser(a, io, env);
    var defaults = file.entries(.defaults);
    var catalog: ?Catalog = null;
    while (defaults.next()) |pair| {
        if (!mime.equals(pair.key, kind)) continue;
        var ids: ini.List = .{ .raw = pair.value };
        while (try ids.next(a)) |raw| {
            const id = std.mem.trim(u8, raw, " \t");
            if (id.len == 0 or std.mem.indexOfScalar(u8, id, 0) != null) continue;
            if (eq(u8, id, bundled)) break;
            if (catalog == null) catalog = try Catalog.load(a, io, env);
            if (catalog.?.entries.contains(id)) return true;
        }
    }
    return false;
}

fn setOne(a: A, file: *ini.MimeApps, kind: []const u8, id: []const u8) !void {
    file.content = try file.set(a, .defaults, kind, &.{id});
    for ([_]ini.MimeApps.Group{ .added, .removed }) |group| {
        var list: std.ArrayList([]const u8) = .empty;
        if (group == .added) try list.append(a, id);
        var ids = file.ids(group, kind);
        while (try ids.next(a)) |other| if (!eq(u8, other, id)) {
            try list.append(a, other);
        };
        file.content = try file.set(a, group, kind, list.items);
    }
}

pub fn save(io: std.Io, id: []const u8, kinds: []const []const u8) !void {
    const env: std.process.Environ = .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
    try saveIn(io, env, id, kinds);
}

pub fn saveIn(io: std.Io, env: std.process.Environ, id: []const u8, kinds: []const []const u8) !void {
    return saveWithPolicy(io, env, id, kinds, true);
}

/// Files' Open With remembers the chosen MIME type and aliases only. Unlike
/// the control center's file-manager selection, it must not rewrite the
/// independent file:// protocol handler.
pub fn saveOpenWith(io: std.Io, env: std.process.Environ, id: []const u8, kind: []const u8) !void {
    return saveWithPolicy(io, env, id, &.{kind}, false);
}

fn saveWithPolicy(io: std.Io, env: std.process.Environ, id: []const u8, kinds: []const []const u8, clear_file_scheme: bool) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const catalog = try Catalog.load(a, io, env);
    if (!catalog.entries.contains(id)) return error.ApplicationUnavailable;
    const path = try std.fs.path.join(a, &.{ try home(a, env), "mimeapps.list" });
    writes.lockUncancelable(io);
    defer writes.unlock(io);
    var file = try read(a, io, path);
    const original = file.content;
    for (kinds) |kind| {
        var defaults = file.entries(.defaults);
        while (defaults.next()) |entry| if (!eq(u8, kind, entry.key) and mime.equals(kind, entry.key)) {
            try setOne(a, &file, entry.key, id);
        };
        try setOne(a, &file, kind, id);
        if (clear_file_scheme and eq(u8, kind, "inode/directory")) {
            for ([_]ini.MimeApps.Group{ .defaults, .added, .removed }) |group| file.content = try file.set(a, group, "x-scheme-handler/file", &.{});
        }
    }
    try publish(a, io, path, original, file.content);
}

fn publish(a: A, io: std.Io, path: []const u8, original: []const u8, content: []const u8) !void {
    if (eq(u8, content, original)) return;
    var temp = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .make_path = true, .replace = true, .permissions = .fromMode(0o600) });
    defer temp.deinit(io);
    try temp.file.writeStreamingAll(io, content);
    try temp.file.sync(io);
    if (!eq(u8, original, (try read(a, io, path)).content)) return error.AssociationsChanged;
    try temp.replace(io);
}

/// Register an installed desktop entry as an additional handler. Preserve
/// explicit file-type and URL defaults. Claim only an otherwise unhandled URL
/// scheme; do not make a file type default merely by installing an AppImage.
pub fn registerIn(io: std.Io, env: std.process.Environ, id: []const u8, kinds: []const []const u8) !void {
    if (kinds.len == 0) return;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ try home(a, env), "mimeapps.list" });
    writes.lockUncancelable(io);
    defer writes.unlock(io);
    var file = try read(a, io, path);
    const original = file.content;
    const catalog = try Catalog.load(a, io, env);
    if (!catalog.entries.contains(id)) return error.ApplicationUnavailable;
    for (kinds) |kind| {
        var prefer_existing: ?[]const u8 = null;
        const choices = try catalog.handlers(a, io, env, kind);
        var other: ?[]const u8 = null;
        for (choices.list.keys()) |candidate| {
            if (!eq(u8, candidate, id)) {
                other = candidate;
                break;
            }
        }
        // Preserve usable explicit defaults. If there was an implicit
        // handler, keep it ahead of this newly added association without
        // introducing an explicit default that the user did not choose.
        const prefs = try Preferences.load(a, io, env, kind);
        var existing_default = false;
        for (prefs.defaults.items) |candidate| {
            if (catalog.entries.contains(candidate)) existing_default = true;
        }
        if (!existing_default) {
            if (other) |prior| {
                prefer_existing = prior;
            } else if (std.mem.startsWith(u8, kind, "x-scheme-handler/")) {
                try setOne(a, &file, kind, id);
            }
        }
        for ([_]ini.MimeApps.Group{ .added, .removed }) |group| {
            var list: std.ArrayList([]const u8) = .empty;
            var includes_id = false;
            if (group == .added) if (prefer_existing) |prior| try list.append(a, prior);
            var ids = file.ids(group, kind);
            while (try ids.next(a)) |candidate| {
                if (group == .added) if (prefer_existing) |prior| {
                    if (eq(u8, candidate, prior)) continue;
                };
                if (eq(u8, candidate, id)) {
                    if (group == .removed or includes_id) continue;
                    includes_id = true;
                }
                try list.append(a, candidate);
            }
            if (group == .added and !includes_id) try list.append(a, id);
            file.content = try file.set(a, group, kind, list.items);
        }
    }
    try publish(a, io, path, original, file.content);
}

test {
    _ = @import("mime_handlers_tests.zig");
}
