//! Native StatusNotifier presentation and asynchronous session-bus owner.
//! The shared service owns all application identities and wire state.
const std = @import("std");
const dbus = @import("dbus");
const shared = @import("../tray_service.zig");
const ui = @import("ui");
const c = @import("c_gfx");
const wl = @import("wayland").server.wl;
const icons = @import("../icon_service.zig");
const Box = @import("native.zig").Box;
const Position = @import("config").types.TaskbarPosition;
const geometry = @import("../popup_geometry.zig");
const Tray = @This();
const a = std.heap.c_allocator;
const max_items = 64;
const margin: f32 = 7;
const row_height: f32 = 32;

const Cell = struct { id: u64 = 0, box: Box = .{} };
const Press = struct { id: u64, code: u32, generation: u64, box: Box };
const MenuPress = struct { index: usize, generation: u64 };

opener: dbus.Opener = .{},
conn: ?*dbus.Connection = null,
service: ?shared.Service = null,
context: ?*anyopaque = null,
changed: ?*const fn (?*anyopaque) void = null,
closing: bool = false,
allowed: bool = false,
cells: [max_items]Cell = @splat(.{}),
count: usize = 0,
hover: ?u64 = null,
pressed: ?Press = null,
pointer: ?[2]f64 = null,
menu_box: Box = .{},
/// Where the item was clicked.
menu_at: ?[2]i32 = null,
menu_first: usize = 0,
menu_visible: usize = 0,
menu_factor: f32 = 1,
menu_width: f32 = 240,
menu_hover: ?usize = null,
menu_pressed: ?MenuPress = null,
menu_generation: u64 = 0,

pub fn start(self: *Tray, loop: *wl.EventLoop, env: std.process.Environ, managed: bool) void {
    const addresses = env.getPosix("DBUS_SESSION_BUS_ADDRESS");
    if (self.conn != null or self.opener.callback != null or self.closing) return;
    if (!@import("../media/native_service.zig").allowed(managed, @import("../session/launch_policy.zig").isTruthy(env.getPosix("REDIWM_FORCE_DBUS")), addresses, env.getPosix("XDG_RUNTIME_DIR"))) return;
    self.opener.start(a, loop, addresses.?, false, self, opened) catch return;
}

fn opened(ctx: ?*anyopaque, result: anyerror!*dbus.Connection) void {
    const self: *Tray = @ptrCast(@alignCast(ctx.?));
    const conn = result catch return;
    if (self.closing) return conn.destroy();
    self.conn = conn;
    conn.on_disconnect = .{ .owner = self, .callback = disconnected };
    _ = conn.hello(self, hello) catch {
        conn.close();
        return;
    };
}

fn hello(ctx: ?*anyopaque, conn: *dbus.Connection, result: dbus.Connection.Failure!dbus.wire.Message) void {
    const self: *Tray = @ptrCast(@alignCast(ctx.?));
    if (self.closing) return;
    const msg = result catch return conn.close();
    if (msg.kind != .method_return) return conn.close();
    self.service = .{ .allocator = a, .conn = conn, .port = .{ .context = self, .changed = rosterChanged, .reset_menu = menuReset, .rows_changed = menuRows } };
    self.service.?.attach() catch conn.close();
}

fn disconnected(ctx: ?*anyopaque) void {
    const self: *Tray = @ptrCast(@alignCast(ctx.?));
    if (self.closing) return;
    // close() first completed every pending request. The connection remains
    // allocated until stop, but there can be no more receiver callbacks.
    if (self.service) |*service| service.deinit();
    self.service = null;
    self.count = 0;
    self.hover = null;
    self.pressed = null;
    self.resetMenu();
    self.notify();
}

pub fn stop(self: *Tray) void {
    self.closing = true;
    self.opener.cancel();
    if (self.service) |*service| service.closing = true;
    if (self.conn) |conn| conn.destroy();
    self.conn = null;
    if (self.service) |*service| service.deinit();
    self.service = null;
    self.count = 0;
    self.resetMenu();
}

