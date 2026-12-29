const std = @import("std");
const tt = @import("title_tabs.zig");

const three = [_]tt.Tab{
    .{ .id = 1, .title = "one", .active = true, .attention = false },
    .{ .id = 2, .title = "two", .active = false, .attention = false },
    .{ .id = 3, .title = "three", .active = false, .attention = true },
};
const retitled = [_]tt.Tab{
    .{ .id = 1, .title = "uno", .active = true, .attention = false },
    .{ .id = 2, .title = "two", .active = false, .attention = false },
    .{ .id = 3, .title = "three", .active = false, .attention = true },
};
const width = 900;

fn strip() tt.Strip {
    return .{ .tabs = &three };
}

test "geometry lays three tabs side by side with the plus after them" {
    const g = tt.geometry(width, 1, strip());
    try std.testing.expectEqual(@as(usize, 3), g.count);
    try std.testing.expectEqual(@as(usize, 0), g.first);
    try std.testing.expect(g.previous == null and g.next == null);
    try std.testing.expect(g.tab(1).x > g.tab(0).x + g.tab(0).w);
    try std.testing.expect(g.plus.x >= g.tab(2).x + g.tab(2).w);
}

test "hit finds tabs, close buttons and the plus button" {
    const s = strip();
    const g = tt.geometry(width, 1, s);
    for (three, 0..) |t, i| {
        const r = g.tab(i);
        try std.testing.expectEqual(tt.Hit{ .tab = t.id }, tt.hit(width, 1, s, r.x + 2, r.y + r.h / 2));
        const c = g.close(i);
        try std.testing.expectEqual(tt.Hit{ .close = t.id }, tt.hit(width, 1, s, c.x + c.w / 2, c.y + c.h / 2));
    }
    try std.testing.expectEqual(tt.Hit.plus, tt.hit(width, 1, s, g.plus.x + g.plus.w / 2, g.plus.y + g.plus.h / 2));
    try std.testing.expectEqual(tt.Hit.none, tt.hit(width, 1, s, 0, 0));
}

test "an empty strip has no hits and no hash" {
    const s: tt.Strip = .{};
    try std.testing.expectEqual(tt.Hit.none, tt.hit(width, 1, s, 20, 20));
    try std.testing.expectEqual(@as(u64, 0), tt.hash(s));
}

test "completion result changes the tab content hash" {
    const success = [_]tt.Tab{.{ .id = 1, .title = "job", .active = false, .attention = true, .attention_kind = .success }};
    const failure = [_]tt.Tab{.{ .id = 1, .title = "job", .active = false, .attention = true, .attention_kind = .failure }};
    const neutral = [_]tt.Tab{.{ .id = 1, .title = "job", .active = false, .attention = true, .attention_kind = .neutral }};
    try std.testing.expect(tt.hash(.{ .tabs = &success }) != tt.hash(.{ .tabs = &failure }));
    try std.testing.expect(tt.hash(.{ .tabs = &success }) != tt.hash(.{ .tabs = &neutral }));
}

test "a retitled tab changes the hash but not the layout hash" {
    const a = strip();
    const b: tt.Strip = .{ .tabs = &retitled };
    try std.testing.expect(tt.hash(a) != tt.hash(b));
    try std.testing.expectEqual(tt.layoutHash(a), tt.layoutHash(b));
}

test "keys keep tabs, close buttons and controls apart" {
    try std.testing.expect(tt.key(.{ .tab = 5 }) != tt.key(.{ .close = 5 }));
    try std.testing.expectEqual(@as(u64, 0), tt.key(.none));
    try std.testing.expect(tt.key(.plus) != tt.key(.previous));
    try std.testing.expect(tt.key(.previous) != tt.key(.next));
}

test "a press stays a click until the pointer travels past the threshold" {
    const s = strip();
    const g = tt.geometry(width, 1, s);
    const x = g.tab(0).x + g.width / 2;
    var d: tt.Drag = .{};
    try std.testing.expect(d.press(s, g, 1, x));
    try std.testing.expect(!d.motion(x + 2, 1));
    try std.testing.expect(!d.dragging());
    try std.testing.expectEqual(@as(?tt.Drag.Move, null), d.release(g));
    try std.testing.expect(!d.pressed());
}

