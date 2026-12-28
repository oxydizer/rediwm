//! Retained native host for the real NetworkManager model. No subprocess or
//! clipboard path can carry a Wi-Fi password. Rows bind to stable object paths.
const std = @import("std");
const ui = @import("ui");
const config = @import("config");
const network = @import("../network/manager.zig");
const secure = @import("../network/secure_allocator.zig").allocator;
const i18n = @import("i18n");
const c = @import("c_gfx");
const Box = @import("native.zig").Box;
const placement = @import("native_popup.zig");
const model = @import("../network/popup_model.zig");
const Inspection = ui.client_inspection;
const widgets = ui.widgets;
const Rect = widgets.field.Rect;
const Secret = widgets.secret_input.Input;
const cards = @import("../popup_cards.zig");
const Popup = @This();
const width = model.width;
const header = model.header;
const row_h = model.row_height;
/// Reserve only a small inset when the standalone Settings app is absent.
const fallback_inset: f32 = 12;

pub const Mode = enum { wifi, wired };
const Selection = struct {
    path: network.Path,
    ssid: network.Text(32),
    security: network.Security,
    fn of(net: network.Network) Selection {
        return .{ .path = net.path, .ssid = net.ssid, .security = net.security };
    }
    fn matches(self: Selection, net: network.Network) bool {
        return self.security == net.security and std.mem.eql(u8, self.path.slice(), net.path.slice()) and std.mem.eql(u8, self.ssid.slice(), net.ssid.slice());
    }
};
const Wired = struct { path: network.Path, name: network.Text(64), mac: network.Text(64), on: bool };
const Action = union(enum) {
    toggle,
    scan,
    select: Selection,
    hidden,
    ssid,
    security,
    security_option: network.Security,
    password,
    reveal,
    autojoin,
    join,
    cancel,
    disconnect,
    wired: Wired,
    settings,

    fn eql(self: Action, other: Action) bool {
        if (std.meta.activeTag(self) != std.meta.activeTag(other)) return false;
        return switch (self) {
            .select => |target| target.security == other.select.security and std.mem.eql(u8, target.path.slice(), other.select.path.slice()) and std.mem.eql(u8, target.ssid.slice(), other.select.ssid.slice()),
            .security_option => |choice| choice == other.security_option,
            .wired => |target| target.on == other.wired.on and std.mem.eql(u8, target.path.slice(), other.wired.path.slice()) and std.mem.eql(u8, target.name.slice(), other.wired.name.slice()) and std.mem.eql(u8, target.mac.slice(), other.wired.mac.slice()),
            else => true,
        };
    }

    fn fixed(self: Action) bool {
        return self == .toggle or self == .scan or self == .settings;
    }
};
const Hit = struct { action: Action, rect: Rect, enabled: bool = true };

manager: ?*network.Manager = null,
can_change: bool = false,
settings_available: bool = false,
settings_requested: bool = false,
open: bool = false,
mode: Mode = .wifi,
box: Box = .{},
work: Box = .{},
anchor: Box = .{},
position: config.types.TaskbarPosition = .bottom,
factor: f32 = 1,
height: f32 = 0,
content: f32 = 0,
status_h: f32 = 0,
scroll_y: f32 = 0,
hits: [300]Hit = undefined,
hit_count: usize = 0,
pointer: ?[2]f32 = null,
pointer_global: ?[2]f64 = null,
pressed: ?Action = null,
focused: ?Action = null,
selected: ?network.Network = null,
epoch: u64 = 0,
password: ?Secret = null,
hidden: bool = false,
name_bytes: [32]u8 = @splat(0),
name: ?Secret = null,
security: network.Security = .personal,
security_open: bool = false,
revealed: bool = false,
autojoin: bool = true,
error_message: []const u8 = "",
/// The scan map beside the title, and how opaque it is.
tail: placement.Tail = .{},
sonar: model.Sonar = .{},
sonar_opacity: f32 = 0,

/// Use the same private-nested-bus rule as MPRIS; the default system bus is
/// reserved for direct, managed hardware sessions.
pub fn allowed(managed: bool, explicit: bool, address: ?[]const u8, runtime: ?[]const u8) bool {
    return managed or @import("../media/native_service.zig").allowed(false, explicit, address, runtime);
}

pub fn show(self: *Popup, mode: Mode) void {
    self.dismiss();
    self.open = true;
    self.mode = mode;
    self.autojoin = true;
    self.focused = if (mode == .wifi) .toggle else null;
    if (self.manager) |m| {
        self.epoch = m.epoch;
        m.openedFor(mode == .wifi);
    }
}

pub fn dismiss(self: *Popup) void {
    self.clearForm();
    self.open = false;
    self.settings_requested = false;
    self.box = .{};
    self.pressed = null;
    self.focused = null;
    self.pointer = null;
    self.pointer_global = null;
    self.hit_count = 0;
    self.scroll_y = 0;
    self.sonar = .{};
    self.sonar_opacity = 0;
}

/// Fades the scan map out once a scan ends. Only that asks for frames: the
/// map stands still while the scan runs.
pub fn tick(self: *Popup, delay: *c_int) bool {
    if (!self.open or self.mode != .wifi) return false;
    const available = self.wifiEnabled();
    const opacity = self.sonar.sample(available, available and self.manager.?.searching(), ui.anim.nowMs());
    const next = if (self.sonar.shown) opacity else 0;
    if (self.sonar.fading()) delay.* = if (delay.* <= 0) 16 else @min(delay.*, 16);
    defer self.sonar_opacity = next;
    return self.sonar_opacity != next;
}

fn clearForm(self: *Popup) void {
    if (self.password) |*input| {
        input.clear();
        secure.free(input.storage);
    }
    self.password = null;
    if (self.name) |*name| name.clear();
    self.name = null;
    self.hidden = false;
    self.security_open = false;
    self.security = .personal;
    self.pressed = null;
    self.selected = null;
    self.revealed = false;
    self.error_message = "";
}

fn findNetwork(self: *const Popup, path: network.Path) ?network.Network {
    const m = self.manager orelse return null;
    for (m.networks[0..m.count]) |net| if (std.mem.eql(u8, net.path.slice(), path.slice())) return net;
    return null;
}

fn findWired(self: *const Popup, path: network.Path) ?network.Ethernet {
    const m = self.manager orelse return null;
    for (m.ethernet[0..m.ethernet_count]) |eth| if (std.mem.eql(u8, eth.path.slice(), path.slice())) return eth;
    return null;
}