fn notify(self: *Tray) void {
    if (!self.closing) if (self.changed) |callback| callback(self.context);
}

fn rosterChanged(ctx: *anyopaque) void {
    const self: *Tray = @ptrCast(@alignCast(ctx));
    self.pressed = null;
    self.notify();
}

fn menuReset(ctx: *anyopaque, _: bool) void {
    const self: *Tray = @ptrCast(@alignCast(ctx));
    self.resetMenu();
    self.notify();
}

fn menuRows(ctx: *anyopaque) void {
    const self: *Tray = @ptrCast(@alignCast(ctx));
    self.menu_pressed = null;
    self.menu_hover = null;
    self.notify();
}

fn resetMenu(self: *Tray) void {
    self.menu_box = .{};
    self.menu_first = 0;
    self.menu_visible = 0;
    self.menu_hover = null;
    self.menu_pressed = null;
}

pub fn dismiss(self: *Tray) void {
    if (self.service) |*service| if (service.menu_item != 0) service.closeMenu();
    self.resetMenu();
    self.pressed = null;
}

pub fn authorize(self: *Tray, allowed: bool) void {
    if (self.allowed == allowed) return;
    self.allowed = allowed;
    if (!allowed) self.dismiss();
    self.notify();
}

pub fn open(self: *const Tray) bool {
    return if (self.service) |*service| service.menu_item != 0 else false;
}

pub fn preferred(self: *Tray, side: bool, cross: i32, room: i32, pitch: i32, icon_cell: i32) i32 {
    if (pitch <= 0 or cross < icon_cell or room < pitch) return 0;
    const service = if (self.service) |*service| service else return 0;
    const count = service.visibleCount();
    const columns: usize = if (side) @intCast(@max(1, @divTrunc(cross, pitch))) else 1;
    const rows = (count + columns - 1) / columns;
    return @min(@as(i32, @intCast(rows)) * pitch, @divTrunc(room, pitch) * pitch);
}

pub fn arrange(self: *Tray, side: bool, cross: i32, offset: ?f32, extent: f32, pitch: i32, icon_cell: i32) void {
    const old_press = self.pressed;
    self.count = 0;
    if (self.service) |*service| if (offset) |pos| {
        if (pitch > 0 and cross >= icon_cell and extent >= @as(f32, @floatFromInt(pitch))) {
            const columns: usize = if (side) @intCast(@max(1, @divTrunc(cross, pitch))) else 1;
            const rows: usize = @intFromFloat(@floor(extent / @as(f32, @floatFromInt(pitch))));
            const count = @min(max_items, service.visibleCount(), rows * columns);
            for (0..count) |i| {
                const item = service.visibleItem(i) orelse break;
                const row: i32 = @intCast(i / columns);
                const col: i32 = @intCast(i % columns);
                const row_count: i32 = @intCast(@min(columns, count - i / columns * columns));
                const along = @as(i32, @intFromFloat(@round(pos))) + row * pitch + @divTrunc(pitch - icon_cell, 2);
                const across = @divTrunc(cross - row_count * pitch, 2) + col * pitch + @divTrunc(pitch - icon_cell, 2);
                self.cells[self.count] = .{ .id = item.id, .box = if (side) .{ .x = across, .y = along, .width = icon_cell, .height = icon_cell } else .{ .x = along, .y = across, .width = icon_cell, .height = icon_cell } };
                self.count += 1;
            }
        }
    };
    if (old_press) |press| {
        const current = self.cell(press.id);
        if (current == null or !std.meta.eql(current.?.box, press.box)) self.pressed = null;
    }
    if (self.hover) |id| if (self.cell(id) == null) {
        self.hover = null;
    };
    if (self.service) |*service| if (service.menu_item != 0 and self.cell(service.menu_item) == null) self.dismiss();
}

