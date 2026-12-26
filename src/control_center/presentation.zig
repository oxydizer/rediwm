//! Backend-independent Settings presentation, shared by both desktop hosts.
const std = @import("std");
const i18n = @import("i18n");
const ui = @import("ui");
const layout = ui.layout;
const Widget = layout.Widget;
const theme = ui.theme;
pub const metrics = theme.settings;

pub const Page = @import("search_index.zig").Page;
pub const page_labels = [_]i18n.Message{ i18n.msg("General"), i18n.msg("Input"), i18n.msg("Displays"), i18n.msg("Audio"), i18n.msg("Network"), i18n.msg("Appearance"), i18n.msg("Keyboard Shortcuts"), i18n.msg("Desktop"), i18n.msg("Bluetooth"), i18n.msg("Region & Language"), i18n.msg("Users"), i18n.msg("Printers"), i18n.msg("Services"), i18n.msg("Power & Battery"), i18n.msg("Keys & Certificates") };
/// Refreshed when a page rebuilds; storage outlives retained widget trees.
/// Each comptime descriptor list owns its own stable slice.
pub fn translatedLabels(comptime messages: []const i18n.Message) []const []const u8 {
    const Storage = struct {
        var labels: [messages.len][]const u8 = undefined;
    };
    inline for (messages, 0..) |message, i| Storage.labels[i] = message.get();
    return &Storage.labels;
}

pub fn pageLabel(id: usize) []const u8 {
    return page_labels[id].get();
}

pub const page_names = [_][]const u8{ "general", "input", "displays", "audio", "network", "appearance", "shortcuts", "desktop", "bluetooth", "region", "users", "printers", "services", "power", "keys" };
pub const page_descriptions = [_]i18n.Message{
    i18n.msg(""),                                                    i18n.msg("Make your mouse and keyboard feel right."),
    i18n.msg("Arrangement, resolution, refresh rate and scaling."),  i18n.msg("Volume, microphones and output devices."),
    i18n.msg("Wired and wireless connections."),                     i18n.msg(""),
    i18n.msg("Choose the keys for your everyday actions."),          i18n.msg("Configure your desktop canvas and panning area."),
    i18n.msg("Connect and manage your Bluetooth devices."),          i18n.msg("Your language, regional formats and calendar preferences."),
    i18n.msg("Review login accounts and automatic-login settings."), i18n.msg("Printer status, jobs and connection diagnostics."),
    i18n.msg("Manage desktop and system services."),                 i18n.msg("Screen, sleep and power-source preferences."),
    i18n.msg("Your SSH keys, public identities and passphrases."),
};
pub const page_icons = [_]layout.IconId{ .settings, .mouse, .display, .music, .wifi, .edit, .keyboard, .squares, .bluetooth, .globe, .users, .print, .settings, .battery, .lock };
pub const max_devices = 16;

pub fn palette() theme.Theme {
    // Settings paints app surfaces even though its host is compositor-owned.
    var tokens = theme.global.forApp();
    tokens.bg = tokens.window_bg;
    tokens.fg = tokens.window_fg;
    tokens.dim = tokens.window_dim;
    tokens.faint = tokens.window_dim;
    tokens.border = tokens.window_border;
    tokens.border_soft = tokens.window_divider;
    tokens.accent = tokens.shell_accent orelse tokens.start_menu_selected_marker;
    tokens.on_accent = tokens.shell_on_accent orelse tokens.window_fg;
    tokens.radius = tokens.settings_radius;
    tokens.start_menu_selected_bg = tokens.app_nav_selected;
    return tokens;
}

pub fn label(value: []const u8, size: f32, dim: bool) Widget {
    const colors = palette();
    return .{ .kind = .{ .text = .{ .content = value, .font_size = size, .weight = if (dim) 400 else metrics.label_weight, .color = if (dim) colors.dim else colors.fg } } };
}

