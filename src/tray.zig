//! StatusNotifier watcher/host. All bus traffic is asynchronous and updates are
//! signal driven. Requests carry numeric identities, never borrowed item pointers.
//! Protocol: https://specifications.freedesktop.org/status-notifier-item/latest-single/
const std = @import("std");
const wlr = @import("wlroots");
const sn = @import("node.zig");
const dbus = @import("dbus");
const wire = dbus.wire;
const Server = @import("Server.zig");
const Taskbar = @import("Taskbar.zig");
const Output = @import("Output.zig");
const Buffer = @import("panel_buffer.zig").PanelBuffer;
const text = @import("ui").text;
const context_menu = @import("ui").context_menu;
const menu_glide = @import("ui").menu_glide;
const anim = @import("ui").anim;
const cairo = @import("ui").cairo;
const interaction_surface = @import("ui").interaction_surface;
const c = @import("c_gfx");
const gpa = @import("main.zig").gpa;
const watcher = "org.kde.StatusNotifierWatcher";
const path = "/StatusNotifierWatcher";
const item_iface = "org.kde.StatusNotifierItem";
const props_iface = "org.freedesktop.DBus.Properties";
const menu_iface = "com.canonical.dbusmenu";
const bus = "org.freedesktop.DBus";
const bus_path = "/org/freedesktop/DBus";
const max_items = 64;
const max_menu_width = 360;
const shadow_margin = 8;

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

    fn deinit(item: *Item) void {
        inline for (.{ "service", "path", "owner", "icon", "icon_theme_path", "attention_icon", "menu" }) |field| {
            const string_value = @field(item, field);
            if (string_value.len > 0) gpa.free(string_value);
        }
        if (item.pixels.len > 0) gpa.free(item.pixels);
        if (item.attention_pixels.len > 0) gpa.free(item.attention_pixels);
    }
};

const Request = struct { tray: *Tray, id: u64, epoch: u64 = 0 };
const Row = struct {
    id: i32,
    label: []const u8,
    enabled: bool = true,
    /// A separator sits above this row.
    separator_before: bool = false,
    submenu: bool = false,
    toggle: bool = false,
    checked: bool = false,
};

