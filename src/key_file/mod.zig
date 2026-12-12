//! INI and freedesktop key files. Readers borrow the input. File discovery,
//! size limits and atomic publication belong to the caller.
const std = @import("std");
const Allocator = std.mem.Allocator;
const values = @import("values.zig");

pub const List = values.List;
pub const unescape = values.unescape;
pub const Value = values.Value;
pub const DesktopEntry = @import("desktop.zig");
pub const Locale = DesktopEntry.Locale;
pub const MimeApps = @import("mime_apps.zig");

pub const Pair = struct {
    key: []const u8,
    value: []const u8,
};

pub const Line = union(enum) {
    header: []const u8,
    pair: Pair,
    ignored,
    invalid_header,

    /// A malformed header ends the previous section. In particular, its
    /// subsequent keys cannot replace a launcher's Exec or Name.
    pub fn parse(raw: []const u8) Line {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == ';') return .ignored;
        if (line[0] == '[') {
            if (line.len < 3 or line[line.len - 1] != ']') return .invalid_header;
            // KDE nested groups use headers like [Colors:Header][Inactive].
            return .{ .header = line[1 .. line.len - 1] };
        }
        const equals = std.mem.indexOfScalar(u8, line, '=') orelse return .ignored;
        if (equals == 0) return .ignored;
        return .{ .pair = .{
            .key = std.mem.trimEnd(u8, line[0..equals], " \t"),
            .value = std.mem.trimStart(u8, line[equals + 1 ..], " \t"),
        } };
    }
};

pub const Entries = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    section: []const u8,
    inside: bool,

    pub fn next(self: *Entries) ?Pair {
        while (self.lines.next()) |raw| {
            switch (Line.parse(raw)) {
                .header => |name| self.inside = std.mem.eql(u8, name, self.section),
                .invalid_header => self.inside = false,
                .pair => |pair| if (self.inside) return pair,
                .ignored => {},
            }
        }
        return null;
    }
};

/// Includes duplicate keys in file order. An empty section selects the
/// preamble before the first header. Values are still escaped.
pub fn entries(content: []const u8, section: []const u8) Entries {
    return .{ .lines = std.mem.splitScalar(u8, content, '\n'), .section = section, .inside = section.len == 0 };
}

/// Last assignment wins. A missing key and an empty value are distinct.
pub fn get(content: []const u8, section: []const u8, key: []const u8) ?[]const u8 {
    var iter = entries(content, section);
    var result: ?[]const u8 = null;
    while (iter.next()) |pair| {
        if (std.mem.eql(u8, pair.key, key)) result = pair.value;
    }
    return result;
}

/// Builds a new file in memory. Use set for edits to an existing file.
pub const Writer = struct {
    allocator: Allocator,
    bytes: std.ArrayList(u8) = .empty,
    newline: []const u8 = "\n",

    pub fn init(a: Allocator) Writer {
        return .{ .allocator = a };
    }

    pub fn deinit(self: *Writer) void {
        self.bytes.deinit(self.allocator);
    }

    pub fn toOwnedSlice(self: *Writer) ![]u8 {
        return self.bytes.toOwnedSlice(self.allocator);
    }

    fn append(self: *Writer, text: []const u8) !void {
        try self.bytes.appendSlice(self.allocator, text);
    }

    pub fn section(self: *Writer, name: []const u8) !void {
        if (name.len == 0 or std.mem.indexOfAny(u8, name, "\r\n\x00") != null) return error.InvalidSection;
        try self.append("[");
        try self.append(name);
        try self.append("]");
        try self.append(self.newline);
    }

    pub fn put(self: *Writer, key: []const u8, value: Value) !void {
        if (key.len == 0 or std.mem.indexOfAny(u8, key, "=\r\n\x00") != null or
            std.mem.indexOfScalar(u8, "[#;", key[0]) != null or std.mem.trim(u8, key, " \t").len != key.len)
            return error.InvalidKey;
        const start = self.bytes.items.len;
        errdefer self.bytes.shrinkRetainingCapacity(start);
        try self.append(key);
        try self.append("=");
        try value.appendTo(self.allocator, &self.bytes);
        try self.append(self.newline);
    }
};

/// Returns a new owned file. Replace all occurrences in the named section
/// with one assignment, or remove them with null. Keep unrelated lines verbatim.
pub fn set(a: Allocator, content: []const u8, section: []const u8, key: []const u8, value: ?Value) ![]u8 {
    var out = Writer.init(a);
    defer out.deinit();
    if (std.mem.indexOfScalar(u8, content, '\n')) |end| {
        if (end > 0 and content[end - 1] == '\r') out.newline = "\r\n";
    }
    var inside = section.len == 0;
    var inserted = inside;
    if (inside) if (value) |new| try out.put(key, new);
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw| {
        const line = Line.parse(raw);
        switch (line) {
            .header => |name| inside = std.mem.eql(u8, name, section),
            .invalid_header => inside = false,
            .pair => |pair| if (inside and std.mem.eql(u8, pair.key, key)) continue,
            .ignored => {},
        }
        try out.append(raw);
        if (lines.index != null) try out.append("\n");
        if (inside and !inserted) {
            if (value) |new| {
                if (lines.index == null) try out.append(out.newline);
                try out.put(key, new);
            }
            inserted = true;
        }
    }
    if (!inserted) if (value) |new| {
        if (content.len > 0 and content[content.len - 1] != '\n') try out.append(out.newline);
        try out.section(section);
        try out.put(key, new);
    };
    return out.toOwnedSlice();
}

test {
    _ = @import("key_file_tests.zig");
}
