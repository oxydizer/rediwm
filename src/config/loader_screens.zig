//! Collect explicit virtual monitor rectangles by display and monitor index.

const std = @import("std");
const output_split = @import("output_split.zig");
const loader_parse = @import("loader_parse.zig");
const parseString = @import("loader_fields.zig").parseString;
const Allocator = std.mem.Allocator;

pub const Layouts = std.StringHashMapUnmanaged(output_split.Split);

pub const Parser = struct {
    layouts: Layouts = .empty,
    output: []const u8 = "",
    index: usize = 0,
    rect: ?output_split.Rect = null,

    pub fn apply(self: *Parser, allocator: Allocator, key: []const u8, value: []const u8) !void {
        if (std.mem.eql(u8, key, "output")) {
            self.output = try parseString(allocator, value);
        } else if (std.mem.eql(u8, key, "index")) {
            self.index = try std.fmt.parseInt(usize, value, 10);
        } else if (std.mem.eql(u8, key, "rect")) {
            self.rect = try output_split.parseRect(try @import("ui").theme.unquote(value));
        } else {
            return error.UnknownField;
        }
    }

    pub fn flush(self: *Parser, allocator: Allocator) !void {
        if (self.output.len == 0) return error.MissingOutput;
        if (self.index == 0 or self.index > output_split.max_monitors) return error.InvalidIndex;
        const rect = self.rect orelse return error.MissingRect;
        try output_split.validate(&.{rect});
        const entry = try self.layouts.getOrPut(allocator, self.output);
        // A zero-width slot marks an index with no table.
        if (!entry.found_existing) {
            entry.value_ptr.* = .{ .rects = @splat(.{ .x = 0, .y = 0, .width = 0, .height = 0 }) };
        }
        const split = entry.value_ptr;
        if (split.rects[self.index - 1].width != 0) return error.DuplicateIndex;
        split.rects[self.index - 1] = rect;
        split.count = @max(split.count, self.index);
        self.output = "";
        self.index = 0;
        self.rect = null;
    }

    pub fn finish(self: *const Parser, path: []const u8, line_no: usize) !Layouts {
        var layouts = self.layouts.iterator();
        while (layouts.next()) |layout| {
            const split = layout.value_ptr;
            if (split.count < 2) {
                loader_parse.fail(path, line_no, "screens for '{s}' require at least two monitors", .{layout.key_ptr.*});
                return error.InvalidConfig;
            }
            output_split.validate(split.slice()) catch {
                loader_parse.fail(path, line_no, "screens for '{s}' require consecutive indices starting at 1 and non-overlapping rectangles", .{layout.key_ptr.*});
                return error.InvalidConfig;
            };
        }
        return self.layouts;
    }
};