pub const Tray = struct {
    server: *Server,
    conn: *dbus.Connection,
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
    menu_node: ?*sn.Buffer = null,
    menu_box: wlr.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    menu_anchor_y: i32 = 0,
    menu_bounds: wlr.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    menu_scale: f32 = 1,
    /// Output whose frame samples the highlight. Others leave it alone.
    menu_output: ?*Output = null,
    hover_paint: @import("popup_style.zig").HoverPaint = .{},
    menu_glide: menu_glide.Glide = .{},
    /// Pointer position in buffer-local logical coordinates (the shadow
    /// margin included), refreshed by every motion while the menu is open.
    /// Drives the shared proximity glow; keyboard navigation never touches it.
    menu_pointer: ?[2]f32 = null,
    /// Glow state for the last painted page's rows, in row order.
    /// `closeMenu` and a submenu switch clear it, so a reopen starts fresh.
    menu_glow: [context_menu.Page.capacity]interaction_surface.GlowEntry = @splat(.{}),
    menu_glow_count: usize = 0,
    selected: ?usize = null,
    row_offset: usize = 0,
    /// The rows on screen, as last drawn; clicks are matched against these.
    page: context_menu.Page = .{},
    menu_fetching: bool = false,
    menu_again: bool = false,

    pub fn create(server: *Server, conn: *dbus.Connection) !*Tray {
        const self = try gpa.create(Tray);
        self.* = .{ .server = server, .conn = conn };
        // Once handlers are registered their owner must live until connection
        // teardown, including initialization failures.
        server.tray = self;
        self.host_name = try std.fmt.allocPrint(gpa, "org.kde.StatusNotifierHost-RediWM-{d}", .{std.c.getpid()});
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
        return self;
    }

    /// Called after the shared connection closes and drains pending callbacks.
    pub fn deinit(self: *Tray) void {
        self.closeMenu();
        for (self.items.items) |*item| item.deinit();
        self.items.deinit(gpa);
        self.rows.deinit(gpa);
        self.parents.deinit(gpa);
        if (self.host_name.len > 0) gpa.free(self.host_name);
        gpa.destroy(self);
    }

    pub fn changed(self: *Tray) void {
        if (self.closing) return;
        self.generation +%= 1;
        var iterator = self.server.outputs.iterator(.forward);
        while (iterator.next()) |output| if (output.taskbar) |bar| {
            bar.notifyToplevelsChanged();
        };
        self.server.scheduleFrames();
    }

    fn find(self: *Tray, id: u64) ?*Item {
        for (self.items.items) |*item| if (item.id == id) return item;
        return null;
    }

    pub fn visibleCount(self: *Tray) usize {
        var count: usize = 0;
        for (self.items.items) |item| if (item.ready and !item.passive) {
            count += 1;
        };
        return count;
    }

    pub fn visibleItem(self: *Tray, index: usize) ?*Item {
        var position: usize = 0;
        for (self.items.items) |*item| {
            if (!item.ready or item.passive) continue;
            if (position == index) return item;
            position += 1;
        }
        return null;
    }

    fn request(self: *Tray, id: u64) !*Request {
        const req = try gpa.create(Request);
        req.* = .{ .tray = self, .id = id, .epoch = self.menu_epoch };
        return req;
    }

    fn add(self: *Tray, service: []const u8, object_path: []const u8) !void {
        if (!wire.validPath(object_path) or service.len == 0) return error.InvalidItem;
        for (self.items.items) |item| if (std.mem.eql(u8, item.service, service) and std.mem.eql(u8, item.path, object_path)) return;
        if (self.items.items.len >= max_items) return error.TooManyItems;
        const service_copy = try gpa.dupe(u8, service);
        errdefer gpa.free(service_copy);
        const path_copy = try gpa.dupe(u8, object_path);
        errdefer gpa.free(path_copy);
        const id = self.next_id;
        self.next_id += 1;
        var body: wire.Writer = .{ .allocator = gpa };
        defer body.deinit();
        try body.string(service);
        const req = try self.request(id);
        errdefer gpa.destroy(req);
        try self.items.append(gpa, .{ .id = id, .service = service_copy, .path = path_copy });
        errdefer _ = self.items.pop();
        _ = try self.conn.call(bus, bus_path, bus, "GetNameOwner", "s", &body, req, resolved, 3000);
    }

    fn remove(self: *Tray, id: u64) void {
        for (self.items.items, 0..) |*item, i| {
            if (item.id != id) continue;
            if (self.menu_item == id) self.closeMenu();
            if (self.owns_watcher and item.owner.len > 0) self.itemSignal("StatusNotifierItemUnregistered", item);
            item.deinit();
            _ = self.items.orderedRemove(i);
            self.changed();
            return;
        }
    }

    fn itemSignal(self: *Tray, member: []const u8, item: *Item) void {
        var body: wire.Writer = .{ .allocator = gpa };
        defer body.deinit();
        const full = std.fmt.allocPrint(gpa, "{s}{s}", .{ item.service, item.path }) catch return;
        defer gpa.free(full);
        body.string(full) catch return;
        self.conn.signal(path, watcher, member, "s", &body) catch {};
        self.conn.signal(path, "org.freedesktop.StatusNotifierWatcher", member, "s", &body) catch {};
    }

    fn refresh(self: *Tray, item: *Item) void {
        if (self.closing or item.owner.len == 0) return;
        if (item.fetching) {
            item.refresh_again = true;
            return;
        }
        var body: wire.Writer = .{ .allocator = gpa };
        defer body.deinit();
        body.string(item.interface) catch return;
        const req = self.request(item.id) catch return;
        _ = self.conn.call(item.owner, item.path, props_iface, "GetAll", "s", &body, req, gotProperties, 3000) catch {
            gpa.destroy(req);
            return;
        };
        item.fetching = true;
    }

    pub fn click(self: *Tray, index: usize, button: u32, bar: *Taskbar, x: i32, y: i32) void {
        const item = self.visibleItem(index) orelse return;
        if (button == 0x111 or (button == 0x110 and item.is_menu)) {
            if (item.menu.len > 0 and !std.mem.eql(u8, item.menu, "/")) {
                self.closeMenu();
                self.menu_item = item.id;
                self.menu_scale = bar.wlr_output.scale;
                self.menu_output = Output.fromWlr(bar.wlr_output);
                self.menu_bounds = if (self.menu_output) |out| out.taskbarPopupBounds() else bar.box;
                self.menu_anchor_y = y;
                self.menu_box.x = x;
                self.menu_box.y = bar.box.y;
                self.showLevel(0);
                return;
            }
            self.invoke(item, "ContextMenu", x, y);
        } else if (button == 0x112) {
            self.invoke(item, "SecondaryActivate", x, y);
        } else if (button == 0x110) self.invoke(item, "Activate", x, y);
    }

    fn invoke(self: *Tray, item: *Item, member: []const u8, x: i32, y: i32) void {
        var body: wire.Writer = .{ .allocator = gpa };
        defer body.deinit();
        body.int(i32, x) catch return;
        body.int(i32, y) catch return;
        _ = self.conn.call(item.owner, item.path, item.interface, member, "ii", &body, null, null, 3000) catch {};
    }

    pub fn scroll(self: *Tray, index: usize, delta: i32, horizontal: bool) void {
        const item = self.visibleItem(index) orelse return;
        var body: wire.Writer = .{ .allocator = gpa };
        defer body.deinit();
        // Wayland axis positive means down; SNI positive means up.
        body.int(i32, -delta) catch return;
        body.string(if (horizontal) "horizontal" else "vertical") catch return;
        _ = self.conn.call(item.owner, item.path, item.interface, "Scroll", "is", &body, null, null, 3000) catch {};
    }

    pub fn closeMenu(self: *Tray) void {
        self.menu_epoch +%= 1;
        self.menu_item = 0;
        self.menu_fetching = false;
        self.menu_again = false;
        if (self.menu_node) |node| node.node.destroy();
        self.menu_node = null;
        self.menu_output = null;
        self.menu_glide.reset();
        self.menu_pointer = null;
        self.menu_glow_count = 0;
        self.clearRows();
        self.parents.clearRetainingCapacity();
        self.selected = null;
    }

    fn clearRows(self: *Tray) void {
        self.hover_paint.pending = false;
        for (self.rows.items) |row| gpa.free(row.label);
        self.rows.clearRetainingCapacity();
        self.page = .{};
    }

    fn showLevel(self: *Tray, parent: i32) void {
        self.menu_epoch +%= 1;
        self.menu_parent = parent;
        self.menu_fetching = false;
        self.menu_again = false;
        self.row_offset = 0;
        self.selected = null;
        self.menu_glide.reset();
        self.menu_glow_count = 0;
        self.clearRows();
        if (self.menu_node) |node| {
            node.node.destroy();
            self.menu_node = null;
        }
        const item = self.find(self.menu_item) orelse return;
        var body: wire.Writer = .{ .allocator = gpa };
        defer body.deinit();
        body.int(i32, parent) catch return;
        const req = self.request(item.id) catch return;
        _ = self.conn.call(item.owner, item.menu, menu_iface, "AboutToShow", "i", &body, req, aboutToShow, 3000) catch {
            gpa.destroy(req);
            self.fetchMenu();
            return;
        };
    }

    fn fetchMenu(self: *Tray) void {
        if (self.closing) return;
        if (self.menu_fetching) {
            self.menu_again = true;
            return;
        }
        const item = self.find(self.menu_item) orelse return;
        var body: wire.Writer = .{ .allocator = gpa };
        defer body.deinit();
        body.int(i32, self.menu_parent) catch return;
        body.int(i32, 1) catch return;
        const array = body.beginArray(4) catch return;
        body.endArray(array) catch return;
        const req = self.request(item.id) catch return;
        _ = self.conn.call(item.owner, item.menu, menu_iface, "GetLayout", "iias", &body, req, gotMenu, 3000) catch {
            gpa.destroy(req);
            return;
        };
        self.menu_fetching = true;
    }

    /// The page of rows that starts at row `first`.
    fn layoutPage(self: *const Tray, first: usize) context_menu.Page {
        var page: context_menu.Page = .{ .first = first };
        for (self.rows.items[first..]) |row| if (!page.add(row.separator_before, self.menu_bounds.height)) break;
        return page;
    }

    /// The first row of the page that ends with the last one.
    fn lastPage(self: *const Tray) usize {
        var first = self.rows.items.len;
        while (first > 0 and self.layoutPage(first - 1).end() == self.rows.items.len) first -= 1;
        return first;
    }

    fn rowAt(self: *const Tray, x: f64, y: f64) ?usize {
        if (!self.menuContains(x, y)) return null;
        return self.page.rowAt(x - @as(f64, @floatFromInt(self.menu_box.x)), y - @as(f64, @floatFromInt(self.menu_box.y)), self.menu_box.width);
    }

    pub fn menuContains(self: *const Tray, x: f64, y: f64) bool {
        const box = self.menu_box;
        return self.menu_node != null and x >= @as(f64, @floatFromInt(box.x)) and y >= @as(f64, @floatFromInt(box.y)) and x < @as(f64, @floatFromInt(box.x + box.width)) and y < @as(f64, @floatFromInt(box.y + box.height));
    }

    /// Samples the highlight on the output that owns the menu. A scroll that
    /// clears the row fades it; closing the menu resets it instead.
    pub fn tickMenu(self: *Tray, output: *wlr.Output, now_ms: i64) bool {
        const owner = self.menu_output orelse return false;
        if (self.menu_node == null or owner.wlr_output != output) return false;
        const row: ?usize = if (self.selected) |index| blk: {
            if (index >= self.rows.items.len or !self.rows.items[index].enabled) break :blk null;
            break :blk index;
        } else null;
        const moved = self.menu_glide.follow(now_ms, row, context_menu.row_height, self.menu_scale);
        if (moved) anim.observeNoteChanged();
        if (moved or self.hover_paint.pending) self.paintMenu();
        if (!self.menu_glide.animating(now_ms)) return false;
        anim.observeNoteActive(now_ms, now_ms);
        return true;
    }

    pub fn menuMotion(self: *Tray, x: f64, y: f64) void {
        const selected = self.rowAt(x, y);
        self.menu_pointer = .{
            @floatCast(x - @as(f64, @floatFromInt(self.menu_box.x)) + shadow_margin),
            @floatCast(y - @as(f64, @floatFromInt(self.menu_box.y)) + shadow_margin),
        };
        // Proximity follows every motion, not only row transitions: samples
        // compare equal beyond glow reach, so a distant or stationary
        // pointer still requests nothing.
        if (self.selected == selected and !self.menuGlowMoved()) return;
        self.selected = selected;
        if (self.menu_output) |output| self.hover_paint.request(output);
    }

    fn menuGlowMoved(self: *Tray) bool {
        return interaction_surface.resampleGlow(self.menu_glow[0..self.menu_glow_count], self.menu_pointer);
    }

    pub fn menuScroll(self: *Tray, delta: f64) void {
        self.row_offset = if (delta > 0) @min(self.lastPage(), self.row_offset + 1) else self.row_offset -| 1;
        self.selected = null;
        self.paintMenu();
    }

    pub fn menuClick(self: *Tray, x: f64, y: f64, button: u32) void {
        if (!self.menuContains(x, y)) {
            self.closeMenu();
            return;
        }
        if (button != 0x110) return;
        self.menuMotion(x, y);
        self.activateSelected();
    }

    pub fn key(self: *Tray, sym: u32) void {
        switch (sym) {
            0xff1b => self.closeMenu(), // Escape
            0xff51 => self.back(),
            0xff0d, 0xff53, 0x20 => self.activateSelected(),
            0xff52, 0xff54 => {
                if (self.rows.items.len == 0) return;
                const count = self.rows.items.len;
                var idx = self.selected orelse (if (sym == 0xff54) count - 1 else 0);
                for (0..count) |_| {
                    idx = if (sym == 0xff54) (idx + 1) % count else (idx + count - 1) % count;
                    if (self.rows.items[idx].enabled) break;
                }
                self.selected = idx;
                if (idx < self.row_offset) self.row_offset = idx;
                while (idx >= self.layoutPage(self.row_offset).end()) self.row_offset += 1;
                self.paintMenu();
            },
            else => {},
        }
    }

    fn back(self: *Tray) void {
        const parent = self.parents.pop() orelse {
            self.closeMenu();
            return;
        };
        self.showLevel(parent);
    }

    fn activateSelected(self: *Tray) void {
        const idx = self.selected orelse return;
        if (idx >= self.rows.items.len) return;
        const row = self.rows.items[idx];
        if (!row.enabled) return;
        if (row.id == -1) {
            self.back();
            return;
        }
        if (row.submenu) {
            if (self.parents.items.len >= 32) return;
            self.parents.append(gpa, self.menu_parent) catch return;
            self.showLevel(row.id);
            return;
        }
        const item = self.find(self.menu_item) orelse return;
        var body: wire.Writer = .{ .allocator = gpa };
        defer body.deinit();
        body.int(i32, row.id) catch return;
        body.string("clicked") catch return;
        body.variant("i") catch return;
        body.int(i32, 0) catch return;
        body.uint32(@truncate(@as(u64, @bitCast(@import("ui").anim.nowMs())))) catch return;
        _ = self.conn.call(item.owner, item.menu, menu_iface, "Event", "isvu", &body, null, null, 3000) catch {};
        self.closeMenu();
    }

    /// Wide enough for the longest label, within reason.
    fn menuWidth(self: *const Tray) i32 {
        var width: i32 = context_menu.width;
        for (self.rows.items) |row| {
            const label = text.measureWidthF(row.label, .manrope, cairo.textSize(), self.menu_scale) catch continue;
            width = @max(width, @as(i32, @intFromFloat(@ceil(@min(label, max_menu_width)))) + context_menu.labelInset(row.submenu));
        }
        return @min(width, max_menu_width, self.menu_bounds.width);
    }

    fn paintMenu(self: *Tray) void {
        self.hover_paint.pending = false;
        if (self.rows.items.len == 0 or self.menu_item == 0 or self.closing) return;
        const last_page = self.lastPage();
        self.row_offset = @min(self.row_offset, last_page);
        const page = self.layoutPage(self.row_offset);
        const width = self.menuWidth();
        // A menu that scrolls keeps the full height, so it does not jump about
        // as separators move through it.
        const height = if (last_page > 0) self.menu_bounds.height else page.height();
        if (width <= 0 or height <= 0) return;
        self.menu_glow_count = 0;
        self.menu_box.width = width;
        self.menu_box.height = height;
        self.menu_box.x = std.math.clamp(self.menu_box.x, self.menu_bounds.x, self.menu_bounds.x + self.menu_bounds.width - width);
        switch (self.server.config.compositor.taskbar_position) {
            .top => self.menu_box.y = self.menu_bounds.y,
            .bottom => self.menu_box.y = self.menu_bounds.y + self.menu_bounds.height - height,
            .left, .right => |edge| {
                self.menu_box.x = if (edge == .left) self.menu_bounds.x else self.menu_bounds.x + self.menu_bounds.width - width;
                self.menu_box.y = std.math.clamp(self.menu_anchor_y - @divTrunc(height, 2), self.menu_bounds.y, self.menu_bounds.y + self.menu_bounds.height - height);
            },
        }
        // The buffer is larger than the menu by the room its shadow needs.
        const buf = Buffer.create(width + 2 * shadow_margin, height + 2 * shadow_margin, self.menu_scale) catch return;
        defer buf.base.drop();
        const surface = c.cairo_image_surface_create_for_data(@ptrCast(buf.pixels.ptr), c.CAIRO_FORMAT_ARGB32, buf.width, buf.height, buf.width * 4) orelse return;
        defer c.cairo_surface_destroy(surface);
        const cr = c.cairo_create(surface) orelse return;
        defer c.cairo_destroy(cr);
        c.cairo_scale(cr, self.menu_scale, self.menu_scale);
        context_menu.frame(cr, .{ .x = shadow_margin, .y = shadow_margin, .w = @floatFromInt(width), .h = @floatFromInt(height) }, true);
        const local = self.menu_glide.frame.pos - @as(f32, @floatFromInt(page.first));
        if (self.menu_glide.frame.alpha > 0 and page.len > 0 and local >= 0 and local <= @as(f32, @floatFromInt(page.len - 1))) {
            const span = menu_glide.ends(page.len, local);
            var low = page.rowBox(span.index, width);
            var high = page.rowBox(span.next, width);
            low.x += shadow_margin;
            low.y += shadow_margin;
            high.x += shadow_margin;
            high.y += shadow_margin;
            context_menu.highlight(cr, context_menu.glideBox(low, high, span.fraction), self.menu_glide.frame.alpha, true);
        }
        for (self.rows.items[page.first..page.end()], 0..) |row, i| {
            var box = page.rowBox(i, width);
            box.x += shadow_margin;
            box.y += shadow_margin;
            // The glow follows the shared contract: above the row highlight
            // (the glide below, the row's own fill), below its icon and
            // label. Disabled rows never light.
            if (self.menu_glow_count < self.menu_glow.len) {
                const entry = &self.menu_glow[self.menu_glow_count];
                entry.rect = .{ .x = @floatCast(box.x), .y = @floatCast(box.y), .w = @floatCast(box.w), .h = @floatCast(box.h) };
                entry.enabled = row.enabled;
                self.menu_glow_count += 1;
            }
            if (row.enabled) cairo.drawProximityGlow(
                cr,
                .{ .x = @floatCast(box.x), .y = @floatCast(box.y), .w = @floatCast(box.w), .h = @floatCast(box.h) },
                7,
                if (self.menu_pointer) |p| cairo.Point{ .x = p[0], .y = p[1] } else null,
                .{ .x = shadow_margin, .y = shadow_margin, .w = @floatFromInt(width), .h = @floatFromInt(height) },
            );
            context_menu.row(cr, box, .{
                .label = row.label,
                .icon = if (row.checked) .checkmark else if (row.id == -1) .chevron_left else null,
                .submenu = row.submenu,
                .selected = false,
                .separator = page.slots[i].separator,
                .disabled = !row.enabled,
            }, true);
        }
        c.cairo_surface_flush(surface);
        const node = self.menu_node orelse blk: {
            const node = self.server.overlay_tree.createSceneBuffer(null) catch return;
            node.setFilterMode(.bilinear);
            self.menu_node = node;
            break :blk node;
        };
        node.setBuffer(&buf.base);
        self.page = page;
        node.setDestSize(width + 2 * shadow_margin, height + 2 * shadow_margin);
        node.node.setPosition(self.menu_box.x - shadow_margin, self.menu_box.y - shadow_margin);
        node.node.raiseToTop();
        self.server.scheduleFrames();
    }
};

