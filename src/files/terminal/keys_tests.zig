//! The kitty keyboard protocol (engine_keys.c). Expected bytes are kitty
//! 0.51's own encoder output for the same keys.
const std = @import("std");
const tc = @import("model.zig").c;

fn feed(t: *tc.FT, bytes: []const u8) void {
    tc.ft_feed(t, bytes.ptr, bytes.len);
}

fn output(t: *tc.FT, buf: []u8) []const u8 {
    return buf[0..tc.ft_take_output(t, buf.ptr, buf.len)];
}

fn expectFlags(t: *tc.FT, expected: []const u8) !void {
    var buf: [64]u8 = undefined;
    _ = output(t, &buf);
    feed(t, "\x1b[?u");
    try std.testing.expectEqualStrings(expected, output(t, &buf));
    try std.testing.expectEqual(try std.fmt.parseInt(c_int, expected[3 .. expected.len - 1], 10), tc.ft_keyboard_flags(t));
}

test "kitty keyboard flags stack per screen and only for terminals that opt in" {
    const t = tc.ft_new(4, 20) orelse return error.OutOfMemory;
    defer tc.ft_free(t);
    var buf: [64]u8 = undefined;
    // Without the opt-in the query goes unanswered, as in a terminal without it.
    feed(t, "\x1b[>1u\x1b[?u");
    try std.testing.expectEqualStrings("", output(t, &buf));
    try std.testing.expectEqual(@as(c_int, 0), tc.ft_keyboard_flags(t));

    tc.ft_keyboard_protocol_enable(t);
    try expectFlags(t, "\x1b[?0u");
    feed(t, "\x1b[>1u");
    try expectFlags(t, "\x1b[?1u");
    feed(t, "\x1b[>3u\x1b[=4;2u");
    try expectFlags(t, "\x1b[?7u");
    feed(t, "\x1b[=2;3u");
    try expectFlags(t, "\x1b[?5u");
    feed(t, "\x1b[=24u");
    try expectFlags(t, "\x1b[?24u");
    feed(t, "\x1b[<u");
    try expectFlags(t, "\x1b[?1u");

    // The alternate screen keeps its own stack.
    feed(t, "\x1b[?1049h");
    try expectFlags(t, "\x1b[?0u");
    feed(t, "\x1b[>31u");
    try expectFlags(t, "\x1b[?31u");
    feed(t, "\x1b[?1049l");
    try expectFlags(t, "\x1b[?1u");

    // A pop past the bottom empties the stack; a full stack drops its oldest entry.
    feed(t, "\x1b[<9u");
    try expectFlags(t, "\x1b[?0u");
    for (0..20) |i| {
        var push: [16]u8 = undefined;
        feed(t, try std.fmt.bufPrint(&push, "\x1b[>{d}u", .{i % 31 + 1}));
    }
    try expectFlags(t, "\x1b[?20u");
    feed(t, "\x1b[<14u");
    try expectFlags(t, "\x1b[?6u");
    feed(t, "\x1b[<u");
    try expectFlags(t, "\x1b[?0u");

    // RIS ends every program's flags on both screens.
    feed(t, "\x1b[>1u\x1b[?1049h\x1b[>8u\x1bc");
    try expectFlags(t, "\x1b[?0u");
    feed(t, "\x1b[?1049l");
    try expectFlags(t, "\x1b[?0u");
}

const Case = struct {
    flags: u8,
    sym: u32,
    base: u32 = 0,
    shifted: u32 = 0,
    layout: u32 = 0,
    text: []const u8 = "",
    mods: c_int = 0,
    kind: c_int = tc.FT_KEY_PRESS,
    cursor_keys: bool = false,
    /// null: the key keeps its legacy form (ft_key sends it).
    out: ?[]const u8,
};

const shift = tc.FT_KEY_SHIFT;
const alt = tc.FT_KEY_ALT;
const ctrl = tc.FT_KEY_CTRL;
const super = tc.FT_KEY_SUPER;
const caps = tc.FT_KEY_CAPS_LOCK;
const num = tc.FT_KEY_NUM_LOCK;
const repeat = tc.FT_KEY_REPEAT;
const release = tc.FT_KEY_RELEASE;
const Escape = 0xff1b;
const Return = 0xff0d;
const Tab = 0xff09;
const BackSpace = 0xff08;
const Up = 0xff52;
const Home = 0xff50;
const F1 = 0xffbe;
const F3 = 0xffc0;
const F13 = 0xffca;
const KP_Enter = 0xff8d;
const KP_1 = 0xffb1;
const KP_Add = 0xffab;
const Shift_L = 0xffe1;
const Caps_Lock = 0xffe5;
const Cyrillic_es = 0x6d3;
const Cyrillic_ES = 0x6f3;

