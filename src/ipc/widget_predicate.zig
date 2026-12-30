//! Backend-neutral predicate over already-inspected widget metadata.
const std = @import("std");
const protocol = @import("protocol.zig");

pub fn supportedField(field: []const u8) bool {
    for ([_][]const u8{
        "visible", "clipped", "focused", "is_focused", "disabled", "is_disabled",
        "checked", "on", "open", "selected", "value", "min", "max", "step",
        "selected_index", "text_length", "scroll_offset", "content_size",
        "label", "name", "role", "path", "semantic_id",
    }) |name| if (std.mem.eql(u8, name, field)) return true;
    return false;
}

fn safeIndex(number: f64) ?usize {
    // Preserve Classic's finite non-negative truncation semantics. Hostile
    // wire values must not trap in @intFromFloat.
    if (!std.math.isFinite(number) or number < 0 or number >= @as(f64, @floatFromInt(std.math.maxInt(usize)))) return null;
    return @intFromFloat(number);
}

pub fn findWidgetInNodes(
    nodes: []const protocol.WidgetNodeData,
    target_path: []const u8,
    subpath: []const u8,
) ?protocol.WidgetNodeData {
    // 1. Try matching full path first
    for (nodes) |node| {
        if (node.path) |path| {
            if (std.mem.eql(u8, path, target_path)) return node;
        }
    }
    // 2. Try matching widget name (either target_path or subpath)
    for (nodes) |node| {
        if (node.name) |name| {
            if (std.mem.eql(u8, name, target_path) or std.mem.eql(u8, name, subpath)) return node;
        }
    }
    // 3. Try matching semantic_id (either target_path or subpath)
    for (nodes) |node| {
        if (node.semantic_id) |semantic_id| {
            if (std.mem.eql(u8, semantic_id, target_path) or std.mem.eql(u8, semantic_id, subpath)) return node;
        }
    }
    // 4. Try matching label (either target_path or subpath)
    for (nodes) |node| {
        if (node.label) |label| {
            if (std.mem.eql(u8, label, target_path) or std.mem.eql(u8, label, subpath)) return node;
        }
    }
    return null;
}

