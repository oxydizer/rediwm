const save_jobs = @import("../../config_runtime/save_jobs.zig");
const i18n = @import("i18n");
// Pointer controls read and change only the selected live device. Its stable
// identity selects a partial configuration record; keyboard and canvas controls
// remain global.
//
// Widget callbacks carry their owning Section explicitly.
const std = @import("std");

const layout = @import("ui").layout;
const panel = @import("../panel.zig");
const Widget = layout.Widget;
const types = @import("../../ipc/protocol_settings.zig");
const Pointer = types.Pointer;
const Server = @import("../Host.zig");
const gpa = @import("memory").gpa;
const config = @import("config");

var next_touch_save_generation: u64 = 0;

const bool_keys = [_][]const u8{ "natural_scroll", "left_handed", "tap_to_click", "tap_drag", "disable_while_typing", "click_lock" };
const choice_keys = [_][]const u8{ "tap_button_map", "tap_drag_fingers" };

const default_speed_step: f32 = 0.1;
const default_delay_step: f32 = 50;
const default_rate_step: f32 = 5;

const pan_speed_values = [4]f32{ 1, 2, 3, 4 };
const pan_speed_labels = [_][]const u8{ "1x", "2x", "3x", "4x" };
const pan_speed_segmented_width: f32 = 180;

pub const Section = struct {
    cards: [4]Widget = undefined,
    /// Cards actually shown: the Touchscreens card appears only when a
    /// touch device is connected.
    card_count: usize = 3,
    row_storage: [10]Widget = undefined,
    selector_children: [4]Widget = undefined,
    selector_header_children: [2]Widget = undefined,
    speed_group_children: [2]Widget = undefined,
    speed_header_children: [2]Widget = undefined,
    speed_label_children: [2]Widget = undefined,
    bool_rows: [bool_keys.len + choice_keys.len + 1]Widget = undefined,
    bool_row_children: [bool_keys.len][2]Widget = undefined,
    bool_label_children: [bool_keys.len][2]Widget = undefined,
    choice_row_children: [choice_keys.len][2]Widget = undefined,
    choice_label_children: [choice_keys.len][2]Widget = undefined,
    choice_labels: [choice_keys.len][3][]const u8 = undefined,
    speed_value_buf: [16]u8 = undefined,
    pan_speed_row_children: [2]Widget = undefined,
    canvas_three_finger_pan_row_children: [2]Widget = undefined,
    strict_dwt_row_children: [2]Widget = undefined,
    strict_dwt_label_children: [2]Widget = undefined,
    titlebar_scroll_row_children: [2]Widget = undefined,
    delay_row_children: [2]Widget = undefined,
    rate_row_children: [2]Widget = undefined,

    // Touchscreens. Live tokens only; callbacks resolve them every time.
    touch_children: [5]Widget = undefined,
    touch_header_children: [2]Widget = undefined,
    touch_output_row_children: [2]Widget = undefined,
    touch_save_generation: u64 = 0,
    touch_status_buf: [192]u8 = undefined,
    touch_ids: []u64 = &.{},
    touch_labels: [][]const u8 = &.{},
    touch_icons: []layout.IconId = &.{},
    touch_output_names: [][]const u8 = &.{},
    touch_output_stale: ?[]const u8 = null,
    touch_disabled_options: [1]usize = .{0},
    touch_disabled_count: usize = 0,
    touch_output_selected: usize = 0,
    touch_selected: ?u64 = null,
    touch_status: enum { none, save_failed, unknown_output } = .none,

    // Labels and token arrays belong to the section, never to a device or to
    // the replaceable configuration arena. Tokens are resolved again on use.
    arena: std.heap.ArenaAllocator = .init(gpa),
    device_ids: []u64 = &.{},
    device_labels: [][]const u8 = &.{},
    device_icons: []layout.IconId = &.{},
    show_all_devices: bool = false,
    selected_id: ?u64 = null,
    device_save_pending: ?u64 = null,
    dragged_speed: ?struct { id: usize, value: f32 } = null,
    /// Waiting for the compositor or the disk; the first is under way.
    changes: std.ArrayList(DeviceChange) = .empty,
    status: enum { none, unavailable, apply_failed, save_failed, rollback_failed, reset_failed, reset_restore_failed } = .none,
    server: *Server = undefined,
};

fn dimLabel(content: []const u8) Widget {
    return .{ .kind = .{ .text = .{ .content = content, .font_size = 13, .color = panel.palette().dim } } };
}

const fgLabel = panel.settingLabel;

const row = panel.settingRow;

fn refresh(section: *Section) void {
    if (section.server.input.open_control_center) |cc| cc.refresh();
}

fn selected(section: *Section, id: usize) ?*const Pointer {
    // A queued callback from the old selection must not edit the new one.
    if (section.selected_id != id) return null;
    return findPointer(section, id);
}

fn findPointer(section: *const Section, id: u64) ?*const Pointer {
    for (section.server.state.pointers) |*pointer| if (pointer.id == id) return pointer;
    return null;
}

fn findTouch(section: *const Section, id: u64) ?*const types.Touchscreen {
    for (section.server.state.touchscreens) |*device| if (device.id == id) return device;
    return null;
}