test "press refuses a tab that is not visible" {
    const s = strip();
    const g = tt.geometry(width, 1, s);
    var d: tt.Drag = .{};
    try std.testing.expect(!d.press(s, g, 99, 10));
    try std.testing.expect(!d.pressed());
    try std.testing.expect(!d.motion(500, 1));
}

test "dragging one slot right moves the tab to the next index" {
    const s = strip();
    const g = tt.geometry(width, 1, s);
    const pitch = g.width + 4;
    const x = g.tab(0).x + g.width / 2;
    var d: tt.Drag = .{};
    try std.testing.expect(d.press(s, g, 1, x));
    try std.testing.expect(d.motion(x + pitch, 1));
    try std.testing.expect(d.dragging());
    const move = d.release(g) orelse return error.TestExpectedMove;
    try std.testing.expectEqual(@as(u64, 1), move.id);
    try std.testing.expectEqual(@as(usize, 1), move.index);
    try std.testing.expect(!d.pressed());
}

test "a drag past either end clamps to the first and last tab" {
    const s = strip();
    const g = tt.geometry(width, 1, s);
    const pitch = g.width + 4;
    const x = g.tab(1).x + g.width / 2;
    var d: tt.Drag = .{};
    try std.testing.expect(d.press(s, g, 2, x));
    try std.testing.expect(d.motion(x + 10 * pitch, 1));
    try std.testing.expectEqual(@as(usize, 2), (d.release(g) orelse return error.TestExpectedMove).index);
    try std.testing.expect(d.press(s, g, 2, x));
    try std.testing.expect(d.motion(x - 10 * pitch, 1));
    try std.testing.expectEqual(@as(usize, 0), (d.release(g) orelse return error.TestExpectedMove).index);
}

test "a drag that ends where it began is not a move" {
    const s = strip();
    const g = tt.geometry(width, 1, s);
    const x = g.tab(1).x + g.width / 2;
    var d: tt.Drag = .{};
    try std.testing.expect(d.press(s, g, 2, x));
    try std.testing.expect(d.motion(x + 10, 1));
    try std.testing.expect(d.dragging());
    try std.testing.expectEqual(@as(?tt.Drag.Move, null), d.release(g));
}

test "the preview steps passed tabs aside and follows the pointer" {
    const s = strip();
    const g = tt.geometry(width, 1, s);
    const pitch = g.width + 4;
    const x = g.tab(0).x + g.width / 2;
    var d: tt.Drag = .{};
    try std.testing.expect(d.press(s, g, 1, x));
    // Before the threshold nothing moves.
    try std.testing.expectEqual(g.tab(1).x, d.rect(g, 1).x);
    try std.testing.expect(d.motion(x + pitch, 1));
    try std.testing.expectApproxEqAbs(g.tab(1).x, d.rect(g, 0).x, 0.01);
    try std.testing.expectApproxEqAbs(g.tab(0).x, d.rect(g, 1).x, 0.01);
    try std.testing.expectApproxEqAbs(g.tab(2).x, d.rect(g, 2).x, 0.01);
    // Dragged the other way, the tabs before it step right.
    var back: tt.Drag = .{};
    const x2 = g.tab(2).x + g.width / 2;
    try std.testing.expect(back.press(s, g, 3, x2));
    try std.testing.expect(back.motion(x2 - pitch, 1));
    try std.testing.expectApproxEqAbs(g.tab(2).x, back.rect(g, 1).x, 0.01);
    try std.testing.expectApproxEqAbs(g.tab(0).x, back.rect(g, 0).x, 0.01);
}

