//! A Settings disclosure retains its state across backend and theme refreshes.

const i18n = @import("i18n");
const ui = @import("ui");
const panel = @import("panel.zig");
const search = @import("search.zig");
const Widget = ui.layout.Widget;
const ControlCenter = panel.ControlCenter;

pub const Id = enum { theme_actions, app_integration, window_chrome, animation, projection_advanced, display_advanced, taskbar_geometry, taskbar_windows, taskbar_items, taskbar_clock, taskbar_preview_options, taskbar_start_button };

pub const Section = struct {
    children: [2]Widget = undefined,

    pub fn build(section: *Section, cc: *ControlCenter, id: Id, title: []const u8, content: Widget) Widget {
        section.children[1] = content;
        if (search.matchesDestination(cc, &section.children[1])) cc.disclosed.insert(id);
        const open = cc.disclosed.contains(id);
        const data: ui.layout.ButtonData = .{ .variant = .ghost, .trailing_icon = if (open) .chevron_down else .chevron_right, .alignment = .left, .label = title, .owner = cc, .id = @backingInt(id), .on_click = toggle };
        section.children = .{
            .{
                .name = @tagName(id),
                .kind = .{ .button = data },
                .height = .{ .fixed = panel.metrics.control_height },
                .width = .{ .fixed = ui.measure.buttonWidth(data, panel.metrics.disclosure_width, cc.toplevel.render_scale) },
            },
            content,
        };
        return .{ .kind = .container, .direction = .column, .@"align" = .start, .gap = panel.metrics.row_gap, .children = section.children[0..if (open) @as(usize, 2) else 1] };
    }

    pub fn advanced(section: *Section, cc: *ControlCenter, id: Id, content: Widget) Widget {
        return section.build(cc, id, i18n.tr("Advanced"), content);
    }
};

fn toggle(owner: ?*anyopaque, id: usize) void {
    const cc: *ControlCenter = @ptrCast(@alignCast(owner orelse return));
    const section: Id = @fromBackingInt(@intCast(id));
    search.dismiss(cc);
    if (cc.disclosed.contains(section)) cc.disclosed.remove(section) else cc.disclosed.insert(section);
    cc.refresh();
}
