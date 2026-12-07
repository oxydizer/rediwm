//! Retained widget layout shared by drawing, pointer picking and keyboard focus.
const std = @import("std");
const kit = @import("app_kit");
const ui = kit.ui;
const tr = kit.i18n.tr;
const host = @import("app.zig");
const model = @import("inventory.zig");
const text = model.text;
const Record = model.Record;
const W = ui.layout.Widget;
const Icon = ui.layout.IconId;
const Color = [4]f32;
const Box = ui.cairo.Rect;

fn box(x: f32, y: f32, w: f32, h: f32) Box {
    return .{ .x = x, .y = y, .w = w, .h = h };
}
fn real(value: anytype) f32 {
    return @floatFromInt(value);
}
fn fallback(value: []const u8, alternative: []const u8) []const u8 {
    return if (value.len != 0) value else alternative;
}
fn device(record: *const Record) []const u8 {
    return std.fs.path.basename(text(&record.device));
}
fn scheme(record: *const Record) []const u8 {
    const value = text(&record.scheme);
    if (std.mem.eql(u8, value, "gpt")) return "GPT";
    if (std.mem.eql(u8, value, "dos")) return "MBR";
    return fallback(value, "—");
}
fn health(record: *const Record) []const u8 {
    if (record.health_known == 0) return tr("SMART unavailable");
    return if (record.health_warning != 0) tr("SMART warning") else tr("SMART passed");
}
fn sectionName(section: host.Section) []const u8 {
    return switch (section) {
        .overview => tr("Overview"),
        .disks => tr("Physical disks"),
        .partitions => tr("Partitions"),
    };
}

