//! Interim native Settings host. The production Settings presentation and
//! sound section remain the source of widgets and actions. Only the pages
//! with native service adapters are exposed; this is not yet a managed
//! Settings toplevel.
const std = @import("std");
const ui = @import("ui");
const c = @import("c_gfx");
const i18n = @import("i18n");
const view = @import("../control_center/presentation.zig");
const sound_section = @import("../control_center/sections/sound.zig");
const pointer_pref = @import("../native_pointer_preference.zig");
const Input = @import("config").loader.InputConfig;
const audio = @import("../audio/native_service.zig");
const snapshots = @import("../volume_snapshot.zig");
const Box = @import("native.zig").Box;
const Widget = ui.layout.Widget;
const Inspection = ui.client_inspection;
const a = std.heap.c_allocator;
const Settings = @This();

pub const Page = enum { general, audio, input };
const Choice = enum { general, audio, input, close };
pub const BrightnessState = struct {
    level: ?f32 = null,
    failed: bool = true,
};
pub const BrightnessPort = struct {
    context: *anyopaque,
    read: *const fn (*anyopaque) BrightnessState,
    query: *const fn (*anyopaque) void,
    set: *const fn (*anyopaque, f32) void,
};

pub const PointerState = struct {
    values: pointer_pref.Snapshot = pointer_pref.Snapshot.fromInput(.{}),
    available: bool = false,
    pending: bool = false,
    applying: bool = false,
    failed: bool = false,
};
pub const PointerPort = struct {
    context: *anyopaque,
    read: *const fn (*anyopaque) PointerState,
    set: *const fn (*anyopaque, pointer_pref.Change) void,
};
const BoolSetting = enum { natural_scroll, left_handed, tap_to_click, tap_drag, disable_while_typing_touchpad, click_lock, strict_disable_while_typing };
const bool_names = [_][]const u8{ "natural_scroll", "left_handed", "tap_to_click", "tap_drag", "disable_while_typing_touchpad", "click_lock", "strict_disable_while_typing" };
const map_names = [_][]const u8{ "tap_map_default", "tap_map_lrm", "tap_map_lmr", "tap_map_lrn" };
const drag_names = [_][]const u8{ "tap_drag_default", "tap_drag_single", "tap_drag_single_two", "tap_drag_single_two_three" };

const width: f32 = 840;
const height: f32 = 540;
const Tree = struct {
    root: Widget = undefined,
    root_children: [2]Widget = undefined,
    header: [2]Widget = undefined,
    body: [2]Widget = undefined,
    nav: [3]Widget = undefined,
    content: [3]Widget = undefined,
    general_volume: [2]Widget = undefined,
    brightness_children: [2]Widget = undefined,
    brightness_row: [3]Widget = undefined,
    brightness_percent: [8]u8 = undefined,
    input_card: [13]Widget = undefined,
    input_speed_rows: [2][2]Widget = undefined,
    input_speed_controls: [2][2]Widget = undefined,
    input_speed_values: [2][16]u8 = undefined,
    input_bool_rows: [7][2]Widget = undefined,
    input_choices: [2][3]Widget = undefined,
    input_drag_card: [1]Widget = undefined,
    input_choice_buttons: [2][2][2]Widget = undefined,
    audio_card: [1]Widget = undefined,
    sound: sound_section.Section = .{ .guard_targets = true },
};

open: bool = false,
service: ?*audio = null,
brightness: ?BrightnessPort = null,
pointer_port: ?PointerPort = null,
tree: ?*Tree = null,
page: Page = .general,
pending: ?Choice = null,
audio_generation: ?u32 = null,
brightness_state: BrightnessState = .{},
brightness_refresh: bool = false,
pointer_state: PointerState = .{},
pointer_refresh: bool = false,
pointer_change: ?pointer_pref.Change = null,
box: Box = .{},
factor: f32 = 1,
pointer: ?[2]f32 = null,
pointer_down: bool = false,
dispatcher: ui.input.Dispatcher = .{},
layout_dirty: bool = true,

pub fn show(self: *Settings, page: Page) void {
    self.dismiss();
    const tree = a.create(Tree) catch return;
    tree.* = .{};
    self.tree = tree;
    self.open = true;
    self.page = page;
    if (page == .general) self.queryBrightness();
    self.rebuild(false, false);
}

