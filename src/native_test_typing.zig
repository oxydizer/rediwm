//! Resolve only real, single-symbol keys on the fixture's active XKB map.
//! No Unicode compose, clipboard, text-input or focus override.
const std = @import("std");

pub const Stroke = struct { code: u32, shift: bool = false };
pub const shift_code: u32 = 42;
pub const max_text = 4096;

pub fn named(comptime C: type, name: []const u8) u32 {
    if (name.len == 0 or name.len >= 128 or std.mem.indexOfScalar(u8, name, 0) != null) return 0;
    var buf: [128:0]u8 = undefined;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;
    const sym = C.xkb_keysym_from_name(&buf, C.XKB_KEYSYM_NO_FLAGS);
    if (sym != 0) return sym;
    return if (name.len == 1) C.xkb_utf32_to_keysym(name[0]) else 0;
}

/// Probe an independent state so looking up a symbol never changes the
/// real keyboard. Try existing state first, then exactly Left Shift.
pub fn resolve(comptime C: type, state: anytype, symbol: u32, may_shift: bool) ?Stroke {
    if (symbol == 0) return null;
    const map = C.xkb_state_get_keymap(state) orelse return null;
    const probe = C.xkb_state_new(map) orelse return null;
    defer C.xkb_state_unref(probe);
    _ = C.xkb_state_update_mask(probe,
        C.xkb_state_serialize_mods(state, C.XKB_STATE_MODS_DEPRESSED),
        C.xkb_state_serialize_mods(state, C.XKB_STATE_MODS_LATCHED),
        C.xkb_state_serialize_mods(state, C.XKB_STATE_MODS_LOCKED),
        C.xkb_state_serialize_layout(state, C.XKB_STATE_LAYOUT_DEPRESSED),
        C.xkb_state_serialize_layout(state, C.XKB_STATE_LAYOUT_LATCHED),
        C.xkb_state_serialize_layout(state, C.XKB_STATE_LAYOUT_LOCKED));
    const start = @max(@as(u32, 9), C.xkb_keymap_min_keycode(map));
    const end = @min(@as(u32, 0x307), C.xkb_keymap_max_keycode(map));
    if (start > end) return null;
    for (0..2) |pass| {
        if (pass == 1) {
            if (!may_shift) break;
            _ = C.xkb_state_update_key(probe, shift_code + 8, C.XKB_KEY_DOWN);
        }
        var code = start;
        while (code <= end) : (code += 1) {
            if (pass != 0 and code == shift_code + 8) continue;
            if (C.xkb_state_key_get_one_sym(probe, code) == symbol)
                return .{ .code = code - 8, .shift = pass != 0 };
        }
    }
    return null;
}

/// Classic key_press names identify a base key even inside an explicitly
/// held Shift chord (e.g. Shift+Tab or Shift+letter). The real held Shift
/// determines what the recipient sees; this fallback is never for type_text.
pub fn baseNamed(comptime C: type, state: anytype, symbol: u32) ?Stroke {
    if (symbol == 0) return null;
    const map = C.xkb_state_get_keymap(state) orelse return null;
    var code = @max(@as(u32, 9), C.xkb_keymap_min_keycode(map));
    const end = @min(@as(u32, 0x307), C.xkb_keymap_max_keycode(map));
    while (code <= end) : (code += 1) {
        const group = C.xkb_state_key_get_layout(state, code);
        if (group >= C.xkb_keymap_num_layouts_for_key(map, code)) continue;
        var syms: [*c]const C.xkb_keysym_t = null;
        if (C.xkb_keymap_key_get_syms_by_level(map, code, group, 0, &syms) == 1 and syms[0] == symbol)
            return .{ .code = code - 8 };
    }
    return null;
}

pub fn textByte(comptime C: type, state: anytype, byte: u8) ?Stroke {
    // Classic uses a fixed US byte lookup; non-ASCII UTF-8 and control
    // characters cannot be represented by that interface. Refuse before
    // dispatching any byte. This fixture uses its actual active keymap.
    if (byte < 0x20 or byte > 0x7e) return null;
    return resolve(C, state, C.xkb_utf32_to_keysym(byte), true);
}

test "private named and text strokes resolve genuine XKB symbols without mutating state" {
    const c = @import("native_scene");
    const t = std.testing;
    const context = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS) orelse return error.Context;
    defer c.xkb_context_unref(context);
    const names: c.struct_xkb_rule_names = .{ .layout = "us,de" };
    const map = c.xkb_keymap_new_from_names(context, &names, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return error.Keymap;
    defer c.xkb_keymap_unref(map);
    const state = c.xkb_state_new(map) orelse return error.State;
    defer c.xkb_state_unref(state);
    try t.expectEqual(Stroke{ .code = 28 }, resolve(c, state, named(c, "Return"), true).?);
    try t.expectEqual(Stroke{ .code = 30 }, textByte(c, state, 'a').?);
    try t.expectEqual(Stroke{ .code = 30, .shift = true }, textByte(c, state, 'A').?);
    try t.expectEqual(Stroke{ .code = 2, .shift = true }, textByte(c, state, '!').?);
    try t.expect(textByte(c, state, 0xc3) == null and named(c, "NoSuchKeysym") == 0);
    try t.expectEqual(@as(u32, 0), c.xkb_state_serialize_mods(state, c.XKB_STATE_MODS_DEPRESSED));
    _ = c.xkb_state_update_key(state, shift_code + 8, c.XKB_KEY_DOWN);
    try t.expectEqual(Stroke{ .code = 30 }, resolve(c, state, named(c, "A"), false).?);
    try t.expectEqual(Stroke{ .code = 30 }, baseNamed(c, state, named(c, "a")).?);
    try t.expectEqual(Stroke{ .code = 15 }, baseNamed(c, state, named(c, "Tab")).?);
    _ = c.xkb_state_update_key(state, shift_code + 8, c.XKB_KEY_UP);
    _ = c.xkb_state_update_mask(state, 0, 0, 0, 0, 0, 1);
    try t.expectEqual(Stroke{ .code = 44 }, textByte(c, state, 'y').?);
}
