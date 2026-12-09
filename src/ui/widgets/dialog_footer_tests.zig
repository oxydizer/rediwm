const std = @import("std");
const footer = @import("dialog_footer.zig");

const Id = enum { ok, cancel, discard, save, skip, merge, rename, close };
const F = footer.Footer(Id);
const area: footer.Rect = .{ .x = 10, .y = 100, .w = 400, .h = 34 };

fn order(actions: []const F.Action, o: footer.Order) [footer.max_actions]?Id {
    var ids: [footer.max_actions]?Id = @splat(null);
    const placed = F.layout(actions, o, area, .{});
    for (placed.displayed(), 0..) |slot, i| ids[i] = slot.action.id;
    return ids;
}

fn expectOrder(actions: []const F.Action, o: footer.Order, expected: []const Id) !void {
    const got = order(actions, o);
    for (expected, 0..) |id, i| try std.testing.expectEqual(@as(?Id, id), got[i]);
    if (expected.len < footer.max_actions) try std.testing.expectEqual(@as(?Id, null), got[expected.len]);
}

const confirmation = [_]F.Action{ .{ .id = .ok, .role = .primary }, .{ .id = .cancel, .role = .cancel } };
const unsaved = [_]F.Action{ .{ .id = .save, .role = .primary }, .{ .id = .discard, .role = .secondary, .destructive = true }, .{ .id = .cancel, .role = .cancel } };

test "both orders place the primary action at the chosen end" {
    try expectOrder(&confirmation, .trailing, &.{ .cancel, .ok });
    try expectOrder(&confirmation, .leading, &.{ .ok, .cancel });
    try expectOrder(&unsaved, .trailing, &.{ .discard, .cancel, .save });
    try expectOrder(&unsaved, .leading, &.{ .save, .discard, .cancel });
    const information = [_]F.Action{.{ .id = .close, .role = .dismiss }};
    try expectOrder(&information, .trailing, &.{.close});
    try expectOrder(&information, .leading, &.{.close});
}

test "footers without a primary keep their declared order, secondaries keep theirs" {
    const conflict = [_]F.Action{
        .{ .id = .skip, .role = .secondary },
        .{ .id = .merge, .role = .secondary },
        .{ .id = .rename, .role = .secondary },
        .{ .id = .cancel, .role = .cancel },
    };
    try expectOrder(&conflict, .trailing, &.{ .skip, .merge, .rename, .cancel });
    try expectOrder(&conflict, .leading, &.{ .skip, .merge, .rename, .cancel });
    var with_primary = conflict;
    with_primary[2].role = .primary;
    try expectOrder(&with_primary, .trailing, &.{ .skip, .merge, .cancel, .rename });
    try expectOrder(&with_primary, .leading, &.{ .rename, .skip, .merge, .cancel });
}

test "absent optional actions take no slot" {
    const conflict = [_]F.Action{
        .{ .id = .skip, .role = .secondary },
        .{ .id = .merge, .role = .secondary, .visible = false },
        .{ .id = .rename, .role = .secondary },
        .{ .id = .cancel, .role = .cancel },
    };
    try expectOrder(&conflict, .trailing, &.{ .skip, .rename, .cancel });
    const placed = F.layout(&conflict, .trailing, area, .{ .arrangement = .fill });
    try std.testing.expect(placed.rect(.merge) == null);
    try std.testing.expectEqual(@as(?footer.Rect, null), placed.declaredRect(1));
    try std.testing.expect(placed.declaredRect(3) != null);
}

fn expectSane(placed: F.Layout, bounds: footer.Rect) !void {
    const slots = placed.displayed();
    for (slots, 0..) |slot, i| {
        const r = slot.rect;
        try std.testing.expect(r.w > 0 and r.h > 0);
        try std.testing.expect(std.math.isFinite(r.x) and std.math.isFinite(r.y));
        try std.testing.expect(r.x >= bounds.x - 0.001 and r.y >= bounds.y - 0.001);
        try std.testing.expect(r.x + r.w <= bounds.x + bounds.w + 0.001);
        try std.testing.expect(r.y + r.h <= bounds.y + bounds.h + 0.001);
        for (slots[i + 1 ..]) |other| {
            const o = other.rect;
            const apart = r.x + r.w <= o.x + 0.001 or o.x + o.w <= r.x + 0.001 or r.y + r.h <= o.y + 0.001 or o.y + o.h <= r.y + 0.001;
            try std.testing.expect(apart);
        }
    }
}