fn enumerate(section: *Section) void {
    _ = section.arena.reset(.retain_capacity);
    const a = section.arena.allocator();
    section.device_ids = &.{};
    section.device_labels = &.{};
    section.device_icons = &.{};
    const previous_selection = section.selected_id;
    section.selected_id = null;
    const count = section.server.state.pointers.len;
    const ids = a.alloc(u64, count) catch return;
    const labels = a.alloc([]const u8, count) catch return;
    const icons = a.alloc(layout.IconId, count) catch return;
    const duplicate = a.alloc(bool, count) catch return;
    var found_count: usize = 0;
    var preferred: ?u64 = null;
    for (section.server.state.pointers) |pointer| {
        if (!section.show_all_devices and !pointer.primary) continue;
        const label = a.dupe(u8, if (pointer.name.len > 0) pointer.name else i18n.tr("Pointer device")) catch break;
        ids[found_count] = pointer.id;
        labels[found_count] = label;
        icons[found_count] = switch (pointer.kind) {
            .mouse => .mouse,
            .touchpad => .touchpad,
            .trackball => .trackball,
        };
        found_count += 1;
        const values = pointer.values;
        if (preferred == null and pointer.persistent_id != null and
            (values.pointer_speed != null or values.natural_scroll != null or values.left_handed != null or
                values.tap_to_click != null or values.disable_while_typing != null))
        {
            preferred = pointer.id;
        }
    }
    // Keep everyday names clean. Only simultaneous name collisions need a
    // live suffix; these labels never participate in configuration matching.
    @memset(duplicate[0..found_count], false);
    for (labels[0..found_count], 0..) |name, i| {
        for (labels[i + 1 .. found_count], i + 1..) |other, j| {
            if (std.mem.eql(u8, name, other)) {
                duplicate[i] = true;
                duplicate[j] = true;
            }
        }
    }
    for (duplicate[0..found_count], 0..) |collides, i| {
        if (!collides) continue;
        const pointer = findPointer(section, ids[i]) orelse continue;
        labels[i] = if (pointer.sysname) |sysname|
            std.fmt.allocPrint(a, "{s} ({s})", .{ labels[i], sysname }) catch labels[i]
        else
            std.fmt.allocPrint(a, "{s} ({d})", .{ labels[i], i + 1 }) catch labels[i];
    }
    section.device_ids = ids[0..found_count];
    section.device_labels = labels[0..found_count];
    section.device_icons = icons[0..found_count];
    if (previous_selection) |id| {
        if (std.mem.indexOfScalar(u64, section.device_ids, id) != null) {
            section.selected_id = id;
            return;
        }
    }
    // In the full list, prefer a configurable device over automation/nested
    // pointers when the previous selection disappeared.
    section.selected_id = preferred orelse (if (found_count > 0) ids[0] else null);
    section.status = .none;
}

fn statusText(section: *Section, pointer: ?*const Pointer) []const u8 {
    if (pointer) |device| {
        if (section.device_save_pending == device.id) return i18n.tr("Saving…");
    }
    return switch (section.status) {
        .apply_failed => i18n.tr("The device could not apply this setting."),
        .reset_failed => i18n.tr("Could not reset. The previous settings were restored."),
        .reset_restore_failed => i18n.tr("Could not reset or restore the previous settings."),
        .save_failed => i18n.tr("Could not save. The previous settings were restored."),
        .rollback_failed => i18n.tr("Could not save or restore the previous settings."),
        .unavailable => i18n.tr("This setting is unavailable on the selected device."),
        .none => if (pointer) |target|
            (if (target.persistent_id != null) i18n.tr("Settings apply only to this device.") else i18n.tr("No unique device identity; settings are unavailable."))
        else
            i18n.tr("No pointer devices connected."),
    };
}

fn buildSelector(section: *Section, row_count: *usize) ?*const Pointer {
    enumerate(section);
    const pointer = if (section.selected_id) |id| findPointer(section, id) else null;
    const index = if (section.selected_id) |id| std.mem.indexOfScalar(u64, section.device_ids, id) else null;
    const identity = if (pointer) |target| target.persistent_id else null;
    section.selector_header_children = .{
        fgLabel(i18n.tr("Pointer device")),
        .{ .name = "pointer_reset", .kind = .{ .button = .{
            .label = i18n.tr("Reset to defaults"),
            .owner = section,
            .id = if (pointer) |target| @intCast(target.id) else 0,
            .on_click = &onResetDevice,
            .state = if (config.input_device.hasOverrides(section.server.config.input_devices, identity)) .idle else .disabled,
        } }, .height = .{ .fixed = 32 } },
    };
    var status = dimLabel(statusText(section, pointer));
    status.name = "pointer_settings_status";
    section.selector_children = .{
        row(&section.selector_header_children),
        .{
            .name = "pointer_device",
            .kind = .{
                .select = .{
                    .labels = section.device_labels,
                    .icons = section.device_icons,
                    // Also invalidate an open menu when replacement devices happen
                    // to reuse the same labels and event numbers.
                    .id = @intCast(std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(section.device_ids))),
                    .selected = index,
                    .disabled = section.device_ids.len == 0,
                    .placeholder = i18n.tr("No devices"),
                    .owner = section,
                    .on_change = &onDevicePicked,
                },
            },
            .width = .{ .percent = 1 },
        },
        status,
        .{ .name = "pointer_show_all", .kind = .{ .checkbox = .{
            .label = i18n.tr("Show all devices"),
            .checked = section.show_all_devices,
            .owner = section,
            .on_change = &onShowAllDevices,
        } } },
    };
    layout.appendRow(&section.row_storage, row_count, .{ .kind = .container, .direction = .column, .gap = 8, .children = &section.selector_children });
    return pointer;
}