const cases = [_]Case{
    // Disambiguate: text stays text, everything ambiguous becomes CSI u.
    .{ .flags = 1, .sym = 'a', .text = "a", .out = null },
    .{ .flags = 1, .sym = 'A', .base = 'a', .shifted = 'A', .text = "A", .mods = shift | caps, .out = null },
    .{ .flags = 1, .sym = 'a', .mods = ctrl, .out = "\x1b[97;5u" },
    .{ .flags = 1, .sym = 'a', .mods = ctrl | num, .out = "\x1b[97;133u" },
    .{ .flags = 1, .sym = 'a', .mods = alt, .out = "\x1b[97;3u" },
    .{ .flags = 1, .sym = 'a', .mods = super, .out = "\x1b[97;9u" },
    .{ .flags = 1, .sym = Escape, .out = "\x1b[27u" },
    .{ .flags = 1, .sym = Escape, .mods = num, .out = "\x1b[27;129u" },
    .{ .flags = 1, .sym = Return, .mods = num, .out = null },
    .{ .flags = 1, .sym = Return, .mods = shift, .out = "\x1b[13;2u" },
    .{ .flags = 1, .sym = Tab, .mods = shift, .out = "\x1b[9;2u" },
    .{ .flags = 1, .sym = BackSpace, .mods = ctrl, .out = "\x1b[127;5u" },
    .{ .flags = 1, .sym = Up, .cursor_keys = true, .out = "\x1b[A" },
    .{ .flags = 1, .sym = Up, .mods = caps, .out = "\x1b[1;65A" },
    .{ .flags = 1, .sym = Home, .out = "\x1b[H" },
    .{ .flags = 1, .sym = F1, .out = "\x1b[P" },
    .{ .flags = 1, .sym = F3, .out = "\x1b[13~" },
    .{ .flags = 1, .sym = F13, .out = "\x1b[57376u" },
    .{ .flags = 1, .sym = KP_Enter, .out = "\x1b[57414u" },
    .{ .flags = 1, .sym = KP_1, .text = "1", .out = null },
    .{ .flags = 1, .sym = KP_1, .mods = ctrl, .out = "\x1b[57400;5u" },
    .{ .flags = 1, .sym = 'a', .kind = release, .out = "" },
    .{ .flags = 1, .sym = Shift_L, .out = "" },
    // Ctrl with a non-Latin layout reports the Latin key it types.
    .{ .flags = 1, .sym = 'c', .base = Cyrillic_es, .shifted = Cyrillic_ES, .mods = ctrl, .out = "\x1b[99;5u" },
    // Event types: repeats and releases, but no release for Enter, Tab or Backspace.
    .{ .flags = 3, .sym = 'a', .kind = release, .out = "\x1b[97;1:3u" },
    .{ .flags = 3, .sym = 'a', .mods = num, .kind = release, .out = "\x1b[97;129:3u" },
    .{ .flags = 3, .sym = 'a', .text = "a", .kind = repeat, .out = null },
    .{ .flags = 3, .sym = 'a', .mods = ctrl, .kind = repeat, .out = "\x1b[97;5:2u" },
    .{ .flags = 3, .sym = Up, .kind = repeat, .out = "\x1b[1;1:2A" },
    .{ .flags = 3, .sym = Return, .kind = release, .out = "" },
    .{ .flags = 3, .sym = Return, .mods = shift, .kind = release, .out = "\x1b[13;2:3u" },
    // Event types alone: legacy presses, CSI repeats with modifiers and releases.
    .{ .flags = 2, .sym = 'a', .mods = ctrl, .out = null },
    .{ .flags = 2, .sym = 'a', .mods = ctrl, .kind = repeat, .out = "\x1b[97;5:2u" },
    .{ .flags = 2, .sym = 'a', .mods = ctrl, .kind = release, .out = "\x1b[97;5:3u" },
    .{ .flags = 2, .sym = 'a', .mods = super, .out = "\x1b[97;9u" },
    .{ .flags = 2, .sym = Escape, .out = null },
    .{ .flags = 2, .sym = Escape, .mods = alt, .out = "\x1b[27;3u" },
    .{ .flags = 2, .sym = F1, .out = "\x1b[P" },
    .{ .flags = 2, .sym = KP_Enter, .mods = shift, .out = "\x1b[13;2u" },
    .{ .flags = 2, .sym = KP_Enter, .kind = release, .out = "" },
    .{ .flags = 2, .sym = KP_Add, .mods = super, .out = "\x1b[43;9u" },
    // Every key, locks included, and modifier keys in the state after them.
    .{ .flags = 8, .sym = 'a', .text = "a", .out = "\x1b[97u" },
    .{ .flags = 8, .sym = 'a', .text = "a", .mods = num, .out = "\x1b[97;129u" },
    .{ .flags = 8, .sym = Return, .out = "\x1b[13u" },
    .{ .flags = 8, .sym = Shift_L, .out = "\x1b[57441;2u" },
    .{ .flags = 10, .sym = Shift_L, .mods = shift, .kind = release, .out = "\x1b[57441;1:3u" },
    .{ .flags = 8, .sym = Caps_Lock, .out = "\x1b[57358;65u" },
    // Associated text.
    .{ .flags = 24, .sym = 'a', .text = "a", .out = "\x1b[97;;97u" },
    .{ .flags = 24, .sym = 'A', .base = 'a', .shifted = 'A', .text = "A", .mods = shift, .out = "\x1b[97;2;65u" },
    .{ .flags = 24, .sym = KP_1, .text = "1", .out = "\x1b[57400;;49u" },
    .{ .flags = 24, .sym = 'a', .text = "é", .out = "\x1b[97;;233u" },
    .{ .flags = 26, .sym = 'a', .text = "a", .kind = release, .out = "\x1b[97;1:3u" },
    // Alternate keys: the Shift key and the US layout's key at that position.
    .{ .flags = 5, .sym = 'A', .base = 'a', .shifted = 'A', .mods = ctrl | shift, .out = "\x1b[97:65;6u" },
    .{ .flags = 5, .sym = 'c', .base = Cyrillic_es, .shifted = Cyrillic_ES, .layout = 'c', .mods = ctrl, .out = "\x1b[1089::99;5u" },
    .{ .flags = 5, .sym = 'C', .base = Cyrillic_es, .shifted = Cyrillic_ES, .layout = 'c', .mods = ctrl | shift, .out = "\x1b[1089:1057:99;6u" },
    .{ .flags = 12, .sym = Cyrillic_es, .shifted = Cyrillic_ES, .layout = 'c', .text = "с", .out = "\x1b[1089::99u" },
    .{ .flags = 31, .sym = 'A', .base = 'a', .shifted = 'A', .layout = 'a', .text = "A", .mods = shift, .out = "\x1b[97:65;2;65u" },
};