const Layout = struct {
    app: *host.App,
    a: std.mem.Allocator,
    nodes: std.ArrayList(W) = .empty,
    actions: std.ArrayList(host.Action) = .empty,
    x: f32,
    w: f32,
    h: f32,

    fn node(self: *Layout, bounds: Box, kind: ui.layout.WidgetKind) !void {
        try self.nodes.append(self.a, .{ .kind = kind, .computed_x = bounds.x, .computed_y = bounds.y, .computed_width = bounds.w, .computed_height = bounds.h });
    }
    fn rect(self: *Layout, bounds: Box, fill: Color, radius: f32, border: f32) !void {
        try self.node(bounds, .{ .rect = .{ .color = fill, .radius = radius, .border_width = border, .border_color = ui.theme.global.app_item_border } });
    }
    fn label(self: *Layout, bounds: Box, value: []const u8, font_size: f32, bold: bool) !void {
        try self.node(bounds, .{ .text = .{ .content = value, .font_size = font_size, .weight = if (bold) 700 else 400, .color = ui.theme.global.window_fg } });
    }
    fn icon(self: *Layout, bounds: Box, id: Icon) !void {
        try self.node(bounds, .{ .icon = .{ .id = id, .color = ui.theme.global.app_icon } });
    }
    fn button(self: *Layout, bounds: Box, data: ui.layout.ButtonData, action: host.Action) !void {
        var control = data;
        control.id = self.actions.items.len;
        control.owner = self.app;
        control.on_click = host.App.clicked;
        try self.actions.append(self.a, action);
        try self.node(bounds, .{ .button = control });
    }
    fn fmt(self: *Layout, comptime pattern: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(self.a, pattern, args);
    }
    fn size(self: *Layout, bytes: u64) ![]const u8 {
        return self.fmt("{Bi:.1}", .{bytes});
    }
    fn temp(self: *Layout, record: *const Record) ![]const u8 {
        return if (record.temperature_kelvin > 0 and std.math.isFinite(record.temperature_kelvin))
            self.fmt("{d:.0} °C", .{record.temperature_kelvin - 273.15})
        else
            "—";
    }

    fn navigation(self: *Layout, sidebar: f32) !void {
        try self.rect(box(0, 0, sidebar, self.h), ui.theme.global.app_sidebar, 0, 0);
        try self.rect(box(sidebar - 1, 0, 1, self.h), ui.theme.global.app_divider, 0, 0);
        const compact = sidebar < 100;
        for ([_]host.Section{ .overview, .disks, .partitions }, [_]Icon{ .grid, .drive, .layers }, 0..) |section, glyph, i| {
            const selected = section == self.app.section;
            try self.button(box(8, 16 + real(i) * 45, sidebar - 16, 38), .{
                .label = sectionName(section),
                .variant = .ghost,
                .selected = selected,
                .alignment = if (compact) .center else .left,
                .icon = if (compact) glyph else null,
                .leading_icon = if (compact) null else glyph,
            }, .{ .section = section });
        }
    }

    fn summary(self: *Layout, inventory: model.Inventory) !void {
        const values = [_][]const u8{ try self.fmt("{d}", .{inventory.disks.len}), try self.fmt("{d}", .{inventory.partitions.len}), try self.size(inventory.total) };
        const width = (self.w - 20) / 3;
        for (values, [_][]const u8{ tr("Physical disks"), tr("Partitions"), tr("Total capacity") }, [_]Icon{ .drive, .layers, .grid }, 0..) |value, name, glyph, i| {
            const x = self.x + real(i) * (width + 10);
            try self.rect(box(x, 70, width, 64), ui.theme.global.app_item, 8, 1);
            const inset: f32 = if (width >= 170) 52 else 12;
            if (inset > 12) try self.icon(box(x + 15, 90, 24, 24), glyph);
            try self.label(box(x + inset, 76, width - inset - 6, 27), value, ui.cairo.textSize() * 1.35, true);
            try self.label(box(x + inset, 104, width - inset - 6, 22), name, ui.cairo.statusSize(), false);
        }
    }

    fn overviewCard(self: *Layout, disk: model.Disk, y: f32) !void {
        const record = disk.block;
        const wide = self.w >= 680;
        const height: f32 = if (wide) 100 else 124;
        try self.rect(box(self.x, y, self.w, height), ui.theme.global.app_item, 8, 1);
        const x = self.x + 14;
        const width = self.w - 28;
        const side = @min(280, width * 0.34);
        const map_x = if (wide) x + side + 12 else x;
        const map_w = x + width - map_x;
        const id_x = if (wide) x + 58 else x + 41;
        const id_w = if (wide) side - 64 else width * 0.55 - 41;
        try self.icon(if (wide) box(x, y + 24, 48, 48) else box(x, y + 13, 32, 32), .drive);
        try self.label(box(id_x, y + 7, id_w, 28), device(record), ui.cairo.textSize() * 1.18, true);
        try self.label(box(id_x, y + 34, id_w, 21), fallback(text(&record.model), "—"), ui.cairo.textSize(), false);
        if (wide) {
            try self.label(box(id_x, y + 59, id_w, 23), if (record.bus[0] == 0) try self.size(record.size) else try self.fmt("{s}   ·   {s}", .{ text(&record.bus), try self.size(record.size) }), ui.cairo.statusSize(), false);
            try self.rect(box(x + side, y + 12, 1, height - 24), ui.theme.global.app_divider, 0, 0);
        }
        try self.button(box(x + width - 32, y + 4, 32, 27), .{ .label = tr("Disk details"), .icon = .chevron_right, .variant = .ghost }, .{ .inspect = record });
        const status = if (record.temperature_kelvin > 0) try self.fmt("{s}   ·   {s}", .{ health(record), try self.temp(record) }) else health(record);
        const status_x = if (wide) map_x else x + width * 0.56;
        try self.label(box(status_x, y + 4, x + width - 34 - status_x, 25), status, ui.cairo.statusSize(), false);
        if (!wide) try self.label(box(status_x, y + 33, x + width - status_x, 23), try self.size(record.size), ui.cairo.statusSize(), false);
        const mounts = blk: {
            var paths: std.Io.Writer.Allocating = .init(self.a);
            if (record.display_mounts[0] != 0) try paths.writer.writeAll(text(&record.display_mounts));
            for (disk.partitions) |part| if (part.display_mounts[0] != 0) {
                if (paths.written().len != 0) try paths.writer.writeAll(", ");
                try paths.writer.writeAll(text(&part.display_mounts));
            };
            break :blk paths.written();
        };
        try self.label(box(map_x, y + (if (wide) @as(f32, 31) else 58), map_w, 21), if (mounts.len != 0) try self.fmt("{s}   ·   {s}", .{ scheme(record), mounts }) else scheme(record), ui.cairo.statusSize(), false);
        try self.map(disk, box(map_x, y + (if (wide) @as(f32, 58) else 83), map_w, if (wide) 32 else 29));
    }

    fn volumeLabel(self: *Layout, record: *const Record, name: []const u8, width: f32) ![]const u8 {
        if (width < 48) return "";
        if (width < 145) return name;
        if (record.usage_known != 0 and width >= 260) {
            return self.fmt("{s}   ·   {s}   ·   {s} {s}", .{ name, try self.size(record.size), tr("Used"), try self.size(record.used_bytes) });
        }
        return self.fmt("{s}   ·   {s}", .{ name, try self.size(record.size) });
    }

    fn map(self: *Layout, disk: model.Disk, bounds: Box) !void {
        try self.rect(bounds, ui.theme.global.app_bg, 4, 0);
        if (disk.partitions.len == 0 or disk.block.size == 0) {
            const value = fallback(text(&disk.block.fstype), tr("No partitions"));
            try self.button(bounds, .{ .size = .sm, .label = try self.volumeLabel(disk.block, value, bounds.w) }, .{ .inspect = disk.block });
            return;
        }
        // Paint extended containers behind their logical partitions, preserving
        // gaps, order and scale. Subpixel partitions also have full list rows.
        for ([_]bool{ true, false }) |container| {
            for (disk.partitions, 0..) |part, index| {
                if ((part.container != 0) != container) continue;
                const start = real(@min(part.offset, disk.block.size)) / real(disk.block.size);
                const end = real(@min(part.offset +| part.size, disk.block.size)) / real(disk.block.size);
                const width = (end - start) * bounds.w;
                if (width < 1) continue;
                const value = fallback(text(&part.label), fallback(text(&part.fstype), device(part)));
                const bounds_part = box(bounds.x + start * bounds.w, bounds.y, @max(1, width - 2), bounds.h);
                const tint = ui.paint.lerp4(ui.theme.global.app_bar, ui.theme.shellPalette().accent, if (index % 2 == 0) 0.16 else 0.25);
                const radius = @min(4, width / 3);
                try self.rect(bounds_part, tint, radius, 0);
                try self.button(bounds_part, .{
                    .size = .sm,
                    .label = try self.volumeLabel(part, value, width),
                    .variant = .ghost,
                    .radius = radius,
                }, .{ .inspect = part });
            }
        }
    }

    fn field(self: *Layout, bounds: Box, name: []const u8, value: []const u8) !void {
        try self.label(box(bounds.x, bounds.y, bounds.w, 20), name, ui.cairo.statusSize(), false);
        try self.label(box(bounds.x, bounds.y + 20, bounds.w, 23), value, ui.cairo.textSize(), true);
    }

    fn operationStatus(self: *Layout, request: host.Request, y: f32) !void {
        const message = if (request.result) |result| blk: {
            if (result.ok == 0) break :blk operationError(request.action, text(&result.code));
            break :blk switch (request.action) {
                .eject => try kit.i18n.allocPrint(self.a, tr("{device} was ejected"), .{ .device = text(&request.device) }),
                .power_off => try kit.i18n.allocPrint(self.a, tr("{device} is safe to unplug"), .{ .device = text(&request.device) }),
                else => return,
            };
        } else switch (request.action) {
            .mount => tr("Mounting…"),
            .unmount => tr("Unmounting…"),
            .open_files => tr("Opening Files…"),
            .eject => tr("Ejecting…"),
            .power_off => tr("Preparing drive for removal…"),
        };
        try self.label(box(self.x, y, self.w, 26), message, ui.cairo.statusSize(), false);
    }

    fn detailButtons(self: *Layout, disk: model.Disk, record: *const Record) !void {
        const back_w: f32 = 92;
        const gap: f32 = 8;
        try self.button(box(self.x, 67, back_w, 32), .{ .leading_icon = .chevron_left, .label = tr("Back"), .variant = .ghost }, .back);
        const actions = [_]?host.Operation{
            host.App.mountAction(record),
            if (host.App.openAvailable(record)) .open_files else null,
            host.App.removeAction(record),
        };
        const show_partitions = record.partition == 0 and disk.partitions.len != 0;
        var count: f32 = if (show_partitions) 1 else 0;
        for (actions) |action| if (action != null) {
            count += 1;
        };
        if (count == 0) return;
        const width = @min(150, (self.w - back_w) / count - gap);
        var x = self.x + self.w;
        for (actions) |maybe_action| {
            const action = maybe_action orelse continue;
            x -= width;
            try self.button(box(x, 67, width, 32), .{
                .label = switch (action) {
                    .mount => tr("Mount"),
                    .unmount => tr("Unmount"),
                    .open_files => tr("Open in Files"),
                    .eject => tr("Eject"),
                    .power_off => tr("Remove Drive"),
                },
                .state = if (self.app.operationDisabled(record)) .disabled else .idle,
            }, .{ .operate = .{ .record = record, .action = action } });
            x -= gap;
        }
        if (show_partitions) {
            try self.button(box(x - width, 67, width, 32), .{
                .leading_icon = if (width >= 125) .layers else null,
                .label = tr("Partitions"),
            }, .{ .partitions_of = record });
        }
    }

    fn details(self: *Layout, disk: model.Disk, record: *const Record) !void {
        const part = record.partition != 0;
        try self.detailButtons(disk, record);
        const y: f32 = 113;
        const height: f32 = 256;
        try self.rect(box(self.x, y, self.w, height), ui.theme.global.app_item, 8, 1);
        const x = self.x + 16;
        const col = (self.w - 40) / 2;
        try self.icon(box(x, y + 14, 36, 36), if (part) .layers else .drive);
        try self.label(box(x + 48, y + 10, self.w - 80, 38), fallback(text(&record.label), fallback(text(&record.model), device(record))), ui.cairo.headingSize(), true);
        try self.field(box(x, y + 60, col, 44), tr("Device"), text(&record.device));
        try self.field(box(x + col, y + 60, col, 44), tr("Capacity"), try self.size(record.size));
        try self.field(box(x, y + 108, col, 44), if (part) tr("Physical disk") else tr("Partition table"), if (part) device(disk.block) else scheme(record));
        try self.field(box(x + col, y + 108, col, 44), if (part) tr("Partition offset") else tr("Connection"), if (part) try self.size(record.offset) else fallback(text(&record.bus), "—"));
        try self.field(box(x, y + 156, col, 44), tr("Filesystem"), fallback(text(&record.fstype), "—"));
        try self.field(box(x + col, y + 156, col, 44), tr("Mount points"), fallback(text(&record.display_mounts), "—"));
        try self.field(box(x, y + 204, col, 44), if (!part and record.scheme[0] != 0) tr("Outside partitions") else tr("Filesystem available"), if (!part and record.scheme[0] != 0) try self.size(disk.outside()) else if (record.usage_known != 0) try self.size(record.available_bytes) else "—");
        if (part) {
            try self.field(box(x + col, y + 204, col, 44), tr("Filesystem used"), if (record.usage_known != 0) try self.size(record.used_bytes) else "—");
        } else {
            try self.field(box(x + col, y + 204, col, 44), tr("Drive health"), try self.fmt("{s}   ·   {s}", .{ health(record), try self.temp(record) }));
        }
        if (self.app.request) |request| {
            if (!request.action.removesDrive() and std.mem.eql(u8, text(&request.object), text(&record.object)))
                try self.operationStatus(request, y + height + 1);
        }
    }

    fn listRow(self: *Layout, record: *const Record, y: f32) !void {
        const part = record.partition != 0;
        const x = self.x + 12;
        const width = self.w - 24;
        try self.rect(box(self.x, y, self.w, 60), ui.theme.global.app_item, 6, 1);
        try self.icon(box(x, y + 17, 26, 26), if (part) .layers else .drive);
        try self.label(box(x + 38, y + 4, width * 0.5 - 40, 28), device(record), ui.cairo.textSize(), true);
        try self.label(box(x + 38, y + 31, width * 0.5 - 40, 23), if (part) fallback(text(&record.label), text(&record.fstype)) else text(&record.model), ui.cairo.statusSize(), false);
        try self.label(box(x + width * 0.5, y + 4, width * 0.5 - 43, 28), try self.size(record.size), ui.cairo.textSize(), true);
        try self.label(box(x + width * 0.5, y + 31, width * 0.5 - 43, 23), if (part) fallback(text(&record.display_mounts), "—") else health(record), ui.cairo.statusSize(), false);
        try self.button(box(x + width - 38, y + 14, 38, 32), .{ .label = tr("Details"), .icon = .chevron_right }, .{ .inspect = record });
    }

    fn content(self: *Layout, inventory: model.Inventory) !void {
        const overview = self.app.section == .overview;
        const is_parts = self.app.section == .partitions;
        if (overview) try self.summary(inventory);
        var parts = inventory.partitions;
        if (is_parts and self.app.filter[0] != 0) {
            if (inventory.find(text(&self.app.filter))) |found| parts = found.disk.partitions;
        }
        const count = if (is_parts) parts.len else inventory.disks.len;
        const start_y: f32 = if (overview) 148 else 76;
        const step: f32 = if (!overview) 68 else if (self.w >= 680) 110 else 134;
        const capacity: usize = @intFromFloat(@max(1, @floor((self.h - start_y) / step)));
        const per_page: usize = if (count <= capacity) capacity else @intFromFloat(@max(1, @floor((self.h - start_y - 34) / step)));
        self.app.pages = @max(1, std.math.divCeil(usize, count, per_page) catch unreachable);
        self.app.page = @min(self.app.page, self.app.pages - 1);
        const first = self.app.page * per_page;
        if (count == 0) {
            try self.label(box(self.x, start_y, self.w, 42), if (is_parts) tr("No partitions found") else tr("No physical disks found"), ui.cairo.textSize(), false);
        }
        for (first..@min(first + per_page, count)) |i| {
            const y = start_y + real(i - first) * step;
            if (overview) try self.overviewCard(inventory.disks[i], y) else try self.listRow(if (is_parts) parts[i] else inventory.disks[i].block, y);
        }
        if (self.app.pages > 1) {
            const y = self.h - 40;
            try self.label(box(self.x, y, self.w - 100, 30), try self.fmt("{d} / {d}", .{ self.app.page + 1, self.app.pages }), ui.cairo.statusSize(), false);
            if (self.app.page > 0) try self.button(box(self.x + self.w - 82, y, 36, 30), .{ .label = tr("Previous"), .icon = .chevron_left }, .previous);
            if (self.app.page + 1 < self.app.pages) try self.button(box(self.x + self.w - 40, y, 36, 30), .{ .label = tr("Next"), .icon = .chevron_right }, .next);
        }
    }
};

