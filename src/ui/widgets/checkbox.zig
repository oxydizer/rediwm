// The shell's checkbox look, and state transitions for a `.checkbox` widget.
const std = @import("std");
const layout = @import("../layout.zig");
const theme = @import("../theme.zig");
const Renderer = @import("../paint.zig").Renderer;
const Rect = @import("field.zig").Rect;
const Widget = layout.Widget;
const core = @import("widget_toolkit").checkbox;

pub const box_size = core.box_size;
pub const gap = core.gap;

pub const State = struct {
    icon: ?layout.ImageData = null,
    checked: bool = false,
    /// Partly checked (a folder with only some of its files): a dash.
    /// Drawn instead of the check mark; `checked` is ignored then.
    mixed: bool = false,
    mixed_question: bool = false,
    /// Keyboard focus: a ring on the square.
    focused: bool = false,
    disabled: bool = false,
};

/// Square at the left of `box`, vertically centered, then `label`.
pub fn paint(renderer: *Renderer, box: Rect, label: []const u8, state: State) void {
    const colors = renderer.palette orelse theme.global;
    const bounds = core.Layout.compute(box, state.icon != null);
    const indicator = bounds.indicator;
    const mark = core.mark(state.checked, state.mixed, state.mixed_question);
    const ring = state.focused and !state.disabled;
    const on = mark != .empty;
    var fill = if (on) colors.accent else colors.surface;
    if (state.disabled) fill[3] *= 0.5;
    renderer.maskProjection(indicator.x, indicator.y, indicator.w, indicator.h, colors.checkbox_radius);
    renderer.fillRect(indicator.x, indicator.y, indicator.w, indicator.h, .{
        .color = fill,
        .radius = colors.checkbox_radius,
        .border_width = if (ring) 2 else 1,
        .border_color = if (ring) colors.controlFocusColor() else if (on) colors.accent else colors.border_hover,
        .relief = if (state.disabled) .flat else colors.checkbox_relief,
    });
    switch (mark) {
        .empty => {},
        .check => renderer.drawIcon(indicator.x, indicator.y, indicator.w, indicator.h, .{ .id = .checkmark, .color = colors.on_accent }),
        .dash => renderer.fillRect(indicator.x + 4, indicator.y + indicator.h / 2 - 1, indicator.w - 8, 2, .{ .color = colors.on_accent, .radius = 1 }),
        .question => {
            const x = @import("../paint.zig").centeredTextX(indicator.x, indicator.w, "?", 14);
            renderer.drawText(x, indicator.y, indicator.w, indicator.h, .{ .content = "?", .font_size = 14, .weight = 700, .color = colors.on_accent });
        },
    }
    if (state.icon) |icon| {
        const target = bounds.icon.?;
        if (icon.pixels) |pixels| {
            renderer.drawImageCover(target.x, target.y, target.w, target.h, 0, .{ .pixels = pixels, .width = icon.width, .height = icon.height });
        } else renderer.drawIcon(target.x, target.y, target.w, target.h, .{ .id = icon.fallback_icon orelse .generic, .color = colors.fg });
    }
    renderer.drawText(bounds.label.x, bounds.label.y, bounds.label.w, bounds.label.h, .{
        .content = label,
        .font_size = colors.font_size,
        .color = if (state.disabled) colors.faint else colors.fg,
    });
}

pub fn toggle(widget: *Widget) void {
    switch (widget.kind) {
        .checkbox => |*data| {
            data.checked = core.activate(data.checked, data.disabled) orelse return;
            widget.markDirty();
            data.on_change(data.owner, data.id, data.checked);
        },
        else => {},
    }
}

test "toggle flips checked and calls on_change" {
    const Recorder = struct {
        var last: bool = false;
        var calls: u32 = 0;
        fn call(_: ?*anyopaque, _: usize, value: bool) void {
            last = value;
            calls += 1;
        }
    };
    var widget = Widget{ .kind = .{ .checkbox = .{ .label = "Enabled", .checked = false, .on_change = &Recorder.call } } };
    widget.needs_layout = false;

    toggle(&widget);
    try std.testing.expect(widget.kind.checkbox.checked);
    try std.testing.expectEqual(@as(u32, 1), Recorder.calls);
    try std.testing.expect(Recorder.last);
    try std.testing.expect(widget.needs_layout);

    toggle(&widget);
    try std.testing.expect(!widget.kind.checkbox.checked);
    try std.testing.expectEqual(@as(u32, 2), Recorder.calls);

    widget.needs_layout = false;
    widget.kind.checkbox.disabled = true;
    toggle(&widget);
    try std.testing.expect(!widget.kind.checkbox.checked);
    try std.testing.expect(!widget.needs_layout);
    try std.testing.expectEqual(@as(u32, 2), Recorder.calls);
}
