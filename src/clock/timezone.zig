//! Immutable system TZif data. A clock's time zone never changes process TZ.
const std = @import("std");
const c = @import("c_gfx");
const zones = @import("config").zones;
const settings = @import("app_kit").settings;
const a = std.heap.c_allocator;
const Info = struct { seconds: i32 = 0, name: []const u8 = "UTC" };

fn number(comptime T: type, bytes: []const u8) T {
    return std.mem.readInt(T, bytes[0..@sizeOf(T)], .big);
}

const Block = struct {
    times: []const u8,
    indices: []const u8,
    types: []const u8,
    names: []const u8,
    tail: []const u8,
    width: usize,

    fn parse(data: []const u8, width: usize) ?Block {
        if (data.len < 44 or !std.mem.eql(u8, data[0..4], "TZif")) return null;
        var counts: [6]usize = undefined;
        for (&counts, 0..) |*count, i| {
            count.* = number(u32, data[20 + i * 4 ..]);
            if (count.* > data.len) return null;
        }
        const utc, const standard, const leaps, const transitions, const types, const names = counts;
        if (types == 0 or types > 256) return null;
        const indices = 44 + transitions * width;
        const records = indices + transitions;
        const chars = records + 6 * types;
        const end = chars + names + leaps * (width + 4) + standard + utc;
        if (end > data.len) return null;
        for (data[indices..records]) |index| if (index >= types) return null;
        return .{ .times = data[44..indices], .indices = data[indices..records], .types = data[records..chars], .names = data[chars..][0..names], .tail = data[end..], .width = width };
    }
    fn instant(self: Block, index: usize) i64 {
        const bytes = self.times[index * self.width ..];
        return if (self.width == 8) number(i64, bytes) else number(i32, bytes);
    }
    fn info(self: Block, index: usize) Info {
        const entry = self.types[index * 6 ..];
        return .{ .seconds = number(i32, entry), .name = if (entry[5] < self.names.len) std.mem.sliceTo(self.names[entry[5]..], 0) else "" };
    }
};

// The tzdata compiler uses month/week/weekday rules for recurring DST.
// Signed transition hours can extend into the preceding or following day.
const Rule = struct {
    month: i32,
    week: i32,
    weekday: i32,
    seconds: i32,
    fn parse(raw: []const u8) ?Rule {
        if (raw.len == 0 or raw[0] != 'M') return null;
        var fields = std.mem.splitScalar(u8, raw[1..], '/');
        var date = std.mem.splitScalar(u8, fields.first(), '.');
        const month = std.fmt.parseInt(i32, date.first(), 10) catch return null;
        const week = std.fmt.parseInt(i32, date.next() orelse return null, 10) catch return null;
        const weekday = std.fmt.parseInt(i32, date.next() orelse return null, 10) catch return null;
        if (month < 1 or month > 12 or week < 1 or week > 5 or weekday < 0 or weekday > 6) return null;
        return .{ .month = month, .week = week, .weekday = weekday, .seconds = duration(fields.next() orelse "2") orelse return null };
    }
    fn instant(self: Rule, year: i32, before: i32) i64 {
        var first = std.mem.zeroes(c.struct_tm);
        first.tm_year = year;
        first.tm_mon = self.month - 1;
        first.tm_mday = 1;
        const start = c.timegm(&first);
        var day = @mod(self.weekday - first.tm_wday, 7) + 7 * (self.week - 1);
        if (self.week == 5) {
            var next = first;
            next.tm_mon += 1;
            if (start + @as(i64, day) * 86400 >= c.timegm(&next)) day -= 7;
        }
        return start + @as(i64, day) * 86400 + self.seconds - before;
    }
};

fn duration(raw: []const u8) ?i32 {
    if (raw.len == 0) return null;
    var parts = std.mem.splitScalar(u8, if (raw[0] == '-' or raw[0] == '+') raw[1..] else raw, ':');
    const hours = std.fmt.parseInt(u8, parts.first(), 10) catch return null;
    const minutes = std.fmt.parseInt(u8, parts.next() orelse "0", 10) catch return null;
    const seconds = std.fmt.parseInt(u8, parts.next() orelse "0", 10) catch return null;
    if (hours > 167 or minutes > 59 or seconds > 59 or parts.next() != null) return null;
    const amount = @as(i32, hours) * 3600 + @as(i32, minutes) * 60 + seconds;
    return if (raw[0] == '-') -amount else amount;
}

const Recurrence = struct {
    standard: Info,
    daylight: Info,
    start: Rule,
    end: Rule,
    fn designation(raw: *[]const u8, default: ?i32) ?Info {
        const quoted = std.mem.startsWith(u8, raw.*, "<");
        var len: usize = 0;
        if (quoted) len = (std.mem.indexOfScalar(u8, raw.*, '>') orelse return null) + 1 else while (len < raw.len and std.ascii.isAlphabetic(raw.*[len])) len += 1;
        if (len < 3) return null;
        const name = if (quoted) raw.*[1 .. len - 1] else raw.*[0..len];
        raw.* = raw.*[len..];
        len = 0;
        while (len < raw.len and std.mem.indexOfScalar(u8, "-+:0123456789", raw.*[len]) != null) len += 1;
        const seconds = if (len == 0) default orelse return null else -(duration(raw.*[0..len]) orelse return null);
        raw.* = raw.*[len..];
        return .{ .name = name, .seconds = seconds };
    }
    fn parse(raw: []const u8) ?Recurrence {
        var parts = std.mem.splitScalar(u8, std.mem.trim(u8, raw, "\n"), ',');
        var names = parts.first();
        const standard = designation(&names, null) orelse return null;
        const daylight = designation(&names, standard.seconds + 3600) orelse return null;
        return .{ .standard = standard, .daylight = daylight, .start = Rule.parse(parts.next() orelse return null) orelse return null, .end = Rule.parse(parts.next() orelse return null) orelse return null };
    }
    fn at(self: Recurrence, instant: i64) Info {
        const local: c.time_t = instant + self.standard.seconds;
        var date: c.struct_tm = undefined;
        if (c.gmtime_r(&local, &date) == null) return self.standard;
        const start = self.start.instant(date.tm_year, self.standard.seconds);
        const end = self.end.instant(date.tm_year, self.daylight.seconds);
        const summer = if (start < end) instant >= start and instant < end else instant >= start or instant < end;
        return if (summer) self.daylight else self.standard;
    }
};