fn operationError(action: host.Operation, code: []const u8) []const u8 {
    if (std.mem.endsWith(u8, code, ".DeviceBusy"))
        return if (action.removesDrive()) tr("The drive is in use") else tr("The filesystem is busy");
    if (std.mem.endsWith(u8, code, ".NotAuthorizedDismissed") or std.mem.endsWith(u8, code, ".Cancelled")) return tr("Cancelled");
    if (std.mem.indexOf(u8, code, ".NotAuthorized") != null) return tr("Not authorized");
    if (std.mem.endsWith(u8, code, ".Gone"))
        return if (action.removesDrive()) tr("The drive is no longer available") else tr("The filesystem is no longer available");
    return switch (action) {
        .mount => tr("Could not mount the filesystem"),
        .unmount => tr("Could not unmount the filesystem"),
        .open_files => tr("Could not open the mount point in Files"),
        .eject => tr("Could not eject the media"),
        .power_off => tr("Could not safely remove the drive"),
    };
}

pub fn build(app: *host.App) !void {
    const width = real(app.w);
    const sidebar: f32 = if (width < 800) 58 else 166;
    const x = sidebar + 16;
    var layout: Layout = .{ .app = app, .a = app.arena.allocator(), .x = x, .w = width - x - 16, .h = real(app.h) };
    try layout.navigation(sidebar);
    const found = if (app.inventory) |inventory| inventory.find(text(&app.selected)) else null;
    const title = if (found) |item| (if (item.record.partition != 0) tr("Partition details") else tr("Disk details")) else sectionName(app.section);
    const filtered = if (app.inventory) |inventory| inventory.find(text(&app.filter)) else null;
    try layout.label(box(x, 16, layout.w - 117, 38), if (app.section == .partitions and found == null and filtered != null)
        try layout.fmt("{s}   ·   {s}", .{ title, device(filtered.?.record) })
    else
        title, ui.cairo.textSize() * 1.6, true);
    try layout.button(box(width - 121, 16, 105, 34), .{
        .label = tr("Refresh"),
        .leading_icon = .refresh,
        .state = if (app.operationPending()) .disabled else .idle,
    }, .refresh);
    if (app.request) |request| {
        if (request.action.removesDrive()) {
            layout.h -= 30;
            try layout.operationStatus(request, layout.h);
        }
    }
    if (app.status != .ready) {
        try layout.label(box(x, 76, layout.w, 42), if (app.status == .loading) tr("Reading disks…") else tr("UDisks2 is unavailable"), ui.cairo.textSize(), false);
    } else if (found) |item| {
        try layout.details(item.disk, item.record);
    } else if (app.inventory) |inventory| {
        try layout.content(inventory);
    }
    app.root.computed_width = width;
    app.root.computed_height = real(app.h);
    app.root.children = layout.nodes.items;
    app.root.linkParents();
    app.actions = layout.actions.items;
}
