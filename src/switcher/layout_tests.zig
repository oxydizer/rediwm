const std = @import("std");
const testing = std.testing;
const layout = @import("layout.zig");

test "circular switcher fits usable output and keeps narrow sectors separated" {
    try testing.expectEqual(@as(i32, 720), layout.diameter(1920, 1080));
    try testing.expectEqual(@as(i32, 568), layout.diameter(800, 600));
    try testing.expectEqual(@as(i32, 288), layout.diameter(320, 800));
    try testing.expectEqual(layout.span(1), layout.span(4));
    for ([_]usize{ 1, 4, 5, 8, 32, 256, 10000 }) |count| {
        const slot = 2 * std.math.pi / @as(f64, @floatFromInt(@max(4, count)));
        try testing.expect(layout.span(count) > 0);
        try testing.expect(layout.span(count) < slot);
    }
}

test "exact circular arcs stay within the preview bounds throughout rotation" {
    for ([_]i32{ 260, 320, 568, 720 }) |size| {
        const center = @as(f64, @floatFromInt(size)) / 2;
        for ([_]usize{ 1, 2, 4, 5, 6, 8, 12, 32, 256 }) |count| {
            for (0..3) |depth| {
                for (0..32) |step| {
                    const angle = 2 * std.math.pi * @as(f64, @floatFromInt(step)) / 32;
                    const arc = layout.span(count);
                    const sector = layout.makeSector(size, angle, arc, @floatFromInt(depth), 0, 1);
                    try testing.expect(sector.width > 0 and sector.height > 0);
                    try testing.expect(sector.x >= 0 and sector.y >= 0);
                    try testing.expect(sector.x + sector.width <= size);
                    try testing.expect(sector.y + sector.height <= size);
                    try testing.expectApproxEqAbs(center, sector.arc.center[0] + @as(f64, @floatFromInt(sector.x)), 1e-8);
                    try testing.expectApproxEqAbs(center, sector.arc.center[1] + @as(f64, @floatFromInt(sector.y)), 1e-8);
                    try testing.expect(sector.arc.radii[0] > 0 and sector.arc.radii[1] > sector.arc.radii[0]);
                    // Sample between the old polygon vertices, including exact
                    // cardinal peaks: none of the true curve may be clipped off.
                    for (0..101) |sample| {
                        const a = angle - arc / 2 + arc * @as(f64, @floatFromInt(sample)) / 100;
                        for (sector.arc.radii) |radius| {
                            const x = sector.arc.center[0] + @sin(a) * radius;
                            const y = sector.arc.center[1] - @cos(a) * radius;
                            try testing.expect(x >= 0.99 and x <= @as(f64, @floatFromInt(sector.width)) - 0.99);
                            try testing.expect(y >= 0.99 and y <= @as(f64, @floatFromInt(sector.height)) - 0.99);
                        }
                    }
                }
            }
        }
    }
}

test "stack offsets remain concentric and stop at two layers" {
    const front = layout.makeSector(720, 0.43, layout.span(5), 0, 0, 1);
    const back = layout.makeSector(720, 0.43, layout.span(5), 2, 0, 1);
    try testing.expectApproxEqAbs(@as(f64, 28), back.arc.radii[0] - front.arc.radii[0], 1e-8);
    try testing.expectApproxEqAbs(@as(f64, 28), back.arc.radii[1] - front.arc.radii[1], 1e-8);
    try testing.expectEqualDeep(back, layout.makeSector(720, 0.43, layout.span(5), 100, 0, 1));
}

test "expand progress widens the stack without moving the front layer" {
    const front = layout.makeSector(720, 0.43, layout.span(5), 0, 1, 1);
    const front_idle = layout.makeSector(720, 0.43, layout.span(5), 0, 0, 1);
    try testing.expectEqualDeep(front_idle, front);
    const back_idle = layout.makeSector(720, 0.43, layout.span(5), 2, 0, 1);
    const back_open = layout.makeSector(720, 0.43, layout.span(5), 2, 1, 1);
    try testing.expectApproxEqAbs(@as(f64, 120), back_open.arc.radii[0] - front.arc.radii[0], 1e-8);
    try testing.expect(back_open.arc.radii[0] - front.arc.radii[0] > back_idle.arc.radii[0] - front_idle.arc.radii[0]);
}

test "radial previews fit the full top edge and crop only below it" {
    const arc = layout.span(4);
    const front = layout.makeSector(720, 0, arc, 0, 0, 1);
    const height = layout.previewHeight(front, 0.2);
    try testing.expectApproxEqAbs(front.arc.radii[1] * arc / 0.2, height, 1e-8);
    const depth = front.arc.radii[1] - front.arc.radii[0];
    // A tall window keeps its header: the whole visible band comes from its
    // first tenth, rather than a centered crop around the source's midpoint.
    try testing.expect(depth / height < 0.1);
    for (0..32) |step| {
        const angle = 2 * std.math.pi * @as(f64, @floatFromInt(step)) / 32;
        const rotated = layout.makeSector(720, angle, arc, 0, 0, 1);
        try testing.expectApproxEqAbs(height, layout.previewHeight(rotated, 0.2), 1e-8);
    }
    // Shallow windows retain their natural height; empty space after their
    // bottom is transparent rather than a repeated final row or vertical stretch.
    try testing.expect(layout.previewHeight(front, 10) < depth);
}