pub fn changed(self: *Popup) void {
    if (!self.open) return;
    const m = self.manager orelse {
        self.clearForm();
        return;
    };
    if (m.epoch != self.epoch) {
        self.epoch = m.epoch;
        self.pressed = null;
        self.focused = null;
        self.clearForm();
    }
    if (!m.available or !m.enabled or !m.hardware or !self.can_change) {
        self.pressed = null;
        self.clearForm();
    }
    if (self.selected) |prior| {
        // A path can be reused after an AP disappears. Never apply credentials
        // to a different logical network because an asynchronous row moved.
        const next = self.findNetwork(prior.path);
        if (next == null or !network.sameNetwork(prior, next.?)) {
            self.clearForm();
            self.pressed = null;
        } else {
            self.selected = next;
            if (next.?.connected) {
                if (self.password) |*input| input.clear();
                self.revealed = false;
            }
        }
    }
}

fn wifiEnabled(self: *const Popup) bool {
    const m = self.manager orelse return false;
    return m.available and m.hardware and m.enabled and m.device.len != 0;
}
fn live(self: *const Popup) bool {
    const m = self.manager orelse return false;
    return self.can_change and m.available and m.conn != null and !m.conn.?.closed;
}
fn usable(self: *const Popup) bool {
    return self.live() and self.wifiEnabled() and !self.manager.?.busy;
}

fn formOf(net: network.Network) model.Form {
    return .{ .security = net.security, .connected = net.connected, .saved = net.saved.len != 0 };
}

fn needsPassword(net: network.Network) bool {
    return model.needsPassword(false, .open, formOf(net));
}

fn formHeight(self: *const Popup) f32 {
    return model.formHeight(self.hidden, self.security, self.security_open, if (self.selected) |net| formOf(net) else null);
}

fn preparePassword(self: *Popup) void {
    if (self.password) |*input| {
        input.clear();
        secure.free(input.storage);
    }
    self.password = null;
    self.revealed = false;
    if (secure.alloc(u8, 128)) |bytes| {
        @memset(bytes, 0);
        self.password = .{ .storage = bytes };
    } else |_| self.error_message = i18n.tr("Unavailable");
}

fn addJoinForm(self: *Popup, y: f32, need_password: bool, saved: bool) void {
    var form_y = y;
    if (need_password) {
        const bounds = rect(28, form_y + 22, 364, 40);
        self.add(.password, bounds, self.usable() and self.password != null);
        if (widgets.field.arrange(bounds, .{ .trailing = .reveal }, ui.theme.shellPalette()).trailing) |eye|
            self.add(.reveal, eye, self.usable() and self.password != null);
        form_y += 72;
    }
    if (!saved) {
        self.add(.autojoin, rect(28, form_y, 230, 28), self.usable());
        form_y += 32;
    }
    self.add(.join, rect(196, form_y, 96, 34), self.usable() and (!need_password or self.password != null));
    self.add(.cancel, rect(306, form_y, 86, 34), true);
}

fn status(self: *const Popup) []const u8 {
    if (self.error_message.len != 0) return self.error_message;
    const m = self.manager orelse return i18n.tr("NetworkManager is unavailable");
    return if (self.mode == .wifi) m.message else m.wired_message;
}

/// Reserve the tail below the fixed footer, never inside its hit region.
fn tailInset(self: *const Popup) f32 {
    return if (!self.tail.top and !ui.theme.shellPalette().popup_blur) self.tail.height else 0;
}

fn footerHeight(self: *const Popup) f32 {
    return if (self.settings_available) model.footer else fallback_inset;
}

fn viewport(self: *const Popup) Rect {
    const body = self.height - self.tailInset();
    const height = if (self.settings_available) model.viewportHeight(body, self.status_h) else body - header - self.status_h - fallback_inset;
    return .{ .x = 12, .y = header, .w = width - 24, .h = @max(0, height) };
}

fn rect(x: f32, y: f32, w: f32, h: f32) Rect {
    return .{ .x = x, .y = y, .w = w, .h = h };
}

fn add(self: *Popup, action: Action, bounds: Rect, enabled: bool) void {
    if (self.hit_count == self.hits.len) return;
    self.hits[self.hit_count] = .{ .action = action, .rect = bounds, .enabled = enabled };
    self.hit_count += 1;
}

pub fn layout(self: *Popup, work: Box, anchor: Box, position: config.types.TaskbarPosition) void {
    const old_box = self.box;
    self.work = work;
    self.anchor = anchor;
    self.position = position;
    self.tail = .on(position, 12);
    self.box = .{};
    self.hit_count = 0;
    self.pointer = null;
    if (!self.open or anchor.width <= 0 or work.width <= 0 or work.height <= 0) return;
    const m = self.manager;
    const count = if (self.mode == .wifi)
        if (self.wifiEnabled()) m.?.count else 0
    else if (m) |backend| backend.ethernet_count else 0;
    const has_status = self.status().len != 0;
    const metrics = model.metrics(work.width, work.height, 0, self.mode == .wifi and self.wifiEnabled(), count, self.formHeight(), 0, has_status, self.scroll_y);
    self.factor = metrics.factor;
    if (self.mode == .wifi) {
        self.content = metrics.content_height;
        self.status_h = metrics.status_height;
    } else {
        // Classic has no Ethernet panel to follow.
        self.content = @max(110, @as(f32, @floatFromInt(count)) * row_h);
        self.status_h = if (has_status) 40 else 0;
    }
    self.height = @min(header + self.content + self.status_h + self.footerHeight() + self.tailInset(), @as(f32, @floatFromInt(@max(1, work.height - 24))) / self.factor);
    self.scroll_y = std.math.clamp(self.scroll_y, 0, @max(0, self.content - self.viewport().h));
    const w: i32 = @max(1, @as(i32, @intFromFloat(@round(width * self.factor))));
    const h: i32 = @max(1, @as(i32, @intFromFloat(@round(self.height * self.factor))));
    self.box = placement.place(work, anchor, position, w, h, .difference);
    self.tail.aim(anchor, self.box, self.factor, width);
    if (!std.meta.eql(old_box, self.box)) self.pressed = null;
    self.rebasePointer();
    if (self.mode == .wifi) {
        const toggle_box = rect(396 - widgets.toggle.width, 35 - widgets.toggle.height / 2, widgets.toggle.width, widgets.toggle.height);
        self.add(.toggle, toggle_box, self.live() and m.?.hardware and !m.?.busy);
        self.add(.scan, rect(258, 17, 76, 36), self.usable() and !m.?.searching());
    }
    var row_y = header - self.scroll_y;
    if (self.mode == .wifi and self.wifiEnabled()) {
        for (m.?.networks[0..count]) |net| {
            self.add(.{ .select = Selection.of(net) }, rect(12, row_y, width - 24, row_h), self.usable());
            row_y += row_h;
            if (self.selected) |selected| if (std.mem.eql(u8, selected.path.slice(), net.path.slice())) {
                if (net.connected) {
                    self.add(.disconnect, rect(220, row_y + 5, 172, 34), self.usable());
                } else if (net.security != .unsupported or net.saved.len != 0) {
                    self.addJoinForm(row_y + 4, needsPassword(net), net.saved.len != 0);
                }
                row_y += self.formHeight();
            };
        }
        if (count == 0) row_y += row_h;
        self.add(.hidden, rect(22, row_y + 10, width - 44, 48), self.usable());
        row_y += 58;
        if (self.hidden) {
            var form_y = row_y + 4;
            self.add(.ssid, rect(28, form_y + 22, 364, 40), self.usable());
            form_y += 70;
            self.add(.security, rect(28, form_y + 22, 364, 34), self.usable());
            form_y += 64;
            if (self.security_open) {
                for ([_]network.Security{ .personal, .sae, .open }) |choice| {
                    self.add(.{ .security_option = choice }, rect(28, form_y, 364, 34), self.usable());
                    form_y += 34;
                }
            }
            self.addJoinForm(form_y, self.security != .open, false);
        }
    } else if (self.mode == .wired and m != null) {
        for (m.?.ethernet[0..count]) |eth| {
            self.add(.{ .wired = .{ .path = eth.path, .name = eth.name, .mac = eth.mac, .on = !eth.active() } }, rect(294, row_y + 15, 102, 34), self.live() and eth.managed and (eth.active() or eth.carrier) and m.?.wired_pending == null);
            row_y += row_h;
        }
    }
    if (self.settings_available) self.add(.settings, model.footerLayout(Rect, self.height - self.tailInset()).button, true);
}