fn onShowAllDevices(owner: ?*anyopaque, _: usize, on: bool) void {
    const section: *Section = @ptrCast(@alignCast(owner orelse return));
    section.show_all_devices = on;
    refresh(section);
}

fn onDevicePicked(owner: ?*anyopaque, generation: usize, index: usize) void {
    const section: *Section = @ptrCast(@alignCast(owner orelse return));
    if (generation != std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(section.device_ids))) return;
    if (index >= section.device_ids.len) return;
    const id = section.device_ids[index];
    if (findPointer(section, id) == null) return refresh(section);
    section.selected_id = id;
    section.status = .none;
    refresh(section);
}

fn originLabel(section: *Section, pointer: ?*const Pointer, comptime key: []const u8, supported: bool) Widget {
    const identity = if (pointer) |target| target.persistent_id else null;
    const custom = config.input_device.isOverridden(section.server.config.input_devices, identity, key);
    var label = dimLabel(if (!supported) i18n.tr("Not supported") else if (custom) i18n.tr("Custom") else i18n.tr("Default"));
    label.name = key ++ "_origin";
    label.kind.text.font_size = 11;
    return label;
}

fn markCustom(section: *Section, comptime key: []const u8) void {
    const label = if (comptime std.mem.eql(u8, key, "pointer_speed")) &section.speed_label_children[1] else blk: {
        inline for (bool_keys, 0..) |candidate, i| {
            if (comptime std.mem.eql(u8, candidate, key)) break :blk &section.bool_label_children[i][1];
        }
        inline for (choice_keys, 0..) |candidate, i| {
            if (comptime std.mem.eql(u8, candidate, key)) break :blk &section.choice_label_children[i][1];
        }
        unreachable;
    };
    label.kind.text.content = i18n.tr("Custom");
    label.markDirty();
    section.selector_header_children[1].kind.button.state = .idle;
    section.selector_header_children[1].markDirty();
}

fn buildSpeed(section: *Section, pointer: ?*const Pointer, row_count: *usize) void {
    const speed = if (pointer) |target| target.values.pointer_speed else null;
    const editable = if (pointer) |target| target.persistent_id != null else false;
    const value: f32 = if (speed) |number| @floatCast(number) else 0;
    const formatted = std.fmt.bufPrint(&section.speed_value_buf, "{d:.1}", .{value}) catch "?";
    section.speed_label_children = .{ fgLabel(i18n.tr("Pointer speed")), originLabel(section, pointer, "pointer_speed", speed != null) };
    const title: Widget = .{
        .kind = .container,
        .direction = .column,
        .@"align" = .stretch,
        .gap = panel.metrics.label_gap,
        .children = &section.speed_label_children,
    };
    const setting = if (editable and speed != null)
        panel.sliderRowWithLabel(&section.speed_group_children, &section.speed_header_children, title, .{
            .name = "pointer_speed",
            .kind = .{ .slider = .{ .value = value, .min = -1, .max = 1, .step = default_speed_step, .owner = section, .id = @intCast(pointer.?.id), .on_change = &onSpeedChanged } },
        }, formatted)
    else fallback: {
        section.speed_group_children = .{
            title,
            .{ .name = "pointer_speed", .kind = .{ .text = .{ .content = if (speed != null) formatted else "", .color = panel.palette().dim, .font_size = panel.metrics.control_size } } },
        };
        break :fallback row(&section.speed_group_children);
    };
    layout.appendRow(&section.row_storage, row_count, setting);
}

fn buildToggle(self: *Section, pointer: ?*const Pointer, index: usize, comptime key: []const u8, label: []const u8) Widget {
    const value = if (pointer) |target| @field(target.values, key) else null;
    const editable = if (pointer) |target| target.persistent_id != null else false;
    self.bool_label_children[index] = .{ fgLabel(label), originLabel(self, pointer, key, value != null) };
    self.bool_row_children[index] = .{
        .{ .kind = .container, .direction = .column, .gap = 4, .children = &self.bool_label_children[index] },
        .{
            .name = key,
            .kind = .{
                .toggle = .{
                    .on = value orelse false,
                    .disabled = value == null or !editable,
                    .owner = self,
                    .id = if (pointer) |target| @intCast(target.id) else 0,
                    .on_change = &struct {
                        fn changed(owner: ?*anyopaque, id: usize, on: bool) void {
                            const section: *Section = @ptrCast(@alignCast(owner orelse return));
                            _ = changeDevice(section, id, key, on);
                            // A rejected setter must restore the switch from the
                            // backend. Successful changes keep its slide animation.
                            if (section.status != .none) refresh(section);
                        }
                    }.changed,
                },
            },
        },
    };
    return row(&self.bool_row_children[index]);
}

