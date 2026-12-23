//! StatusNotifier watcher/host. All bus traffic is asynchronous and updates are
//! signal driven. Requests carry numeric identities, never borrowed item pointers.
//! Protocol: https://specifications.freedesktop.org/status-notifier-item/latest-single/
const std = @import("std");
const wlr = @import("wlroots");
const sn = @import("node.zig");
const dbus = @import("dbus");
const shared = @import("tray_service.zig");
pub const Item = shared.Item;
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
const max_menu_width = 360;
const shadow_margin = 8;

pub const Tray = struct {
    server: *Server,
    service: shared.Service,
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
    pub fn create(server: *Server, conn: *dbus.Connection) !*Tray {
        const self = try gpa.create(Tray);
        self.* = .{ .server = server, .service = .{ .allocator = gpa, .conn = conn } };
        server.tray = self;
        self.service.port = .{ .context = self, .changed = changedView, .reset_menu = resetView, .rows_changed = rowsChanged };
        try self.service.attach();
        return self;
    }

    pub fn deinit(self: *Tray) void {
        self.closeMenu();
        self.service.deinit();
        gpa.destroy(self);
    }

    pub fn changed(self: *Tray) void {
        self.service.changed();
    }

    fn changedView(context: *anyopaque) void {
        const self: *Tray = @ptrCast(@alignCast(context));
        var iterator = self.server.outputs.iterator(.forward);
        while (iterator.next()) |output| if (output.taskbar) |bar| {
            bar.notifyToplevelsChanged();
        };
        self.server.scheduleFrames();
    }

    pub fn visibleCount(self: *Tray) usize {
        return self.service.visibleCount();
    }

    pub fn visibleItem(self: *Tray, index: usize) ?*Item {
        return self.service.visibleItem(index);
    }

    pub fn click(self: *Tray, index: usize, button: u32, bar: *Taskbar, x: i32, y: i32) void {
        const id = self.service.click(index, button, x, y) orelse return;
        self.closeMenu();
        self.menu_scale = bar.wlr_output.scale;
        self.menu_output = Output.fromWlr(bar.wlr_output);
        self.menu_bounds = if (self.menu_output) |out| out.taskbarPopupBounds() else bar.box;
        self.menu_anchor_y = y;
        self.menu_box.x = x;
        self.menu_box.y = bar.box.y;
        _ = self.service.openMenu(id);
    }

    pub fn scroll(self: *Tray, index: usize, delta: i32, horizontal: bool) void {
        self.service.scroll(index, delta, horizontal);
    }

    pub fn closeMenu(self: *Tray) void {
        self.service.closeMenu();
        // Also resets the presentation before its port is attached.
        resetView(self, true);
    }

    fn resetView(context: *anyopaque, closed: bool) void {
        const self: *Tray = @ptrCast(@alignCast(context));
        if (self.menu_node) |node| node.node.destroy();
        self.menu_node = null;
        if (closed) {
            self.menu_output = null;
            self.menu_pointer = null;
        }
        self.menu_glide.reset();
        self.menu_glow_count = 0;
        self.hover_paint.pending = false;
        self.page = .{};
        self.row_offset = 0;
        self.selected = null;
    }

    fn rowsChanged(context: *anyopaque) void {
        const self: *Tray = @ptrCast(@alignCast(context));
        self.selected = null;
        self.hover_paint.pending = false;
        self.page = .{};
        self.paintMenu();
    }

    /// The page of rows that starts at row `first`.
    fn layoutPage(self: *const Tray, first: usize) context_menu.Page {
        var page: context_menu.Page = .{ .first = first };
        for (self.service.rows.items[first..]) |row| if (!page.add(row.separator_before, self.menu_bounds.height)) break;
        return page;
    }

    /// The first row of the page that ends with the last one.
    fn lastPage(self: *const Tray) usize {
        var first = self.service.rows.items.len;
        while (first > 0 and self.layoutPage(first - 1).end() == self.service.rows.items.len) first -= 1;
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
            if (index >= self.service.rows.items.len or !self.service.rows.items[index].enabled) break :blk null;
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
                if (self.service.rows.items.len == 0) return;
                const count = self.service.rows.items.len;
                var idx = self.selected orelse (if (sym == 0xff54) count - 1 else 0);
                for (0..count) |_| {
                    idx = if (sym == 0xff54) (idx + 1) % count else (idx + count - 1) % count;
                    if (self.service.rows.items[idx].enabled) break;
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
        self.service.back();
    }

    fn activateSelected(self: *Tray) void {
        const index = self.selected orelse return;
        self.service.activateRow(index, @truncate(@as(u64, @bitCast(anim.nowMs()))));
    }

    /// Wide enough for the longest label, within reason.
    fn menuWidth(self: *const Tray) i32 {
        var width: i32 = context_menu.width;
        for (self.service.rows.items) |row| {
            const label = text.measureWidthF(row.label, .manrope, cairo.textSize(), self.menu_scale) catch continue;
            width = @max(width, @as(i32, @intFromFloat(@ceil(@min(label, max_menu_width)))) + context_menu.labelInset(row.submenu));
        }
        return @min(width, max_menu_width, self.menu_bounds.width);
    }

    fn paintMenu(self: *Tray) void {
        self.hover_paint.pending = false;
        if (self.service.rows.items.len == 0 or self.service.menu_item == 0 or self.service.closing) return;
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
        for (self.service.rows.items[page.first..page.end()], 0..) |row, i| {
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

test "tray menu glow follows page rows and clears on close" {
    var tray: Tray = .{ .server = undefined, .service = .{ .allocator = gpa, .conn = undefined } };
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
