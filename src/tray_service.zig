//! Shared StatusNotifier host and D-Bus menu protocol. Owns all wire-facing
//! state; compositor hosts only arrange and draw the confirmed items.
const std = @import("std");
const dbus = @import("dbus");
const wire = dbus.wire;
const watcher = "org.kde.StatusNotifierWatcher";
const path = "/StatusNotifierWatcher";
const item_iface = "org.kde.StatusNotifierItem";
const props_iface = "org.freedesktop.DBus.Properties";
const menu_iface = "com.canonical.dbusmenu";
const bus = "org.freedesktop.DBus";
const bus_path = "/org/freedesktop/DBus";
const max_items = 64;
pub const Item = struct {
    id: u64,
    service: []const u8,
    path: []const u8,
    owner: []const u8 = "",
    icon: []const u8 = "",
    icon_theme_path: []const u8 = "",
    attention_icon: []const u8 = "",
    menu: []const u8 = "",
    pixels: []u32 = &.{},
    width: i32 = 0,
    height: i32 = 0,
    attention_pixels: []u32 = &.{},
    attention_width: i32 = 0,
    attention_height: i32 = 0,
    interface: []const u8 = item_iface,
    passive: bool = false,
    attention: bool = false,
    is_menu: bool = false,
    ready: bool = false,
    fetching: bool = false,
    refresh_again: bool = false,

    pub fn deinit(item: *Item, allocator: std.mem.Allocator) void {
        inline for (.{ "service", "path", "owner", "icon", "icon_theme_path", "attention_icon", "menu" }) |field| {
            const string_value = @field(item, field);
            if (string_value.len > 0) allocator.free(string_value);
        }
        if (item.pixels.len > 0) allocator.free(item.pixels);
        if (item.attention_pixels.len > 0) allocator.free(item.attention_pixels);
    }
};

const Request = struct { tray: *Service, id: u64, epoch: u64 = 0 };
pub const Row = struct {
    id: i32,
    label: []const u8,
    enabled: bool = true,
    /// A separator sits above this row.
    separator_before: bool = false,
    submenu: bool = false,
    toggle: bool = false,
    checked: bool = false,
};

pub const Port = struct {
    context: *anyopaque,
    changed: *const fn (*anyopaque) void,
    reset_menu: *const fn (*anyopaque, bool) void,
    rows_changed: *const fn (*anyopaque) void,
};

