const Server = @import("../Host.zig");
const save_jobs = @import("../../config_runtime/save_jobs.zig");
const i18n = @import("i18n");
// Editable output modes, including backend-tested lower resolutions. Apply
// selections after input dispatch: a modeset rebuilds output-local trees.
const std = @import("std");

const layout = @import("ui").layout;
const theme = @import("ui").theme;
const Widget = layout.Widget;
const main = @import("memory");
const panel = @import("../panel.zig");
const setting_save = @import("config").setting_save;
const output_transform = @import("config").output_transform;
const types = @import("../../ipc/protocol_settings.zig");
const Output = types.Output;
const output_config = @import("config").output_config;
const ScrollDirection = output_config.ScrollDirection;
const display_arrangement = @import("display_arrangement.zig");
const buildArrangement = display_arrangement.buildArrangement;
pub const pendingArrangement = display_arrangement.pendingArrangement;
pub const pendingArrangementSelection = display_arrangement.pendingArrangementSelection;
pub const pendingMakeMain = display_arrangement.pendingMakeMain;

/// Row slots; every access goes through these so inserting a row cannot leave
/// a stale index reading a `.select` widget as `.text` (a live-session panic).
const row_monitor = 0;
const row_enabled = 1;
const row_resolution = 2;
const row_refresh = 3;
const row_scale = 4;
const row_xwayland = 5;
const row_transform = 6;
const row_adaptive_sync = 7;
const row_scroll_direction = 8;
const row_name = 9;
const row_count = 10;
const scale_labels = blk: {
    @setEvalBranchQuota(20000);
    var labels: [42][]const u8 = undefined;
    labels[0] = "Automatic";
    for (1..labels.len) |i| labels[i] = std.fmt.comptimePrint("{d}%", .{100 + (i - 1) * 5});
    break :blk labels;
};
const xwayland_labels = blk: {
    // Formatting all 61 explicit scale choices costs more than the output-scale table.
    @setEvalBranchQuota(100000);
    var labels: [62][]const u8 = undefined;
    labels[0] = "Automatic";
    for (1..labels.len) |i| {
        const hundredth = 100 + (i - 1) * 5;
        labels[i] = if (hundredth % 10 == 0)
            std.fmt.comptimePrint("{d}.{d}×", .{ hundredth / 100, (hundredth % 100) / 10 })
        else
            std.fmt.comptimePrint("{d}.{d}{d}×", .{ hundredth / 100, (hundredth % 100) / 10, hundredth % 10 });
    }
    break :blk labels;
};
const LidAction = @import("config").loader.LidAction;
/// In `LidAction` order.
const lid_labels = [_]i18n.Message{ i18n.msg("Turn off screen"), i18n.msg("Lock"), i18n.msg("Sleep"), i18n.msg("Power off"), i18n.msg("Do nothing") };
const transform_labels = [_]i18n.Message{ i18n.msg("Normal"), i18n.msg("90°"), i18n.msg("180°"), i18n.msg("270°"), i18n.msg("Flipped"), i18n.msg("Flipped 90°"), i18n.msg("Flipped 180°"), i18n.msg("Flipped 270°") };
/// In `AdaptiveSync` order: off, auto, always.
const adaptive_sync_labels = [_]i18n.Message{ i18n.msg("Off"), i18n.msg("Automatic"), i18n.msg("Always") };
/// In `ScrollDirection` order: auto, horizontal, vertical.
const scroll_direction_labels = [_]i18n.Message{ i18n.msg("Automatic"), i18n.msg("Horizontal"), i18n.msg("Vertical") };
const sdr_white_stops = [_]f32{ 80, 100, 120, 150, 203, 250, 300, 400, 500 };
const row_height = panel.metrics.control_height;
const nl_temp_min: f32 = 1700;
const nl_temp_max: f32 = 10000;