pub fn dismiss(self: *Settings) void {
    self.dispatcher.reset();
    if (self.tree) |tree| a.destroy(tree);
    self.tree = null;
    self.open = false;
    self.pending = null;
    self.pointer = null;
    self.pointer_down = false;
    self.box = .{};
    self.brightness_refresh = false;
    self.pointer_refresh = false;
    self.pointer_change = null;
}

fn queryBrightness(self: *Settings) void {
    if (self.brightness) |port| port.query(port.context);
}

fn brightnessState(self: *const Settings) BrightnessState {
    return if (self.brightness) |port| port.read(port.context) else .{};
}

fn brightnessChanged(ctx: ?*anyopaque, _: usize, level: f32) void {
    const self: *Settings = @ptrCast(@alignCast(ctx orelse return));
    if (!self.open or self.page != .general or !std.math.isFinite(level)) return;
    if (self.brightnessState().level == null) {
        self.brightness_refresh = true;
        return;
    }
    const port = self.brightness orelse return;
    const tree = self.tree orelse return;
    const value = std.math.clamp(level, 0.01, 1);
    port.set(port.context, value);
    self.brightness_refresh = true;
    tree.brightness_row[2].kind.text.content = std.fmt.bufPrint(&tree.brightness_percent, "{d}%", .{@as(i32, @intFromFloat(@round(value * 100)))}) catch "";
    tree.brightness_row[2].markDirty();
}

fn choose(ctx: ?*anyopaque, id: usize) void {
    const self: *Settings = @ptrCast(@alignCast(ctx orelse return));
    if (!self.open or id >= 4) return;
    self.pending = @fromBackingInt(@intCast(id));
}

fn apply(self: *Settings) void {
    if (!self.pointer_down) if (self.pointer_change) |change| {
        self.pointer_change = null;
        self.pointer_refresh = true;
        const state = self.pointerState();
        if (self.open and self.page == .input and state.available and !state.pending and change.valid())
            if (self.pointer_port) |port| port.set(port.context, change);
    };
    const choice = self.pending orelse return;
    self.pending = null;
    if (choice == .close) return self.dismiss();
    const page: Page = switch (choice) {
        .general => .general,
        .audio => .audio,
        .input => .input,
        .close => unreachable,
    };
    if (self.page == page) return;
    self.page = page;
    if (page == .general) self.queryBrightness();
    self.rebuild(false, false);
}

fn pointerState(self: *const Settings) PointerState {
    return if (self.pointer_port) |port| port.read(port.context) else .{};
}

fn stagePointerChange(self: *Settings, change: pointer_pref.Change) void {
    if (!self.open or self.page != .input) return;
    const state = self.pointerState();
    if (!state.available or state.pending or !change.valid()) {
        self.pointer_change = null;
        self.pointer_refresh = true;
        return;
    }
    self.pointer_change = change;
}

fn speedChanged(ctx: ?*anyopaque, id: usize, value: f32) void {
    const self: *Settings = @ptrCast(@alignCast(ctx orelse return));
    if (id >= 2) return;
    self.stagePointerChange(if (id == 0) .{ .pointer_speed = value } else .{ .pointer_speed_touchpad = value });
    if (self.pointer_change == null) return;
    const tree = self.tree orelse return;
    tree.input_speed_controls[id][1].kind.text.content = std.fmt.bufPrint(&tree.input_speed_values[id], "{d:.2}", .{value}) catch "";
    tree.input_speed_controls[id][1].markDirty();
}

fn boolChanged(ctx: ?*anyopaque, id: usize, value: bool) void {
    const self: *Settings = @ptrCast(@alignCast(ctx orelse return));
    if (id >= bool_names.len) return;
    const change: pointer_pref.Change = switch (@as(BoolSetting, @fromBackingInt(@intCast(id)))) {
        inline else => |tag| @unionInit(pointer_pref.Change, @tagName(tag), value),
    };
    self.stagePointerChange(change);
}

fn choiceChanged(ctx: ?*anyopaque, id: usize) void {
    const self: *Settings = @ptrCast(@alignCast(ctx orelse return));
    if (id >= 8) return;
    self.stagePointerChange(if (id < 4)
        .{ .tap_button_map = @as(Input.TapButtonMap, @fromBackingInt(@intCast(id))) }
    else
        .{ .tap_drag_fingers = @as(Input.TapDragFingers, @fromBackingInt(@intCast(id - 4))) });
}

