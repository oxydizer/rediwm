const save_jobs = @import("../config_runtime/save_jobs.zig");
const i18n = @import("i18n");
// Compositor-drawn settings window, opened by the start-menu cog or IPC.
// It is an ordinary window (`Toplevel` backend `.shell`): the toplevel owns
// chrome, stacking, focus, minimize/maximize/resize and the taskbar chip;
// this draws the opaque body into the window's content tree. Shares the file
// manager's charcoal/sidebar styling and the retained shell widget renderer.
// Device and appearance actions reuse the existing sections.
const std = @import("std");
const wlr = @import("wlroots");
const sn = @import("../node.zig");
const pixman = @import("pixman");

const gpa = @import("../main.zig").gpa;
const anim = @import("ui").anim;
const panel_buffer = @import("../panel_buffer.zig");
const panel_paint = @import("../panel_paint.zig");
const panel_present = @import("../panel_present.zig");
const scene_data = @import("../scene_data.zig");
const PanelBuffer = panel_buffer.PanelBuffer;
const Server = @import("../Server.zig");
const Toplevel = @import("../Toplevel.zig");
const ui = @import("ui");
const layout = ui.layout;
const Widget = layout.Widget;

const display_section = @import("sections/display.zig");
const sound_section = @import("sections/sound.zig");
const appearance_section = @import("sections/appearance.zig");
const shortcut_section = @import("sections/shortcuts.zig");
const default_apps_section = @import("sections/default_apps.zig");
const portal_section = @import("sections/portals.zig");
const desktop_section = @import("sections/desktop.zig");
const input_section = @import("sections/input.zig");
const services_section = @import("sections/services.zig");
const printers_section = @import("sections/printers.zig");
const systemd = @import("../systemd.zig");
const users_section = @import("sections/users.zig");
const bluetooth_section = @import("sections/bluetooth.zig");
const region_section = @import("sections/region.zig");
const network_section = @import("sections/network.zig");

const log = std.log.scoped(.control_center);
const welcome_section = @import("welcome.zig");
const settings_search = @import("search.zig");

/// Default content size; a saved size (window_sizes) or a rule wins.
pub const default_width = 960;
pub const default_height = 640;

// .glass-strong uses shared CSS palette and --r-lg.
const theme = @import("ui").theme;
pub const metrics = theme.settings;
pub const sidebarWidth = @import("sidebar.zig").width;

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

pub const frame_padding: layout.Edges = .{ .top = 12, .left = 12, .right = 8, .bottom = 12 };

pub fn viewportWidth(cc: *const ControlCenter) f32 {
    return @max(0, @as(f32, @floatFromInt(cc.panel_box.width)) - sidebarWidth(cc) - frame_padding.left - frame_padding.right);
}

