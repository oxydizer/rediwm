//! Settings → Displays: presets and the selected virtual monitor's defaults.
const std = @import("std");
const i18n = @import("i18n");
const ui = @import("ui");
const split = @import("config").output_split;
const display = @import("display.zig");
const panel = @import("../panel.zig");
const Head = @import("../../Head.zig");
const Widget = ui.layout.Widget;

const presets = [_][]const u8{ "none", "50:50", "33:34:33", "67:33", "50:50/50:50" };
const preset_labels = [_]i18n.Message{
    i18n.msg("None"),     i18n.msg("Halves"), i18n.msg("Thirds"), i18n.msg("67:33"),
    i18n.msg("2 × 2"),
    i18n.msg("Adjusted"), i18n.msg("Custom"),
};
const layout_labels = [_]i18n.Message{
    i18n.msg("Desktop default"), i18n.msg("Floating"), i18n.msg("Tiling"), i18n.msg("Scrolling"),
};

pub const Editor = struct {
    cc: *panel.ControlCenter = undefined,
    connector: []const u8 = "",
    monitor_index: usize = 0,
    rows: [7]Widget = undefined,
    controls: [5][2]Widget = undefined,
    row_count: usize = 0,
    disabled_presets: [preset_labels.len]usize = undefined,
    pending: ?split.Patch = null,

    pub fn build(editor: *Editor, cc: *panel.ControlCenter, a: std.mem.Allocator, head: ?*Head) void {
        editor.cc = cc;
        editor.row_count = 0;
        editor.pending = null;
        const target = head orelse return;
        editor.connector = a.dupe(u8, std.mem.span(target.wlr_output.name)) catch return;
        const value = &target.split;
        var selected: usize = if (value.custom) presets.len + 1 else if (value.count == 1) 0 else presets.len;
        var disabled_count: usize = 0;
        for (presets, 0..) |pattern, i| {
            const candidate = (split.Patch{ .output = editor.connector, .split = pattern }).apply(value.*) catch unreachable;
            if (!value.custom and candidate.rectsEql(value)) selected = i;
            _ = @import("../../head/split.zig").geometry(target, &candidate) catch {
                editor.disabled_presets[disabled_count] = i;
                disabled_count += 1;
            };
        }
        editor.disabled_presets[disabled_count..][0..2].* = .{ presets.len, presets.len + 1 };
        disabled_count += 2;
        editor.rows[0] = panel.sectionTitle(i18n.tr("Virtual monitors"));
        editor.controls[0] = .{
            display.labelWidget(i18n.tr("Split")),
            editor.select("display_split", panel.translatedLabels(&preset_labels), selected, onPreset),
        };
        editor.controls[0][1].kind.select.disabled_options = editor.disabled_presets[0..disabled_count];
        editor.controls[0][1].kind.select.disabled = value.custom;
        editor.rows[1] = display.rowWidget(&editor.controls[0]);
        editor.row_count = 2;
        if (value.count < 2) return;

        const labels = a.alloc([]const u8, value.count) catch return;
        for (labels, 1..) |*name, index| {
            name.* = std.fmt.allocPrint(a, "{d}", .{index}) catch return;
        }
        editor.monitor_index = @min(editor.monitor_index, value.count - 1);
        const options = value.options[editor.monitor_index];
        editor.controls[1] = .{
            display.labelWidget(i18n.tr("Virtual monitor")),
            editor.select("virtual_monitor", labels, editor.monitor_index, onMonitor),
        };
        editor.controls[2] = .{
            display.labelWidget(i18n.tr("Default workspace layout")),
            editor.select("virtual_monitor_layout", panel.translatedLabels(&layout_labels), layoutIndex(options.layout), onLayout),
        };
        editor.controls[3] = .{
            display.labelWidget(i18n.tr("Taskbar")),
            editor.toggle("virtual_monitor_taskbar", options.taskbar orelse true, .taskbar),
        };
        editor.controls[4] = .{
            display.labelWidget(i18n.tr("Dock")),
            editor.toggle("virtual_monitor_dock", options.dock orelse cc.server.config.compositor.dock_enabled, .dock),
        };
        for (editor.controls[1..], editor.rows[2..6]) |*row, *widget| widget.* = display.rowWidget(row);
        editor.rows[6] = display.valueWidget(if (value.custom)
            i18n.tr("Edit custom rectangles in the configuration file.")
        else
            i18n.tr("Drag the dividers in the arrangement to adjust the split."));
        editor.rows[6].kind.text.font_size = 12;
        editor.row_count = 7;
    }

    fn select(editor: *Editor, name: []const u8, labels: []const []const u8, selected: usize, callback: *const fn (?*anyopaque, usize, usize) void) Widget {
        return .{
            .name = name,
            .kind = .{ .select = .{ .labels = labels, .selected = selected, .owner = editor, .on_change = callback } },
            .width = .{ .fixed = 190 },
            .height = .{ .fixed = 40 },
        };
    }

    fn toggle(editor: *Editor, name: []const u8, on: bool, id: Toggle) Widget {
        return .{ .name = name, .kind = .{ .toggle = .{
            .style = .settings,
            .on = on,
            .owner = editor,
            .id = @backingInt(id),
            .on_change = onToggle,
        } } };
    }

    fn monitorPatch(editor: *const Editor) split.Patch {
        return .{ .output = editor.connector, .monitor = editor.monitor_index + 1, .save = true };
    }
};

const Toggle = enum { taskbar, dock };

fn layoutIndex(value: ?split.Layout) usize {
    return @backingInt(if (value) |layout| @as(split.Patch.LayoutChoice, switch (layout) {
        .floating => .floating,
        .split => .tiling,
        .scrolling => .scrolling,
    }) else split.Patch.LayoutChoice.default);
}

fn section(owner: ?*anyopaque) *Editor {
    return @ptrCast(@alignCast(owner.?));
}

fn onPreset(owner: ?*anyopaque, _: usize, index: usize) void {
    const editor = section(owner);
    if (index >= presets.len) return;
    editor.pending = .{ .output = editor.connector, .split = presets[index], .save = true };
}

fn onMonitor(owner: ?*anyopaque, _: usize, index: usize) void {
    const editor = section(owner);
    editor.monitor_index = index;
    editor.cc.refresh();
}

fn onLayout(owner: ?*anyopaque, _: usize, index: usize) void {
    const editor = section(owner);
    var patch = editor.monitorPatch();
    patch.layout = @fromBackingInt(@intCast(index));
    editor.pending = patch;
}

fn onToggle(owner: ?*anyopaque, id: usize, on: bool) void {
    const editor = section(owner);
    var patch = editor.monitorPatch();
    const value: split.Patch.Switch = if (on) .on else .off;
    switch (@as(Toggle, @fromBackingInt(@intCast(id)))) {
        .taskbar => patch.taskbar = value,
        .dock => patch.dock = value,
    }
    editor.pending = patch;
}