fn hit(self: *const Popup, point: [2]f32) ?Action {
    var i = self.hit_count;
    while (i > 0) {
        i -= 1;
        const entry = self.hits[i];
        if (!entry.enabled or (!entry.action.fixed() and !contains(self.viewport(), point))) continue;
        if (contains(entry.rect, point)) return entry.action;
    }
    return null;
}
fn contains(bounds: Rect, point: [2]f32) bool {
    return point[0] >= bounds.x and point[0] < bounds.x + bounds.w and point[1] >= bounds.y and point[1] < bounds.y + bounds.h;
}

pub fn motion(self: *Popup, x: f64, y: f64, inside: bool) bool {
    if (!self.open) return false;
    const before = if (self.pointer) |point| self.hit(point) else null;
    self.pointer_global = if (inside) .{ x, y } else null;
    self.rebasePointer();
    const after = if (self.pointer) |point| self.hit(point) else null;
    return !same(before, after);
}

fn rebasePointer(self: *Popup) void {
    self.pointer = null;
    const p = self.pointer_global orelse return;
    if (!self.box.contains(p[0], p[1])) return;
    self.pointer = .{ @as(f32, @floatCast(p[0] - @as(f64, @floatFromInt(self.box.x)))) / self.factor, @as(f32, @floatCast(p[1] - @as(f64, @floatFromInt(self.box.y)))) / self.factor };
}

fn same(a: ?Action, b: ?Action) bool {
    return if (a) |first| if (b) |second| first.eql(second) else false else b == null;
}

pub fn button(self: *Popup, down: bool) void {
    if (!self.open) return;
    const point = self.pointer orelse {
        if (down) self.dismiss();
        self.pressed = null;
        return;
    };
    const target = self.hit(point);
    if (down) {
        self.pressed = target;
        return;
    }
    const prior = self.pressed;
    self.pressed = null;
    if (prior != null and same(prior, target)) self.activate(prior.?);
}

fn activate(self: *Popup, action: Action) void {
    if (!self.open) return;
    // Settings owns its own NetworkManager connection. Its page can open
    // even when the popup's service is unavailable.
    if (action == .settings) {
        if (self.settings_available) self.settings_requested = true;
        return;
    }
    const m = self.manager orelse return;
    if (m.epoch != self.epoch) return;
    self.focused = action;
    switch (action) {
        .settings => unreachable,
        .toggle => if (self.live() and m.hardware and !m.busy) {
            self.clearForm();
            m.toggle();
        },
        .scan => if (self.usable()) m.scan(),
        .select => |target| if (self.usable()) {
            const net = self.findNetwork(target.path) orelse return;
            if (!target.matches(net)) return;
            const same_row = if (self.selected) |selected| target.matches(selected) else false;
            self.clearForm();
            if (!same_row) {
                self.selected = net;
                if (needsPassword(net)) {
                    self.preparePassword();
                    self.focused = .password;
                }
            }
        },
        .hidden => if (self.usable()) {
            const was_open = self.hidden;
            self.clearForm();
            if (!was_open) {
                self.hidden = true;
                self.name = .{ .storage = &self.name_bytes };
                self.preparePassword();
                self.focused = .ssid;
            }
        },
        .ssid, .password => {},
        .security => if (self.hidden and self.usable()) {
            self.security_open = !self.security_open;
        },
        .security_option => |choice| if (self.hidden and self.usable()) {
            self.security = choice;
            self.security_open = false;
            self.error_message = "";
            if (choice != .open) {
                self.preparePassword();
            } else {
                if (self.password) |*input| {
                    input.clear();
                    secure.free(input.storage);
                }
                self.password = null;
                self.revealed = false;
            }
            self.focused = .security;
        },
        .reveal => self.revealed = !self.revealed,
        .autojoin => self.autojoin = !self.autojoin,
        .cancel => self.clearForm(),
        .join => self.join(),
        .disconnect => if (self.usable()) {
            if (self.selected) |selected| if (self.findNetwork(selected.path)) |net| {
                if (net.connected and network.sameNetwork(net, selected)) m.disconnectWifi();
            };
        },
        .wired => |target| if (self.live()) {
            const eth = self.findWired(target.path) orelse return;
            if (eth.active() != target.on and std.mem.eql(u8, eth.name.slice(), target.name.slice()) and std.mem.eql(u8, eth.mac.slice(), target.mac.slice())) m.setEthernet(target.path, target.on);
        },
    }
    self.layout(self.work, self.anchor, self.position);
    self.ensureFocusVisible();
}

