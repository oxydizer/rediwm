//! Applying pending changes, rebuilding the tree and relayout on resize.

const std = @import("std");
const gpa = @import("../main.zig").gpa;
const anim = @import("ui").anim;
const ui = @import("ui");
const layout = ui.layout;
const display_section = @import("sections/display.zig");
const appearance_section = @import("sections/appearance.zig");
const services_section = @import("sections/services.zig");
const bluetooth_section = @import("sections/bluetooth.zig");
const network_section = @import("sections/network.zig");
const log = std.log.scoped(.control_center);
const welcome_section = @import("welcome.zig");
const settings_search = @import("search.zig");
const Page = @import("search_index.zig").Page;
const panel = @import("panel.zig");
const sidebar = @import("sidebar.zig");
const ControlCenter = @import("ControlCenter.zig");

pub fn applyOutputPatch(cc: *ControlCenter, output: *@import("../Output.zig"), patch: @import("config").output_config.Patch) void {
    cc.display.failed = false;
    cc.display.save_failed = false;
    output.applyAndPersist(patch) catch |err| {
        log.warn("could not apply display settings: {}", .{err});
        if (err == error.OutputSaveFailed) cc.display.save_failed = true else cc.display.failed = true;
    };
}

pub fn applyPending(cc: *ControlCenter) void {
    if (cc.search.pending_result != null) {
        settings_search.apply(cc);
        return;
    }
    if (cc.page == .services) services_section.apply(&cc.services, cc);
    cc.shortcuts.apply(cc);
    if (cc.page == .power) @import("sections/power.zig").apply(cc);
    if (cc.page == .displays) {
        const split_patch = cc.display.split_editor.pending orelse display_section.pendingDivider(&cc.display);
        cc.display.split_editor.pending = null;
        if (split_patch) |patch| {
            cc.selectDisplayOutput(patch.output);
            cc.display.failed = false;
            cc.display.save_failed = false;
            @import("../head/split_controls.zig").apply(cc.server, patch) catch |err| {
                log.warn("could not change the display split: {}", .{err});
                if (err == error.OutputSaveFailed) cc.display.save_failed = true else cc.display.failed = true;
            };
            cc.relayout();
            cc.requestRepaint();
            return;
        }
        const arranged = display_section.pendingArrangement(&cc.display);
        if (arranged) |placements| {
            cc.display.failed = false;
            cc.display.save_failed = false;
            @import("../Output.zig").arrange(cc.server, placements) catch |err| {
                log.warn("could not arrange displays: {}", .{err});
                if (err == error.OutputSaveFailed) cc.display.save_failed = true else cc.display.failed = true;
            };
        }
        const picked = display_section.pendingArrangementSelection(&cc.display);
        if (picked) |name| cc.selectDisplayOutput(name);
        if (arranged != null or picked != null) {
            cc.relayout();
            cc.requestRepaint();
            return;
        }
        if (display_section.pendingMakeMain(&cc.display)) {
            const output = @import("../Output.zig").fromWlr(cc.selectedDisplayOutput() orelse return) orelse return;
            cc.applyOutputPatch(output, .{ .primary = true });
            cc.relayout();
            cc.requestRepaint();
            return;
        }
        if (display_section.pendingScale(&cc.display)) |change| {
            const Output = @import("../Output.zig");
            const output = Output.fromWlr(cc.selectedDisplayOutput() orelse return) orelse return;
            const configured: ?f32 = switch (change) {
                .auto => null,
                .factor => |factor| factor,
            };
            cc.applyOutputPatch(output, .{ .scale = configured, .auto_scale = configured == null });
            cc.relayout();
            cc.requestRepaint();
            return;
        }
        if (display_section.pendingXwaylandScale(&cc.display)) |factor| {
            cc.display.failed = false;
            cc.display.save_failed = false;
            @import("config").setting_save.saveCompositor(gpa, cc.server.io, cc.server.config.path, "xwayland_scale", factor) catch |err| {
                log.warn("could not save Xwayland scale: {}", .{err});
                cc.display.save_failed = true;
            };
            if (!cc.display.save_failed) @import("../config_runtime/watcher.zig").reloadConfig(cc.server);
            cc.relayout();
            cc.requestRepaint();
            return;
        }
        const selected_output = @import("../Output.zig").fromWlr(cc.selectedDisplayOutput() orelse return) orelse return;
        if (display_section.pendingMode(&cc.display, selected_output.head.wlr_output)) |mode| {
            const output = @import("../Output.zig").fromWlr(cc.selectedDisplayOutput() orelse return) orelse return;
            cc.applyOutputPatch(output, .{ .width = mode.width, .height = mode.height, .refresh_mhz = mode.refresh });
            cc.relayout();
            cc.requestRepaint();
            return;
        }

        if (display_section.pendingTransform(&cc.display)) |transform| {
            const output = @import("../Output.zig").fromWlr(cc.selectedDisplayOutput() orelse return) orelse return;
            cc.applyOutputPatch(output, .{ .transform = transform });
            cc.relayout();
            cc.requestRepaint();
        }
        if (display_section.pendingAdaptiveSync(&cc.display)) |mode| {
            const output = @import("../Output.zig").fromWlr(cc.selectedDisplayOutput() orelse return) orelse return;
            cc.applyOutputPatch(output, .{ .adaptive_sync = mode });
            cc.relayout();
            cc.requestRepaint();
        }
        if (display_section.pendingScrollDirection(&cc.display)) |direction| {
            const output = @import("../Output.zig").fromWlr(cc.selectedDisplayOutput() orelse return) orelse return;
            cc.applyOutputPatch(output, .{ .scroll_direction = direction });
            cc.relayout();
            cc.requestRepaint();
        }
        if (display_section.pendingHdr(&cc.display)) |mode| {
            const output = @import("../Output.zig").fromWlr(cc.selectedDisplayOutput() orelse return) orelse return;
            cc.applyOutputPatch(output, .{ .hdr = mode });
            cc.relayout();
            cc.requestRepaint();
        }
        if (display_section.pendingSdrWhite(&cc.display)) |nits| {
            const output = @import("../Output.zig").fromWlr(cc.selectedDisplayOutput() orelse return) orelse return;
            cc.applyOutputPatch(output, .{ .sdr_white = nits });
            cc.relayout();
            cc.requestRepaint();
        }
    }
    if (cc.pending_page) |page| {
        cc.pending_page = null;
        cc.desktop.header_zone = null;
        cc.selectPage(page);
    }
}

