//! Backend-neutral thumbnail geometry, extracted from Classic's live
//! switcher. This module has no capture or surface ownership authority.
const std = @import("std");
pub const Size = struct { width: i32, height: i32 };
pub const Rect = @import("desktop_model").geometry.Rect;
pub const Source = @import("desktop_model").geometry.FRect;
pub const Placement = struct { left: i32, top: i32, right: i32, bottom: i32, crop: Source };
pub const Fitted = struct { width: i32, height: i32, aspect: f32 };
pub const max_cards = 8;
pub const max_depth = 8;
pub const max_layers = 32;

/// Integer coverage wholly inside a laid-out logical widget, as Classic's
/// preview cards already use. Reject malformed dimensions rather than
/// constructing a preview which can escape the retained panel.
pub fn inwardRect(x: f32, y: f32, w: f32, h: f32, inset: i32) ?Rect {
    if (!std.math.isFinite(x) or !std.math.isFinite(y) or
        !std.math.isFinite(w) or !std.math.isFinite(h) or w <= 0 or h <= 0 or inset < 0) return null;
    const left = @ceil(x);
    const top = @ceil(y);
    const right = @floor(x + w);
    const bottom = @floor(y + h);
    for ([_]f32{ left, top, right, bottom }) |edge| {
        // Widen the f32 coordinate before comparing with exact integer bounds.
        // At this magnitude f32 cannot represent every integer.
        const wide: f64 = edge;
        if (!std.math.isFinite(edge) or wide < -2147483000 or wide > 2147483000) return null;
    }
    const l = @as(i64, @intFromFloat(left)) + inset;
    const t = @as(i64, @intFromFloat(top)) + inset;
    const width = @as(i64, @intFromFloat(right)) - l - inset;
    const height = @as(i64, @intFromFloat(bottom)) - t - inset;
    if (width <= 0 or height <= 0) return null;
    return .{
        .x = std.math.cast(i32, l) orelse return null,
        .y = std.math.cast(i32, t) orelse return null,
        .width = std.math.cast(i32, width) orelse return null,
        .height = std.math.cast(i32, height) orelse return null,
    };
}

pub fn intersection(a: Rect, b: Rect) ?Rect {
    return a.intersection(b);
}

pub fn contains(outer: Rect, inner: Rect) bool {
    return outer.containsRect(inner);
}

test "inward preview slot and full visibility preserve fractional card edges" {
    const t = std.testing;
    const slot = inwardRect(6.25, 10.25, 30.5, 28.5, 2).?;
    try t.expectEqual(Rect{ .x = 9, .y = 13, .width = 25, .height = 23 }, slot);
    try t.expect(contains(.{ .x = 0, .y = 0, .width = 40, .height = 40 }, slot));
    try t.expect(!contains(.{ .x = 0, .y = 14, .width = 40, .height = 40 }, slot));
    try t.expect(!contains(.{ .x = 0, .y = 0, .width = 33, .height = 40 }, slot));
    try t.expect(inwardRect(0, 0, 3, 3, 2) == null);
    try t.expect(inwardRect(2147483648.0, 0, 256, 20, 0) == null);
    try t.expect(inwardRect(-2147483648.0, 0, 256, 20, 0) == null);
    try t.expect(inwardRect(2147482880.0, 0, 256, 20, 0) == null);
    try t.expectEqual(Rect{ .x = 2147482624, .y = 0, .width = 256, .height = 20 }, inwardRect(2147482624.0, 0, 256, 20, 0).?);
}

/// Size a Classic linear preview within its existing 208x140 logical slot.
pub fn fit(sw: f32, sh: f32) ?Fitted {
    return fitWithin(sw, sh, 208, 140);
}

