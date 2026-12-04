//! Latin keys for Ctrl chords in the terminal clients.
const std = @import("std");
const c = @import("c_gfx");

pub fn controlSymbol(state: *c.xkb_state, key: u32, sym: u32, shift: bool) u32 {
    if (c.xkb_keysym_to_utf32(sym) < 0x80) return sym;
    const map = c.xkb_state_get_keymap(state);
    const active = c.xkb_state_key_get_layout(state, key);
    for (0..c.xkb_keymap_num_layouts_for_key(map, key)) |index| {
        const layout: u32 = @intCast(index);
        if (layout == active) continue;
        const level = c.xkb_state_key_get_level(state, key, layout);
        var syms: [*c]const c.xkb_keysym_t = null;
        if (c.xkb_keymap_key_get_syms_by_level(map, key, layout, level, &syms) != 1) continue;
        const char = c.xkb_keysym_to_utf32(syms[0]);
        if (char >= ' ' and char <= '~') return syms[0];
    }

    // A Cyrillic-only keymap has no Latin group. Use the physical XKB
    // key names for the US positions of terminal control letters and symbols.
    const name = std.mem.span(c.xkb_keymap_key_get_name(map, key) orelse return sym);
    return physicalSymbol(name, shift) orelse sym;
}

fn physicalSymbol(name: []const u8, shift: bool) ?u32 {
    if (std.mem.eql(u8, name, "BKSL")) return if (shift) '|' else '\\';
    if (name.len != 4 or name[0] != 'A') return null;
    const row = switch (name[1]) {
        'E' => if (shift) "!@#$%^&*()_+" else "1234567890-=",
        'D' => if (shift) "QWERTYUIOP{}" else "qwertyuiop[]",
        'C' => if (shift) "ASDFGHJKL:\"" else "asdfghjkl;'",
        'B' => if (shift) "ZXCVBNM<>?" else "zxcvbnm,./",
        else => return null,
    };
    const column = std.fmt.parseInt(usize, name[2..], 10) catch return null;
    if (column == 0 or column > row.len) return null;
    return row[column - 1];
}
