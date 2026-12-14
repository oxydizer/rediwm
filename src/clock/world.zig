//! A saved place has an identity of its own. San Francisco and Los Angeles
//! can coexist even though their clocks use the same rules.
const std = @import("std");
const c = @import("c_gfx");
const tr = @import("i18n").tr;
const ui = @import("ui");
const kit = @import("app_kit");
const zones = @import("config").zones;
const Zone = @import("timezone.zig").Zone;
const Allocator = std.mem.Allocator;

pub const max_rows = 64;
pub const Place = struct {
    id: []const u8,
    zone: []const u8,
    city: []const u8,
    country: []const u8,
    missing: bool = false,
};

const aliases = [_]struct { id: []const u8, city: []const u8, zone: []const u8 }{
    .{ .id = "san-francisco", .city = "San Francisco", .zone = "America/Los_Angeles" },
    .{ .id = "seattle", .city = "Seattle", .zone = "America/Los_Angeles" },
    .{ .id = "boston", .city = "Boston", .zone = "America/New_York" },
    .{ .id = "washington-dc", .city = "Washington, D.C.", .zone = "America/New_York" },
    .{ .id = "miami", .city = "Miami", .zone = "America/New_York" },
    .{ .id = "dallas", .city = "Dallas", .zone = "America/Chicago" },
    .{ .id = "manchester", .city = "Manchester", .zone = "Europe/London" },
    .{ .id = "edinburgh", .city = "Edinburgh", .zone = "Europe/London" },
    .{ .id = "munich", .city = "Munich", .zone = "Europe/Berlin" },
    .{ .id = "barcelona", .city = "Barcelona", .zone = "Europe/Madrid" },
    .{ .id = "mumbai", .city = "Mumbai", .zone = "Asia/Kolkata" },
    .{ .id = "new-delhi", .city = "New Delhi", .zone = "Asia/Kolkata" },
    .{ .id = "beijing", .city = "Beijing", .zone = "Asia/Shanghai" },
    .{ .id = "wellington", .city = "Wellington", .zone = "Pacific/Auckland" },
    .{ .id = "christchurch", .city = "Christchurch", .zone = "Pacific/Auckland" },
};

fn placeLess(_: void, left: Place, right: Place) bool {
    return ui.fold.order(left.city, right.city, .{}) == .lt;
}

fn catalogue(arena: Allocator, io: std.Io) ![]const Place {
    var countries: std.StringHashMapUnmanaged([]const u8) = .empty;
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, zones.directory ++ "/iso3166.tab", arena, .limited(1 << 20)) catch "";
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (line.len > 3 and line[0] != '#' and line[2] == '\t') try countries.put(arena, line[0..2], line[3..]);
    }
    var places: std.ArrayList(Place) = .empty;
    try places.append(arena, .{ .id = "local", .zone = "", .city = tr("Local time"), .country = "" });
    try places.append(arena, .{ .id = "UTC", .zone = "UTC", .city = "UTC", .country = tr("Coordinated Universal Time") });
    var entries = zones.read(arena, io);
    while (entries.next()) |entry| {
        // Keep the full country name for display as well as common search terms.
        const country = if (std.mem.eql(u8, entry.country, "GB")) "United Kingdom" else countries.get(entry.country) orelse entry.country;
        const city = try arena.dupe(u8, std.fs.path.basename(entry.zone));
        std.mem.replaceScalar(u8, city, '_', ' ');
        try places.append(arena, .{ .id = entry.zone, .zone = entry.zone, .city = city, .country = country });
        for (aliases) |alias| {
            if (std.mem.eql(u8, alias.zone, entry.zone))
                try places.append(arena, .{ .id = alias.id, .city = alias.city, .zone = entry.zone, .country = country });
        }
    }
    std.mem.sort(Place, places.items[2..], {}, placeLess);
    return places.items;
}

pub const Row = struct {
    city: []const u8,
    country: []const u8,
    abbreviation: []const u8 = "",
    offset: []const u8 = "",
    time: []const u8 = "",
    date: []const u8 = "",
    hour: u8 = 0,
    minute: u8 = 0,
    other_day: bool = false,
    available: bool = false,
};