/// The same aspect-preserving fit for other live preview consumers.
pub fn fitWithin(sw: f32, sh: f32, max_w: i32, max_h: i32) ?Fitted {
    if (!std.math.isFinite(sw) or !std.math.isFinite(sh) or sw <= 0 or sh <= 0 or max_w <= 0 or max_h <= 0) return null;
    // Shell preview boxes are at most a few thousand pixels. The bound also
    // prevents f32 rounding above the i32 conversion range.
    if (max_w > 32768 or max_h > 32768) return null;
    const factor = @min(@as(f32, @floatFromInt(max_w)) / sw, @as(f32, @floatFromInt(max_h)) / sh);
    const aspect = sw / sh;
    if (!std.math.isFinite(factor) or !std.math.isFinite(aspect)) return null;
    return .{
        .aspect = aspect,
        .width = @max(1, @as(i32, @intFromFloat(@round(sw * factor)))),
        .height = @max(1, @as(i32, @intFromFloat(@round(sh * factor)))),
    };
}

/// Scale each clipped edge, then round it exactly once, so adjacent
/// subsurfaces share an edge even when the thumbnail is at fractional scale.
/// Crop in source-buffer coordinates using the actual committed viewport.
pub fn placement(root: Size, layer: Rect, source: Source, preview: Size) ?Placement {
    if (root.width <= 0 or root.height <= 0 or layer.width <= 0 or layer.height <= 0 or preview.width <= 0 or preview.height <= 0) return null;
    if (!std.math.isFinite(source.x) or !std.math.isFinite(source.y) or !std.math.isFinite(source.width) or !std.math.isFinite(source.height) or source.width <= 0 or source.height <= 0) return null;
    const fx = @as(f64, @floatFromInt(preview.width)) / @as(f64, @floatFromInt(root.width));
    const fy = @as(f64, @floatFromInt(preview.height)) / @as(f64, @floatFromInt(root.height));
    // Widen before addition for malicious or retired surface geometry.
    const x1 = @max(layer.x, 0);
    const y1 = @max(layer.y, 0);
    const x2 = @min(@as(i64, layer.x) + layer.width, root.width);
    const y2 = @min(@as(i64, layer.y) + layer.height, root.height);
    if (x2 <= x1 or y2 <= y1) return null;
    const left: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(x1)) * fx));
    const top: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(y1)) * fy));
    const right: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(x2)) * fx));
    const bottom: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(y2)) * fy));
    if (right <= left or bottom <= top) return null;
    const w: f64 = @floatFromInt(layer.width);
    const h: f64 = @floatFromInt(layer.height);
    return .{ .left = left, .top = top, .right = right, .bottom = bottom, .crop = .{
        .x = source.x + source.width * @as(f64, @floatFromInt(@as(i64, x1) - layer.x)) / w,
        .y = source.y + source.height * @as(f64, @floatFromInt(@as(i64, y1) - layer.y)) / h,
        .width = source.width * @as(f64, @floatFromInt(x2 - x1)) / w,
        .height = source.height * @as(f64, @floatFromInt(y2 - y1)) / h,
    } };
}

/// The part of a placed layer inside `visible`, which is in the coordinates of
/// the placement. The picture keeps its scale; what is outside is cut away.
pub fn clipped(at: Placement, visible: Rect) ?Placement {
    const whole: Rect = .{ .x = at.left, .y = at.top, .width = at.right - at.left, .height = at.bottom - at.top };
    const part = whole.intersection(visible) orelse return null;
    if (std.meta.eql(part, whole)) return at;
    const sx = at.crop.width / @as(f64, @floatFromInt(whole.width));
    const sy = at.crop.height / @as(f64, @floatFromInt(whole.height));
    return .{ .left = part.x, .top = part.y, .right = part.x + part.width, .bottom = part.y + part.height, .crop = .{
        .x = at.crop.x + sx * @as(f64, @floatFromInt(part.x - whole.x)),
        .y = at.crop.y + sy * @as(f64, @floatFromInt(part.y - whole.y)),
        .width = sx * @as(f64, @floatFromInt(part.width)),
        .height = sy * @as(f64, @floatFromInt(part.height)),
    } };
}