fn asTray(owner: ?*anyopaque) *Tray {
    return @ptrCast(@alignCast(owner.?));
}
fn asRequest(owner: ?*anyopaque) *Request {
    return @ptrCast(@alignCast(owner.?));
}
fn replace(dest: *[]const u8, value: []const u8) !void {
    const next = if (value.len > 0) try gpa.dupe(u8, value) else "";
    if (dest.len > 0) gpa.free(dest.*);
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
        var empty: wire.Writer = .{ .allocator = gpa };
        conn.signal(path, watcher, "StatusNotifierHostRegistered", "", &empty) catch {};
    } else {
        var body: wire.Writer = .{ .allocator = gpa };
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
fn addFull(self: *Tray, full: []const u8) void {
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
    if (!std.mem.eql(u8, msg.headers.signature, "s")) return error.BadSignature;
    var reader = msg.body;
    const service = try reader.string();
    if (service.len == 0) return error.InvalidItem;
    try asTray(owner).add(if (service[0] == '/') msg.headers.sender.? else service, if (service[0] == '/') service else "/StatusNotifierItem");
    var empty: wire.Writer = .{ .allocator = gpa };
    try conn.reply(msg, "", &empty);
}
fn registerHost(_: ?*anyopaque, conn: *dbus.Connection, msg: wire.Message) anyerror!void {
    if (!std.mem.eql(u8, msg.headers.signature, "s")) return error.BadSignature;
    var empty: wire.Writer = .{ .allocator = gpa };
    try conn.reply(msg, "", &empty);
}
fn property(self: *Tray, writer: *wire.Writer, name: []const u8) !void {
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
            const full = try std.fmt.allocPrint(gpa, "{s}{s}", .{ item.service, item.path });
            defer gpa.free(full);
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
    var writer: wire.Writer = .{ .allocator = gpa };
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
    defer gpa.destroy(req);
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
    const unique = msg.body.string() catch return;
    for (self.items.items) |other| {
        if (other.id != item.id and std.mem.eql(u8, other.owner, unique) and std.mem.eql(u8, other.path, item.path)) {
            self.remove(req.id);
            return;
        }
    }
    replace(&item.owner, unique) catch return;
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
    defer gpa.destroy(req);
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
        if (std.mem.eql(u8, item.interface, item_iface) and
            (std.mem.eql(u8, msg.headers.error_name orelse "", "org.freedesktop.DBus.Error.UnknownInterface") or
                std.mem.eql(u8, msg.headers.error_name orelse "", "org.freedesktop.DBus.Error.UnknownMethod")))
        {
            item.interface = "org.freedesktop.StatusNotifierItem";
            self.refresh(item);
        }
        return;
    }
    if (!std.mem.eql(u8, msg.headers.signature, "a{sv}")) return;
    readProperties(item, &msg.body) catch return;
    item.ready = true;
    if (item.passive and self.menu_item == item.id) self.closeMenu();
    self.changed();
}
fn readProperties(item: *Item, reader: *wire.Reader) !void {
    var entries = try reader.array(8);
    while (entries.offset < entries.bytes.len) {
        try entries.alignTo(8);
        const name = try entries.string();
        const sig = try entries.variant();
        if (std.mem.eql(u8, name, "IconName") and std.mem.eql(u8, sig, "s")) try replace(&item.icon, try entries.string()) else if (std.mem.eql(u8, name, "IconThemePath") and std.mem.eql(u8, sig, "s")) try replace(&item.icon_theme_path, try entries.string()) else if (std.mem.eql(u8, name, "AttentionIconName") and std.mem.eql(u8, sig, "s")) try replace(&item.attention_icon, try entries.string()) else if (std.mem.eql(u8, name, "Menu") and std.mem.eql(u8, sig, "o")) try replace(&item.menu, try entries.objectPath()) else if (std.mem.eql(u8, name, "ItemIsMenu") and std.mem.eql(u8, sig, "b")) item.is_menu = try entries.boolean() else if (std.mem.eql(u8, name, "Status") and std.mem.eql(u8, sig, "s")) {
            const status = try entries.string();
            item.passive = std.mem.eql(u8, status, "Passive");
            item.attention = std.mem.eql(u8, status, "NeedsAttention");
        } else if (std.mem.eql(u8, name, "IconPixmap") and std.mem.eql(u8, sig, "a(iiay)")) try readPixmap(item, &entries, false) else if (std.mem.eql(u8, name, "AttentionIconPixmap") and std.mem.eql(u8, sig, "a(iiay)")) try readPixmap(item, &entries, true) else try entries.skip(sig);
    }
}
fn readPixmap(item: *Item, reader: *wire.Reader, attention: bool) !void {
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
    const pixels = try gpa.alloc(u32, best.len / 4);
    for (pixels, 0..) |*pixel, i| {
        const channels = best[i * 4 ..][0..4]; // SNI is unpremultiplied ARGB in network byte order.
        const a: u32 = channels[0];
        pixel.* = a << 24 | ((@as(u32, channels[1]) * a + 127) / 255) << 16 | ((@as(u32, channels[2]) * a + 127) / 255) << 8 | ((@as(u32, channels[3]) * a + 127) / 255);
    }
    if (attention) {
        if (item.attention_pixels.len > 0) gpa.free(item.attention_pixels);
        item.attention_pixels = pixels;
        item.attention_width = bw;
        item.attention_height = bh;
    } else {
        if (item.pixels.len > 0) gpa.free(item.pixels);
        item.pixels = pixels;
        item.width = bw;
        item.height = bh;
    }
}
fn aboutToShow(owner: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
    const req = asRequest(owner);
    defer gpa.destroy(req);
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
    defer gpa.destroy(req);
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
    if (msg.kind != .method_return or !std.mem.eql(u8, msg.headers.signature, "u(ia{sv}av)")) {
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
    self.paintMenu();
}
fn parseMenu(self: *Tray, reader: *wire.Reader) !void {
    _ = try reader.uint32();
    try reader.alignTo(8);
    _ = try reader.int(i32);
    try reader.skip("a{sv}");
    var children = try reader.array(1);
    self.clearRows();
    if (self.parents.items.len > 0) try self.rows.append(gpa, .{ .id = -1, .label = try gpa.dupe(u8, "Back") });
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
        row.label = try cleanLabel(label);
        errdefer gpa.free(row.label);
        try self.rows.append(gpa, row);
    }
    self.selected = null;
}
fn cleanLabel(label: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < @min(label.len, 4096)) : (i += 1) {
        if (label[i] == '_') {
            if (i + 1 < label.len and label[i + 1] == '_') i += 1 else continue;
        }
        try out.append(gpa, label[i]);
    }
    return out.toOwnedSlice(gpa);
}

