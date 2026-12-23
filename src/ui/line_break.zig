//! Where a line of text may end. Han, kana and full-width punctuation break
//! between characters, because Chinese and Japanese put no spaces between
//! words; everything else breaks at spaces. A deliberate subset of UAX #14:
//! no dictionary for Thai, Lao or Khmer, and no per-language tailoring.
//! Hangul breaks at spaces, as Korean readers expect.
//!
//! Callers measure; this only picks the place. `text` is what is left of one
//! paragraph, starting at the line being filled.

const std = @import("std");
const clusters = @import("text_clusters.zig");
const text_mod = @import("text.zig");

/// The best place to end a line with room for `text[0..fit]`: the last break
/// opportunity, else the last character that fits, else the first character
/// alone. Never 0 for non-empty text, so a caller always makes progress.
pub fn before(text: []const u8, fit: usize) usize {
    const found = scan(text, fit);
    return found.opportunity orelse found.character;
}

/// The last break opportunity at or before `fit`, null when the line is one
/// unbreakable word. A break beside spaces may fall on either side of them.
pub fn opportunity(text: []const u8, fit: usize) ?usize {
    return scan(text, fit).opportunity;
}

/// The longest prefix of `text`, in whole code points, at most `width` wide.
pub fn fitPrefix(text: []const u8, width: f32, font: text_mod.Font, size: f32, scale: f32) usize {
    var low: usize = 0;
    var high = text.len;
    while (low < high) {
        var mid = low + (high - low + 1) / 2;
        while (mid < high and text[mid] & 0xc0 == 0x80) mid += 1;
        if ((text_mod.measureWidthF(text[0..mid], font, size, scale) catch 0) <= width) {
            low = mid;
        } else {
            high = mid - 1;
            while (high > low and high < text.len and text[high] & 0xc0 == 0x80) high -= 1;
        }
    }
    return low;
}

const Scan = struct { opportunity: ?usize, character: usize };

fn scan(text: []const u8, fit: usize) Scan {
    if (fit >= text.len) return .{ .opportunity = text.len, .character = text.len };
    var out: Scan = .{ .opportunity = null, .character = clusters.nextClusterEnd(text, 0) };
    var start: usize = 0;
    // Breaking inside leading spaces would leave an empty line.
    var past_indent = false;
    while (start < fit) {
        const end = clusters.nextClusterEnd(text, start);
        if (end > fit) break;
        const left = codepointAt(text, start);
        if (left != ' ') past_indent = true;
        out.character = end;
        if (past_indent and allowed(left, codepointAt(text, end))) out.opportunity = end;
        start = end;
    }
    return out;
}

fn codepointAt(text: []const u8, at: usize) u21 {
    var i = at;
    return clusters.nextCodepoint(text, &i) orelse 0xfffd;
}

fn allowed(left: u21, right: u21) bool {
    if (left == ' ' or right == ' ') return true;
    if (!breaksAnywhere(left) and !breaksAnywhere(right)) return false;
    // Dashes and ellipses come in pairs in Chinese.
    if (left == right and (left == 0x2014 or left == 0x2026)) return false;
    return !opens(left) and !closes(right);
}

fn breaksAnywhere(codepoint: u21) bool {
    return switch (codepoint) {
        0x2e80...0x2fdf, // radicals
        0x3000...0x312f, // CJK punctuation, kana, bopomofo
        0x31a0...0x9fff, // kana extensions, enclosed forms, Han
        0xf900...0xfaff, // compatibility Han
        0xfe30...0xfe4f, // vertical forms
        0xff01...0xff9f, // full-width forms, half-width kana
        0xffe0...0xffe6,
        0x1b000...0x1b16f, // historic kana
        0x20000...0x3fffd,
        => true,
        else => false,
    };
}

/// Never ends a line.
fn opens(codepoint: u21) bool {
    return switch (codepoint) {
        '(', '[', '{', '$', 0xa3, 0xa5, 0xab, 0x2018, 0x201c => true,
        '〈', '《', '「', '『', '【', '〔', '〖', '〘', '〝' => true,
        '（', '［', '｛', '｢', '＄', '￡', '￥' => true,
        else => false,
    };
}

/// Never starts a line: closing punctuation, small kana and sound marks.
fn closes(codepoint: u21) bool {
    return switch (codepoint) {
        ')', ']', '}', ',', '.', ':', ';', '!', '?', '%', 0xb0, 0xbb, 0x2019, 0x201d, 0x2026, 0x2030, 0x2103 => true,
        '、', '。', '々', '〉', '》', '」', '』', '】', '〕', '〗', '〙', '〜', '〞', '〟' => true,
        '）', '］', '｝', '，', '．', '：', '；', '！', '？', '％', '～', '｡', '｣', '､', '･', 'ｰ', 'ﾞ', 'ﾟ' => true,
        'ぁ', 'ぃ', 'ぅ', 'ぇ', 'ぉ', 'っ', 'ゃ', 'ゅ', 'ょ', 'ゎ', 'ゕ', 'ゖ', '゛', '゜', 'ゝ', 'ゞ' => true,
        'ァ', 'ィ', 'ゥ', 'ェ', 'ォ', 'ッ', 'ャ', 'ュ', 'ョ', 'ヮ', 'ヵ', 'ヶ', '・', 'ー', 'ヽ', 'ヾ' => true,
        0x31f0...0x31ff, 0xff67...0xff6f => true,
        else => false,
    };
}

/// The line `before` makes of `text` with room for `room` code points.
fn testLine(text: []const u8, room: usize) []const u8 {
    var fit: usize = 0;
    for (0..room) |_| _ = clusters.nextCodepoint(text, &fit);
    return text[0..before(text, fit)];
}

test "spaces break Latin and Hangul, and characters break Chinese and Japanese" {
    const expect = std.testing.expectEqualStrings;
    try expect("hello ", testLine("hello world", 8));
    // The break may fall before the space when only the word fits.
    try expect("hello", testLine("hello world", 5));
    try expect("안녕하세요 ", testLine("안녕하세요 세계입니다", 8));
    try expect("下载已完成", testLine("下载已完成并保存到桌面", 5));
    try expect("Firefox 下载", testLine("Firefox 下载已完成", 10));
    try expect("请打开", testLine("请打开Firefox浏览器", 6));
    try std.testing.expectEqual(@as(?usize, null), opportunity("Firefox", 4));
    try expect("whole", testLine("whole", 40));
}

test "punctuation and small kana stay with their neighbors" {
    const expect = std.testing.expectEqualStrings;
    try expect("保存完", testLine("保存完成。请重启", 4));
    try expect("文件", testLine("文件（副本）已保存", 3));
    try expect("ファ", testLine("ファイル", 2));
    try expect("ダウンロ", testLine("ダウンロード", 5)[0..12]);
    // The pair moves down whole, and takes a character along: it may not start a line.
    try expect("等", testLine("等等……好的", 3));
    try expect("好", testLine("好——的", 2));
}

test "a word wider than the line breaks between whole characters" {
    const expect = std.testing.expectEqualStrings;
    try expect("abc", testLine("abcdef", 3));
    // Even the first character does not fit: take it, and make progress.
    try expect("漢", testLine("漢字", 0));
    // The accent stays on its letter, and a flag stays one flag.
    try expect("a", testLine("ae\u{301}b", 2));
    try expect("x", testLine("x🇯🇵y", 2));
    try expect("   ab", testLine("   abcdef", 5));
    try std.testing.expect(before("\xff\xfeab", 1) > 0);
}
