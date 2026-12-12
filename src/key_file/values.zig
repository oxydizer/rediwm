//! The key-file escape layer is separate from argument quoting in Exec.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// Borrow plain text. Allocate only when decoding, from the caller's arena.
/// Keep unknown escapes intact, including quoting for a later Exec parser.
pub fn unescape(arena: Allocator, text: []const u8) ![]const u8 {
    const first = std.mem.indexOfScalar(u8, text, '\\') orelse return text;
    const result = try arena.alloc(u8, text.len);
    @memcpy(result[0..first], text[0..first]);
    var written = first;
    var i = first;
    while (i < text.len) : (i += 1) {
        var char = text[i];
        if (char == '\\' and i + 1 < text.len) {
            i += 1;
            char = switch (text[i]) {
                's' => ' ',
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                '\\', ';' => text[i],
                else => blk: {
                    result[written] = '\\';
                    written += 1;
                    break :blk text[i];
                },
            };
        }
        result[written] = char;
        written += 1;
    }
    return result[0..written];
}

/// A borrowed iterator. Split before decoding, so \; stays in one item
/// and \\; ends an item with a literal backslash. A final ; is optional.
pub const List = struct {
    raw: []const u8 = "",

    pub fn nextRaw(self: *List) ?[]const u8 {
        const text = self.raw;
        if (text.len == 0) return null;
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            if (text[i] == ';') {
                self.raw = text[i + 1 ..];
                return text[0..i];
            }
            if (text[i] == '\\' and i + 1 < text.len) i += 1;
        }
        self.raw = "";
        return text;
    }

    pub fn next(self: *List, arena: Allocator) !?[]const u8 {
        return try unescape(arena, self.nextRaw() orelse return null);
    }
};

pub const Value = union(enum) {
    /// Already formatted, including any quoting the consumer requires.
    raw: []const u8,
    string: []const u8,
    list: []const []const u8,

    pub fn appendTo(self: Value, a: Allocator, out: *std.ArrayList(u8)) !void {
        switch (self) {
            .raw => |text| {
                if (std.mem.indexOfAny(u8, text, "\n\r\x00") != null) return error.InvalidValue;
                try out.appendSlice(a, text);
            },
            .string => |text| try escape(a, out, text, false),
            .list => |items| for (items) |item| {
                try escape(a, out, item, true);
                try out.append(a, ';');
            },
        }
    }

    fn escape(a: Allocator, out: *std.ArrayList(u8), text: []const u8, list: bool) !void {
        for (text, 0..) |char, i| {
            const code: ?u8 = switch (char) {
                0 => return error.InvalidValue,
                '\n' => 'n',
                '\r' => 'r',
                '\t' => 't',
                '\\' => '\\',
                ' ' => if (i == 0 or i == text.len - 1) 's' else null,
                ';' => if (list) ';' else null,
                else => null,
            };
            if (code) |escaped| {
                try out.appendSlice(a, &.{ '\\', escaped });
            } else try out.append(a, char);
        }
    }
};
