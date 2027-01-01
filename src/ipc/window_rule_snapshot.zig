//! Window rules as IPC reports them, for both compositors: no compositor
//! state and no change to it.
const std = @import("std");
const protocol = @import("protocol.zig");
const protocol_data = @import("protocol_data.zig");
const window_rules = @import("config").window_rules;

/// Rules by their place in the config, counting from 1.
pub fn numbers(resolved: anytype, allocator: std.mem.Allocator) ![]const u32 {
    var matched: std.ArrayList(u32) = .empty;
    var iter = resolved.iterator(.{});
    while (iter.next()) |index| try matched.append(allocator, @intCast(index + 1));
    return matched.toOwnedSlice(allocator);
}

/// `rules` must outlive the reply: the output name is borrowed.
pub fn open(rules: *const window_rules.OpenRules) protocol_data.OpenRulesData {
    return .{
        .output = rules.getOutput(),
        .x = rules.x,
        .y = rules.y,
        .center = rules.center,
        .width = rules.width,
        .height = rules.height,
        .maximized = rules.maximized,
        .fullscreen = rules.fullscreen,
        .focus = rules.focus,
        .depth = rules.depth,
    };
}

pub fn live(rules: window_rules.LiveRules, effective_opacity: ?f32) protocol_data.LiveRulesData {
    return .{
        .opacity = rules.opacity,
        .effective_opacity = effective_opacity,
        .decorations = if (rules.decorations) |decorations| decorations.asString() else null,
        .skip_taskbar = rules.skip_taskbar,
        .floating = rules.floating,
        .always_on_top = rules.always_on_top,
    };
}

/// `match_window_rules`: what the rules would say about such a window.
pub fn match(rules: []const window_rules.WindowRule, params: protocol.MatchWindowRulesParams, allocator: std.mem.Allocator) !protocol.Response {
    const backend: window_rules.Backend = if (params.backend) |name|
        window_rules.Backend.parse(name) catch return .{ .err = "InvalidBackend" }
    else
        .xdg;
    const resolved = window_rules.resolve(rules, .{
        .app_id = params.app_id orelse "",
        .title = params.title orelse "",
        .x11_class = params.x11_class orelse "",
        .x11_instance = params.x11_instance orelse "",
        .backend = backend,
        .dialog = params.dialog orelse false,
    });
    const opening = try allocator.create(window_rules.OpenRules);
    opening.* = .fromResolved(resolved);
    return .{ .ok = .{ .match_window_rules = .{
        .matched_rules = try numbers(resolved.matched_rules, allocator),
        .open = open(opening),
        .live = live(.fromResolved(resolved), null),
    } } };
}

test "matching rules reports their numbers, open and live parts, and refuses an unknown backend" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const rules = [_]window_rules.WindowRule{
        .{ .app_id = &.{"other"}, .width = 1 },
        .{ .app_id = &.{"tool"}, .output = "DP-2", .width = 900, .floating = true },
        .{ .app_id = &.{"t*"}, .always_on_top = true },
    };
    const answer = try match(&rules, .{ .app_id = "tool" }, arena.allocator());
    const found = answer.ok.match_window_rules;
    try t.expectEqualSlices(u32, &.{ 2, 3 }, found.matched_rules);
    try t.expectEqualStrings("DP-2", found.open.output.?);
    try t.expect(found.open.width.? == 900 and found.live.floating.? and found.live.always_on_top.?);
    try t.expectEqualStrings("InvalidBackend", (try match(&rules, .{ .backend = "gem" }, arena.allocator())).err);
}