test "a snapped landing moves the preview's gap and the release" {
    const s = strip();
    const g = tt.geometry(width, 1, s);
    const pitch = g.width + 4;
    const x = g.tab(0).x + g.width / 2;
    var d: tt.Drag = .{};
    try std.testing.expect(d.press(s, g, 1, x));
    try std.testing.expect(d.motion(x + pitch, 1));
    try std.testing.expectEqual(@as(usize, 1), d.rawTarget(g));
    // The owner keeps it out of the tab under the pointer: it lands last.
    d.snapped = 2;
    try std.testing.expectEqual(@as(usize, 2), d.target(g));
    try std.testing.expectApproxEqAbs(g.tab(1).x, d.rect(g, 2).x, 0.01);
    try std.testing.expectEqual(@as(usize, 2), (d.release(g) orelse return error.TestExpectedMove).index);
    try std.testing.expectEqual(@as(?usize, null), d.snapped);
}

test "the dragged tab never leaves the strip" {
    const s = strip();
    const g = tt.geometry(width, 1, s);
    var d: tt.Drag = .{};
    const x = g.tab(0).x + g.width / 2;
    try std.testing.expect(d.press(s, g, 1, x));
    try std.testing.expect(d.motion(-500, 1));
    try std.testing.expectApproxEqAbs(g.x, d.rect(g, 0).x, 0.01);
    try std.testing.expect(d.motion(5000, 1));
    try std.testing.expectApproxEqAbs(g.tab(2).x, d.rect(g, 0).x, 0.01);
}

test "a leading button takes the first slot and the tabs start after it" {
    const plain = tt.geometry(width, 1, strip());
    var s = strip();
    s.leading = true;
    const g = tt.geometry(width, 1, s);
    const lead = g.leading orelse return error.TestExpectedLeading;
    try std.testing.expect(plain.leading == null);
    try std.testing.expect(g.tab(0).x >= lead.x + lead.w);
    try std.testing.expectEqual(tt.Hit.leading, tt.hit(width, 1, s, lead.x + lead.w / 2, lead.y + lead.h / 2));
    // Without the button the same point is not a hit.
    try std.testing.expect(tt.hit(width, 1, strip(), lead.x + lead.w / 2, lead.y + lead.h / 2) != .leading);
    try std.testing.expect(tt.hash(s) != tt.hash(strip()));
}

test "keys stay distinct with the leading button" {
    try std.testing.expect(tt.key(.leading) != 0);
    for ([_]u64{ 1, 2, 3, 4, 5, 6 }) |id| {
        try std.testing.expect(tt.key(.leading) != tt.key(.{ .tab = id }));
        try std.testing.expect(tt.key(.leading) != tt.key(.{ .close = id }));
    }
    try std.testing.expect(tt.key(.leading) != tt.key(.plus));
    try std.testing.expect(tt.key(.leading) != tt.key(.previous));
    try std.testing.expect(tt.key(.leading) != tt.key(.next));
}

test "a drag in progress changes the hash and a bare press does not" {
    const s = strip();
    const g = tt.geometry(width, 1, s);
    const x = g.tab(0).x + g.width / 2;
    var d: tt.Drag = .{};
    try std.testing.expect(d.press(s, g, 1, x));
    var pressed = s;
    pressed.drag = d;
    try std.testing.expectEqual(tt.hash(s), tt.hash(pressed));
    try std.testing.expect(d.motion(x + 20, 1));
    var moving = s;
    moving.drag = d;
    try std.testing.expect(tt.hash(s) != tt.hash(moving));
    try std.testing.expect(tt.layoutHash(s) != tt.layoutHash(moving));
    try std.testing.expect(d.motion(x + 30, 1));
    var later = s;
    later.drag = d;
    try std.testing.expect(tt.hash(moving) != tt.hash(later));
}