pub const Service = struct {
    allocator: std.mem.Allocator,
    conn: *dbus.Connection,
    port: ?Port = null,
    items: std.ArrayList(Item) = .empty,
    next_id: u64 = 1,
    generation: u64 = 1,
    host_name: []const u8 = "",
    owns_watcher: bool = false,
    closing: bool = false,
    menu_item: u64 = 0,
    menu_epoch: u64 = 0,
    menu_parent: i32 = 0,
    parents: std.ArrayList(i32) = .empty,
    rows: std.ArrayList(Row) = .empty,
    menu_fetching: bool = false,
    menu_again: bool = false,
    menu_generation: u64 = 0,

    /// The caller must retain this service until the connection is closed
    /// and all pending callbacks have completed, even if attach fails.
    pub fn attach(self: *Service) !void {
        const conn = self.conn;
        self.host_name = try std.fmt.allocPrint(self.allocator, "org.kde.StatusNotifierHost-RediWM-{d}", .{std.c.getpid()});
        _ = try conn.requestName(self.host_name, 4, null, ignoreReply);
        inline for (.{ watcher, "org.freedesktop.StatusNotifierWatcher" }) |iface| {
            try conn.register(.{ .path = path, .interface = iface, .member = "RegisterStatusNotifierItem", .owner = self, .callback = registerItem });
            try conn.register(.{ .path = path, .interface = iface, .member = "RegisterStatusNotifierHost", .owner = self, .callback = registerHost });
        }
        inline for (.{ "Get", "GetAll" }) |member| try conn.register(.{ .path = path, .interface = props_iface, .member = member, .owner = self, .callback = properties });
        _ = try conn.subscribe(.{ .sender = bus, .path = bus_path, .interface = bus, .member = "NameOwnerChanged", .owner = self, .callback = nameChanged }, null, null);
        _ = try conn.subscribe(.{ .interface = "org.freedesktop.StatusNotifierItem", .owner = self, .callback = itemChanged }, null, null);
        _ = try conn.subscribe(.{ .interface = item_iface, .owner = self, .callback = itemChanged }, null, null);
        _ = try conn.subscribe(.{ .interface = props_iface, .member = "PropertiesChanged", .owner = self, .callback = itemChanged }, null, null);
        _ = try conn.subscribe(.{ .interface = menu_iface, .owner = self, .callback = menuChanged }, null, null);
        _ = try conn.subscribe(.{ .interface = watcher, .owner = self, .callback = watcherChanged }, null, null);
        try conn.register(.{ .path = path, .interface = "org.freedesktop.DBus.Introspectable", .member = "Introspect", .owner = self, .callback = introspect });
        _ = try conn.requestName(watcher, 4, self, acquired);
    }

    pub fn deinit(self: *Service) void {
        self.closing = true;
        self.port = null;
        self.closeMenu();
        for (self.items.items) |*item| item.deinit(self.allocator);
        self.items.deinit(self.allocator);
        self.rows.deinit(self.allocator);
        self.parents.deinit(self.allocator);
        if (self.host_name.len > 0) self.allocator.free(self.host_name);
    }

    pub fn changed(self: *Service) void {
        if (self.closing) return;
        self.generation +%= 1;
        if (self.port) |port| port.changed(port.context);
    }

    pub fn find(self: *Service, id: u64) ?*Item {
        for (self.items.items) |*item| if (item.id == id) return item;
        return null;
    }

    pub fn visibleCount(self: *Service) usize {
        var count: usize = 0;
        for (self.items.items) |item| if (item.ready and !item.passive) {
            count += 1;
        };
        return count;
    }

    pub fn visibleItem(self: *Service, index: usize) ?*Item {
        var position: usize = 0;
        for (self.items.items) |*item| {
            if (!item.ready or item.passive) continue;
            if (position == index) return item;
            position += 1;
        }
        return null;
    }

    fn request(self: *Service, id: u64) !*Request {
        const req = try self.allocator.create(Request);
        req.* = .{ .tray = self, .id = id, .epoch = self.menu_epoch };
        return req;
    }

    fn add(self: *Service, service: []const u8, object_path: []const u8) !void {
        if (!wire.validPath(object_path) or service.len == 0) return error.InvalidItem;
        for (self.items.items) |item| if (std.mem.eql(u8, item.service, service) and std.mem.eql(u8, item.path, object_path)) return;
        if (self.items.items.len >= max_items) return error.TooManyItems;
        const service_copy = try self.allocator.dupe(u8, service);
        errdefer self.allocator.free(service_copy);
        const path_copy = try self.allocator.dupe(u8, object_path);
        errdefer self.allocator.free(path_copy);
        const id = self.next_id;
        self.next_id += 1;
        var body: wire.Writer = .{ .allocator = self.allocator };
        defer body.deinit();
        try body.string(service);
        const req = try self.request(id);
        errdefer self.allocator.destroy(req);
        try self.items.append(self.allocator, .{ .id = id, .service = service_copy, .path = path_copy });
        errdefer _ = self.items.pop();
        _ = try self.conn.call(bus, bus_path, bus, "GetNameOwner", "s", &body, req, resolved, 3000);
    }

    fn remove(self: *Service, id: u64) void {
        for (self.items.items, 0..) |*item, i| {
            if (item.id != id) continue;
            if (self.menu_item == id) self.closeMenu();
            if (self.owns_watcher and item.owner.len > 0) self.itemSignal("StatusNotifierItemUnregistered", item);
            item.deinit(self.allocator);
            _ = self.items.orderedRemove(i);
            self.changed();
            return;
        }
    }

    fn itemSignal(self: *Service, member: []const u8, item: *Item) void {
        var body: wire.Writer = .{ .allocator = self.allocator };
        defer body.deinit();
        const full = std.fmt.allocPrint(self.allocator, "{s}{s}", .{ item.service, item.path }) catch return;
        defer self.allocator.free(full);
        body.string(full) catch return;
        self.conn.signal(path, watcher, member, "s", &body) catch {};
        self.conn.signal(path, "org.freedesktop.StatusNotifierWatcher", member, "s", &body) catch {};
    }

    fn refresh(self: *Service, item: *Item) void {
        if (self.closing or item.owner.len == 0) return;
        if (item.fetching) {
            item.refresh_again = true;
            return;
        }
        var body: wire.Writer = .{ .allocator = self.allocator };
        defer body.deinit();
        body.string(item.interface) catch return;
        const req = self.request(item.id) catch return;
        _ = self.conn.call(item.owner, item.path, props_iface, "GetAll", "s", &body, req, gotProperties, 3000) catch {
            self.allocator.destroy(req);
            return;
        };
        item.fetching = true;
    }

    /// Immediate application methods use the confirmed unique item owner.
    /// Return a stable item id when the host should present a D-Bus menu.
    pub fn click(self: *Service, index: usize, button: u32, x: i32, y: i32) ?u64 {
        if (self.closing or self.conn.closed) return null;
        const item = self.visibleItem(index) orelse return null;
        if (button == 0x111 or (button == 0x110 and item.is_menu)) {
            if (item.menu.len > 0 and !std.mem.eql(u8, item.menu, "/")) return item.id;
            self.invoke(item, "ContextMenu", x, y);
        } else if (button == 0x112) {
            self.invoke(item, "SecondaryActivate", x, y);
        } else if (button == 0x110) self.invoke(item, "Activate", x, y);
        return null;
    }

    pub fn openMenu(self: *Service, id: u64) bool {
        if (self.closing or self.conn.closed) return false;
        const item = self.find(id) orelse return false;
        if (!item.ready or item.passive or item.menu.len == 0 or std.mem.eql(u8, item.menu, "/")) return false;
        if (self.menu_item != 0) self.closeMenu();
        self.menu_item = id;
        self.showLevel(0);
        return self.menu_item == id;
    }

    fn invoke(self: *Service, item: *Item, member: []const u8, x: i32, y: i32) void {
        var body: wire.Writer = .{ .allocator = self.allocator };
        defer body.deinit();
        body.int(i32, x) catch return;
        body.int(i32, y) catch return;
        _ = self.conn.call(item.owner, item.path, item.interface, member, "ii", &body, null, null, 3000) catch {};
    }

    pub fn scroll(self: *Service, index: usize, delta: i32, horizontal: bool) void {
        if (self.closing or self.conn.closed) return;
        const item = self.visibleItem(index) orelse return;
        var body: wire.Writer = .{ .allocator = self.allocator };
        defer body.deinit();
        // Wayland axis positive means down; SNI positive means up.
        body.int(i32, 0 -| delta) catch return;
        body.string(if (horizontal) "horizontal" else "vertical") catch return;
        _ = self.conn.call(item.owner, item.path, item.interface, "Scroll", "is", &body, null, null, 3000) catch {};
    }

    pub fn closeMenu(self: *Service) void {
        self.menu_epoch +%= 1;
        self.menu_item = 0;
        self.menu_fetching = false;
        self.menu_again = false;
        self.clearRows();
        self.parents.clearRetainingCapacity();
        if (self.port) |port| port.reset_menu(port.context, true);
    }

    fn clearRows(self: *Service) void {
        for (self.rows.items) |row| self.allocator.free(row.label);
        self.rows.clearRetainingCapacity();
        self.menu_generation +%= 1;
    }

    fn showLevel(self: *Service, parent: i32) void {
        self.menu_epoch +%= 1;
        self.menu_parent = parent;
        self.menu_fetching = false;
        self.menu_again = false;
        self.clearRows();
        if (self.port) |port| port.reset_menu(port.context, false);
        const item = self.find(self.menu_item) orelse return self.closeMenu();
        var body: wire.Writer = .{ .allocator = self.allocator };
        defer body.deinit();
        body.int(i32, parent) catch return self.closeMenu();
        const req = self.request(item.id) catch return self.closeMenu();
        _ = self.conn.call(item.owner, item.menu, menu_iface, "AboutToShow", "i", &body, req, aboutToShow, 3000) catch {
            self.allocator.destroy(req);
            self.fetchMenu();
            return;
        };
    }

    fn fetchMenu(self: *Service) void {
        if (self.closing) return;
        if (self.menu_fetching) {
            self.menu_again = true;
            return;
        }
        const item = self.find(self.menu_item) orelse return self.closeMenu();
        var body: wire.Writer = .{ .allocator = self.allocator };
        defer body.deinit();
        body.int(i32, self.menu_parent) catch return self.closeMenu();
        body.int(i32, 1) catch return self.closeMenu();
        const array = body.beginArray(4) catch return self.closeMenu();
        body.endArray(array) catch return self.closeMenu();
        const req = self.request(item.id) catch return self.closeMenu();
        _ = self.conn.call(item.owner, item.menu, menu_iface, "GetLayout", "iias", &body, req, gotMenu, 3000) catch {
            self.allocator.destroy(req);
            self.closeMenu();
            return;
        };
        self.menu_fetching = true;
    }

    pub fn back(self: *Service) void {
        const parent = self.parents.pop() orelse {
            self.closeMenu();
            return;
        };
        self.showLevel(parent);
    }

    pub fn activateRow(self: *Service, idx: usize, timestamp: u32) void {
        if (self.closing or self.conn.closed) return;
        if (idx >= self.rows.items.len) return;
        const row = self.rows.items[idx];
        if (!row.enabled) return;
        if (row.id == -1) {
            self.back();
            return;
        }
        if (row.submenu) {
            if (self.parents.items.len >= 32) return;
            self.parents.append(self.allocator, self.menu_parent) catch return;
            self.showLevel(row.id);
            return;
        }
        const item = self.find(self.menu_item) orelse return;
        var body: wire.Writer = .{ .allocator = self.allocator };
        defer body.deinit();
        body.int(i32, row.id) catch return;
        body.string("clicked") catch return;
        body.variant("i") catch return;
        body.int(i32, 0) catch return;
        body.uint32(timestamp) catch return;
        _ = self.conn.call(item.owner, item.menu, menu_iface, "Event", "isvu", &body, null, null, 3000) catch {};
        self.closeMenu();
    }
};

