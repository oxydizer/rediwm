//! Desktop popup controls: inspect the same geometry that handles seat input.
const std = @import("std");
const Desktop = @import("../desktop/embedded.zig").Desktop;
const protocol = @import("protocol.zig");
const scene = @import("../scene_data.zig");

pub const Panel = enum { desktop_menu, desktop_inline, desktop_delete };

pub fn panelForPath(path: []const u8) ?Panel {
    const prefix = path[0 .. std.mem.indexOfScalar(u8, path, '/') orelse path.len];
    return std.meta.stringToEnum(Panel, prefix);
}

const Bounds = struct {
    x: f64,
    y: f64,
    w: f64,
    h: f64,

    fn fromGrid(rect: @import("../desktop/grid.zig").Rect) Bounds {
        return .{ .x = @floatFromInt(rect.x), .y = @floatFromInt(rect.y), .w = @floatFromInt(rect.w), .h = @floatFromInt(rect.h) };
    }

    fn contains(rect: Bounds, x: f64, y: f64) bool {
        return x >= rect.x and x < rect.x + rect.w and y >= rect.y and y < rect.y + rect.h;
    }
};

fn round(v: f64) i32 {
    return @intFromFloat(@round(v));
}

fn globalBox(desktop: *const Desktop, bounds: Bounds) protocol.RectData {
    const origin = desktop.layoutPoint(bounds.x, bounds.y);
    const end = desktop.layoutPoint(bounds.x + bounds.w, bounds.y + bounds.h);
    return .{ .x = round(origin.x), .y = round(origin.y), .width = round(end.x) - round(origin.x), .height = round(end.y) - round(origin.y) };
}

fn centerHits(desktop: *Desktop, bounds: Bounds, box: protocol.RectData) bool {
    // Use the same rounded center as click_widget. A covered or clipped
    // popup must not send a click to the window in front of it.
    const x = @round(@as(f64, @floatFromInt(box.x)) + @as(f64, @floatFromInt(box.width)) * 0.5);
    const y = @round(@as(f64, @floatFromInt(box.y)) + @as(f64, @floatFromInt(box.height)) * 0.5);
    return switch (scene.hitTest(desktop.server, x, y)) {
        .desktop => |hit| hit.desktop == desktop and bounds.contains(hit.x, hit.y),
        else => false,
    };
}

const Builder = struct {
    desktop: *Desktop,
    panel: Panel,
    root: Bounds,
    nodes: *std.ArrayList(protocol.WidgetNodeData),
    allocator: std.mem.Allocator,

    fn add(self: Builder, name: []const u8, role: []const u8, bounds: Bounds) !void {
        const box = globalBox(self.desktop, bounds);
        const left = round(bounds.x - self.root.x);
        const top = round(bounds.y - self.root.y);
        const visible = box.width > 0 and box.height > 0;
        try self.nodes.append(self.allocator, .{
            .id = self.nodes.items.len + 1,
            .parent_index = 0,
            .role = role,
            .name = name,
            .path = try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ @tagName(self.panel), name }),
            .semantic_id = name,
            .box = .{
                .x = left,
                .y = top,
                .width = round(bounds.x + bounds.w - self.root.x) - left,
                .height = round(bounds.y + bounds.h - self.root.y) - top,
            },
            .global_box = box,
            .visible = visible,
            .clipped = visible and !centerHits(self.desktop, bounds, box),
        });
    }
};

pub fn build(
    desktop: *Desktop,
    panel: Panel,
    nodes: *std.ArrayList(protocol.WidgetNodeData),
    allocator: std.mem.Allocator,
) !bool {
    if (desktop.output == null or desktop.overlay_rect == null or !desktop.overlay.node.visible()) return false;
    const app = &desktop.app;
    const active = switch (panel) {
        .desktop_menu => app.menu,
        .desktop_inline => app.editingName(),
        .desktop_delete => app.edit == .trash,
    };
    if (!active) return false;
    const root = Bounds.fromGrid(app.promptRect() orelse return false);
    const name = @tagName(panel);
    const box = globalBox(desktop, root);
    try nodes.append(allocator, .{
        .id = 1,
        .role = "panel",
        .name = name,
        .path = name,
        .box = .{ .x = 0, .y = 0, .width = round(root.w), .height = round(root.h) },
        .global_box = box,
        .visible = box.width > 0 and box.height > 0,
    });
    const builder: Builder = .{ .desktop = desktop, .panel = panel, .root = root, .nodes = nodes, .allocator = allocator };
    switch (panel) {
        .desktop_menu => {
            const entries = @import("../desktop/app_actions.zig").menuEntries(app);
            const count = @min(entries.len, app.menu_layout.count);
            for (app.menu_layout.rows[0..count], entries[0..count]) |row, entry| {
                try builder.add(@tagName(entry.action), "menu_item", .{ .x = row.computed_x, .y = row.computed_y, .w = row.computed_width, .h = row.computed_height });
            }
        },
        .desktop_inline => {
            const placed = app.renameGeometry() orelse return false;
            try builder.add("name", "text_input", Bounds.fromGrid(placed.field));
            try builder.add("confirm", "button", Bounds.fromGrid(placed.confirm));
            try builder.add("cancel", "button", Bounds.fromGrid(placed.cancel));
        },
        .desktop_delete => {
            const placed = app.deletion.geometry(app.geometry.w, app.geometry.h - app.geometry.bottom);
            for ([_][]const u8{ "close", "cancel", "confirm" }, [_]@TypeOf(placed.close){ placed.close, placed.cancel, placed.confirm }) |control, rect| {
                try builder.add(control, "button", .{ .x = placed.x + rect.x, .y = placed.y + rect.y, .w = rect.w, .h = rect.h });
            }
            if (!app.deletion.fixedChoice()) {
                const rect = placed.toggle;
                try builder.add("permanent", "checkbox", .{ .x = placed.x + rect.x, .y = placed.y + rect.y, .w = rect.w, .h = rect.h });
                nodes.items[nodes.items.len - 1].checked = app.deletion.permanent;
            }
        },
    }
    return true;
}
