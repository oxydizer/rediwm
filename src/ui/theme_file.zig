//! Theme files: locating, loading, parsing and overlaying them, applying keys, color syntax and writing them back.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const log = std.log.scoped(.theme);
const theme = @import("theme.zig");
const window_shape = @import("window_shape.zig");
const readRegular = @import("platform").fs.readRegular;
const Theme = theme.Theme;
pub const Relief = theme.Relief;
const TaskbarToken = theme.TaskbarToken;

/// `REDIWM_THEME`, matching this project's existing env-var config
/// conventions (`REDIWM_SCALE`, `REDIWM_ICON_THEME` in icon_theme.zig).
/// Unset means "use the built-in defaults above", not an error.
pub fn resolvePath(environ: std.process.Environ) ?[]const u8 {
    return environ.getPosix("REDIWM_THEME");
}

/// Best-effort: logs and falls back to defaults on any failure (missing
/// file, malformed TOML) rather than failing compositor startup over a
/// theme file.
pub fn loadGlobal(allocator: Allocator, path: []const u8) void {
    theme.global = load(allocator, path) catch |err| blk: {
        log.warn("loadGlobal: failed to load '{s}': {}, using defaults", .{ path, err });
        break :blk .{};
    };
}

pub fn load(allocator: Allocator, path: []const u8) !Theme {
    const bytes = try readRegular(allocator, path, 1 << 20, true);
    defer allocator.free(bytes);
    return parse(allocator, bytes);
}

// Derive supported keys from Theme so a field cannot be exposed through IPC
// but silently omitted by TOML parsing or Appearance's save.
pub fn keysOf(comptime T: type) []const []const u8 {
    const keys = comptime blk: {
        var count: usize = 0;
        for (@typeInfo(Theme).@"struct".field_names) |field_name| if (@FieldType(Theme, field_name) == T) {
            count += 1;
        };
        var names: [count][]const u8 = undefined;
        var i: usize = 0;
        for (@typeInfo(Theme).@"struct".field_names) |field_name| {
            if (@FieldType(Theme, field_name) == T) {
                names[i] = field_name;
                i += 1;
            }
        }
        break :blk names;
    };
    return &keys;
}

pub const color_keys = keysOf([4]f32);

pub const number_keys = keysOf(f32);

pub const boolean_keys = keysOf(bool);

pub const optional_color_keys = keysOf(?[4]f32);

pub const string_keys = keysOf([]const u8);
pub const relief_keys = keysOf(Relief);

pub fn parseRelief(text: []const u8) ?Relief {
    return std.meta.stringToEnum(Relief, text);
}

/// Parses theme file bytes. String fields (`font`, `mono_font`) are duped
/// with `allocator` and, like `icon_theme.resolveConfig`'s paths, meant to
/// live for the process lifetime — pass a persistent allocator, not an
/// arena that gets torn down.
pub fn parse(allocator: Allocator, bytes: []const u8) !Theme {
    var values: Theme = .{};
    try overlay(allocator, &values, bytes);
    return values;
}

/// Applies `[theme]` keys from `bytes` onto an existing theme, leaving
/// unspecified fields untouched. Used to merge `REDIWM_THEME` over the
/// compositor config's `[theme]` section.
pub fn overlay(allocator: Allocator, values: *Theme, bytes: []const u8) !void {
    var in_theme_section = false;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw_line| {
        const line = stripComment(std.mem.trim(u8, raw_line, " \t\r"));
        if (line.len == 0) continue;
        if (line[0] == '[') {
            const close = std.mem.indexOfScalar(u8, line, ']') orelse continue;
            in_theme_section = std.mem.eql(u8, line[1..close], "theme");
            continue;
        }
        if (!in_theme_section) continue;
        const equals = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..equals], " \t");
        const value = std.mem.trim(u8, line[equals + 1 ..], " \t");
        try applyKey(allocator, values, key, value);
    }
}

