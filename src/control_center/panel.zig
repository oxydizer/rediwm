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

const gpa = @import("memory").gpa;
const anim = @import("ui").anim;
const panel_buffer = @import("../panel_buffer.zig");
const panel_paint = @import("../panel_paint.zig");
const panel_present = @import("../panel_present.zig");
const scene_data = @import("../scene_data.zig");
const PanelBuffer = panel_buffer.PanelBuffer;
const Server = @import("Host.zig");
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
const presentation = @import("presentation.zig");
pub const metrics = presentation.metrics;
pub const sidebarWidth = @import("sidebar.zig").width;

pub const Page = presentation.Page;
pub const page_labels = presentation.page_labels;
pub const translatedLabels = presentation.translatedLabels;
pub const pageLabel = presentation.pageLabel;
pub const page_names = presentation.page_names;
pub const page_descriptions = presentation.page_descriptions;
pub const page_icons = presentation.page_icons;
pub const max_devices = presentation.max_devices;
pub const palette = presentation.palette;
pub const label = presentation.label;
pub const paragraph = presentation.paragraph;
pub const pageTitle = presentation.pageTitle;
pub const settingLabel = presentation.settingLabel;
pub const description = presentation.description;
pub const rowText = presentation.rowText;
pub const sectionTitle = presentation.sectionTitle;
pub const outOfMemory = presentation.outOfMemory;
pub const card = presentation.card;
pub const quietCard = presentation.quietCard;
pub const settingRow = presentation.settingRow;
pub const allocatedRow = presentation.allocatedRow;
pub const sliderRow = presentation.sliderRow;
pub const sliderRowWithLabel = presentation.sliderRowWithLabel;

pub const frame_padding: layout.Edges = .{ .top = 12, .left = 12, .right = 8, .bottom = 12 };

pub fn viewportWidth(cc: *const ControlCenter) f32 {
    return @max(0, @as(f32, @floatFromInt(cc.panel_box.width)) - sidebarWidth(cc) - frame_padding.left - frame_padding.right);
}

pub fn contentWidth(cc: *const ControlCenter) f32 {
    return @max(0, viewportWidth(cc) - 2 * metrics.content_padding - ui.widgets.scrollbar.gutter(theme.global.scrollbar_width));
}

pub const pageGrid = presentation.pageGrid;
pub const restyle = presentation.restyle;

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
    } else ui.input.pointerButtonUp(&cc.root, @floatCast(sx), @floatCast(sy));
    cc.pointer_down = false;
    cc.flushSliderLive();
    input_section.commitSpeed(&cc.input);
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

pub const bodyColor = presentation.bodyColor;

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
    cc.server.link.act(.{ .brightness = value }, null);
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