pub const Section = struct {
    rendering: @import("display_rendering.zig").Section = .{},
    cc: *panel.ControlCenter = undefined,
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    resolutions: []types.Mode = &.{},
    rates: []types.Mode = &.{},
    initial_resolution: ?usize = null,
    initial_rate: ?usize = null,
    initial_scale: ?usize = null,
    initial_xwayland_scale: ?usize = null,
    initial_transform: ?usize = null,
    initial_adaptive_sync: ?usize = null,
    initial_scroll_direction: ?usize = null,
    /// The rows on show, `shown_rows[0..shown_row_count]`: the scrolling
    /// direction only while a workspace scrolls. Its `row_storage` slot is
    /// left unbuilt otherwise, so the page reads rows only from here.
    shown_rows: [row_count]Widget = undefined,
    shown_row_count: usize = 0,
    monitor_labels: [][]const u8 = &.{},
    monitor_names: [][]const u8 = &.{},
    initial_monitor: ?usize = null,
    xwayland_hint: Widget = undefined,
    advanced: @import("../disclosure.zig").Section = .{},
    advanced_rows: [4]Widget = undefined,
    advanced_card_children: [1]Widget = undefined,
    xwayland_hint_buf: [192]u8 = undefined,
    failed: bool = false,
    save_failed: bool = false,
    top_children: [3]Widget = undefined,
    row_storage: [row_count]Widget = undefined,
    row_children: [row_count][2]Widget = undefined,
    value_bufs: [row_count][32]u8 = undefined,
    nl_label_children: [2]Widget = undefined,
    nl_toggle_row_children: [2]Widget = undefined,
    nl_temp_header_children: [2]Widget = undefined,
    nl_temp_readout: [3]Widget = undefined,
    nl_temp_value_buf: [16]u8 = undefined,
    nl_temperature_children: [2]Widget = undefined,
    nl_group_children: [2]Widget = undefined,
    tearing_label_children: [2]Widget = undefined,
    /// The HDR card: the switch, then the white level while HDR is on and a
    /// note, on displays that can take HDR.
    hdr_row_children: [2]Widget = undefined,
    sdr_white_row_children: [2]Widget = undefined,
    sdr_white_header_children: [2]Widget = undefined,
    sdr_white_readout: [3]Widget = undefined,
    sdr_white_value_buf: [32]u8 = undefined,
    hdr_rows: [3]Widget = undefined,
    hdr_row_count: usize = 0,
    initial_hdr: ?output_config.Hdr = null,
    /// Null while there is nothing to choose: only one display is connected.
    initial_enabled: ?bool = null,
    /// The display that the switch was drawn for.
    enabled_name: []const u8 = "",
    initial_sdr_white: ?f32 = null,
    tearing_group_children: [2]Widget = undefined,
    /// Shown only on machines with a lid switch.
    has_lid: bool = false,
    initial_lid: ?usize = null,
    lid_row_children: [2]Widget = undefined,
    lid_group_children: [2]Widget = undefined,
    /// Display arrangement: shown while two or more displays are on.
    has_arrangement: bool = false,
    /// Output names and built positions, by arrangement item.
    arrangement_names: [][]const u8 = &.{},
    arrangement_origins: []layout.ArrangementItem = &.{},
    arrangement_items: []layout.ArrangementItem = &.{},
    arrangement_selected: ?usize = null,
    arrangement_children: [4]Widget = undefined,
    main_text_children: [2]Widget = undefined,
    main_row_children: [2]Widget = undefined,
    main_row_count: usize = 0,
    /// "Make main display" was clicked; applied after dispatch.
    make_main: bool = false,
};


pub const labelWidget = panel.settingLabel;

pub fn valueWidget(text: []const u8) Widget {
    const palette = panel.palette();
    return .{ .kind = .{ .text = .{ .content = text, .font_size = 13, .color = palette.dim } } };
}

fn setRow(out: *Section, index: usize, label: []const u8, comptime fmt: []const u8, args: anytype) void {
    const value = std.fmt.bufPrint(&out.value_bufs[index], fmt, args) catch "?";
    out.row_children[index] = .{ labelWidget(label), valueWidget(value) };
    out.row_storage[index] = rowWidget(&out.row_children[index]);
}

const rowWidget = panel.settingRow;