fn buildDeviceChoice(
    section: *Section,
    pointer: ?*const Pointer,
    index: usize,
    comptime key: []const u8,
    title: []const u8,
    labels: [3][]const u8,
    comptime values: [3]config.input_device.Value(key),
) Widget {
    const actual = if (pointer) |target| @field(target.values, key) else null;
    const editable = if (pointer) |target| target.persistent_id != null else false;
    const choice = if (actual) |value| std.mem.indexOfScalar(config.input_device.Value(key), &values, value) else null;
    section.choice_labels[index] = labels;
    section.choice_label_children[index] = .{ fgLabel(title), originLabel(section, pointer, key, choice != null) };
    section.choice_row_children[index] = .{
        .{ .kind = .container, .direction = .column, .gap = 4, .children = &section.choice_label_children[index] },
        .{
            .name = key,
            .kind = .{ .select = .{
                .labels = &section.choice_labels[index],
                .selected = choice,
                .disabled = choice == null or !editable,
                .owner = section,
                .id = if (pointer) |target| @intCast(target.id) else 0,
                .on_change = &struct {
                    fn changed(owner: ?*anyopaque, id: usize, selected_index: usize) void {
                        const live: *Section = @ptrCast(@alignCast(owner orelse return));
                        if (selected_index >= values.len) return refresh(live);
                        _ = changeDevice(live, id, key, values[selected_index]);
                        if (live.status != .none) refresh(live);
                    }
                }.changed,
            } },
            .width = .{ .fixed = panel.metrics.select_width },
            .height = .{ .fixed = panel.metrics.control_height },
        },
    };
    return row(&section.choice_row_children[index]);
}

/// The compositor tries the values on the device, and only what the device
/// took is saved. One at a time: each step waits for the one before.
const DeviceChange = struct {
    id: u64,
    identity: []u8,
    values: types.PointerValues,
    reset: bool,

    pub fn free(change: DeviceChange) void {
        gpa.free(change.identity);
    }
};

fn changeDevice(section: *Section, id: usize, comptime key: []const u8, value: config.input_device.Value(key)) bool {
    const pointer = selected(section, id) orelse {
        refresh(section);
        return false;
    };
    if (pointer.persistent_id == null or @field(pointer.values, key) == null) {
        section.status = .unavailable;
        refresh(section);
        return false;
    }
    var values: types.PointerValues = .{};
    @field(values, key) = value;
    return queueChange(section, pointer, values, false);
}

fn onResetDevice(owner: ?*anyopaque, id: usize) void {
    const section: *Section = @ptrCast(@alignCast(owner orelse return));
    const pointer = selected(section, id) orelse return refresh(section);
    const identity = pointer.persistent_id orelse return refresh(section);
    if (!config.input_device.hasOverrides(section.server.config.input_devices, identity)) return refresh(section);
    const defaults = config.input_device.resolve(section.server.config.input, &.{}, null, pointer.kind == .touchpad);
    var values: types.PointerValues = .{};
    inline for (@typeInfo(types.PointerValues).@"struct".field_names) |key| {
        if (@field(pointer.values, key)) |now| {
            if (now != @field(defaults, key)) @field(values, key) = @field(defaults, key);
        }
    }
    _ = queueChange(section, pointer, values, true);
}

fn queueChange(section: *Section, pointer: *const Pointer, values: types.PointerValues, reset: bool) bool {
    const identity = gpa.dupe(u8, pointer.persistent_id.?) catch return false;
    section.changes.append(gpa, .{ .id = pointer.id, .identity = identity, .values = values, .reset = reset }) catch {
        gpa.free(identity);
        return false;
    };
    deviceSaveStarted(section, pointer);
    if (section.changes.items.len == 1) tryChange(section);
    return true;
}

fn tryChange(section: *Section) void {
    const change = section.changes.items[0];
    section.server.link.act(.{ .pointer = .{ .id = change.id, .values = change.values } }, changeTried);
}

fn changeTried(server: *Server, result: anyerror!void) void {
    const section = &(server.input.open_control_center orelse return).input;
    if (section.changes.items.len == 0) return;
    const change = section.changes.items[0];
    result catch |err| return changeEnded(section, switch (err) {
        error.DeviceUnsupported => .unavailable,
        error.DeviceNotRestored => if (change.reset) .reset_restore_failed else .rollback_failed,
        else => if (change.reset) .reset_failed else .apply_failed,
    });
    const Save = struct {
        fn write(a: std.mem.Allocator, io: std.Io, path: []const u8, identity: []const u8, values: types.PointerValues, reset: bool) !void {
            if (reset) return config.setting_save.resetInputDevice(a, io, path, identity);
            inline for (@typeInfo(types.PointerValues).@"struct".field_names) |key| {
                if (@field(values, key)) |value| try config.setting_save.saveInputDevice(a, io, path, identity, key, if (@TypeOf(value) == f64) @floatCast(value) else value);
            }
        }
    };
    save_jobs.queueWith(server, Save.write, .{ change.identity, change.values, change.reset }, .{ .reload = true }, {}, changeSaved) catch |err| changeSaved(server, {}, err);
}

fn changeSaved(server: *Server, _: void, result: anyerror!void) void {
    const section = &(server.input.open_control_center orelse return).input;
    if (section.changes.items.len == 0) return;
    result catch |err| {
        std.log.warn("could not save device settings: {}", .{err});
        return server.link.act(.{ .pointer_restore = section.changes.items[0].id }, changeUndone);
    };
    changeEnded(section, .none);
}

fn changeUndone(server: *Server, result: anyerror!void) void {
    const section = &(server.input.open_control_center orelse return).input;
    if (section.changes.items.len == 0) return;
    changeEnded(section, if (result) |_| .save_failed else |_| .rollback_failed);
}

