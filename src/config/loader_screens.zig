//! Collect explicit virtual monitor rectangles by display and monitor index.

const std = @import("std");
const output_split = @import("output_split.zig");
const loader_parse = @import("loader_parse.zig");
const fields = @import("loader_fields.zig");
const OutputConfig = @import("loader.zig").OutputConfig;
const Allocator = std.mem.Allocator;

pub const Layouts = std.StringHashMapUnmanaged(output_split.Split);

const Screen = struct {
    rect: ?output_split.Rect = null,
    scale: ?f32 = null,
    options: output_split.ScreenOptions = .{},
};
const Group = [output_split.max_monitors]?Screen;

pub const Parser = struct {
    groups: std.StringHashMapUnmanaged(Group) = .empty,
    output: []const u8 = "",
    index: usize = 0,
    screen: Screen = .{},

    pub fn apply(self: *Parser, allocator: Allocator, key: []const u8, value: []const u8) !void {
        if (std.mem.eql(u8, key, "output")) {
            self.output = try fields.parseString(allocator, value);
        } else if (std.mem.eql(u8, key, "index")) {
            self.index = try std.fmt.parseInt(usize, value, 10);
        } else if (std.mem.eql(u8, key, "rect")) {
            const rect = try output_split.parseRect(try @import("ui").theme.unquote(value));
            try output_split.validate(&.{rect});
            self.screen.rect = rect;
        } else if (std.mem.eql(u8, key, "scale")) {
            self.screen.scale = try fields.parseOutputScale(value);
        } else if (std.mem.eql(u8, key, "layout")) {
            const name = try @import("ui").theme.unquote(value);
            self.screen.options.layout = if (std.mem.eql(u8, name, "tiling")) .split else std.meta.stringToEnum(output_split.Layout, name) orelse return error.InvalidLayout;
        } else if (std.mem.eql(u8, key, "taskbar")) {
            self.screen.options.taskbar = try parseBool(value);
        } else if (std.mem.eql(u8, key, "dock")) {
            self.screen.options.dock = try parseBool(value);
        } else {
            return error.UnknownField;
        }
    }

    pub fn flush(self: *Parser, allocator: Allocator) !void {
        if (self.output.len == 0) return error.MissingOutput;
        if (self.index == 0 or self.index > output_split.max_monitors) return error.InvalidIndex;
        const entry = try self.groups.getOrPut(allocator, self.output);
        if (!entry.found_existing) entry.value_ptr.* = @splat(null);
        const slot = &entry.value_ptr[self.index - 1];
        if (slot.* != null) return error.DuplicateIndex;
        slot.* = self.screen;
        self.output = "";
        self.index = 0;
        self.screen = .{};
    }

    pub fn finish(self: *const Parser, allocator: Allocator, outputs: []const OutputConfig, path: []const u8, line_no: usize) !Layouts {
        var layouts: Layouts = .empty;
        var groups = self.groups.iterator();
        while (groups.next()) |entry| {
            const name = entry.key_ptr.*;
            const split = compile(entry.value_ptr, outputs, name) catch |err| {
                loader_parse.fail(path, line_no, "invalid screens for '{s}': {s}", .{ name, @errorName(err) });
                return error.InvalidConfig;
            };
            try layouts.put(allocator, name, split);
        }
        return layouts;
    }
};

fn parseBool(value: []const u8) !bool {
    if (std.mem.eql(u8, value, "true")) return true;
    if (std.mem.eql(u8, value, "false")) return false;
    return error.InvalidBoolean;
}

fn compile(group: *const Group, outputs: []const OutputConfig, name: []const u8) !output_split.Split {
    var count: usize = 0;
    var custom = false;
    for (group, 1..) |slot, index| {
        const screen = slot orelse continue;
        count = index;
        custom = custom or screen.rect != null;
    }
    var split: output_split.Split = .{ .count = count };
    if (custom) {
        split.custom = true;
        if (count < 2) return error.SplitRequiresTwoMonitors;
        for (group[0..count], 0..) |slot, i| {
            const screen = slot orelse return error.MissingScreenIndex;
            split.rects[i] = screen.rect orelse return error.MissingRect;
        }
        try output_split.validate(split.slice());
    } else {
        split = output_split.whole();
        for (outputs) |output| {
            if (!std.mem.eql(u8, output.name, name)) continue;
            split = try output_split.parse(output.split);
            break;
        }
        if (split.count < 2) return error.MissingSplit;
        if (count > split.count) return error.IndexOutsideSplit;
    }
    for (group[0..count], 0..) |slot, i| {
        if (slot) |screen| {
            split.scales[i] = screen.scale;
            split.options[i] = screen.options;
        }
    }
    return split;
}