test "a drag far above or below the strip is out and moves nothing" {
    const s = strip();
    const g = tt.geometry(width, 1, s);
    const pitch = g.width + 4;
    const x = g.tab(0).x + g.width / 2;
    var d: tt.Drag = .{};
    try std.testing.expect(d.press(s, g, 1, x));
    // Not a drag yet: the vertical position is ignored.
    try std.testing.expect(!d.pointerY(-400, 40));
    try std.testing.expect(d.motion(x + pitch, 1));
    try std.testing.expect(!d.pointerY(10, 40));
    try std.testing.expect(d.pointerY(-30, 40));
    try std.testing.expect(d.out);
    // Out: no preview, and releasing is not a reorder.
    try std.testing.expectEqual(g.tab(0).x, d.rect(g, 0).x);
    try std.testing.expectEqual(g.tab(1).x, d.rect(g, 1).x);
    try std.testing.expect(d.pointerY(70, 40) == false);
    try std.testing.expect(d.pointerY(20, 40));
    try std.testing.expect(!d.out);
    try std.testing.expect(d.pointerY(61, 40));
    try std.testing.expectEqual(@as(?tt.Drag.Move, null), d.release(g));
}

test "dropIndex picks the gap nearest the pointer" {
    const g = tt.geometry(width, 1, strip());
    const pitch = g.width + 4;
    try std.testing.expectEqual(@as(usize, 0), tt.dropIndex(g, g.x - 50));
    try std.testing.expectEqual(@as(usize, 0), tt.dropIndex(g, g.x + 0.2 * pitch));
    try std.testing.expectEqual(@as(usize, 1), tt.dropIndex(g, g.x + 0.8 * pitch));
    try std.testing.expectEqual(@as(usize, 2), tt.dropIndex(g, g.x + 1.6 * pitch));
    try std.testing.expectEqual(@as(usize, 3), tt.dropIndex(g, g.x + 5000));
}

test "the drop marker and the out state change the hash" {
    const s = strip();
    var marked = s;
    marked.drop_index = 1;
    try std.testing.expect(tt.hash(s) != tt.hash(marked));
    var other = s;
    other.drop_index = 2;
    try std.testing.expect(tt.hash(marked) != tt.hash(other));
    // Index 0 differs from no marker at all.
    var first = s;
    first.drop_index = 0;
    try std.testing.expect(tt.hash(s) != tt.hash(first));
    const g = tt.geometry(width, 1, s);
    var d: tt.Drag = .{};
    const x = g.tab(0).x + g.width / 2;
    try std.testing.expect(d.press(s, g, 1, x));
    try std.testing.expect(d.motion(x + 20, 1));
    var in_strip = s;
    in_strip.drag = d;
    try std.testing.expect(d.pointerY(-60, 40));
    var out = s;
    out.drag = d;
    try std.testing.expect(tt.hash(in_strip) != tt.hash(out));
}

test "native drag can leave sideways and return to reorder" {
    const s = strip();
    const g = tt.geometry(width, 1, s);
    const x = g.tab(0).x + g.width / 2;
    var d: tt.Drag = .{};
    try std.testing.expect(d.press(s, g, 1, x));
    try std.testing.expect(!d.pointerBounds(20, 40, true));
    try std.testing.expect(d.motion(950, 1));
    try std.testing.expect(d.pointerBounds(20, 40, true));
    try std.testing.expect(d.out);
    try std.testing.expectEqual(g.tab(0).x, d.rect(g, 0).x);
    try std.testing.expect(d.motion(x + g.width + 4, 1));
    try std.testing.expect(d.pointerBounds(20, 40, false));
    try std.testing.expect(!d.out);
    try std.testing.expectEqual(@as(usize, 1), (d.release(g) orelse return error.TestExpectedMove).index);
    try std.testing.expect(d.press(s, g, 1, x));
    try std.testing.expect(d.motion(-50, 1));
    try std.testing.expect(d.pointerBounds(20, 40, true));
    try std.testing.expectEqual(@as(?tt.Drag.Move, null), d.release(g));
}

test "member tab ids round-trip, and slot 0 keeps the client's id" {
    try std.testing.expectEqual(@as(u64, 7), tt.memberTabId(0, 7));
    const id = tt.memberTabId(3, 42);
    try std.testing.expectEqual(@as(u32, 3), tt.memberSlot(id));
    try std.testing.expectEqual(@as(u32, 42), tt.clientTabId(id));
    try std.testing.expect(tt.key(.{ .close = tt.memberTabId(tt.max_members - 1, std.math.maxInt(u32)) }) != 0);
}