/// Test actual key presence in [theme], using the same section and comment
/// rules as overlay. Never infer explicitness from its numeric value.
pub fn hasExplicitKey(bytes: []const u8, key: []const u8) bool {
    var in_theme_section = false;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const line = stripComment(std.mem.trim(u8, raw, " \t\r"));
        if (line.len == 0) continue;
        if (line[0] == '[') {
            const close = std.mem.indexOfScalar(u8, line, ']') orelse continue;
            in_theme_section = std.mem.eql(u8, line[1..close], "theme");
            continue;
        }
        if (!in_theme_section) continue;
        const equals = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (std.mem.eql(u8, std.mem.trim(u8, line[0..equals], " \t"), key)) return true;
    }
    return false;
}

/// Drops a `#` comment that is not inside a quoted string.
pub fn stripComment(line: []const u8) []const u8 {
    var in_string = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const char = line[i];
        if (in_string and char == '\\' and i + 1 < line.len) {
            i += 1;
            continue;
        }
        if (char == '"') in_string = !in_string;
        if (char == '#' and !in_string) return std.mem.trimEnd(u8, line[0..i], " \t");
    }
    return line;
}

test "stripComment observes escaped quotes and backslashes" {
    try std.testing.expectEqualStrings(
        "path = \"some\\\\\"",
        stripComment("path = \"some\\\\\" # outside"),
    );
    try std.testing.expectEqualStrings(
        "command = \"echo \\\"# inside\\\"\"",
        stripComment("command = \"echo \\\"# inside\\\"\" # outside"),
    );
}

/// The values a numeric token accepts: `applyKey` rejects anything outside,
/// and the theme editor's catalog (`theme_catalog.zig`) bounds its
/// controls with it. Sizes are logical px unless the key says otherwise.
pub const Range = struct { min: f32 = 0, max: f32 = 4096 };

pub fn numberRange(comptime name: []const u8) Range {
    const eql = std.mem.eql;
    if (eql(u8, name, "scrollbar_width")) return .{ .min = 4, .max = 24 };
    if (eql(u8, name, "chip_width")) return .{ .min = 64, .max = 400 };
    if (eql(u8, name, "chrome_height")) return .{ .min = 28, .max = 84 };
    if (eql(u8, name, "window_border_width")) return .{ .min = 1, .max = 16 };
    if (eql(u8, name, "window_inner_border_width")) return .{ .max = 16 };
    if (eql(u8, name, "window_band_width")) return .{ .min = 4, .max = 12 };
    if (eql(u8, name, "window_grid_cell")) return .{ .min = 40, .max = 120 };
    if (eql(u8, name, "chrome_control_gap")) return .{ .max = 24 };
    if (eql(u8, name, "window_title_plate_slant")) return .{ .max = 1 };
    if (eql(u8, name, "taskbar_width") or eql(u8, name, "taskbar_icon_width")) return .{ .min = 36, .max = 400 };
    if (eql(u8, name, "taskbar_length")) return .{ .min = 20, .max = 100 };
    if (eql(u8, name, "taskbar_outline_width")) return .{ .max = 8 };
    if (std.mem.endsWith(u8, name, "_alpha") or std.mem.endsWith(u8, name, "_opacity") or eql(u8, name, "dialog_glyph_lift")) return .{ .max = 1 };
    if (eql(u8, name, "image_checker_size")) return .{ .min = 1, .max = 128 };
    if (eql(u8, name, "scrollbar_rest_width") or eql(u8, name, "scrollbar_active_width")) return .{ .min = 0.25, .max = 1.125 };
    return .{};
}