fn asTray(owner: ?*anyopaque) *Service {
    return @ptrCast(@alignCast(owner.?));
}
fn asRequest(owner: ?*anyopaque) *Request {
    return @ptrCast(@alignCast(owner.?));
}
fn replace(allocator: std.mem.Allocator, dest: *[]const u8, value: []const u8) !void {
    const next = if (value.len > 0) try allocator.dupe(u8, value) else "";
    if (dest.len > 0) allocator.free(dest.*);
    dest.* = next;
}

fn acquired(owner: ?*anyopaque, conn: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
    const self = asTray(owner);
    var msg = result catch return;
    if (msg.kind != .method_return) return;
    const code = msg.body.uint32() catch return;
    self.owns_watcher = code == 1 or code == 4;
    if (self.owns_watcher) {
        _ = conn.requestName("org.freedesktop.StatusNotifierWatcher", 4, null, ignoreReply) catch {};
        var empty: wire.Writer = .{ .allocator = self.allocator };
        conn.signal(path, watcher, "StatusNotifierHostRegistered", "", &empty) catch {};
    } else {
        var body: wire.Writer = .{ .allocator = self.allocator };
        defer body.deinit();
        body.string(self.host_name) catch return;
        _ = conn.call(watcher, path, watcher, "RegisterStatusNotifierHost", "s", &body, null, null, 3000) catch {};
        body.bytes.clearRetainingCapacity();
        body.string(watcher) catch return;
        body.string("RegisteredStatusNotifierItems") catch return;
        _ = conn.call(watcher, path, props_iface, "Get", "ss", &body, self, existingItems, 3000) catch {};
    }
}

