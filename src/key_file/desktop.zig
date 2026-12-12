//! A view of [Desktop Entry]. The caller supplies the locale and decides
//! whether the entry is suitable for a menu, a session or another purpose.
const std = @import("std");
const ini = @import("mod.zig");
const Allocator = std.mem.Allocator;
const DesktopEntry = @This();

pub const section = "Desktop Entry";

kind: ?[]const u8 = null,
name: ?[]const u8 = null,
generic_name: ?[]const u8 = null,
comment: ?[]const u8 = null,
icon: ?[]const u8 = null,
exec: ?[]const u8 = null,
try_exec: ?[]const u8 = null,
path: ?[]const u8 = null,
startup_wm_class: ?[]const u8 = null,
url: ?[]const u8 = null,
terminal: bool = false,
dbus_activatable: bool = false,
hidden: bool = false,
no_display: bool = false,
only_show_in: ?ini.List = null,
not_show_in: ?ini.List = null,
keywords: ini.List = .{},
categories: ini.List = .{},
mime_types: ini.List = .{},
desktop_names: ini.List = .{},

pub const Locale = struct {
    lang: []const u8 = "",
    country: []const u8 = "",
    modifier: []const u8 = "",

    /// Borrow the components of lang_COUNTRY.ENCODING@MODIFIER.
    pub fn parse(raw: []const u8) Locale {
        var parts = std.mem.splitScalar(u8, raw, '@');
        const base = std.mem.sliceTo(parts.first(), '.');
        const split = std.mem.indexOfAny(u8, base, "_-") orelse base.len;
        return .{
            .lang = base[0..split],
            .country = if (split < base.len) base[split + 1 ..] else "",
            .modifier = parts.rest(),
        };
    }

    const Match = enum { none, fallback, language, modifier, country, exact };

    fn match(self: Locale, tag: ?[]const u8) Match {
        const other = Locale.parse(tag orelse return .fallback);
        if (self.lang.len == 0 or !std.ascii.eqlIgnoreCase(self.lang, other.lang)) return .none;
        const country = other.country.len != 0;
        const modifier = other.modifier.len != 0;
        if (country and !std.ascii.eqlIgnoreCase(self.country, other.country)) return .none;
        if (modifier and !std.mem.eql(u8, self.modifier, other.modifier)) return .none;
        if (country) return if (modifier) .exact else .country;
        return if (modifier) .modifier else .language;
    }
};

pub const Key = struct {
    name: []const u8,
    locale: ?[]const u8 = null,

    pub fn parse(raw: []const u8) ?Key {
        const bracket = std.mem.indexOfScalar(u8, raw, '[') orelse return .{ .name = raw };
        if (bracket + 2 >= raw.len or raw[raw.len - 1] != ']') return null;
        const tag = raw[bracket + 1 .. raw.len - 1];
        if (std.mem.indexOfAny(u8, tag, "[] \t\r\n") != null) return null;
        return .{ .name = raw[0..bracket], .locale = tag };
    }
};

const Localized = struct {
    raw: ?[]const u8 = null,
    priority: Locale.Match = .none,

    fn consider(self: *Localized, target: Locale, key: Key, value: []const u8) void {
        const priority = target.match(key.locale);
        if (priority == .none or @backingInt(priority) < @backingInt(self.priority)) return;
        self.* = .{ .raw = value, .priority = priority };
    }
};