fn changeEnded(section: *Section, status: @FieldType(Section, "status")) void {
    const change = section.changes.orderedRemove(0);
    defer change.free();
    if (section.changes.items.len > 0) tryChange(section);
    const current = deviceSaved(section.server, change.id) orelse return;
    current.status = status;
    if (status == .none and !change.reset) inline for (@typeInfo(types.PointerValues).@"struct".field_names) |key| {
        if (@field(change.values, key) != null) markCustom(current, key);
    };
    refresh(current);
}

fn deviceSaveStarted(section: *Section, pointer: *const Pointer) void {
    section.device_save_pending = pointer.id;
    section.selector_children[2].kind.text.content = statusText(section, pointer);
    section.selector_children[2].markDirty();
}

/// The section, if it still shows the device a finished save was for.
fn deviceSaved(server: *Server, id: u64) ?*Section {
    const cc = server.input.open_control_center orelse return null;
    // The label stays while another change for the same device waits.
    for (cc.input.changes.items) |waiting| if (waiting.id == id) return null;
    if (cc.input.device_save_pending == id) cc.input.device_save_pending = null;
    return if (cc.input.selected_id == id) &cc.input else null;
}

fn onSpeedChanged(owner: ?*anyopaque, id: usize, value: f32) void {
    const section: *Section = @ptrCast(@alignCast(owner orelse return));
    // A drag saves its last value on release (`commitSpeed`).
    if (section.server.input.open_control_center) |cc| if (cc.pointer_down) {
        section.dragged_speed = .{ .id = id, .value = value };
    };
    if (section.dragged_speed == null and !changeDevice(section, id, "pointer_speed", value)) return;
    section.speed_header_children[1].kind.text.content = std.fmt.bufPrint(&section.speed_value_buf, "{d:.1}", .{value}) catch "?";
    section.speed_header_children[1].markDirty();
}

pub fn commitSpeed(section: *Section) void {
    const dragged = section.dragged_speed orelse return;
    section.dragged_speed = null;
    _ = changeDevice(section, dragged.id, "pointer_speed", dragged.value);
}

// --- Touchscreens ---

fn selectedTouch(section: *Section, id: usize) ?*const types.Touchscreen {
    // A queued callback from the old selection must not edit the new one.
    if (section.touch_selected != @as(?u64, @intCast(id))) return null;
    return findTouch(section, @intCast(id));
}

fn enumerateTouch(section: *Section) void {
    // The arena was reset by the pointer enumeration; only allocate here.
    const a = section.arena.allocator();
    section.touch_ids = &.{};
    section.touch_labels = &.{};
    section.touch_icons = &.{};
    const count = section.server.state.touchscreens.len;
    const ids = a.alloc(u64, count) catch return;
    const labels = a.alloc([]const u8, count) catch return;
    const icons = a.alloc(layout.IconId, count) catch return;
    const duplicate = a.alloc(bool, count) catch return;
    var found: usize = 0;
    for (section.server.state.touchscreens) |tracked| {
        const label = a.dupe(u8, if (tracked.name.len > 0) tracked.name else i18n.tr("Touchscreen")) catch break;
        ids[found] = tracked.id;
        labels[found] = label;
        icons[found] = .display;
        found += 1;
    }
    // Only simultaneous name collisions need a live suffix; labels never
    // participate in configuration matching.
    @memset(duplicate[0..found], false);
    for (labels[0..found], 0..) |name, i| {
        for (labels[i + 1 .. found], i + 1..) |other, j| {
            if (std.mem.eql(u8, name, other)) {
                duplicate[i] = true;
                duplicate[j] = true;
            }
        }
    }
    for (duplicate[0..found], 0..) |collides, i| {
        if (!collides) continue;
        const tracked = findTouch(section, ids[i]) orelse continue;
        labels[i] = if (tracked.sysname) |sysname|
            std.fmt.allocPrint(a, "{s} ({s})", .{ labels[i], sysname }) catch labels[i]
        else
            std.fmt.allocPrint(a, "{s} ({d})", .{ labels[i], i + 1 }) catch labels[i];
    }
    section.touch_ids = ids[0..found];
    section.touch_labels = labels[0..found];
    section.touch_icons = icons[0..found];
    if (section.touch_selected) |token| {
        // Keep a queued callback's error status alive with its selection.
        if (std.mem.indexOfScalar(u64, section.touch_ids, token) != null) return;
    }
    section.touch_selected = if (found > 0) ids[0] else null;
    section.touch_save_generation = 0;
    section.touch_status = .none;
}

fn touchIdentityText(tracked: ?*const types.Touchscreen) []const u8 {
    const device = tracked orelse return i18n.tr("No touchscreens connected.");
    if (device.persistent_id != null) return i18n.tr("Settings apply only to this device.");
    return i18n.tr("No unique device identity; settings are unavailable.");
}

