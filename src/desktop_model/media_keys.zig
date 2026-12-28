//! Media shortcuts are fallback actions. A binding for any translated
//! symbol wins, even when an earlier symbol is a media key.
pub fn configured(config: anytype, mods: anytype, syms: anytype) bool {
    for (syms) |sym| {
        if (config.lookupKeybind(mods, sym) != null) return true;
    }
    return false;
}

pub fn candidate(comptime Action: type, syms: anytype, bound: bool, other_owner: bool, comptime lookup: anytype) ?Action {
    if (bound or other_owner) return null;
    for (syms) |sym| {
        if (lookup(sym)) |action| return action;
    }
    return null;
}

/// A handled press owns every repeat and its matching release.
pub fn consume(owned: *bool, released: bool) bool {
    if (!owned.*) return false;
    if (released) owned.* = false;
    return true;
}

test "later configured symbol blocks an earlier fallback" {
    const t = @import("std").testing;
    const Map = struct {
        fn lookupKeybind(_: @This(), _: void, sym: u8) ?bool {
            return if (sym == 9) false else null;
        }

        fn lookup(sym: u8) ?u8 {
            return if (sym == 1) sym else null;
        }
    };
    const symbols = [_]u8{ 1, 9 };
    const bound = configured(Map{}, {}, &symbols);
    try t.expect(bound);
    try t.expect(candidate(u8, &symbols, bound, false, Map.lookup) == null);
    try t.expectEqual(@as(?u8, 1), candidate(u8, &symbols, false, false, Map.lookup));
}