fn ignoreReply(_: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
    _ = result catch {};
}

fn introspect(_: ?*anyopaque, conn: *dbus.Connection, msg: wire.Message) anyerror!void {
    if (msg.headers.signature.len != 0) return error.BadSignature;
    var body: wire.Writer = .{ .allocator = gpa };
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
    defer item.deinit();
    try readPixmap(&item, &r, false);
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
    defer item.deinit();
    try readPixmap(&item, &r, true);
    try std.testing.expectEqual(@as(usize, 0), item.attention_pixels.len);
}

test "tray menu glow follows page rows and clears on close" {
    var tray: Tray = .{ .server = undefined, .conn = undefined };
    tray.menu_box = .{ .x = 400, .y = 100, .width = 216, .height = 100 };
    // Two rows as the paint records them: row boxes carry the shadow margin.
    tray.menu_glow_count = 2;
    tray.menu_glow[0].rect = .{ .x = 14, .y = 14, .w = 204, .h = 32 };
    tray.menu_glow[1].rect = .{ .x = 14, .y = 46, .w = 204, .h = 32 };

    // Motion inside the first row, in buffer-local coordinates. The second
    // row is 8 px away: both light, each from its own edges.
    tray.menuMotion(420, 130);
    try std.testing.expectEqual(@as(f32, 0), tray.menu_glow[0].sample.distance);
    try std.testing.expectEqual(@as(f32, 8), tray.menu_glow[1].sample.distance);
    // The same position again repaints nothing.
    tray.menuMotion(420, 130);
    // Movement within the same row still repaints.
    tray.menuMotion(430, 140);

    // A disabled row never lights.
    tray.menu_glow[1].enabled = false;
    tray.menuMotion(420, 160);
    try std.testing.expect(std.math.isInf(tray.menu_glow[1].sample.distance));

    // Beyond reach every position is the same inactive sample.
    tray.menuMotion(600, 400);
    try std.testing.expect(std.math.isInf(tray.menu_glow[0].sample.distance));
    tray.menuMotion(700, 450);

    // Leave the menu's company entirely: close clears the pointer and rows.
    tray.menu_glow[0].enabled = true;
    tray.menuMotion(420, 130);
    tray.closeMenu();
    try std.testing.expect(tray.menu_pointer == null);
    try std.testing.expectEqual(@as(usize, 0), tray.menu_glow_count);
    // A motion after close samples nothing and paints nothing.
    tray.menuMotion(420, 130);
    try std.testing.expectEqual(@as(?usize, null), tray.selected);
}
