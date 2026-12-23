//! Stable widget storage. The two panels keep separate focus and text input.
const std = @import("std");
const ui = @import("ui");
const tr = @import("i18n").tr;
const app = @import("app.zig");
const App = app.App;
const menus = @import("menus.zig");
const a = std.heap.c_allocator;
pub const Widget = ui.layout.Widget;
pub const Rect = ui.cairo.Rect;
pub const Icon = ui.layout.IconId;
pub fn rect(widget: *const Widget) Rect {
    return .{ .x = widget.computed_x, .y = widget.computed_y, .w = widget.computed_width, .h = widget.computed_height };
}
pub fn box(x: f32, y: f32, w: f32, h: f32) Rect {
    return .{ .x = x, .y = y, .w = w, .h = h };
}

pub const Panel = struct {
    root: Widget = .{ .kind = .container },
    nodes: [24]Widget = undefined,
    count: usize = 0,
    dispatcher: ui.input.Dispatcher = .{},
    field: ?*Widget = null,
    list: ?*Widget = null,
    saved_field: ?ui.layout.TextInputData = null,
    saved_focus: ?usize = null,
    caret_visible: bool = true,

    pub fn deinit(self: *Panel) void {
        self.dispatcher.reset();
        if (self.field) |widget| a.free(widget.kind.text_input.value);
        self.* = .{};
    }
    pub fn begin(self: *Panel, owner: *App) void {
        const focused = if (self.dispatcher.focused) |widget| ui.input.focusableIndex(&self.root, widget, 0) else null;
        const data = if (self.field) |widget| widget.kind.text_input else null;
        self.dispatcher.reset();
        self.* = .{ .saved_field = data, .saved_focus = focused };
        ui.arrange.arrange(&self.root, 0, 0, @floatFromInt(owner.w), @floatFromInt(owner.h));
    }
    pub fn finish(self: *Panel) void {
        self.root.children = self.nodes[0..self.count];
        self.root.linkParents();
        if (self.saved_focus) |index| self.focus(ui.input.focusableAt(&self.root, index, 0));
        if (self.saved_field) |data| a.free(data.value);
        self.saved_field = null;
    }
    pub fn focus(self: *Panel, widget: ?*Widget) void {
        self.dispatcher.focus(&self.root, widget);
    }
    pub fn editing(self: *const Panel) bool {
        return self.field != null and self.dispatcher.focused == self.field;
    }
    pub fn add(self: *Panel, area: Rect, kind: ui.layout.WidgetKind) *Widget {
        const widget = &self.nodes[self.count];
        self.count += 1;
        widget.* = .{ .kind = kind };
        ui.arrange.arrange(widget, area.x, area.y, area.w, area.h);
        return widget;
    }
    pub fn fieldAt(self: *Panel, owner: *App, area: Rect, search: bool) void {
        const initial = if (search) "" else owner.draft.label();
        const data = self.saved_field orelse ui.layout.TextInputData{
            .owner = owner,
            .on_change = edited,
            .field = if (search) search_field else .{ .size = .md },
            .placeholder = if (search) searchPrompt() else tr("Label (optional)"),
            .value = a.dupe(u8, initial) catch &.{},
            .cursor_pos = initial.len,
        };
        self.saved_field = null;
        self.field = self.add(area, .{ .text_input = data });
        if (data.cursor_pos > data.value.len) self.field.?.kind.text_input.cursor_pos = data.value.len;
    }
    pub fn button(self: *Panel, owner: *App, area: Rect, id: app.Action, label: []const u8, icon: ?Icon, primary: bool) *Widget {
        return self.add(area, .{ .button = .{ .owner = owner, .id = @backingInt(id), .on_click = clicked, .label = label, .leading_icon = icon, .variant = if (primary) .primary else .secondary, .size = .md, .radius = ui.theme.global.field_radius } });
    }
    pub fn stepper(self: *Panel, owner: *App, area: Rect, index: usize, value: u8, max: u8) void {
        _ = self.add(area, .{ .stepper = .{ .owner = owner, .id = index, .on_change = stepped, .min = 0, .max = @floatFromInt(max), .step = 1, .value = @floatFromInt(value) } });
    }
};

const search_field: ui.widgets.field.Options = .{ .size = .md, .leading_icon = .search };

fn searchPrompt() []const u8 {
    return tr("Add a city, country, or time zone…");
}

/// Width the search field needs to show its whole prompt.
pub fn searchWidth(scale: f32) f32 {
    const tokens = ui.theme.global;
    const size = ui.widgets.field.metrics(search_field.size, tokens).font_size;
    const prompt = ui.measure.textNaturalAtScale(searchPrompt(), .sans, 400, size, scale);
    return @ceil(ui.widgets.field.naturalSize(search_field, tokens, prompt.w).w);
}

pub fn from(owner: ?*anyopaque) *App {
    return @ptrCast(@alignCast(owner.?));
}

fn clicked(owner: ?*anyopaque, id: usize) void {
    from(owner).action(@fromBackingInt(id));
}
fn edited(owner: ?*anyopaque, _: usize, value: []const u8) void {
    const self = from(owner);
    if (self.dialog_kind == .alarm) self.draft.setLabel(value) else if (value.len > 0) menus.search(self) else self.menu.close();
    self.invalidate();
}
fn stepped(owner: ?*anyopaque, index: usize, value: f32) void {
    const self = from(owner);
    if (self.dialog_kind == .alarm) {
        if (index == 0) self.draft.hour = @intFromFloat(value) else self.draft.minute = @intFromFloat(value);
        self.refresh();
    } else {
        self.duration[index] = @intFromFloat(value);
        for (self.panel.root.children) |*widget| {
            if (widget.kind == .button and widget.kind.button.id == @backingInt(app.Action.start))
                widget.kind.button.state = if (self.timerSeconds() > 0 and self.client.ready) .idle else .disabled;
        }
    }
    self.invalidate();
}
pub fn more(owner: ?*anyopaque, index: usize) void {
    menus.open(from(owner), index);
}
pub fn selectPage(owner: ?*anyopaque, id: usize) void {
    from(owner).navigate(@fromBackingInt(@as(u2, @intCast(id))));
}
pub fn changeChime(owner: ?*anyopaque, _: usize, on: bool) void {
    _ = from(owner).send(.{ .chime = on });
}
pub fn changeAlarm(owner: ?*anyopaque, index: usize, on: bool) void {
    const self = from(owner);
    var alarm = self.client.state.alarms[index];
    alarm.enabled = on;
    _ = self.send(.{ .save = alarm });
}
pub fn snooze(owner: ?*anyopaque, index: usize) void {
    const self = from(owner);
    _ = self.send(.{ .snooze = self.client.state.alarms[index].id });
}
pub fn dismiss(owner: ?*anyopaque, index: usize) void {
    const self = from(owner);
    _ = self.send(.{ .dismiss = self.client.state.alarms[index].id });
}
