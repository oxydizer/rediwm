//! Scrollbar layout and pointer mapping in logical pixels.
//! The host supplies the track and owns the scroll offset.
const std = @import("std");

pub const Rect = @import("geometry.zig").Rect;
pub const Axis = enum { vertical, horizontal };

/// The thumb never shrinks below this along the scroll axis.
pub const min_thumb: f32 = 24;

fn along(axis: Axis, x: f32, y: f32) f32 {
    return if (axis == .vertical) y else x;
}

fn extent(axis: Axis, rect: Rect) f32 {
    return if (axis == .vertical) rect.h else rect.w;
}

/// Where one bar is, shared by painting and pointer hit testing. `track` is the
/// gutter along the viewport edge; `thumb` spans its full thickness (the hover
/// and grab area), whatever width is painted.
pub const Geometry = struct {
    axis: Axis,
    track: Rect,
    thumb: Rect,
    /// Largest scroll offset; offsets are in the units of `content`.
    max_offset: f32,
    /// What a press on the track beside the thumb scrolls: one viewport.
    page: f32,

    /// Null when there is nothing to scroll. `viewport` and `content` share a
    /// unit (pixels, or items for a strip that scrolls by item); the thumb is
    /// `track` long in proportion `viewport / content`.
    pub fn compute(axis: Axis, track: Rect, viewport: f32, content: f32, offset: f32) ?Geometry {
        const length = extent(axis, track);
        if (length <= 0 or viewport <= 0 or content <= viewport) return null;
        const thumb_length = @min(length, @max(min_thumb, length * viewport / content));
        const max_offset = content - viewport;
        const start = std.math.clamp(offset, 0, max_offset) / max_offset * (length - thumb_length);
        var thumb = track;
        if (axis == .vertical) {
            thumb.y += start;
            thumb.h = thumb_length;
        } else {
            thumb.x += start;
            thumb.w = thumb_length;
        }
        return .{ .axis = axis, .track = track, .thumb = thumb, .max_offset = max_offset, .page = viewport };
    }

    pub fn overThumb(geometry: Geometry, x: f32, y: f32) bool {
        return geometry.thumb.contains(x, y);
    }

    pub fn overTrack(geometry: Geometry, x: f32, y: f32) bool {
        return geometry.track.contains(x, y);
    }
};

pub const Press = union(enum) {
    /// On the thumb: start a `Drag`.
    grab,
    /// On the track beside it: scroll to this offset, a page toward the pointer.
    page: f32,
};

/// What a press at (x, y) does, or null when it misses the bar.
pub fn press(geometry: Geometry, x: f32, y: f32, offset: f32) ?Press {
    if (!geometry.overTrack(x, y)) return null;
    if (geometry.overThumb(x, y)) return .grab;
    const before = along(geometry.axis, x, y) < along(geometry.axis, geometry.thumb.x, geometry.thumb.y);
    return .{ .page = std.math.clamp(offset + (if (before) -geometry.page else geometry.page), 0, geometry.max_offset) };
}

/// A thumb being dragged. The pointer's travel maps through the thumb's travel
/// ratio, so the thumb stays under the pointer however long the content is.
pub const Drag = struct {
    active: bool = false,
    pointer: f32 = 0,
    offset: f32 = 0,

    pub fn begin(drag: *Drag, geometry: Geometry, x: f32, y: f32, offset: f32) void {
        drag.* = .{ .active = true, .pointer = along(geometry.axis, x, y), .offset = offset };
    }

    /// Starts from a pointer already reduced to its position along the axis.
    pub fn beginAt(drag: *Drag, pointer: f32, offset: f32) void {
        drag.* = .{ .active = true, .pointer = pointer, .offset = offset };
    }

    pub fn end(drag: *Drag) void {
        drag.active = false;
    }

    /// The scroll offset for the pointer at (x, y), outside the bar or not.
    pub fn offsetAt(drag: Drag, geometry: Geometry, x: f32, y: f32) f32 {
        return drag.offsetFor(geometry, along(geometry.axis, x, y));
    }

    /// The same for a pointer already reduced to its position along the axis.
    pub fn offsetFor(drag: Drag, geometry: Geometry, pointer: f32) f32 {
        const travel = extent(geometry.axis, geometry.track) - extent(geometry.axis, geometry.thumb);
        if (travel <= 0) return drag.offset;
        return std.math.clamp(drag.offset + (pointer - drag.pointer) * geometry.max_offset / travel, 0, geometry.max_offset);
    }
};

test {
    _ = @import("scrollbar_tests.zig");
}