fn buildInput(self: *Settings, tree: *Tree) Widget {
    const state = self.pointer_state;
    const v = state.values;
    tree.input_card[0] = view.sectionTitle(i18n.tr("Pointer defaults"));
    // These are persisted defaults, not an assertion of device capability or
    // the effective value of a device with its own override.
    var description = view.settingLabel(i18n.tr("Apply to supported devices without custom settings."));
    description.kind.text.color = view.palette().dim;
    tree.input_card[1] = description;
    const usable = state.available and !state.pending;
    const status = if (!state.available) i18n.tr("This setting is unavailable on this device or in the current mode.") else if (state.pending) i18n.tr("Saving…") else if (state.failed) i18n.tr("Could not save. Check the configuration file and try again.") else if (state.applying) i18n.tr("Applying pointer settings…") else "";
    tree.input_card[2] = view.settingLabel(status);
    if (!state.available) return view.card(tree.input_card[0..3]);
    const speeds = [_]f32{ v.pointer_speed, v.pointer_speed_touchpad };
    const speed_labels = [_][]const u8{ i18n.tr("Mouse pointer speed"), i18n.tr("Touchpad pointer speed") };
    const speed_names = [_][]const u8{ "pointer_speed", "pointer_speed_touchpad" };
    for (speeds, 0..) |speed, i| {
        tree.input_card[3 + i] = view.sliderRow(&tree.input_speed_rows[i], &tree.input_speed_controls[i], speed_labels[i], .{
            .name = speed_names[i],
            .kind = .{ .slider = .{ .value = speed, .min = -1, .max = 1, .step = 0.05, .disabled = !usable, .owner = self, .id = i, .on_change = speedChanged } },
        }, std.fmt.bufPrint(&tree.input_speed_values[i], "{d:.2}", .{speed}) catch "");
    }
    const bool_labels = [_][]const u8{ i18n.tr("Natural scroll"), i18n.tr("Left-handed mode"), i18n.tr("Tap to click"), i18n.tr("Tap and drag"), i18n.tr("Disable while typing"), i18n.tr("Click Lock"), i18n.tr("Strict disable while typing") };
    inline for (bool_names, 0..) |name, i| {
        tree.input_bool_rows[i] = .{ view.settingLabel(bool_labels[i]), .{
            .name = name,
            .kind = .{ .toggle = .{ .on = @field(v, name), .disabled = !usable, .owner = self, .id = i, .on_change = boolChanged } },
        } };
        tree.input_card[5 + i] = view.settingRow(&tree.input_bool_rows[i]);
    }
    const choices = [2][4][]const u8{
        .{ i18n.tr("Default"), i18n.tr("Left, right, middle"), i18n.tr("Left, middle, right"), i18n.tr("Left, right, none") },
        .{ i18n.tr("Default"), i18n.tr("1 finger"), i18n.tr("1 or 2 fingers"), i18n.tr("1, 2, or 3 fingers") },
    };
    const titles = [_][]const u8{ i18n.tr("Tap button mapping"), i18n.tr("Tap and drag fingers") };
    const selected = [_]usize{ @backingInt(v.tap_button_map), @backingInt(v.tap_drag_fingers) };
    for (choices, 0..) |labels, group| {
        tree.input_choices[group][0] = view.settingLabel(titles[group]);
        for (labels, 0..) |label, i| {
            tree.input_choice_buttons[group][i / 2][i % 2] = .{
                .name = if (group == 0) map_names[i] else drag_names[i],
                .kind = .{ .button = .{ .label = label, .selected = i == selected[group], .state = if (usable) .idle else .disabled, .owner = self, .id = group * 4 + i, .on_click = choiceChanged } },
                .width = .{ .flex = 1 },
                .height = .{ .fixed = view.metrics.control_height },
            };
        }
        for (0..2) |row| tree.input_choices[group][1 + row] = .{
            .kind = .container,
            .direction = .row,
            .gap = view.metrics.row_gap,
            .width = .{ .percent = 1 },
            .children = &tree.input_choice_buttons[group][row],
        };
    }
    tree.input_card[12] = .{ .kind = .container, .direction = .column, .gap = view.metrics.row_gap, .children = &tree.input_choices[0] };
    tree.input_drag_card[0] = .{ .kind = .container, .direction = .column, .gap = view.metrics.row_gap, .children = &tree.input_choices[1] };
    return view.card(&tree.input_card);
}

fn find(widget: *Widget, name: []const u8) ?*Widget {
    if (widget.name) |id| if (std.mem.eql(u8, id, name)) return widget;
    for (widget.children) |*child| if (find(child, name)) |match| return match;
    return null;
}