pub fn applyKey(allocator: Allocator, values: *Theme, name_in: []const u8, value: []const u8) !void {
    @setEvalBranchQuota(10000);
    // The marker once lit hovers; saved looks may still use that name.
    const key = if (std.mem.eql(u8, name_in, "app_sidebar_hover_marker")) "app_sidebar_selected_marker" else name_in;
    if (std.mem.eql(u8, key, "font_rendering")) {
        values.font_rendering = std.meta.stringToEnum(theme.FontRendering, try unquote(value)) orelse return error.InvalidFontRendering;
        return;
    }
    inline for (boolean_keys) |name| {
        if (std.mem.eql(u8, key, name)) {
            @field(values, name) = if (std.mem.eql(u8, value, "true")) true else if (std.mem.eql(u8, value, "false")) false else return error.InvalidBoolean;
            return;
        }
    }
    inline for (relief_keys) |name| {
        if (std.mem.eql(u8, key, name)) {
            const text = try unquote(value);
            @field(values, name) = parseRelief(text) orelse return error.InvalidRelief;
            return;
        }
    }
    inline for (string_keys) |name| {
        if (std.mem.eql(u8, key, name)) {
            const text = try unquote(value);
            if (comptime std.mem.eql(u8, name, "stack_position")) {
                if (!std.mem.eql(u8, text, "left") and !std.mem.eql(u8, text, "right")) return error.InvalidStackPosition;
            }
            if (comptime std.mem.eql(u8, name, "tab_position")) {
                if (!std.mem.eql(u8, text, "follow") and !std.mem.eql(u8, text, "top") and !std.mem.eql(u8, text, "side")) return error.InvalidTabPosition;
            }
            if (comptime std.mem.eql(u8, name, "chrome_position")) {
                if (!std.mem.eql(u8, text, "top") and !std.mem.eql(u8, text, "left") and !std.mem.eql(u8, text, "right")) return error.InvalidChromePosition;
            }
            if (comptime std.mem.eql(u8, name, "start_button_icon")) {
                if (text.len > 0 and !std.fs.path.isAbsolute(text)) return error.InvalidIconPath;
            }
            if (comptime std.mem.eql(u8, name, "window_shape") or std.mem.eql(u8, name, "taskbar_shape")) {
                _ = try window_shape.parse(text);
            }
            if (comptime std.mem.eql(u8, name, "window_corner_resize_ease")) {
                _ = std.meta.stringToEnum(@import("anim.zig").Ease, text) orelse return error.InvalidEase;
            }
            @field(values, name) = try allocator.dupe(u8, text);
            return;
        }
    }
    if (std.mem.eql(u8, key, "taskbar_height")) {
        const number = try std.fmt.parseFloat(f32, value);
        if (!std.math.isFinite(number) or number < 0 or number > 4096) return error.InvalidSize;
        values.taskbar_size = number;
        return;
    }
    inline for (number_keys) |name| {
        if (std.mem.eql(u8, key, name)) {
            const number = try std.fmt.parseFloat(f32, value);
            const range = comptime numberRange(name);
            if (!std.math.isFinite(number) or number < range.min or number > range.max) return error.InvalidSize;
            @field(values, name) = number;
            return;
        }
    }
    inline for (optional_color_keys) |name| {
        if (std.mem.eql(u8, key, name)) {
            const text = try unquote(value);
            @field(values, name) = if (std.mem.eql(u8, text, "inherit")) null else try parseColor(text);
            return;
        }
    }
    inline for (color_keys) |name| {
        if (std.mem.eql(u8, key, name)) {
            @field(values, name) = try parseColor(try unquote(value));
            return;
        }
    }
    // Unknown key: ignore, so a newer theme file with extra tokens still
    // loads under an older build.
}

/// Serializes `t` back into this file's tiny TOML dialect, replacing the
/// whole `[theme]` section, and writes it to `path`. Round-trips every value
/// but reformats colors as `rgba(...)` regardless of how the file originally
/// spelled them — this reader has no comments or alternate spellings worth
/// preserving, just the values themselves. Values equal to the defaults are
/// left out, so changing a default reaches everyone who never changed that
/// key. Best-effort: logs
/// and returns without touching the file on any failure, matching
/// `loadGlobal`'s "never crash over a theme file" stance; does not update
/// `global` itself — call `loadGlobal` afterward to do that via the same
/// path malformed-file errors already take.
pub fn save(allocator: Allocator, io: Io, path: []const u8, values: Theme) void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    writeInto(allocator, &buf, values) catch |err| {
        log.warn("save: failed to format '{s}': {}", .{ path, err });
        return;
    };
    Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = buf.items }) catch |err| {
        log.warn("save: failed to write '{s}': {}", .{ path, err });
    };
}

pub fn appendLine(allocator: Allocator, buf: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) !void {
    var line: [160]u8 = undefined;
    try buf.appendSlice(allocator, try std.fmt.bufPrint(&line, fmt, args));
}

/// A color as written: 8-bit channels and alpha to three decimals.
pub fn quantize(color: [4]f32) [4]u32 {
    var channels: [4]u32 = undefined;
    for (0..3) |i| channels[i] = @intFromFloat(@round(std.math.clamp(color[i], 0, 1) * 255));
    channels[3] = @intFromFloat(@round(std.math.clamp(color[3], 0, 1) * 1000));
    return channels;
}

