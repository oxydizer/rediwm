//! Exact metadata for bundled cursor variants, shared by compositor and clients.
//! Arbitrary third-party names never infer a handedness.
const std = @import("std");

/// Explicit metadata for cursor families shipped by RediWM. Do not infer
/// variants from arbitrary third-party directory or display names.
pub const Family = enum { phinger, neumorph };
pub const Appearance = enum { light, dark };
pub const Hand = enum { right, left };

pub const Variant = struct {
    family: Family,
    appearance: Appearance,
    hand: Hand,
};

const FamilyEntry = struct {
    id: []const u8,
    variant: Variant,
};

pub const entries = [_]FamilyEntry{
    .{ .id = "phinger-cursors-light", .variant = .{ .family = .phinger, .appearance = .light, .hand = .right } },
    .{ .id = "phinger-cursors-dark", .variant = .{ .family = .phinger, .appearance = .dark, .hand = .right } },
    .{ .id = "phinger-cursors-light-left", .variant = .{ .family = .phinger, .appearance = .light, .hand = .left } },
    .{ .id = "phinger-cursors-dark-left", .variant = .{ .family = .phinger, .appearance = .dark, .hand = .left } },
    // Physical desktop trial approved by the owner. Preserve this appearance
    // when it is installed alongside the original dark-left design.
    .{ .id = "phinger-neumorph-dark-left-inverted-hybrid", .variant = .{ .family = .neumorph, .appearance = .dark, .hand = .left } },
    .{ .id = "phinger-cursors-neumorph-dark-left-inverted", .variant = .{ .family = .neumorph, .appearance = .dark, .hand = .left } },
    .{ .id = "phinger-cursors-neumorph-light", .variant = .{ .family = .neumorph, .appearance = .light, .hand = .right } },
    .{ .id = "phinger-cursors-neumorph-dark", .variant = .{ .family = .neumorph, .appearance = .dark, .hand = .right } },
    .{ .id = "phinger-cursors-neumorph-light-left", .variant = .{ .family = .neumorph, .appearance = .light, .hand = .left } },
    .{ .id = "phinger-cursors-neumorph-dark-left", .variant = .{ .family = .neumorph, .appearance = .dark, .hand = .left } },
};


/// Match a bundled cursor by its full directory ID only.
pub fn variantFor(id: []const u8) ?Variant {
    for (entries) |entry| {
        if (std.mem.eql(u8, id, entry.id)) return entry.variant;
    }
    return null;
}

/// Unknown, system, or third-party themes preserve the existing right-hand preview.
pub fn handFor(id: []const u8) Hand {
    return if (variantFor(id)) |variant| variant.hand else .right;
}

test "exact bundled cursor IDs determine handedness" {
    try std.testing.expectEqual(Hand.left, handFor("phinger-cursors-dark-left"));
    try std.testing.expectEqual(Hand.left, handFor("phinger-cursors-neumorph-light-left"));
    try std.testing.expectEqual(Hand.left, handFor("phinger-neumorph-dark-left-inverted-hybrid"));
    try std.testing.expectEqual(Hand.right, handFor("phinger-cursors-dark"));
    try std.testing.expectEqual(Hand.right, handFor("phinger-cursors-neumorph-light"));
    try std.testing.expectEqual(Hand.right, handFor("phinger-cursors-dark-left-custom"));
    try std.testing.expectEqual(Hand.right, handFor("default"));
    try std.testing.expectEqual(Hand.right, handFor(""));
}