fn cell(self: *const Tray, id: u64) ?Cell {
    for (self.cells[0..self.count]) |entry| if (entry.id == id) return entry;
    return null;
}

fn indexOf(service: *shared.Service, id: u64) ?usize {
    for (0..service.visibleCount()) |i| if (service.visibleItem(i).?.id == id) return i;
    return null;
}

pub fn targetAt(self: *const Tray, x: f64, y: f64, bar: Box) ?u64 {
    for (self.cells[0..self.count]) |entry| {
        if (entry.box.contains(x - @as(f64, @floatFromInt(bar.x)), y - @as(f64, @floatFromInt(bar.y)))) return entry.id;
    }
    return null;
}

pub fn motion(self: *Tray, x: f64, y: f64, bar: Box, inside: bool) bool {
    const before = self.hover;
    self.pointer = if (inside) .{ x, y } else null;
    self.hover = null;
    if (inside and !self.open()) self.hover = self.targetAt(x, y, bar);
    if (!inside) self.pressed = null;
    const old_row = self.menu_hover;
    self.menu_hover = if (inside) self.menuRowAt(x, y) else null;
    if (!inside) self.menu_pressed = null;
    return before != self.hover or old_row != self.menu_hover;
}

pub fn button(self: *Tray, code: u32, down: bool) bool {
    const service = if (self.service) |*service| service else return false;
    if (self.open()) {
        if (code != 0x110 or !self.allowed) return true;
        if (down) {
            if (self.menu_hover) |index| self.menu_pressed = .{ .index = index, .generation = service.menu_generation } else self.dismiss();
        } else if (self.menu_pressed) |press| {
            self.menu_pressed = null;
            if (self.menu_hover == press.index and press.generation == service.menu_generation) service.activateRow(press.index, @truncate(@as(u64, @bitCast(ui.anim.nowMs()))));
        }
        return true;
    }
    if (code != 0x110 and code != 0x111 and code != 0x112) return false;
    if (down) {
        const id = self.hover orelse return false;
        const hit = self.cell(id) orelse return false;
        if (self.allowed) self.pressed = .{ .id = id, .code = code, .generation = service.generation, .box = hit.box };
        return true;
    }
    const press = self.pressed orelse return self.hover != null;
    self.pressed = null;
    if (self.allowed and press.id == self.hover and press.code == code and service.generation == press.generation) {
        if (indexOf(service, press.id)) |index| if (self.pointer) |point| {
            if (service.click(index, code, @intFromFloat(point[0]), @intFromFloat(point[1]))) |id| {
                self.menu_at = .{ @intFromFloat(point[0]), @intFromFloat(point[1]) };
                _ = service.openMenu(id);
            }
        };
    }
    return true;
}

pub fn scroll(self: *Tray, pixels: f32, discrete: i32) bool {
    const service = if (self.service) |*service| service else return false;
    if (!self.allowed or !std.math.isFinite(pixels) or pixels == 0) return false;
    if (self.open()) {
        self.menu_first = if (pixels > 0) @min(service.rows.items.len -| self.menu_visible, self.menu_first + 1) else self.menu_first -| 1;
        self.menu_pressed = null;
        self.menu_hover = null;
        return true;
    }
    if (self.hover) |id| if (indexOf(service, id)) |index| {
        service.scroll(index, if (discrete != 0) discrete else @intFromFloat(std.math.clamp(pixels, -1000, 1000)), false);
        return true;
    };
    return false;
}

