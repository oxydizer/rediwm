//! Compiled, allocation-free UI catalogs. No process locale changes or file IO.
const std = @import("std");
const data = @import("catalogs");
pub const languages = data.languages;

var active = std.atomic.Value(usize).init(0);
var turkish = std.atomic.Value(bool).init(false);
/// One more than the index in `font_languages` of the chosen language when no
/// installed font can draw it, else 0.
var fontless = std.atomic.Value(usize).init(0);

/// Languages the bundled fonts cannot draw, as Fontconfig names them.
const font_languages = [_][:0]const u8{ "zh-cn", "zh-tw", "zh-hk", "ja", "ko" };

/// Reports whether an installed font can draw a Fontconfig language. This
/// module has no fonts, so `ui.text.canDraw` is passed in.
pub const CanDraw = *const fn (font_language: [:0]const u8) bool;

/// The locale for text RediWM draws. "C" when no installed font can draw the
/// chosen one, so app names stay readable too. Apps get the choice itself.
pub fn resolve(configured: []const u8, environ: std.process.Environ) []const u8 {
    const locale = chosen(configured, environ);
    return if (lacksFont(locale)) "C" else locale;
}

/// Whether the last `setLanguage` found no font for this locale's language.
pub fn lacksFont(locale: []const u8) bool {
    const missing = fontless.load(.acquire);
    if (missing == 0) return false;
    var buf: [128]u8 = undefined;
    const wanted = fontLanguageOf(normalize(&buf, locale)) orelse return false;
    return std.mem.eql(u8, wanted, font_languages[missing - 1]);
}

/// The locale the user chose here or at login, whether or not it can be shown.
pub fn chosen(configured: []const u8, environ: std.process.Environ) []const u8 {
    if (configured.len != 0) return configured;
    for ([_][]const u8{ "LC_ALL", "LC_MESSAGES", "LANG" }) |key| {
        if (environ.getPosix(key)) |value| if (value.len != 0) return value;
    }
    return "C";
}

pub fn init(environ: std.process.Environ, can_draw: CanDraw) void {
    _ = setLanguage(chosen("", environ), can_draw);
}

/// Strip encoding/modifier and normalize language/country without allocating.
pub fn normalize(buf: []u8, raw: []const u8) []const u8 {
    const end = std.mem.indexOfAny(u8, raw, ".@") orelse raw.len;
    if (end > buf.len) return "en";
    var country = false;
    for (raw[0..end], 0..) |char, i| {
        if (char == '_' or char == '-') {
            buf[i] = '_';
            country = true;
        } else buf[i] = if (country) std.ascii.toUpper(char) else std.ascii.toLower(char);
    }
    const tag = buf[0..end];
    if (std.mem.eql(u8, tag, "c") or std.mem.eql(u8, tag, "posix") or tag.len == 0) return "en";
    return tag;
}

/// Whether `catalog` serves speakers of the normalized `tag` when no catalog
/// has that exact tag. Taiwan, Hong Kong and Macau write Traditional Chinese,
/// so the Simplified catalog is not for them.
pub fn covers(catalog: []const u8, tag: []const u8) bool {
    const base = tag[0 .. std.mem.indexOfScalar(u8, tag, '_') orelse tag.len];
    if (std.mem.eql(u8, catalog, base)) return true;
    if (std.mem.eql(u8, base, "pt")) return std.mem.eql(u8, catalog, "pt_BR");
    if (!std.mem.eql(u8, base, "zh") or !std.mem.eql(u8, catalog, "zh_CN")) return false;
    var parts = std.mem.splitScalar(u8, tag, '_');
    while (parts.next()) |part| for ([_][]const u8{ "TW", "HK", "MO", "HANT" }) |traditional| {
        if (std.mem.eql(u8, part, traditional)) return false;
    };
    return true;
}

