//! Value-only evidence from the same unculled stack the two overlay
//! renderers consume. Fail closed on missing serials or excessive leaves.
const std = @import("std");
const c = @import("native_scene");
const Box = c.struct_rediwm_snap;
const View = c.struct_scene_view;
const Surface = c.struct_surface;
const frame_clip = @import("native_frame_clip.zig");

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
    shape: c.struct_native_frame_clip = .{},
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
            old.group == next.group and std.meta.eql(old.rect, next.rect) and std.meta.eql(old.shape, next.shape) and
            old.width == next.width and old.height == next.height and
            old.image_width == next.image_width and old.image_height == next.image_height and
            old.format == next.format and old.color.transfer == next.color.transfer and
            old.color.wide == next.color.wide and std.meta.eql(old.matrix.matrix, next.matrix.matrix) and
            c.rediwm_content_equal(&old.content, &next.content);
    }
};

// The primary front stays pinned on a position-only or background reuse flip.
pub fn presentedFront(front: u1, hold_primary: bool) u1 {
    return if (hold_primary) front else 1 - front;
}

// Primary and window buffers have separate scanout ownership. Inactive
// overlays have no pinned front; once active, only the other slot is writable.
pub const WindowSlots = struct {
    front: u1 = 0,
    pending: ?u1 = null,

    pub fn writable(self: WindowSlots, active: bool, primary_front: u1) u1 {
        std.debug.assert(self.pending == null);
        return if (active) 1 - self.front else 1 - primary_front;
    }

    pub fn queue(self: *WindowSlots, slot: u1) void {
        std.debug.assert(self.pending == null);
        self.pending = slot;
    }

    pub fn complete(self: *WindowSlots) void {
        if (self.pending) |slot| self.front = slot;
        self.pending = null;
    }
};