fn join(self: *Popup) void {
    if (!self.usable()) return;
    const net = if (self.hidden) blk: {
        const input = self.name orelse return;
        if (input.len == 0) {
            self.error_message = i18n.tr("Enter a network name.");
            self.focused = .ssid;
            return;
        }
        break :blk network.Network{ .ssid = .init(input.value()), .security = self.security };
    } else blk: {
        const prior = self.selected orelse return;
        const current = self.findNetwork(prior.path) orelse return;
        if (!network.sameNetwork(prior, current) or current.connected) return;
        break :blk current;
    };
    const password = if (self.password) |*input| input.value() else "";
    if (network.joinError(net, password)) |message| {
        self.error_message = message;
        self.focused = if (net.ssid.len == 0) .ssid else .password;
        return;
    }
    self.error_message = "";
    self.manager.?.join(net, password, self.autojoin, self.hidden);
    if (self.password) |*input| input.clear();
    self.revealed = false;
    if (self.hidden and self.manager.?.busy) self.clearForm();
}

pub fn scroll(self: *Popup, delta: f32) bool {
    if (!self.open or self.pointer == null) return false;
    const old = self.scroll_y;
    self.scroll_y = std.math.clamp(old + delta, 0, @max(0, self.content - self.viewport().h));
    if (old == self.scroll_y) return false;
    self.pressed = null;
    self.layout(self.work, self.anchor, self.position);
    return true;
}

fn ensureFocusVisible(self: *Popup) void {
    const target = self.focused orelse return;
    if (target.fixed()) return;
    const area = self.viewport();
    for (self.hits[0..self.hit_count]) |entry| if (entry.action.eql(target)) {
        const old = self.scroll_y;
        if (entry.rect.y < area.y) self.scroll_y += entry.rect.y - area.y;
        if (entry.rect.y + entry.rect.h > area.y + area.h) self.scroll_y += entry.rect.y + entry.rect.h - area.y - area.h;
        if (self.scroll_y != old) self.layout(self.work, self.anchor, self.position);
        return;
    };
}

fn navigate(self: *Popup, backwards: bool) void {
    if (self.hit_count == 0) return;
    var i: usize = if (backwards) 0 else self.hit_count - 1;
    if (self.focused) |action| for (self.hits[0..self.hit_count], 0..) |entry, index| {
        if (entry.action.eql(action)) {
            i = index;
            break;
        }
    };
    for (0..self.hit_count) |_| {
        i = (i + if (backwards) self.hit_count - 1 else @as(usize, 1)) % self.hit_count;
        if (self.hits[i].enabled) {
            self.focused = self.hits[i].action;
            self.ensureFocusVisible();
            return;
        }
    }
}

pub fn key(self: *Popup, sym: u32, utf8: []const u8, ctrl: bool, shift: bool, alt: bool) void {
    if (sym == c.XKB_KEY_Escape) return self.dismiss();
    if (sym == c.XKB_KEY_Tab or sym == c.XKB_KEY_ISO_Left_Tab) return self.navigate(shift or sym == c.XKB_KEY_ISO_Left_Tab);
    if (self.focused) |action| {
        if (sym == c.XKB_KEY_Return or sym == c.XKB_KEY_KP_Enter) {
            if (action == .password or action == .ssid) self.join() else self.activate(action);
            self.layout(self.work, self.anchor, self.position);
            return;
        }
        if (action == .password or action == .ssid) {
            const input = if (action == .password) if (self.password) |*secret| secret else return else if (self.name) |*name| name else return;
            if (!self.usable()) return;
            if (ctrl) {
                if (sym == c.XKB_KEY_u or sym == c.XKB_KEY_U) input.clear();
            } else if (!alt) switch (sym) {
                c.XKB_KEY_BackSpace => input.backspace(),
                c.XKB_KEY_Delete => input.delete(),
                c.XKB_KEY_Left => input.left(),
                c.XKB_KEY_Right => input.right(),
                c.XKB_KEY_Home => input.cursor = 0,
                c.XKB_KEY_End => input.cursor = input.len,
                else => _ = input.insert(utf8),
            };
            self.error_message = "";
            return;
        }
        if (sym == c.XKB_KEY_space) return self.activate(action);
    }
    if (sym == c.XKB_KEY_Up or sym == c.XKB_KEY_Down) self.navigate(sym == c.XKB_KEY_Up);
}

pub fn keyRepeats(self: *const Popup, sym: u32, text: []const u8, ctrl: bool, alt: bool) bool {
    if (!self.usable() or ctrl or alt or (!same(self.focused, .password) and !same(self.focused, .ssid))) return false;
    return switch (sym) {
        c.XKB_KEY_BackSpace, c.XKB_KEY_Delete, c.XKB_KEY_Left, c.XKB_KEY_Right => true,
        else => text.len > 0 and text[0] >= ' ' and text[0] != 127,
    };
}

fn securityLabel(choice: network.Security) []const u8 {
    return switch (choice) {
        .open => i18n.tr("Open"),
        .sae => i18n.tr("WPA3 Personal"),
        else => i18n.tr("WPA2 / WPA3 Personal"),
    };
}

fn highlighted(self: *const Popup, action: Action) bool {
    return if (self.focused) |focused| focused.eql(action) else false;
}

fn hovered(self: *const Popup, action: Action) bool {
    const p = self.pointer orelse return false;
    return if (self.hit(p)) |target| target.eql(action) else false;
}

fn buttonLook(self: *const Popup, entry: Hit) widgets.button.State {
    return .{
        .focused = self.highlighted(entry.action),
        .pointer = if (!entry.enabled) .disabled else if (same(self.pressed, entry.action) and self.hovered(entry.action)) .press else if (self.hovered(entry.action)) .hover else .idle,
    };
}

fn label(renderer: *ui.paint.Renderer, bounds: Rect, value: []const u8, size: f32, color: [4]f32, bold: bool) void {
    renderer.drawText(bounds.x, bounds.y, bounds.w, bounds.h, .{ .content = value, .font_size = size, .color = color, .weight = if (bold) 700 else 400 });
}

