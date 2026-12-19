// Described, mutually exclusive choices. Each option is a normal focusable
// row, so pointer picking, disabled state and keyboard activation use the same box.
const radio = @import("widget_toolkit").radio_list;
const layout = @import("../layout.zig");
const paint = @import("../paint.zig");
const Theme = @import("../theme.zig").Theme;
const Widget = layout.Widget;

pub const Choice = struct {
    name: []const u8,
    title: []const u8,
    description: []const u8,
    badge: []const u8 = "",
    active_label: []const u8 = "",
    enabled: bool = true,
};

pub fn List(comptime count: usize) type {
    return struct {
        rows: [count]Widget = undefined,
        content: [count][2]Widget = undefined,
        headings: [count][2]Widget = undefined,
        title_parts: [count][2]Widget = undefined,

        pub fn build(self: *@This(), choices: [count]Choice, selected_index: usize, palette: Theme, owner: *anyopaque, change: *const fn (?*anyopaque, usize) void) Widget {
            const active_ink = palette.success orelse if (palette.bg[1] > palette.fg[1])
                [4]f32{ 20.0 / 255.0, 107.0 / 255.0, 50.0 / 255.0, 1 }
            else
                [4]f32{ 105.0 / 255.0, 213.0 / 255.0, 138.0 / 255.0, 1 };
            for (choices, 0..) |choice, i| {
                const title: Widget = .{ .kind = .{ .text = .{
                    .content = choice.title,
                    .font_size = palette.app_text_size,
                    .weight = 600,
                    .color = if (choice.enabled) palette.fg else palette.faint,
                } } };
                var heading = title;
                if (choice.active_label.len != 0) {
                    self.title_parts[i] = .{
                        title,
                        .{ .name = "active_label", .kind = .{ .text = .{
                            .content = choice.active_label,
                            .font_size = palette.app_status_size,
                            .weight = 600,
                            .color = active_ink,
                        } } },
                    };
                    heading = .{ .kind = .container, .children = &self.title_parts[i], .@"align" = .center, .gap = 6 };
                }
                heading.width = .{ .flex = 1 };
                self.headings[i] = .{
                    heading,
                    .{ .kind = .{ .text = .{ .content = choice.badge, .font_size = palette.app_status_size, .color = palette.dim } } },
                };
                self.content[i] = .{
                    .{ .kind = .container, .children = if (choice.badge.len == 0) self.headings[i][0..1] else &self.headings[i] },
                    .{ .kind = .{ .text = .{ .content = choice.description, .font_size = palette.settings_description_size, .color = palette.dim } } },
                };
                self.rows[i] = .{ .name = choice.name, .kind = .{ .row = .{
                    .radio = true,
                    .selected = i == selected_index,
                    .owner = owner,
                    .id = i,
                    .on_click = change,
                    .state = if (choice.enabled) .idle else .disabled,
                } }, .children = &self.content[i], .direction = .column, .@"align" = .stretch, .gap = 3, .padding = .{ .left = 34, .right = 10, .top = 6, .bottom = 6 } };
            }
            return .{ .kind = .container, .children = &self.rows, .direction = .column, .@"align" = .stretch, .gap = 2 };
        }

        pub fn select(self: *@This(), index: usize) void {
            for (&self.rows, 0..) |*row, i| {
                if (row.kind.row.selected == (index == i)) continue;
                row.kind.row.selected = index == i;
                row.markDirty();
            }
        }

        fn options(self: *const @This()) [count]radio.Option {
            var result: [count]radio.Option = undefined;
            for (&self.rows, &result) |*row, *option| {
                option.* = .{ .enabled = row.kind.row.state != .disabled, .selected = row.kind.row.selected };
            }
            return result;
        }

        pub fn tabStop(self: *@This()) *Widget {
            return &self.rows[radio.tabStop(&self.options()) orelse 0];
        }

        pub fn adjacent(self: *@This(), current: *Widget, forward: bool) ?*Widget {
            for (&self.rows, 0..) |*row, i| {
                if (row != current) continue;
                const index = radio.adjacent(&self.options(), i, forward) orelse return null;
                return &self.rows[index];
            }
            return null;
        }
    };
}

pub fn indicator(widget: *const Widget, renderer: *paint.Renderer) void {
    const palette = renderer.palette orelse @import("../theme.zig").global;
    const boxes = radio.indicator(.{
        .x = widget.computed_x,
        .y = widget.computed_y,
        .w = widget.computed_width,
        .h = widget.computed_height,
    });
    const ring = boxes.ring;
    const dot = boxes.dot;
    const selected = widget.kind.row.selected;
    const ink = if (widget.kind.row.state == .disabled) palette.faint else if (selected) palette.accent else palette.dim;
    renderer.fillRect(ring.x, ring.y, ring.w, ring.h, .{ .radius = ring.w / 2, .color = palette.surface, .border_width = 1.5, .border_color = ink });
    if (selected) renderer.fillRect(dot.x, dot.y, dot.w, dot.h, .{ .radius = dot.w / 2, .color = ink });
}
