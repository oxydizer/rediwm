//! Update only the locked XKB layout component of the actual server state.
//! Unlike update_mask, this preserves the state machine for held keys and
//! latched modifiers. Both direct hardware and the fixture use the same call.
const std = @import("std");

pub fn change(comptime C: type, state: anytype, group: u32) bool {
    const map = C.xkb_state_get_keymap(state) orelse return false;
    if (group >= C.xkb_keymap_num_layouts(map)) return false;
    _ = C.xkb_state_update_latched_locked(state, 0, 0, false, 0, 0, 0, true, @intCast(group));
    return true;
}

test "native keyboard group changes real XKB symbols and preserves held modifiers" {
    const c = @import("c_gfx");
    const context = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS) orelse return error.XkbContext;
    defer c.xkb_context_unref(context);
    const names: c.struct_xkb_rule_names = .{ .layout = "us,de" };
    const map = c.xkb_keymap_new_from_names(context, &names, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return error.Keymap;
    defer c.xkb_keymap_unref(map);
    const state = c.xkb_state_new(map) orelse return error.State;
    defer c.xkb_state_unref(state);
    const y_key: u32 = 21 + 8; // Linux evdev KEY_Y.
    const shift_key: u32 = 42 + 8; // KEY_LEFTSHIFT.
    try std.testing.expectEqual(@as(u32, c.XKB_KEY_y), c.xkb_state_key_get_one_sym(state, y_key));
    _ = c.xkb_state_update_key(state, shift_key, c.XKB_KEY_DOWN);
    try std.testing.expectEqual(@as(u32, c.XKB_KEY_Y), c.xkb_state_key_get_one_sym(state, y_key));
    const depressed = c.xkb_state_serialize_mods(state, c.XKB_STATE_MODS_DEPRESSED);
    try std.testing.expect(depressed != 0);
    try std.testing.expect(change(c, state, 1));
    try std.testing.expectEqual(@as(u32, 1), c.xkb_state_serialize_layout(state, c.XKB_STATE_LAYOUT_EFFECTIVE));
    try std.testing.expectEqual(depressed, c.xkb_state_serialize_mods(state, c.XKB_STATE_MODS_DEPRESSED));
    try std.testing.expectEqual(@as(u32, c.XKB_KEY_Z), c.xkb_state_key_get_one_sym(state, y_key));
    _ = c.xkb_state_update_key(state, shift_key, c.XKB_KEY_UP);
    try std.testing.expectEqual(@as(u32, 0), c.xkb_state_serialize_mods(state, c.XKB_STATE_MODS_DEPRESSED));
    try std.testing.expectEqual(@as(u32, c.XKB_KEY_z), c.xkb_state_key_get_one_sym(state, y_key));
    try std.testing.expect(!change(c, state, 2));
    try std.testing.expectEqual(@as(u32, 1), c.xkb_state_serialize_layout(state, c.XKB_STATE_LAYOUT_EFFECTIVE));
    try std.testing.expect(change(c, state, 0));
    try std.testing.expectEqual(@as(u32, c.XKB_KEY_y), c.xkb_state_key_get_one_sym(state, y_key));
}