// Separate stable storage so the strings remain valid if the App is moved.
const Text = struct { offset: [16]u8, time: [64]u8, date: [128]u8 };

const Saved = struct { id: []const u8, zone: []const u8 };
const File = struct { version: u8, places: []const Saved };

const Selection = struct {
    places: [max_rows]Place = undefined,
    len: usize = 0,

    fn initial(local: Place) Selection {
        var selected: Selection = .{};
        selected.insert(0, local);
        return selected;
    }

    fn matches(self: *const Selection, other: *const Selection) bool {
        if (self.len != other.len) return false;
        for (self.places[0..self.len], other.places[0..other.len]) |left, right| {
            if (!std.mem.eql(u8, left.id, right.id) or !std.mem.eql(u8, left.zone, right.zone)) return false;
        }
        return true;
    }

    fn index(self: *const Selection, id: []const u8) ?usize {
        for (self.places[0..self.len], 0..) |item, i| {
            if (std.mem.eql(u8, item.id, id)) return i;
        }
        return null;
    }

    fn insert(self: *Selection, at: usize, place: Place) void {
        @memmove(self.places[at + 1 ..][0 .. self.len - at], self.places[at..self.len]);
        self.places[at] = place;
        self.len += 1;
    }

    fn remove(self: *Selection, at: usize) Place {
        const place = self.places[at];
        @memmove(self.places[at..][0 .. self.len - at - 1], self.places[at + 1 .. self.len]);
        self.len -= 1;
        return place;
    }
};

fn load(arena: Allocator, io: std.Io, path: []const u8, all: []const Place) !Selection {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 * 1024)) catch |err| {
        if (err != error.FileNotFound) return err;
        return Selection.initial(all[0]);
    };
    const saved = try std.json.parseFromSliceLeaky(File, arena, bytes, .{});
    if (saved.version != 1 or saved.places.len > max_rows) return error.InvalidPlaces;
    var selected: Selection = .{};
    for (saved.places) |entry| {
        if (selected.index(entry.id) != null or !zones.validId(entry.id)) return error.InvalidPlaces;
        if (std.mem.eql(u8, entry.id, "local")) {
            if (entry.zone.len != 0) return error.InvalidPlaces;
        } else if (!zones.validId(entry.zone)) return error.InvalidPlaces;
        // Keep stale entries so the user can remove them after a tzdata change.
        const place = for (all) |candidate| {
            if (std.mem.eql(u8, candidate.id, entry.id) and std.mem.eql(u8, candidate.zone, entry.zone))
                break candidate;
        } else Place{ .id = entry.id, .zone = entry.zone, .city = entry.id, .country = entry.zone, .missing = true };
        selected.insert(selected.len, place);
    }
    return selected;
}

