// Fontconfig discovery for compositor-drawn text. Bundled faces stay in
// text.zig; this module answers "which installed file covers this character
// or family?" so fallback does not hardcode paths.
const std = @import("std");
const Allocator = std.mem.Allocator;

const c = @import("c_gfx");

const log = std.log.scoped(.fontconfig);

pub const Candidate = struct {
    path: [:0]u8,
    index: i32,
    color: bool,
    charset: *c.FcCharSet,

    pub fn deinit(self: Candidate, allocator: Allocator) void {
        allocator.free(self.path);
        c.FcCharSetDestroy(self.charset);
    }

    pub fn hasChar(self: Candidate, codepoint: u32) bool {
        return c.FcCharSetHasChar(self.charset, codepoint) != 0;
    }

    /// Drop the charset copy after the path has been interned by the caller.
    pub fn discardCharset(self: Candidate) void {
        c.FcCharSetDestroy(self.charset);
    }
};

var initialized = false;
var available = false;

pub fn ensureInit() bool {
    if (initialized) return available;
    initialized = true;
    available = c.FcInit() != 0;
    if (!available) log.warn("FcInit failed; compositor text has no system fallback", .{});
    return available;
}

pub fn isBundledFamily(name: []const u8) bool {
    const trimmed = std.mem.trim(u8, name, " \t");
    return std.ascii.eqlIgnoreCase(trimmed, "Manrope") or
        std.ascii.eqlIgnoreCase(trimmed, "JetBrains Mono") or
        std.ascii.eqlIgnoreCase(trimmed, "JetBrainsMono") or
        std.ascii.startsWithIgnoreCase(trimmed, "JetBrains Mono ") or
        std.ascii.startsWithIgnoreCase(trimmed, "JetBrainsMono ");
}

/// Discover scalable UI font families once per settings panel. The caller
/// owns the returned slice and each name (an arena is convenient).
pub fn listFamilies(allocator: Allocator) ![][]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(allocator);
    const bundled = try allocator.dupe(u8, "Manrope");
    names.append(allocator, bundled) catch |err| {
        allocator.free(bundled);
        return err;
    };
    try seen.put(allocator, bundled, {});
    if (ensureInit()) {
        const pat = c.FcPatternCreate() orelse return error.OutOfMemory;
        defer c.FcPatternDestroy(pat);
        _ = c.FcPatternAddBool(pat, c.FC_SCALABLE, c.FcTrue);
        const objects = c.FcObjectSetCreate() orelse return error.OutOfMemory;
        defer c.FcObjectSetDestroy(objects);
        _ = c.FcObjectSetAdd(objects, c.FC_FAMILY);
        const fonts = c.FcFontList(null, pat, objects) orelse return error.OutOfMemory;
        defer c.FcFontSetDestroy(fonts);
        for (0..@intCast(fonts.*.nfont)) |i| {
            const font = fonts.*.fonts[i] orelse continue;
            var family: [*c]c.FcChar8 = null;
            if (c.FcPatternGetString(font, c.FC_FAMILY, 0, &family) != c.FcResultMatch or family == null) continue;
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(family)));
            // Respect the renderer's family-name limit and the theme's
            // literal quoted-string format.
            if (name.len == 0 or name.len >= 128 or std.mem.indexOfAny(u8, name, "\"\\\r\n") != null or isBundledFamily(name) or seen.contains(name)) continue;
            const owned = try allocator.dupe(u8, name);
            names.append(allocator, owned) catch |err| {
                allocator.free(owned);
                return err;
            };
            try seen.put(allocator, owned, {});
        }
    }
    std.mem.sort([]const u8, names.items[1..], {}, struct {
        fn less(_: void, first: []const u8, second: []const u8) bool {
            return std.mem.lessThan(u8, first, second);
        }
    }.less);
    return names.toOwnedSlice(allocator);
}