/// Borrow all fields without interpreting backslashes. The login manager
/// uses this form because its Exec command already contains shell quoting.
/// A missing/empty group or embedded NUL gives null.
pub fn parseRaw(content: []const u8, locale: Locale) ?DesktopEntry {
    if (std.mem.indexOfScalar(u8, content, 0) != null) return null;
    var entry: DesktopEntry = .{};
    var name: Localized = .{};
    var generic: Localized = .{};
    var comment: Localized = .{};
    var icon: Localized = .{};
    var keywords: Localized = .{};
    var pairs = ini.entries(content, section);
    var found = false;
    while (pairs.next()) |pair| {
        const key = Key.parse(pair.key) orelse continue;
        found = true;
        const value = pair.value;
        if (std.mem.eql(u8, key.name, "Name")) {
            name.consider(locale, key, value);
        } else if (std.mem.eql(u8, key.name, "GenericName")) {
            generic.consider(locale, key, value);
        } else if (std.mem.eql(u8, key.name, "Comment")) {
            comment.consider(locale, key, value);
        } else if (std.mem.eql(u8, key.name, "Icon")) {
            icon.consider(locale, key, value);
        } else if (std.mem.eql(u8, key.name, "Keywords")) {
            keywords.consider(locale, key, value);
        } else if (key.locale != null) {
            continue;
        } else if (std.mem.eql(u8, key.name, "Type")) {
            entry.kind = value;
        } else if (std.mem.eql(u8, key.name, "NoDisplay")) {
            entry.no_display = entry.no_display or std.mem.eql(u8, value, "true");
        } else if (std.mem.eql(u8, key.name, "Hidden")) {
            entry.hidden = entry.hidden or std.mem.eql(u8, value, "true");
        } else if (std.mem.eql(u8, key.name, "Terminal")) {
            entry.terminal = std.mem.eql(u8, value, "true");
        } else if (std.mem.eql(u8, key.name, "DBusActivatable")) {
            entry.dbus_activatable = std.mem.eql(u8, value, "true");
        } else if (std.mem.eql(u8, key.name, "TryExec")) {
            entry.try_exec = value;
        } else if (std.mem.eql(u8, key.name, "Exec")) {
            entry.exec = value;
        } else if (std.mem.eql(u8, key.name, "Path")) {
            entry.path = value;
        } else if (std.mem.eql(u8, key.name, "StartupWMClass")) {
            entry.startup_wm_class = value;
        } else if (std.mem.eql(u8, key.name, "URL")) {
            entry.url = value;
        } else if (std.mem.eql(u8, key.name, "Categories")) {
            entry.categories = .{ .raw = value };
        } else if (std.mem.eql(u8, key.name, "MimeType")) {
            entry.mime_types = .{ .raw = value };
        } else if (std.mem.eql(u8, key.name, "DesktopNames")) {
            entry.desktop_names = .{ .raw = value };
        } else if (std.mem.eql(u8, key.name, "OnlyShowIn")) {
            entry.only_show_in = .{ .raw = value };
        } else if (std.mem.eql(u8, key.name, "NotShowIn")) {
            entry.not_show_in = .{ .raw = value };
        }
    }
    if (!found) return null;
    entry.name = name.raw;
    entry.generic_name = generic.raw;
    entry.comment = comment.raw;
    entry.icon = icon.raw;
    entry.keywords = .{ .raw = keywords.raw orelse "" };
    return entry;
}

/// Keep the input and arena alive for as long as the entry. Only selected
/// strings need decoding. List fields are lazy iterators.
pub fn parse(arena: Allocator, content: []const u8, locale: Locale) !?DesktopEntry {
    var entry = parseRaw(content, locale) orelse return null;
    inline for (.{ "name", "generic_name", "comment", "icon", "exec", "try_exec", "path", "startup_wm_class", "url" }) |field| {
        if (@field(entry, field)) |raw| @field(entry, field) = try ini.unescape(arena, raw);
    }
    return entry;
}

/// Require Type=Application and a non-empty display name. Visibility,
/// executable discovery and activation policy are caller decisions.
pub fn application(arena: Allocator, content: []const u8, locale: Locale) !?DesktopEntry {
    const entry = try parse(arena, content, locale) orelse return null;
    if (!std.mem.eql(u8, entry.kind orelse "", "Application") or entry.name == null or entry.name.?.len == 0) return null;
    return entry;
}

pub fn visibleIn(self: *const DesktopEntry, current_desktop: ?[]const u8) bool {
    if (self.hidden or self.no_display) return false;
    var desktops = std.mem.tokenizeScalar(u8, current_desktop orelse return true, ':');
    while (desktops.next()) |desktop| {
        if (self.not_show_in) |excluded| if (mentions(excluded, desktop)) return false;
        if (self.only_show_in) |included| if (mentions(included, desktop)) return true;
    }
    return self.only_show_in == null;
}

fn mentions(list: ini.List, desktop: []const u8) bool {
    var names = list;
    while (names.nextRaw()) |name| {
        if (std.ascii.eqlIgnoreCase(name, desktop)) return true;
    }
    return false;
}

/// Quote for Desktop Entry Exec, before the key-file layer escapes backslashes.
pub fn quoteArgument(a: Allocator, argument: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.append(a, '"');
    for (argument) |char| {
        if (char < 32 or char == 127) return error.InvalidDesktopEntry;
        if (std.mem.indexOfScalar(u8, "\\\"`$", char) != null) try out.append(a, '\\');
        try out.append(a, char);
        if (char == '%') try out.append(a, '%');
    }
    try out.append(a, '"');
    return out.toOwnedSlice(a);
}