pub const World = struct {
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    // Unknown zones retain their saved identifiers until the next reload.
    file_arena: std.heap.ArenaAllocator,
    path: ?[]const u8,
    load_failed: bool = false,
    displayed_minute: ?i64 = null,
    all: []const Place,
    selected: Selection = .{},
    removed: ?struct { index: usize, place: Place } = null,
    local: Zone,
    locale: c.locale_t = null,
    handles: [max_rows]?Zone = @splat(null),
    display: [max_rows]Row = undefined,
    strings: []Text,

    pub fn init(io: std.Io, env: std.process.Environ) !World {
        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const path = try kit.state.path(a, env, "clock/places.json");
        const all = try catalogue(a, io);
        var file_arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        errdefer file_arena.deinit();
        var failed = false;
        const selected = if (path) |name| load(file_arena.allocator(), io, name, all) catch fallback: {
            failed = true;
            break :fallback Selection.initial(all[0]);
        } else Selection.initial(all[0]);
        const strings = try a.alloc(Text, max_rows);
        var world = World{
            .io = io,
            .path = path,
            .all = all,
            .selected = selected,
            .load_failed = failed,
            .strings = strings,
            .arena = arena,
            .file_arena = file_arena,
            .local = Zone.local(),
        };
        world.rebuild();
        return world;
    }

    pub fn deinit(self: *World) void {
        for (self.handles) |handle| if (handle) |zone| zone.deinit();
        self.local.deinit();
        if (self.locale) |locale| c.freelocale(locale);
        self.file_arena.deinit();
        self.arena.deinit();
    }

    pub fn regionChanged(self: *World) void {
        self.local.deinit();
        self.local = Zone.local();
        if (self.locale) |locale| c.freelocale(locale);
        var name: [256]u8 = undefined;
        const format = std.fmt.bufPrintSentinel(&name, "{s}", .{kit.settings.formatsLocale()}, 0) catch "";
        self.locale = c.newlocale(c.LC_TIME_MASK, format.ptr, null);
        self.displayed_minute = null;
        _ = self.update();
    }

    fn rebuild(self: *World) void {
        for (&self.handles, 0..) |*handle, i| {
            if (handle.*) |zone| zone.deinit();
            handle.* = null;
            if (i >= self.selected.len) continue;
            const place = self.selected.places[i];
            if (place.zone.len != 0 and !place.missing) handle.* = Zone.init(place.zone);
        }
        self.displayed_minute = null;
        _ = self.update();
    }

    pub fn rows(self: *const World) []const Row {
        return self.display[0..self.selected.len];
    }

    /// Schedule from the same instant that supplied the hands and digits.
    /// Otherwise a refresh crossing a minute could leave old digits for 60 s.
    pub fn update(self: *World) i64 {
        const now_ms = @divFloor(g_get_real_time(), std.time.us_per_ms);
        if (self.displayed_minute != @divFloor(now_ms, std.time.ms_per_min))
            self.updateAt(@divFloor(now_ms, std.time.ms_per_s));
        return std.time.ms_per_min - @mod(now_ms, std.time.ms_per_min);
    }

    pub fn updateAt(self: *World, unix_seconds: i64) void {
        self.displayed_minute = @divFloor(unix_seconds, std.time.s_per_min);
        const local_time = self.local.civil(unix_seconds);
        for (self.selected.places[0..self.selected.len], 0..) |place, i| {
            const row = &self.display[i];
            const local = place.zone.len == 0;
            row.* = .{ .city = place.city, .country = if (local) self.local.identifier() else place.country, .time = tr("Unavailable") };
            const zone = if (local) self.local else self.handles[i] orelse continue;
            var civil = zone.civil(unix_seconds) orelse continue;
            const storage = &self.strings[i];
            const time_len = c.strftime(&storage.time, storage.time.len, ui.value_format.time_format, &civil);
            const date_len = if (self.locale) |locale|
                c.strftime_l(&storage.date, storage.date.len, "%a, %b %d", &civil, locale)
            else
                c.strftime(&storage.date, storage.date.len, "%a, %b %d", &civil);
            if (date_len == 0 or time_len == 0) continue;
            const offset = zone.offset(unix_seconds);
            const minutes = @abs(offset) / 60;
            row.offset = std.fmt.bufPrint(&storage.offset, "UTC{c}{d:0>2}:{d:0>2}", .{
                @as(u8, if (offset < 0) '-' else '+'), minutes / 60, minutes % 60,
            }) catch continue;
            row.time = std.mem.trimStart(u8, storage.time[0..time_len], " ");
            row.date = storage.date[0..date_len];
            row.abbreviation = zone.abbreviation(unix_seconds);
            row.hour = @intCast(civil.tm_hour);
            row.minute = @intCast(civil.tm_min);
            if (local_time) |home| row.other_day = home.tm_year != civil.tm_year or home.tm_yday != civil.tm_yday;
            row.available = true;
        }
    }

    /// Prefer an exact city or zone, then city prefixes, then other matches.
    pub fn search(self: *const World, query: []const u8, output: []Place) usize {
        const term = std.mem.trim(u8, query, " \t\n\r");
        const options: ui.fold.Options = .{ .turkish = @import("i18n").isTurkish() };
        if (term.len == 0) {
            const count = @min(output.len, self.all.len);
            @memcpy(output[0..count], self.all[0..count]);
            return count;
        }
        // Insert into three groups, retaining alphabetical order within
        // each. A short output buffer must still include late exact matches.
        var exact_end: usize = 0;
        var prefix_end: usize = 0;
        var count: usize = 0;
        for (self.all) |place| {
            var at = count;
            if (ui.fold.eql(place.id, term, options) or ui.fold.eql(place.city, term, options)) {
                at = exact_end;
                exact_end += 1;
                prefix_end += 1;
            } else if (ui.fold.startsWith(place.city, term, options)) {
                at = prefix_end;
                prefix_end += 1;
            } else if (!ui.fold.contains(place.city, term, options) and
                !ui.fold.contains(place.country, term, options) and
                !(std.mem.eql(u8, place.country, "United Kingdom") and ui.fold.contains("Britain (UK)", term, options)) and
                !ui.fold.contains(place.zone, term, options)) continue;
            if (at >= output.len) continue;
            count = @min(count + 1, output.len);
            @memmove(output[at + 1 .. count], output[at .. count - 1]);
            output[at] = place;
        }
        return count;
    }

    fn save(self: *World, next: Selection) !void {
        const path = self.path orelse return error.NoHome;
        var entries: [max_rows]Saved = undefined;
        for (next.places[0..next.len], 0..) |place, i| entries[i] = .{ .id = place.id, .zone = place.zone };
        const a = std.heap.c_allocator;
        const bytes = try std.json.Stringify.valueAlloc(a, File{ .version = 1, .places = entries[0..next.len] }, .{});
        defer a.free(bytes);
        // Lock a sibling because atomic replacement changes the data inode.
        // Compare the ordered IDs and zones rather than timestamps. A command
        // built against stale row indices must never edit a different city.
        const cwd = std.Io.Dir.cwd();
        if (std.fs.path.dirname(path)) |parent| try cwd.createDirPath(self.io, parent);
        const lock_path = try std.fmt.allocPrint(a, "{s}.lock", .{path});
        defer a.free(lock_path);
        const lock = try cwd.createFile(self.io, lock_path, .{
            .truncate = false,
            .permissions = .fromMode(0o600),
            .lock = .exclusive,
            .lock_nonblocking = true,
        });
        defer lock.close(self.io);
        var fresh = std.heap.ArenaAllocator.init(a);
        defer fresh.deinit();
        const current = try load(fresh.allocator(), self.io, path, self.all);
        if (!current.matches(&self.selected)) {
            std.mem.swap(std.heap.ArenaAllocator, &fresh, &self.file_arena);
            self.selected = current;
            self.removed = null;
            self.load_failed = false;
            self.rebuild();
            return error.PlacesChanged;
        }
        try kit.state.write(self.io, path, bytes);
        self.selected = next;
        self.removed = null;
        self.load_failed = false;
        self.rebuild();
    }

    pub fn add(self: *World, place: Place) !usize {
        if (self.selected.index(place.id)) |index| return index;
        if (self.selected.len >= max_rows) return error.TooManyPlaces;
        var next = self.selected;
        next.insert(next.len, place);
        try self.save(next);
        return next.len - 1;
    }

    pub fn move(self: *World, index: usize, new_index: usize) !void {
        if (index >= self.selected.len or new_index >= self.selected.len) return error.InvalidIndex;
        if (index == new_index) return;
        var next = self.selected;
        const place = next.remove(index);
        next.insert(new_index, place);
        try self.save(next);
    }

    pub fn remove(self: *World, index: usize) !void {
        if (index >= self.selected.len) return error.InvalidIndex;
        var next = self.selected;
        const place = next.remove(index);
        try self.save(next);
        self.removed = .{ .index = index, .place = place };
    }

    pub fn canUndo(self: *const World) bool {
        return self.removed != null;
    }

    pub fn undo(self: *World) !usize {
        const removed = self.removed orelse return error.NothingToUndo;
        var next = self.selected;
        next.insert(removed.index, removed.place);
        try self.save(next);
        return removed.index;
    }
};

extern fn g_get_real_time() i64;

test {
    _ = @import("world_tests.zig");
}
