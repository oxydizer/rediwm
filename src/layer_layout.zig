//! Shared layer-shell geometry. Callers supply the resolved exclusive edge
//! and pass the same usable box from one panel to the next.
const std = @import("std");

pub const Box = extern struct { x: i32, y: i32, width: i32, height: i32 };
pub const Request = extern struct {
    width: u32,
    height: u32,
    anchor: u32,
    edge: u32,
    zone: i32,
    top: i32,
    right: i32,
    bottom: i32,
    left: i32,
};

const top = 1;
const bottom = 2;
const left = 4;
const right = 8;

fn axis(start: i32, extent: i32, desired: u32, leading: i32, trailing: i32, first: bool, last: bool) struct { i32, i32 } {
    if (desired == 0) {
        const span = std.math.clamp(@as(i64, extent) - leading - trailing, 1, std.math.maxInt(i32));
        return .{ start +% leading, @intCast(span) };
    }
    const size: i32 = @bitCast(desired);
    if (first == last) return .{ start +% @divTrunc(extent, 2) -% @divTrunc(size, 2), size };
    return .{ if (first) start +% leading else start +% extent -% size -% trailing, size };
}

pub fn place(full: anytype, usable: *@TypeOf(full), request: Request, mapped: bool) @TypeOf(full) {
    const bounds = if (request.zone == -1) full else usable.*;
    const anchor = request.anchor;
    const x, const width = axis(bounds.x, bounds.width, request.width, request.left, request.right, anchor & left != 0, anchor & right != 0);
    const y, const height = axis(bounds.y, bounds.height, request.height, request.top, request.bottom, anchor & top != 0, anchor & bottom != 0);
    if (mapped and request.zone > 0) {
        const edge = request.edge;
        if (edge & (top | bottom) != 0) {
            const reserve = std.math.clamp(request.zone +| (if (edge & top != 0) request.top else request.bottom), 0, @max(0, usable.height - 1));
            if (edge & top != 0) usable.y +|= reserve;
            usable.height -= reserve;
        } else if (edge & (left | right) != 0) {
            const reserve = std.math.clamp(request.zone +| (if (edge & left != 0) request.left else request.right), 0, @max(0, usable.width - 1));
            if (edge & left != 0) usable.x +|= reserve;
            usable.width -= reserve;
        }
    }
    return .{ .x = x, .y = y, .width = width, .height = height };
}
