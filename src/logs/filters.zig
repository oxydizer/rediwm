const std = @import("std");
const kit = @import("app_kit");
const c = @import("c_logs");
const journal = @import("journal.zig");
const a = std.heap.c_allocator;
const form = @import("../utility.zig");

pub const Regex = struct {
    compiled: [c.logs_regex_size]u8 align(c.logs_regex_alignment),

    pub fn init(pattern: []const u8) !Regex {
        if (pattern.len > 1024 or std.mem.indexOfScalar(u8, pattern, 0) != null) return error.InvalidRegex;
        const text = try a.dupeSentinel(u8, pattern, 0);
        defer a.free(text);
        var result: Regex = undefined;
        if (c.regcomp(@ptrCast(&result.compiled), text.ptr, c.REG_EXTENDED | c.REG_ICASE) != 0) return error.InvalidRegex;
        return result;
    }

    pub fn deinit(self: *Regex) void {
        c.regfree(@ptrCast(&self.compiled));
    }
};

pub const Range = enum {
    boot,
    hour,
    day,
    pub fn seconds(self: Range) i64 {
        return switch (self) {
            .boot => 0,
            .hour => 3600,
            .day => 86400,
        };
    }
};

pub const Filter = struct {
    source: journal.Source = .all,
    previous: bool = false,
    level: journal.Level = .all,
    range: Range = .boot,
    regex: bool = false,
    query: []const u8 = "",
    process: []const u8 = "",

    pub fn accepts(self: Filter, entry: *const journal.Entry, now: i64, pattern: ?*const Regex) bool {
        if (!entry.matches(self.source)) return false;
        if (self.level != .all and self.level != entry.level) return false;
        if (self.range != .boot and entry.time < now - self.range.seconds()) return false;
        if (self.process.len != 0 and !form.eq(self.process, entry.process)) return false;
        if (self.query.len == 0) return true;
        if (self.regex) return pattern != null and c.regexec(@ptrCast(&pattern.?.compiled), entry.message.ptr, 0, null, 0) == 0;
        return kit.ui.fold.contains(entry.message, self.query, .{});
    }
};

pub const Saved = struct {
    name: []const u8,
    filter: Filter,
};

pub const Store = struct {
    path: ?[]const u8,
    data: ?std.json.Parsed([]const Saved) = null,

    pub fn items(self: *const Store) []const Saved {
        return if (self.data) |data| data.value else &.{};
    }

    pub fn deinit(self: *Store) void {
        if (self.data) |data| data.deinit();
        if (self.path) |path| a.free(path);
    }

    pub fn load(self: *Store, io: std.Io) !void {
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, self.path orelse return, a, .limited(2 * 1024 * 1024)) catch |err| {
            if (err == error.FileNotFound) return;
            return err;
        };
        defer a.free(bytes);
        self.data = try decode(bytes);
    }

    fn decode(bytes: []const u8) !std.json.Parsed([]const Saved) {
        const data = try std.json.parseFromSlice([]const Saved, a, bytes, .{ .allocate = .alloc_always });
        errdefer data.deinit();
        if (data.value.len > 64) return error.TooManyFilters;
        for (data.value) |item| {
            if (item.name.len == 0 or item.name.len > 128 or item.filter.process.len > 1024 or item.filter.query.len > 4096) return error.InvalidFilter;
        }
        return data;
    }

    pub fn update(self: *Store, io: std.Io, name: []const u8, filter: ?Filter) !void {
        if (name.len == 0 or name.len > 128) return error.InvalidFilterName;
        var list: std.ArrayList(Saved) = .empty;
        defer list.deinit(a);
        if (filter) |value| try list.append(a, .{ .name = name, .filter = value });
        for (self.items()) |item| {
            if (!form.eq(item.name, name)) try list.append(a, item);
        }
        const json = try std.json.Stringify.valueAlloc(a, list.items, .{});
        defer a.free(json);
        const next = try decode(json);
        errdefer next.deinit();
        try kit.state.write(io, self.path orelse return error.NoHome, json);
        if (self.data) |data| data.deinit();
        self.data = next;
    }
};

// Best effort only. Accept quoted JSON keys and mask the rest of a header
// so spaces or semicolons cannot expose a second part of the credential.
pub fn redactor() !Regex {
    return Regex.init(
        \\((authorization|cookie|set-cookie)["']?[[:space:]]*:.*|bearer[[:space:]]+[^[:space:]]+|(password|passwd|pwd|secret|token|api[_-]?key|access[_-]?key)["']?[[:space:]]*[:=][[:space:]]*("[^"]*"|'[^']*'|[^[:space:]&,;]+)|[a-z]+://[^/@[:space:]]+@|[[:alnum:]._%+-]+@[[:alnum:].-]+|([0-9]{1,3}\.){3}[0-9]{1,3}|/home/[^/[:space:]]+)
    );
}

fn writeMessage(writer: *std.Io.Writer, message: [:0]const u8, redact: ?*const Regex) !void {
    var rest = message;
    if (redact) |pattern| {
        while (rest.len > 0) {
            var match: c.regmatch_t = undefined;
            const status = c.regexec(@ptrCast(&pattern.compiled), rest.ptr, 1, &match, 0);
            if (status == c.REG_NOMATCH) break;
            if (status != 0 or match.rm_eo <= 0) return error.RedactionFailed;
            try writer.writeAll(rest[0..@intCast(match.rm_so)]);
            try writer.writeAll("[redacted]");
            rest = rest[@intCast(match.rm_eo)..];
        }
    }
    try writer.writeAll(rest);
}

pub fn writeEntry(writer: *std.Io.Writer, entry: *const journal.Entry, redact: ?*const Regex) !void {
    try writer.print("{s}  {s}  ", .{ entry.stamp, entry.level.label() });
    try writeMessage(writer, entry.process, redact);
    try writer.print("[{s}]  ", .{entry.pid});
    try writeMessage(writer, entry.message, redact);
    try writer.writeByte('\n');
}

pub fn exportText(io: std.Io, path: []const u8, source: *const journal.Journal, ids: []const usize, redact: bool) !void {
    var pattern = if (redact) try redactor() else null;
    defer if (pattern) |*value| value.deinit();
    var staged = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .permissions = .fromMode(0o600) });
    defer staged.deinit(io);
    var buffer: [16384]u8 = undefined;
    var output = staged.file.writer(io, &buffer);
    for (ids) |id| try writeEntry(&output.interface, source.get(id).?, if (pattern) |*value| value else null);
    try output.interface.flush();
    try staged.link(io);
}