pub fn paint(self: *Popup, ptr: [*c]u32) bool {
    if (!self.open or self.box.width <= 0 or self.box.height <= 0) return false;
    const pixels = ptr[0..@intCast(self.box.width * self.box.height)];
    @memset(pixels, 0);
    var r = ui.paint.Renderer.init(pixels, self.box.width, self.box.height, self.factor);
    const palette = ui.theme.shellPalette();
    r.palette = palette;
    const card_t = cards.cardPalette(palette);
    self.tail.paint(&r, width, self.height);
    label(&r, rect(24, 14, 180, 42), if (self.mode == .wifi) i18n.tr("Wi-Fi") else i18n.tr("Ethernet"), 23, palette.window_fg, true);
    const m = self.manager;
    if (self.mode == .wifi and self.wifiEnabled() and self.sonar_opacity > 0) {
        // Sonar writes premultiplied pixels into a transparent layer.
        // Use its settled map on service updates without a sweep timer.
        const sonar = @import("../network/sonar.zig");
        const side = 48;
        var layer: [side * side]u32 = @splat(0);
        var map = ui.paint.Renderer.init(&layer, side, side, side / sonar.size);
        sonar.paint(&map, m.?.networks[0..m.?.count], null);
        if (self.sonar_opacity < 1) for (&layer) |*pixel| {
            for (std.mem.asBytes(pixel)) |*channel| channel.* = @intFromFloat(@round(@as(f32, @floatFromInt(channel.*)) * self.sonar_opacity));
        };
        const inset = (sonar.size - side) / 2;
        r.drawImageSmooth(100 + inset, 8 + inset, side, side, 0, .{ .pixels = &layer, .width = side, .height = side });
    }
    for (self.hits[0..self.hit_count]) |entry| switch (entry.action) {
        .toggle => widgets.toggle.paint(&r, entry.rect, .{ .style = .settings, .on = if (m) |manager| manager.enabled else false, .focused = self.highlighted(.toggle), .disabled = !entry.enabled }),
        .scan => widgets.button.paint(&r, entry.rect, .{ .variant = .ghost, .leading_icon = .refresh, .label = i18n.tr("Scan") }, self.buttonLook(entry)),
        .settings => {
            const separator = model.footerLayout(Rect, self.height - self.tailInset()).separator;
            r.fillRect(separator.x, separator.y, separator.w, separator.h, .{ .color = palette.border });
            widgets.button.paint(&r, entry.rect, .{ .variant = .ghost, .leading_icon = .settings, .label = i18n.tr("Network Settings"), .alignment = .left }, self.buttonLook(entry));
        },
        else => {},
    };
    r.fillRect(20, 65, width - 40, 1, .{ .color = palette.border });
    r.clip = self.viewport();
    if (self.mode == .wifi) {
        if (!self.wifiEnabled()) {
            const message = if (m) |backend| if (!backend.available) i18n.tr("NetworkManager is unavailable") else if (!backend.hardware) i18n.tr("Wi-Fi is disabled by the hardware switch") else if (!backend.enabled) i18n.tr("Wi-Fi is turned off") else i18n.tr("No Wi-Fi adapter found") else i18n.tr("NetworkManager is unavailable");
            r.drawIcon(190, header + 16, 32, 32, .{ .id = .wifi, .color = palette.window_dim });
            label(&r, rect(28, header + 55, width - 56, 36), message, 13, palette.window_dim, false);
        } else if (m.?.count == 0) {
            label(&r, rect(28, header, width - 56, row_h), if (m.?.searching()) i18n.tr("Searching for networks…") else i18n.tr("No networks found. Try reopening to scan again."), 12, palette.window_dim, false);
        }
    } else if (m == null or !m.?.available or m.?.ethernet_count == 0) {
        r.drawIcon(190, header + 16, 32, 32, .{ .id = .ethernet, .color = palette.window_dim });
        label(&r, rect(28, header + 55, width - 56, 36), if (m == null or !m.?.available) i18n.tr("NetworkManager is unavailable") else i18n.tr("No Ethernet adapters found"), 13, palette.window_dim, false);
    }
    for (self.hits[0..self.hit_count]) |entry| {
        const bounds = entry.rect;
        if (entry.action.fixed()) continue;
        if (bounds.y + bounds.h < header or bounds.y >= self.viewport().y + self.viewport().h) continue;
        switch (entry.action) {
            .select => |target| {
                const net = self.findNetwork(target.path) orelse continue;
                if (!target.matches(net)) continue;
                const selected = if (self.selected) |value| target.matches(value) else false;
                if (palette.popup_card_bg != null) cards.card(&r, 16, bounds.y + 3, width - 32, row_h - 6);
                if (selected or net.connected or self.hovered(entry.action) or self.highlighted(entry.action))
                    r.fillRect(16, bounds.y + 3, width - 32, row_h - 6, .{ .color = card_t.surface_hover, .radius = 5 });
                if (net.connected or selected) r.fillRect(19, bounds.y + 16, 3, row_h - 32, .{ .color = palette.accent, .radius = 1 });
                @import("../network/row_view.zig").wifi(&r, net, bounds.y, selected, card_t);
                if (selected and net.security == .unsupported and net.saved.len == 0)
                    label(&r, rect(28, bounds.y + row_h + 4, 364, 48), i18n.tr("Configure this network with a network tool"), 12, palette.window_dim, false);
            },
            .hidden => widgets.button.paint(&r, bounds, .{ .variant = .ghost, .label = i18n.tr("Join Hidden Network"), .leading_icon = .plus, .trailing_icon = if (self.hidden) .chevron_up else .chevron_down }, self.buttonLook(entry)),
            .ssid => if (self.name) |*input| {
                label(&r, rect(28, bounds.y - 22, 360, 20), i18n.tr("Network Name (SSID)"), 12, palette.window_dim, false);
                _ = widgets.field.paintSecret(&r, bounds, .{}, .{ .focused = self.highlighted(.ssid), .disabled = !entry.enabled, .revealed = true }, input, i18n.tr("Enter network name"));
            },
            .security => {
                label(&r, rect(28, bounds.y - 22, 360, 20), i18n.tr("Security"), 12, palette.window_dim, false);
                widgets.button.paint(&r, bounds, .{ .label = securityLabel(self.security), .trailing_icon = if (self.security_open) .chevron_up else .chevron_down }, self.buttonLook(entry));
            },
            .security_option => |choice| {
                var look = self.buttonLook(entry);
                look.selected = choice == self.security;
                widgets.button.paint(&r, bounds, .{ .variant = .ghost, .label = securityLabel(choice) }, look);
            },
            .password => if (self.password) |*input| {
                label(&r, rect(28, bounds.y - 22, 360, 20), i18n.tr("Password"), 12, palette.window_dim, false);
                _ = widgets.field.paintSecret(&r, bounds, .{ .trailing = .reveal }, .{
                    .focused = self.highlighted(.password),
                    .disabled = !entry.enabled,
                    .revealed = self.revealed,
                    .trailing_focused = self.highlighted(.reveal),
                }, input, if (self.selected != null and self.selected.?.saved.len != 0) i18n.tr("Leave blank to use saved password") else i18n.tr("Enter password"));
            },
            .reveal => {},
            .autojoin => widgets.checkbox.paint(&r, bounds, i18n.tr("Auto-join this network"), .{ .checked = self.autojoin, .focused = self.highlighted(.autojoin), .disabled = !entry.enabled }),
            .join => widgets.button.paint(&r, bounds, .{ .variant = .primary, .label = i18n.tr("Join") }, self.buttonLook(entry)),
            .cancel => widgets.button.paint(&r, bounds, .{ .label = i18n.tr("Cancel") }, self.buttonLook(entry)),
            .disconnect => widgets.button.paint(&r, bounds, .{ .label = i18n.tr("Disconnect") }, self.buttonLook(entry)),
            .wired => |target| {
                const eth = self.findWired(target.path) orelse continue;
                const row_y = bounds.y - 15;
                if (palette.popup_card_bg != null) cards.card(&r, 16, row_y + 3, width - 32, row_h - 6);
                r.drawIcon(30, row_y + 18, 28, 28, .{ .id = .ethernet, .color = if (eth.connected()) palette.accent else card_t.window_dim });
                label(&r, rect(78, row_y + 8, 200, 26), eth.name.slice(), 16, card_t.window_fg, false);
                label(&r, rect(78, row_y + 34, 200, 22), eth.status(), 12, card_t.window_dim, false);
                widgets.button.paint(&r, bounds, .{ .label = if (target.on) i18n.tr("Connect") else i18n.tr("Disconnect") }, self.buttonLook(entry));
            },
            else => {},
        }
    }
    r.clip = null;
    const area = self.viewport();
    const strip = widgets.scrollbar.gutter(ui.theme.global.scrollbar_width);
    if (widgets.scrollbar.Geometry.compute(.vertical, .{ .x = width - strip, .y = header, .w = strip, .h = area.h }, area.h, self.content, self.scroll_y)) |geometry|
        widgets.scrollbar.paint(&r, widgets.scrollbar.look(geometry, .{}, ui.theme.global.scrollbar_width, palette));
    if (self.status_h > 0) label(&r, rect(28, area.y + area.h, width - 56, self.status_h), self.status(), 12, if (m != null and (m.?.busy or m.?.wired_pending != null)) palette.window_dim else palette.danger, false);
    return true;
}

