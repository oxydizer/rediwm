//! Cover-flow geometry: where each window's card is drawn for a scroll
//! position. A card is a flat rectangle standing on a floor, turned about its
//! vertical axis and seen through a pinhole camera at eye level. Neighbours
//! turn their side nearer the selection away from the viewer, so their outer
//! sides stand tall and the row narrows toward the middle, as in iTunes; the
//! projection is a quad whose left and right sides stay vertical, which is
//! what the output pass draws (`scene_cover_flow.h`). Pure: no compositor
//! imports, so `zig test` runs it alone.
const std = @import("std");

pub const Box = struct { x: f64, y: f64, width: f64, height: f64 };

/// The row's frame on screen, derived from the area it fills (`stage`).
pub const Stage = struct {
    /// Straight ahead: the row's middle and the height of the eye.
    center_x: f64,
    eye_y: f64,
    /// The largest card a window gets: the box its shape is fitted into.
    card_width: f64,
    card_height: f64,
    /// Cards fade out as their outer side crosses these.
    min_x: f64,
    max_x: f64,
};

/// The selected card faces the viewer. Neighbours turn by `angle`, their
/// middles `recess` further back, which brings their outer sides level with
/// the selected card. The first tucks its inner side `tuck` behind the
/// selected card's side and each next one stands `stride` further out,
/// overlapping like records in a crate. All lengths in card widths.
const angle = 65.0 * std.math.pi / 180.0;
const tuck = 0.02;
const stride = 0.2;
const recess = 0.45;
const camera_distance = 2.6;

/// Across an output: the selected card about a third of the width, which
/// leaves room for three neighbours a side, and the eye a little above the
/// middle so the reflections and the label have room below.
pub fn stage(area: Box) Stage {
    const card_height = area.height * 0.42;
    return .{
        .center_x = area.x + area.width / 2,
        .eye_y = area.y + area.height * 0.42,
        .card_width = @min(area.width * 0.32, card_height * 1.78),
        .card_height = card_height,
        .min_x = area.x + area.width * 0.02,
        .max_x = area.x + area.width * 0.98,
    };
}

pub const Size = struct { width: f64, height: f64 };

/// A window's card: its shape fitted into the stage's card box.
pub fn fit(area: Stage, window_width: f64, window_height: f64) Size {
    if (!(window_width > 0) or !(window_height > 0)) return .{ .width = area.card_width, .height = area.card_height };
    const factor = @min(area.card_width / window_width, area.card_height / window_height);
    return .{ .width = window_width * factor, .height = window_height * factor };
}

/// A card as drawn, in the stage's coordinates (`scene_cover_flow.h`).
pub const Quad = struct {
    left: f64,
    right: f64,
    left_top: f64,
    left_bottom: f64,
    right_top: f64,
    right_bottom: f64,
    /// Where eye level crosses the card, in its height (0 top, 1 bottom).
    vanish: f32,
    /// Paint order: deeper cards are drawn first.
    depth: f32,
    /// Fades the cards that leave the row's ends.
    opacity: f32,

    /// Whether a point lies on the card.
    pub fn contains(quad: Quad, x: f64, y: f64) bool {
        if (!(quad.right > quad.left) or x < quad.left or x >= quad.right) return false;
        const along = (x - quad.left) / (quad.right - quad.left);
        const top = quad.left_top + (quad.right_top - quad.left_top) * along;
        const bottom = quad.left_bottom + (quad.right_bottom - quad.left_bottom) * along;
        return y >= top and y < bottom;
    }
};

/// The card `offset` cards from the selection (negative: to its left; the
/// scroll animation makes it fractional), of flat size `size`. `focus_width`
/// is the selected card's width (blended between two while scrolling): the
/// row opens around it, so a narrow window leaves no gap beside it.
pub fn place(area: Stage, offset: f64, size: Size, focus_width: f64) Quad {
    const card_width = area.card_width;
    const distance = camera_distance * card_width;
    const amount = @min(@abs(offset), 1);
    const side: f64 = if (offset < 0) -1 else 1;
    // A card on the right turns its left side away and its right side
    // toward the viewer; a card on the left the reverse.
    const turn = -side * angle * amount;
    // Every neighbour's middle is where a full-width card's would be, so the
    // steps along the row stay even whatever the windows' shapes. The first
    // one's inner side, far back, lands just behind the selected card's side.
    const target = focus_width / 2 - tuck * card_width;
    const first = firstMiddle(target, card_width / 2, card_width, distance);
    // A narrower first neighbour moves in by what it lacks, so its inner side
    // still meets the selection; by the second card the steps are even again.
    const blend = if (@abs(offset) <= 1) amount else @max(0, 2 - @abs(offset));
    const inward = (first - firstMiddle(target, size.width / 2, card_width, distance)) * blend;
    const center = side * (amount * first + @max(@abs(offset) - 1, 0) * stride * card_width - inward);
    const back = card_width * recess * amount;
    // Every card stands on the floor, eye level halfway up the largest.
    const floor = area.card_height / 2;
    var edges: [2]struct { x: f64, top: f64, bottom: f64 } = undefined;
    for (&edges, [_]f64{ -0.5, 0.5 }) |*edge, along| {
        const local_x = along * size.width;
        const x = center + local_x * @cos(turn);
        const depth = back + local_x * @sin(turn);
        const k = distance / (distance + depth);
        edge.* = .{ .x = area.center_x + x * k, .top = area.eye_y + (floor - size.height) * k, .bottom = area.eye_y + floor * k };
    }
    // Beyond the row's ends the outer side has left the frame: fade over most
    // of a stride.
    const outer = if (offset < 0) area.min_x - edges[0].x else edges[1].x - area.max_x;
    const fade = stride * card_width * 0.8;
    const opacity = if (offset == 0) 1 else std.math.clamp(1 - outer / fade, 0, 1);
    return .{
        .left = edges[0].x,
        .right = edges[1].x,
        .left_top = edges[0].top,
        .left_bottom = edges[0].bottom,
        .right_top = edges[1].top,
        .right_bottom = edges[1].bottom,
        .vanish = @floatCast(1 - floor / @max(size.height, 1e-6)),
        .depth = @floatCast(@abs(offset)),
        .opacity = @floatCast(opacity),
    };
}

/// Where the first neighbour's middle goes, for a card `half` wide on each
/// side, so that its inner side, turned away, lands at `target` on screen.
fn firstMiddle(target: f64, half: f64, card_width: f64, distance: f64) f64 {
    return target * (distance + recess * card_width + half * @sin(angle)) / distance + half * @cos(angle);
}

test {
    _ = @import("cover_flow_layout_tests.zig");
}
