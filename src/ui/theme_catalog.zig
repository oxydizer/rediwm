//! Every `Theme` token, described for the theme editor: the group it belongs
//! to (what part of the desktop it styles), what kind of value it holds, a
//! readable label, and for numbers the unit, the range `applyKey` accepts and
//! a step and slider range that suit it.
//!
//! Built at compile time from the struct itself, so a new token cannot be
//! forgotten: one that no rule below places in a group stops the build. The
//! rules are ordered; the first that matches wins (exact keys, then prefixes,
//! then the token's type).
const std = @import("std");
const theme = @import("theme.zig");
const theme_file = @import("theme_file.zig");
const Theme = theme.Theme;

pub const Group = enum {
    palette,
    typography,
    window_titlebar,
    window_frame,
    lighting,
    controls,
    dialogs,
    taskbar,
    start_menu,
    dock,
    switcher,
    popups,
    notifications,
    apps,
    settings,
    desktop,
    lock,
    screenshot,
    terminal,

    /// What the editor calls the group: what people see on screen.
    pub fn title(group: Group) []const u8 {
        return switch (group) {
            .palette => "Core colors",
            .typography => "Fonts and sizes",
            .window_titlebar => "Title bar",
            .window_frame => "Window frame",
            .lighting => "Light, relief and glow",
            .controls => "Controls",
            .dialogs => "Dialogs",
            .taskbar => "Taskbar",
            .start_menu => "Start menu",
            .dock => "Dock",
            .switcher => "Switcher and overview",
            .popups => "Popups",
            .notifications => "Notifications",
            .apps => "Apps",
            .settings => "Settings",
            .desktop => "Desktop",
            .lock => "Lock screen",
            .screenshot => "Screenshots",
            .terminal => "Terminal colors",
        };
    }
};

pub const Kind = enum {
    color,
    /// A color, or "inherit" (null) to follow another token.
    optional_color,
    number,
    boolean,
    relief,
    /// A font name, a shape, a path or one of a few words.
    text,
    font_rendering,
};

pub const Unit = enum {
    none,
    /// Logical pixels.
    px,
    /// 0 to 1.
    fraction,
    ms,
    degrees,
    /// A multiplier, 1 meaning unchanged.
    factor,
    /// Percent of a length.
    percent,
};

pub const Entry = struct {
    key: []const u8,
    group: Group,
    kind: Kind,
    label: []const u8,
    unit: Unit = .none,
    /// What `applyKey` accepts (numbers only).
    min: f32 = 0,
    max: f32 = 0,
    /// The end of a slider for it: a useful range inside min..max.
    slider_max: f32 = 0,
    step: f32 = 0,
};

/// Every token, in `Theme`'s field order.
pub const entries: [field_count]Entry = build();
const field_count = @typeInfo(Theme).@"struct".field_names.len;

/// The entry for `key`, or null for a key `Theme` lacks.
pub fn find(key: []const u8) ?*const Entry {
    for (&entries) |*entry| if (std.mem.eql(u8, entry.key, key)) return entry;
    return null;
}

/// The keys of one group, in field order, into `out`.
pub fn keysOf(group: Group, out: [][]const u8) [][]const u8 {
    var count: usize = 0;
    for (entries) |entry| if (entry.group == group and count < out.len) {
        out[count] = entry.key;
        count += 1;
    };
    return out[0..count];
}

// ---- Groups