test "background held while window slots alternate, then primary changes independently" {
    var slots: WindowSlots = .{};
    var primary: u1 = 0;
    slots.queue(slots.writable(false, primary));
    slots.complete();
    primary = presentedFront(primary, false);
    try std.testing.expectEqual(@as(u1, 1), primary);
    try std.testing.expectEqual(@as(u1, 1), slots.front);
    slots.queue(slots.writable(true, primary));
    slots.complete();
    primary = presentedFront(primary, true);
    try std.testing.expectEqual(@as(u1, 1), primary);
    try std.testing.expectEqual(@as(u1, 0), slots.front);
    slots.queue(slots.writable(true, primary));
    slots.complete();
    primary = presentedFront(primary, false);
    try std.testing.expectEqual(@as(u1, 0), primary);
    try std.testing.expectEqual(@as(u1, 1), slots.front);
    try std.testing.expectEqual(@as(u1, 0), slots.writable(true, primary));
    // After atomic demotion, either auxiliary slot is available.
    try std.testing.expectEqual(@as(u1, 1), slots.writable(false, primary));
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
            // No promotion or retained background reuse for sector clips yet.
            if (view.item.clip != null and view.item.clip.*.sector.radii[1] != 0) return;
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
                .shape = frame_clip.translate(frame_clip.logical(view.item.clip), origin.x, origin.y),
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

    // The background renderer consumes the unculled stack with the lifted
    // group omitted. Its pixel evidence is independent of the group's
    // dimensions, position, content serial and number of leaves. Everything
    // else, including exact ordering, color and relative output geometry,
    // must still match; never use a partially captured snapshot.
    pub fn backgroundMatches(old: *const Snapshot, next: *const Snapshot) bool {
        if (!old.valid or !next.valid or old.id != next.id or
            !std.meta.eql(old.output, next.output) or !std.meta.eql(old.pixels, next.pixels)) return false;
        var a: usize = 0;
        var b: usize = 0;
        while (true) {
            while (a < old.count and old.leaves[a].group) : (a += 1) {}
            while (b < next.count and next.leaves[b].group) : (b += 1) {}
            if (a == old.count or b == next.count) return a == old.count and b == next.count;
            if (!old.leaves[a].same(&next.leaves[b])) return false;
            a += 1;
            b += 1;
        }
    }

    // Compare with the actual previous contents of this writable primary
    // slot, not the earlier presentation. Changed, inserted, removed, or
    // reordered leaves contribute both old and new bounds. The unculled
    // stack excludes the lifted group in both snapshots.
    pub fn backgroundDamage(old: *const Snapshot, next: *const Snapshot, whole: Box) Box {
        const damage = @import("native_damage_rect.zig");
        if (!old.valid or !next.valid or old.id != next.id or
            !std.meta.eql(old.output, next.output) or !std.meta.eql(old.pixels, next.pixels)) return whole;
        var bounds: Box = .{};
        var a: usize = 0;
        var b: usize = 0;
        while (true) {
            while (a < old.count and old.leaves[a].group) : (a += 1) {}
            while (b < next.count and next.leaves[b].group) : (b += 1) {}
            if (a == old.count and b == next.count) break;
            const before = if (a < old.count) &old.leaves[a] else null;
            const after = if (b < next.count) &next.leaves[b] else null;
            if (before == null or after == null or !before.?.same(after.?)) {
                if (before) |leaf| damage.include(&bounds, damage.local(whole, leaf.rect));
                if (after) |leaf| damage.include(&bounds, damage.local(whole, leaf.rect));
            }
            if (before != null) a += 1;
            if (after != null) b += 1;
        }
        return bounds;
    }

    // Window pixels depend only on ordered leaves in the lifted group.
    // Background changes must not invalidate these relative coordinates.
    pub fn windowMatches(old: *const Snapshot, next: *const Snapshot) bool {
        if (!old.valid or !next.valid or old.id != next.id or old.width != next.width or old.height != next.height or
            !std.meta.eql(old.output, next.output) or !std.meta.eql(old.pixels, next.pixels)) return false;
        var a: usize = 0;
        var b: usize = 0;
        var found = false;
        while (true) {
            while (a < old.count and !old.leaves[a].group) : (a += 1) {}
            while (b < next.count and !next.leaves[b].group) : (b += 1) {}
            if (a == old.count or b == next.count) return found and a == old.count and b == next.count;
            if (!old.leaves[a].same(&next.leaves[b])) return false;
            found = true;
            a += 1;
            b += 1;
        }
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

test "background equality ignores only the promoted group and fails closed" {
    var old: Snapshot = .{ .valid = true, .id = 9, .width = 40, .height = 30, .count = 3 };
    for (old.leaves[0..3], 0..) |*leaf, i| {
        leaf.* = std.mem.zeroes(Leaf);
        leaf.serial = i + 1;
    }
    old.leaves[1].group = true;
    var next = old;
    next.width = 80;
    next.height = 60;
    next.leaves[1].serial = 150;
    next.leaves[1].rect.width = 80;
    try std.testing.expect(!old.matches(&next));
    try std.testing.expect(old.backgroundMatches(&next));
    next.leaves[0].serial = 151;
    try std.testing.expect(!old.backgroundMatches(&next));
    next.leaves[0].equal_predecessor = old.leaves[0].serial;
    try std.testing.expect(old.backgroundMatches(&next));
    next.leaves[0].rect.x = 5;
    try std.testing.expect(!old.backgroundMatches(&next));
    next = old;
    next.count = 4;
    next.leaves[3] = next.leaves[1];
    try std.testing.expect(old.backgroundMatches(&next));
    next.leaves[3].group = false;
    try std.testing.expect(!old.backgroundMatches(&next));
    next = old;
    std.mem.swap(Leaf, &next.leaves[0], &next.leaves[2]);
    try std.testing.expect(!old.backgroundMatches(&next));
    next = old;
    next.output.x = 1;
    try std.testing.expect(!old.backgroundMatches(&next));
    next = old;
    next.valid = false;
    try std.testing.expect(!old.backgroundMatches(&next));
}

// Entry must always validate the candidate planes. In the experimental
// resize mode, the real atomic commit validates subsequent size changes.
pub fn testRequired(active: bool, resizing: bool, size_changed: bool, commit_only: bool) bool {
    return !active or (resizing and size_changed and !commit_only);
}

test "commit-only resize retains entry validation and ordinary move policy" {
    for ([_]bool{ false, true }) |resizing| {
        for ([_]bool{ false, true }) |size_changed| {
            try std.testing.expect(testRequired(false, resizing, size_changed, false));
            try std.testing.expect(testRequired(false, resizing, size_changed, true));
            try std.testing.expectEqual(resizing and size_changed, testRequired(true, resizing, size_changed, false));
            try std.testing.expect(!testRequired(true, resizing, size_changed, true));
        }
    }
}

test "window equality ignores background only, never missing or changed group" {
    var old: Snapshot = .{ .valid = true, .id = 9, .width = 40, .height = 30, .count = 3 };
    for (old.leaves[0..3], 0..) |*leaf, i| {
        leaf.* = std.mem.zeroes(Leaf);
        leaf.serial = i + 1;
    }
    old.leaves[1].group = true;
    var next = old;
    next.leaves[0].serial = 300;
    next.leaves[2].rect.x = 20;
    try std.testing.expect(old.windowMatches(&next));
    next.leaves[1].serial = 301;
    try std.testing.expect(!old.windowMatches(&next));
    next.leaves[1].equal_predecessor = old.leaves[1].serial;
    try std.testing.expect(old.windowMatches(&next));
    next.leaves[1].rect.x = 1;
    try std.testing.expect(!old.windowMatches(&next));
    next = old;
    next.width += 1;
    try std.testing.expect(!old.windowMatches(&next));
    next = old;
    next.leaves[1].group = false;
    try std.testing.expect(!old.windowMatches(&next));
    next = old;
    next.valid = false;
    try std.testing.expect(!old.windowMatches(&next));
    next = old;
    next.count += 1;
    next.leaves[3] = next.leaves[1];
    try std.testing.expect(!old.windowMatches(&next));
}

test "hold window and cursor slot across primary flips without permitting writes to front" {
    var slots: WindowSlots = .{};
    slots.queue(slots.writable(false, 0));
    slots.complete();
    var primary: u1 = 1;
    for (0..3) |_| {
        try std.testing.expectEqual(@as(u1, 0), slots.writable(true, primary));
        slots.complete(); // A primary-only redraw does not queue a new window.
        primary = presentedFront(primary, false);
    }
    try std.testing.expectEqual(@as(u1, 1), slots.front);
    slots.queue(slots.writable(true, primary));
    slots.complete();
    try std.testing.expectEqual(@as(u1, 0), slots.front);
}

test "background damage is slot-relative and excludes lifted movement" {
    const whole: Box = .{ .width = 100, .height = 80 };
    var old: Snapshot = .{ .valid = true, .id = 1, .count = 3 };
    for (old.leaves[0..3], 0..) |*leaf, i| {
        leaf.* = std.mem.zeroes(Leaf);
        leaf.serial = i + 1;
    }
    old.leaves[0].rect = .{ .x = 2, .y = 3, .width = 10, .height = 8 };
    old.leaves[1].group = true;
    old.leaves[1].rect = whole;
    old.leaves[2].rect = .{ .x = 75, .y = 70, .width = 25, .height = 10 };
    var slots = [2]Snapshot{ old, old };
    var next = old;
    next.leaves[1].serial = 4;
    next.leaves[1].rect.x = 50;
    next.leaves[0].rect.x = -4;
    next.leaves[0].serial = 5;
    try std.testing.expectEqualDeep(Box{ .x = 0, .y = 3, .width = 12, .height = 8 }, slots[0].backgroundDamage(&next, whole));
    slots[0] = next;
    next.leaves[0].serial = 6;
    next.leaves[0].rect.x = 8;
    try std.testing.expectEqualDeep(Box{ .x = 2, .y = 3, .width = 16, .height = 8 }, slots[1].backgroundDamage(&next, whole));
    try std.testing.expectEqualDeep(Box{ .x = 0, .y = 3, .width = 18, .height = 8 }, slots[0].backgroundDamage(&next, whole));
    // Removal, insertion/order changes, and invalidated slots.
    next.count = 2;
    try std.testing.expectEqualDeep(Box{ .x = 2, .y = 3, .width = 98, .height = 77 }, slots[1].backgroundDamage(&next, whole));
    slots[1].valid = false;
    try std.testing.expectEqualDeep(whole, slots[1].backgroundDamage(&next, whole));
    next.id = 2;
    try std.testing.expectEqualDeep(whole, slots[0].backgroundDamage(&next, whole));
}