test "geometry: one to four actions, every arrangement, no overlap or overflow" {
    const ids = [_]Id{ .skip, .merge, .rename, .cancel };
    for (1..5) |count| {
        var actions: [4]F.Action = undefined;
        for (0..count) |i| actions[i] = .{ .id = ids[i], .role = if (i == count - 1 and count > 1) .cancel else .secondary, .width = 70 + @as(f32, @floatFromInt(i)) * 40 };
        if (count > 1) actions[0].role = .primary;
        for ([_]footer.Order{ .trailing, .leading }) |o| {
            for ([_]footer.Arrangement{ .compact, .fill }) |arrangement| {
                const placed = F.layout(actions[0..count], o, area, .{ .arrangement = arrangement });
                try std.testing.expectEqual(count, placed.len);
                try expectSane(placed, area);
            }
            const tall: footer.Rect = .{ .x = 0, .y = 0, .w = 200, .h = 4 * 34 + 3 * 8 };
            const stacked = F.layout(actions[0..count], o, tall, .{ .arrangement = .stacked });
            try expectSane(stacked, tall);
        }
    }
}

test "compact is right-aligned with natural widths and falls back to fill" {
    const actions = [_]F.Action{ .{ .id = .ok, .role = .primary, .width = 120 }, .{ .id = .cancel, .role = .cancel, .width = 60 } };
    const placed = F.layout(&actions, .trailing, area, .{});
    const ok = placed.rect(.ok).?;
    const cancel = placed.rect(.cancel).?;
    try std.testing.expectEqual(area.x + area.w, ok.x + ok.w);
    try std.testing.expectEqual(@as(f32, 120), ok.w);
    try std.testing.expectEqual(@as(f32, 80), cancel.w); // min_width floor
    try std.testing.expectEqual(ok.x - 8, cancel.x + cancel.w);
    // Long translations that overflow share the row equally.
    const long = [_]F.Action{ .{ .id = .ok, .role = .primary, .width = 300 }, .{ .id = .cancel, .role = .cancel, .width = 250 } };
    const narrow = F.layout(&long, .leading, area, .{});
    try expectSane(narrow, area);
    try std.testing.expectApproxEqAbs(narrow.rect(.ok).?.w, narrow.rect(.cancel).?.w, 0.001);
    try std.testing.expect(narrow.rect(.ok).?.x < narrow.rect(.cancel).?.x);
}

test "empty or degenerate areas yield no slots" {
    try std.testing.expectEqual(@as(u8, 0), F.layout(&confirmation, .trailing, .{ .x = 0, .y = 0, .w = 0, .h = 34 }, .{}).len);
    try std.testing.expectEqual(@as(u8, 0), F.layout(&confirmation, .trailing, .{ .x = 0, .y = 0, .w = 100, .h = -1 }, .{}).len);
    try std.testing.expectEqual(@as(u8, 0), F.layout(&confirmation, .trailing, .{ .x = 0, .y = 0, .w = std.math.nan(f32), .h = 10 }, .{}).len);
}

test "every displayed button hits its own action in both orders" {
    for ([_]footer.Order{ .trailing, .leading }) |o| {
        for ([_]footer.Arrangement{ .compact, .fill }) |arrangement| {
            const placed = F.layout(&unsaved, o, area, .{ .arrangement = arrangement });
            for (placed.displayed()) |slot| {
                const r = slot.rect;
                try std.testing.expectEqual(@as(?Id, slot.action.id), placed.hit(r.x + r.w / 2, r.y + r.h / 2));
                try std.testing.expectEqual(@as(?Id, slot.action.id), placed.hit(r.x, r.y));
                try std.testing.expectEqual(unsaved[slot.declared].id, slot.action.id);
            }
            // The gap belongs to nobody.
            const first = placed.displayed()[0].rect;
            try std.testing.expectEqual(@as(?Id, null), placed.hit(first.x + first.w + 2, first.y + 1));
        }
    }
}

test "disabled actions are shown but cannot be hit, focused or chosen by keys" {
    var actions = unsaved;
    actions[0].enabled = false; // Save
    const placed = F.layout(&actions, .trailing, area, .{});
    const save = placed.rect(.save).?;
    try std.testing.expectEqual(@as(?Id, null), placed.hit(save.x + 1, save.y + 1));
    try std.testing.expectEqual(Id.save, placed.slotAt(save.x + 1, save.y + 1).?.action.id);
    try std.testing.expectEqual(@as(?Id, null), F.enterAction(&actions, .save));
    try std.testing.expectEqual(@as(?Id, .discard), placed.next(.cancel, false));
    try std.testing.expectEqual(@as(?Id, .cancel), placed.next(.discard, true));
    try std.testing.expectEqual(@as(?Id, .cancel), placed.next(.discard, false));
}