/// Tokens whose prefix would put them elsewhere, or that have none.
const exact = [_]struct { []const u8, Group }{
    .{ "font", .typography },
    .{ "font_rendering", .typography },
    .{ "mono_font", .typography },
    .{ "font_size", .typography },
    .{ "title_size", .typography },
    .{ "radius", .typography },
    .{ "radius_md", .typography },
    .{ "radius_lg", .typography },
    .{ "text_secondary", .palette },
    .{ "caret", .palette },
    .{ "caret_width", .palette },
    .{ "on_accent", .palette },
    .{ "success", .palette },
    .{ "info", .palette },
    .{ "danger", .palette },
    .{ "shadow", .window_frame },
    .{ "workspace_active_border", .window_frame },
    .{ "window_bg", .window_titlebar },
    .{ "window_fg", .window_titlebar },
    .{ "window_dim", .window_titlebar },
    .{ "window_divider", .window_titlebar },
    .{ "window_close_hover", .window_titlebar },
    .{ "window_close_fg", .window_titlebar },
    .{ "window_close_hover_alpha", .window_titlebar },
    .{ "control_thumb", .controls },
    .{ "button_hover_glow_enabled", .lighting },
    .{ "button_edge_shading", .lighting },
    .{ "toggle_shaded", .lighting },
    .{ "slider_shaded", .lighting },
    .{ "scrollbar_glow", .lighting },
    .{ "taskbar_chip_soft", .taskbar },
    .{ "clock_bold", .taskbar },
    .{ "clock_italic", .taskbar },
    .{ "chip_gap", .taskbar },
    .{ "chip_width", .taskbar },
    .{ "status_connected", .settings },
    .{ "display_tile_border", .settings },
    .{ "polkit_backdrop", .popups },
    .{ "desktop_text_size", .desktop },
    .{ "app_text_size", .typography },
    .{ "app_heading_size", .typography },
    .{ "app_status_size", .typography },
    .{ "button_font_size", .typography },
};

const prefixes = [_]struct { []const u8, Group }{
    .{ "chrome_", .window_titlebar },
    .{ "tab_position", .window_titlebar },
    .{ "stack_position", .window_titlebar },
    .{ "window_top_band", .window_titlebar },
    .{ "window_title_plate", .window_titlebar },
    .{ "window_", .window_frame },
    .{ "shadow_", .window_frame },
    .{ "relief_", .lighting },
    .{ "border_glow", .lighting },
    .{ "button_underglow_", .lighting },
    .{ "start_menu_", .start_menu },
    .{ "start_button_", .taskbar },
    .{ "taskbar_", .taskbar },
    .{ "battery_", .taskbar },
    .{ "dock_", .dock },
    .{ "switcher_", .switcher },
    .{ "mini_map_", .switcher },
    .{ "popup_", .popups },
    .{ "calendar_", .popups },
    .{ "osd_", .popups },
    .{ "power_menu_", .popups },
    .{ "notification_", .notifications },
    .{ "app_", .apps },
    .{ "file_", .apps },
    .{ "image_", .apps },
    .{ "pdf_", .apps },
    .{ "dialog_", .dialogs },
    .{ "settings_", .settings },
    .{ "desktop_", .desktop },
    .{ "lock_", .lock },
    .{ "screenshot_", .screenshot },
    .{ "terminal_", .terminal },
    .{ "button_", .controls },
    .{ "field_", .controls },
    .{ "select_", .controls },
    .{ "checkbox_", .controls },
    .{ "toggle_", .controls },
    .{ "slider_", .controls },
    .{ "segmented_", .controls },
    .{ "stepper_", .controls },
    .{ "swatch_", .controls },
    .{ "pill_", .controls },
    .{ "row_", .controls },
    .{ "scrollbar_", .controls },
    .{ "selection", .palette },
    .{ "shell_", .palette },
};

/// Plain colors without a prefix of their own are the core palette.
fn groupOf(comptime key: []const u8) Group {
    for (exact) |rule| if (std.mem.eql(u8, key, rule[0])) return rule[1];
    for (prefixes) |rule| if (std.mem.startsWith(u8, key, rule[0])) return rule[1];
    const T = @FieldType(Theme, key);
    if (T == [4]f32 or T == ?[4]f32) return .palette;
    @compileError("theme_catalog: no group for theme token '" ++ key ++ "'; add a rule");
}

// ---- Kinds, units and ranges

