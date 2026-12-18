//! Desktop icons and popup controls: inspect the same geometry that handles seat input.
const std = @import("std");
const Desktop = @import("../desktop/embedded.zig").Desktop;
const protocol = @import("protocol.zig");
const scene = @import("../scene_data.zig");

pub const Panel = enum { desktop_menu, desktop_inline, desktop_delete, desktop_icons, desktop_notes };

pub fn panelForPath(path: []const u8) ?Panel {
    const prefix = path[0 .. std.mem.indexOfScalar(u8, path, '/') orelse path.len];
    return std.meta.stringToEnum(Panel, prefix);
}

const Bounds = struct {
    x: f64,
    y: f64,
    w: f64,
    h: f64,

    fn fromRect(rect: anytype) Bounds {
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

const Target = union(enum) { popup, icon: usize, note: usize };

fn centerHits(desktop: *Desktop, bounds: Bounds, box: protocol.RectData, target: Target) bool {
    // Use the same rounded center as click_widget. A covered or clipped
    // control must not send a click to the window in front of it.
    const x = @round(@as(f64, @floatFromInt(box.x)) + @as(f64, @floatFromInt(box.width)) * 0.5);
    const y = @round(@as(f64, @floatFromInt(box.y)) + @as(f64, @floatFromInt(box.height)) * 0.5);
    return switch (scene.hitTest(desktop.server, x, y)) {
        .desktop => |hit| hit.desktop == desktop and bounds.contains(hit.x, hit.y) and
            switch (target) {
                .popup => true,
                .icon => |index| desktop.app.hit(hit.x, hit.y) == index,
                .note => |index| desktop.app.notes.hit(hit.x, hit.y) == index,
            },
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
        return self.addNode(name, role, bounds, .popup, 0);
    }

    fn addNode(self: Builder, name: []const u8, role: []const u8, bounds: Bounds, target: Target, parent_index: usize) !void {
        const box = globalBox(self.desktop, bounds);
        const left = round(bounds.x - self.root.x);
        const top = round(bounds.y - self.root.y);
        const visible = box.width > 0 and box.height > 0;
        const app = &self.desktop.app;
        const blocked = target != .popup and (app.menu or app.edit != .none or app.dragging or app.notes.grab != null);
        try self.nodes.append(self.allocator, .{
            .id = self.nodes.items.len + 1,
            .parent_index = parent_index,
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
            .clipped = visible and !blocked and !centerHits(self.desktop, bounds, box, target),
            .is_disabled = blocked,
            .selected = switch (target) {
                .icon => |index| app.icons.items[index].selected,
                else => null,
            },
        });
    }

    fn addNote(self: Builder, index: usize) !void {
        const note = &self.desktop.app.notes.items.items[index];
        const rect = note.rect;
        const geometry = @import("../desktop/note_card.zig").Geometry.init(rect.w, rect.h);
        const identity = try std.fmt.allocPrint(self.allocator, "note_{d}", .{note.id});
        const parent = self.nodes.items.len;
        try self.addNode(identity, "note", Bounds.fromRect(rect), .{ .note = index }, 0);
        const labels = [_][]const u8{ "accent", "title", "body", "pin", "close" };
        const roles = [_][]const u8{ "button", "text_input", "text_input", "toggle", "button" };
        const body: Bounds = .{ .x = geometry.body.x, .y = geometry.body.y, .w = geometry.body.w, .h = geometry.body.h };
        // The body accepts input below the entire header, but use the text
        // area's visible bounds rather than including the resize rim.
        const locals = [_]Bounds{ Bounds.fromRect(geometry.dot), Bounds.fromRect(geometry.title), body, Bounds.fromRect(geometry.pin), Bounds.fromRect(geometry.close) };
        const origin = Bounds.fromRect(rect);
        for (labels, roles, locals) |label, role, local| {
            const name = try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ identity, label });
            try self.addNode(name, role, .{ .x = origin.x + local.x, .y = origin.y + local.y, .w = local.w, .h = local.h }, .{ .note = index }, parent);
            const node = &self.nodes.items[self.nodes.items.len - 1];
            if (std.mem.eql(u8, label, "pin")) node.on = note.card.pinned;
        }
    }
};

pub fn build(
    desktop: *Desktop,
    panel: Panel,
    nodes: *std.ArrayList(protocol.WidgetNodeData),
    allocator: std.mem.Allocator,
) !bool {
    if (desktop.output == null) return false;
    const app = &desktop.app;
    const active = switch (panel) {
        .desktop_menu => app.menu,
        .desktop_inline => app.editingName(),
        .desktop_delete => app.edit == .trash,
        .desktop_icons => desktop.tree.node.visible(),
        .desktop_notes => desktop.note_tree.node.visible(),
    };
    if (!active) return false;
    const root = if (panel == .desktop_icons or panel == .desktop_notes)
        Bounds.fromRect(.{ .x = 0, .y = 0, .w = app.geometry.w, .h = app.geometry.h })
    else blk: {
        if (desktop.overlay_rect == null or !desktop.overlay.node.visible()) return false;
        break :blk Bounds.fromRect(app.promptRect() orelse return false);
    };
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
        .desktop_icons => {
            for (app.icons.items, 0..) |icon, index| {
                // Removed icons may still be fading, but they no longer accept input.
                if (icon.removed != null or !app.valid(icon.cell)) continue;
                const identity = try iconIdentity(allocator, icon.item);
                try builder.addNode(identity, "desktop_icon", Bounds.fromRect(app.geometry.rect(icon.cell)), .{ .icon = index }, 0);
            }
        },
        .desktop_notes => {
            for (app.notes.items.items, 0..) |note, index| {
                // Ignore notes not yet backed by a presented scene node.
                for (desktop.note_views.items) |view| {
                    if (view.id == note.id and view.node.node.visible()) {
                        try builder.addNote(index);
                        break;
                    }
                }
            }
        },
        .desktop_menu => {
            const entries = @import("../desktop/app_actions.zig").menuEntries(app);
            const count = @min(entries.len, app.menu_layout.count);
            for (app.menu_layout.rows[0..count], entries[0..count]) |row, entry| {
                try builder.add(@tagName(entry.action), "menu_item", .{ .x = row.computed_x, .y = row.computed_y, .w = row.computed_width, .h = row.computed_height });
            }
        },
        .desktop_inline => {
            const placed = app.renameGeometry() orelse return false;
            try builder.add("name", "text_input", Bounds.fromRect(placed.field));
            try builder.add("confirm", "button", Bounds.fromRect(placed.confirm));
            try builder.add("cancel", "button", Bounds.fromRect(placed.cancel));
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

// Encode path bytes, not the visible label or the icon's current cell. The
// URL-safe alphabet keeps even non-UTF-8 names within one IPC path segment.
fn iconIdentity(allocator: std.mem.Allocator, item: @import("../desktop/watcher.zig").Item) ![]const u8 {
    if (item.builtin != .none) return @tagName(item.builtin);
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const path_bytes = try allocator.alloc(u8, encoder.calcSize(item.path.len));
    const encoded_path = encoder.encode(path_bytes, item.path);
    if (item.volume) |volume| {
        return std.fmt.allocPrint(allocator, "volume_{d}_{s}", .{ volume.target.mount_id, encoded_path });
    }
    return std.fmt.allocPrint(allocator, "file_{s}", .{encoded_path});
}