pub fn build(out: *Section, cc: *panel.ControlCenter, output: *const Output) void {
    out.cc = cc;
    _ = out.arena.reset(.free_all);
    out.resolutions = &.{};
    out.rates = &.{};
    out.initial_resolution = null;
    out.initial_rate = null;
    out.initial_transform = null;
    out.initial_adaptive_sync = null;
    out.initial_scroll_direction = null;
    out.monitor_labels = &.{};
    out.monitor_names = &.{};
    out.initial_monitor = null;
    const name = output.name;
    // Plain-text fallback; buildMonitors replaces it unless it bails early.
    setRow(out, row_monitor, i18n.tr("Monitor"), "{s}", .{name});
    buildMonitors(out, name);
    setRow(out, row_resolution, i18n.tr("Resolution"), "{d} × {d}", .{ output.width, output.height });
    setRow(out, row_refresh, i18n.tr("Refresh rate"), "{d:.3} Hz", .{@as(f64, @floatFromInt(output.refresh_mhz)) / 1000});
    if (output.scale == @round(output.scale)) {
        setRow(out, row_scale, i18n.tr("Display scale"), "{d}×", .{@as(i32, @intFromFloat(output.scale))});
    } else {
        setRow(out, row_scale, i18n.tr("Display scale"), "{d:.2}×", .{output.scale});
    }
    setRow(out, row_xwayland, i18n.tr("Xwayland scale (global)"), "", .{});
    const current_transform = output.transform;
    setRow(out, row_transform, i18n.tr("Transform"), "{s}", .{output_transform.name(current_transform)});
    setRow(out, row_adaptive_sync, i18n.tr("Variable refresh rate"), "{s}", .{i18n.tr("Not supported by this display")});
    setRow(out, row_name, i18n.tr("Output name"), "{s}", .{name});
    buildScales(out, output);

    buildChoices(out, output) catch {
        out.resolutions = &.{};
        out.rates = &.{};
    };
    buildTransforms(out, current_transform);
    buildAdaptiveSync(out, output);
    const last_on = buildEnabled(out, output);
    var shown: usize = 0;
    for (out.row_storage, 0..) |row, index| {
        if (index == row_xwayland) continue;
        if (index == row_enabled and out.initial_enabled == null) continue;
        // Nothing else has an effect while it is off.
        if (out.initial_enabled == false and index != row_monitor and index != row_enabled and index != row_name) continue;
        if (index == row_scroll_direction) {
            if (!scrollingInUse(out.cc)) continue;
            buildScrollDirection(out, output);
            out.shown_rows[shown] = out.row_storage[index];
        } else out.shown_rows[shown] = row;
        shown += 1;
    }
    out.shown_row_count = shown;
    buildHdr(out, output);
    const vrr_note = output.adaptive_sync_needs_modeset and output.adaptive_sync == .auto;
    out.top_children = .{
        panel.sectionTitle(i18n.tr("Display mode")),
        .{ .kind = .container, .direction = .column, .gap = panel.metrics.row_gap, .children = out.shown_rows[0..shown] },
        panel.description(if (out.failed) i18n.tr("Could not apply that display setting.") else if (out.save_failed) i18n.tr("Could not save the display setting.") else if (last_on) i18n.tr("This is the only display that is on, so it cannot be turned off.") else if (vrr_note) i18n.tr("This display changes variable refresh only with a mode switch: choose Always or Off.") else if (output.enabled and output.modes.len == 0) i18n.tr("This output does not advertise editable display modes.") else ""),
    };
    buildNightLight(out);
    buildTearing(out);
    out.rendering.build(out.cc);
    buildLid(out);
    buildArrangement(out, name);
}

pub fn appendPage(out: *Section, cc: *panel.ControlCenter) void {
    if (out.has_arrangement) {
        var arrangement_card = panel.card(&out.arrangement_children);
        arrangement_card.grid_span = true;
        arrangement_card.name = "displays";
        cc.append(arrangement_card);
    }
    var display_card = panel.card(out.top_children[0..if (out.top_children[2].kind.text.content.len > 0) @as(usize, 3) else 2]);
    display_card.name = "displays";
    cc.append(display_card);
    cc.append(panel.card(&out.nl_group_children));
    cc.append(panel.card(out.hdr_rows[0..out.hdr_row_count]));

    out.advanced_rows = .{
        out.row_storage[row_xwayland],
        panel.description(out.xwayland_hint.kind.text.content),
        panel.settingRow(&out.tearing_group_children),
        .{ .name = "rendering_backend", .kind = .container, .direction = .column, .gap = panel.metrics.row_gap, .children = &out.rendering.children },
    };
    out.advanced_card_children[0] = out.advanced.advanced(cc, .display_advanced, .{
        .kind = .container, .direction = .column, .gap = panel.metrics.row_gap, .width = .{ .percent = 1 }, .children = &out.advanced_rows,
    });
    var advanced_card = panel.card(&out.advanced_card_children);
    advanced_card.grid_span = true;
    cc.append(advanced_card);
    cc.append(.{ .name = "power_settings_link", .kind = .{ .button = .{ .label = i18n.tr("Power and lid settings"), .owner = cc, .id = @backingInt(panel.Page.power), .on_click = panel.pageClicked } }, .grid_span = true, .height = .{ .fixed = panel.metrics.control_height } });
}

fn buildLid(out: *Section) void {
    const server = out.cc.server;
    out.has_lid = server.state.lid;
    if (!out.has_lid) return;
    const action = server.config.compositor.lid_close;
    out.initial_lid = @intFromEnum(action);
    out.lid_row_children = .{
        labelWidget(i18n.tr("When the lid is closed")),
        .{ .name = "lid_close", .kind = .{ .select = .{ .labels = panel.translatedLabels(&lid_labels), .selected = out.initial_lid } }, .width = .{ .fixed = panel.metrics.select_width }, .height = .{ .fixed = row_height } },
    };
    var hint = valueWidget(switch (action) {
        .display_off => i18n.tr("The built-in screen turns off while another display is connected."),
        .lock => i18n.tr("Locks, and turns off the built-in screen while another display is connected."),
        .@"suspend" => i18n.tr("Locks and sleeps, even with another display connected."),
        .power_off => i18n.tr("Powers off, even with another display connected."),
        .ignore => i18n.tr("The built-in screen stays on."),
    });
    hint.kind.text.font_size = 12;
    hint.width = .{ .flex = 1 };
    out.lid_group_children = .{
        .{ .kind = .container, .direction = .row, .justify = .space_between, .@"align" = .center, .height = .{ .fixed = row_height }, .children = &out.lid_row_children },
        hint,
    };
}

