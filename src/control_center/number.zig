//! Editable slider readouts using the native text field and slider constraints.

const std = @import("std");
const ui = @import("ui");
const i18n = @import("i18n");
const panel = @import("panel.zig");
const gpa = @import("../main.zig").gpa;
const Widget = ui.layout.Widget;

pub const Editor = struct {
    value: ?[]u8 = null,
    field: *Widget = undefined,
    slider: *Widget = undefined,
    unit: []const u8 = "",
    dirty: bool = false,

    pub fn bind(editor: *Editor, controls: *[2]Widget, name: []const u8, unit: []const u8) void {
        editor.slider = &controls[0];
        editor.field = &controls[1];
        editor.unit = unit;
        if (!editor.dirty) editor.resetValue();
        const value = editor.value orelse return;
        editor.field.* = .{
            .name = name,
            .kind = .{ .text_input = .{
                .field = .{ .horizontal_padding = 5 },
                .placeholder = i18n.tr("Enter a value"),
                .value = value,
                .cursor_pos = value.len,
                .owner = editor,
                .on_change = changed,
            } },
            .width = .{ .fixed = panel.metrics.slider_value_width },
            .height = .{ .fixed = panel.metrics.control_height },
        };
    }

    pub fn update(editor: *Editor) void {
        if (editor.value == null or editor.field.kind != .text_input) return;
        editor.resetValue();
        const field = &editor.field.kind.text_input;
        field.value = editor.value.?;
        field.cursor_pos = field.value.len;
        field.selection_anchor = null;
        editor.field.markPaintDirty();
    }

    fn resetValue(editor: *Editor) void {
        const next = std.fmt.allocPrint(gpa, "{d}{s}", .{ @as(i32, @intFromFloat(@round(editor.slider.kind.slider.value))), editor.unit }) catch return;
        if (editor.value) |previous| gpa.free(previous);
        editor.value = next;
        editor.dirty = false;
    }

    pub fn deinit(editor: *Editor) void {
        if (editor.value) |previous| gpa.free(previous);
        editor.* = .{};
    }
};

pub fn focused(widget: ?*Widget) ?*Editor {
    const field = widget orelse return null;
    if (field.kind != .text_input or field.kind.text_input.on_change != changed) return null;
    return @ptrCast(@alignCast(field.kind.text_input.owner));
}

pub fn key(editor: *Editor, pressed: ui.input.Key) bool {
    switch (pressed) {
        .enter => {
            const raw = std.mem.trim(u8, editor.field.kind.text_input.value, " \t");
            const number = if (std.mem.endsWith(u8, raw, editor.unit)) raw[0 .. raw.len - editor.unit.len] else raw;
            const value = std.fmt.parseFloat(f32, std.mem.trimEnd(u8, number, " \t")) catch {
                _ = ui.input.current.keyEvent(gpa, .select_all, .{}) catch return true;
                return true;
            };
            ui.widgets.slider.setValue(editor.slider, value);
            editor.update();
            return true;
        },
        .escape => {
            editor.update();
            return true;
        },
        .tab => editor.update(),
        else => {},
    }
    return false;
}

fn changed(owner: ?*anyopaque, _: usize, value: []const u8) void {
    const editor: *Editor = @ptrCast(@alignCast(owner orelse return));
    // The shared text field owns editing and supplies its replacement buffer.
    editor.value = @constCast(value);
    editor.dirty = true;
}