/// Build description lines once, with a UTF-8 fallback for an unbroken word.
/// Children belong to the host's rebuild arena, just like its other widgets.
pub fn paragraph(scale: f32, a: std.mem.Allocator, value: []const u8, width: f32, size: f32, dim: bool) !Widget {
    var lines: std.ArrayList(Widget) = .empty;
    var start: usize = 0;
    while (start < value.len) {
        var end = start;
        var last_space: ?usize = null;
        while (end < value.len) {
            const next = @min(value.len, end + (std.unicode.utf8ByteSequenceLength(value[end]) catch 1));
            if (ui.measure.textNaturalAtScale(value[start..next], .sans, if (dim) 400 else 600, size, scale).w > @max(64, width) and end > start) break;
            if (value[end] == ' ') last_space = end;
            end = next;
        }
        if (end < value.len) if (last_space) |space| {
            if (space > start) end = space;
        };
        try lines.append(a, label(value[start..end], size, dim));
        start = end;
        while (start < value.len and value[start] == ' ') : (start += 1) {}
    }
    return .{ .kind = .container, .direction = .column, .gap = 3, .width = .{ .percent = 1 }, .children = try lines.toOwnedSlice(a) };
}

pub fn pageTitle(value: []const u8) Widget {
    var widget = label(value, metrics.page_size, false);
    widget.kind.text.weight = metrics.heading_weight;
    return widget;
}

pub fn settingLabel(value: []const u8) Widget {
    var widget = label(value, theme.global.app_text_size + metrics.label_size - metrics.control_size, false);
    widget.kind.text.wrap = true;
    return widget;
}

pub fn description(value: []const u8) Widget {
    var widget = label(value, palette().settings_description_size, true);
    widget.kind.text.wrap = true;
    return widget;
}

pub fn rowText(children: *[2]Widget, title: []const u8, detail: []const u8) Widget {
    children.* = .{ settingLabel(title), description(detail) };
    return .{ .kind = .container, .direction = .column, .@"align" = .stretch, .gap = metrics.label_gap, .children = children };
}

/// A card or group title.
pub fn sectionTitle(value: []const u8) Widget {
    const colors = palette();
    return .{ .kind = .{ .text = .{ .content = value, .font_size = colors.settings_title_size, .weight = metrics.heading_weight, .color = colors.fg } } };
}

/// Stands in for a section whose widget tree could not be allocated; it
/// allocates nothing itself.
pub fn outOfMemory() Widget {
    return label(i18n.tr("Not enough memory to show this page."), 13, true);
}

pub fn card(children: []Widget) Widget {
    return .{
        .kind = .{ .rect = .{ .color = theme.global.app_item, .radius = theme.global.settings_card_radius, .relief = theme.global.settings_card_relief } },
        .direction = .column,
        .padding = layout.Edges.all(metrics.card_padding),
        .gap = metrics.row_gap,
        .@"align" = .stretch,
        .width = .{ .percent = 1 },
        .children = children,
    };
}

/// The actual General-page brightness card, with the host's readback and
/// authorized setter. An unavailable device has no interactive slider.
pub fn brightnessCard(children: *[2]Widget, row: *[3]Widget, percent: []u8, level: ?f32, failed: bool, owner: ?*anyopaque, on_change: *const fn (?*anyopaque, usize, f32) void) Widget {
    children.* = .{ sectionTitle(i18n.tr("Brightness")), label(if (failed) i18n.tr("No supported backlight") else i18n.tr("Checking backlight…"), 13, true) };
    if (level) |value| {
        row.* = .{
            .{ .kind = .{ .icon = .{ .id = .brightness, .color = palette().fg } }, .width = .{ .fixed = 24 }, .height = .{ .fixed = 24 } },
            .{ .name = "brightness", .kind = .{ .slider = .{ .style = .settings, .value = value, .min = 0.01, .max = 1, .step = 0.01, .owner = owner, .on_change = on_change } }, .width = .{ .flex = 1 } },
            ui.widgets.slider.valuePill(std.fmt.bufPrint(percent, "{d}%", .{@as(i32, @intFromFloat(@round(value * 100)))}) catch "", 13, palette().dim),
        };
        row[2].width = .{ .fixed = 52 };
        children[1] = .{ .kind = .container, .direction = .row, .gap = 12, .@"align" = .center, .children = row };
    }
    return card(children);
}

/// The same card geometry with the quieter Settings topic surface.
pub fn quietCard(children: []Widget) Widget {
    var result = card(children);
    result.kind.rect.color = theme.global.settings_card_bg;
    return result;
}

/// Width of a grouped-button control: the shared size, or wider when a label
/// would not fit in an equal segment. Two pixels of air stay on each side.
fn segmentedFit(labels: []const []const u8) f32 {
    var widest: f32 = 0;
    for (labels) |text| {
        widest = @max(widest, ui.measure.textNatural(text, .sans, 600, theme.global.font_size).w);
    }
    const count: f32 = @floatFromInt(@max(labels.len, 1));
    return @max(metrics.segmented_width, (widest + 4) * count);
}