/// Applied after dispatch: turning the built-in screen on or off rebuilds this tree.
pub fn pendingLidAction(out: *Section) ?LidAction {
    if (!out.has_lid or out.lid_row_children[1].kind != .select) return null;
    const selected = out.lid_row_children[1].kind.select.selected orelse return null;
    if (selected == out.initial_lid or selected >= lid_labels.len) return null;
    return @enumFromInt(selected);
}

fn buildMonitors(out: *Section, selected_name: []const u8) void {
    const server = out.cc.server;
    const count = server.state.outputs.len;
    if (count == 0) return;
    const allocator = out.arena.allocator();
    out.monitor_labels = allocator.alloc([]const u8, count) catch return;
    out.monitor_names = allocator.alloc([]const u8, count) catch return;
    for (server.state.outputs, 0..) |output, index| {
        const output_name = output.name;
        const copy = allocator.dupe(u8, output_name) catch return;
        out.monitor_names[index] = copy;
        out.monitor_labels[index] = copy;
        if (std.mem.eql(u8, selected_name, output_name)) out.initial_monitor = index;
    }
    if (out.initial_monitor == null) out.initial_monitor = 0;
    out.row_children[row_monitor] = .{
        labelWidget(i18n.tr("Monitor")),
        .{ .name = "monitor", .kind = .{ .select = .{ .labels = out.monitor_labels, .selected = out.initial_monitor, .owner = out, .on_change = &onMonitorChanged } }, .width = .{ .fixed = panel.metrics.select_width }, .height = .{ .fixed = row_height } },
    };
    out.row_storage[row_monitor] = .{
        .kind = .container,
        .direction = .row,
        .justify = .space_between,
        .@"align" = .center,
        .height = .{ .fixed = row_height },
        .children = &out.row_children[row_monitor],
    };
}

fn onMonitorChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    const selected_section: *Section = @ptrCast(@alignCast(owner orelse return));
    if (index >= selected_section.monitor_names.len) return;
    const cc = selected_section.cc;
    cc.selectDisplayOutput(selected_section.monitor_names[index]);
}

fn buildScales(out: *Section, output: *const Output) void {
    const server = out.cc.server;
    var configured: ?f32 = null;
    for (server.config.outputs) |config| {
        if (std.mem.eql(u8, config.name, output.name)) {
            configured = config.scale;
            break;
        }
    }
    out.initial_scale = if (configured == null) 0 else null;
    if (configured) |factor| {
        for (1..scale_labels.len) |index| {
            if (@abs(factor - scaleFactor(index)) < 0.001) out.initial_scale = index;
        }
    }
    const placeholder = out.row_children[row_scale][1].kind.text.content;
    out.row_children[row_scale][1] = .{ .name = "scale", .kind = .{ .select = .{
        .labels = &scale_labels,
        .selected = out.initial_scale,
        .placeholder = placeholder,
        .disabled = server.state.scale_override != null,
    } }, .width = .{ .fixed = panel.metrics.select_width }, .height = .{ .fixed = row_height } };
    const configured_xwayland = server.config.compositor.xwayland_scale;
    out.initial_xwayland_scale = if (configured_xwayland == 0) 0 else null;
    for (1..xwayland_labels.len) |index| {
        if (@abs(configured_xwayland - xwaylandFactor(index)) < 0.0001) out.initial_xwayland_scale = index;
    }
    const xwayland_placeholder = std.fmt.bufPrint(&out.value_bufs[row_xwayland], "{d:.2}×", .{configured_xwayland}) catch "";
    out.row_children[row_xwayland][1] = .{ .name = "xwayland_scale", .kind = .{ .select = .{
        .labels = &xwayland_labels,
        .selected = out.initial_xwayland_scale,
        .placeholder = xwayland_placeholder,
        .disabled = !server.config.compositor.xwayland,
    } }, .width = .{ .fixed = panel.metrics.select_width }, .height = .{ .fixed = row_height } };
    const hint = if (server.state.xwayland_scale_pending) |pending|
        i18n.fmt(&out.xwayland_hint_buf, i18n.tr("Xwayland: {active}× active. Restart the compositor to apply {pending}×."), .{ .active = server.state.xwayland_scale, .pending = pending }) catch ""
    else
        i18n.fmt(&out.xwayland_hint_buf, i18n.tr("Xwayland: {active}× active. Changes require a compositor restart."), .{ .active = server.state.xwayland_scale }) catch "";
    out.xwayland_hint = labelWidget(hint);
    out.xwayland_hint.kind.text.font_size = 12;
    if (server.state.scale_override != null) {
        out.xwayland_hint.kind.text.content = i18n.tr("REDIWM_SCALE sets scaling; restart to apply Xwayland changes.");
    }
}