fn touchStatusText(section: *Section, tracked: ?*const types.Touchscreen) []const u8 {
    if (section.touch_status == .save_failed) return i18n.tr("Could not save. The previous settings were restored.");
    if (section.touch_status == .unknown_output) return i18n.tr("That display is no longer available.");
    const device = tracked orelse return "";
    if (device.persistent_id == null) return "";
    const output_name = device.target_output;
    return switch (device.target) {
        .configured => i18n.fmt(&section.touch_status_buf, i18n.tr("Touch input is assigned to {output}."), .{ .output = output_name }) catch "",
        .suspended => i18n.fmt(&section.touch_status_buf, i18n.tr("Waiting for {output} to reconnect. Touch input is paused."), .{ .output = device.configured_output orelse "" }) catch "",
        .backend => i18n.fmt(&section.touch_status_buf, i18n.tr("Touch input goes to the display the device reports: {output}."), .{ .output = output_name }) catch "",
        .builtin => i18n.fmt(&section.touch_status_buf, i18n.tr("Touch input goes to the built-in panel: {output}."), .{ .output = output_name }) catch "",
        .layout => i18n.tr("Touch input spans the whole desktop."),
    };
}

/// Invalidates a menu that predates a device or display list change, even
/// when the labels happen to survive.
fn touchGeneration(section: *Section, chosen_index: usize) usize {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(std.mem.sliceAsBytes(section.touch_ids));
    for (section.touch_output_names) |name| {
        var len: usize = name.len;
        hasher.update(std.mem.asBytes(&len));
        hasher.update(name);
    }
    hasher.update(std.mem.asBytes(&chosen_index));
    for (section.touch_disabled_options[0..section.touch_disabled_count]) |option| {
        hasher.update(std.mem.asBytes(&option));
    }
    return @truncate(hasher.final());
}

fn onTouchscreenPicked(owner: ?*anyopaque, generation: usize, index: usize) void {
    const section: *Section = @ptrCast(@alignCast(owner orelse return));
    if (generation != std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(section.touch_ids))) return;
    if (index >= section.touch_ids.len) return;
    const token = section.touch_ids[index];
    if (findTouch(section, token) == null) return refresh(section);
    section.touch_selected = token;
    section.touch_save_generation = 0;
    section.touch_status = .none;
    refresh(section);
}

fn onTouchOutputPicked(owner: ?*anyopaque, id: usize, index: usize) void {
    const section: *Section = @ptrCast(@alignCast(owner orelse return));
    if (id != touchGeneration(section, section.touch_output_selected)) return;
    if (index >= section.touch_output_names.len) return;
    const device = (if (section.touch_selected) |token| findTouch(section, token) else null) orelse return refresh(section);
    const identity = device.persistent_id orelse return refresh(section);
    const chosen: ?[]const u8 = if (index == 0) null else section.touch_output_names[index];
    saveTouchMapping(section, identity, chosen);
}

fn onTouchReset(owner: ?*anyopaque, id: usize) void {
    const section: *Section = @ptrCast(@alignCast(owner orelse return));
    const device = selectedTouch(section, id) orelse return refresh(section);
    const identity = device.persistent_id orelse return refresh(section);
    if (device.configured_output == null) return refresh(section);
    saveTouchMapping(section, identity, null);
}

fn saveTouchMapping(section: *Section, identity: []const u8, output: ?[]const u8) void {
    const server = section.server;
    next_touch_save_generation += 1;
    const generation = next_touch_save_generation;
    section.touch_save_generation = generation;
    section.touch_status = .none;
    const Save = struct {
        fn write(a: std.mem.Allocator, io: std.Io, path: []const u8, stable_id: []const u8, chosen: ?[]const u8) !void {
            if (chosen) |name| try config.setting_save.saveTouchOutput(a, io, path, stable_id, name) else try config.setting_save.unsetTouchOutput(a, io, path, stable_id);
        }
    };
    save_jobs.queueWith(server, Save.write, .{ identity, output }, .{ .reload = true }, generation, touchMappingSaved) catch |err|
        return touchMappingSaved(server, generation, err);
    refresh(section);
}

fn touchMappingSaved(server: *Server, generation: u64, result: anyerror!void) void {
    // Ignore old completions after another request, device selection or panel close.
    const cc = server.input.open_control_center orelse return;
    const section = &cc.input;
    if (section.touch_save_generation != generation) return;
    section.touch_status = if (result) |_| .none else |err| if (err == error.UnknownOutput) .unknown_output else .save_failed;
    refresh(section);
}