test "Tab follows the displayed order" {
    const trailing = F.layout(&unsaved, .trailing, area, .{});
    try std.testing.expectEqual(@as(?Id, .discard), trailing.next(null, false));
    try std.testing.expectEqual(@as(?Id, .cancel), trailing.next(.discard, false));
    try std.testing.expectEqual(@as(?Id, .save), trailing.next(.cancel, false));
    try std.testing.expectEqual(@as(?Id, .discard), trailing.next(.save, false));
    try std.testing.expectEqual(@as(?Id, .save), trailing.next(null, true));
    const leading = F.layout(&unsaved, .leading, area, .{});
    try std.testing.expectEqual(@as(?Id, .save), leading.next(null, false));
    try std.testing.expectEqual(@as(?Id, .discard), leading.next(.save, false));
    try std.testing.expectEqual(@as(?Id, .cancel), leading.next(null, true));
}

test "Enter and Escape are declared, never positional" {
    const delete = [_]F.Action{ .{ .id = .ok, .role = .primary, .destructive = true }, .{ .id = .cancel, .role = .cancel } };
    for ([_]footer.Order{ .trailing, .leading }) |_| {
        try std.testing.expectEqual(@as(?Id, null), F.enterAction(&delete, null));
        try std.testing.expectEqual(@as(?Id, .cancel), F.enterAction(&delete, .cancel));
        try std.testing.expectEqual(@as(?Id, .cancel), F.escapeAction(&delete));
    }
    const information = [_]F.Action{.{ .id = .close, .role = .dismiss }};
    try std.testing.expectEqual(@as(?Id, .close), F.escapeAction(&information));
    const no_cancel = [_]F.Action{.{ .id = .ok, .role = .primary }};
    try std.testing.expectEqual(@as(?Id, null), F.escapeAction(&no_cancel));
}

test "a press on Cancel followed by a reorder and a release over Delete runs nothing" {
    const delete = [_]F.Action{ .{ .id = .ok, .role = .primary, .destructive = true }, .{ .id = .cancel, .role = .cancel } };
    const before = F.layout(&delete, .trailing, area, .{ .arrangement = .fill });
    const cancel = before.rect(.cancel).?;
    var press: F.Press = .{};
    try std.testing.expectEqual(@as(?Id, .cancel), press.begin(&before, cancel.x + 4, cancel.y + 4));
    // The preference flips while the button is held: Delete is now where
    // Cancel was.
    const after = F.layout(&delete, .leading, area, .{ .arrangement = .fill });
    try std.testing.expectEqual(@as(?Id, .ok), after.hit(cancel.x + 4, cancel.y + 4));
    try std.testing.expectEqual(@as(?Id, null), press.release(&after, cancel.x + 4, cancel.y + 4));
    try std.testing.expect(!press.active());
    // Even a host that forgot to compare orders cannot redirect: identity
    // must match under the pointer.
    press = .{ .id = .cancel, .order = .leading };
    try std.testing.expectEqual(@as(?Id, null), press.release(&after, cancel.x + 4, cancel.y + 4));
    // An ordinary press and release still activates.
    try std.testing.expectEqual(@as(?Id, .cancel), press.begin(&before, cancel.x + 4, cancel.y + 4));
    try std.testing.expectEqual(@as(?Id, .cancel), press.release(&before, cancel.x + 6, cancel.y + 6));
    // Releasing elsewhere drops it.
    _ = press.begin(&before, cancel.x + 4, cancel.y + 4);
    try std.testing.expectEqual(@as(?Id, null), press.release(&before, -50, -50));
}

test "bounds cover every slot for damage" {
    const placed = F.layout(&unsaved, .leading, area, .{});
    const b = placed.bounds().?;
    for (placed.displayed()) |slot| {
        try std.testing.expect(slot.rect.x >= b.x and slot.rect.x + slot.rect.w <= b.x + b.w + 0.001);
    }
    try std.testing.expect(F.layout(&unsaved, .leading, .{ .x = 0, .y = 0, .w = 0, .h = 0 }, .{}).bounds() == null);
}
