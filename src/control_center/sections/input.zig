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
const Input = @import("../../Input.zig");
const Pointer = @import("../../Pointer.zig");
const Server = @import("../../Server.zig");
const touch_mod = @import("../../input/touch.zig");
const config_apply = @import("../../config_runtime/apply.zig");
const gpa = @import("../../main.zig").gpa;
const config = @import("config");
const libinput = @import("../../libinput.zig");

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
    row_storage: [9]Widget = undefined,
    selector_children: [4]Widget = undefined,
    selector_header_children: [2]Widget = undefined,
    speed_group_children: [2]Widget = undefined,
    speed_header_children: [2]Widget = undefined,
    speed_label_children: [2]Widget = undefined,
    bool_rows: [bool_keys.len + choice_keys.len]Widget = undefined,
    bool_row_children: [bool_keys.len][2]Widget = undefined,
    bool_label_children: [bool_keys.len][2]Widget = undefined,
    choice_row_children: [choice_keys.len][2]Widget = undefined,
    choice_label_children: [choice_keys.len][2]Widget = undefined,
    choice_labels: [choice_keys.len][3][]const u8 = undefined,
    speed_value_buf: [16]u8 = undefined,
    pan_speed_row_children: [2]Widget = undefined,
    canvas_three_finger_pan_row_children: [2]Widget = undefined,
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
    status: enum { none, unavailable, apply_failed, save_failed, rollback_failed, reset_failed, reset_restore_failed } = .none,
    input: *Input = undefined,
};

fn dimLabel(content: []const u8) Widget {
    return .{ .kind = .{ .text = .{ .content = content, .font_size = 13, .color = panel.palette().dim } } };
}

const fgLabel = panel.settingLabel;

const row = panel.settingRow;

fn refresh(section: *Section) void {
    if (section.input.server.input.open_control_center) |cc| cc.refresh();
}

fn selected(section: *Section, id: usize) ?*Pointer {
    // A queued callback from the old selection must not edit the new one.
    if (section.selected_id != id) return null;
    return Pointer.find(section.input, @intCast(id));
}

fn primaryPointer(input: *Input, pointer: *Pointer) bool {
    if (!libinput.isSettingsPointer(pointer.device)) return false;
    var iterator = input.pointers.iterator(.forward);
    while (iterator.next()) |other| {
        if (other != pointer and libinput.isTouchpadCompanion(pointer.device, other.device)) return false;
    }
    return true;
}