fn rebuild(self: *Settings, preserve_scroll: bool, preserve_focus: bool) void {
    const tree = self.tree orelse return;
    const offset = if (preserve_scroll) tree.body[1].kind.scroll_container.scroll_offset else 0;
    var focus_buffer: [128]u8 = undefined;
    const focus = if (preserve_focus) blk: {
        const focused = self.dispatcher.focused orelse break :blk "";
        const name = focused.name orelse break :blk "";
        if (name.len > focus_buffer.len) break :blk "";
        @memcpy(focus_buffer[0..name.len], name);
        break :blk focus_buffer[0..name.len];
    } else "";
    self.dispatcher.reset();
    tree.sound.service = self.service;
    sound_section.build(&tree.sound, if (self.service) |svc| svc.manager else null);
    self.audio_generation = if (self.service) |svc| svc.snapshot.generation else null;
    self.brightness_state = self.brightnessState();
    self.brightness_refresh = false;
    self.pointer_state = self.pointerState();
    self.pointer_refresh = false;
    self.pointer_change = null;
    const page_ids = [_]view.Page{ .general, .audio, .input };
    for (page_ids, 0..) |page, i| {
        const id = @backingInt(page);
        tree.nav[i] = .{
            .name = view.page_names[id],
            .kind = .{ .button = .{ .label = view.pageLabel(id), .leading_icon = view.page_icons[id], .alignment = .left, .selected = @backingInt(self.page) == i, .owner = self, .id = i, .on_click = choose } },
            .width = .{ .percent = 1 },
            .height = .{ .fixed = view.metrics.sidebar_row },
        };
    }
    tree.header = .{
        view.pageTitle(i18n.tr("Settings")),
        .{ .name = "close", .kind = .{ .button = .{ .label = i18n.tr("Close"), .leading_icon = .close, .owner = self, .id = @backingInt(Choice.close), .on_click = choose } }, .height = .{ .fixed = view.metrics.control_height } },
    };
    tree.header[0].width = .{ .flex = 1 };
    tree.content[0] = view.pageTitle(view.pageLabel(@backingInt(page_ids[@backingInt(self.page)])));
    var count: usize = 2;
    switch (self.page) {
        .general => {
            tree.general_volume = .{
                view.sectionTitle(i18n.tr("Master volume")),
                if (tree.sound.available and snapshots.defaultDevice(tree.sound.displayed.outputs()) != null) tree.sound.body_children[1] else view.label(i18n.tr("Audio unavailable"), 13, true),
            };
            tree.content[1] = view.card(&tree.general_volume);
            tree.content[2] = view.brightnessCard(&tree.brightness_children, &tree.brightness_row, &tree.brightness_percent, self.brightness_state.level, self.brightness_state.failed, self, brightnessChanged);
            count = 3;
        },
        .input => {
            tree.content[1] = self.buildInput(tree);
            if (self.pointer_state.available) {
                tree.content[2] = view.card(&tree.input_drag_card);
                count = 3;
            }
        },
        .audio => {
            tree.audio_card[0] = tree.sound.root;
            view.restyle(&tree.audio_card[0]);
            tree.content[1] = view.card(&tree.audio_card);
        },
    }
    tree.body = .{
        .{ .kind = .{ .rect = .{ .color = ui.theme.global.app_item, .radius = ui.theme.global.settings_card_radius } }, .direction = .column, .gap = view.metrics.sidebar_gap, .padding = ui.layout.Edges.all(view.metrics.sidebar_padding), .width = .{ .fixed = 200 }, .height = .{ .percent = 1 }, .children = &tree.nav },
        .{ .name = "settings_content", .kind = .{ .scroll_container = .{ .scroll_offset = offset } }, .direction = .column, .@"align" = .stretch, .width = .{ .flex = 1 }, .height = .{ .percent = 1 }, .padding = ui.layout.Edges.all(view.metrics.content_padding), .gap = view.metrics.card_gap, .children = tree.content[0..count] },
    };
    tree.body[1].padding.right += ui.widgets.scrollbar.gutter(ui.theme.global.scrollbar_width);
    tree.root_children = .{
        .{ .kind = .container, .direction = .row, .@"align" = .center, .gap = 12, .width = .{ .percent = 1 }, .height = .{ .fixed = 40 }, .children = &tree.header },
        .{ .kind = .container, .direction = .row, .gap = 12, .width = .{ .percent = 1 }, .height = .{ .flex = 1 }, .children = &tree.body },
    };
    tree.root = .{ .kind = .{ .rect = .{ .color = view.bodyColor(), .radius = view.palette().radius } }, .direction = .column, .padding = ui.layout.Edges.all(12), .gap = 12, .width = .{ .fixed = width }, .height = .{ .fixed = height }, .children = &tree.root_children };
    tree.root.linkParents();
    if (focus.len != 0) if (find(&tree.root, focus)) |target| {
        if (ui.input.isTabFocusable(target)) self.dispatcher.focus(&tree.root, target);
    };
    self.layout_dirty = true;
}