test "a preview cut by its viewport keeps its scale and shows the same place" {
    const t = std.testing;
    const at: Placement = .{ .left = 10, .top = 20, .right = 110, .bottom = 70, .crop = .{ .x = 4, .y = 6, .width = 200, .height = 100 } };
    try t.expectEqual(at, clipped(at, .{ .x = 0, .y = 0, .width = 500, .height = 500 }).?);
    try t.expectEqual(Placement{ .left = 10, .top = 45, .right = 90, .bottom = 70, .crop = .{ .x = 4, .y = 56, .width = 160, .height = 50 } }, clipped(at, .{ .x = -5, .y = 45, .width = 95, .height = 300 }).?);
    try t.expect(clipped(at, .{ .x = 0, .y = 70, .width = 500, .height = 10 }) == null);
    try t.expect(clipped(at, .{ .x = 0, .y = -100, .width = 500, .height = 120 }) == null);
}

test "Classic linear preview fit preserves 208 by 140 bounds and aspect" {
    const t = std.testing;
    try t.expectEqual(Fitted{ .width = 208, .height = 117, .aspect = 1920.0 / 1080.0 }, fit(1920, 1080).?);
    try t.expectEqual(Fitted{ .width = 79, .height = 140, .aspect = 1080.0 / 1920.0 }, fit(1080, 1920).?);
    try t.expectEqual(Fitted{ .width = 140, .height = 140, .aspect = 1 }, fit(128, 128).?);
    try t.expect(fit(0, 100) == null);
    try t.expect(fit(std.math.inf(f32), 100) == null);
    try t.expectEqual(Fitted{ .width = 120, .height = 60, .aspect = 2 }, fitWithin(400, 200, 120, 100).?);
    try t.expect(fitWithin(100, 100, 0, 100) == null);
}

test "Classic thumbnail crops negative subsurface offset and viewport source" {
    const t = std.testing;
    const at = placement(.{ .width = 100, .height = 60 }, .{ .x = -20, .y = 40, .width = 80, .height = 40 }, .{ .x = 8, .y = 12, .width = 160, .height = 80 }, .{ .width = 125, .height = 75 }).?;
    try t.expectEqual(Placement{ .left = 0, .top = 50, .right = 75, .bottom = 75, .crop = .{ .x = 48, .y = 12, .width = 120, .height = 40 } }, at);
}

test "adjacent odd size subsurfaces share fractional thumbnail edge" {
    const t = std.testing;
    const root: Size = .{ .width = 101, .height = 77 };
    const a = placement(root, .{ .x = 0, .y = 0, .width = 51, .height = 77 }, .{ .x = 0, .y = 0, .width = 51, .height = 77 }, .{ .width = 125, .height = 95 }).?;
    const b = placement(root, .{ .x = 51, .y = 0, .width = 50, .height = 77 }, .{ .x = 0, .y = 0, .width = 50, .height = 77 }, .{ .width = 125, .height = 95 }).?;
    try t.expectEqual(a.right, b.left);
    try t.expectEqual(@as(i32, 125), b.right);
    try t.expectEqual(@as(i32, 95), b.bottom);
}

test "nonintersection and malformed geometry do not become preview pixels" {
    const root: Size = .{ .width = 100, .height = 100 };
    const src: Source = .{ .x = 0, .y = 0, .width = 30, .height = 20 };
    const to: Size = .{ .width = 125, .height = 125 };
    try std.testing.expect(placement(root, .{ .x = std.math.maxInt(i32), .y = 0, .width = 30, .height = 20 }, src, to) == null);
    try std.testing.expect(placement(root, .{ .x = -60, .y = 0, .width = 30, .height = 20 }, src, to) == null);
    try std.testing.expect(placement(root, .{ .x = 0, .y = 0, .width = 30, .height = 20 }, src, .{ .width = 0, .height = 125 }) == null);
}

pub fn aspectFit(w: i32, h: i32, max_w: i32, max_h: i32) Rect {
    const scale = @min(@as(f64, @floatFromInt(max_w)) / @as(f64, @floatFromInt(w)), @as(f64, @floatFromInt(max_h)) / @as(f64, @floatFromInt(h)));
    const width = @max(1, @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(w)) * scale))));
    const height = @max(1, @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(h)) * scale))));
    return .{ .x = @divTrunc(max_w - width, 2), .y = @divTrunc(max_h - height, 2), .width = width, .height = height };
}