pub fn contentWidth(cc: *const ControlCenter) f32 {
    return @max(0, viewportWidth(cc) - 2 * metrics.content_padding - ui.widgets.scrollbar.gutter(theme.global.scrollbar_width));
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

pub const ControlCenter = @import("ControlCenter.zig");

// ---- Pointer/keyboard entry points, called from Input.zig/Keyboard.zig ----

pub fn pointerMotion(cc: *ControlCenter, sx: f64, sy: f64) void {
    if (cc.appearance.item_drag != null) {
        appearance_section.moveItemDrag(&cc.appearance, @floatCast(sy));
        return;
    }
    const revision = ui.layout.paint_revision;
    ui.input.pointerMotion(&cc.root, @floatCast(sx), @floatCast(sy));
    cc.syncNavHover();
    if (revision != ui.layout.paint_revision) cc.requestWidgetRepaint();
}

/// The pointer is over something else: the scrollbar thumb stops being hovered.
pub fn pointerLeave(cc: *ControlCenter) void {
    const revision = ui.layout.paint_revision;
    ui.input.pointerLeave(&cc.root);
    if (cc.nav_hover.target != null) {
        cc.nav_hover.setTarget(anim.nowMs(), null);
        cc.scheduleFrame();
    }
    if (revision != ui.layout.paint_revision) cc.requestWidgetRepaint();
}

/// Over a taskbar item row, which drags from anywhere but its toggle.
pub fn overDraggable(cc: *ControlCenter, sx: f64, sy: f64) bool {
    return cc.page == .appearance and appearance_section.itemHandle(&cc.appearance, @floatCast(sx), @floatCast(sy)) != null;
}

pub fn pointerButtonDown(cc: *ControlCenter, sx: f64, sy: f64, shift: bool) void {
    const previous_focus = ui.input.current.focused;
    if (@import("number.zig").focused(previous_focus)) |editor| {
        if (!editor.field.contains(@floatCast(sx), @floatCast(sy))) editor.update();
    }
    if (!cc.is_welcome and sx >= cc.body_children[1].computed_x) settings_search.dismiss(cc);
    cc.pointer_down = true;
    if (cc.page == .appearance and appearance_section.beginItemDrag(&cc.appearance, @floatCast(sx), @floatCast(sy))) return;
    ui.input.current.pointerButtonDownWithMods(&cc.root, @floatCast(sx), @floatCast(sy), .{ .shift = shift });
    if (cc.page == .shortcuts and previous_focus != ui.input.current.focused) {
        _ = cc.shortcuts.commitInline(cc, previous_focus);
    }
    cc.requestRepaint();
}

pub fn pointerButtonUp(cc: *ControlCenter, sx: f64, sy: f64) void {
    if (!cc.pointer_down) return;
    if (cc.appearance.item_drag != null) {
        appearance_section.moveItemDrag(&cc.appearance, @floatCast(sy));
        appearance_section.endItemDrag(&cc.appearance, true);
    } else {
        if (cc.server.config.compositor.automatic_sounds and ui.input.current.tree == &cc.root) {
            if (ui.input.current.pressed) |pressed| {
                if (pressed.kind == .button and pressed.kind.button.state != .disabled and
                    pressed.kind.button.on_click != @import("sections/event_sounds.zig").preview and
                    ui.input.findInteractive(ui.input.hitTest(&cc.root, @floatCast(sx), @floatCast(sy))) == pressed)
                    @import("../audio/sounds.zig").emit(cc.server, "button-pressed");
            }
        }
        ui.input.pointerButtonUp(&cc.root, @floatCast(sx), @floatCast(sy));
    }
    cc.pointer_down = false;
    cc.flushSliderLive();
    cc.applyPending();
    cc.requestRepaint();
}

/// `notch` is a detented wheel click, which glides; see `Dispatcher.scrollWheel`.
pub fn scrollWheel(cc: *ControlCenter, sx: f64, sy: f64, delta_px: f32, notch: bool) void {
    if (cc.appearance.item_drag != null) return;
    const revision = ui.layout.paint_revision;
    if (ui.input.scrollWheel(&cc.root, @floatCast(sx), @floatCast(sy), delta_px, if (notch) anim.nowMs() else null)) {
        cc.scroll_gliding = true;
        cc.scheduleFrame();
    }
    if (revision != ui.layout.paint_revision) cc.requestWidgetRepaint();
}

/// The settings body color: the theme's app content background, opaque.
pub fn bodyColor() [4]f32 {
    const fill = theme.global.app_bg;
    return .{ fill[0], fill[1], fill[2], 1 };
}

pub fn pageClicked(owner: ?*anyopaque, id: usize) void {
    const cc: *ControlCenter = @ptrCast(@alignCast(owner orelse return));
    if (cc.search.active) {
        cc.search.pending_result = cc.search.firstInPage(@fromBackingInt(@intCast(id)));
        return;
    }
    cc.search.unavailable = false;
    cc.search.destination = null;
    cc.search.focused = false;
    cc.search.request_focus = false;
    cc.pending_page = @fromBackingInt(@intCast(id));
}

pub fn deviceClicked(owner: ?*anyopaque, id: usize) void {
    const cc: *ControlCenter = @ptrCast(@alignCast(owner orelse return));
    if (id >= cc.device_count) return;
    if (cc.server.audio) |mgr| mgr.setDefaultSink(cc.device_names[id][0..cc.device_name_lens[id]]);
}

pub fn brightnessChanged(owner: ?*anyopaque, _: usize, value: f32) void {
    const cc: *ControlCenter = @ptrCast(@alignCast(owner orelse return));
    const server = cc.server;
    server.brightness.set(server, value);
    cc.brightness_row[2].kind.text.content = std.fmt.bufPrint(&cc.brightness_percent, "{d}%", .{@as(i32, @intFromFloat(@round(value * 100)))}) catch "";
    cc.brightness_row[2].markDirty();
}

pub fn filesSingleClickChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    const cc: *ControlCenter = @ptrCast(@alignCast(owner orelse return));
    saveFilesPreference(cc.server, "files_single_click_open", on);
}

pub fn filesFoldersFirstChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    const cc: *ControlCenter = @ptrCast(@alignCast(owner orelse return));
    saveFilesPreference(cc.server, "files_folders_first", on);
}

pub fn filesAutoFolderSizesChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    const cc: *ControlCenter = @ptrCast(@alignCast(owner orelse return));
    saveFilesPreference(cc.server, "files_auto_folder_sizes", on);
}

pub fn filesAudioPlayerChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    const cc: *ControlCenter = @ptrCast(@alignCast(owner orelse return));
    saveFilesPreference(cc.server, "files_audio_player", on);
}

/// A form button and what it means, for `footerButtons`.
pub const FooterEntry = struct { widget: Widget, role: ui.widgets.dialog_footer.Role };

/// A settings form's buttons in the user's dialog button order (Cancel · OK
/// or OK · Cancel), decided by role, not position. Fills `out` and returns
/// the used part for the caller's row helper, which copies it. A page
/// rebuild after a preference change resets the dispatcher; buttons keep
/// their names, so focus and hover follow them.
pub fn footerButtons(entries: []const FooterEntry, out: []Widget) []Widget {
    const Footer = ui.widgets.dialog_footer.Footer(u8);
    var actions: [ui.widgets.dialog_footer.max_actions]Footer.Action = undefined;
    for (entries, 0..) |entry, i| actions[i] = .{ .id = @intCast(i), .role = entry.role };
    const seq = Footer.sequence(actions[0..entries.len], ui.widgets.dialog_footer.preferred);
    for (seq.slice(), 0..) |index, i| out[i] = entries[index].widget;
    return out[0..seq.len];
}

fn saveFilesPreference(server: *Server, comptime key: []const u8, on: bool) void {
    const save = @import("config").setting_save;
    const Completion = struct {
        fn done(target: *Server, enabled: bool, result: anyerror!void) void {
            result catch |err| {
                std.log.warn("could not save Files setting '{s}': {}", .{ key, err });
                if (target.input.open_control_center) |cc| {
                    cc.default_apps.message = i18n.tr("Could not save the Files setting.");
                    cc.refresh();
                }
                return;
            };
            @field(target.config.compositor, key) = enabled;
        }
    };
    if (comptime std.mem.eql(u8, key, "files_auto_folder_sizes")) {
        save_jobs.queueWith(server, save.saveFilesAutoFolderSizes, .{on}, .{}, on, Completion.done) catch |err| Completion.done(server, on, err);
    } else {
        save_jobs.queueWith(server, save.saveCompositor, .{ key, on }, .{}, on, Completion.done) catch |err| Completion.done(server, on, err);
    }
}