test "circular frame shares the exact sector written by Classic at page and rotation boundaries" {
    const t = std.testing;
    const tau = 2 * std.math.pi;
    // Compare the actual previous placement formula at ordinary, fractional
    // and wrapped sample angles with the new shared frame authority.
    for ([_]f64{ 0, 0.33, 0.99, 1 }) |appear| {
        for ([_]f64{ -0.02, 0, 0.31, tau - 0.02 }) |rotation| {
            for ([_]f64{ 0, 0.5, 1.75, 2.99 }) |depth| {
                const frame = layout.Frame.init(640, 19, 1, 9, rotation, 0.7, appear);
                for (8..16) |group| {
                    const expected = layout.makeSector(640, @as(f64, @floatFromInt(group % 8)) * tau / 8 - rotation, layout.span(8), depth, if (group == 9) 0.7 else 0, std.math.clamp((appear - 0.15) / 0.85, 0, 1));
                    try t.expectEqual(expected, frame.place(group, depth).?.sector);
                }
                try t.expect(frame.place(7, depth) == null);
                try t.expect(frame.place(16, depth) == null);
                try t.expect(frame.place(9, 3) == null);
            }
        }
    }
    const last = layout.Frame.init(640, 19, 2, 18, 0, 1, 1);
    try t.expectEqual(@as(usize, 3), last.slots);
    try t.expect(last.place(19, 0) == null);
    try t.expect(layout.Frame.init(640, 19, std.math.maxInt(usize), 18, 0, 1, 1).place(18, 0) == null);
}

test "circular paint hit preserves the frontmost visible sector and rejects hidden stack/page" {
    const t = std.testing;
    const frame = layout.Frame.init(640, 10, 1, 8, 0, 1, 1);
    const front = frame.place(8, 0).?.sector;
    const behind = frame.place(8, 1).?.sector;
    const center_x = @as(f64, @floatFromInt(front.x)) + front.arc.center[0];
    const center_y = @as(f64, @floatFromInt(front.y)) + front.arc.center[1];
    const shared_radius = (behind.arc.radii[0] + front.arc.radii[1]) / 2;
    const x = center_x + front.arc.axis[0] * shared_radius;
    const y = center_y + front.arc.axis[1] * shared_radius;
    try t.expect(layout.contains(front, x, y));
    try t.expect(layout.contains(behind, x, y));
    var hit: layout.Hit = .{};
    hit.consider(frame, 8, 1, 12, x, y);
    hit.consider(frame, 8, 0, 8, x, y);
    hit.consider(frame, 8, 0, 99, x, y); // tie preserves first MRU card
    hit.consider(frame, 0, 0, 77, x, y); // not on the current page
    hit.consider(frame, 8, 3, 66, x, y); // hidden fourth card
    try t.expectEqual(@as(?usize, 8), hit.index);

    // The hub and the gutter belong to neither card.
    try t.expect(!layout.contains(front, center_x, center_y));
    var miss: layout.Hit = .{};
    miss.consider(frame, 8, 0, 8, center_x, center_y);
    miss.consider(frame, 9, 0, 9, center_x, center_y);
    try t.expectEqual(@as(?usize, null), miss.index);
}

test "unified circular frame and hit retain valid Classic paging and stack order" {
    const t = std.testing;
    const pi = std.math.pi;
    const Card = struct { group: usize, depth: f64 };
    for ([_]usize{ 1, 4, 8, 9, 19 }) |groups| {
        for (0..((groups + 7) / 8)) |page| {
            const slots = @min(@as(usize, 8), groups - page * 8);
            const selected = page * 8;
            const cards = [_]Card{ .{ .group = selected, .depth = 1 }, .{ .group = selected, .depth = 0 }, .{ .group = selected, .depth = 0 }, .{ .group = selected, .depth = 3 }, .{ .group = (selected + 1) % groups, .depth = 0.5 } };
            for ([_]f64{ 0, 0.4, pi, -pi }) |rotation| {
                for ([_]f64{ 0, 0.15, 0.4, 1 }) |appear| {
                    const growth = std.math.clamp((appear - 0.15) / 0.85, 0, 1);
                    const frame = layout.Frame.init(640, groups, page, selected, rotation, 0.7, appear);
                    for (0..13) |ix| {
                        for (0..13) |iy| {
                            const x: f64 = @floatFromInt(ix * 50);
                            const y: f64 = @floatFromInt(iy * 50);
                            var expected: ?usize = null;
                            var depth = std.math.inf(f64);
                            var actual: layout.Hit = .{};
                            for (cards, 0..) |card, index| {
                                actual.consider(frame, card.group, card.depth, index, x, y);
                                if (card.group / 8 != page or card.depth >= 3 or card.depth >= depth) continue;
                                const angle = @as(f64, @floatFromInt(card.group % 8)) * (2 * pi) / @as(f64, @floatFromInt(slots)) - rotation;
                                const sector = layout.makeSector(640, angle, layout.span(slots), card.depth, if (card.group == selected) 0.7 else 0, growth);
                                const dx = x - @as(f64, @floatFromInt(sector.x)) - sector.arc.center[0];
                                const dy = y - @as(f64, @floatFromInt(sector.y)) - sector.arc.center[1];
                                const radius = @sqrt(dx * dx + dy * dy);
                                if (radius < sector.arc.radii[0] or radius > sector.arc.radii[1] or radius == 0) continue;
                                if ((dx / radius) * sector.arc.axis[0] + (dy / radius) * sector.arc.axis[1] < sector.arc.half_angle[0] - 1e-9) continue;
                                expected = index;
                                depth = card.depth;
                            }
                            try t.expectEqual(expected, actual.index);
                        }
                    }
                }
            }
        }
    }
}