/// Stays in English when no installed font can draw the language: boxes would
/// hide even the setting that changes it back.
pub fn setLanguage(raw: []const u8, can_draw: CanDraw) bool {
    var buf: [128]u8 = undefined;
    const tag = normalize(&buf, raw);
    const base = tag[0 .. std.mem.indexOfScalar(u8, tag, '_') orelse tag.len];
    const turkish_changed = turkish.swap(std.mem.eql(u8, base, "tr"), .acq_rel) != std.mem.eql(u8, base, "tr");
    var missing: usize = 0;
    if (fontLanguageOf(tag)) |wanted| if (!can_draw(wanted)) {
        for (font_languages, 1..) |name, i| if (std.mem.eql(u8, name, wanted)) {
            missing = i;
        };
    };
    fontless.store(missing, .release);
    var selected: usize = 0;
    if (missing == 0) for (data.catalogs, 0..) |catalog, i| {
        if (std.mem.eql(u8, catalog.tag, tag)) {
            selected = i + 1;
            break;
        }
    };
    if (selected == 0 and missing == 0) for (data.catalogs, 0..) |catalog, i| {
        if (covers(catalog.tag, tag)) {
            selected = i + 1;
            break;
        }
    };
    const changed = active.swap(selected, .acq_rel) != selected;
    return changed or turkish_changed;
}

pub fn language() []const u8 {
    const index = active.load(.acquire);
    return if (index == 0) "en" else data.catalogs[index - 1].tag;
}

/// Which installed font a catalog's own name needs, null for the bundled ones.
pub fn neededFont(tag: []const u8) ?[:0]const u8 {
    return fontLanguageOf(tag);
}

/// The Fontconfig language for interface text whose characters are drawn
/// differently by language, or null where the environment's locale should
/// decide, such as for a Chinese file name in an English interface.
pub fn fontLanguage() ?[*:0]const u8 {
    return if (fontLanguageOf(language())) |tag| tag.ptr else null;
}

fn fontLanguageOf(tag: []const u8) ?[:0]const u8 {
    if (std.mem.eql(u8, tag, "ja") or std.mem.startsWith(u8, tag, "ja_")) return "ja";
    if (std.mem.eql(u8, tag, "ko") or std.mem.startsWith(u8, tag, "ko_")) return "ko";
    if (std.mem.eql(u8, tag, "zh_TW")) return "zh-tw";
    if (std.mem.eql(u8, tag, "zh_HK") or std.mem.eql(u8, tag, "zh_MO")) return "zh-hk";
    if (std.mem.eql(u8, tag, "zh") or std.mem.startsWith(u8, tag, "zh_")) return "zh-cn";
    return null;
}

/// Chinese, Japanese and Korean have one form for every count.
fn hasOnePluralForm(tag: []const u8) bool {
    const base = tag[0 .. std.mem.indexOfScalar(u8, tag, '_') orelse tag.len];
    return std.mem.eql(u8, base, "zh") or std.mem.eql(u8, base, "ja") or std.mem.eql(u8, base, "ko");
}

pub fn isTurkish() bool {
    return turkish.load(.acquire);
}

pub fn hash(context: []const u8, msgid: []const u8) u64 {
    @setEvalBranchQuota(1000000);
    var value: u64 = 14695981039346656037;
    for (context) |char| value = (value ^ char) *% 1099511628211;
    value = (value ^ 4) *% 1099511628211;
    for (msgid) |char| value = (value ^ char) *% 1099511628211;
    return value;
}

pub fn tr(comptime msgid: []const u8) []const u8 {
    return trc("", msgid);
}

pub fn trZ(comptime msgid: []const u8) [:0]const u8 {
    const value = lookup("", msgid, comptime hash("", msgid), null) orelse return msgid ++ "";
    return value;
}

/// Store a prehashed message in a static UI descriptor, resolve when building UI.
pub const Message = struct {
    source: []const u8,
    key: u64,
    pub fn get(self: Message) []const u8 {
        return lookup("", self.source, self.key, null) orelse self.source;
    }
};
pub fn msg(comptime msgid: []const u8) Message {
    return .{ .source = msgid, .key = comptime hash("", msgid) };
}

/// The translations of a fixed list, for a control that takes a slice.
/// Refreshed by each call; each list has its own storage, so the slice stays
/// valid.
pub fn labels(comptime messages: []const Message) []const []const u8 {
    const Storage = struct {
        var values: [messages.len][]const u8 = undefined;
    };
    inline for (messages, 0..) |message, i| Storage.values[i] = message.get();
    return &Storage.values;
}

