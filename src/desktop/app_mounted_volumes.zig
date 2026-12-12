//! Mounted entries share the icon grid but never participate as files.
const std = @import("std");
const App = @import("app.zig").App;
const Item = @import("watcher.zig").Item;
const draw = @import("app_draw.zig");
const system = @import("app_system_icons.zig");
const a = std.heap.c_allocator;

fn sameMount(left: Item, right: Item) bool {
    const first = left.volume orelse return false;
    const second = right.volume orelse return false;
    return std.meta.eql(first.target, second.target) and std.mem.eql(u8, left.path, right.path);
}

pub fn sync(self: *App, items: []const Item, now: i64) void {
    var index: usize = 0;
    while (index < self.icons.items.len) {
        const old = self.icons.items[index].item;
        if (old.volume) |volume| {
            const current = if (self.show_mounted_volumes) find(items, old) else null;
            if (current) |item| {
                if (draw.copyItem(item)) |replacement| {
                    var owned = replacement;
                    if (std.mem.eql(u8, volume.layout_key, item.volume.?.layout_key)) owned.cell = old.cell;
                    self.icons.items[index].replaceItem(owned);
                } else |_| {}
            } else {
                if (self.volume_card_target) |target| {
                    if (std.meta.eql(target, volume.target) and self.edit == .volume_properties) {
                        self.closeVolumeCard();
                        self.edit = .none;
                    }
                }
                draw.freeItem(system.detach(self, index));
                continue;
            }
        }
        index += 1;
    }
    if (!self.show_mounted_volumes) return;
    for (items) |item| {
        if (item.volume == null) continue;
        for (self.icons.items) |icon| {
            if (sameMount(icon.item, item)) break;
        } else {
            const owned = draw.copyItem(item) catch continue;
            const cell = if (item.cell) |saved|
                if (self.valid(saved) and !self.occupied(saved, null)) saved else self.firstEmpty()
            else
                self.firstEmpty();
            self.icons.append(a, .{ .item = owned, .cell = cell, .born = now }) catch {
                draw.freeItem(owned);
                continue;
            };
            system.cancelRubber(self);
        }
    }
}

fn find(items: []const Item, mounted: Item) ?Item {
    for (items) |item| if (sameMount(item, mounted)) return item;
    return null;
}

test "mounted icons are opt-in, keep positions, and clear a stale menu on remount" {
    const layout = @import("config.zig");
    var self: App = .{ .worker = undefined };
    defer self.deinit();
    const path = "/mnt/Backup";
    const real: Item = .{ .path = path, .name = "File", .icon = null };
    var volume: Item = .{ .path = path, .name = "Disk", .icon = null, .volume = .{ .target = .{ .mount_id = 41, .revision = 1 }, .layout_key = "uuid" } };
    _ = self.syncIcons(&.{ real, volume }, 0);
    try std.testing.expectEqual(@as(usize, 1), self.icons.items.len);
    try std.testing.expect(self.icons.items[0].item.isFile());
    self.show_mounted_volumes = true;
    _ = self.syncIcons(&.{ real, volume }, 1);
    try std.testing.expectEqual(@as(usize, 2), self.icons.items.len);
    const chosen = @import("grid.zig").Cell{ .col = 2, .row = 1 };
    self.icons.items[1].cell = chosen;
    self.rememberSystemPosition(1);
    volume.name = "New label";
    _ = self.syncIcons(&.{ real, volume }, 2);
    try std.testing.expectEqual(chosen, self.icons.items[1].cell);
    try std.testing.expectEqualStrings("New label", self.icons.items[1].item.name);
    const saved = try self.encodePositions();
    defer a.free(saved);
    volume.cell = layout.lookup(a, saved, .{ .volume = "uuid" });
    try std.testing.expectEqual(chosen, volume.cell.?);
    self.menu = true;
    self.menu_icon = 1;
    self.pressed = 1;
    self.dragging = true;
    volume.volume.?.target.mount_id = 42;
    _ = self.syncIcons(&.{ real, volume }, 3);
    try std.testing.expect(!self.menu and self.menu_icon == null and self.pressed == null and !self.dragging);
    try std.testing.expectEqual(chosen, self.icons.items[1].cell);
    try std.testing.expectEqual(@as(u64, 42), self.icons.items[1].item.volume.?.target.mount_id);
    _ = self.syncIcons(&.{real}, 4);
    try std.testing.expectEqual(@as(usize, 1), self.icons.items.len);
    try std.testing.expectEqual(null, self.icons.items[0].removed);
}

test "volume entries offer Open, Eject and Properties without file payloads or drop destinations" {
    const c = @import("c_gfx");
    var self: App = .{ .worker = undefined, .show_mounted_volumes = true };
    defer self.deinit();
    const volume: Item = .{ .path = "/mnt/Backup", .name = "Disk", .icon = null, .volume = .{ .target = .{ .mount_id = 41, .revision = 1 } } };
    _ = self.syncIcons(&.{volume}, 0);
    self.menu_icon = 0;
    const labels = self.menuLabels();
    try std.testing.expectEqual(@as(usize, 3), labels.len);
    try std.testing.expectEqualStrings("Open", labels[0]);
    try std.testing.expectEqualStrings("Eject", labels[1]);
    try std.testing.expectEqualStrings("Properties", labels[2]);
    self.menu_icon = null;
    self.icons.items[0].selected = true;
    self.copy(true);
    try std.testing.expectEqual(@as(usize, 0), self.clipboard.items.len);
    self.key(c.XKB_KEY_F2, "");
    try std.testing.expectEqual(.none, self.edit);
    self.key(c.XKB_KEY_Delete, "");
    try std.testing.expectEqual(.none, self.edit);
    self.pressed = 0;
    self.dragging = true;
    try std.testing.expect(self.takeDrag() == null);
    const box = self.geometry.rect(self.icons.items[0].cell);
    self.x = @floatFromInt(box.x + 1);
    self.y = @floatFromInt(box.y + 1);
    var cells = [_]@import("grid.zig").Cell{.{}};
    const drag: @import("app_transfer.zig").DragSnapshot = .{ .paths = &.{"/desktop/file"}, .cells = &cells };
    self.dropSnapshot(drag, false);
    self.dropSnapshot(drag, true);
    try std.testing.expectEqual(@as(usize, 1), self.icons.items.len);
}