pub fn tick(self: *Settings, delay: *c_int) bool {
    const tree = self.tree orelse return false;
    var changed = false;
    const generation = if (self.service) |svc| svc.snapshot.generation else null;
    if (!self.pointer_down and (self.brightness_refresh or tree.sound.refresh_requested or generation != self.audio_generation or
        (self.page == .general and !std.meta.eql(self.brightness_state, self.brightnessState())) or
        (self.page == .input and (self.pointer_refresh or !std.meta.eql(self.pointer_state, self.pointerState())))))
    {
        const preserve = if (self.service) |svc| tree.sound.displayed.sameTargets(&svc.snapshot) else true;
        self.rebuild(true, preserve);
        changed = true;
    }
    const feedback = ui.widgets.scroll_container.stepBars(&tree.root, ui.anim.nowMs());
    if (feedback.pending()) {
        delay.* = if (delay.* <= 0) 16 else @min(delay.*, 16);
        changed = true;
    }
    return changed;
}

pub fn layout(self: *Settings, work: Box) void {
    const tree = self.tree orelse return;
    if (work.width <= 0 or work.height <= 0) return self.dismiss();
    const prior = self.factor;
    self.factor = @min(1, @min(@as(f32, @floatFromInt(@max(1, work.width - 24))) / width, @as(f32, @floatFromInt(@max(1, work.height - 24))) / height));
    const w: i32 = @max(1, @as(i32, @intFromFloat(@round(width * self.factor))));
    const h: i32 = @max(1, @as(i32, @intFromFloat(@round(height * self.factor))));
    const next = Box{ .x = work.x + @divTrunc(work.width - w, 2), .y = work.y + @divTrunc(work.height - h, 2), .width = w, .height = h };
    if (!std.meta.eql(next, self.box) or self.factor != prior) {
        self.dispatcher.reset();
        self.pointer = null;
        self.pointer_down = false;
        if (self.pointer_change != null) {
            self.pointer_change = null;
            self.pointer_refresh = true;
        }
        self.layout_dirty = true;
    }
    self.box = next;
    if (self.layout_dirty) {
        ui.measure.measureAtScale(&tree.root, width, height, self.factor);
        ui.arrange.arrange(&tree.root, 0, 0, width, height);
        self.layout_dirty = false;
    }
}

pub fn motion(self: *Settings, x: f64, y: f64, inside: bool) bool {
    const tree = self.tree orelse return false;
    const revision = ui.layout.paint_revision;
    const p = [2]f32{ @as(f32, @floatCast(x - @as(f64, @floatFromInt(self.box.x)))) / self.factor, @as(f32, @floatCast(y - @as(f64, @floatFromInt(self.box.y)))) / self.factor };
    self.pointer = if (inside and self.box.contains(x, y)) p else null;
    if (self.pointer != null or (inside and self.pointer_down)) self.dispatcher.pointerMotion(&tree.root, p[0], p[1]) else self.dispatcher.pointerLeave(&tree.root);
    // A stationary held button is not new damage. Focus synchronization
    // replays the same pointer position after painting; only report changes.
    return revision != ui.layout.paint_revision;
}

pub fn button(self: *Settings, down: bool) void {
    const tree = self.tree orelse return;
    if (down) {
        const p = self.pointer orelse return self.dismiss();
        if (self.pointer_down) return;
        self.pointer_down = true;
        self.dispatcher.pointerButtonDown(&tree.root, p[0], p[1]);
        if (self.dispatcher.slider_drag) |slider| self.dispatcher.setFocused(slider);
        return;
    }
    if (!self.pointer_down) return;
    const p = self.pointer orelse [2]f32{ -1, -1 };
    self.dispatcher.pointerButtonUp(&tree.root, p[0], p[1]);
    self.pointer_down = false;
    self.apply();
}

