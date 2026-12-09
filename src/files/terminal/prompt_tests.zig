const std = @import("std");
const tc = @import("model.zig").c;

fn feed(t: *tc.FT, bytes: []const u8) void {
    tc.ft_feed(t, bytes.ptr, bytes.len);
}

/// The first character of the top view row.
fn top(t: *tc.FT) !u32 {
    var cell: tc.FT_Cell = undefined;
    try std.testing.expect(tc.ft_cell(t, 0, 0, &cell));
    return cell.chars[0];
}

/// A prompt drawn after OSC 133;A, an echoed command and `lines` of output.
fn command(t: *tc.FT, prompt: u8, lines: usize) void {
    feed(t, "\x1b]133;A\x07");
    feed(t, &.{prompt});
    feed(t, "$ \x1b]133;B\x07run\r\n\x1b]133;C\x07");
    for (0..lines) |_| feed(t, "output\r\n");
    feed(t, "\x1b]133;D;0\x07");
}

test "prompt jumps follow OSC 133 marks through history, reflow and the alternate screen" {
    const t = tc.ft_new(4, 20) orelse return error.OutOfMemory;
    defer tc.ft_free(t);
    feed(t, "plain output\r\n");
    try std.testing.expect(!tc.ft_prompt_jumps(t));

    command(t, 'P', 6);
    command(t, 'Q', 6);
    // Q's long output: the live screen shows its tail and the next prompt.
    command(t, 'R', 0);
    try std.testing.expect(tc.ft_prompt_jumps(t));
    try std.testing.expectEqual(@as(c_int, 0), tc.ft_offset(t));

    // R is on the live screen, so Q is the first prompt above the view.
    try std.testing.expect(tc.ft_scroll_to_prompt(t, true));
    try std.testing.expectEqual(@as(u32, 'Q'), try top(t));
    try std.testing.expect(tc.ft_scroll_to_prompt(t, true));
    try std.testing.expectEqual(@as(u32, 'P'), try top(t));
    // Nothing above P: the view stays.
    try std.testing.expect(!tc.ft_scroll_to_prompt(t, true));
    try std.testing.expectEqual(@as(u32, 'P'), try top(t));
    try std.testing.expect(tc.ft_scroll_to_prompt(t, false));
    try std.testing.expectEqual(@as(u32, 'Q'), try top(t));
    // R cannot reach the top row: the next step is the live screen.
    try std.testing.expect(tc.ft_scroll_to_prompt(t, false));
    try std.testing.expectEqual(@as(c_int, 0), tc.ft_offset(t));
    try std.testing.expect(!tc.ft_scroll_to_prompt(t, false));

    // Marks belong to cells, so reflow carries them to the new rows.
    tc.ft_resize(t, 4, 7);
    try std.testing.expect(tc.ft_scroll_to_prompt(t, true));
    try std.testing.expectEqual(@as(u32, 'Q'), try top(t));
    tc.ft_resize(t, 4, 30);
    try std.testing.expectEqual(@as(u32, 'Q'), try top(t));
    try std.testing.expect(tc.ft_scroll_to_prompt(t, true));
    try std.testing.expectEqual(@as(u32, 'P'), try top(t));

    // Full-screen programs keep the keys; the shell's history is not theirs.
    feed(t, "\x1b[?1049h");
    try std.testing.expect(!tc.ft_prompt_jumps(t));
    try std.testing.expect(!tc.ft_scroll_to_prompt(t, true));
    feed(t, "\x1b[?1049l");
    try std.testing.expect(tc.ft_prompt_jumps(t));
}

test "prompt marks need the A marker and are overwritten with their cell" {
    const t = tc.ft_new(3, 20) orelse return error.OutOfMemory;
    defer tc.ft_free(t);
    // B, C, D and a malformed A start no prompt; a cancelled A marks nothing.
    feed(t, "\x1b]133;B\x07b\r\n\x1b]133;AX\x07x\r\n\x1b]133;A\x07\x1b]133;C\x07c\r\n");
    for (0..3) |_| feed(t, "line\r\n");
    try std.testing.expect(tc.ft_prompt_jumps(t));
    try std.testing.expect(!tc.ft_scroll_to_prompt(t, true));

    // A fragmented marker with parameters still starts a prompt.
    feed(t, "\x1b]1");
    feed(t, "33;A;click_events=1\x1b\\M\r\n");
    for (0..4) |_| feed(t, "line\r\n");
    try std.testing.expect(tc.ft_scroll_to_prompt(t, true));
    try std.testing.expectEqual(@as(u32, 'M'), try top(t));

    // Redrawing the prompt's cell without the marker removes the mark.
    const u = tc.ft_new(3, 20) orelse return error.OutOfMemory;
    defer tc.ft_free(u);
    feed(u, "\x1b]133;A\x07P\r\x1b[KZ\r\n");
    for (0..4) |_| feed(u, "line\r\n");
    try std.testing.expect(!tc.ft_scroll_to_prompt(u, true));
}
