//! Ctrl+Alt+F1 to F12, for both compositors. The keymap turns them into keysyms
//! of their own. They work in every state, also while locked, like a console.
const std = @import("std");

const first: u32 = 0x1008fe01; // XF86Switch_VT_1
const last: u32 = 0x1008fe0c; // XF86Switch_VT_12

/// The number of the console that these keysyms ask for.
pub fn wanted(syms: []const u32) ?u8 {
    for (syms) |sym| if (sym >= first and sym <= last) return @intCast(sym - first + 1);
    return null;
}

test "native console keys" {
    const t = std.testing;
    try t.expectEqual(null, wanted(&.{}));
    try t.expectEqual(null, wanted(&.{ 0xffbe, first - 1, last + 1 })); // F1, and what is beside them
    try t.expectEqual(1, wanted(&.{first}).?);
    try t.expectEqual(12, wanted(&.{ 0x61, last }).?);
}