pub fn layoutMenu(self: *Tray, work: Box, bar: Box, edge: Position) void {
    const previous = self.menu_box;
    self.menu_box = .{};
    const service = if (self.service) |*service| service else return;
    const anchor = self.cell(service.menu_item) orelse return;
    if (!self.allowed or service.rows.items.len == 0 or work.width <= 0 or work.height <= 0) return;
    self.menu_width = 216;
    for (service.rows.items) |row| {
        const text_width = ui.text.measureWidth(row.label, .manrope, 13, 1) catch 0;
        self.menu_width = @min(360, @max(self.menu_width, @as(f32, @floatFromInt(text_width)) + 48));
    }
    self.menu_factor = @min(1, @min(@as(f32, @floatFromInt(@max(1, work.width))) / self.menu_width, @as(f32, @floatFromInt(@max(1, work.height))) / (row_height + margin * 2)));
    const capacity: usize = @intFromFloat(@max(1, @floor((@as(f32, @floatFromInt(@max(1, work.height))) / self.menu_factor - margin * 2) / row_height)));
    self.menu_visible = @min(service.rows.items.len, capacity, 12);
    self.menu_first = @min(self.menu_first, service.rows.items.len - self.menu_visible);
    const w: i32 = @max(1, @as(i32, @intFromFloat(@round(self.menu_width * self.menu_factor))));
    const h: i32 = @max(1, @as(i32, @intFromFloat(@round((2 * margin + @as(f32, @floatFromInt(self.menu_visible)) * row_height) * self.menu_factor))));
    // Classic opens it at the click, flush against the taskbar.
    const at = self.menu_at orelse .{ bar.x + anchor.box.x, bar.y + anchor.box.y + @divTrunc(anchor.box.height, 2) };
    self.menu_box = geometry.sideTaskbarPopup(work, edge, at[1], w, h, 0) orelse .{
        .x = std.math.clamp(at[0], work.x, work.x + @max(0, work.width - w)),
        .y = geometry.taskbarPopupY(work, edge, h, 0),
        .width = w,
        .height = h,
    };
    if (service.menu_generation != self.menu_generation or !std.meta.eql(previous, self.menu_box)) {
        self.menu_generation = service.menu_generation;
        self.menu_pressed = null;
    }
    if (!std.meta.eql(previous, self.menu_box)) if (self.pointer) |point| {
        self.menu_hover = self.menuRowAt(point[0], point[1]);
    };
}

fn menuRowAt(self: *const Tray, x: f64, y: f64) ?usize {
    if (!self.menu_box.contains(x, y) or self.menu_visible == 0) return null;
    const local = (y - @as(f64, @floatFromInt(self.menu_box.y))) / self.menu_factor - margin;
    if (local < 0 or local >= @as(f64, @floatFromInt(self.menu_visible)) * row_height) return null;
    return self.menu_first + @as(usize, @intFromFloat(@floor(local / row_height)));
}

pub fn key(self: *Tray, sym: u32) void {
    const service = if (self.service) |*service| service else return;
    if (!self.open() or !self.allowed) return;
    switch (sym) {
        c.XKB_KEY_Escape => self.dismiss(),
        c.XKB_KEY_Left => service.back(),
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter, c.XKB_KEY_Right, c.XKB_KEY_space => if (self.menu_hover) |i| service.activateRow(i, @truncate(@as(u64, @bitCast(ui.anim.nowMs())))),
        c.XKB_KEY_Up, c.XKB_KEY_Down => {
            const count = service.rows.items.len;
            if (count == 0) return;
            const backwards = sym == c.XKB_KEY_Up;
            var i = self.menu_hover orelse if (backwards) 0 else count - 1;
            for (0..count) |_| {
                i = if (backwards) (i + count - 1) % count else (i + 1) % count;
                if (!service.rows.items[i].enabled) continue;
                self.menu_hover = i;
                if (i < self.menu_first) self.menu_first = i;
                if (i >= self.menu_first + self.menu_visible) self.menu_first = i -| (self.menu_visible -| 1);
                self.menu_pressed = null;
                break;
            }
        },
        else => {},
    }
}