test "a drop inside another client's segment snaps to its nearer edge" {
    // Files A B C D (client 1), then Editor x y (client 2).
    const segments = [_]tt.Segment{ .{ .start = 0, .len = 4, .owner = 1 }, .{ .start = 4, .len = 2, .owner = 2 } };
    const terminal: u32 = 3;
    try std.testing.expectEqual(@as(usize, 0), tt.snapToBoundary(0, &segments, terminal));
    try std.testing.expectEqual(@as(usize, 0), tt.snapToBoundary(1, &segments, terminal));
    // Exactly in the middle of A B | C D goes to the end.
    try std.testing.expectEqual(@as(usize, 4), tt.snapToBoundary(2, &segments, terminal));
    try std.testing.expectEqual(@as(usize, 4), tt.snapToBoundary(3, &segments, terminal));
    try std.testing.expectEqual(@as(usize, 4), tt.snapToBoundary(4, &segments, terminal));
    try std.testing.expectEqual(@as(usize, 6), tt.snapToBoundary(5, &segments, terminal));
    try std.testing.expectEqual(@as(usize, 6), tt.snapToBoundary(6, &segments, terminal));
}

test "a drop inside the dragged tab's own client's segment is not snapped" {
    const segments = [_]tt.Segment{ .{ .start = 0, .len = 4, .owner = 1 }, .{ .start = 4, .len = 2, .owner = 2 } };
    try std.testing.expectEqual(@as(usize, 2), tt.snapToBoundary(2, &segments, 1));
    try std.testing.expectEqual(@as(usize, 5), tt.snapToBoundary(5, &segments, 2));
    try std.testing.expectEqual(@as(usize, 3), tt.snapToBoundary(3, &.{}, 9));
}

test "a whole window snaps to the nearer edge of any segment, its own client's too" {
    const segments = [_]tt.Segment{ .{ .start = 0, .len = 4, .owner = 1 }, .{ .start = 4, .len = 2, .owner = 2 } };
    try std.testing.expectEqual(@as(usize, 0), tt.snapToEdge(1, &segments, 6));
    try std.testing.expectEqual(@as(usize, 4), tt.snapToEdge(2, &segments, 6));
    try std.testing.expectEqual(@as(usize, 4), tt.snapToEdge(4, &segments, 6));
    try std.testing.expectEqual(@as(usize, 6), tt.snapToEdge(5, &segments, 6));
    // A window not in a group is one segment.
    try std.testing.expectEqual(@as(usize, 0), tt.snapToEdge(1, &.{}, 3));
    try std.testing.expectEqual(@as(usize, 3), tt.snapToEdge(2, &.{}, 3));
    try std.testing.expectEqual(@as(usize, 1), tt.snapToEdge(1, &.{}, 1));
}

test "a segment's icon shows in its first tab, and in the first tab shown when scrolled into it" {
    var split = strip();
    split.segments = &.{ .{ .start = 0, .len = 2, .owner = 1 }, .{ .start = 2, .len = 1, .owner = 2 } };
    split.segment_icons = &.{ .generic, .none };
    try std.testing.expect(split.segmentIcon(0, 0) != null);
    try std.testing.expect(split.segmentIcon(1, 0) == null);
    try std.testing.expect(split.segmentIcon(1, 1) != null);
    // Not loaded yet: nothing.
    try std.testing.expect(split.segmentIcon(2, 0) == null);
    // No icons without one per segment.
    split.segment_icons = &.{.generic};
    try std.testing.expect(split.segmentIcon(0, 0) == null);
}

test "segment icons change the layout hash when they load" {
    var split = strip();
    split.segments = &.{ .{ .start = 0, .len = 2, .owner = 1 }, .{ .start = 2, .len = 1, .owner = 2 } };
    split.segment_icons = &.{ .none, .generic };
    var loaded = split;
    loaded.segment_icons = &.{ .{ .image = .{ .id = 7, .image = .{ .pixels = &.{}, .width = 0, .height = 0 } } }, .generic };
    try std.testing.expect(tt.layoutHash(split) != tt.layoutHash(loaded));
}