pub fn checkWidgetState(node: protocol.WidgetNodeData, field: []const u8, equals: protocol.WidgetStateValue) bool {
    if (std.mem.eql(u8, field, "visible")) {
        return equals == .boolean and node.visible == equals.boolean;
    } else if (std.mem.eql(u8, field, "clipped")) {
        return equals == .boolean and node.clipped == equals.boolean;
    } else if (std.mem.eql(u8, field, "focused") or std.mem.eql(u8, field, "is_focused")) {
        return equals == .boolean and node.is_focused == equals.boolean;
    } else if (std.mem.eql(u8, field, "disabled") or std.mem.eql(u8, field, "is_disabled")) {
        return equals == .boolean and node.is_disabled == equals.boolean;
    } else if (std.mem.eql(u8, field, "checked")) {
        return switch (equals) {
            .boolean => |boolean| node.checked != null and node.checked.? == boolean,
            .null_value => node.checked == null,
            else => false,
        };
    } else if (std.mem.eql(u8, field, "on")) {
        return switch (equals) {
            .boolean => |boolean| node.on != null and node.on.? == boolean,
            .null_value => node.on == null,
            else => false,
        };
    } else if (std.mem.eql(u8, field, "open")) {
        return switch (equals) {
            .boolean => |boolean| node.open != null and node.open.? == boolean,
            .null_value => node.open == null,
            else => false,
        };
    } else if (std.mem.eql(u8, field, "selected")) {
        return switch (equals) {
            .boolean => |boolean| node.selected != null and node.selected.? == boolean,
            .null_value => node.selected == null,
            else => false,
        };
    } else if (std.mem.eql(u8, field, "value")) {
        return switch (equals) {
            .number => |number| node.value != null and @abs(node.value.? - number) < 0.001,
            .null_value => node.value == null,
            else => false,
        };
    } else if (std.mem.eql(u8, field, "min")) {
        return switch (equals) {
            .number => |number| node.min != null and @abs(node.min.? - number) < 0.001,
            .null_value => node.min == null,
            else => false,
        };
    } else if (std.mem.eql(u8, field, "max")) {
        return switch (equals) {
            .number => |number| node.max != null and @abs(node.max.? - number) < 0.001,
            .null_value => node.max == null,
            else => false,
        };
    } else if (std.mem.eql(u8, field, "step")) {
        return switch (equals) {
            .number => |number| node.step != null and @abs(node.step.? - number) < 0.001,
            .null_value => node.step == null,
            else => false,
        };
    } else if (std.mem.eql(u8, field, "selected_index")) {
        return switch (equals) {
            .number => |number| node.selected_index != null and node.selected_index.? == (safeIndex(number) orelse return false),
            .null_value => node.selected_index == null,
            else => false,
        };
    } else if (std.mem.eql(u8, field, "text_length")) {
        return switch (equals) {
            .number => |number| node.text_length != null and node.text_length.? == (safeIndex(number) orelse return false),
            .null_value => node.text_length == null,
            else => false,
        };
    } else if (std.mem.eql(u8, field, "scroll_offset")) {
        return switch (equals) {
            .number => |number| node.scroll_offset != null and @abs(node.scroll_offset.? - number) < 0.001,
            .null_value => node.scroll_offset == null,
            else => false,
        };
    } else if (std.mem.eql(u8, field, "content_size")) {
        return switch (equals) {
            .number => |number| node.content_size != null and @abs(node.content_size.? - number) < 0.001,
            .null_value => node.content_size == null,
            else => false,
        };
    } else if (std.mem.eql(u8, field, "label")) {
        return switch (equals) {
            .string => |string| node.label != null and std.mem.eql(u8, node.label.?, string),
            .null_value => node.label == null,
            else => false,
        };
    } else if (std.mem.eql(u8, field, "name")) {
        return switch (equals) {
            .string => |string| node.name != null and std.mem.eql(u8, node.name.?, string),
            .null_value => node.name == null,
            else => false,
        };
    } else if (std.mem.eql(u8, field, "role")) {
        return switch (equals) {
            .string => |string| std.mem.eql(u8, node.role, string),
            else => false,
        };
    } else if (std.mem.eql(u8, field, "path")) {
        return switch (equals) {
            .string => |string| node.path != null and std.mem.eql(u8, node.path.?, string),
            .null_value => node.path == null,
            else => false,
        };
    } else if (std.mem.eql(u8, field, "semantic_id")) {
        return switch (equals) {
            .string => |string| node.semantic_id != null and std.mem.eql(u8, node.semantic_id.?, string),
            .null_value => node.semantic_id == null,
            else => false,
        };
    }
    return false;
}

test "retained predicate preserves exact path priority and rejects invalid integer conversion" {
    const t = std.testing;
    const nodes = [_]protocol.WidgetNodeData{
        .{ .id = 1, .role = "row", .name = "item", .path = "start_menu/other", .selected = false, .box = .{ .x = 0, .y = 0, .width = 1, .height = 1 } },
        .{ .id = 2, .role = "row", .name = "item", .path = "start_menu/item", .selected = true, .selected_index = 3, .box = .{ .x = 0, .y = 0, .width = 1, .height = 1 } },
    };
    const found = findWidgetInNodes(&nodes, "start_menu/item", "item").?;
    try t.expectEqual(@as(usize, 2), found.id);
    try t.expect(checkWidgetState(found, "selected", .{ .boolean = true }));
    try t.expect(!checkWidgetState(found, "selected_index", .{ .number = -1 }));
    try t.expect(!checkWidgetState(found, "selected_index", .{ .number = std.math.inf(f64) }));
    try t.expect(checkWidgetState(found, "selected_index", .{ .number = 3 }));
    try t.expect(!supportedField("unknown"));
}