fn setLevel(target: *Widget, value: f32) void {
    const slider = &target.kind.slider;
    if (slider.disabled) return;
    const level = std.math.clamp(value, slider.min, slider.max);
    if (level == slider.value) return;
    slider.value = level;
    slider.on_change(slider.owner, slider.id, level);
    target.markDirty();
}

pub fn key(self: *Settings, sym: u32, shift: bool) void {
    const tree = self.tree orelse return;
    if (sym == c.XKB_KEY_Escape) return self.dismiss();
    if (self.pointer_down) return;
    if (sym == c.XKB_KEY_Tab or sym == c.XKB_KEY_ISO_Left_Tab) {
        _ = self.dispatcher.focusNext(&tree.root, shift or sym == c.XKB_KEY_ISO_Left_Tab);
        return;
    }
    const target = self.dispatcher.focused orelse return;
    const activate = sym == c.XKB_KEY_Return or sym == c.XKB_KEY_KP_Enter or sym == c.XKB_KEY_space;
    switch (target.kind) {
        .button => if (activate) ui.widgets.button.press(target),
        .row => |row| if (activate and row.state != .disabled) {
            if (row.on_click) |callback| callback(row.owner, row.id);
        },
        .toggle => if (activate) ui.widgets.toggle.toggle(target),
        .slider => |slider| setLevel(target, switch (sym) {
            c.XKB_KEY_Left, c.XKB_KEY_Down => slider.value - slider.step,
            c.XKB_KEY_Right, c.XKB_KEY_Up => slider.value + slider.step,
            c.XKB_KEY_Home => slider.min,
            c.XKB_KEY_End => slider.max,
            else => return,
        }),
        else => {},
    }
    self.apply();
}

pub fn scroll(self: *Settings, amount: f32) bool {
    const tree = self.tree orelse return false;
    const p = self.pointer orelse return false;
    if (amount == 0 or self.pointer_down) return false;
    const revision = ui.layout.paint_revision;
    _ = self.dispatcher.scrollWheel(&tree.root, p[0], p[1], amount, null);
    return revision != ui.layout.paint_revision;
}

pub fn paint(self: *Settings, ptr: [*c]u32) bool {
    const tree = self.tree orelse return false;
    if (self.box.width <= 0 or self.box.height <= 0) return false;
    const pixels = ptr[0..@intCast(self.box.width * self.box.height)];
    @memset(pixels, 0);
    var renderer = ui.paint.Renderer.init(pixels, self.box.width, self.box.height, self.factor);
    renderer.palette = view.palette();
    const previous = ui.input.active_dispatcher;
    ui.input.active_dispatcher = &self.dispatcher;
    defer ui.input.active_dispatcher = previous;
    ui.paint.paintTree(&tree.root, &renderer);
    return true;
}

fn appendRows(self: *const Settings, widget: *const Widget, mem: std.mem.Allocator, rows: *std.ArrayList(Inspection.MenuRow), clip: [4]f32) !void {
    const bounds = if (widget.kind == .scroll_container) [4]f32{
        @max(clip[0], widget.computed_x),                         @max(clip[1], widget.computed_y),
        @min(clip[2], widget.computed_x + widget.computed_width), @min(clip[3], widget.computed_y + widget.computed_height),
    } else clip;
    const interactive = switch (widget.kind) {
        .button, .row, .slider, .toggle => true,
        else => false,
    };
    if (interactive) if (widget.name) |name| {
        const x = @max(bounds[0], widget.computed_x);
        const y = @max(bounds[1], widget.computed_y);
        const right = @min(bounds[2], widget.computed_x + widget.computed_width);
        const bottom = @min(bounds[3], widget.computed_y + widget.computed_height);
        if (right > x and bottom > y) try rows.append(mem, .{
            .id = try std.fmt.allocPrint(mem, "settings/{s}", .{name}),
            .enabled = ui.input.isTabFocusable(widget),
            .rect = .{ .x = @as(f64, @floatFromInt(self.box.x)) + x * self.factor, .y = @as(f64, @floatFromInt(self.box.y)) + y * self.factor, .w = (right - x) * self.factor, .h = (bottom - y) * self.factor },
        });
    };
    for (widget.children) |*child| try self.appendRows(child, mem, rows, bounds);
}