/// Reveal an intersection in node-local coordinates, exactly as Classic's scene adapter does.
pub fn revealClip(dst: Rect, visible: Rect) ?Rect {
    return if (std.meta.eql(visible, dst)) null else .{
        .x = visible.x - dst.x,
        .y = visible.y - dst.y,
        .width = visible.width,
        .height = visible.height,
    };
}

pub const taskbar_pad: f32 = 8;
pub const taskbar_title_height = 24;
pub const max_start_visible = 12;

pub fn taskbarNatural(content_size: [2]f32, show_title: bool) [2]f32 {
    return .{ content_size[0] + 2 * taskbar_pad, content_size[1] + 2 * taskbar_pad + (if (show_title) @as(f32, taskbar_title_height) else 0) };
}
pub fn taskbarRoom(width: i32, height: i32) bool {
    return width >= 2 * @as(i32, @intFromFloat(taskbar_pad)) + 8 and height >= 2 * @as(i32, @intFromFloat(taskbar_pad)) + 8;
}

/// The whole visible preview during projection. The presenter retains reveal clipping.
pub fn taskbarContent(shown: [4]i32, final_width: i32, show_title: bool, stack_width: i32, stack_height: i32, visible: bool) ?[4]i32 {
    const shrink = if (final_width > 0) @as(f32, @floatFromInt(shown[2])) / @as(f32, @floatFromInt(final_width)) else 1;
    const inset = taskbar_pad * shrink;
    const inner_w = @as(f32, @floatFromInt(shown[2])) - 2 * inset;
    const title: i32 = if (show_title) @intFromFloat(@round(taskbar_title_height * shrink)) else 0;
    const inner_h = @as(f32, @floatFromInt(shown[3] - title)) - 2 * inset;
    if (!visible or inner_w < 1 or inner_h < 1 or stack_width <= 0 or stack_height <= 0) return null;
    const scale_fit = @min(inner_w / @as(f32, @floatFromInt(stack_width)), inner_h / @as(f32, @floatFromInt(stack_height)));
    const pw: i32 = @max(1, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(stack_width)) * scale_fit))));
    const ph: i32 = @max(1, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(stack_height)) * scale_fit))));
    const x = shown[0] + @divTrunc(shown[2] - pw, 2);
    const y = shown[1] + @divTrunc(shown[3] + title - ph, 2);
    return .{ x, y, pw, ph };
}

pub const Claim = union(enum) { reuse: usize, vacant: usize, create, full };
/// Preserve a visible card's slot before looking for an empty or new one.
pub fn claim(slots: anytype, id: u64) Claim {
    for (slots, 0..) |slot, index| if (slot.id == id and !slot.used) return .{ .reuse = index };
    for (slots, 0..) |slot, index| if (slot.id == null) return .{ .vacant = index };
    return if (slots.len < max_start_visible) .create else .full;
}
pub fn stillVisible(visible: anytype, id: u64) bool {
    for (visible) |card| if (card.id == id) return true;
    return false;
}

test "Start fit and partial-card crop keep actual geometry" {
    const Box = Rect;
    try std.testing.expectEqualDeep(Box{ .x = 20, .y = 0, .width = 160, .height = 90 }, aspectFit(1920, 1080, 200, 90));
    try std.testing.expectEqualDeep(Box{ .x = 75, .y = 0, .width = 50, .height = 100 }, aspectFit(500, 1000, 200, 100));
    const card: Box = .{ .x = 10, .y = 10, .width = 200, .height = 148 };
    const viewport: Box = .{ .x = 5, .y = 30, .width = 210, .height = 55 };
    const visible = intersection(card, viewport).?;
    try std.testing.expectEqualDeep(Box{ .x = 0, .y = 20, .width = 200, .height = 55 }, revealClip(card, visible).?);
    try std.testing.expect(revealClip(card, card) == null);
    try std.testing.expectEqualDeep(Box{ .x = 8, .y = 10, .width = 187, .height = 86 }, inwardRect(1.25, 3.8, 199.9, 98.8, 6).?);
}