fn transformIndex(transform: output_transform.Transform) usize {
    return @intFromEnum(transform);
}

fn scaleFactor(index: usize) f32 {
    return 1 + @as(f32, @floatFromInt(index - 1)) / 20;
}

fn buildTransforms(out: *Section, current_transform: output_transform.Transform) void {
    out.initial_transform = transformIndex(current_transform);
    out.row_children[row_transform][1] = .{ .name = "transform", .kind = .{ .select = .{
        .labels = panel.translatedLabels(&transform_labels),
        .selected = out.initial_transform,
    } }, .width = .{ .fixed = panel.metrics.select_width }, .height = .{ .fixed = row_height } };
}

pub fn pendingTransform(out: *Section) ?output_transform.Transform {
    if (out.row_children[row_transform][1].kind != .select) return null;
    const selected = out.row_children[row_transform][1].kind.select.selected orelse return null;
    if (selected == out.initial_transform or selected >= transform_labels.len) return null;
    return @enumFromInt(selected);
}

/// Whether this one is the last display that is on.
fn buildEnabled(out: *Section, output: *const Output) bool {
    out.initial_enabled = null;
    const outputs = out.cc.server.state.outputs;
    if (outputs.len < 2) return false;
    var others: usize = 0;
    for (outputs) |other| others += @intFromBool(other.enabled and !std.mem.eql(u8, other.name, output.name));
    const last = output.enabled and others == 0;
    out.enabled_name = out.arena.allocator().dupe(u8, output.name) catch return false;
    out.initial_enabled = output.enabled;
    out.row_children[row_enabled] = .{
        labelWidget(i18n.tr("Use this display")),
        .{ .name = "display_enabled", .kind = .{ .toggle = .{ .style = .settings, .on = output.enabled, .disabled = last, .on_change = &onEnabledToggled } } },
    };
    out.row_storage[row_enabled] = rowWidget(&out.row_children[row_enabled]);
    return last;
}

fn onEnabledToggled(_: ?*anyopaque, _: usize, _: bool) void {}

pub fn pendingEnabled(out: *Section) ?bool {
    const initial = out.initial_enabled orelse return null;
    const on = out.row_children[row_enabled][1].kind.toggle.on;
    return if (on != initial) on else null;
}

fn buildAdaptiveSync(out: *Section, output: *const Output) void {
    // An unsupported display keeps the text row, unless it is on anyway.
    if (!output.adaptive_sync_supported and !output.adaptive_sync_active) return;
    out.initial_adaptive_sync = @intFromEnum(output.adaptive_sync);
    out.row_children[row_adaptive_sync][1] = .{ .name = "adaptive_sync", .kind = .{ .select = .{
        .labels = panel.translatedLabels(&adaptive_sync_labels),
        .selected = out.initial_adaptive_sync,
    } }, .width = .{ .fixed = panel.metrics.select_width }, .height = .{ .fixed = row_height } };
}

pub fn pendingAdaptiveSync(out: *Section) ?output_config.AdaptiveSync {
    if (out.row_children[row_adaptive_sync][1].kind != .select) return null;
    const selected = out.row_children[row_adaptive_sync][1].kind.select.selected orelse return null;
    if (selected == out.initial_adaptive_sync or selected >= adaptive_sync_labels.len) return null;
    return @enumFromInt(selected);
}

/// Whether any workspace lays out as a scrolling strip, or would in its mode.
fn scrollingInUse(cc: *panel.ControlCenter) bool {
    const server = cc.server;
    if (server.config.compositor.desktop_mode == .scrolling) return true;
    const spaces = &server.state.workspaces;
    if (!spaces.active) return false;
    for (spaces.items) |space| if (space.exists and space.layout == .scrolling) return true;
    return false;
}

fn buildScrollDirection(out: *Section, output: *const Output) void {
    out.initial_scroll_direction = @intFromEnum(output.scroll_direction);
    out.row_children[row_scroll_direction] = .{ labelWidget(i18n.tr("Scrolling direction")), .{ .name = "scroll_direction", .kind = .{ .select = .{
        .labels = panel.translatedLabels(&scroll_direction_labels),
        .selected = out.initial_scroll_direction,
    } }, .width = .{ .fixed = panel.metrics.select_width }, .height = .{ .fixed = row_height } } };
    out.row_storage[row_scroll_direction] = rowWidget(&out.row_children[row_scroll_direction]);
}

pub fn pendingScrollDirection(out: *Section) ?ScrollDirection {
    if (out.initial_scroll_direction == null or out.row_children[row_scroll_direction][1].kind != .select) return null;
    const selected = out.row_children[row_scroll_direction][1].kind.select.selected orelse return null;
    if (selected == out.initial_scroll_direction or selected >= scroll_direction_labels.len) return null;
    return @enumFromInt(selected);
}