pub fn trc(comptime context: []const u8, comptime msgid: []const u8) []const u8 {
    return lookup(context, msgid, comptime hash(context, msgid), null) orelse msgid;
}

pub fn trn(comptime singular: []const u8, comptime plural: []const u8, count: u64) []const u8 {
    return trnc("", singular, plural, count);
}

pub fn trnc(comptime context: []const u8, comptime singular: []const u8, comptime plural: []const u8, count: u64) []const u8 {
    return lookup(context, singular, comptime hash(context, singular), count) orelse if (count == 1) singular else plural;
}

fn lookup(context: []const u8, msgid: []const u8, key: u64, count: ?u64) ?[:0]const u8 {
    const index = active.load(.acquire);
    if (index == 0) return null;
    // Keep catalog probing out of each literal's specialized wrapper. English
    // is one atomic load/branch, and optimized builds share the larger lookup.
    return @call(.never_inline, lookupCatalog, .{ index, context, msgid, key, count });
}

fn lookupCatalog(index: usize, context: []const u8, msgid: []const u8, key: u64, count: ?u64) ?[:0]const u8 {
    const catalog = data.catalogs[index - 1];
    if (lookupTable(catalog.slots, context, msgid, key, if (count) |value| pluralIndex(catalog.tag, value) else 0)) |value| return value;
    // Regional catalogs are sparse overlays. Missing entries inherit the base
    // language before falling back to the English source string.
    const base = catalog.tag[0 .. std.mem.indexOfScalar(u8, catalog.tag, '_') orelse catalog.tag.len];
    for (data.catalogs) |fallback| {
        if (std.mem.eql(u8, fallback.tag, catalog.tag)) continue;
        if (std.mem.eql(u8, fallback.tag, base) or (std.mem.eql(u8, base, "pt") and std.mem.eql(u8, fallback.tag, "pt_BR"))) {
            if (lookupTable(fallback.slots, context, msgid, key, if (count) |value| pluralIndex(fallback.tag, value) else 0)) |value| return value;
        }
    }
    return null;
}

fn lookupTable(table: []const ?data.Entry, context: []const u8, msgid: []const u8, key: u64, form: usize) ?[:0]const u8 {
    if (table.len == 0) return null;
    var slot: usize = @intCast(key % table.len);
    for (0..table.len) |_| {
        const entry = table[slot] orelse return null;
        if (entry.hash == key and std.mem.eql(u8, entry.context, context) and std.mem.eql(u8, entry.msgid, msgid)) {
            if (entry.forms.len == 0) return null;
            const value = entry.forms[@min(form, entry.forms.len - 1)];
            return if (value.len == 0) null else value;
        }
        slot = (slot + 1) % table.len;
    }
    return null;
}

pub fn pluralCount(tag: []const u8) usize {
    if (hasOnePluralForm(tag)) return 1;
    return if (std.mem.eql(u8, tag, "ru") or std.mem.eql(u8, tag, "uk") or std.mem.eql(u8, tag, "pl") or std.mem.eql(u8, tag, "cs")) 3 else 2;
}

pub fn pluralIndex(tag: []const u8, count: u64) usize {
    if (hasOnePluralForm(tag)) return 0;
    if (std.mem.eql(u8, tag, "fr") or std.mem.eql(u8, tag, "pt_BR")) return if (count <= 1) 0 else 1;
    if (std.mem.eql(u8, tag, "ru") or std.mem.eql(u8, tag, "uk")) {
        if (count % 10 == 1 and count % 100 != 11) return 0;
        return if (count % 10 >= 2 and count % 10 <= 4 and (count % 100 < 12 or count % 100 > 14)) 1 else 2;
    }
    if (std.mem.eql(u8, tag, "pl")) {
        if (count == 1) return 0;
        return if (count % 10 >= 2 and count % 10 <= 4 and (count % 100 < 12 or count % 100 > 14)) 1 else 2;
    }
    if (std.mem.eql(u8, tag, "cs")) return if (count == 1) 0 else if (count >= 2 and count <= 4) 1 else 2;
    return if (count == 1) 0 else 1;
}

pub const FormatError = error{ NoSpaceLeft, InvalidFormat, MissingArgument };

