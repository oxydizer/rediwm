//! Retained, input-transparent leaves. Standalone scene tools have no shell.
const std = @import("std");
const c = @import("native_scene");
const root = @import("root");
const Server = c.struct_server;
const View = c.struct_scene_view;
const alloc = std.heap.c_allocator;

fn accent() ?[4]f32 {
    if (@hasDecl(root, "Host")) return @import("ui").theme.shellPalette().accent;
    if (@hasDecl(root, "fixture_accent")) return root.fixture_accent;
    return null;
}

pub fn pixel(color: [4]f32, opacity: f32) u32 {
    const a = std.math.clamp(color[3] * opacity, 0, 1) * 255;
    var value: u32 = @intFromFloat(@round(a));
    for (color[0..3]) |channel| value = value << 8 | @as(u32, @intFromFloat(@round(std.math.clamp(channel, 0, 1) * a)));
    return value;
}

const Preview = struct {
    views: [7]View = @splat(.{}),
    colors: [7]?u32 = @splat(null),

    fn get(server: *Server) ?*Preview {
        const first: *View = server.snap_preview_view orelse return null;
        return @fieldParentPtr("views", @as(*[7]View, @ptrCast(first)));
    }

    fn show(self: *Preview, server: *Server, i: usize, box: c.struct_rediwm_snap, color: u32) bool {
        const view = &self.views[i];
        if (box.width <= 0 or box.height <= 0) {
            if (view.buffer != null) c.rediwm_node_set_enabled(&view.buffer.*.node, false);
            return true;
        }
        if (view.buffer == null) {
            view.buffer = c.rediwm_buffer_create_bound(&server.scene.*.tree, null, null) orelse return false;
            view.buffer.*.node.data = view;
        }
        if (self.colors[i] != color) {
            const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 1, 1, null, 0) orelse return false;
            defer _ = c.pixman_image_unref(image);
            c.pixman_image_get_data(image)[0] = color;
            c.pixman_image_set_repeat(image, c.PIXMAN_REPEAT_NORMAL);
            c.replace_image(view, image);
            c.rediwm_buffer_set_source(view.buffer, .{ .width = 1, .height = 1 });
            self.colors[i] = color;
        }
        c.rediwm_node_set_position(&view.buffer.*.node, box.x, box.y);
        c.rediwm_buffer_set_dest_size(view.buffer, box.width, box.height);
        c.rediwm_node_raise_to_top(&view.buffer.*.node);
        c.rediwm_node_set_enabled(&view.buffer.*.node, true);
        return true;
    }
};

pub fn owns(server: *Server, view: *View) bool {
    const self = Preview.get(server) orelse return false;
    for (&self.views) |*v| if (v == view) return true;
    return false;
}

fn hide(server: *Server) void {
    server.snap_preview = .{};
    const self = Preview.get(server) orelse return;
    for (&self.views) |*v| if (v.buffer != null) {
        c.rediwm_node_set_enabled(&v.buffer.*.node, false);
    };
}

pub export fn snap_preview_sync(server: *Server) void {
    if (server.locker != null or server.scene == null) return hide(server);
    const target = server.snap_preview_target orelse return hide(server);
    var candidate: c.struct_edge_snap = .{};
    if (!target(server, &candidate) or candidate.kind == 0 or candidate.box.width <= 0 or candidate.box.height <= 0)
        return hide(server);
    const self = Preview.get(server) orelse blk: {
        const p = alloc.create(Preview) catch return;
        p.* = .{};
        server.snap_preview_view = &p.views[0];
        break :blk p;
    };
    const b = candidate.box;
    const tint = accent();
    if (!self.show(server, 0, b, if (tint) |rgb| pixel(rgb, 0.16) else 0x40183b35)) return hide(server);
    const edge = if (tint) |rgb| pixel(rgb, 0.55) else 0;
    const w = if (tint != null) @min(2, @divTrunc(b.width, 2)) else 0;
    const h = if (tint != null) @min(2, @divTrunc(b.height, 2)) else 0;
    for ([_]c.struct_rediwm_snap{
        .{ .x = b.x, .y = b.y, .width = b.width, .height = h },
        .{ .x = b.x, .y = b.y + b.height - h, .width = b.width, .height = h },
        .{ .x = b.x, .y = b.y + h, .width = w, .height = b.height - 2 * h },
        .{ .x = b.x + b.width - w, .y = b.y + h, .width = w, .height = b.height - 2 * h },
    }, 1..) |side, i| if (!self.show(server, i, side, edge)) return hide(server);
    if (comptime @hasDecl(root, "Host")) {
        for (@import("native_magnetic.zig").highlights(server), 5..) |box, i| {
            if (!self.show(server, i, box, pixel(tint.?, 0.9))) return hide(server);
        }
    }
    server.snap_preview = candidate;
}

pub export fn snap_preview_finish(server: *Server) void {
    const self = Preview.get(server) orelse return;
    server.snap_preview_view = null;
    server.snap_preview = .{};
    for (&self.views) |*v| if (v.buffer != null) {
        c.rediwm_node_destroy(&v.buffer.*.node);
    };
    alloc.destroy(self);
}