/// `buildTree`, keeping each slider's hover and feedback look and each
/// switch's slide across it when the page is the same: a theme slider's save
/// rebuilds the page the moment the button is released, under a pointer that
/// is still on it, and a switch's change rebuilds before its knob has moved.
pub fn rebuildTree(cc: *ControlCenter) void {
    const hovered_nav = if (cc.nav_hover.target) |cell| blk: {
        const row: usize = @intCast(cell.row);
        break :blk if (row < cc.sidebar_children[1].children.len) cc.nav_rows[row].kind.row.id else null;
    } else null;
    const same_page = cc.built_page == cc.page;
    const saved_nav = if (cc.built_page != null and !cc.is_welcome) cc.sidebar_children[1].kind.scroll_container else null;
    const saved_scroll = if (same_page and cc.body_children[1].kind == .scroll_container and !cc.search.empty() and !cc.search.built_empty and !cc.search.reset_scroll) cc.body_children[1].kind.scroll_container else null;
    var focus_name: [96]u8 = undefined;
    const focused_name = if (same_page and !cc.search.request_focus) retainedFocusName(ui.input.current.focused, &focus_name) else null;
    var saved: ui.widgets.slider.Saved = .{};
    var knobs: ui.widgets.toggle.Saved = .{};
    var menu: ui.widgets.select.Saved = .{};
    if (same_page) {
        ui.widgets.slider.capture(&cc.root, &saved);
        ui.widgets.toggle.capture(&cc.root, &knobs);
        if (!cc.search.request_focus) ui.widgets.select.capture(&cc.root, &menu, ui.input.current.focused);
    }
    cc.buildTree();
    if (saved_nav) |state| cc.sidebar_children[1].kind.scroll_container = state;
    if (hovered_nav) |id| {
        if (cc.navIndex(@fromBackingInt(@intCast(id)))) |row| {
            cc.nav_hover.setTarget(anim.nowMs(), .{ .col = 0, .row = @intCast(row) });
            cc.nav_rows[row].kind.row.state = .hover;
            ui.input.adoptHover(&cc.root, &cc.nav_rows[row]);
        } else cc.nav_hover.setTarget(anim.nowMs(), null);
    }
    if (saved_scroll) |state| if (cc.body_children[1].kind == .scroll_container) {
        cc.body_children[1].kind.scroll_container = state;
    };
    if (same_page) {
        if (ui.widgets.slider.restore(&cc.root, &saved)) |hovered| ui.input.adoptHover(&cc.root, hovered);
        ui.widgets.toggle.restore(&cc.root, &knobs);
        if (ui.widgets.select.restore(&cc.root, &menu)) |widget| {
            ui.input.current.focus(&cc.root, widget);
        } else if (focused_name) |name| {
            if (ui.input.current.focused == null) if (settings_search.find(&cc.root, name, "")) |widget|
                ui.input.current.focus(&cc.root, widget);
        }
    }
}

fn retainedFocusName(focused: ?*layout.Widget, buffer: []u8) ?[]const u8 {
    const widget = focused orelse return null;
    const name = widget.name orelse return null;
    if (widget.kind != .slider and widget.kind != .select and widget.kind != .toggle and widget.kind != .button and @import("number.zig").focused(widget) == null) return null;
    if (name.len > buffer.len) return null;
    @memcpy(buffer[0..name.len], name);
    return buffer[0..name.len];
}