fn kindOf(comptime T: type) Kind {
    return switch (T) {
        [4]f32 => .color,
        ?[4]f32 => .optional_color,
        f32 => .number,
        bool => .boolean,
        theme.Relief => .relief,
        []const u8 => .text,
        theme.FontRendering => .font_rendering,
        else => @compileError("theme_catalog: no kind for " ++ @typeName(T)),
    };
}

fn unitOf(comptime key: []const u8) Unit {
    const ends = std.mem.endsWith;
    const has = struct {
        fn word(comptime name: []const u8, comptime part: []const u8) bool {
            return std.mem.indexOf(u8, name, part) != null;
        }
    }.word;
    if (ends(u8, key, "_ms")) return .ms;
    if (std.mem.eql(u8, key, "relief_light_angle")) return .degrees;
    if (std.mem.eql(u8, key, "taskbar_length")) return .percent;
    if (std.mem.eql(u8, key, "button_hover_brightness")) return .factor;
    if (std.mem.eql(u8, key, "scrollbar_rest_width") or std.mem.eql(u8, key, "scrollbar_active_width")) return .factor;
    if (ends(u8, key, "_alpha") or ends(u8, key, "_opacity") or ends(u8, key, "_slant") or ends(u8, key, "_grow") or
        std.mem.eql(u8, key, "dialog_glyph_lift") or std.mem.eql(u8, key, "dock_icon_grey") or std.mem.eql(u8, key, "scrollbar_glow")) return .fraction;
    if (std.mem.eql(u8, key, "scrollbar_track_stripe_slope")) return .factor;
    if (has(key, "size") or has(key, "width") or has(key, "height") or has(key, "radius") or has(key, "gap") or
        has(key, "pad") or has(key, "inset") or has(key, "bevel") or has(key, "extent") or has(key, "offset") or
        has(key, "depth") or has(key, "softness") or has(key, "reach") or has(key, "length") or has(key, "period") or
        has(key, "cell") or has(key, "extra")) return .px;
    return .none;
}

/// A slider's useful end: sizes up to a few times their default, fractions
/// and angles over their whole range.
fn sliderMax(comptime unit: Unit, comptime default: f32, comptime range: theme_file.Range) f32 {
    const wanted: f32 = switch (unit) {
        .fraction => 1,
        .degrees => 360,
        .percent => 100,
        .factor => @max(2, default * 2),
        .ms => @max(1000, default * 3),
        .px, .none => @max(32, @ceil(default * 4)),
    };
    return @min(range.max, @max(range.min, wanted));
}

fn stepOf(comptime unit: Unit) f32 {
    return switch (unit) {
        .fraction, .factor => 0.01,
        .ms => 10,
        .degrees, .percent => 1,
        .px, .none => 0.5,
    };
}

// ---- Labels

/// Words spelled out or capitalized in labels.
const words = [_]struct { []const u8, []const u8 }{
    .{ "bg", "background" },
    .{ "fg", "text" },
    .{ "dim", "dim text" },
    .{ "osd", "OSD" },
    .{ "pdf", "PDF" },
    .{ "md", "medium" },
    .{ "lg", "large" },
    .{ "ms", "time" },
    .{ "polkit", "authentication" },
};

fn labelOf(comptime key: []const u8) []const u8 {
    comptime var out: []const u8 = "";
    comptime var parts = std.mem.splitScalar(u8, key, '_');
    comptime var first = true;
    inline while (comptime parts.next()) |part| {
        comptime var word: []const u8 = part;
        inline for (words) |pair| if (comptime std.mem.eql(u8, part, pair[0])) {
            word = pair[1];
        };
        if (first and word.len > 0 and word[0] >= 'a' and word[0] <= 'z') word = [_]u8{word[0] - 32} ++ word[1..];
        out = out ++ (if (first) "" else " ") ++ word;
        first = false;
    }
    return out;
}