pub const Zone = struct {
    id: []const u8 = "UTC",
    bytes: []const u8 = "",
    block: ?Block = null,
    recurrence: ?Recurrence = null,

    pub fn init(id: []const u8) ?Zone {
        if (std.mem.eql(u8, id, "UTC")) return .{};
        if (!zones.validId(id)) return null;
        var path: [zones.directory.len + 1 + zones.max_id_len]u8 = undefined;
        return load(id, std.fmt.bufPrint(&path, zones.directory ++ "/{s}", .{id}) catch return null);
    }
    fn load(id: ?[]const u8, path: []const u8) ?Zone {
        var threaded: std.Io.Threaded = .init_single_threaded;
        const bytes = std.Io.Dir.cwd().readFileAlloc(threaded.io(), path, a, .limited(1 << 20)) catch return null;
        const first = Block.parse(bytes, 4) orelse {
            a.free(bytes);
            return null;
        };
        const block = if (bytes[4] == 0) first else Block.parse(first.tail, 8) orelse {
            a.free(bytes);
            return null;
        };
        // Alarm restore and settings reload compare identifiers. A copied
        // localtime file has no IANA name, so identify it by its rules.
        var buffer: [32]u8 = undefined;
        const key = id orelse std.fmt.bufPrint(&buffer, "Local:{x}", .{std.hash.Wyhash.hash(0, bytes)}) catch unreachable;
        const name = a.dupe(u8, key) catch {
            a.free(bytes);
            return null;
        };
        return .{ .id = name, .bytes = bytes, .block = block, .recurrence = Recurrence.parse(block.tail) };
    }
    pub fn local() Zone {
        if (init(settings.timezone())) |zone| return zone;
        if (std.c.getenv("TZ")) |tz| {
            const id = std.mem.trimStart(u8, std.mem.span(tz), ":");
            if (id.len == 0) return .{};
            if (init(id)) |zone| return zone;
        }
        var path: [std.posix.PATH_MAX]u8 = undefined;
        const id = zones.systemId(std.Io.Threaded.global_single_threaded.io(), &path);
        return load(id, "/etc/localtime") orelse .{};
    }
    pub fn deinit(self: Zone) void {
        if (self.block != null) {
            a.free(self.bytes);
            a.free(self.id);
        }
    }
    pub fn identifier(self: Zone) []const u8 {
        return self.id;
    }
    fn at(self: Zone, instant: i64) Info {
        const block = self.block orelse return .{};
        var low: usize = 0;
        var high = block.indices.len;
        if (self.recurrence) |rules| if (high == 0 or instant > block.instant(high - 1)) return rules.at(instant);
        while (low < high) {
            const middle = (low + high) / 2;
            if (block.instant(middle) <= instant) low = middle + 1 else high = middle;
        }
        return block.info(if (low == 0) 0 else block.indices[low - 1]);
    }
    pub fn displayName(self: Zone) []const u8 {
        return if (std.mem.startsWith(u8, self.id, "Local:")) "Local" else self.id;
    }
    pub fn offset(self: Zone, instant: i64) i32 {
        return self.at(instant).seconds;
    }
    pub fn abbreviation(self: Zone, instant: i64) []const u8 {
        return self.at(instant).name;
    }
    pub fn civil(self: Zone, instant: i64) ?c.struct_tm {
        const shifted: c.time_t = instant + self.offset(instant);
        var result: c.struct_tm = undefined;
        if (c.gmtime_r(&shifted, &result) == null) return null;
        return result;
    }
    /// In a fold use the first occurrence. For a skipped time, find the
    /// transition itself, even if the offset changes by less than an hour.
    pub fn resolve(self: Zone, local_seconds: i64) i64 {
        const before = local_seconds - self.offset(local_seconds - 2 * 86400);
        const after = local_seconds - self.offset(local_seconds + 2 * 86400);
        var low = @min(before, after);
        var high = @max(before, after);
        if (low + self.offset(low) == local_seconds) return low;
        if (high + self.offset(high) == local_seconds) return high;
        while (low < high) {
            const middle = low + @divFloor(high - low, 2);
            if (middle + self.offset(middle) < local_seconds) low = middle + 1 else high = middle;
        }
        return low;
    }
};

test "copied system zones have stable, distinct alarm identifiers" {
    const first = Zone.load(null, zones.directory ++ "/Pacific/Auckland").?;
    defer first.deinit();
    const same = Zone.load(null, zones.directory ++ "/Pacific/Auckland").?;
    defer same.deinit();
    const changed = Zone.load(null, zones.directory ++ "/America/New_York").?;
    defer changed.deinit();
    try std.testing.expectEqualStrings(first.identifier(), same.identifier());
    try std.testing.expect(!std.mem.eql(u8, first.identifier(), changed.identifier()));
    try std.testing.expectEqualStrings("Local", changed.displayName());
}