pub fn snapshot(self: *const Popup, mem: std.mem.Allocator) ?Inspection.MenuState {
    if (!self.open or self.box.width <= 0) return null;
    var rows: std.ArrayList(Inspection.MenuRow) = .empty;
    for (self.hits[0..self.hit_count]) |entry| {
        var bounds = entry.rect;
        if (!entry.action.fixed()) {
            const visible = self.viewport();
            const bottom = @min(bounds.y + bounds.h, visible.y + visible.h);
            bounds.y = @max(bounds.y, visible.y);
            bounds.h = bottom - bounds.y;
            if (bounds.h <= 0) continue;
        }
        const id = switch (entry.action) {
            .select => |target| std.fmt.allocPrint(mem, "wifi/network{s}", .{target.path.slice()}) catch return null,
            .wired => |target| std.fmt.allocPrint(mem, "wired/device{s}", .{target.path.slice()}) catch return null,
            .security_option => |choice| std.fmt.allocPrint(mem, "wifi/security/{s}", .{@tagName(choice)}) catch return null,
            .settings => if (self.mode == .wifi) "wifi/settings" else "wired/settings",
            else => std.fmt.allocPrint(mem, "wifi/{s}", .{@tagName(entry.action)}) catch return null,
        };
        rows.append(mem, .{ .id = id, .rect = .{
            .x = @as(f64, @floatFromInt(self.box.x)) + bounds.x * self.factor,
            .y = @as(f64, @floatFromInt(self.box.y)) + bounds.y * self.factor,
            .w = bounds.w * self.factor,
            .h = bounds.h * self.factor,
        }, .enabled = entry.enabled }) catch return null;
    }
    return .{ .kind = if (self.mode == .wifi) "wifi" else "wired", .rows = rows.items };
}

test "native network view only accepts a managed seat or explicitly isolated nested bus" {
    try std.testing.expect(allowed(true, false, null, null));
    try std.testing.expect(!allowed(false, false, "unix:path=/tmp/inner/bus", "/tmp/inner"));
    try std.testing.expect(!allowed(false, true, "unix:path=/run/dbus/system_bus_socket", "/tmp/inner"));
    try std.testing.expect(allowed(false, true, "unix:path=/tmp/inner/bus", "/tmp/inner"));
}

