//! Shared Settings portal wire format. No compositor or session policy.
const std = @import("std");
const wire = @import("dbus").wire;

/// Must match `DBusName` in `data/rediwm.portal`.
pub const bus_name = "org.freedesktop.impl.portal.desktop.rediwm";
pub const object_path = "/org/freedesktop/portal/desktop";
pub const interface = "org.freedesktop.impl.portal.Settings";

pub const appearance_namespace = "org.freedesktop.appearance";
pub const color_scheme_key = "color-scheme";
pub const gnome_interface_namespace = "org.gnome.desktop.interface";
pub const enable_animations_key = "enable-animations";
pub const gtk_theme_key = "gtk-theme";
pub const not_found_error = "org.freedesktop.portal.Error.NotFound";

/// `org.freedesktop.appearance` `color-scheme` values.
pub const ColorScheme = enum(u32) {
    no_preference = 0,
    prefer_dark = 1,
    prefer_light = 2,
};

/// Off is an explicit light preference rather than "no preference": the
/// latter lets gtk's gsettings value through, and a desktop that exports no
/// preference at all is exactly what browsers read as dark.
pub fn colorScheme(dark_mode: bool) ColorScheme {
    return if (dark_mode) .prefer_dark else .prefer_light;
}

/// Namespace patterns as xdg-desktop-portal documents them: an empty list or
/// an empty string matches everything, and a trailing `*` matches a prefix.
pub fn namespaceMatches(pattern: []const u8, namespace: []const u8) bool {
    if (pattern.len == 0) return true;
    if (pattern[pattern.len - 1] == '*') return std.mem.startsWith(u8, namespace, pattern[0 .. pattern.len - 1]);
    return std.mem.eql(u8, pattern, namespace);
}

/// `a{sa{sv}}` for ReadAll. `patterns` is the request's `as` array reader.
pub fn writeReadAll(body: *wire.Writer, patterns: wire.Reader, scheme: ColorScheme, enable_animations: ?bool, gtk_theme: ?[]const u8) !void {
    var reader = patterns;
    var match_appearance = reader.offset == reader.bytes.len;
    var match_gnome = match_appearance;
    while (reader.offset < reader.bytes.len) {
        const pattern = try reader.string();
        if (namespaceMatches(pattern, appearance_namespace)) match_appearance = true;
        if (namespaceMatches(pattern, gnome_interface_namespace)) match_gnome = true;
    }
    const namespaces = try body.beginArray(8);
    if (match_appearance) {
        try body.alignTo(8);
        try body.string(appearance_namespace);
        const values = try body.beginArray(8);
        try body.alignTo(8);
        try body.string(color_scheme_key);
        try body.variant("u");
        try body.uint32(@backingInt(scheme));
        try body.endArray(values);
    }
    if (match_gnome and (enable_animations != null or gtk_theme != null)) {
        try body.alignTo(8);
        try body.string(gnome_interface_namespace);
        const values = try body.beginArray(8);
        if (enable_animations) |enabled| {
            try body.alignTo(8);
            try body.string(enable_animations_key);
            try body.variant("b");
            try body.boolean(enabled);
        }
        if (gtk_theme) |name| {
            try body.alignTo(8);
            try body.string(gtk_theme_key);
            try body.variant("s");
            try body.string(name);
        }
        try body.endArray(values);
    }
    try body.endArray(namespaces);
}

pub fn writeSettingChanged(body: *wire.Writer, scheme: ColorScheme) !void {
    try body.string(appearance_namespace);
    try body.string(color_scheme_key);
    try body.variant("u");
    try body.uint32(@backingInt(scheme));
}

pub fn isColorScheme(namespace: []const u8, key: []const u8) bool {
    return std.mem.eql(u8, namespace, appearance_namespace) and std.mem.eql(u8, key, color_scheme_key);
}

pub fn writeColorScheme(body: *wire.Writer, scheme: ColorScheme) !void {
    try body.variant("u");
    try body.uint32(@backingInt(scheme));
}

test "native settings portal shared scheme and namespace protocol" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |dark| {
        const expected: u32 = if (dark) 1 else 2;
        var body: wire.Writer = .{ .allocator = a };
        defer body.deinit();
        try writeColorScheme(&body, colorScheme(dark));
        var reader: wire.Reader = .{ .bytes = body.bytes.items };
        try std.testing.expectEqualStrings("u", try reader.variant());
        try std.testing.expectEqual(expected, try reader.uint32());
        try reader.done();
        body.bytes.clearRetainingCapacity();
        try writeSettingChanged(&body, colorScheme(dark));
        reader = .{ .bytes = body.bytes.items };
        try std.testing.expectEqualStrings(appearance_namespace, try reader.string());
        try std.testing.expectEqualStrings(color_scheme_key, try reader.string());
        try std.testing.expectEqualStrings("u", try reader.variant());
        try std.testing.expectEqual(expected, try reader.uint32());
        try reader.done();
    }
    try std.testing.expect(isColorScheme(appearance_namespace, color_scheme_key));
    try std.testing.expect(!isColorScheme(gnome_interface_namespace, color_scheme_key));
    try std.testing.expect(namespaceMatches("org.freedesktop.*", appearance_namespace));
    try std.testing.expect(!namespaceMatches("org.gnome.*", appearance_namespace));
}