/// Named fields may be reordered/repeated by translators; braces escape as {{/}}.
pub fn fmt(buf: []u8, pattern: []const u8, args: anytype) FormatError![]const u8 {
    var writer = std.Io.Writer.fixed(buf);
    try format(&writer, pattern, args);
    return buf[0..writer.end];
}

pub fn allocPrint(allocator: std.mem.Allocator, pattern: []const u8, args: anytype) ![]u8 {
    var writer = std.Io.Writer.Allocating.init(allocator);
    defer writer.deinit();
    try format(&writer.writer, pattern, args);
    return writer.toOwnedSlice();
}

pub fn fmtZ(buf: []u8, pattern: []const u8, args: anytype) FormatError![:0]const u8 {
    if (buf.len == 0) return error.NoSpaceLeft;
    const value = try fmt(buf[0 .. buf.len - 1], pattern, args);
    buf[value.len] = 0;
    return buf[0..value.len :0];
}

fn format(writer: *std.Io.Writer, pattern: []const u8, args: anytype) FormatError!void {
    var i: usize = 0;
    while (i < pattern.len) {
        const char = pattern[i];
        if (char == '{' or char == '}') {
            if (i + 1 < pattern.len and pattern[i + 1] == char) {
                writer.writeByte(char) catch return error.NoSpaceLeft;
                i += 2;
                continue;
            }
            if (char == '}') return error.InvalidFormat;
            const end = std.mem.indexOfScalarPos(u8, pattern, i + 1, '}') orelse return error.InvalidFormat;
            const name = pattern[i + 1 .. end];
            var found = false;
            inline for (@typeInfo(@TypeOf(args)).@"struct".field_names) |field_name| {
                if (std.mem.eql(u8, name, field_name)) {
                    const value = @field(args, field_name);
                    switch (@typeInfo(@FieldType(@TypeOf(args), field_name))) {
                        .int, .comptime_int, .float, .comptime_float => writer.print("{d}", .{value}) catch return error.NoSpaceLeft,
                        .pointer, .array => writer.print("{s}", .{value}) catch return error.NoSpaceLeft,
                        else => @compileError("i18n argument " ++ field_name ++ " must be string or integer, got " ++ @typeName(@FieldType(@TypeOf(args), field_name))),
                    }
                    found = true;
                }
            }
            if (!found) return error.MissingArgument;
            i = end + 1;
        } else {
            writer.writeByte(char) catch return error.NoSpaceLeft;
            i += 1;
        }
    }
}

test "integer CLDR families" {
    const t = std.testing;
    for ([_]u64{ 1, 21 }) |n| try t.expectEqual(@as(usize, 0), pluralIndex("ru", n));
    for ([_]u64{ 2, 22 }) |n| try t.expectEqual(@as(usize, 1), pluralIndex("ru", n));
    for ([_]u64{ 5, 11, 12, 25, 111 }) |n| try t.expectEqual(@as(usize, 2), pluralIndex("ru", n));
    for ([_][]const u8{ "fr", "pt_BR" }) |tag| {
        try t.expectEqual(@as(usize, 0), pluralIndex(tag, 0));
        try t.expectEqual(@as(usize, 0), pluralIndex(tag, 1));
        try t.expectEqual(@as(usize, 1), pluralIndex(tag, 2));
    }
    try t.expectEqual(@as(usize, 2), pluralIndex("pl", 21));
    for ([_][]const u8{ "zh_CN", "ja", "ko" }) |tag| {
        try t.expectEqual(@as(usize, 1), pluralCount(tag));
        for ([_]u64{ 0, 1, 2, 21 }) |n| try t.expectEqual(@as(usize, 0), pluralIndex(tag, n));
    }
}

test "a regional catalog covers its other regions, but not another script" {
    const t = std.testing;
    for ([_][]const u8{ "zh", "zh_SG", "zh_HANS_CN" }) |tag| try t.expect(covers("zh_CN", tag));
    for ([_][]const u8{ "zh_TW", "zh_HK", "zh_HANT", "ja" }) |tag| try t.expect(!covers("zh_CN", tag));
    try t.expect(covers("pt_BR", "pt_PT") and covers("de", "de_AT") and !covers("de", "en"));
}

