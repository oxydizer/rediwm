//! Shared pure rule preview; no compositor state or mutation.
const std = @import("std");
const protocol = @import("protocol.zig");
const window_rules = @import("config").window_rules;

pub fn match(rules: []const window_rules.WindowRule, params: protocol.MatchWindowRulesParams, allocator: std.mem.Allocator) !protocol.Response {
    const backend: window_rules.Backend = if (params.backend) |backend_value|
        window_rules.Backend.parse(backend_value) catch return .{ .err = "InvalidBackend" }
    else
        .xdg;

    const id: window_rules.WindowIdentity = .{
        .app_id = params.app_id orelse "",
        .title = params.title orelse "",
        .x11_class = params.x11_class orelse "",
        .x11_instance = params.x11_instance orelse "",
        .backend = backend,
        .dialog = params.dialog orelse false,
    };
    const resolved = window_rules.resolve(rules, id);
    var matched = std.ArrayList(u32).empty;
    var iter = resolved.matched_rules.iterator(.{});
    while (iter.next()) |idx| {
        try matched.append(allocator, @intCast(idx + 1));
    }
    const open_r = window_rules.OpenRules.fromResolved(resolved);
    const live_r = window_rules.LiveRules.fromResolved(resolved);

    const dec_str: ?[]const u8 = if (live_r.decorations) |dec| dec.asString() else null;

    return .{ .ok = .{ .match_window_rules = .{
        .matched_rules = try matched.toOwnedSlice(allocator),
        .open = .{
            .output = open_r.getOutput(),
            .x = open_r.x,
            .y = open_r.y,
            .center = open_r.center,
            .width = open_r.width,
            .height = open_r.height,
            .maximized = open_r.maximized,
            .fullscreen = open_r.fullscreen,
            .focus = open_r.focus,
            .depth = open_r.depth,
        },
        .live = .{
            .opacity = live_r.opacity,
            .effective_opacity = null,
            .decorations = dec_str,
            .skip_taskbar = live_r.skip_taskbar,
            .floating = live_r.floating,
            .always_on_top = live_r.always_on_top,
        },
    } } };
}