pub fn snapshot(self: *const Settings, mem: std.mem.Allocator) ?Inspection.MenuState {
    const tree = self.tree orelse return null;
    var rows: std.ArrayList(Inspection.MenuRow) = .empty;
    self.appendRows(&tree.root, mem, &rows, .{ 0, 0, width, height }) catch return null;
    return .{ .kind = "settings", .rows = rows.items };
}

test "native settings paints real brightness, navigates and retires controls when authorization changes" {
    const Fake = struct {
        state: BrightnessState = .{ .level = 0.5, .failed = false },
        queries: usize = 0,
        writes: usize = 0,
        value: f32 = 0,
        fn read(ctx: *anyopaque) BrightnessState {
            const fake: *@This() = @ptrCast(@alignCast(ctx));
            return fake.state;
        }
        fn query(ctx: *anyopaque) void {
            const fake: *@This() = @ptrCast(@alignCast(ctx));
            fake.queries += 1;
        }
        fn set(ctx: *anyopaque, value: f32) void {
            const fake: *@This() = @ptrCast(@alignCast(ctx));
            fake.writes += 1;
            fake.value = value;
        }
    };
    var fake: Fake = .{};
    var shell: Settings = .{ .brightness = .{ .context = &fake, .read = Fake.read, .query = Fake.query, .set = Fake.set } };
    defer shell.dismiss();
    shell.show(.general);
    try std.testing.expectEqual(@as(usize, 1), fake.queries);
    shell.layout(.{ .width = 960, .height = 700 });
    const pixels = try std.testing.allocator.alloc(u32, @intCast(shell.box.width * shell.box.height));
    defer std.testing.allocator.free(pixels);
    try std.testing.expect(shell.paint(pixels.ptr));
    const slider = find(&shell.tree.?.root, "brightness").?;
    shell.dispatcher.focus(&shell.tree.?.root, slider);
    shell.key(c.XKB_KEY_End, false);
    try std.testing.expectEqual(@as(usize, 1), fake.writes);
    try std.testing.expectEqual(@as(f32, 1), fake.value);
    fake.state = .{};
    shell.key(c.XKB_KEY_Home, false);
    try std.testing.expectEqual(@as(usize, 1), fake.writes);
    var delay: c_int = 0;
    try std.testing.expect(shell.tick(&delay));
    shell.layout(.{ .width = 960, .height = 700 });
    try std.testing.expect(find(&shell.tree.?.root, "brightness") == null);
    const audio_button = find(&shell.tree.?.root, "audio").?;
    const x = @as(f64, @floatFromInt(shell.box.x)) + (audio_button.computed_x + audio_button.computed_width / 2) * shell.factor;
    const y = @as(f64, @floatFromInt(shell.box.y)) + (audio_button.computed_y + audio_button.computed_height / 2) * shell.factor;
    _ = shell.motion(x, y, true);
    shell.button(true);
    // A repaint re-picks this same held position. It must not keep
    // requesting paints until the event loop can deliver the release.
    _ = shell.motion(x, y, true);
    try std.testing.expect(!shell.motion(x, y, true));
    try std.testing.expectEqual(Page.general, shell.page);
    shell.button(false);
    try std.testing.expectEqual(Page.audio, shell.page);
    try std.testing.expect(!shell.tree.?.sound.available);
    shell.key(c.XKB_KEY_Escape, false);
    try std.testing.expect(!shell.open and shell.tree == null);
}