test "segments change the layout hash only when present" {
    const plain = strip();
    var split = strip();
    split.segments = &.{ .{ .start = 0, .len = 2, .owner = 1 }, .{ .start = 2, .len = 1, .owner = 2 } };
    var moved = split;
    moved.segments = &.{ .{ .start = 0, .len = 1, .owner = 1 }, .{ .start = 1, .len = 2, .owner = 2 } };
    try std.testing.expect(tt.layoutHash(plain) != tt.layoutHash(split));
    try std.testing.expect(tt.layoutHash(split) != tt.layoutHash(moved));
}

fn greenNear(pixels: []const u32, raster_width: usize, raster_height: usize, x: f32, y: f32) bool {
    const cx: i32 = @intFromFloat(@floor(x));
    const cy: i32 = @intFromFloat(@floor(y));
    for (0..3) |dy| for (0..3) |dx| {
        const px = cx + @as(i32, @intCast(dx)) - 1;
        const py = cy + @as(i32, @intCast(dy)) - 1;
        if (px < 0 or py < 0 or @as(usize, @intCast(px)) >= raster_width or @as(usize, @intCast(py)) >= raster_height) continue;
        const pixel = pixels[@as(usize, @intCast(py)) * raster_width + @as(usize, @intCast(px))];
        const green = (pixel >> 8) & 0xff;
        if (green > 100 and green > ((pixel >> 16) & 0xff) + 80 and green > (pixel & 0xff) + 80) return true;
    };
    return false;
}

test "attention rectangle survives native rim crop in the real title tab painter" {
    const theme = @import("../theme.zig");
    const Renderer = @import("../paint.zig").Renderer;
    const saved = theme.global;
    defer theme.global = saved;
    theme.global.success = .{ 0, 1, 0, 1 };
    theme.global.radius = 0;
    const tabs: [2]tt.Tab = .{
        .{ .id = 1, .title = "", .active = true, .attention = false },
        .{ .id = 2, .title = "", .active = false, .attention = true, .attention_kind = .success },
    };
    for ([_]i32{ 42, 46, 60 }) |raster_height| for ([_]f32{ 1, 1.25, 1.5 }) |scale| {
        theme.global.chrome_height = @floatFromInt(raster_height);
        const w: usize = @intFromFloat(800 * scale);
        const h: usize = @intFromFloat(@ceil(@as(f32, @floatFromInt(raster_height)) * scale));
        const pixels = try std.testing.allocator.alloc(u32, w * h);
        defer std.testing.allocator.free(pixels);
        @memset(pixels, 0xff222222);
        var painted_strip: tt.Strip = .{ .tabs = &tabs, .controls = false, .leading = true, .close_only = true };
        const layout = tt.geometry(800, 1, painted_strip);
        painted_strip.attention_clip = tt.attentionClip(800, raster_height, 7, scale);
        const box = tt.attentionOutline(layout.tab(1), painted_strip.attention_clip.?).?;
        try std.testing.expectEqualDeep(layout, tt.geometry(800, 1, painted_strip));
        var renderer = Renderer.init(pixels, @intCast(w), @intCast(h), scale);
        tt.paint(&renderer, 800, 1, painted_strip, .{});
        // Sample each edge away from rounded corners, using only pixels
        // which can be published after the rim's snapped device boundary.
        const cx = (box.x + box.w / 2) * scale;
        const cy = (box.y + box.h / 2) * scale;
        try std.testing.expect(greenNear(pixels, w, h, cx, (box.y + 0.5) * scale));
        try std.testing.expect(greenNear(pixels, w, h, cx, (box.y + box.h - 0.5) * scale));
        try std.testing.expect(greenNear(pixels, w, h, (box.x + 0.5) * scale, cy));
        try std.testing.expect(greenNear(pixels, w, h, (box.x + box.w - 0.5) * scale, cy));
    };
}