pub fn paintMenu(self: *Tray, pixels: [*c]u32) bool {
    const service = if (self.service) |*service| service else return false;
    if (self.menu_box.width <= 0 or self.menu_box.height <= 0 or self.menu_generation != service.menu_generation) return false;
    const buffer = pixels[0..@intCast(self.menu_box.width * self.menu_box.height)];
    @memset(buffer, 0);
    var r = ui.paint.Renderer.init(buffer, self.menu_box.width, self.menu_box.height, self.menu_factor);
    const palette = ui.theme.shellPalette();
    r.palette = palette;
    const h = 2 * margin + @as(f32, @floatFromInt(self.menu_visible)) * row_height;
    r.fillRect(0, 0, self.menu_width, h, .{ .color = palette.popup_bg orelse palette.window_bg, .radius = palette.calendar_radius, .border_width = 1, .border_color = palette.border });
    for (service.rows.items[self.menu_first..@min(service.rows.items.len, self.menu_first + self.menu_visible)], self.menu_first..) |row, i| {
        const y = margin + @as(f32, @floatFromInt(i - self.menu_first)) * row_height;
        if (row.separator_before) r.fillRect(margin + 4, y, self.menu_width - 2 * margin - 8, 1, .{ .color = palette.border });
        if (self.menu_hover == i and row.enabled) r.fillRect(margin, y, self.menu_width - 2 * margin, row_height, .{ .color = palette.surface_hover, .radius = 5 });
        r.drawTextCentered(margin + 22, y, self.menu_width - 2 * margin - 44, row_height, .{ .content = row.label, .font_size = 13, .color = if (row.enabled) palette.window_fg else palette.window_dim });
        if (row.checked) r.drawIcon(margin + 3, y + 7, 18, 18, .{ .id = .checkmark, .color = palette.window_fg });
        if (row.submenu) r.drawIcon(self.menu_width - margin - 20, y + 7, 18, 18, .{ .id = .chevron_right, .color = palette.window_fg });
    }
    return true;
}

pub fn paintIcons(self: *Tray, renderer: *ui.paint.Renderer, service_icons: ?*icons.IconService) void {
    const service = if (self.service) |*service| service else return;
    const palette = ui.theme.shellPalette();
    for (self.cells[0..self.count]) |entry| {
        const item = service.find(entry.id) orelse continue;
        const box = entry.box;
        const x: f32 = @floatFromInt(box.x);
        const y: f32 = @floatFromInt(box.y);
        const w: f32 = @floatFromInt(box.width);
        const h: f32 = @floatFromInt(box.height);
        if (self.hover == item.id or service.menu_item == item.id) renderer.fillRect(x, y, w, h, .{ .color = palette.surface_hover, .radius = 8 });
        var image: ui.paint.Image = if (item.attention and item.attention_pixels.len > 0) .{ .pixels = item.attention_pixels, .width = item.attention_width, .height = item.attention_height } else .{ .pixels = item.pixels, .width = item.width, .height = item.height };
        const name = if (item.attention and item.attention_icon.len > 0) item.attention_icon else if (item.attention and item.attention_pixels.len > 0) "" else item.icon;
        const size: i32 = @min(22, box.width - 4, box.height - 4);
        if (size <= 0) continue;
        if (service_icons) |worker| if (name.len > 0) {
            const raster_size: i32 = @intFromFloat(@max(1, @round(@as(f32, @floatFromInt(size)) * renderer.scale)));
            var result = worker.request(name, raster_size);
            if (name[0] != '/' and item.icon_theme_path.len > 0) {
                var path: [4096]u8 = undefined;
                for ([_][]const u8{ "", ".png", ".svg" }) |extension| {
                    const full = std.fmt.bufPrint(&path, "{s}/{s}{s}", .{ item.icon_theme_path, name, extension }) catch continue;
                    const private = worker.request(full, raster_size);
                    if (private == .ready) {
                        result = private;
                        break;
                    }
                }
            }
            if (result == .ready) image = .{ .pixels = result.ready.pixels, .width = result.ready.size, .height = result.ready.size };
        };
        if (image.width > 0 and image.height > 0 and image.pixels.len >= @as(usize, @intCast(image.width)) * @as(usize, @intCast(image.height))) {
            const scale = @as(f32, @floatFromInt(size)) / @as(f32, @floatFromInt(@max(image.width, image.height)));
            const iw = @as(f32, @floatFromInt(image.width)) * scale;
            const ih = @as(f32, @floatFromInt(image.height)) * scale;
            renderer.drawImageSmooth(x + (w - iw) / 2, y + (h - ih) / 2, iw, ih, 0, image);
        } else renderer.drawTextCentered(x, y, w, h, .{ .content = "●", .font_size = 15, .color = palette.window_dim });
    }
}