pub fn appendColor(allocator: Allocator, buf: *std.ArrayList(u8), key: []const u8, color: [4]f32) !void {
    const channels = quantize(color);
    try appendLine(allocator, buf, "{s} = \"rgba({d},{d},{d},{d:.3})\"\n", .{ key, channels[0], channels[1], channels[2], std.math.clamp(color[3], 0, 1) });
}

pub fn knownKey(key: []const u8) bool {
    inline for (@typeInfo(Theme).@"struct".field_names) |field_name| if (std.mem.eql(u8, key, field_name)) return true;
    return std.mem.eql(u8, key, "taskbar_height");
}

pub fn writeInto(allocator: Allocator, buf: *std.ArrayList(u8), values: Theme) !void {
    return writeOverrides(allocator, buf, values, .{}, "");
}

pub fn writeOverrides(allocator: Allocator, buf: *std.ArrayList(u8), values: Theme, defaults: Theme, base: []const u8) !void {
    return writeDiff(allocator, buf, values, defaults, base, base.len == 0);
}

/// A previously pinned titlebar height remains pinned when an unrelated
/// appearance edit makes its numeric value equal to the current baseline.
pub fn writeOverridesPreservingChromeHeight(allocator: Allocator, buf: *std.ArrayList(u8), values: Theme, defaults: Theme, base: []const u8, existing: []const u8) !void {
    return writeDiffImpl(allocator, buf, values, defaults, base, base.len == 0, hasExplicitKey(existing, "chrome_height"));
}

pub fn saveOverlay(allocator: Allocator, io: Io, path: []const u8, values: Theme, below: Theme) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    const existing = readRegular(allocator, path, 1 << 20, true) catch |err| switch (err) {
        // Writing to it could wait for ever too.
        error.NotRegular => return err,
        else => null,
    };
    defer if (existing) |bytes| allocator.free(bytes);
    try writeDiffImpl(allocator, &buf, values, below, "", false, if (existing) |bytes| hasExplicitKey(bytes, "chrome_height") else false);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = buf.items });
}

pub fn writeDiff(allocator: Allocator, buf: *std.ArrayList(u8), values: Theme, defaults: Theme, base: []const u8, force_radius: bool) !void {
    return writeDiffImpl(allocator, buf, values, defaults, base, force_radius, false);
}

fn writeDiffImpl(allocator: Allocator, buf: *std.ArrayList(u8), values: Theme, defaults: Theme, base: []const u8, force_radius: bool, force_chrome_height: bool) !void {
    try buf.appendSlice(allocator, "[theme]\n");
    if (base.len > 0) try appendLine(allocator, buf, "base = \"{s}\"\n", .{base});
    if (values.font_rendering != defaults.font_rendering) try appendLine(allocator, buf, "font_rendering = \"{s}\"\n", .{@tagName(values.font_rendering)});
    inline for (boolean_keys) |name| {
        if (@field(values, name) != @field(defaults, name)) try appendLine(allocator, buf, "{s} = {}\n", .{ name, @field(values, name) });
    }
    inline for (relief_keys) |name| {
        if (@field(values, name) != @field(defaults, name)) {
            try appendLine(allocator, buf, "{s} = \"{s}\"\n", .{ name, @tagName(@field(values, name)) });
        }
    }
    inline for (string_keys) |name| {
        if (!std.mem.eql(u8, @field(values, name), @field(defaults, name))) {
            try buf.appendSlice(allocator, name ++ " = \"");
            try buf.appendSlice(allocator, @field(values, name));
            try buf.appendSlice(allocator, "\"\n");
        }
    }
    inline for (number_keys) |name| {
        // Keep the frame radius explicit even at Default, so a legacy
        // compositor.border_radius cannot reappear after saving the theme.
        if (comptime std.mem.eql(u8, name, "radius_lg")) {
            if (force_radius) try appendLine(allocator, buf, "{s} = {d}\n", .{ name, @field(values, name) });
        }
        if ((!force_radius or !std.mem.eql(u8, name, "radius_lg")) and
            (@field(values, name) != @field(defaults, name) or (force_chrome_height and std.mem.eql(u8, name, "chrome_height"))))
            try appendLine(allocator, buf, "{s} = {d}\n", .{ name, @field(values, name) });
    }
    inline for (color_keys) |name| {
        if (!std.meta.eql(quantize(@field(values, name)), quantize(@field(defaults, name)))) try appendColor(allocator, buf, name, @field(values, name));
    }
    // Written only when set: an emitted value would pin these to the accent of
    // whichever palette happened to be current, turning "follow the accent"
    // into a fixed color on the first save.
    inline for (optional_color_keys) |name| {
        const actual = @field(values, name);
        const original = @field(defaults, name);
        const equal = if (actual) |value| (if (original) |other| std.meta.eql(quantize(value), quantize(other)) else false) else original == null;
        if (!equal) {
            if (@field(values, name)) |color| try appendColor(allocator, buf, name, color) else try appendLine(allocator, buf, "{s} = \"inherit\"\n", .{name});
        }
    }
}