test "native settings input defaults stage pointer drag, await readback and reject unavailable controls" {
    const Fake = struct {
        state: PointerState = .{ .available = true },
        writes: usize = 0,
        last: ?pointer_pref.Change = null,
        fn read(ctx: *anyopaque) PointerState {
            const fake: *@This() = @ptrCast(@alignCast(ctx));
            return fake.state;
        }
        fn set(ctx: *anyopaque, change: pointer_pref.Change) void {
            const fake: *@This() = @ptrCast(@alignCast(ctx));
            fake.writes += 1;
            fake.last = change;
            fake.state.pending = true;
        }
        fn complete(fake: *@This(), success: bool) void {
            fake.state.pending = false;
            fake.state.failed = !success;
            if (success) fake.state.values = fake.state.values.changed(fake.last.?);
        }
    };
    var fake: Fake = .{};
    var shell: Settings = .{ .pointer_port = .{ .context = &fake, .read = Fake.read, .set = Fake.set } };
    defer shell.dismiss();
    shell.show(.general);
    shell.layout(.{ .width = 960, .height = 700 });
    shell.dispatcher.focus(&shell.tree.?.root, find(&shell.tree.?.root, "input").?);
    shell.key(c.XKB_KEY_Return, false);
    try std.testing.expectEqual(Page.input, shell.page);
    shell.layout(.{ .width = 960, .height = 700 });
    var delay: c_int = 0;
    const pixels = try std.testing.allocator.alloc(u32, @intCast(shell.box.width * shell.box.height));
    defer std.testing.allocator.free(pixels);
    try std.testing.expect(shell.paint(pixels.ptr));
    const slider = find(&shell.tree.?.root, "pointer_speed").?;
    const x = @as(f64, @floatFromInt(shell.box.x)) + slider.computed_x * shell.factor;
    const y = @as(f64, @floatFromInt(shell.box.y)) + (slider.computed_y + slider.computed_height / 2) * shell.factor;
    _ = shell.motion(x + slider.computed_width * shell.factor * 0.35, y, true);
    shell.button(true);
    _ = shell.motion(x + slider.computed_width * shell.factor * 0.65, y, true);
    _ = shell.motion(x + slider.computed_width * shell.factor * 0.85, y, true);
    try std.testing.expect(!shell.motion(x + slider.computed_width * shell.factor * 0.85, y, true));
    try std.testing.expectEqual(@as(usize, 0), fake.writes);
    shell.button(false);
    try std.testing.expectEqual(@as(usize, 1), fake.writes);
    try std.testing.expect(fake.last.? == .pointer_speed);
    try std.testing.expect(fake.last.?.pointer_speed > 0);
    try std.testing.expect(shell.tick(&delay));
    shell.layout(.{ .width = 960, .height = 700 });
    try std.testing.expect(find(&shell.tree.?.root, "pointer_speed").?.kind.slider.disabled);
    try std.testing.expectEqual(fake.state.values.pointer_speed, find(&shell.tree.?.root, "pointer_speed").?.kind.slider.value);
    fake.complete(true);
    try std.testing.expect(shell.tick(&delay));
    shell.layout(.{ .width = 960, .height = 700 });
    try std.testing.expectEqual(fake.last.?.pointer_speed, find(&shell.tree.?.root, "pointer_speed").?.kind.slider.value);
    const toggle = find(&shell.tree.?.root, "tap_drag").?;
    const was = toggle.kind.toggle.on;
    shell.dispatcher.focus(&shell.tree.?.root, toggle);
    shell.key(c.XKB_KEY_space, false);
    try std.testing.expectEqual(@as(usize, 2), fake.writes);
    try std.testing.expectEqual(!was, fake.last.?.tap_drag);
    fake.complete(false);
    try std.testing.expect(shell.tick(&delay));
    try std.testing.expectEqual(was, find(&shell.tree.?.root, "tap_drag").?.kind.toggle.on);
    shell.layout(.{ .width = 640, .height = 420 });
    try std.testing.expect(shell.factor < 1);
    shell.dispatcher.focus(&shell.tree.?.root, find(&shell.tree.?.root, "tap_map_lrn").?);
    shell.key(c.XKB_KEY_Return, false);
    try std.testing.expectEqual(Input.TapButtonMap.lrn, fake.last.?.tap_button_map);
    fake.complete(true);
    _ = shell.tick(&delay);
    shell.layout(.{ .width = 640, .height = 420 });
    try std.testing.expect(find(&shell.tree.?.root, "tap_map_lrn").?.kind.button.selected);
    const strict = find(&shell.tree.?.root, "strict_disable_while_typing").?;
    try std.testing.expect(!strict.kind.toggle.on);
    shell.dispatcher.focus(&shell.tree.?.root, strict);
    shell.key(c.XKB_KEY_space, false);
    try std.testing.expectEqual(@as(usize, 4), fake.writes);
    try std.testing.expect(fake.last.?.strict_disable_while_typing);
    fake.complete(true);
    try std.testing.expect(shell.tick(&delay));
    shell.layout(.{ .width = 640, .height = 420 });
    try std.testing.expect(find(&shell.tree.?.root, "strict_disable_while_typing").?.kind.toggle.on);
    fake.state.available = false;
    // The live state rejects callbacks even before the next layout pass.
    boolChanged(&shell, @backingInt(BoolSetting.click_lock), true);
    shell.apply();
    try std.testing.expectEqual(@as(usize, 4), fake.writes);
    try std.testing.expect(shell.tick(&delay));
    try std.testing.expect(find(&shell.tree.?.root, "pointer_speed") == null);
}