pub fn appendControls(self: *const Tray, allocator: std.mem.Allocator, controls: *std.ArrayList(ui.client_inspection.Control), bar: Box) !void {
    for (self.cells[0..self.count]) |entry| try controls.append(allocator, .{
        .id = try std.fmt.allocPrint(allocator, "taskbar/tray/{d}", .{entry.id}),
        .rect = .{ .x = @floatFromInt(entry.box.x + bar.x), .y = @floatFromInt(entry.box.y + bar.y), .w = @floatFromInt(entry.box.width), .h = @floatFromInt(entry.box.height) },
    });
}

pub fn snapshot(self: *const Tray, allocator: std.mem.Allocator) ?ui.client_inspection.MenuState {
    const service = if (self.service) |*service| service else return null;
    if (!self.open() or self.menu_box.width <= 0) return null;
    const count = @min(self.menu_visible, service.rows.items.len -| self.menu_first);
    const rows = allocator.alloc(ui.client_inspection.MenuRow, count) catch return null;
    for (rows, self.menu_first..) |*row, i| row.* = .{
        .id = std.fmt.allocPrint(allocator, "tray_row_{d}", .{service.rows.items[i].id}) catch return null,
        .rect = .{ .x = @as(f64, @floatFromInt(self.menu_box.x)) + margin * self.menu_factor, .y = @as(f64, @floatFromInt(self.menu_box.y)) + (margin + @as(f32, @floatFromInt(i - self.menu_first)) * row_height) * self.menu_factor, .w = (self.menu_width - 2 * margin) * self.menu_factor, .h = row_height * self.menu_factor },
        .enabled = service.rows.items[i].enabled,
    };
    return .{ .kind = "status_notifier_menu", .rows = rows };
}

test "native app tray caps geometry on every edge and cancels stale item press" {
    const t = std.testing;
    var tray: Tray = .{ .allowed = true, .service = .{ .allocator = t.allocator, .conn = undefined } };
    const items = [_]shared.Item{
        .{ .id = 11, .service = "", .path = "", .ready = true },
        .{ .id = 12, .service = "", .path = "", .ready = true, .passive = true },
        .{ .id = 13, .service = "", .path = "", .ready = true },
    };
    try tray.service.?.items.appendSlice(t.allocator, &items);
    defer tray.service.?.items.deinit(t.allocator);
    try t.expectEqual(@as(i32, 36), tray.preferred(false, 32, 36, 36, 32));
    tray.arrange(false, 44, 20, 72, 36, 32);
    try t.expectEqual(@as(usize, 2), tray.count);
    try t.expectEqual(@as(u64, 13), tray.cells[1].id);
    _ = tray.motion(40, 22, .{}, true);
    try t.expect(tray.button(0x110, true));
    try t.expectEqual(@as(u64, 11), tray.pressed.?.id);
    tray.arrange(true, 90, 20, 36, 36, 32);
    try t.expect(tray.pressed == null);
    try t.expectEqual(@as(usize, 2), tray.count);
    try t.expectEqual(tray.cells[0].box.y, tray.cells[1].box.y);
    try t.expect(tray.cells[0].box.x < tray.cells[1].box.x);
}

