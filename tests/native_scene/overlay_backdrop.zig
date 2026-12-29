//! Which windows may leave the composed picture while a blur is shown.
const std = @import("std");
const c = @import("native_scene");
const overlay = @import("kms_overlay");
const View = c.struct_scene_view;
const Box = c.struct_rediwm_snap;

const window_box: Box = .{ .x = 100, .y = 100, .width = 200, .height = 150 };

export fn window_bounds(_: *c.struct_surface) Box {
    return window_box;
}

fn promoted(server: *c.struct_server, window: *c.struct_surface, reason: *overlay.Reject) bool {
    server.heads[0].server = server;
    server.heads[0].box = .{ .width = 1000, .height = 800 };
    return overlay.liveBox(&server.heads[0], window, false, reason) != null;
}

test "a blur that reads a window's pixels keeps it in the composed picture" {
    var server: c.struct_server = .{ .head_count = 1 };
    var window: c.struct_surface = .{};
    window.root = &window;
    var views: [2]View = @splat(.{});
    views[0].surface = &window;
    views[0].box = window_box;
    for (&views) |*view| view.item.content.opacity = 1;
    server.stack = .{ .next = &views[0].link, .prev = &views[1].link };
    views[0].link = .{ .prev = &server.stack, .next = &views[1].link };
    views[1].link = .{ .prev = &views[0].link, .next = &server.stack };
    const menu = &views[1];
    var reason: overlay.Reject = undefined;

    // Ten pixels beside the window: nothing covers it, but a blur of 24 reads it.
    menu.box = .{ .x = 310, .y = 100, .width = 120, .height = 90 };
    try std.testing.expect(promoted(&server, &window, &reason));
    menu.backdrop = .{ .sigma = 24, .saturation = 1.6, .radius = 9 };
    try std.testing.expect(!promoted(&server, &window, &reason));
    try std.testing.expectEqual(overlay.Reject.occluded, reason);
    // Half faded it still does, and gone it does not.
    menu.item.content.opacity = 0.5;
    try std.testing.expect(!promoted(&server, &window, &reason));
    menu.item.content.opacity = 0;
    try std.testing.expect(promoted(&server, &window, &reason));
    menu.item.content.opacity = 1;
    // Out of the blur's reach, by one pixel and by none.
    menu.box.x = 324;
    try std.testing.expect(promoted(&server, &window, &reason));
    menu.box.x = 323;
    try std.testing.expect(!promoted(&server, &window, &reason));
    // Below the window it never reads it.
    std.mem.swap(View, &views[0], &views[1]);
    server.stack = .{ .next = &views[0].link, .prev = &views[1].link };
    views[0].link = .{ .prev = &server.stack, .next = &views[1].link };
    views[1].link = .{ .prev = &views[0].link, .next = &server.stack };
    try std.testing.expect(promoted(&server, &window, &reason));
}