fn build() [field_count]Entry {
    @setEvalBranchQuota(400_000);
    var out: [field_count]Entry = undefined;
    const defaults: Theme = .{};
    for (@typeInfo(Theme).@"struct".field_names, 0..) |key, i| {
        const T = @FieldType(Theme, key);
        var entry: Entry = .{ .key = key, .group = groupOf(key), .kind = kindOf(T), .label = labelOf(key) };
        if (T == f32) {
            const range = theme_file.numberRange(key);
            entry.unit = unitOf(key);
            entry.min = range.min;
            entry.max = range.max;
            entry.slider_max = sliderMax(entry.unit, @field(defaults, key), range);
            entry.step = stepOf(entry.unit);
        }
        out[i] = entry;
    }
    return out;
}

test "every theme token is in exactly one group" {
    const names = @typeInfo(Theme).@"struct".field_names;
    try std.testing.expectEqual(names.len, entries.len);
    var counts: [std.enums.values(Group).len]usize = @splat(0);
    for (names, entries) |name, entry| {
        try std.testing.expectEqualStrings(name, entry.key);
        counts[@backingInt(entry.group)] += 1;
    }
    for (entries, 0..) |first, i| for (entries[i + 1 ..]) |second| {
        try std.testing.expect(!std.mem.eql(u8, first.key, second.key));
    };
    // No group is left empty, so the editor offers no blank item.
    for (counts, std.enums.values(Group)) |count, group| std.testing.expect(count > 0) catch |err| {
        std.debug.print("group {s} has no tokens\n", .{@tagName(group)});
        return err;
    };
}

test "number ranges are the ones applyKey enforces, and defaults sit inside" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const defaults: Theme = .{};
    inline for (@typeInfo(Theme).@"struct".field_names) |key| if (@FieldType(Theme, key) == f32) {
        const entry = find(key).?;
        var tokens: Theme = .{};
        var buf: [32]u8 = undefined;
        for ([_]f32{ entry.min, entry.max }) |edge| {
            try theme_file.applyKey(arena.allocator(), &tokens, key, try std.fmt.bufPrint(&buf, "{d}", .{edge}));
        }
        for ([_]f32{ entry.min - 0.5, entry.max + 0.5 }) |outside| {
            try std.testing.expectError(error.InvalidSize, theme_file.applyKey(arena.allocator(), &tokens, key, try std.fmt.bufPrint(&buf, "{d}", .{outside})));
        }
        const default = @field(defaults, key);
        std.testing.expect(default >= entry.min and default <= entry.max and entry.slider_max >= entry.min and entry.slider_max <= entry.max and entry.step > 0) catch |err| {
            std.debug.print("{s}: default {d} range {d}..{d} slider {d}\n", .{ key, default, entry.min, entry.max, entry.slider_max });
            return err;
        };
    };
}

test "groups, kinds and labels read as intended" {
    try std.testing.expectEqual(Group.controls, find("button_relief").?.group);
    try std.testing.expectEqual(Group.lighting, find("relief_light_angle").?.group);
    try std.testing.expectEqual(Unit.degrees, find("relief_light_angle").?.unit);
    try std.testing.expectEqual(@as(f32, 360), find("relief_light_angle").?.slider_max);
    try std.testing.expectEqual(Group.window_titlebar, find("window_title_plate_bevel").?.group);
    try std.testing.expectEqual(Group.window_frame, find("window_border_width").?.group);
    try std.testing.expectEqual(Group.palette, find("accent").?.group);
    try std.testing.expectEqual(Kind.optional_color, find("terminal_red").?.kind);
    try std.testing.expectEqual(Unit.fraction, find("selection_alpha").?.unit);
    try std.testing.expectEqualStrings("Start menu background", find("start_menu_bg").?.label);
    try std.testing.expectEqualStrings("Radius medium", find("radius_md").?.label);
    try std.testing.expectEqual(@as(?*const Entry, null), find("not_a_token"));
    var keys: [64][]const u8 = undefined;
    for (keysOf(.terminal, &keys)) |key| try std.testing.expect(std.mem.startsWith(u8, key, "terminal_"));
}