test "native app tray routes real private D-Bus activation, menu actions and lock retirement" {
    const t = std.testing;
    const wire = dbus.wire;
    const sys = std.posix.system;
    const display = try wl.Server.create();
    defer display.destroy();
    const loop = display.getEventLoop();
    var fds: [2]c_int = undefined;
    if (sys.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC, 0, &fds) != 0) return error.SocketFailed;
    defer _ = sys.close(fds[1]);
    const conn = try dbus.Connection.adoptAuthenticated(t.allocator, loop, fds[0], false);
    var tray: Tray = .{};
    defer tray.stop();
    // Exercise native's actual Hello path on the private socket.
    opened(&tray, conn);
    const Peer = struct {
        fd: c_int,
        event_loop: *wl.EventLoop,
        conn: *dbus.Connection,
        serial: u32 = 100,
        bytes: [8192]u8 = undefined,
        fn send(self: *@This(), kind: wire.Kind, headers: wire.Headers, body: *const wire.Writer) !void {
            self.serial += 1;
            var msg = try wire.encode(t.allocator, kind, 0, self.serial, headers, body);
            defer msg.deinit();
            try t.expectEqual(@as(isize, @intCast(msg.bytes.items.len)), sys.write(self.fd, msg.bytes.items.ptr, msg.bytes.items.len));
            try self.event_loop.dispatch(20);
        }
        fn take(self: *@This(), member: []const u8) !wire.Message {
            try self.conn.flush();
            const n = sys.recv(self.fd, &self.bytes, self.bytes.len, 0);
            if (n <= 0) return error.NoRequest;
            var remaining = self.bytes[0..@intCast(n)];
            while (remaining.len > 0) {
                const length = (try wire.frameLength(remaining)) orelse return error.MissingFrame;
                const msg = try wire.decode(remaining[0..length]);
                if (std.mem.eql(u8, msg.headers.member orelse "", member)) return msg;
                remaining = remaining[length..];
            }
            return error.MissingRequest;
        }
        fn reply(self: *@This(), serial: u32, sender: []const u8, signature: []const u8, body: *const wire.Writer) !void {
            try self.send(.method_return, .{ .reply_serial = serial, .sender = sender, .signature = signature }, body);
        }
    };
    var peer: Peer = .{ .fd = fds[1], .event_loop = loop, .conn = conn };

    var body: wire.Writer = .{ .allocator = t.allocator };
    defer body.deinit();
    const greeting = try peer.take("Hello");
    try body.string(":1.42");
    try peer.reply(greeting.serial, "org.freedesktop.DBus", "s", &body);
    try t.expect(tray.service != null);
    body.bytes.clearRetainingCapacity();
    try body.string("/Item");
    try peer.send(.method_call, .{ .sender = ":1.7", .destination = ":1.42", .path = "/StatusNotifierWatcher", .interface = "org.kde.StatusNotifierWatcher", .member = "RegisterStatusNotifierItem", .signature = "s" }, &body);
    const resolve = try peer.take("GetNameOwner");
    body.bytes.clearRetainingCapacity();
    try body.string(":1.7");
    try peer.reply(resolve.serial, "org.freedesktop.DBus", "s", &body);
    const get = try peer.take("GetAll");
    body.bytes.clearRetainingCapacity();
    const props = try body.beginArray(8);
    try body.alignTo(8);
    try body.string("Status");
    try body.variant("s");
    try body.string("Active");
    try body.alignTo(8);
    try body.string("IconPixmap");
    try body.variant("a(iiay)");
    const pixmaps = try body.beginArray(8);
    try body.alignTo(8);
    try body.int(i32, 1);
    try body.int(i32, 1);
    const pixels = try body.beginArray(1);
    try body.raw(&.{ 255, 0, 255, 0 });
    try body.endArray(pixels);
    try body.endArray(pixmaps);
    try body.alignTo(8);
    try body.string("Menu");
    try body.variant("o");
    try body.objectPath("/Menu");
    try body.endArray(props);
    try peer.reply(get.serial, ":1.7", "a{sv}", &body);
    try t.expectEqual(@as(usize, 1), tray.service.?.visibleCount());
    tray.authorize(true);
    tray.arrange(false, 44, 20, 36, 36, 32);
    try t.expectEqual(@as(usize, 1), tray.count);
    var surface: [120 * 44]u32 = @splat(0);
    var renderer = ui.paint.Renderer.init(&surface, 120, 44, 1);
    tray.paintIcons(&renderer, null);
    try t.expect(std.mem.indexOfScalar(u32, &surface, 0xff00ff00) != null);

    const bar: Box = .{ .x = 0, .y = 356, .width = 400, .height = 44 };
    const work: Box = .{ .x = 0, .y = 0, .width = 400, .height = 356 };
    _ = tray.motion(40, 378, bar, true);
    try t.expect(tray.button(0x110, true));
    try t.expect(tray.button(0x110, false));
    var activate = try peer.take("Activate");
    try t.expectEqualStrings(":1.7", activate.headers.destination.?);
    try t.expectEqual(@as(i32, 40), try activate.body.int(i32));
    try t.expectEqual(@as(i32, 378), try activate.body.int(i32));
    // Disabling input after a press must not activate on release.
    try t.expect(tray.button(0x110, true));
    tray.authorize(false);
    try t.expect(tray.button(0x110, false));
    try conn.flush();
    var probe: [256]u8 = undefined;
    try t.expect(sys.recv(fds[1], &probe, probe.len, 0) < 0);
    tray.authorize(true);
    try t.expect(tray.button(0x111, true));
    try t.expect(tray.button(0x111, false));
    try t.expect(tray.open());
    const show = try peer.take("AboutToShow");
    body.bytes.clearRetainingCapacity();
    try body.boolean(false);
    try peer.reply(show.serial, ":1.7", "b", &body);
    const layout = try peer.take("GetLayout");
    body.bytes.clearRetainingCapacity();
    try body.uint32(1);
    try body.alignTo(8);
    try body.int(i32, 0);
    const root_props = try body.beginArray(8);
    try body.endArray(root_props);
    const children = try body.beginArray(1);
    try body.variant("(ia{sv}av)");
    try body.alignTo(8);
    try body.int(i32, 23);
    const child_props = try body.beginArray(8);
    try body.alignTo(8);
    try body.string("label");
    try body.variant("s");
    try body.string("Open");
    try body.endArray(child_props);
    const grandchildren = try body.beginArray(1);
    try body.endArray(grandchildren);
    try body.endArray(children);
    try peer.reply(layout.serial, ":1.7", "u(ia{sv}av)", &body);
    tray.layoutMenu(work, bar, .bottom);
    try t.expect(tray.menu_box.width > 0 and tray.menu_box.height > 0);
    try t.expect(tray.menu_box.y + tray.menu_box.height <= work.height);
    const menu_pixels = try t.allocator.alloc(u32, @intCast(tray.menu_box.width * tray.menu_box.height));
    defer t.allocator.free(menu_pixels);
    try t.expect(tray.paintMenu(menu_pixels.ptr));
    try t.expect(std.mem.count(u32, menu_pixels, &.{0}) < menu_pixels.len);
    _ = tray.motion(@as(f64, @floatFromInt(tray.menu_box.x)) + 30, @as(f64, @floatFromInt(tray.menu_box.y)) + 15, bar, true);
    try t.expect(tray.button(0x110, true));
    try t.expect(tray.button(0x110, false));
    var action = try peer.take("Event");
    try t.expectEqualStrings(":1.7", action.headers.destination.?);
    try t.expectEqual(@as(i32, 23), try action.body.int(i32));
    try t.expectEqualStrings("clicked", try action.body.string());
    try t.expect(!tray.open());
    // A disconnect retires the entire native presentation without a stale owner.
    conn.close();
    try t.expect(tray.service == null and tray.count == 0);
}