// Reserve identical readout widths and right-align each complete value.
fn displaySliderRow(children: *[2]Widget, controls: *[2]Widget, readout: *[3]Widget, title: []const u8, slider: Widget, value: []const u8, unit: []const u8) Widget {
    const row = panel.sliderRow(children, controls, title, slider, value);
    readout.* = .{
        .{ .kind = .container, .width = .{ .flex = 1 } },
        panel.label(value, panel.metrics.control_size, false),
        panel.label(unit, panel.metrics.control_size, true),
    };
    for (readout[1..]) |*label| {
        label.kind.text.family = .mono;
        label.kind.text.weight = 400;
    }
    readout[1].width = .auto;
    readout[2].width = .auto;
    controls[1] = .{ .kind = .container, .direction = .row, .@"align" = .center, .justify = .end, .gap = 0, .width = .{ .fixed = 94 }, .children = readout };
    children[1].width = .{ .fixed = 317 };
    return row;
}

fn buildHdr(out: *Section, output: *const Output) void {
    out.initial_hdr = null;
    out.initial_sdr_white = null;
    out.hdr_row_children = .{ labelWidget(i18n.tr("HDR")), valueWidget(i18n.tr("Not supported by this display")) };
    out.hdr_rows[0] = rowWidget(&out.hdr_row_children);
    out.hdr_row_count = 1;
    // An unsupported display keeps the text row, unless HDR is on anyway.
    if (!output.hdr_supported and !output.hdr_active) return;
    const mode = output.hdr;
    out.initial_hdr = mode;
    out.hdr_row_children[0] = panel.sectionTitle(i18n.tr("HDR"));
    out.hdr_row_children[1] = .{ .name = "hdr", .kind = .{ .toggle = .{ .style = .settings, .on = mode == .on, .on_change = &onHdrToggled } } };
    out.hdr_rows[0] = rowWidget(&out.hdr_row_children);
    const nits = output.sdr_white;
    const slider_nits = nits;
    out.initial_sdr_white = slider_nits;
    const brightness = std.fmt.bufPrint(&out.sdr_white_value_buf, "{d:.0}", .{slider_nits}) catch "";
    out.hdr_rows[out.hdr_row_count] = displaySliderRow(&out.sdr_white_row_children, &out.sdr_white_header_children, &out.sdr_white_readout, i18n.tr("SDR brightness"), .{
        .name = "sdr_white",
        .kind = .{ .slider = .{ .style = .settings, .disabled = mode != .on, .value = slider_nits, .min = output_config.sdr_white_min, .max = output_config.sdr_white_max, .step = 1, .snap_points = &sdr_white_stops, .owner = out, .on_change = &onSdrWhiteChanged } },
    }, brightness, "cd/m²");
    out.hdr_row_count += 1;
    // Report driver refusal, or explain the remaining experimental status.
    out.hdr_rows[out.hdr_row_count] = .{ .kind = .{ .text = .{
        .content = if (mode == .on and output.hdr_refused)
            i18n.tr("This display or its driver did not accept HDR in this mode, so it stays SDR.")
        else
            i18n.tr("HDR is experimental."),
        .font_size = 12,
        .color = panel.palette().dim,
    } } };
    out.hdr_row_count += 1;
}

fn onHdrToggled(_: ?*anyopaque, _: usize, _: bool) void {}

fn onSdrWhiteChanged(owner: ?*anyopaque, _: usize, value: f32) void {
    const out = section(owner);
    out.sdr_white_readout[1].kind.text.content = std.fmt.bufPrint(&out.sdr_white_value_buf, "{d:.0}", .{value}) catch "";
    out.sdr_white_readout[1].markDirty();
    out.cc.requestRepaint();
}

pub fn pendingHdr(out: *Section) ?output_config.Hdr {
    const initial = out.initial_hdr orelse return null;
    if (out.hdr_row_children[1].kind != .toggle) return null;
    const mode: output_config.Hdr = if (out.hdr_row_children[1].kind.toggle.on) .on else .off;
    return if (mode != initial) mode else null;
}

/// Nits. Commit after the drag, so rebuilding the page cannot interrupt it.
pub fn pendingSdrWhite(out: *Section) ?f32 {
    const initial = out.initial_sdr_white orelse return null;
    if (out.initial_hdr != .on or out.sdr_white_header_children[0].kind != .slider) return null;
    const slider = out.sdr_white_header_children[0].kind.slider;
    if (slider.dragging or slider.value == initial) return null;
    return slider.value;
}

pub const ScaleChange = union(enum) { auto, factor: f32 };

pub fn pendingScale(out: *Section) ?ScaleChange {
    if (out.row_children[row_scale][1].kind != .select) return null;
    const selected = out.row_children[row_scale][1].kind.select.selected;
    if (selected == out.initial_scale) return null;
    const index = selected orelse return null;
    return if (index == 0) .auto else .{ .factor = scaleFactor(index) };
}