pub fn relayout(cc: *ControlCenter) void {
    cc.layout_pending = false;
    if (cc.panel_box.width <= 0 or cc.panel_box.height <= 0) return;
    cc.rebuildTree();
    cc.layoutContent();
    cc.scheduleFrame();
}

pub fn layoutContent(cc: *ControlCenter) void {
    cc.background.invalidate();
    const width: f32 = @floatFromInt(cc.panel_box.width);
    const height: f32 = @floatFromInt(cc.panel_box.height);
    if (cc.search.restore_scroll and cc.body_children[1].kind == .scroll_container) {
        cc.body_children[1].kind.scroll_container = cc.search.saved_scroll;
        cc.search.restore_scroll = false;
    }
    ui.measure.measureAtScale(&cc.root, width, height, cc.toplevel.render_scale);
    ui.arrange.arrange(&cc.root, 0, 0, width, height);
    if (cc.shortcuts.reveal_inline_focus) {
        cc.shortcuts.reveal_inline_focus = false;
        if (cc.showingPage(.shortcuts)) {
            if (ui.input.current.focused) |focused| {
                if (focused.name != null and
                    std.mem.eql(u8, focused.name.?, "shortcut_command"))
                {
                    var parent = focused.parent;
                    while (parent) |ancestor| : (parent = ancestor.parent) {
                        if (ancestor.kind == .scroll_container)
                            ui.widgets.scroll_container.ensureVisibleChild(ancestor, focused);
                    }
                }
            }
        }
    }
    if (!cc.search.empty() and ui.input.current.focused != &cc.search.field) {
        if (cc.page == .appearance) appearance_section.restoreItemFocus(&cc.appearance);
        if (cc.page == .network) network_section.restoreFocus(&cc.network, cc);
        if (cc.page == .bluetooth) bluetooth_section.restoreFocus(&cc.bluetooth, cc);
        if (cc.page == .printers) cc.printers.restoreFocus(cc);
        if (cc.page == .keys) cc.key_settings.restoreFocus(cc);
    }
    if (!cc.is_welcome and cc.reveal_nav) {
        cc.reveal_nav = false;
        if (cc.navIndex(cc.page)) |index| ui.widgets.scroll_container.ensureVisibleChild(&cc.sidebar_children[1], &cc.nav_rows[index]);
    }
    settings_search.reveal(cc);
    cc.dirty = true;
}

/// Only structural breakpoints need a new tree. Ordinary resize frames
/// retain fields, scroll positions and settings data (including filesystem lists).
pub fn resizeNeedsTree(cc: *const ControlCenter) bool {
    if (cc.is_welcome) return (cc.root.computed_width < 680) != (cc.panel_box.width < 680) or (cc.root.computed_height < 740) != welcome_section.compact(cc);
    const old = cc.root.computed_width;
    if ((old < panel.metrics.sidebar_narrow_breakpoint) != sidebar.compact(cc)) return true;
    const width: f32 = @floatFromInt(cc.panel_box.width);
    const thresholds: []const f32 = switch (cc.page) {
        .shortcuts => &.{660},
        .desktop => &.{760},
        .network => &.{1000},
        .printers => &.{ 660, 760 },
        .region => &.{900},
        .services => &.{ 660, 752, 928, 1040 },
        else => &.{},
    };
    for (thresholds) |at| if ((old < at) != (width < at)) return true;
    return false;
}

pub fn resizeLayout(cc: *ControlCenter) void {
    if (cc.is_welcome) {
        cc.root.width = .{ .fixed = @floatFromInt(cc.panel_box.width) };
        cc.root.height = .{ .fixed = @floatFromInt(cc.panel_box.height) };
        return;
    }
    @import("tree.zig").resizeViewport(cc);
    if (cc.page == .network) if (cc.network.list) |list| {
        list.height = .{ .fixed = @max(220, @as(f32, @floatFromInt(cc.panel_box.height)) - 345) };
    };
    if (cc.page == .bluetooth) if (cc.bluetooth.list) |list| {
        list.height = .{ .fixed = if (panel.contentWidth(cc) < panel.metrics.grid_breakpoint) 220 else @max(240, @as(f32, @floatFromInt(cc.panel_box.height)) - 270) };
    };
    cc.root.width = .{ .fixed = @floatFromInt(cc.panel_box.width) };
    cc.root.height = .{ .fixed = @floatFromInt(cc.panel_box.height) };
    cc.root.linkParents();
}

pub fn navIndex(cc: *const ControlCenter, page: Page) ?usize {
    if (cc.is_welcome) return null;
    for (cc.sidebar_children[1].children, 0..) |row, i| {
        if (row.kind == .row and row.kind.row.id == @backingInt(page)) return i;
    }
    return null;
}
