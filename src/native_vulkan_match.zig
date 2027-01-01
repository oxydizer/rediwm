//! Numeric DRM identities, independent of card numbering and Vulkan enumeration order.
const std = @import("std");

pub const Pair = struct {
    primary_major: i64,
    primary_minor: i64,
    render_major: i64,
    render_minor: i64,

    pub fn fromProperties(drm: anytype) ?Pair {
        if (drm.hasPrimary == 0 or drm.hasRender == 0 or drm.primaryMajor < 0 or drm.primaryMinor < 0 or
            drm.renderMajor < 0 or drm.renderMinor < 0) return null;
        return .{
            .primary_major = drm.primaryMajor,
            .primary_minor = drm.primaryMinor,
            .render_major = drm.renderMajor,
            .render_minor = drm.renderMinor,
        };
    }
};

pub fn acceptsOverride(expected: u64, requested: ?u64) bool {
    return requested == null or requested.? == expected;
}

pub const Selection = struct {
    wanted: Pair,
    index: ?usize = null,
    ambiguous: bool = false,

    pub fn consider(self: *Selection, index: usize, candidate: ?Pair) void {
        if (!std.meta.eql(self.wanted, candidate orelse return)) return;
        if (self.index != null) self.ambiguous = true;
        self.index = index;
    }

    pub fn unique(self: Selection) ?usize {
        return if (self.ambiguous) null else self.index;
    }
};

test "physical Vulkan requires one exact DRM pair and a matching override" {
    const expect = std.testing.expect;
    var props: struct {
        hasPrimary: u32,
        hasRender: u32,
        primaryMajor: i64,
        primaryMinor: i64,
        renderMajor: i64,
        renderMinor: i64,
    } = .{ .hasPrimary = 1, .hasRender = 1, .primaryMajor = 226, .primaryMinor = 1, .renderMajor = 226, .renderMinor = 130 };
    const wanted = Pair.fromProperties(props).?;
    var choice: Selection = .{ .wanted = wanted };
    props.hasRender = 0;
    choice.consider(0, Pair.fromProperties(props));
    props.hasRender = 1;
    props.hasPrimary = 0;
    choice.consider(1, Pair.fromProperties(props));
    props.hasPrimary = 1;
    props.primaryMinor = 0;
    choice.consider(2, Pair.fromProperties(props));
    props.primaryMinor = 1;
    props.renderMinor = 129;
    choice.consider(3, Pair.fromProperties(props));
    try expect(choice.unique() == null);
    props.renderMinor = 130;
    props.renderMajor = 227;
    choice.consider(4, Pair.fromProperties(props));
    try expect(choice.unique() == null);
    choice.consider(5, wanted);
    try expect(choice.unique() == 5);
    choice.consider(6, wanted);
    try expect(choice.unique() == null);
    try expect(acceptsOverride(130, null) and acceptsOverride(130, 130) and !acceptsOverride(130, 129));
}
