//! Value-only evidence from the same unculled stack the two overlay
//! renderers consume. Fail closed on missing serials or excessive leaves.
const std = @import("std");
const c = @import("native_scene");
const Box = c.struct_rediwm_snap;
const View = c.struct_scene_view;
const Surface = c.struct_surface;

pub fn inGroup(view: *const View, window: *Surface) bool {
    var owner = view.surface;
    if (owner == null or owner.*.root != window) return false;
    while (owner.*.parent != null) owner = owner.*.parent;
    return owner == window;
}

const Leaf = struct {
    group: bool,
    serial: u64,
    equal_predecessor: u64,
    rect: Box,
    width: i32,
    height: i32,
    image_width: i32,
    image_height: i32,
    format: c.pixman_format_code_t,
    content: c.struct_rediwm_content,
    color: c.struct_color_signal,
    matrix: c.pixman_transform_t,

    fn same(old: *const Leaf, next: *const Leaf) bool {
        return old.serial != 0 and next.serial != 0 and
            (old.serial == next.serial or old.serial == next.equal_predecessor) and
            old.group == next.group and std.meta.eql(old.rect, next.rect) and
            old.width == next.width and old.height == next.height and
            old.image_width == next.image_width and old.image_height == next.image_height and
            old.format == next.format and old.color.transfer == next.color.transfer and
            old.color.wide == next.color.wide and std.meta.eql(old.matrix.matrix, next.matrix.matrix) and
            c.rediwm_content_equal(&old.content, &next.content);
    }
};

// The active buffers do not advance on a position-only page flip.
pub fn presentedFront(front: u1, position_only: bool) u1 {
    return if (position_only) front else 1 - front;
}

test "position-only completion leaves the current scanout slot owned" {
    try std.testing.expectEqual(@as(u1, 0), presentedFront(0, true));
    try std.testing.expectEqual(@as(u1, 1), presentedFront(1, true));
    try std.testing.expectEqual(@as(u1, 1), presentedFront(0, false));
    try std.testing.expectEqual(@as(u1, 0), presentedFront(1, false));
}

pub const Snapshot = struct {
    valid: bool = false,
    id: u64 = 0,
    output: Box = .{},
    pixels: Box = .{},
    width: i32 = 0,
    height: i32 = 0,
    count: usize = 0,
    leaves: [128]Leaf = undefined,

    pub fn take(self: *Snapshot, head: *const c.struct_output_head, window: *Surface, rect: Box) void {
        self.valid = false;
        self.id = window.map_id;
        self.output = head.box;
        self.pixels = head.pixels;
        self.width = rect.width;
        self.height = rect.height;
        self.count = 0;
        if (self.id == 0) return;
        const server = head.server;
        var link = server.*.stack.next;
        while (link != &server.*.stack) {
            const node: *c.struct_wl_list = link;
            link = node.next;
            const view: *View = @fieldParentPtr("link", node);
            if (view.item.content.opacity == 0 or view.box.width <= 0 or view.box.height <= 0) continue;
            const group = inGroup(view, window);
            const origin = if (group) rect else head.box;
            const dx = @as(i64, view.box.x) - origin.x;
            const dy = @as(i64, view.box.y) - origin.y;
            if (dx >= origin.width or dy >= origin.height or dx <= -@as(i64, view.box.width) or dy <= -@as(i64, view.box.height)) continue;
            if (self.count == self.leaves.len or view.image_serial == 0 or view.buffer.*.image == null) return;
            const image = view.buffer.*.image;
            self.leaves[self.count] = .{
                .group = group,
                .serial = view.image_serial,
                // replace_image records an exact comparison only with the
                // immediate predecessor, and only for owned CPU pixels.
                .equal_predecessor = if (view.changed_pixels.width == 0) view.compared_serial else 0,
                .rect = .{ .x = @intCast(dx), .y = @intCast(dy), .width = view.box.width, .height = view.box.height },
                .width = view.item.width,
                .height = view.item.height,
                .image_width = c.pixman_image_get_width(image),
                .image_height = c.pixman_image_get_height(image),
                .format = c.pixman_image_get_format(image),
                .content = view.item.content,
                .color = if (view.surface != null) view.surface.*.color else .{},
                .matrix = if (view.surface != null) view.surface.*.source_matrix else .{},
            };
            self.count += 1;
        }
        self.valid = self.count != 0;
    }

    pub fn matches(old: *const Snapshot, next: *const Snapshot) bool {
        if (!old.valid or !next.valid or old.id != next.id or old.width != next.width or old.height != next.height or
            !std.meta.eql(old.output, next.output) or !std.meta.eql(old.pixels, next.pixels) or old.count != next.count) return false;
        for (old.leaves[0..old.count], next.leaves[0..next.count]) |*a, *b| if (!a.same(b)) return false;
        return true;
    }
};

test "reuse requires same ordered scene, relative geometry, and pixel lineage" {
    var old: Snapshot = .{ .valid = true, .id = 1, .width = 40, .height = 30, .count = 2 };
    old.leaves[0] = std.mem.zeroes(Leaf);
    old.leaves[0].serial = 10;
    old.leaves[1] = old.leaves[0];
    old.leaves[1].serial = 20;
    old.leaves[1].group = true;
    var next = old;
    try std.testing.expect(old.matches(&next));
    next.leaves[1].serial = 21;
    try std.testing.expect(!old.matches(&next));
    next.leaves[1].equal_predecessor = 20;
    try std.testing.expect(old.matches(&next));
    next.leaves[1].rect.x = 1;
    try std.testing.expect(!old.matches(&next));
    next = old;
    next.leaves[0].content.opacity = 0.5;
    try std.testing.expect(!old.matches(&next));
    next = old;
    std.mem.swap(Leaf, &next.leaves[0], &next.leaves[1]);
    try std.testing.expect(!old.matches(&next));
    next = old;
    next.id = 2;
    try std.testing.expect(!old.matches(&next));
    next = old;
    next.valid = false;
    try std.testing.expect(!old.matches(&next));
}