fn existingItems(owner: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
    const self = asTray(owner);
    var msg = result catch return;
    if (msg.kind != .method_return) return;
    const sig = msg.body.variant() catch return;
    if (!std.mem.eql(u8, sig, "as")) return;
    var list = msg.body.array(4) catch return;
    while (list.offset < list.bytes.len) addFull(self, list.string() catch return);
}
fn addFull(self: *Service, full: []const u8) void {
    const slash = std.mem.indexOfScalar(u8, full, '/') orelse return;
    self.add(full[0..slash], full[slash..]) catch {};
}
fn watcherChanged(owner: ?*anyopaque, _: *dbus.Connection, msg: wire.Message) anyerror!void {
    const self = asTray(owner);
    if (self.owns_watcher) return;
    if (std.mem.eql(u8, msg.headers.member.?, "StatusNotifierItemRegistered")) {
        var reader = msg.body;
        addFull(self, try reader.string());
    }
}
fn registerItem(owner: ?*anyopaque, conn: *dbus.Connection, msg: wire.Message) anyerror!void {
    const self = asTray(owner);
    if (!std.mem.eql(u8, msg.headers.signature, "s")) return error.BadSignature;
    var reader = msg.body;
    const service = try reader.string();
    const sender = msg.headers.sender orelse return error.InvalidItem;
    if (service.len == 0 or sender.len == 0 or self.closing) return error.InvalidItem;
    try self.add(if (service[0] == '/') sender else service, if (service[0] == '/') service else "/StatusNotifierItem");
    var empty: wire.Writer = .{ .allocator = self.allocator };
    try conn.reply(msg, "", &empty);
}
fn registerHost(owner: ?*anyopaque, conn: *dbus.Connection, msg: wire.Message) anyerror!void {
    const self = asTray(owner);
    if (!std.mem.eql(u8, msg.headers.signature, "s")) return error.BadSignature;
    var empty: wire.Writer = .{ .allocator = self.allocator };
    try conn.reply(msg, "", &empty);
}
fn property(self: *Service, writer: *wire.Writer, name: []const u8) !void {
    if (std.mem.eql(u8, name, "IsStatusNotifierHostRegistered")) {
        try writer.variant("b");
        try writer.boolean(true);
    } else if (std.mem.eql(u8, name, "ProtocolVersion")) {
        try writer.variant("i");
        try writer.int(i32, 0);
    } else if (std.mem.eql(u8, name, "RegisteredStatusNotifierItems")) {
        try writer.variant("as");
        const array = try writer.beginArray(4);
        for (self.items.items) |item| {
            if (item.owner.len == 0) continue;
            const full = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ item.service, item.path });
            defer self.allocator.free(full);
            try writer.string(full);
        }
        try writer.endArray(array);
    } else return error.UnknownProperty;
}
fn properties(owner: ?*anyopaque, conn: *dbus.Connection, msg: wire.Message) anyerror!void {
    const self = asTray(owner);
    const all = std.mem.eql(u8, msg.headers.member.?, "GetAll");
    if (!std.mem.eql(u8, msg.headers.signature, if (all) "s" else "ss")) return error.BadSignature;
    var reader = msg.body;
    const iface = try reader.string();
    if (!std.mem.eql(u8, iface, watcher) and !std.mem.eql(u8, iface, "org.freedesktop.StatusNotifierWatcher")) return error.UnknownInterface;
    var writer: wire.Writer = .{ .allocator = self.allocator };
    defer writer.deinit();
    if (all) {
        const array = try writer.beginArray(8);
        inline for (.{ "RegisteredStatusNotifierItems", "IsStatusNotifierHostRegistered", "ProtocolVersion" }) |name| {
            try writer.alignTo(8);
            try writer.string(name);
            try property(self, &writer, name);
        }
        try writer.endArray(array);
    } else try property(self, &writer, try reader.string());
    try conn.reply(msg, if (all) "a{sv}" else "v", &writer);
}
fn resolved(owner: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
    const req = asRequest(owner);
    defer req.tray.allocator.destroy(req);
    const self = req.tray;
    if (self.closing) return;
    const item = self.find(req.id) orelse return;
    var msg = result catch {
        self.remove(req.id);
        return;
    };
    if (msg.kind != .method_return) {
        self.remove(req.id);
        return;
    }
    if (!std.mem.eql(u8, msg.headers.sender orelse "", bus) or !std.mem.eql(u8, msg.headers.signature, "s")) {
        self.remove(req.id);
        return;
    }
    const unique = msg.body.string() catch return;
    if (!wire.validUniqueName(unique)) {
        self.remove(req.id);
        return;
    }
    for (self.items.items) |other| {
        if (other.id != item.id and std.mem.eql(u8, other.owner, unique) and std.mem.eql(u8, other.path, item.path)) {
            self.remove(req.id);
            return;
        }
    }
    replace(self.allocator, &item.owner, unique) catch return;
    if (self.owns_watcher) self.itemSignal("StatusNotifierItemRegistered", item);
    self.refresh(item);
}
fn nameChanged(owner: ?*anyopaque, conn: *dbus.Connection, msg: wire.Message) anyerror!void {
    const self = asTray(owner);
    var reader = msg.body;
    const name = try reader.string();
    const old = try reader.string();
    const new = try reader.string();
    if (old.len > 0) {
        var i = self.items.items.len;
        while (i > 0) {
            i -= 1;
            const item = self.items.items[i];
            if (std.mem.eql(u8, item.owner, name) or std.mem.eql(u8, item.service, name)) self.remove(item.id);
        }
    }
    if (std.mem.eql(u8, name, watcher) and new.len == 0 and !self.closing) _ = try conn.requestName(watcher, 4, self, acquired);
}
fn itemChanged(owner: ?*anyopaque, _: *dbus.Connection, msg: wire.Message) anyerror!void {
    const self = asTray(owner);
    for (self.items.items) |*item| if (std.mem.eql(u8, item.owner, msg.headers.sender orelse "") and std.mem.eql(u8, item.path, msg.headers.path orelse "")) self.refresh(item);
}
fn gotProperties(owner: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
    const req = asRequest(owner);
    defer req.tray.allocator.destroy(req);
    const self = req.tray;
    if (self.closing) return;
    const item = self.find(req.id) orelse return;
    item.fetching = false;
    defer if (item.refresh_again) {
        item.refresh_again = false;
        self.refresh(item);
    };
    var msg = result catch return;
    if (msg.kind != .method_return) {
        if (std.mem.eql(u8, msg.headers.sender orelse "", item.owner) and std.mem.eql(u8, item.interface, item_iface) and
            (std.mem.eql(u8, msg.headers.error_name orelse "", "org.freedesktop.DBus.Error.UnknownInterface") or
                std.mem.eql(u8, msg.headers.error_name orelse "", "org.freedesktop.DBus.Error.UnknownMethod")))
        {
            item.interface = "org.freedesktop.StatusNotifierItem";
            self.refresh(item);
        }
        return;
    }
    if (!std.mem.eql(u8, msg.headers.sender orelse "", item.owner) or !std.mem.eql(u8, msg.headers.signature, "a{sv}")) return;
    const old_menu = if (self.menu_item == item.id) self.allocator.dupe(u8, item.menu) catch null else null;
    defer if (old_menu) |previous| self.allocator.free(previous);
    readProperties(self.allocator, item, &msg.body) catch {
        if (self.menu_item == item.id) self.closeMenu();
        return;
    };
    item.ready = true;
    if (self.menu_item == item.id and (item.passive or old_menu == null or !std.mem.eql(u8, old_menu.?, item.menu))) self.closeMenu();
    self.changed();
}
fn readProperties(allocator: std.mem.Allocator, item: *Item, reader: *wire.Reader) !void {
    var entries = try reader.array(8);
    while (entries.offset < entries.bytes.len) {
        try entries.alignTo(8);
        const name = try entries.string();
        const sig = try entries.variant();
        if (std.mem.eql(u8, name, "IconName") and std.mem.eql(u8, sig, "s")) try replace(allocator, &item.icon, try entries.string()) else if (std.mem.eql(u8, name, "IconThemePath") and std.mem.eql(u8, sig, "s")) try replace(allocator, &item.icon_theme_path, try entries.string()) else if (std.mem.eql(u8, name, "AttentionIconName") and std.mem.eql(u8, sig, "s")) try replace(allocator, &item.attention_icon, try entries.string()) else if (std.mem.eql(u8, name, "Menu") and std.mem.eql(u8, sig, "o")) try replace(allocator, &item.menu, try entries.objectPath()) else if (std.mem.eql(u8, name, "ItemIsMenu") and std.mem.eql(u8, sig, "b")) item.is_menu = try entries.boolean() else if (std.mem.eql(u8, name, "Status") and std.mem.eql(u8, sig, "s")) {
            const status = try entries.string();
            item.passive = std.mem.eql(u8, status, "Passive");
            item.attention = std.mem.eql(u8, status, "NeedsAttention");
        } else if (std.mem.eql(u8, name, "IconPixmap") and std.mem.eql(u8, sig, "a(iiay)")) try readPixmap(allocator, item, &entries, false) else if (std.mem.eql(u8, name, "AttentionIconPixmap") and std.mem.eql(u8, sig, "a(iiay)")) try readPixmap(allocator, item, &entries, true) else try entries.skip(sig);
    }
}
fn readPixmap(allocator: std.mem.Allocator, item: *Item, reader: *wire.Reader, attention: bool) !void {
    var pixmaps = try reader.array(8);
    var best: []const u8 = &.{};
    var bw: i32 = 0;
    var bh: i32 = 0;
    while (pixmaps.offset < pixmaps.bytes.len) {
        try pixmaps.alignTo(8);
        const w = try pixmaps.int(i32);
        const h = try pixmaps.int(i32);
        const bytes = try pixmaps.array(1);
        const data = bytes.bytes[bytes.offset..];
        if (w <= 0 or h <= 0 or w > 512 or h > 512 or data.len != @as(usize, @intCast(w)) * @as(usize, @intCast(h)) * 4) continue;
        if (best.len == 0 or @abs(w - 32) < @abs(bw - 32)) {
            best = data;
            bw = w;
            bh = h;
        }
    }
    const pixels = try allocator.alloc(u32, best.len / 4);
    for (pixels, 0..) |*pixel, i| {
        const channels = best[i * 4 ..][0..4]; // SNI is unpremultiplied ARGB in network byte order.
        const a: u32 = channels[0];
        pixel.* = a << 24 | ((@as(u32, channels[1]) * a + 127) / 255) << 16 | ((@as(u32, channels[2]) * a + 127) / 255) << 8 | ((@as(u32, channels[3]) * a + 127) / 255);
    }
    if (attention) {
        if (item.attention_pixels.len > 0) allocator.free(item.attention_pixels);
        item.attention_pixels = pixels;
        item.attention_width = bw;
        item.attention_height = bh;
    } else {
        if (item.pixels.len > 0) allocator.free(item.pixels);
        item.pixels = pixels;
        item.width = bw;
        item.height = bh;
    }
}
fn aboutToShow(owner: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
    const req = asRequest(owner);
    defer req.tray.allocator.destroy(req);
    _ = result catch {};
    if (!req.tray.closing and req.epoch == req.tray.menu_epoch and req.id == req.tray.menu_item) req.tray.fetchMenu();
}
fn menuChanged(owner: ?*anyopaque, _: *dbus.Connection, msg: wire.Message) anyerror!void {
    const self = asTray(owner);
    const item = self.find(self.menu_item) orelse return;
    if (std.mem.eql(u8, item.owner, msg.headers.sender orelse "") and std.mem.eql(u8, item.menu, msg.headers.path orelse "")) self.fetchMenu();
}
fn gotMenu(owner: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
    const req = asRequest(owner);
    defer req.tray.allocator.destroy(req);
    const self = req.tray;
    if (self.closing or req.epoch != self.menu_epoch or req.id != self.menu_item) return;
    self.menu_fetching = false;
    defer if (self.menu_again) {
        self.menu_again = false;
        self.fetchMenu();
    };
    var msg = result catch {
        self.closeMenu();
        return;
    };
    const item = self.find(req.id) orelse return;
    if (msg.kind != .method_return or !std.mem.eql(u8, msg.headers.sender orelse "", item.owner) or !std.mem.eql(u8, msg.headers.signature, "u(ia{sv}av)")) {
        self.closeMenu();
        return;
    }
    parseMenu(self, &msg.body) catch {
        self.closeMenu();
        return;
    };
    if (self.rows.items.len == 0) {
        self.closeMenu();
        return;
    }
    if (self.port) |port| port.rows_changed(port.context);
}
fn parseMenu(self: *Service, reader: *wire.Reader) !void {
    _ = try reader.uint32();
    try reader.alignTo(8);
    _ = try reader.int(i32);
    try reader.skip("a{sv}");
    var children = try reader.array(1);
    self.clearRows();
    if (self.parents.items.len > 0) try self.rows.append(self.allocator, .{ .id = -1, .label = try self.allocator.dupe(u8, "Back") });
    var separated = false;
    while (children.offset < children.bytes.len and self.rows.items.len < 256) {
        const sig = try children.variant();
        if (!std.mem.eql(u8, sig, "(ia{sv}av)")) return error.BadLayout;
        try children.alignTo(8);
        var row: Row = .{ .id = try children.int(i32), .label = "" };
        var label: []const u8 = "";
        var visible = true;
        var separator = false;
        var entries = try children.array(8);
        while (entries.offset < entries.bytes.len) {
            try entries.alignTo(8);
            const name = try entries.string();
            const signature = try entries.variant();
            if (std.mem.eql(u8, name, "label") and std.mem.eql(u8, signature, "s")) {
                label = try entries.string();
            } else if (std.mem.eql(u8, name, "enabled") and std.mem.eql(u8, signature, "b")) {
                row.enabled = try entries.boolean();
            } else if (std.mem.eql(u8, name, "visible") and std.mem.eql(u8, signature, "b")) {
                visible = try entries.boolean();
            } else if (std.mem.eql(u8, name, "type") and std.mem.eql(u8, signature, "s")) {
                separator = std.mem.eql(u8, try entries.string(), "separator");
            } else if (std.mem.eql(u8, name, "children-display") and std.mem.eql(u8, signature, "s")) {
                row.submenu = std.mem.eql(u8, try entries.string(), "submenu");
            } else if (std.mem.eql(u8, name, "toggle-type") and std.mem.eql(u8, signature, "s")) {
                row.toggle = (try entries.string()).len > 0;
            } else if (std.mem.eql(u8, name, "toggle-state") and std.mem.eql(u8, signature, "i")) {
                row.checked = (try entries.int(i32)) == 1;
            } else {
                try entries.skip(signature);
            }
        }
        try children.skip("av");
        if (!visible) continue;
        if (separator) {
            separated = true;
            continue;
        }
        row.separator_before = separated and self.rows.items.len > 0;
        separated = false;
        row.label = try cleanLabel(self.allocator, label);
        errdefer self.allocator.free(row.label);
        try self.rows.append(self.allocator, row);
    }
}
fn cleanLabel(allocator: std.mem.Allocator, label: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < @min(label.len, 4096)) : (i += 1) {
        if (label[i] == '_') {
            if (i + 1 < label.len and label[i + 1] == '_') i += 1 else continue;
        }
        try out.append(allocator, label[i]);
    }
    return out.toOwnedSlice(allocator);
}