fn buildTouch(section: *Section, row_count: *usize) void {
    enumerateTouch(section);
    const tracked = if (section.touch_selected) |token| findTouch(section, token) else null;
    const identity = if (tracked) |device| device.persistent_id else null;
    const a = section.arena.allocator();

    // Display options: Automatic, every connected enabled output, and a
    // stored-but-unreachable assignment kept visible as a disabled choice.
    var enabled_count: usize = 0;
    for (section.server.state.outputs) |output| {
        if (output.enabled) enabled_count += 1;
    }
    const names = a.alloc([]const u8, enabled_count + 2) catch return;
    names[0] = i18n.tr("Automatic");
    var name_count: usize = 1;
    for (section.server.state.outputs) |output| {
        if (!output.enabled) continue;
        names[name_count] = a.dupe(u8, output.name) catch return;
        name_count += 1;
    }
    var disabled_options: []const usize = &.{};
    var chosen_index: usize = 0;
    if (tracked) |device| {
        if (device.configured_output) |wanted| {
            for (names[0..name_count], 0..) |name, index| {
                if (index != 0 and std.mem.eql(u8, name, wanted)) chosen_index = index;
            }
            if (chosen_index == 0) {
                // The saved preference stays visible and stored, but cannot
                // be committed again while its target is disconnected.
                names[name_count] = a.dupe(u8, wanted) catch return;
                section.touch_disabled_options[0] = name_count;
                disabled_options = section.touch_disabled_options[0..1];
                chosen_index = name_count;
                name_count += 1;
            }
        }
    }
    section.touch_output_names = names[0..name_count];
    section.touch_disabled_count = disabled_options.len;
    section.touch_output_selected = chosen_index;

    section.touch_header_children = .{
        fgLabel(i18n.tr("Touchscreen")),
        .{ .name = "touch_reset", .kind = .{ .button = .{
            .label = i18n.tr("Reset to automatic"),
            .owner = section,
            .id = if (tracked) |device| @intCast(device.id) else 0,
            .on_click = &onTouchReset,
            .state = if (tracked != null and identity != null and tracked.?.configured_output != null) .idle else .disabled,
        } }, .height = .{ .fixed = 32 } },
    };
    const device_index = if (section.touch_selected) |token| std.mem.indexOfScalar(u64, section.touch_ids, token) else null;
    section.touch_output_row_children = .{
        fgLabel(i18n.tr("Display")),
        .{ .name = "touch_output", .kind = .{ .select = .{
            .labels = section.touch_output_names,
            .selected = chosen_index,
            .disabled_options = disabled_options,
            .disabled = tracked == null or identity == null,
            .owner = section,
            .id = touchGeneration(section, chosen_index),
            .on_change = &onTouchOutputPicked,
        } }, .width = .{ .fixed = panel.metrics.select_width }, .height = .{ .fixed = panel.metrics.control_height } },
    };
    section.touch_children = .{
        row(&section.touch_header_children),
        .{
            .name = "touch_device",
            .kind = .{ .select = .{
                .labels = section.touch_labels,
                .icons = section.touch_icons,
                .id = @intCast(std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(section.touch_ids))),
                .selected = device_index,
                .disabled = section.touch_ids.len == 0,
                .placeholder = i18n.tr("No touchscreens"),
                .owner = section,
                .on_change = &onTouchscreenPicked,
            } },
            .width = .{ .percent = 1 },
        },
        dimLabel(touchIdentityText(tracked)),
        row(&section.touch_output_row_children),
        dimLabel(touchStatusText(section, tracked)),
    };
    layout.appendRow(&section.row_storage, row_count, .{ .kind = .container, .direction = .column, .gap = 8, .children = &section.touch_children });
}

fn indexOfNearest(values: []const f32, target: f32) usize {
    var best: usize = 0;
    var best_d = @abs(values[0] - target);
    for (values, 0..) |candidate, i| {
        const distance = @abs(candidate - target);
        if (distance < best_d) {
            best = i;
            best_d = distance;
        }
    }
    return best;
}

fn keyRepeat(server: *const Server) struct { delay: f32, rate: f32 } {
    const state = &server.state;
    if (state.key_repeat_rate > 0) return .{ .delay = @floatFromInt(state.key_repeat_delay), .rate = @floatFromInt(state.key_repeat_rate) };
    return .{ .delay = @floatFromInt(server.config.input.key_repeat_delay), .rate = @floatFromInt(server.config.input.key_repeat_rate) };
}