fn enumerate(section: *Section) void {
    _ = section.arena.reset(.retain_capacity);
    const a = section.arena.allocator();
    section.device_ids = &.{};
    section.device_labels = &.{};
    section.device_icons = &.{};
    const previous_selection = section.selected_id;
    section.selected_id = null;
    const count = section.input.pointers.length();
    const ids = a.alloc(u64, count) catch return;
    const labels = a.alloc([]const u8, count) catch return;
    const icons = a.alloc(layout.IconId, count) catch return;
    const duplicate = a.alloc(bool, count) catch return;
    var iterator = section.input.pointers.iterator(.forward);
    var found_count: usize = 0;
    var preferred: ?u64 = null;
    while (iterator.next()) |pointer| {
        if (!section.show_all_devices and !primaryPointer(section.input, pointer)) continue;
        const friendly = libinput.getFriendlyName(a, pointer.device) catch null;
        const raw_name = if (pointer.device.name) |name| std.mem.span(name) else "";
        const fallback_name = if (raw_name.len > 0) raw_name else i18n.tr("Pointer device");
        const label = friendly orelse (a.dupe(u8, fallback_name) catch break);
        ids[found_count] = pointer.id;
        labels[found_count] = label;
        icons[found_count] = switch (libinput.getKind(pointer.device)) {
            .mouse, .pointer => .mouse,
            .touchpad => .touchpad,
            .trackball => .trackball,
        };
        found_count += 1;
        if (preferred == null and pointer.persistentId() != null and
            (libinput.getPointerSpeed(pointer.device) != null or
                libinput.getNaturalScroll(pointer.device) != null or
                libinput.getLeftHanded(pointer.device) != null or
                libinput.getTapToClick(pointer.device) != null or
                libinput.getDisableWhileTyping(pointer.device) != null))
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
        const pointer = Pointer.find(section.input, ids[i]) orelse continue;
        labels[i] = if (libinput.getSysname(pointer.device)) |sysname|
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

fn statusText(section: *Section, pointer: ?*Pointer) []const u8 {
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
            (if (target.persistentId() != null) i18n.tr("Settings apply only to this device.") else i18n.tr("No unique device identity; settings are unavailable."))
        else
            i18n.tr("No pointer devices connected."),
    };
}

fn buildSelector(section: *Section, row_count: *usize) ?*Pointer {
    enumerate(section);
    const pointer = if (section.selected_id) |id| Pointer.find(section.input, id) else null;
    const index = if (section.selected_id) |id| std.mem.indexOfScalar(u64, section.device_ids, id) else null;
    const identity = if (pointer) |target| target.persistentId() else null;
    section.selector_header_children = .{
        fgLabel(i18n.tr("Pointer device")),
        .{ .name = "pointer_reset", .kind = .{ .button = .{
            .label = i18n.tr("Reset to defaults"),
            .owner = section,
            .id = if (pointer) |target| @intCast(target.id) else 0,
            .on_click = &onResetDevice,
            .state = if (config.input_device.hasOverrides(section.input.server.config.input_devices, identity)) .idle else .disabled,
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
    if (Pointer.find(section.input, id) == null) return refresh(section);
    section.selected_id = id;
    section.status = .none;
    refresh(section);
}

fn originLabel(section: *Section, pointer: ?*Pointer, comptime key: []const u8, supported: bool) Widget {
    const identity = if (pointer) |target| target.persistentId() else null;
    const custom = config.input_device.isOverridden(section.input.server.config.input_devices, identity, key);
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

fn buildSpeed(section: *Section, pointer: ?*Pointer, row_count: *usize) void {
    const speed = if (pointer) |target| libinput.getPointerSpeed(target.device) else null;
    const editable = if (pointer) |target| target.persistentId() != null else false;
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

fn buildToggle(self: *Section, pointer: ?*Pointer, index: usize, comptime key: []const u8, label: []const u8, comptime getter: anytype, comptime setter: anytype) Widget {
    const value = if (pointer) |target| getter(target.device) else null;
    const editable = if (pointer) |target| target.persistentId() != null else false;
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
                            _ = changeDevice(section, id, key, on, getter, setter);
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
    pointer: ?*Pointer,
    index: usize,
    comptime key: []const u8,
    title: []const u8,
    labels: [3][]const u8,
    comptime values: [3]config.input_device.Value(key),
    comptime getter: anytype,
    comptime setter: anytype,
) Widget {
    const actual = if (pointer) |target| getter(target.device) else null;
    const editable = if (pointer) |target| target.persistentId() != null else false;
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
                        _ = changeDevice(live, id, key, values[selected_index], getter, setter);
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

/// Prepare memory before touching hardware or disk. Only publish the new
/// record after both operations succeed, so hotplug and reload see one state.
fn changeDevice(section: *Section, id: usize, comptime key: []const u8, value: config.input_device.Value(key), comptime getter: anytype, comptime setter: anytype) bool {
    const pointer = selected(section, id) orelse {
        refresh(section);
        return false;
    };
    const identity = pointer.persistentId() orelse {
        section.status = .unavailable;
        refresh(section);
        return false;
    };
    const previous = getter(pointer.device) orelse {
        section.status = .unavailable;
        refresh(section);
        return false;
    };
    const server = section.input.server;
    const disk = server.config_disk orelse {
        section.status = .save_failed;
        refresh(section);
        return false;
    };
    const lease = disk.beginExclusive() catch {
        section.status = .save_failed;
        refresh(section);
        return false;
    };
    var transferred = false;
    defer if (!transferred) disk.endExclusive(lease);
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer if (!transferred) arena.deinit();
    const owned = arena.allocator();
    const path = owned.dupe(u8, server.config.path) catch return false;
    const stable_id = owned.dupe(u8, identity) catch return false;
    const result = setter(pointer.device, value);
    if (result != .applied) {
        section.status = if (result == .unsupported) .unavailable else .apply_failed;
        refresh(section);
        return false;
    }
    const Job = struct {
        pub const finish_on_shutdown = true;
        const Value = config.input_device.Value(key);
        arena: std.heap.ArenaAllocator,
        stable_id: []const u8,
        path: []const u8,
        pointer_id: u64,
        generation: u64,
        previous: @TypeOf(previous),
        value: Value,
        lease: u64,
        result: anyerror!void = error.NotFinished,

        pub fn run(job: *@This(), io: std.Io) void {
            job.result = config.setting_save.saveInputDevice(std.heap.c_allocator, io, job.path, job.stable_id, key, job.value);
        }

        pub fn complete(job: *@This(), target: *Server) void {
            defer target.config_disk.?.endExclusive(job.lease);
            const live = findPointer(target, job.pointer_id, job.stable_id);
            const current_section = editSection(target, job.pointer_id);
            pointerSaveEnded(target, job.pointer_id);
            job.result catch |err| {
                std.log.warn("could not save device setting '{s}': {}", .{ key, err });
                var restored = true;
                if (live) |device| {
                    if (job.generation == target.config_generation) {
                        restored = setter(device.device, job.previous) == .applied;
                    } else {
                        config_apply.applyPointerDevice(device);
                    }
                }
                if (current_section) |current| {
                    current.status = if (restored) .save_failed else .rollback_failed;
                    refresh(current);
                }
                return;
            };
            const prepared = config.input_device.prepareSet(&target.config, job.stable_id, key, job.value) catch {
                // The file was saved; normal reload can still install it.
                @import("../../config_runtime/watcher.zig").reloadConfig(target);
                return;
            };
            prepared.commit(&target.config);
            if (job.generation != target.config_generation) {
                if (live) |device| config_apply.applyPointerDevice(device);
            }
            if (current_section) |current| {
                markCustom(current, key);
                current.status = .none;
                refresh(current);
            }
        }

        pub fn deinit(job: *@This()) void {
            job.arena.deinit();
        }
    };
    disk.submitExclusive(lease, Job, .{
        .arena = arena,
        .stable_id = stable_id,
        .path = path,
        .pointer_id = pointer.id,
        .generation = server.config_generation,
        .previous = previous,
        .value = value,
        .lease = lease,
    }) catch |err| {
        std.log.warn("could not queue device setting '{s}': {}", .{ key, err });
        section.status = if (setter(pointer.device, previous) == .applied) .save_failed else .rollback_failed;
        refresh(section);
        return false;
    };
    transferred = true;
    pointerSaveStarted(section, pointer);
    return true;
}

fn findPointer(server: *Server, id: u64, stable: []const u8) ?*Pointer {
    const device = Pointer.find(&server.input, id) orelse return null;
    return if (std.mem.eql(u8, device.persistentId() orelse return null, stable)) device else null;
}

fn editSection(server: *Server, id: u64) ?*Section {
    const cc = server.input.open_control_center orelse return null;
    return if (cc.input.selected_id == id) &cc.input else null;
}

const reset_fields = .{
    .{ "pointer_speed", libinput.getPointerSpeed, libinput.setPointerSpeed },
    .{ "natural_scroll", libinput.getNaturalScroll, libinput.setNaturalScroll },
    .{ "left_handed", libinput.getLeftHanded, libinput.setLeftHanded },
    .{ "tap_to_click", libinput.getTapToClick, libinput.setTapToClick },
    .{ "tap_drag", libinput.getTapDrag, libinput.setTapDrag },
    .{ "click_lock", libinput.getClickLock, libinput.setClickLock },
    .{ "tap_button_map", libinput.getTapButtonMap, libinput.setTapButtonMap },
    .{ "tap_drag_fingers", libinput.getTapDragFingers, libinput.setTapDragFingers },
    .{ "disable_while_typing", libinput.getDisableWhileTyping, libinput.setDisableWhileTyping },
};

const DeviceSnapshot = struct {
    pointer_speed: ?f64 = null,
    natural_scroll: ?bool = null,
    left_handed: ?bool = null,
    tap_to_click: ?bool = null,
    tap_drag: ?bool = null,
    click_lock: ?bool = null,
    tap_button_map: ?libinput.TapButtonMap = null,
    tap_drag_fingers: ?libinput.TapDragFingers = null,
    disable_while_typing: ?bool = null,
};

fn restoreDevice(pointer: *Pointer, previous: DeviceSnapshot, changed: u16) bool {
    var restored = true;
    inline for (reset_fields, 0..) |field, i| {
        if (changed & (@as(u16, 1) << i) != 0) {
            if (field[2](pointer.device, @field(previous, field[0]).?) != .applied) restored = false;
        }
    }
    return restored;
}

fn onResetDevice(owner: ?*anyopaque, id: usize) void {
    const section: *Section = @ptrCast(@alignCast(owner orelse return));
    const pointer = selected(section, id) orelse return refresh(section);
    const identity = pointer.persistentId() orelse return refresh(section);
    const server = section.input.server;
    if (!config.input_device.hasOverrides(server.config.input_devices, identity)) return refresh(section);
    const disk = server.config_disk orelse {
        section.status = .save_failed;
        return refresh(section);
    };
    const lease = disk.beginExclusive() catch {
        section.status = .save_failed;
        return refresh(section);
    };
    var transferred = false;
    defer if (!transferred) disk.endExclusive(lease);
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer if (!transferred) arena.deinit();
    const owned = arena.allocator();
    const path = owned.dupe(u8, server.config.path) catch return;
    const stable_id = owned.dupe(u8, identity) catch return;
    var previous: DeviceSnapshot = .{};
    inline for (reset_fields) |field| @field(previous, field[0]) = field[1](pointer.device);
    const defaults = config.input_device.resolve(server.config.input, &.{}, null, libinput.isTouchpad(pointer.device));
    var changed: u16 = 0;
    inline for (reset_fields, 0..) |field, i| {
        if (@field(previous, field[0])) |before| {
            const value = @field(defaults, field[0]);
            if (before != value) {
                if (field[2](pointer.device, value) != .applied) {
                    section.status = if (restoreDevice(pointer, previous, changed)) .reset_failed else .reset_restore_failed;
                    return refresh(section);
                }
                changed |= @as(u16, 1) << i;
            }
        }
    }
    disk.submitExclusive(lease, ResetDevice, .{
        .arena = arena,
        .stable_id = stable_id,
        .path = path,
        .pointer_id = pointer.id,
        .generation = server.config_generation,
        .previous = previous,
        .changed = changed,
        .lease = lease,
    }) catch |err| {
        std.log.warn("could not queue device reset: {}", .{err});
        section.status = if (restoreDevice(pointer, previous, changed)) .save_failed else .rollback_failed;
        return refresh(section);
    };
    transferred = true;
    pointerSaveStarted(section, pointer);
}

fn pointerSaveStarted(section: *Section, pointer: *Pointer) void {
    section.device_save_pending = pointer.id;
    section.selector_children[2].kind.text.content = statusText(section, pointer);
    section.selector_children[2].markDirty();
}

fn pointerSaveEnded(server: *Server, id: u64) void {
    const cc = server.input.open_control_center orelse return;
    if (cc.input.device_save_pending == id) cc.input.device_save_pending = null;
}

const ResetDevice = struct {
    pub const finish_on_shutdown = true;
    arena: std.heap.ArenaAllocator,
    stable_id: []const u8,
    path: []const u8,
    pointer_id: u64,
    generation: u64,
    previous: DeviceSnapshot,
    changed: u16,
    lease: u64,
    result: anyerror!void = error.NotFinished,

    pub fn run(job: *ResetDevice, io: std.Io) void {
        job.result = config.setting_save.resetInputDevice(std.heap.c_allocator, io, job.path, job.stable_id);
    }

    pub fn complete(job: *ResetDevice, server: *Server) void {
        defer server.config_disk.?.endExclusive(job.lease);
        const live = findPointer(server, job.pointer_id, job.stable_id);
        const current_section = editSection(server, job.pointer_id);
        pointerSaveEnded(server, job.pointer_id);
        job.result catch |err| {
            std.log.warn("could not reset device settings: {}", .{err});
            var restored = true;
            if (live) |device| {
                if (job.generation == server.config_generation) {
                    restored = restoreDevice(device, job.previous, job.changed);
                } else {
                    config_apply.applyPointerDevice(device);
                }
            }
            if (current_section) |current| {
                current.status = if (restored) .save_failed else .rollback_failed;
                refresh(current);
            }
            return;
        };
        const prepared = config.input_device.prepareReset(&server.config, job.stable_id) catch {
            @import("../../config_runtime/watcher.zig").reloadConfig(server);
            return;
        };
        prepared.commit(&server.config);
        if (live) |device| config_apply.applyPointerDevice(device);
        if (current_section) |current| {
            current.status = .none;
            refresh(current);
        }
    }

    pub fn deinit(job: *ResetDevice) void {
        job.arena.deinit();
    }
};

fn onSpeedChanged(owner: ?*anyopaque, id: usize, value: f32) void {
    const section: *Section = @ptrCast(@alignCast(owner orelse return));
    if (!changeDevice(section, id, "pointer_speed", value, libinput.getPointerSpeed, libinput.setPointerSpeed)) return;
    section.speed_header_children[1].kind.text.content = std.fmt.bufPrint(&section.speed_value_buf, "{d:.1}", .{value}) catch "?";
    section.speed_header_children[1].markDirty();
}

// --- Touchscreens ---

fn selectedTouch(section: *Section, id: usize) ?*touch_mod.Device {
    // A queued callback from the old selection must not edit the new one.
    if (section.touch_selected != @as(?u64, @intCast(id))) return null;
    return section.input.touch.findDevice(@intCast(id));
}

fn enumerateTouch(section: *Section) void {
    // The arena was reset by the pointer enumeration; only allocate here.
    const a = section.arena.allocator();
    section.touch_ids = &.{};
    section.touch_labels = &.{};
    section.touch_icons = &.{};
    const count = section.input.touch.devices.length();
    const ids = a.alloc(u64, count) catch return;
    const labels = a.alloc([]const u8, count) catch return;
    const icons = a.alloc(layout.IconId, count) catch return;
    const duplicate = a.alloc(bool, count) catch return;
    var iterator = section.input.touch.devices.iterator(.forward);
    var found: usize = 0;
    while (iterator.next()) |tracked| {
        const friendly = libinput.getFriendlyName(a, tracked.device) catch null;
        const raw_name = if (tracked.device.name) |name| std.mem.span(name) else "";
        const fallback_name = if (raw_name.len > 0) raw_name else i18n.tr("Touchscreen");
        const label = friendly orelse (a.dupe(u8, fallback_name) catch break);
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
        const tracked = section.input.touch.findDevice(ids[i]) orelse continue;
        labels[i] = if (libinput.getSysname(tracked.device)) |sysname|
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

fn touchIdentityText(tracked: ?*touch_mod.Device) []const u8 {
    const device = tracked orelse return i18n.tr("No touchscreens connected.");
    if (device.persistentId() != null) return i18n.tr("Settings apply only to this device.");
    return i18n.tr("No unique device identity; settings are unavailable.");
}

fn touchStatusText(section: *Section, tracked: ?*touch_mod.Device) []const u8 {
    if (section.touch_status == .save_failed) return i18n.tr("Could not save. The previous settings were restored.");
    if (section.touch_status == .unknown_output) return i18n.tr("That display is no longer available.");
    const device = tracked orelse return "";
    if (device.persistentId() == null) return "";
    const resolved = touch_mod.mapping(device);
    const output_name = if (resolved.output) |output| std.mem.span(output.wlr_output.name) else "";
    return switch (resolved.kind) {
        .configured => i18n.fmt(&section.touch_status_buf, i18n.tr("Touch input is assigned to {output}."), .{ .output = output_name }) catch "",
        .suspended => i18n.fmt(&section.touch_status_buf, i18n.tr("Waiting for {output} to reconnect. Touch input is paused."), .{ .output = device.configuredOutput() orelse "" }) catch "",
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
    if (section.input.touch.findDevice(token) == null) return refresh(section);
    section.touch_selected = token;
    section.touch_save_generation = 0;
    section.touch_status = .none;
    refresh(section);
}

fn onTouchOutputPicked(owner: ?*anyopaque, id: usize, index: usize) void {
    const section: *Section = @ptrCast(@alignCast(owner orelse return));
    if (id != touchGeneration(section, section.touch_output_selected)) return;
    if (index >= section.touch_output_names.len) return;
    const device = (if (section.touch_selected) |token| section.input.touch.findDevice(token) else null) orelse return refresh(section);
    const identity = device.persistentId() orelse return refresh(section);
    const chosen: ?[]const u8 = if (index == 0) null else section.touch_output_names[index];
    saveTouchMapping(section, identity, chosen);
}

fn onTouchReset(owner: ?*anyopaque, id: usize) void {
    const section: *Section = @ptrCast(@alignCast(owner orelse return));
    const device = selectedTouch(section, id) orelse return refresh(section);
    const identity = device.persistentId() orelse return refresh(section);
    if (device.configuredOutput() == null) return refresh(section);
    saveTouchMapping(section, identity, null);
}

fn saveTouchMapping(section: *Section, identity: []const u8, output: ?[]const u8) void {
    const server = section.input.server;
    next_touch_save_generation += 1;
    const generation = next_touch_save_generation;
    section.touch_save_generation = generation;
    section.touch_status = .none;
    config_apply.setTouchOutputForSettings(server, identity, output, generation, touchMappingSaved) catch |err|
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
    const tracked = if (section.touch_selected) |token| section.input.touch.findDevice(token) else null;
    const identity = if (tracked) |device| device.persistentId() else null;
    const a = section.arena.allocator();

    // Display options: Automatic, every connected enabled output, and a
    // stored-but-unreachable assignment kept visible as a disabled choice.
    var enabled_count: usize = 0;
    var outputs = section.input.server.outputs.iterator(.forward);
    while (outputs.next()) |output| {
        if (output.isLogicallyEnabled()) enabled_count += 1;
    }
    const names = a.alloc([]const u8, enabled_count + 2) catch return;
    names[0] = i18n.tr("Automatic");
    var name_count: usize = 1;
    outputs = section.input.server.outputs.iterator(.forward);
    while (outputs.next()) |output| {
        if (!output.isLogicallyEnabled()) continue;
        names[name_count] = a.dupe(u8, std.mem.span(output.wlr_output.name)) catch return;
        name_count += 1;
    }
    var disabled_options: []const usize = &.{};
    var chosen_index: usize = 0;
    if (tracked) |device| {
        if (device.configuredOutput()) |wanted| {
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
            .state = if (tracked != null and identity != null and tracked.?.configuredOutput() != null) .idle else .disabled,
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

fn firstKeyboardRepeat(input: *Input) struct { delay: f32, rate: f32 } {
    if (input.keyboards.first()) |keyboard| {
        const wlr_kb = keyboard.device.toKeyboard();
        return .{ .delay = @floatFromInt(wlr_kb.repeat_info.delay), .rate = @floatFromInt(wlr_kb.repeat_info.rate) };
    }
    return .{ .delay = @floatFromInt(input.server.config.input.key_repeat_delay), .rate = @floatFromInt(input.server.config.input.key_repeat_rate) };
}

pub fn build(out: *Section, input: *Input) void {
    out.input = input;
    var row_count: usize = 0;
    const pointer = buildSelector(out, &row_count);
    buildSpeed(out, pointer, &row_count);
    out.bool_rows = .{
        buildToggle(out, pointer, 0, "natural_scroll", i18n.tr("Natural scroll"), libinput.getNaturalScroll, libinput.setNaturalScroll),
        buildToggle(out, pointer, 1, "left_handed", i18n.tr("Left-handed mode"), libinput.getLeftHanded, libinput.setLeftHanded),
        buildToggle(out, pointer, 2, "tap_to_click", i18n.tr("Tap to click"), libinput.getTapToClick, libinput.setTapToClick),
        buildToggle(out, pointer, 3, "tap_drag", i18n.tr("Tap and drag"), libinput.getTapDrag, libinput.setTapDrag),
        buildToggle(out, pointer, 4, "disable_while_typing", i18n.tr("Disable while typing"), libinput.getDisableWhileTyping, libinput.setDisableWhileTyping),
        buildToggle(out, pointer, 5, "click_lock", i18n.tr("Click Lock"), libinput.getClickLock, libinput.setClickLock),
        buildDeviceChoice(out, pointer, 0, "tap_button_map", i18n.tr("Tap button mapping"), .{ i18n.tr("Left, right, middle"), i18n.tr("Left, middle, right"), i18n.tr("Left, right, none") }, .{ .lrm, .lmr, .lrn }, libinput.getTapButtonMap, libinput.setTapButtonMap),
        buildDeviceChoice(out, pointer, 1, "tap_drag_fingers", i18n.tr("Tap and drag fingers"), .{ i18n.tr("One finger"), i18n.tr("One or two fingers"), i18n.tr("One, two, or three fingers") }, .{ .single, .single_two, .single_two_three }, libinput.getTapDragFingers, libinput.setTapDragFingers),
    };
    layout.appendRow(&out.row_storage, &row_count, .{ .kind = .container, .direction = .column, .gap = 10, .children = &out.bool_rows });
    out.titlebar_scroll_row_children = .{
        fgLabel(i18n.tr("Scroll on titlebar to manage windows")),
        .{
            .name = "titlebar_scroll_window_actions",
            .kind = .{ .toggle = .{ .on = input.server.config.input.titlebar_scroll_window_actions, .owner = out, .on_change = &onTitlebarScrollChanged } },
        },
    };
    layout.appendRow(&out.row_storage, &row_count, row(&out.titlebar_scroll_row_children));

    const repeat = firstKeyboardRepeat(input);

    out.pan_speed_row_children = .{
        fgLabel(i18n.tr("Pan speed")),
        .{
            .name = "pan_speed",
            .kind = .{ .segmented = .{ .labels = &pan_speed_labels, .selected = indexOfNearest(&pan_speed_values, input.server.config.input.pan_speed), .owner = out, .on_change = &onPanSpeedChanged } },
            .width = .{ .fixed = pan_speed_segmented_width },
        },
    };
    const pan_speed_row = row(&out.pan_speed_row_children);
    layout.appendRow(&out.row_storage, &row_count, pan_speed_row);

    out.canvas_three_finger_pan_row_children = .{
        fgLabel(i18n.tr("Three-finger Canvas pan")),
        .{
            .name = "canvas_three_finger_pan",
            .kind = .{ .toggle = .{ .on = input.server.config.input.canvas_three_finger_pan, .owner = out, .on_change = &onCanvasThreeFingerPanChanged } },
        },
    };
    layout.appendRow(&out.row_storage, &row_count, row(&out.canvas_three_finger_pan_row_children));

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
        panel.card(out.row_storage[0..4]),
        panel.card(out.row_storage[4..6]),
        panel.card(out.row_storage[6..row_count]),
        .{ .kind = .container },
    };
    out.card_count = 3;
    // The Touchscreens card appears only while a touch device is connected.
    if (input.touch.devices.length() > 0) {
        const global_rows = row_count;
        buildTouch(out, &row_count);
        out.cards[2] = panel.card(out.row_storage[6..global_rows]);
        out.cards[3] = panel.card(out.row_storage[global_rows..row_count]);
        out.card_count = 4;
    }
    for (out.cards[0..out.card_count]) |*card| card.name = "input";
}

fn onTitlebarScrollChanged(owner: ?*anyopaque, _: usize, enabled: bool) void {
    const section: *Section = @ptrCast(@alignCast(owner orelse return));
    section.input.titlebar_wheel = .{};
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

fn applyRepeatInfo(section: *Section) void {
    const delay: i32 = @intFromFloat(section.delay_row_children[1].kind.stepper.value);
    const rate: i32 = @intFromFloat(section.rate_row_children[1].kind.stepper.value);
    var iterator = section.input.keyboards.iterator(.forward);
    while (iterator.next()) |keyboard| keyboard.device.toKeyboard().setRepeatInfo(rate, delay);
}

fn onRepeatDelayChanged(owner: ?*anyopaque, _: usize, value: f32) void {
    const section: *Section = @ptrCast(@alignCast(owner orelse return));
    applyRepeatInfo(section);
    persist(section, "key_repeat_delay", @intFromFloat(value));
}

fn onRepeatRateChanged(owner: ?*anyopaque, _: usize, value: f32) void {
    const section: *Section = @ptrCast(@alignCast(owner orelse return));
    applyRepeatInfo(section);
    persist(section, "key_repeat_rate", @intFromFloat(value));
}

fn persist(section: *Section, comptime key: []const u8, value: @FieldType(@import("config").loader.InputConfig, key)) void {
    const server = section.input.server;
    // Keep hotplug and panel rebuilds consistent with the live setting too.
    @field(server.config.input, key) = value;
    save_jobs.queue(server, config.setting_save.saveInput, .{ key, value }, .{}) catch |err| {
        std.log.warn("could not save input setting '{s}': {}", .{ key, err });
    };
}