/// Match `family` at OpenType weight. Null when fontconfig substitutes a
/// different family (the requested name is not installed).
pub fn matchFamily(allocator: Allocator, family: []const u8, ot_weight: u32) ?Candidate {
    if (!ensureInit()) return null;
    if (family.len == 0 or isBundledFamily(family)) return null;

    var name_buf: [128]u8 = undefined;
    if (family.len >= name_buf.len) return null;
    @memcpy(name_buf[0..family.len], family);
    name_buf[family.len] = 0;
    const name_z: [*:0]const u8 = @ptrCast(name_buf[0..family.len :0]);

    const pat = c.FcPatternCreate() orelse return null;
    defer c.FcPatternDestroy(pat);
    _ = c.FcPatternAddString(pat, c.FC_FAMILY, name_z);
    _ = c.FcPatternAddInteger(pat, c.FC_WEIGHT, c.FcWeightFromOpenType(@intCast(ot_weight)));
    _ = c.FcPatternAddInteger(pat, c.FC_SLANT, c.FC_SLANT_ROMAN);
    _ = c.FcConfigSubstitute(null, pat, c.FcMatchPattern);
    c.FcDefaultSubstitute(pat);

    var result: c.FcResult = undefined;
    const matched = c.FcFontMatch(null, pat, &result) orelse return null;
    defer c.FcPatternDestroy(matched);
    if (!patternHasFamily(matched, family)) return null;
    return candidateFromPattern(allocator, matched);
}

/// First installed font covering `codepoint` for `family`. `color` keeps
/// only color fonts, which is what emoji presentation needs so a B&W
/// symbol font cannot win over Noto Color Emoji. `language` picks between fonts
/// that draw one character differently, as Chinese and Japanese do; without it
/// Fontconfig goes by the environment's locale. Fontconfig alone cannot choose
/// between the faces of a pan-CJK family, see `regionalSibling`.
pub fn findCovering(
    allocator: Allocator,
    family: [*:0]const u8,
    ot_weight: u32,
    codepoint: u32,
    color: bool,
    language: ?[*:0]const u8,
) ?Candidate {
    if (!ensureInit()) return null;
    const wanted = c.FcCharSetCreate() orelse return null;
    defer c.FcCharSetDestroy(wanted);
    _ = c.FcCharSetAddChar(wanted, codepoint);

    const pat = c.FcPatternCreate() orelse return null;
    defer c.FcPatternDestroy(pat);
    _ = c.FcPatternAddString(pat, c.FC_FAMILY, family);
    _ = c.FcPatternAddInteger(pat, c.FC_WEIGHT, c.FcWeightFromOpenType(@intCast(ot_weight)));
    _ = c.FcPatternAddInteger(pat, c.FC_SLANT, c.FC_SLANT_ROMAN);
    _ = c.FcPatternAddCharSet(pat, c.FC_CHARSET, wanted);
    if (color) _ = c.FcPatternAddBool(pat, c.FC_COLOR, c.FcTrue);
    if (language) |tag| _ = c.FcPatternAddString(pat, c.FC_LANG, tag);
    _ = c.FcConfigSubstitute(null, pat, c.FcMatchPattern);
    c.FcDefaultSubstitute(pat);

    var result: c.FcResult = undefined;
    const wanted_regions = if (language) |tag| regionsFor(std.mem.span(tag)) else &.{};
    const set = c.FcFontSort(null, pat, sortTrim(wanted_regions), null, &result) orelse return null;
    defer c.FcFontSetDestroy(set);

    var i: c_int = 0;
    while (i < set.*.nfont) : (i += 1) {
        const font = set.*.fonts[@intCast(i)] orelse continue;
        if (!covers(font, codepoint, color)) continue;
        if (regionalSibling(set, font, wanted_regions, codepoint, color)) |sibling| {
            if (candidateFromPattern(allocator, sibling)) |cand| return cand;
        }
        if (candidateFromPattern(allocator, font)) |cand| return cand;
    }
    return null;
}

fn covers(font: *c.FcPattern, codepoint: u32, color: bool) bool {
    var charset: ?*c.FcCharSet = null;
    if (c.FcPatternGetCharSet(font, c.FC_CHARSET, 0, &charset) != c.FcResultMatch) return false;
    if (c.FcCharSetHasChar(charset orelse return false, codepoint) == 0) return false;
    if (!color) return true;
    var is_color: c.FcBool = 0;
    return c.FcPatternGetBool(font, c.FC_COLOR, 0, &is_color) == c.FcResultMatch and is_color != 0;
}

/// Trimming drops a face that adds no characters, such as a regional sibling.
/// Only a language with regional faces needs the longer list.
fn sortTrim(regions: []const []const u8) c.FcBool {
    return if (regions.len == 0) c.FcTrue else c.FcFalse;
}