test "native network view confirms stable identity, masks credentials, and sends real isolated join requests" {
    const t = std.testing;
    const wl = @import("wayland").server.wl;
    const dbus = @import("dbus");
    const sys = std.posix.system;
    const Noop = struct {
        fn presence(_: *anyopaque, _: config.taskbar_items.Presence) void {}
        fn offline(_: *anyopaque, _: bool) void {}
        fn refresh(_: *anyopaque) void {}
        fn interested(_: *anyopaque) bool {
            return true;
        }
    };
    const display = try wl.Server.create();
    defer display.destroy();
    var context: u8 = 0;
    const m = try t.allocator.create(network.Manager);
    defer t.allocator.destroy(m);
    m.* = .{ .port = .{ .loop = display.getEventLoop(), .env = undefined, .context = &context, .presenceChanged = Noop.presence, .offlineChanged = Noop.offline, .refresh = Noop.refresh, .interested = Noop.interested } };
    var fds: [2]c_int = undefined;
    if (sys.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC, 0, &fds) != 0) return error.SocketFailed;
    defer _ = sys.close(fds[1]);
    m.conn = try dbus.Connection.adoptAuthenticated(std.heap.c_allocator, m.port.loop, fds[0], false);
    defer {
        m.closing = true;
        if (m.join_timer) |timer| timer.remove();
        if (m.wired_timer) |timer| timer.remove();
        m.conn.?.destroy();
    }
    m.conn.?.unique_name = try std.heap.c_allocator.dupe(u8, ":1.8");
    m.owner.set(":1.7");
    m.available = true;
    m.enabled = true;
    m.device.set("/org/freedesktop/NetworkManager/Devices/1");
    const path = network.Path.init("/org/freedesktop/NetworkManager/AccessPoint/2");
    const original: network.Network = .{ .path = path, .ssid = .init("Fixture Wi-Fi"), .security = .personal, .strength = 80 };
    m.networks[0] = original;
    m.count = 1;
    var popup: Popup = .{ .manager = m, .can_change = true, .open = true };
    defer popup.dismiss();
    const work: Box = .{ .width = 900, .height = 650 };
    const anchor: Box = .{ .x = 800, .y = 650, .width = 36, .height = 36 };
    popup.layout(work, anchor, .bottom);
    {
        const raster = try t.allocator.alloc(u32, @intCast(popup.box.width * popup.box.height));
        defer t.allocator.free(raster);
        const center: usize = @intCast(35 * popup.box.width + 127);
        try t.expect(popup.paint(raster.ptr));
        const idle = raster[center];
        // The map stands still during a scan, then fades over 300 ms.
        const clock = ui.anim.override_ms;
        defer ui.anim.override_ms = clock;
        ui.anim.override_ms = 1000;
        var delay: c_int = 0;
        m.scanning = true;
        try t.expect(popup.tick(&delay) and !popup.tick(&delay));
        try t.expectEqual(@as(c_int, 0), delay);
        try t.expect(popup.paint(raster.ptr));
        const scanning = raster[center];
        try t.expect(idle != scanning);
        m.scanning = false;
        try t.expect(!popup.tick(&delay));
        try t.expectEqual(@as(c_int, 16), delay);
        ui.anim.override_ms = 1150;
        try t.expect(popup.tick(&delay));
        try t.expectEqual(@as(f32, 0.5), popup.sonar_opacity);
        try t.expect(popup.paint(raster.ptr));
        try t.expect(raster[center] != idle and raster[center] != scanning);
        ui.anim.override_ms = 1300;
        delay = 0;
        try t.expect(popup.tick(&delay) and !popup.tick(&delay));
        try t.expectEqual(@as(c_int, 0), delay);
        try t.expect(popup.paint(raster.ptr));
        try t.expectEqual(idle, raster[center]);
    }
    const pointer_x = @as(f64, @floatFromInt(popup.box.x)) + 80 * popup.factor;
    const pointer_y = @as(f64, @floatFromInt(popup.box.y)) + (header + 20) * popup.factor;
    _ = popup.motion(pointer_x, pointer_y, true);
    popup.button(true);
    // The same AP path can now refer to a different SSID. A click already
    // underway cannot select the replacement or pass credentials to it.
    m.networks[0].ssid.set("Replacement");
    popup.layout(work, anchor, .bottom);
    popup.button(false);
    try t.expect(popup.selected == null);
    m.networks[0] = original;
    popup.layout(work, anchor, .bottom);
    _ = popup.motion(pointer_x, pointer_y, true);
    popup.button(true);
    popup.button(false);
    try t.expect(popup.selected != null and popup.password != null);
    popup.key(c.XKB_KEY_a, "example-password", false, false, false);
    try t.expectEqualStrings("example-password", popup.password.?.value());
    try t.expect(!popup.revealed);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const menu = popup.snapshot(arena.allocator()).?;
    for (menu.rows) |row| try t.expect(std.mem.indexOf(u8, row.id, "example-password") == null);
    const pixels = try t.allocator.alloc(u32, @intCast(popup.box.width * popup.box.height));
    defer t.allocator.free(pixels);
    try t.expect(popup.paint(pixels.ptr));
    try t.expect(pixels[pixels.len / 2 + @as(usize, @intCast(@divTrunc(popup.box.width, 2)))] != 0);
    popup.key(c.XKB_KEY_Return, "", false, false, false);
    try t.expect(m.busy);
    try t.expectEqual(@as(usize, 0), popup.password.?.len);
    for (popup.password.?.storage) |byte| try t.expectEqual(@as(u8, 0), byte);
    try m.conn.?.flush();
    var buf: [16384]u8 = undefined;
    const n = sys.recv(fds[1], &buf, buf.len, 0);
    try t.expect(n > 0);
    const request = try dbus.wire.decode(buf[0..@intCast(n)]);
    try t.expectEqualStrings("AddAndActivateConnection", request.headers.member.?);
    try t.expectEqualStrings("a{sa{sv}}oo", request.headers.signature);
    try t.expect(std.mem.indexOf(u8, buf[0..@intCast(n)], "example-password") != null);
    // Revoking active-seat authorization retires selected credentials.
    popup.can_change = false;
    popup.changed();
    try t.expect(popup.password == null and popup.selected == null);
    popup.key(c.XKB_KEY_Escape, "", false, false, false);
    try t.expect(!popup.open);
    // Hidden join uses a typed SSID, explicit security, and the wildcard
    // access-point path. Never substitute the last visible AP.
    m.busy = false;
    m.joining = null;
    popup.can_change = true;
    popup.open = true;
    popup.mode = .wifi;
    popup.layout(work, anchor, .bottom);
    popup.activate(.hidden);
    try t.expect(popup.hidden and popup.name != null and popup.password != null);
    popup.key(c.XKB_KEY_Return, "", false, false, false);
    try t.expect(!m.busy and popup.error_message.len != 0);
    popup.key(c.XKB_KEY_h, "Hidden Fixture", false, false, false);
    popup.activate(.security);
    try t.expect(popup.security_open);
    var options_count: usize = 0;
    for (popup.hits[0..popup.hit_count]) |entry| if (entry.action == .security_option) {
        options_count += 1;
    };
    try t.expectEqual(@as(usize, 3), options_count);
    const hidden_pixels = try t.allocator.alloc(u32, @intCast(popup.box.width * popup.box.height));
    defer t.allocator.free(hidden_pixels);
    try t.expect(popup.paint(hidden_pixels.ptr));
    popup.activate(.{ .security_option = .open });
    try t.expect(popup.password == null and popup.security == .open);
    popup.activate(.security);
    popup.activate(.{ .security_option = .sae });
    try t.expect(popup.password != null and popup.security == .sae);
    popup.activate(.password);
    popup.key(c.XKB_KEY_h, "hidden-fixture-key", false, false, false);
    popup.key(c.XKB_KEY_Return, "", false, false, false);
    try t.expect(m.busy and !popup.hidden and popup.password == null and popup.name == null);
    for (popup.name_bytes) |byte| try t.expectEqual(@as(u8, 0), byte);
    try m.conn.?.flush();
    const hidden_n = sys.recv(fds[1], &buf, buf.len, 0);
    try t.expect(hidden_n > 0);
    var hidden_request = try dbus.wire.decode(buf[0..@intCast(hidden_n)]);
    try t.expectEqualStrings("AddAndActivateConnection", hidden_request.headers.member.?);
    var sections = try hidden_request.body.array(8);
    var saw_hidden = false;
    var saw_ssid = false;
    var saw_sae = false;
    while (sections.offset < sections.bytes.len) {
        try sections.alignTo(8);
        const section = try sections.string();
        var entries = try sections.array(8);
        while (entries.offset < entries.bytes.len) {
            try entries.alignTo(8);
            const prop_name = try entries.string();
            const signature = try entries.variant();
            if (std.mem.eql(u8, section, "802-11-wireless") and std.mem.eql(u8, prop_name, "hidden")) {
                try t.expectEqualStrings("b", signature);
                try t.expect(try entries.boolean());
                saw_hidden = true;
            } else if (std.mem.eql(u8, section, "802-11-wireless") and std.mem.eql(u8, prop_name, "ssid")) {
                try t.expectEqualStrings("ay", signature);
                const ssid = try entries.array(1);
                try t.expectEqualStrings("Hidden Fixture", ssid.bytes[ssid.offset..]);
                saw_ssid = true;
            } else if (std.mem.eql(u8, section, "802-11-wireless-security") and std.mem.eql(u8, prop_name, "key-mgmt")) {
                try t.expectEqualStrings("s", signature);
                try t.expectEqualStrings("sae", try entries.string());
                saw_sae = true;
            } else try entries.skip(signature);
        }
    }
    try t.expect(saw_hidden and saw_ssid and saw_sae);
    try t.expectEqualStrings(m.device.slice(), try hidden_request.body.objectPath());
    try t.expectEqualStrings("/", try hidden_request.body.objectPath());

    // The wired card sends the existing profile activation, not a fabricated
    // optimistic Ethernet state. Its identity and intended action are pinned.
    m.busy = false;
    m.joining = null;
    m.ethernet_count = 1;
    m.ethernet[0] = .{ .path = .init("/device/eth"), .name = .init("eth0"), .mac = .init("00:11:22:33:44:55"), .state = 30, .managed = true, .carrier = true, .has_profile = true };
    popup.can_change = true;
    popup.open = true;
    popup.mode = .wired;
    popup.layout(work, anchor, .bottom);
    try t.expect(popup.hits[0].enabled);
    popup.activate(popup.hits[0].action);
    try t.expect(m.wired_pending != null and !m.ethernet[0].connected());
    try m.conn.?.flush();
    const wired_n = sys.recv(fds[1], &buf, buf.len, 0);
    try t.expect(wired_n > 0);
    var wired_request = try dbus.wire.decode(buf[0..@intCast(wired_n)]);
    try t.expectEqualStrings("ActivateConnection", wired_request.headers.member.?);
    try t.expectEqualStrings("ooo", wired_request.headers.signature);
    try t.expectEqualStrings("/", try wired_request.body.objectPath());
    try t.expectEqualStrings("/device/eth", try wired_request.body.objectPath());
}

