//! Committed Files search filters. No worker, renderer, or App owns this state.
const std = @import("std");
const c = @import("c_gfx");
const i18n = @import("i18n");
const tr = i18n.tr;
const Allocator = std.mem.Allocator;

pub const Kind = enum { modified, location, size };

pub const CivilDate = struct {
    year: i32,
    month: u8,
    day: u8,

    pub fn valid(self: CivilDate) bool {
        if (self.year < 1900 or self.year > 9999 or self.month < 1 or self.month > 12) return false;
        const leap = @mod(self.year, 4) == 0 and (@mod(self.year, 100) != 0 or @mod(self.year, 400) == 0);
        const days = [_]u8{ 31, if (leap) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
        return self.day >= 1 and self.day <= days[self.month - 1];
    }

    pub fn parse(text: []const u8) ?CivilDate {
        if (text.len != 10 or text[4] != '-' or text[7] != '-') return null;
        for (text, 0..) |ch, i| {
            if (i != 4 and i != 7 and !std.ascii.isDigit(ch)) return null;
        }
        const value: CivilDate = .{
            .year = std.fmt.parseInt(i32, text[0..4], 10) catch return null,
            .month = std.fmt.parseInt(u8, text[5..7], 10) catch return null,
            .day = std.fmt.parseInt(u8, text[8..10], 10) catch return null,
        };
        return if (value.valid()) value else null;
    }

    fn key(self: CivilDate) i32 {
        return self.year * 10000 + @as(i32, self.month) * 100 + self.day;
    }

    fn write(self: CivilDate, w: *std.Io.Writer) !void {
        try w.print("{d:0>4}-{d:0>2}-{d:0>2}", .{ self.year, self.month, self.day });
    }

    fn midnight(self: CivilDate, offset_days: c_int) i128 {
        var tm: c.struct_tm = std.mem.zeroes(c.struct_tm);
        tm.tm_year = self.year - 1900;
        tm.tm_mon = @as(c_int, self.month) - 1;
        tm.tm_mday = @as(c_int, self.day) + offset_days;
        tm.tm_isdst = -1;
        return @as(i128, c.mktime(&tm)) * std.time.ns_per_s;
    }
};

pub const Modified = struct {
    from: ?CivilDate = null,
    to: ?CivilDate = null,
    days: ?u16 = null,

    pub fn valid(self: Modified) bool {
        if (self.days) |days| return days != 0 and self.from == null and self.to == null;
        const from = self.from;
        const to = self.to;
        if (from == null and to == null) return false;
        if (from) |date| if (!date.valid()) return false;
        if (to) |date| if (!date.valid()) return false;
        if (from != null and to != null and from.?.key() > to.?.key()) return false;
        return true;
    }
};

pub const Size = struct {
    min_bytes: ?u64 = null,
    max_bytes: ?u64 = null,

    pub fn valid(self: Size) bool {
        if (self.min_bytes == null and self.max_bytes == null) return false;
        return self.min_bytes == null or self.max_bytes == null or self.min_bytes.? <= self.max_bytes.?;
    }
};

pub const State = struct {
    modified: ?Modified = null,
    location: ?[]u8 = null,
    size: ?Size = null,
    order: [3]Kind = @splat(.modified),
    len: u8 = 0,

    pub fn deinit(self: *State, allocator: Allocator) void {
        if (self.location) |path| allocator.free(path);
        self.* = .{};
    }

    pub fn clone(self: State, allocator: Allocator) !State {
        var other = self;
        if (self.location) |path| other.location = try allocator.dupe(u8, path);
        return other;
    }

    pub fn eql(self: State, other: State) bool {
        return std.meta.eql(self.modified, other.modified) and std.meta.eql(self.size, other.size) and
            (self.location == null) == (other.location == null) and
            std.mem.eql(u8, self.location orelse "", other.location orelse "") and
            std.mem.eql(Kind, self.kinds(), other.kinds());
    }

    pub fn kinds(self: *const State) []const Kind {
        return self.order[0..self.len];
    }

    pub fn hasAny(self: *const State) bool {
        return self.len != 0;
    }

    pub fn has(self: *const State, kind: Kind) bool {
        return switch (kind) {
            .modified => self.modified != null,
            .location => self.location != null,
            .size => self.size != null,
        };
    }

    fn appendIfNew(self: *State, kind: Kind) void {
        if (self.has(kind)) return;
        self.order[self.len] = kind;
        self.len += 1;
    }

    pub fn putModified(self: *State, value: Modified) void {
        if (!value.valid()) return;
        self.appendIfNew(.modified);
        self.modified = value;
    }

    pub fn putLocation(self: *State, allocator: Allocator, path: []const u8) !void {
        if (!std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null)
            return error.InvalidSearchLocation;
        const owned = try allocator.dupe(u8, path);
        self.appendIfNew(.location);
        if (self.location) |old| allocator.free(old);
        self.location = owned;
    }

    pub fn putSize(self: *State, value: Size) void {
        if (!value.valid()) return;
        self.appendIfNew(.size);
        self.size = value;
    }

    pub fn remove(self: *State, allocator: Allocator, kind: Kind) void {
        const index = std.mem.indexOfScalar(Kind, self.kinds(), kind) orelse return;
        std.mem.copyForwards(Kind, self.order[index .. self.len - 1], self.order[index + 1 .. self.len]);
        self.len -= 1;
        switch (kind) {
            .modified => self.modified = null,
            .location => {
                allocator.free(self.location.?);
                self.location = null;
            },
            .size => self.size = null,
        }
    }

    pub fn criteria(self: *const State) !@import("search_filter_predicate.zig").Criteria {
        var result: @import("search_filter_predicate.zig").Criteria = .{};
        if (self.size) |size| {
            result.min_bytes = size.min_bytes;
            result.max_bytes = size.max_bytes;
        }
        if (self.modified) |modified| {
            if (modified.days) |days| {
                // Calendar days in the user's local timezone, including today.
                const now = c.time(null);
                var local: c.struct_tm = undefined;
                if (c.localtime_r(&now, &local) == null) return error.InvalidSearchDate;
                const today: CivilDate = .{
                    .year = local.tm_year + 1900,
                    .month = @intCast(local.tm_mon + 1),
                    .day = @intCast(local.tm_mday),
                };
                result.modified_after_ns = today.midnight(1 - @as(c_int, days));
                result.modified_before_ns = today.midnight(1);
            } else {
                if (modified.from) |date| result.modified_after_ns = date.midnight(0);
                if (modified.to) |date| result.modified_before_ns = date.midnight(1);
            }
        }
        return result;
    }

    pub fn tooltip(self: *const State, kind: Kind, buf: []u8) ?[]const u8 {
        if (!self.has(kind)) return null;
        var w = std.Io.Writer.fixed(buf);
        w.print("{s}: ", .{kindLabel(kind)}) catch return null;
        self.writeValue(kind, &w, false) catch return null;
        return w.buffered();
    }

    pub fn summary(self: *const State, buf: []u8) ?[]const u8 {
        if (!self.hasAny()) return null;
        var w = std.Io.Writer.fixed(buf);
        for (self.kinds(), 0..) |kind, i| {
            if (i != 0) w.writeAll(" · ") catch return null;
            self.writeValue(kind, &w, true) catch return null;
        }
        return w.buffered();
    }

    fn writeValue(self: *const State, kind: Kind, w: *std.Io.Writer, short: bool) !void {
        switch (kind) {
            .location => {
                const path = self.location.?;
                const base = std.fs.path.basename(path);
                try w.writeAll(if (short and base.len != 0) base else path);
            },
            .modified => {
                const modified = self.modified.?;
                if (modified.days) |days| {
                    var value: [96]u8 = undefined;
                    try w.writeAll(i18n.fmt(&value, i18n.trn("Last {count} day", "Last {count} days", days), .{ .count = days }) catch return error.WriteFailed);
                } else {
                    if (modified.from) |from| {
                        if (modified.to == null) try w.writeAll("≥ ");
                        try from.write(w);
                    }
                    if (modified.from != null and modified.to != null) try w.writeAll(" – ");
                    if (modified.to) |to| {
                        if (modified.from == null) try w.writeAll("≤ ");
                        try to.write(w);
                    }
                }
            },
            .size => {
                const size = self.size.?;
                if (size.min_bytes) |min| {
                    if (size.max_bytes == null) try w.writeAll("≥ ");
                    try writeBytes(w, min);
                }
                if (size.min_bytes != null and size.max_bytes != null) try w.writeAll(" – ");
                if (size.max_bytes) |max| {
                    if (size.min_bytes == null) try w.writeAll("≤ ");
                    try writeBytes(w, max);
                }
            },
        }
    }
};

pub fn kindLabel(kind: Kind) []const u8 {
    return switch (kind) {
        .modified => tr("Modified"),
        .location => tr("Location"),
        .size => tr("Size"),
    };
}

fn writeBytes(w: *std.Io.Writer, bytes: u64) !void {
    for ([_]struct { scale: u64, name: []const u8 }{
        .{ .scale = 1 << 40, .name = "TiB" },
        .{ .scale = 1 << 30, .name = "GiB" },
        .{ .scale = 1 << 20, .name = "MiB" },
        .{ .scale = 1 << 10, .name = "KiB" },
    }) |unit| {
        if (bytes >= unit.scale and bytes % unit.scale == 0)
            return w.print("{d} {s}", .{ bytes / unit.scale, unit.name });
    }
    try w.print("{d} B", .{bytes});
}

test "one chip per type, new chips append, edits preserve order" {
    const allocator = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(allocator);
    state.putModified(.{ .days = 7 });
    try state.putLocation(allocator, "/tmp/Documents");
    state.putSize(.{ .min_bytes = 1 << 30 });
    state.putModified(.{ .days = 30 });
    try std.testing.expectEqualSlices(Kind, &.{ .modified, .location, .size }, state.kinds());
    var snapshot = try state.clone(allocator);
    defer snapshot.deinit(allocator);
    try std.testing.expect(state.eql(snapshot));
    state.remove(allocator, .location);
    try std.testing.expectEqualSlices(Kind, &.{ .modified, .size }, state.kinds());
    try std.testing.expect(!state.eql(snapshot));
    try std.testing.expectEqualStrings("/tmp/Documents", snapshot.location.?);
}

test "dates, ranges, and filter bounds reject invalid values" {
    try std.testing.expect(CivilDate.parse("2024-02-29") != null);
    try std.testing.expect(CivilDate.parse("2025-02-29") == null);
    try std.testing.expect(CivilDate.parse("2026-13-01") == null);
    try std.testing.expect(CivilDate.parse("2026-12-01x") == null);
    try std.testing.expect(!(Modified{
        .from = CivilDate.parse("2026-12-10"),
        .to = CivilDate.parse("2026-12-01"),
    }).valid());
    try std.testing.expect(!(Size{ .min_bytes = 4, .max_bytes = 3 }).valid());
    var state: State = .{};
    state.putModified(.{ .from = CivilDate.parse("2026-12-01"), .to = CivilDate.parse("2026-12-01") });
    state.putSize(.{ .min_bytes = 7, .max_bytes = 7 });
    const result = try state.criteria();
    try std.testing.expect(result.modified_after_ns.? < result.modified_before_ns.?);
    try std.testing.expectEqual(@as(?u64, 7), result.min_bytes);
    try std.testing.expectEqual(@as(?u64, 7), result.max_bytes);
}
