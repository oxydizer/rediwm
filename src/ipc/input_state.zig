//! What IPC says of keyboard layouts and input sources, from the model each
//! compositor already keeps. Reads only.
const std = @import("std");
const protocol = @import("protocol.zig");
const Source = @import("../input_sources/model.zig").Source;

/// The input source list (also the `InputSourceChanged` body).
pub fn sources(allocator: std.mem.Allocator, list: []const Source, active: ?usize, active_layout: ?u32, fcitx_running: bool) !protocol.InputSourcesData {
    const out = try allocator.alloc(protocol.InputSourceData, list.len);
    for (list, out) |source, *item| item.* = .{ .kind = @tagName(source.kind), .id = source.id, .name = source.name, .label = source.label };
    return .{
        .sources = out,
        .active = if (active) |index| @intCast(index) else null,
        .active_layout = active_layout,
        .fcitx_running = fcitx_running,
    };
}

test "native read IPC input sources tell an active input method from the layout under it" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const list = try @import("../input_sources/model.zig").build(arena.allocator(), null, &.{ .{ .layout = "us", .label = "EN" }, .{ .layout = "de", .variant = "nodeadkeys" } }, &.{.{ .name = "pinyin", .display = "Pinyin", .label = "拼", .language = "zh_CN" }});
    const data = try sources(arena.allocator(), list, 2, 1, true);
    try t.expectEqualDeep(protocol.InputSourcesData{
        .sources = &.{
            .{ .kind = "xkb", .id = "us", .name = "us", .label = "EN" },
            .{ .kind = "xkb", .id = "de(nodeadkeys)", .name = "de(nodeadkeys)", .label = "DE" },
            .{ .kind = "fcitx", .id = "pinyin", .name = "Pinyin", .label = "拼" },
        },
        .active = 2,
        .active_layout = 1,
        .fcitx_running = true,
    }, data);
    try t.expectEqualDeep(protocol.InputSourcesData{}, try sources(arena.allocator(), &.{}, null, null, false));
}