test "taskbar preview projects with proportional padding and optional title" {
    try std.testing.expectEqual([2]f32{ 816, 640 }, taskbarNatural(.{ 800, 600 }, true));
    try std.testing.expect(!taskbarRoom(23, 100));
    try std.testing.expect(taskbarRoom(24, 24));
    try std.testing.expectEqual([4]i32{ 13, 56, 284, 160 }, taskbarContent(.{ 5, 20, 300, 208 }, 300, true, 1920, 1080, true).?);
    try std.testing.expect(taskbarContent(.{ 5, 20, 300, 208 }, 300, true, 1920, 1080, false) == null);
    try std.testing.expect(taskbarContent(.{ 0, 0, 0, 0 }, 300, false, 1920, 1080, false) == null);
}

test "visible Start previews keep live slot identity under the cap" {
    const S = struct { id: ?u64 = null, used: bool = false };
    const slots = [_]S{ .{}, .{ .id = 20 }, .{ .id = 10, .used = true } };
    try std.testing.expectEqualDeep(Claim{ .reuse = 1 }, claim(&slots, 20));
    try std.testing.expectEqualDeep(Claim{ .vacant = 0 }, claim(&slots, 10));
    const full: [max_start_visible]S = @splat(.{ .id = 10, .used = true });
    try std.testing.expectEqualDeep(Claim.full, claim(&full, 20));
    try std.testing.expectEqualDeep(Claim.create, claim(@as([]const S, &.{}), 20));
    try std.testing.expect(stillVisible(&[_]struct { id: u64 }{ .{ .id = 10 }, .{ .id = 20 } }, 20));
}

test "Classic f64 aspect-fit and clipped crop remain exact" {
    const t = std.testing;
    var checks: usize = 0;
    for (1..129) |w| for (1..129) |h| {
        const scale = @min(200.0 / @as(f64, @floatFromInt(w)), 90.0 / @as(f64, @floatFromInt(h)));
        const width = @max(1, @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(w)) * scale))));
        const height = @max(1, @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(h)) * scale))));
        try t.expectEqual(Rect{ .x = @divTrunc(200 - width, 2), .y = @divTrunc(90 - height, 2), .width = width, .height = height }, aspectFit(@intCast(w), @intCast(h), 200, 90));
        checks += 1;
    };
    for ([_]i32{ -150, -21, 0, 15, 88, 120 }) |x| for ([_]i32{ -100, -15, 0, 13, 78, 105 }) |y| for ([_]i32{ 23, 101, 150 }) |w| for ([_]i32{ 19, 79, 120 }) |h| {
        const root: Size = .{ .width = 100, .height = 80 };
        const layer: Rect = .{ .x = x, .y = y, .width = w, .height = h };
        const source: Source = .{ .x = 5, .y = 7, .width = @as(f64, @floatFromInt(w)) * 2, .height = @as(f64, @floatFromInt(h)) * 2 };
        const out: Size = .{ .width = 125, .height = 97 };
        const x1 = @max(x, 0);
        const y1 = @max(y, 0);
        const x2 = @min(x + w, root.width);
        const y2 = @min(y + h, root.height);
        const fx = @as(f64, @floatFromInt(out.width)) / @as(f64, @floatFromInt(root.width));
        const fy = @as(f64, @floatFromInt(out.height)) / @as(f64, @floatFromInt(root.height));
        const l: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(x1)) * fx));
        const r: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(x2)) * fx));
        const top: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(y1)) * fy));
        const bottom: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(y2)) * fy));
        const expected: ?Placement = if (r <= l or bottom <= top) null else .{ .left = l, .top = top, .right = r, .bottom = bottom, .crop = .{
            .x = source.x + source.width * @as(f64, @floatFromInt(x1 - x)) / @as(f64, @floatFromInt(w)),
            .y = source.y + source.height * @as(f64, @floatFromInt(y1 - y)) / @as(f64, @floatFromInt(h)),
            .width = source.width * @as(f64, @floatFromInt(x2 - x1)) / @as(f64, @floatFromInt(w)),
            .height = source.height * @as(f64, @floatFromInt(y2 - y1)) / @as(f64, @floatFromInt(h)),
        } };
        try t.expectEqualDeep(expected, placement(root, layer, source, out));
        checks += 1;
    };
    try t.expectEqual(@as(usize, 16708), checks);
}