test "only languages that share Han characters choose a font" {
    const t = std.testing;
    try t.expectEqualStrings("zh-cn", fontLanguageOf("zh_CN").?);
    try t.expectEqualStrings("zh-tw", fontLanguageOf("zh_TW").?);
    try t.expectEqualStrings("zh-hk", fontLanguageOf("zh_HK").?);
    try t.expectEqualStrings("ja", fontLanguageOf("ja").?);
    for ([_][]const u8{ "en", "de", "pt_BR" }) |tag| try t.expectEqual(null, fontLanguageOf(tag));
}

fn noFont(_: [:0]const u8) bool {
    return false;
}

fn anyFont(_: [:0]const u8) bool {
    return true;
}

test "a language without a font stays in English until one is installed" {
    const t = std.testing;
    const env: std.process.Environ = .empty;
    defer _ = setLanguage("C", &anyFont);
    _ = setLanguage("zh_CN.UTF-8", &noFont);
    try t.expectEqualStrings("en", language());
    try t.expectEqualStrings("C", resolve("zh_CN.UTF-8", env));
    try t.expectEqualStrings("zh_CN.UTF-8", chosen("zh_CN.UTF-8", env));
    try t.expectEqualStrings("de_DE.UTF-8", resolve("de_DE.UTF-8", env));
    try t.expect(setLanguage("zh_CN.UTF-8", &anyFont));
    try t.expectEqualStrings("zh_CN", language());
    try t.expectEqualStrings("zh_CN.UTF-8", resolve("zh_CN.UTF-8", env));
    // The bundled fonts draw the rest, so nothing is asked.
    _ = setLanguage("ru_RU.UTF-8", &noFont);
    try t.expectEqualStrings("ru", language());
}

test "named formatting, braces, bounds and malformed fields" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Delete 3: abc? {ok}", try fmt(&buf, "Delete {n}: {name}? {{ok}}", .{ .name = "abc", .n = 3 }));
    try std.testing.expectError(error.MissingArgument, fmt(&buf, "{missing}", .{}));
    try std.testing.expectError(error.InvalidFormat, fmt(&buf, "{name", .{ .name = "abc" }));
    try std.testing.expectError(error.NoSpaceLeft, fmt(buf[0..2], "{name}", .{ .name = "abc" }));
}

test "locale normalization, fallback and fuzzy identity" {
    defer _ = setLanguage("en", &anyFont);
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("pt_BR", normalize(&buf, "pt-br.UTF-8@x"));
    _ = setLanguage("zz_ZZ.UTF-8", &anyFont);
    try std.testing.expectEqualStrings("en", language());
    try std.testing.expectEqualStrings("Cancel", tr("Cancel"));
    _ = setLanguage("tr_TR", &anyFont);
    try std.testing.expect(isTurkish());
}

test "compiled pseudo locale, context, sentinel and English missing fallback" {
    defer _ = setLanguage("en", &anyFont);
    _ = setLanguage("qps", &anyFont);
    try std.testing.expect(!std.mem.eql(u8, "Cancel", tr("Cancel")));
    try std.testing.expectEqual(@as(u8, 0), trZ("Cancel").ptr[trZ("Cancel").len]);
    try std.testing.expectEqualStrings("no such source message", tr("no such source message"));
    _ = setLanguage("en_US.UTF-8", &anyFont);
    try std.testing.expectEqualStrings("Cancel", tr("Cancel"));
    try std.testing.expectEqualStrings("many", trn("one", "many", 0));
}

test "open addressing resolves collisions and confirms context" {
    var slots: [4]?data.Entry = @splat(null);
    const first = hash("", "a");
    const second = hash("", "e");
    try std.testing.expectEqual(first % 4, second % 4);
    slots[first % 4] = .{ .hash = first, .context = "", .msgid = "a", .forms = &.{"A"} };
    slots[(first % 4 + 1) % 4] = .{ .hash = second, .context = "", .msgid = "e", .forms = &.{ "E", "Es" } };
    try std.testing.expectEqualStrings("A", lookupTable(&slots, "", "a", first, 0).?);
    try std.testing.expectEqualStrings("Es", lookupTable(&slots, "", "e", second, 1).?);
    try std.testing.expectEqual(@as(?[:0]const u8, null), lookupTable(&slots, "different context", "e", second, 0));
}