/// The face of `font`'s family for the first of `regions` (best first) that it
/// has, or null to keep `font`.
/// Every regional face of a pan-CJK family (Noto Sans CJK, Source Han Sans)
/// covers the same characters and so claims the same languages. Unless the
/// system configuration has a rule for the language, Fontconfig ranks them by
/// its generic family order, which can put the Japanese face first for Chinese.
/// Only the family name tells them apart. `set` is in Fontconfig's order, so
/// the first match has the closest weight.
fn regionalSibling(set: *c.FcFontSet, font: *c.FcPattern, regions: []const []const u8, codepoint: u32, color: bool) ?*c.FcPattern {
    for (regions) |region| {
        if (sharesFamily(font, font, region)) return null;
        for (0..@intCast(set.nfont)) |i| {
            const other = set.fonts[i] orelse continue;
            if (sharesFamily(font, other, region) and covers(other, codepoint, color)) return other;
        }
    }
    return null;
}

/// Family name endings that suit a language, best first.
fn regionsFor(language: []const u8) []const []const u8 {
    if (std.mem.eql(u8, language, "zh-cn")) return &.{ "SC", "CN" };
    if (std.mem.eql(u8, language, "zh-tw")) return &.{ "TC", "TW" };
    if (std.mem.eql(u8, language, "zh-hk")) return &.{ "HK", "TC" };
    if (std.mem.eql(u8, language, "ja")) return &.{"JP"};
    if (std.mem.eql(u8, language, "ko")) return &.{"KR"};
    return &.{};
}

const RegionalName = struct { stem: []const u8, region: []const u8 };

fn splitRegion(family: []const u8) RegionalName {
    const space = std.mem.lastIndexOfScalar(u8, family, ' ') orelse return .{ .stem = family, .region = "" };
    for ([_][]const u8{ "SC", "CN", "TC", "TW", "HK", "JP", "KR" }) |region| {
        if (std.mem.eql(u8, family[space + 1 ..], region)) return .{ .stem = family[0..space], .region = region };
    }
    return .{ .stem = family, .region = "" };
}

/// Whether `other` is the `region` face of a family that `font` belongs to.
fn sharesFamily(font: *c.FcPattern, other: *c.FcPattern, region: []const u8) bool {
    var i: c_int = 0;
    while (familyName(other, i)) |other_family| : (i += 1) {
        const name = splitRegion(other_family);
        if (!std.mem.eql(u8, name.region, region)) continue;
        var j: c_int = 0;
        while (familyName(font, j)) |family| : (j += 1) {
            if (std.ascii.eqlIgnoreCase(splitRegion(family).stem, name.stem)) return true;
        }
    }
    return false;
}

fn familyName(pat: *c.FcPattern, i: c_int) ?[]const u8 {
    var family: [*c]c.FcChar8 = null;
    if (c.FcPatternGetString(pat, c.FC_FAMILY, i, &family) != c.FcResultMatch or family == null) return null;
    return std.mem.span(@as([*:0]const u8, @ptrCast(family)));
}

/// Whether one installed font this renderer can load has common interface
/// characters of a Chinese, Japanese or Korean Fontconfig language. The samples
/// include characters the neighboring languages' smaller fonts lack.
pub fn coversLanguage(language: []const u8) bool {
    const sample: []const u21 = if (std.mem.eql(u8, language, "zh-cn"))
        &.{ '设', '关', '锁', '输', '应' }
    else if (std.mem.startsWith(u8, language, "zh"))
        &.{ '設', '關', '鎖', '輸', '應' }
    else if (std.mem.eql(u8, language, "ja"))
        &.{ '設', '関', '鍵', 'の', 'ン' }
    else if (std.mem.eql(u8, language, "ko"))
        &.{ '설', '정', '닫', '잠' }
    else
        return true;
    return anyFontCovers(sample);
}

fn anyFontCovers(characters: []const u21) bool {
    if (!ensureInit()) return false;
    if (listCovers(characters)) return true;
    // A font may have been installed since the list was read.
    return c.FcInitBringUptoDate() != 0 and listCovers(characters);
}