fn xwaylandFactor(index: usize) f64 {
    return @as(f64, @floatFromInt(100 + (index - 1) * 5)) / 100;
}

pub fn pendingXwaylandScale(out: *Section) ?f64 {
    if (out.row_children[row_xwayland][1].kind != .select) return null;
    const selected = out.row_children[row_xwayland][1].kind.select.selected orelse return null;
    return if (selected != out.initial_xwayland_scale) (if (selected == 0) 0 else xwaylandFactor(selected)) else null;
}

fn buildNightLight(out: *Section) void {
    const nl_cfg = out.cc.server.config.night_light;
    out.nl_toggle_row_children = .{
        panel.rowText(&out.nl_label_children, i18n.tr("Night light"), i18n.tr("Reduce blue light with a warm tint")),
        .{ .name = "night_light", .kind = .{ .toggle = .{ .style = .settings, .on = nl_cfg.enabled, .owner = out, .on_change = &onNightLightToggled } } },
    };
    out.nl_label_children[0] = panel.sectionTitle(i18n.tr("Night light"));
    const temperature = std.fmt.bufPrint(&out.nl_temp_value_buf, "{d}", .{nl_cfg.temperature}) catch "5000";
    out.nl_group_children = .{
        panel.settingRow(&out.nl_toggle_row_children),
        displaySliderRow(&out.nl_temperature_children, &out.nl_temp_header_children, &out.nl_temp_readout, i18n.tr("Color temperature"), .{
            .name = "night_light_temperature",
            .kind = .{ .slider = .{ .style = .settings, .disabled = !nl_cfg.enabled, .value = @floatFromInt(nl_cfg.temperature), .min = nl_temp_min, .max = nl_temp_max, .step = 100, .owner = out, .on_change = &onNightLightTemperatureChanged } },
        }, temperature, "K"),
    };
}

fn buildTearing(out: *Section) void {
    out.tearing_group_children = .{
        panel.rowText(&out.tearing_label_children, i18n.tr("Allow tearing in games"), i18n.tr("Fullscreen games with VSync off show new frames at once; the picture may tear")),
        .{ .name = "allow_tearing", .kind = .{ .toggle = .{ .style = .settings, .on = out.cc.server.config.compositor.allow_tearing, .owner = out, .on_change = &onTearingToggled } } },
    };
}

fn onTearingToggled(owner: ?*anyopaque, _: usize, on: bool) void {
    const out = section(owner);
    const server = out.cc.server;
    if (server.config.compositor.allow_tearing == on) return;
    save_jobs.queueWith(server, setting_save.saveCompositor, .{ "allow_tearing", on }, .{}, on, tearingSaved) catch |err|
        tearingSaved(server, on, err);
}

fn onNightLightToggled(owner: ?*anyopaque, _: usize, on: bool) void {
    const out = section(owner);
    const server = out.cc.server;
    if (server.config.night_light.enabled == on) return;
    server.config.night_light.enabled = on;
    save_jobs.queue(server, setting_save.saveNightLight, .{ "enabled", on }, .{}) catch |err| {
        std.log.warn("could not save night_light enabled: {}", .{err});
    };
    out.cc.refresh();
}

fn onNightLightTemperatureChanged(owner: ?*anyopaque, _: usize, value: f32) void {
    const server = section(owner).cc.server;
    const temp: u16 = @intFromFloat(@round(std.math.clamp(value, nl_temp_min, nl_temp_max)));
    if (server.config.night_light.temperature != temp) {
        server.config.night_light.temperature = temp;
        if (!@import("../slider_live.zig").holdNightLight(section(owner).cc)) {
            save_jobs.queue(server, setting_save.saveNightLight, .{ "temperature", temp }, .{}) catch |err| {
                std.log.warn("could not save night_light temperature: {}", .{err});
            };
        }
    }
    const self: *Section = @ptrCast(@alignCast(owner orelse return));
    self.nl_temp_readout[1].kind.text.content = std.fmt.bufPrint(&self.nl_temp_value_buf, "{d}", .{temp}) catch "";
    self.nl_temp_readout[1].markDirty();
    if (server.input.open_control_center) |cc| cc.requestRepaint();
}