fn ignoreReply(_: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
    _ = result catch {};
}

fn introspect(owner: ?*anyopaque, conn: *dbus.Connection, msg: wire.Message) anyerror!void {
    const self = asTray(owner);
    if (msg.headers.signature.len != 0) return error.BadSignature;
    var body: wire.Writer = .{ .allocator = self.allocator };
    defer body.deinit();
    try body.string(@embedFile("tray-watcher.xml"));
    try conn.reply(msg, "s", &body);
}

test "SNI pixmaps use network ARGB and premultiply translucent pixels" {
    var b: wire.Writer = .{ .allocator = std.testing.allocator };
    defer b.deinit();
    const a = try b.beginArray(8);
    try b.alignTo(8);
    try b.int(i32, 2);
    try b.int(i32, 1);
    const bytes = try b.beginArray(1);
    try b.raw(&.{ 128, 255, 64, 0, 0, 255, 255, 255 });
    try b.endArray(bytes);
    try b.endArray(a);
    var r: wire.Reader = .{ .bytes = b.bytes.items };
    var item: Item = .{ .id = 1, .service = "", .path = "" };
    defer item.deinit(std.testing.allocator);
    try readPixmap(std.testing.allocator, &item, &r, false);
    try std.testing.expectEqual(@as(i32, 2), item.width);
    try std.testing.expectEqualSlices(u32, &.{ 0x80802000, 0 }, item.pixels);
}