test "native network view opens and sizes its forms as Classic does" {
    const t = std.testing;
    const m = try t.allocator.create(network.Manager);
    defer t.allocator.destroy(m);
    m.* = .{ .port = undefined, .available = true, .enabled = true, .hardware = true, .count = 1 };
    m.device.set("/device/wifi");
    const net: network.Network = .{ .path = .init("/ap/1"), .ssid = .init("Fixture"), .security = .personal };
    m.networks[0] = net;
    var bar: @import("native.zig") = .{ .output = .{ .x = 0, .y = 0, .width = 1000, .height = 900 } };
    defer bar.deinit();
    bar.network_presence = .{ .wifi = true };
    bar.network.manager = m;
    bar.network.open = true;
    for (std.enums.values(config.types.TaskbarPosition)) |position| {
        bar.position = position;
        bar.arrange();
        const box = bar.network.box;
        const work = bar.work;
        const button_box = bar.outputBox(bar.wifi_box);
        try t.expect(box.width == 420);
        switch (position) {
            .top => try t.expectEqual(work.y + 12, box.y),
            .bottom => try t.expectEqual(work.y + work.height - 12, box.y + box.height),
            .left => try t.expectEqual(work.x + 12, box.x),
            .right => try t.expectEqual(work.x + work.width - 12, box.x + box.width),
        }
        if (position.vertical()) {
            try t.expectEqual(std.math.clamp(button_box.y + @divTrunc(button_box.height, 2) - @divTrunc(box.height, 2), work.y, work.y + work.height - box.height), box.y);
        } else {
            // The button is near the corner; the panel stays off the edge.
            try t.expect(button_box.x + 210 > work.width - 12);
            try t.expectEqual(work.x + work.width - 12, box.x + box.width);
        }
    }
    // Every form fits the height Classic gives it.
    const popup = &bar.network;
    var saved = net;
    saved.saved.set("/profile/1");
    var connected = saved;
    connected.connected = true;
    var unsupported = net;
    unsupported.security = .unsupported;
    var open = net;
    open.security = .open;
    const closed = popup.content;
    for ([_]network.Network{ net, saved, connected, unsupported, open }, [_]f32{ 144, 144, 44, 60, 76 }) |shown, height| {
        m.networks[0] = shown;
        popup.selected = shown;
        bar.arrange();
        try t.expectEqual(height, popup.content - closed);
        const form = header - popup.scroll_y + row_h;
        for (popup.hits[0..popup.hit_count]) |entry| switch (entry.action) {
            .password, .autojoin, .join, .cancel, .disconnect => try t.expect(entry.rect.y >= form and entry.rect.y + entry.rect.h <= form + height),
            else => {},
        };
    }
    popup.selected = null;
    popup.hidden = true;
    bar.arrange();
    try t.expectEqual(@as(f32, 292), popup.content - closed);
    for (popup.hits[0..popup.hit_count]) |entry| try t.expect(entry.rect.y + entry.rect.h <= header - popup.scroll_y + popup.content);
    popup.hidden = false;
}

test "native network view arranges and paints wired cards on all taskbar edges" {
    const t = std.testing;
    const m = try t.allocator.create(network.Manager);
    defer t.allocator.destroy(m);
    m.* = .{ .port = undefined, .available = true, .ethernet_count = 1 };
    m.ethernet[0] = .{ .path = .init("/device/eth"), .name = .init("eth0"), .state = 100, .managed = true, .carrier = true };
    var popup: Popup = .{ .manager = m, .open = true, .mode = .wired };
    defer popup.dismiss();
    for (std.enums.values(config.types.TaskbarPosition)) |position| {
        const work: Box = .{ .x = 50, .y = 20, .width = 200, .height = 190 };
        popup.layout(work, .{ .width = 30, .height = 30 }, position);
        try t.expect(popup.box.width > 0 and popup.box.height > 0);
        try t.expect(popup.box.x >= work.x and popup.box.y >= work.y and popup.box.x + popup.box.width <= work.x + work.width and popup.box.y + popup.box.height <= work.y + work.height);
        try t.expectEqual(@as(usize, 1), popup.hit_count);
        try t.expect(!popup.hits[0].enabled);
        const pixels = try t.allocator.alloc(u32, @intCast(popup.box.width * popup.box.height));
        defer t.allocator.free(pixels);
        try t.expect(popup.paint(pixels.ptr));
    }
}