pub fn build(out: *Section, server: *Server) void {
    out.server = server;
    var row_count: usize = 0;
    const pointer = buildSelector(out, &row_count);
    buildSpeed(out, pointer, &row_count);
    const strict = server.state.strict_disable_while_typing;
    out.strict_dwt_label_children = .{
        fgLabel(i18n.tr("Strict disable while typing")),
        panel.description(if (strict != null) i18n.tr("Works independently of Disable while typing. All physical touchpads on this seat; 500 ms after typing.") else i18n.tr("Available only in the native physical session")),
    };
    out.strict_dwt_row_children = .{
        .{ .kind = .container, .direction = .column, .gap = 4, .children = &out.strict_dwt_label_children },
        .{ .name = "strict_disable_while_typing", .kind = .{ .toggle = .{
            .on = strict orelse false,
            .disabled = strict == null,
            .owner = out,
            .on_change = &onStrictDwtChanged,
        } } },
    };
    out.bool_rows = .{
        buildToggle(out, pointer, 0, "natural_scroll", i18n.tr("Natural scroll")),
        buildToggle(out, pointer, 1, "left_handed", i18n.tr("Left-handed mode")),
        buildToggle(out, pointer, 2, "tap_to_click", i18n.tr("Tap to click")),
        buildToggle(out, pointer, 3, "tap_drag", i18n.tr("Tap and drag")),
        buildToggle(out, pointer, 4, "disable_while_typing", i18n.tr("Disable while typing")),
        row(&out.strict_dwt_row_children),
        buildToggle(out, pointer, 5, "click_lock", i18n.tr("Click Lock")),
        buildDeviceChoice(out, pointer, 0, "tap_button_map", i18n.tr("Tap button mapping"), .{ i18n.tr("Left, right, middle"), i18n.tr("Left, middle, right"), i18n.tr("Left, right, none") }, .{ .lrm, .lmr, .lrn }),
        buildDeviceChoice(out, pointer, 1, "tap_drag_fingers", i18n.tr("Tap and drag fingers"), .{ i18n.tr("1 finger"), i18n.tr("1 or 2 fingers"), i18n.tr("1, 2, or 3 fingers") }, .{ .single, .single_two, .single_two_three }),
    };
    layout.appendRow(&out.row_storage, &row_count, .{ .kind = .container, .direction = .column, .gap = 10, .children = &out.bool_rows });
    out.titlebar_scroll_row_children = .{
        fgLabel(i18n.tr("Scroll on titlebar to manage windows")),
        .{
            .name = "titlebar_scroll_window_actions",
            .kind = .{ .toggle = .{ .on = out.server.config.input.titlebar_scroll_window_actions, .owner = out, .on_change = &onTitlebarScrollChanged } },
        },
    };
    layout.appendRow(&out.row_storage, &row_count, row(&out.titlebar_scroll_row_children));
    const pointer_end = row_count;

    const repeat = keyRepeat(server);

    out.pan_speed_row_children = .{
        fgLabel(i18n.tr("Pan speed")),
        .{
            .name = "pan_speed",
            .kind = .{ .segmented = .{ .labels = &pan_speed_labels, .selected = indexOfNearest(&pan_speed_values, out.server.config.input.pan_speed), .owner = out, .on_change = &onPanSpeedChanged } },
            .width = .{ .fixed = pan_speed_segmented_width },
        },
    };
    const pan_speed_row = row(&out.pan_speed_row_children);
    layout.appendRow(&out.row_storage, &row_count, pan_speed_row);

    out.canvas_three_finger_pan_row_children = .{
        fgLabel(i18n.tr("Three-finger Canvas pan")),
        .{
            .name = "canvas_three_finger_pan",
            .kind = .{ .toggle = .{ .on = out.server.config.input.canvas_three_finger_pan, .owner = out, .on_change = &onCanvasThreeFingerPanChanged } },
        },
    };
    layout.appendRow(&out.row_storage, &row_count, row(&out.canvas_three_finger_pan_row_children));
    const canvas_end = row_count;

    out.delay_row_children = .{
        fgLabel(i18n.tr("Repeat delay")),
        .{ .name = "repeat_delay", .kind = .{ .stepper = .{ .value = repeat.delay, .min = 100, .max = 2000, .step = default_delay_step, .unit = "ms", .owner = out, .on_change = &onRepeatDelayChanged } } },
    };
    const delay_row = row(&out.delay_row_children);
    layout.appendRow(&out.row_storage, &row_count, delay_row);

    out.rate_row_children = .{
        fgLabel(i18n.tr("Repeat rate")),
        .{ .name = "repeat_rate", .kind = .{ .stepper = .{ .value = repeat.rate, .min = 1, .max = 100, .step = default_rate_step, .unit = "/s", .owner = out, .on_change = &onRepeatRateChanged } } },
    };
    const rate_row = row(&out.rate_row_children);
    layout.appendRow(&out.row_storage, &row_count, rate_row);

    out.cards = .{
        panel.card(out.row_storage[0..pointer_end]),
        panel.card(out.row_storage[pointer_end..canvas_end]),
        panel.card(out.row_storage[canvas_end..row_count]),
        .{ .kind = .container },
    };
    out.card_count = 3;
    // The Touchscreens card appears only while a touch device is connected.
    if (server.state.touchscreens.len > 0) {
        const global_rows = row_count;
        buildTouch(out, &row_count);
        out.cards[2] = panel.card(out.row_storage[canvas_end..global_rows]);
        out.cards[3] = panel.card(out.row_storage[global_rows..row_count]);
        out.card_count = 4;
    }
    for (out.cards[0..out.card_count]) |*card| card.name = "input";
}

fn onStrictDwtChanged(owner: ?*anyopaque, _: usize, enabled: bool) void {
    const section: *Section = @ptrCast(@alignCast(owner orelse return));
    if (section.server.state.strict_disable_while_typing == null) return refresh(section);
    // Global config: the native host already defers pointer refresh until an
    // active press/grab can safely finish. Do not enter [[input_device]].
    persist(section, "strict_disable_while_typing", enabled);
}

fn onTitlebarScrollChanged(owner: ?*anyopaque, _: usize, enabled: bool) void {
    const section: *Section = @ptrCast(@alignCast(owner orelse return));
    persist(section, "titlebar_scroll_window_actions", enabled);
}

fn onPanSpeedChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    const section: *Section = @ptrCast(@alignCast(owner orelse return));
    persist(section, "pan_speed", pan_speed_values[index]);
}

fn onCanvasThreeFingerPanChanged(owner: ?*anyopaque, _: usize, enabled: bool) void {
    const section: *Section = @ptrCast(@alignCast(owner orelse return));
    persist(section, "canvas_three_finger_pan", enabled);
}

fn onRepeatDelayChanged(owner: ?*anyopaque, _: usize, value: f32) void {
    const section: *Section = @ptrCast(@alignCast(owner orelse return));
    persist(section, "key_repeat_delay", @intFromFloat(value));
}

fn onRepeatRateChanged(owner: ?*anyopaque, _: usize, value: f32) void {
    const section: *Section = @ptrCast(@alignCast(owner orelse return));
    persist(section, "key_repeat_rate", @intFromFloat(value));
}

fn persist(section: *Section, comptime key: []const u8, value: @FieldType(@import("config").loader.InputConfig, key)) void {
    const server = section.server;
    // Keep hotplug and panel rebuilds consistent with the live setting too.
    @field(server.config.input, key) = value;
    save_jobs.queue(server, config.setting_save.saveInput, .{ key, value }, .{}) catch |err| {
        std.log.warn("could not save input setting '{s}': {}", .{ key, err });
    };
}
