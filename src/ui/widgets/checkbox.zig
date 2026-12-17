// The shell's checkbox look, and state transitions for a `.checkbox` widget.
const std = @import("std");
const layout = @import("../layout.zig");
const theme = @import("../theme.zig");
const Renderer = @import("../paint.zig").Renderer;
const Rect = @import("field.zig").Rect;
const Widget = layout.Widget;

pub const box_size: f32 = 18;
/// Square to label.
pub const gap: f32 = 10;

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
    const y = box.y + (box.h - box_size) / 2;
    const ring = state.focused and !state.disabled;
    const on = state.checked or state.mixed;
    var fill = if (on) colors.accent else colors.surface;
    if (state.disabled) fill[3] *= 0.5;
    renderer.maskProjection(box.x, y, box_size, box_size, colors.checkbox_radius);
    renderer.fillRect(box.x, y, box_size, box_size, .{
        .color = fill,
        .radius = colors.checkbox_radius,
        .border_width = if (ring) 2 else 1,
        .border_color = if (ring) colors.controlFocusColor() else if (on) colors.accent else colors.border_hover,
        .relief = if (state.disabled) .flat else colors.checkbox_relief,
    });
    if (state.mixed and state.mixed_question) {
        const x = @import("../paint.zig").centeredTextX(box.x, box_size, "?", 14);
        renderer.drawText(x, y, box_size, box_size, .{ .content = "?", .font_size = 14, .weight = 700, .color = colors.on_accent });
    } else if (state.mixed) {
        renderer.fillRect(box.x + 4, y + box_size / 2 - 1, box_size - 8, 2, .{ .color = colors.on_accent, .radius = 1 });
    } else if (state.checked) renderer.drawIcon(box.x, y, box_size, box_size, .{ .id = .checkmark, .color = colors.on_accent });
    var left = box.x + box_size + gap;
    if (state.icon) |icon| {
        if (icon.pixels) |pixels| {
            renderer.drawImageCover(left, y, box_size, box_size, 0, .{ .pixels = pixels, .width = icon.width, .height = icon.height });
        } else renderer.drawIcon(left, y, box_size, box_size, .{ .id = icon.fallback_icon orelse .generic, .color = colors.fg });
        left += box_size + gap;
    }
    renderer.drawText(left, box.y, @max(0, box.x + box.w - left), box.h, .{
        .content = label,
        .font_size = colors.font_size,
        .color = if (state.disabled) colors.faint else colors.fg,
    });
}

pub fn toggle(widget: *Widget) void {
    switch (widget.kind) {
        .checkbox => |*data| {
            if (data.disabled) return;
            data.checked = !data.checked;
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
}