/// The `[taskbar_theme]` section for `t`'s taskbar tokens. Values equal to the
/// defaults are left out, as `writeInto` does: the section's presence, not its
/// keys, says a taskbar theme is chosen, and it reads back over the defaults.
pub fn writeTaskbarInto(allocator: Allocator, buf: *std.ArrayList(u8), values: Theme) !void {
    const defaults: Theme = .{};
    try buf.appendSlice(allocator, "[taskbar_theme]\n");
    inline for (@typeInfo(TaskbarToken).@"enum".field_names) |field_name| {
        const value = @field(values, field_name);
        if (comptime @TypeOf(value) == bool) {
            if (value != @field(defaults, field_name)) try appendLine(allocator, buf, "{s} = {}\n", .{ field_name, value });
        } else if (comptime @TypeOf(value) == ?[4]f32) {
            if (value) |color| try appendColor(allocator, buf, field_name, color);
        } else if (!std.meta.eql(quantize(value), quantize(@field(defaults, field_name)))) {
            try appendColor(allocator, buf, field_name, value);
        }
    }
}

pub fn unquote(value: []const u8) ![]const u8 {
    if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') return value[1 .. value.len - 1];
    return error.ExpectedQuotedString;
}

/// Accepts "#rrggbb", "#rrggbbaa", or "rgba(r,g,b,a)" (r/g/b 0-255, a 0-1)
/// and returns straight-alpha RGBA, matching every other `[4]f32` color in
/// this codebase (chrome.Color, Taskbar.Color).
pub fn parseColor(text: []const u8) ![4]f32 {
    if (text.len > 0 and text[0] == '#') return parseHex(text);
    if (std.mem.startsWith(u8, text, "rgba(")) return parseRgba(text);
    return error.InvalidColor;
}

pub fn parseHex(text: []const u8) ![4]f32 {
    if (text.len != 7 and text.len != 9) return error.InvalidColor;
    const r = try std.fmt.parseInt(u8, text[1..3], 16);
    const g = try std.fmt.parseInt(u8, text[3..5], 16);
    const b = try std.fmt.parseInt(u8, text[5..7], 16);
    const alpha: u8 = if (text.len == 9) try std.fmt.parseInt(u8, text[7..9], 16) else 255;
    return .{
        @as(f32, @floatFromInt(r)) / 255.0,
        @as(f32, @floatFromInt(g)) / 255.0,
        @as(f32, @floatFromInt(b)) / 255.0,
        @as(f32, @floatFromInt(alpha)) / 255.0,
    };
}

pub fn parseRgba(text: []const u8) ![4]f32 {
    if (!std.mem.endsWith(u8, text, ")")) return error.InvalidColor;
    const inner = text["rgba(".len .. text.len - 1];
    var comps: [4]f32 = .{ 0, 0, 0, 1 };
    var parts = std.mem.splitScalar(u8, inner, ',');
    var i: usize = 0;
    while (parts.next()) |part| : (i += 1) {
        if (i >= 4) return error.InvalidColor;
        const value = try std.fmt.parseFloat(f32, std.mem.trim(u8, part, " \t"));
        if (!std.math.isFinite(value) or value < 0 or value > (if (i < 3) @as(f32, 255) else 1)) return error.InvalidColor;
        comps[i] = if (i < 3) value / 255.0 else value;
    }
    if (i < 3) return error.InvalidColor;
    return comps;
}