// Keep every advertised mode and any accepted lower-resolution candidates.
fn buildChoices(out: *Section, output: *const Output) !void {
    const allocator = out.arena.allocator();
    var choices: std.ArrayList(types.Mode) = .empty;
    try choices.appendSlice(allocator, output.modes);
    try choices.appendSlice(allocator, output.custom_modes);
    const sorted = choices.items;
    const count = sorted.len;
    const resolutions = try allocator.alloc(types.Mode, count);
    const rates = try allocator.alloc(types.Mode, count);
    const resolution_labels = try allocator.alloc([]const u8, count);
    const rate_labels = try allocator.alloc([]const u8, count);
    var resolution_count: usize = 0;
    var rate_count: usize = 0;
    std.mem.sort(types.Mode, sorted, {}, struct {
        fn less(_: void, left: types.Mode, right: types.Mode) bool {
            if (left.width != right.width) return left.width > right.width;
            if (left.height != right.height) return left.height > right.height;
            return left.refresh_mhz > right.refresh_mhz;
        }
    }.less);
    for (sorted) |mode| {
        var found = false;
        for (resolutions[0..resolution_count]) |existing| {
            if (existing.width == mode.width and existing.height == mode.height) {
                found = true;
                break;
            }
        }
        if (!found) {
            resolutions[resolution_count] = mode;
            resolution_labels[resolution_count] = try std.fmt.allocPrint(allocator, "{d} × {d}", .{ mode.width, mode.height });
            if (mode.width == output.width and mode.height == output.height) out.initial_resolution = resolution_count;
            resolution_count += 1;
        }
        if (mode.width != output.width or mode.height != output.height) continue;
        found = false;
        for (rates[0..rate_count]) |existing| {
            if (existing.refresh_mhz == mode.refresh_mhz) {
                found = true;
                break;
            }
        }
        if (!found) {
            rates[rate_count] = mode;
            rate_labels[rate_count] = try std.fmt.allocPrint(allocator, "{d:.3} Hz", .{@as(f64, @floatFromInt(mode.refresh_mhz)) / 1000});
            if (mode.refresh_mhz == output.refresh_mhz) out.initial_rate = rate_count;
            rate_count += 1;
        }
    }
    out.resolutions = resolutions[0..resolution_count];
    out.rates = rates[0..rate_count];
    const current_resolution = out.row_children[row_resolution][1].kind.text.content;
    const current_rate = out.row_children[row_refresh][1].kind.text.content;
    out.row_children[row_resolution][1] = .{ .name = "resolution", .kind = .{ .select = .{ .labels = resolution_labels[0..resolution_count], .selected = out.initial_resolution, .placeholder = current_resolution, .disabled = resolution_count == 0 } }, .width = .{ .fixed = panel.metrics.select_width }, .height = .{ .fixed = row_height } };
    out.row_children[row_refresh][1] = .{ .name = "refresh_rate", .kind = .{ .select = .{ .labels = rate_labels[0..rate_count], .selected = out.initial_rate, .placeholder = current_rate, .disabled = rate_count == 0 } }, .width = .{ .fixed = panel.metrics.select_width }, .height = .{ .fixed = row_height } };
}

/// Called after dispatch, so committing a mode can safely rebuild this tree.
pub fn pendingMode(out: *Section, output: *const Output) ?types.Mode {
    if (out.row_children[row_resolution][1].kind != .select) return null;
    const resolution = out.row_children[row_resolution][1].kind.select.selected;
    if (resolution != out.initial_resolution) {
        const chosen = out.resolutions[resolution orelse return null];
        // Preserve the current refresh if possible; otherwise use the closest
        // supported rate, preferring the higher rate on a tie.
        var best = chosen;
        for (output.modes) |mode| {
            if (mode.width != chosen.width or mode.height != chosen.height) continue;
            const distance = @abs(@as(i64, mode.refresh_mhz) - output.refresh_mhz);
            const best_distance = @abs(@as(i64, best.refresh_mhz) - output.refresh_mhz);
            if (distance < best_distance or (distance == best_distance and mode.refresh_mhz > best.refresh_mhz)) best = mode;
        }
        return best;
    }
    const rate = out.row_children[row_refresh][1].kind.select.selected;
    if (rate != out.initial_rate) return out.rates[rate orelse return null];
    return null;
}

fn section(owner: ?*anyopaque) *Section {
    return @ptrCast(@alignCast(owner.?));
}

fn tearingSaved(server: *Server, enabled: bool, result: anyerror!void) void {
    if (result) |_| {
        server.config.compositor.allow_tearing = enabled;
    } else |err| {
        std.log.warn("could not save allow_tearing: {}", .{err});
    }
    if (server.input.open_control_center) |cc| cc.refresh();
}


test "Xwayland scale selector includes exact quarter and five-percent overrides" {
    const t = std.testing;
    try t.expectEqual(@as(f64, 1.25), xwaylandFactor(6));
    try t.expectEqualStrings("1.25×", xwayland_labels[6]);
    try t.expectEqual(@as(f64, 1.05), xwaylandFactor(2));
    try t.expectEqualStrings("1.05×", xwayland_labels[2]);
    try t.expectEqual(@as(f64, 4), xwaylandFactor(xwayland_labels.len - 1));
    try t.expectEqualStrings("Automatic", xwayland_labels[0]);
}