/// Keep label and control sizes consistent while reusing native widget data,
/// including the caller's callback, disabled state and accessibility name.
pub fn settingRow(children: *[2]Widget) Widget {
    children[0].width = .{ .flex = 1 };
    const control = &children[1];
    switch (control.kind) {
        .segmented => {
            // A caller can ask for more room than the labels need.
            const preset: f32 = if (control.width == .fixed) control.width.fixed else 0;
            control.width = .{ .fixed = @max(segmentedFit(control.kind.segmented.labels), preset) };
            control.height = .{ .fixed = metrics.control_height };
        },
        .select, .stepper => {
            control.width = .{ .fixed = switch (control.kind) {
                .select => metrics.select_width,
                .stepper => metrics.numeric_width,
                else => unreachable,
            } };
            control.height = .{ .fixed = metrics.control_height };
        },
        .button => control.height = .{ .fixed = metrics.control_height },
        .toggle => {
            control.width = .{ .fixed = metrics.switch_width };
            control.height = .{ .fixed = metrics.control_height };
        },
        .text => {
            const style = control.kind.text;
            // A value longer than the shared column takes its own width.
            control.width = .{ .fixed = @max(metrics.select_width, @ceil(ui.measure.textNatural(style.content, style.family, style.weight, style.font_size).w)) };
            control.kind.text.right_aligned = true;
        },
        else => {},
    }
    return .{ .kind = .container, .setting_row = true, .direction = .row, .justify = .space_between, .@"align" = .center, .gap = metrics.row_gap, .children = children };
}

pub fn allocatedRow(a: std.mem.Allocator, title: []const u8, control: Widget) !Widget {
    const children = try a.create([2]Widget);
    children.* = .{ settingLabel(title), control };
    return settingRow(children);
}

pub fn sliderRow(children: *[2]Widget, controls: *[2]Widget, title: []const u8, slider: Widget, value: []const u8) Widget {
    return sliderRowWithLabel(children, controls, settingLabel(title), slider, value);
}

pub fn sliderRowWithLabel(children: *[2]Widget, controls: *[2]Widget, title: Widget, slider: Widget, value: []const u8) Widget {
    var readout = label(value, metrics.control_size, true);
    readout.kind.text.family = .mono;
    readout.kind.text.right_aligned = true;
    readout.width = .{ .fixed = metrics.slider_value_width };
    controls.* = .{ slider, readout };
    controls[0].width = .{ .flex = 1 };
    controls[0].height = .{ .fixed = metrics.control_height };
    controls[0].kind.slider.style = .settings;
    children.* = .{
        title,
        .{ .kind = .container, .direction = .row, .@"align" = .center, .gap = metrics.row_gap, .width = .{ .fixed = metrics.slider_width }, .children = controls },
    };
    return settingRow(children);
}

pub fn pageGrid(children: []Widget) Widget {
    return .{ .kind = .container, .width = .{ .percent = 1 }, .grid_breakpoint = metrics.grid_breakpoint, .gap = metrics.card_gap, .children = children };
}

pub fn restyle(widget: *Widget) void {
    // The shared radio list already sets the row's text layout and colors.
    if (widget.kind == .row and widget.kind.row.radio) return;
    const pal = palette();
    switch (widget.kind) {
        .slider => |*data| data.style = .settings,
        .toggle => |*data| data.style = .settings,
        // Warnings keep their color.
        .text => |*text| if (!std.meta.eql(text.color, pal.danger)) {
            const is_bright = text.weight >= metrics.label_weight or std.meta.eql(text.color, pal.fg) or (text.color[0] >= 0.75 and text.color[1] >= 0.75 and text.color[2] >= 0.75);
            text.color = if (is_bright) pal.fg else pal.dim;
        },
        else => {},
    }
    if (widget.direction == .column) widget.@"align" = .stretch;
    var has_flex = false;
    for (widget.children) |child| {
        if (child.width == .flex) {
            has_flex = true;
            break;
        }
    }
    for (widget.children) |*child| {
        if (widget.direction == .row and child.kind == .text and child.width == .auto and !has_flex) {
            child.width = .{ .flex = 1 };
            has_flex = true;
        }
        restyle(child);
    }
}

/// The settings body color: the theme's app content background, opaque.
pub fn bodyColor() [4]f32 {
    const fill = theme.global.app_bg;
    return .{ fill[0], fill[1], fill[2], 1 };
}