test "SNI malformed pixmap dimensions are ignored" {
    var b: wire.Writer = .{ .allocator = std.testing.allocator };
    defer b.deinit();
    const a = try b.beginArray(8);
    for ([_]i32{ -1, 0, 513, 2147483647, 16 }) |width| {
        try b.alignTo(8);
        try b.int(i32, width);
        try b.int(i32, 16);
        const bytes = try b.beginArray(1);
        try b.byte(0);
        try b.endArray(bytes);
    }
    try b.endArray(a);
    var r: wire.Reader = .{ .bytes = b.bytes.items };
    var item: Item = .{ .id = 1, .service = "", .path = "" };
    defer item.deinit(std.testing.allocator);
    try readPixmap(std.testing.allocator, &item, &r, true);
    try std.testing.expectEqual(@as(usize, 0), item.attention_pixels.len);
}

test "native tray service registers, paints only confirmed roster, invokes and retires real menu calls" {
    const t = std.testing;
    const wl = @import("wayland").server.wl;
    const sys = std.posix.system;
    const display = try wl.Server.create();
    defer display.destroy();
    const loop = display.getEventLoop();
    var fds: [2]c_int = undefined;
    if (sys.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC, 0, &fds) != 0) return error.SocketFailed;
    defer _ = sys.close(fds[1]);
    const conn = try dbus.Connection.adoptAuthenticated(t.allocator, loop, fds[0], false);
    var service: Service = .{ .allocator = t.allocator, .conn = conn };
    defer service.deinit();
    defer {
        service.closing = true;
        conn.destroy();
    }
    conn.unique_name = try t.allocator.dupe(u8, ":1.42");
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
    try service.attach();
    // Registration, owner resolution and property discovery take the real
    // registered methods and reply paths on a private, authenticated socket.
    var body: wire.Writer = .{ .allocator = t.allocator };
    defer body.deinit();
    try body.string("/Item");
    try peer.send(.method_call, .{ .sender = ":1.7", .destination = ":1.42", .path = path, .interface = watcher, .member = "RegisterStatusNotifierItem", .signature = "s" }, &body);
    var resolve = try peer.take("GetNameOwner");
    try t.expectEqualStrings(":1.7", try resolve.body.string());
    try t.expectEqual(@as(usize, 0), service.visibleCount());
    body.bytes.clearRetainingCapacity();
    try body.string(":1.7");
    try peer.reply(resolve.serial, bus, "s", &body);
    const get = try peer.take("GetAll");
    try t.expectEqualStrings(":1.7", get.headers.destination.?);
    try t.expectEqualStrings("/Item", get.headers.path.?);
    body.bytes.clearRetainingCapacity();
    const props = try body.beginArray(8);
    try body.alignTo(8);
    try body.string("Status");
    try body.variant("s");
    try body.string("Active");
    try body.alignTo(8);
    try body.string("IconName");
    try body.variant("s");
    try body.string("test-app");
    try body.alignTo(8);
    try body.string("Menu");
    try body.variant("o");
    try body.objectPath("/Menu");
    try body.endArray(props);
    try peer.reply(get.serial, ":1.7", "a{sv}", &body);
    try t.expectEqual(@as(usize, 1), service.visibleCount());
    try t.expectEqualStrings("test-app", service.visibleItem(0).?.icon);

    try t.expect(service.click(0, 0x110, 42, 58) == null);
    var activate = try peer.take("Activate");
    try t.expectEqualStrings(":1.7", activate.headers.destination.?);
    try t.expectEqual(@as(i32, 42), try activate.body.int(i32));
    try t.expectEqual(@as(i32, 58), try activate.body.int(i32));
    const id = service.click(0, 0x111, 42, 58).?;
    try t.expect(service.openMenu(id));
    const show = try peer.take("AboutToShow");
    body.bytes.clearRetainingCapacity();
    try body.boolean(false);
    try peer.reply(show.serial, ":1.7", "b", &body);
    var layout = try peer.take("GetLayout");
    try t.expectEqualStrings("/Menu", layout.headers.path.?);
    try t.expectEqual(@as(i32, 0), try layout.body.int(i32));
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
    try body.string("_Open");
    try body.endArray(child_props);
    const grandchildren = try body.beginArray(1);
    try body.endArray(grandchildren);
    try body.endArray(children);
    try peer.reply(layout.serial, ":1.7", "u(ia{sv}av)", &body);
    try t.expectEqual(@as(usize, 1), service.rows.items.len);
    try t.expectEqualStrings("Open", service.rows.items[0].label);
    service.activateRow(0, 999);
    var action = try peer.take("Event");
    try t.expectEqualStrings(":1.7", action.headers.destination.?);
    try t.expectEqual(@as(i32, 23), try action.body.int(i32));
    try t.expectEqualStrings("clicked", try action.body.string());
    try t.expectEqual(@as(u64, 0), service.menu_item);

    // A late reply after menu retirement cannot resurrect the menu.
    try t.expect(service.openMenu(id));
    const show_again = try peer.take("AboutToShow");
    var empty: wire.Writer = .{ .allocator = t.allocator };
    defer empty.deinit();
    try empty.boolean(false);
    try peer.reply(show_again.serial, ":1.7", "b", &empty);
    layout = try peer.take("GetLayout");
    service.closeMenu();
    try peer.reply(layout.serial, ":1.7", "u(ia{sv}av)", &body);
    try t.expectEqual(@as(usize, 0), service.rows.items.len);

    body.bytes.clearRetainingCapacity();
    try body.string(":1.7");
    try body.string(":1.7");
    try body.string("");
    try peer.send(.signal, .{ .sender = bus, .path = bus_path, .interface = bus, .member = "NameOwnerChanged", .signature = "sss" }, &body);
    try t.expectEqual(@as(usize, 0), service.visibleCount());
    try t.expect(service.find(id) == null);
}