test "kitty keyboard encodings match kitty's" {
    const t = tc.ft_new(4, 20) orelse return error.OutOfMemory;
    defer tc.ft_free(t);
    tc.ft_keyboard_protocol_enable(t);
    var buf: [128]u8 = undefined;
    for (cases) |case| {
        var set: [32]u8 = undefined;
        feed(t, try std.fmt.bufPrint(&set, "\x1b[={d}u\x1b[?1{s}", .{ case.flags, if (case.cursor_keys) "h" else "l" }));
        _ = output(t, &buf);
        const ev: tc.FT_KeyEvent = .{
            .sym = case.sym,
            .base = if (case.base != 0) case.base else case.sym,
            .shifted = case.shifted,
            .base_layout = case.layout,
            .text = case.text.ptr,
            .len = case.text.len,
            .mods = case.mods,
            .kind = case.kind,
        };
        const sent = tc.ft_key_event(t, &ev);
        const got = output(t, &buf);
        errdefer std.debug.print("flags {d} sym 0x{x} mods {d} kind {d}: sent {} {any}\n", .{ case.flags, case.sym, case.mods, case.kind, sent, got });
        if (case.out) |expected| {
            try std.testing.expect(sent);
            try std.testing.expectEqualStrings(expected, got);
        } else {
            try std.testing.expect(!sent);
            try std.testing.expectEqualStrings("", got);
        }
    }
    // Without flags every key is legacy.
    feed(t, "\x1b[=0u");
    const ev: tc.FT_KeyEvent = .{ .sym = 'a', .base = 'a', .shifted = 'A', .base_layout = 0, .text = "", .len = 0, .mods = ctrl, .kind = tc.FT_KEY_PRESS };
    try std.testing.expect(!tc.ft_key_event(t, &ev));
}