fn listCovers(characters: []const u21) bool {
    const wanted = c.FcCharSetCreate() orelse return false;
    defer c.FcCharSetDestroy(wanted);
    for (characters) |char| _ = c.FcCharSetAddChar(wanted, char);
    const pat = c.FcPatternCreate() orelse return false;
    defer c.FcPatternDestroy(pat);
    _ = c.FcPatternAddBool(pat, c.FC_SCALABLE, c.FcTrue);
    _ = c.FcPatternAddCharSet(pat, c.FC_CHARSET, wanted);
    const objects = c.FcObjectSetCreate() orelse return false;
    defer c.FcObjectSetDestroy(objects);
    _ = c.FcObjectSetAdd(objects, c.FC_FILE);
    const fonts = c.FcFontList(null, pat, objects) orelse return false;
    defer c.FcFontSetDestroy(fonts);
    for (0..@intCast(fonts.*.nfont)) |i| {
        const font = fonts.*.fonts[i] orelse continue;
        var file: [*c]c.FcChar8 = null;
        if (c.FcPatternGetString(font, c.FC_FILE, 0, &file) != c.FcResultMatch or file == null) continue;
        if (!shouldSkipPath(std.mem.span(@as([*:0]const u8, @ptrCast(file))))) return true;
    }
    return false;
}

fn patternHasFamily(pat: *c.FcPattern, name: []const u8) bool {
    const trimmed = std.mem.trim(u8, name, " \t");
    var i: c_int = 0;
    while (familyName(pat, i)) |family| : (i += 1) {
        if (std.ascii.eqlIgnoreCase(family, trimmed)) return true;
    }
    return false;
}

fn shouldSkipPath(path: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(path, ".woff") or
        std.ascii.endsWithIgnoreCase(path, ".woff2") or
        std.ascii.endsWithIgnoreCase(path, ".pcf") or
        std.ascii.endsWithIgnoreCase(path, ".pcf.gz") or
        std.ascii.endsWithIgnoreCase(path, ".bdf");
}

fn candidateFromPattern(allocator: Allocator, font: *c.FcPattern) ?Candidate {
    var file_c: [*c]c.FcChar8 = undefined;
    if (c.FcPatternGetString(font, c.FC_FILE, 0, &file_c) != c.FcResultMatch or file_c == null)
        return null;
    const file = std.mem.span(@as([*:0]const u8, @ptrCast(file_c)));
    if (shouldSkipPath(file)) return null;

    var index: c_int = 0;
    _ = c.FcPatternGetInteger(font, c.FC_INDEX, 0, &index);
    var color: c.FcBool = 0;
    _ = c.FcPatternGetBool(font, c.FC_COLOR, 0, &color);

    var fc_char_set: ?*c.FcCharSet = null;
    if (c.FcPatternGetCharSet(font, c.FC_CHARSET, 0, &fc_char_set) != c.FcResultMatch) return null;
    const copied = c.FcCharSetCopy(fc_char_set orelse return null) orelse return null;
    const path = allocator.dupeSentinel(u8, file, 0) catch {
        c.FcCharSetDestroy(copied);
        return null;
    };
    return .{
        .path = path,
        .index = index,
        .color = color != 0,
        .charset = copied,
    };
}

test "bundled family names are not resolved through fontconfig" {
    try std.testing.expect(isBundledFamily("Manrope"));
    try std.testing.expect(isBundledFamily("manrope"));
    try std.testing.expect(isBundledFamily("JetBrains Mono"));
    try std.testing.expect(isBundledFamily("JetBrainsMono"));
    try std.testing.expect(!isBundledFamily("Noto Sans"));
    try std.testing.expect(!isBundledFamily(""));
}

test "matchFamily returns the named family when it is installed" {
    const cand = matchFamily(std.testing.allocator, "Noto Sans", 400) orelse return error.SkipZigTest;
    defer cand.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, cand.path, "NotoSans") != null or
        std.mem.indexOf(u8, cand.path, "Noto-Sans") != null);
    try std.testing.expect(cand.hasChar('A'));
}

test "matchFamily is null for a family fontconfig would substitute" {
    try std.testing.expect(matchFamily(std.testing.allocator, "DefinitelyNoSuchUiFont-xyz", 400) == null);
}

test "findCovering locates a color emoji font when one is installed" {
    const cand = findCovering(std.testing.allocator, "sans-serif", 400, 0x1F44B, true, null) orelse return error.SkipZigTest;
    defer cand.deinit(std.testing.allocator);
    try std.testing.expect(cand.color);
    try std.testing.expect(cand.hasChar(0x1F44B));
}

test "findCovering locates Arabic when a covering font is installed" {
    const cand = findCovering(std.testing.allocator, "sans-serif", 400, 0x0645, false, null) orelse return error.SkipZigTest;
    defer cand.deinit(std.testing.allocator);
    try std.testing.expect(cand.hasChar(0x0645));
}

