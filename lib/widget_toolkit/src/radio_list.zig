//! Radio navigation reads the host's current rows without changing selection.
const Rect = @import("geometry.zig").Rect;

pub const Option = struct {
    enabled: bool = true,
    selected: bool = false,
};

/// Prefer the selected enabled option, otherwise the first enabled option.
pub fn tabStop(options: []const Option) ?usize {
    var first: ?usize = null;
    for (options, 0..) |option, index| {
        if (!option.enabled) continue;
        if (option.selected) return index;
        if (first == null) first = index;
    }
    return first;
}

/// Wrap once, considering the current option last if it is enabled.
pub fn adjacent(options: []const Option, current: usize, forward: bool) ?usize {
    if (current >= options.len) return null;
    var index = current;
    for (0..options.len) |_| {
        if (forward) {
            index = if (index == options.len - 1) 0 else index + 1;
        } else {
            index = if (index == 0) options.len - 1 else index - 1;
        }
        if (options[index].enabled) return index;
    }
    return null;
}

pub const Indicator = struct { ring: Rect, dot: Rect };

pub fn indicator(row: Rect) Indicator {
    const size: f32 = 14;
    const inset: f32 = 4;
    const left = row.x + 10;
    const top = row.y + (row.h - size) / 2;
    return .{
        .ring = .{ .x = left, .y = top, .w = size, .h = size },
        .dot = .{ .x = left + inset, .y = top + inset, .w = size - 2 * inset, .h = size - 2 * inset },
    };
}

test {
    _ = @import("radio_list_tests.zig");
}