test "a language is covered only when a font has its characters" {
    // Unassigned plane, so no font has it.
    try std.testing.expect(!anyFontCovers(&.{0x9FFFE}));
    try std.testing.expect(coversLanguage("de"));
    const named = matchFamily(std.testing.allocator, "Noto Sans CJK SC", 400) orelse return error.SkipZigTest;
    named.deinit(std.testing.allocator);
    for ([_][]const u8{ "zh-cn", "zh-tw", "zh-hk", "ja", "ko" }) |language| try std.testing.expect(coversLanguage(language));
}

test "findCovering follows the interface language for shared Han characters" {
    const a = std.testing.allocator;
    // 直 is one code point with a Chinese and a Japanese shape.
    for ([_][2][:0]const u8{ .{ "zh-cn", "Noto Sans CJK SC" }, .{ "ja", "Noto Sans CJK JP" } }) |case| {
        const named = matchFamily(a, case[1], 400) orelse return error.SkipZigTest;
        defer named.deinit(a);
        const found = findCovering(a, "sans-serif", 400, 0x76F4, false, case[0]) orelse return error.TestUnexpectedResult;
        defer found.deinit(a);
        // Another installed Chinese font may win; these two must not swap.
        if (std.mem.eql(u8, named.path, found.path)) try std.testing.expectEqual(named.index, found.index);
    }
}

test "a pan-CJK family gives the face of the interface language in any order" {
    const zhi = 0x76F4;
    const charset = c.FcCharSetCreate() orelse return error.OutOfMemory;
    defer c.FcCharSetDestroy(charset);
    _ = c.FcCharSetAddChar(charset, zhi);
    const set = c.FcFontSetCreate() orelse return error.OutOfMemory;
    defer c.FcFontSetDestroy(set);
    const families = [_][:0]const u8{ "Noto Sans CJK JP", "Noto Serif CJK SC", "Noto Sans CJK KR", "Noto Sans CJK SC", "Noto Sans CJK TC", "WenQuanYi Zen Hei", "Source Han Sans TC", "Source Han Sans HK" };
    for (families) |family| {
        const pat = c.FcPatternCreate() orelse return error.OutOfMemory;
        _ = c.FcPatternAddString(pat, c.FC_FAMILY, family.ptr);
        _ = c.FcPatternAddCharSet(pat, c.FC_CHARSET, charset);
        if (c.FcFontSetAdd(set, pat) == 0) return error.OutOfMemory;
    }
    const Case = struct { first: usize, language: []const u8, expected: ?usize };
    for ([_]Case{
        .{ .first = 0, .language = "zh-cn", .expected = 3 },
        .{ .first = 0, .language = "zh-tw", .expected = 4 },
        .{ .first = 0, .language = "zh-hk", .expected = 4 }, // no HK face in this family
        .{ .first = 4, .language = "zh-hk", .expected = null },
        .{ .first = 6, .language = "zh-hk", .expected = 7 }, // HK goes before TC
        .{ .first = 0, .language = "ko", .expected = 2 },
        .{ .first = 3, .language = "ja", .expected = 0 },
        // Already right, no such face, or another family: Fontconfig's choice stays.
        .{ .first = 0, .language = "ja", .expected = null },
        .{ .first = 1, .language = "ja", .expected = null },
        .{ .first = 5, .language = "zh-cn", .expected = null },
    }) |case| {
        const expected = if (case.expected) |i| set.*.fonts[i] else null;
        try std.testing.expectEqual(expected, regionalSibling(set, set.*.fonts[case.first].?, regionsFor(case.language), zhi, false));
        // A face without the character is no replacement.
        try std.testing.expectEqual(null, regionalSibling(set, set.*.fonts[case.first].?, regionsFor(case.language), 'A', false));
    }
}

test "only languages with regional faces need the untrimmed font list" {
    for ([_][]const u8{ "zh-cn", "zh-tw", "zh-hk", "ja", "ko" }) |language| {
        try std.testing.expectEqual(c.FcFalse, sortTrim(regionsFor(language)));
    }
    for ([_][]const u8{ "en", "ar", "de", "" }) |language| {
        try std.testing.expectEqual(c.FcTrue, sortTrim(regionsFor(language)));
    }
}
