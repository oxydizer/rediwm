const std = @import("std");
const kit = @import("app_kit");
const ui = kit.ui;
const c = kit.c;
const volumes = @import("c_volumes");
const model = @import("inventory.zig");
const view = @import("view.zig");
const a = std.heap.c_allocator;

pub const Section = enum { overview, disks, partitions };
pub const Action = union(enum) { section: Section, inspect: *const model.Record, partitions_of: *const model.Record, back, previous, next, refresh };
pub const Status = enum { loading, ready, unavailable };

pub const App = struct {
    w: i32 = 1100,
    h: i32 = 680,
    scale: i32 = 1,
    density: f64 = 1,
    dirty: bool = true,
    closed: bool = false,
    suspended: bool = false,
    focused: bool = false,
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    px: f32 = -1,
    py: f32 = -1,

    monitor: ?*volumes.vol_monitor = null,
    inventory: ?model.Inventory = null,
    status: Status = .unavailable,
    section: Section = .overview,
    page: usize = 0,
    pages: usize = 1,
    filter: [160]u8 = @splat(0),
    selected: [160]u8 = @splat(0),
    root: ui.layout.Widget = .{ .kind = .container },
    dispatcher: ui.input.Dispatcher = .{},
    arena: std.heap.ArenaAllocator = .init(a),
    actions: []const Action = &.{},
    layout_dirty: bool = true,

    pub fn deinit(self: *App) void {
        if (self.monitor) |monitor| volumes.vol_stop(monitor);
        self.dispatcher.reset();
        self.arena.deinit();
        if (self.inventory) |*inventory| inventory.arena.deinit();
    }

    pub fn refresh(self: *App) void {
        if (self.status == .loading) return;
        if (self.monitor) |monitor| volumes.vol_stop(monitor);
        self.monitor = volumes.vol_start_inventory();
        self.status = if (self.monitor != null) .loading else .unavailable;
        self.invalidate();
    }

    pub fn pollFds(self: *App, fds: []c.struct_pollfd) usize {
        const monitor = self.monitor orelse return 0;
        fds[0] = .{ .fd = volumes.vol_wake_fd(monitor), .events = c.POLLIN, .revents = 0 };
        return 1;
    }

    pub fn pollReady(self: *App, fds: []const c.struct_pollfd) void {
        const monitor = self.monitor orelse return;
        if (fds.len == 0 or fds[0].revents & c.POLLIN == 0 or fds[0].fd != volumes.vol_wake_fd(monitor)) return;
        volumes.vol_clear_wake(monitor);
        var records: [*c]model.Record = null;
        var count: usize = 0;
        var available: c_int = 0;
        if (volumes.vol_take(monitor, &records, &count, &available) == 0) return;
        defer std.c.free(records);
        const inventory = model.Inventory.init(a, if (count == 0) &.{} else records[0..count]) catch {
            self.status = .unavailable;
            self.invalidate();
            return;
        };
        self.invalidate();
        if (self.inventory) |*old| old.arena.deinit();
        self.inventory = inventory;
        self.status = if (available != 0) .ready else .unavailable;
        if (self.filter[0] != 0 and inventory.find(model.text(&self.filter)) == null) self.filter[0] = 0;
        if (self.selected[0] != 0 and inventory.find(model.text(&self.selected)) == null) self.selected[0] = 0;
    }

    pub fn getTitle(_: *App) [*:0]const u8 {
        return kit.i18n.trZ("Disk Manager");
    }
    pub fn requestClose(self: *App) void {
        self.closed = true;
    }
    pub fn setSuspended(self: *App, suspended: bool) void {
        self.suspended = suspended;
        if (suspended) self.cancelDrag();
    }
    pub fn resize(self: *App, w: i32, h: i32) void {
        self.w = w;
        self.h = h;
        self.invalidate();
    }
    pub fn themeChanged(self: *App) void {
        self.invalidate();
    }
    fn invalidate(self: *App) void {
        self.layout_dirty = true;
        self.dirty = true;
    }
    fn ensureLayout(self: *App) void {
        if (!self.layout_dirty) return;
        self.dispatcher.reset();
        self.root.children = &.{};
        self.actions = &.{};
        _ = self.arena.reset(.retain_capacity);
        view.build(self) catch |err| std.log.err("Disk Manager layout: {}", .{err});
        self.layout_dirty = false;
    }

    pub fn clicked(owner: ?*anyopaque, id: usize) void {
        const self: *App = @ptrCast(@alignCast(owner.?));
        switch (self.actions[id]) {
            .section => |section| {
                self.filter[0] = 0;
                self.section = section;
                self.page = 0;
                self.selected[0] = 0;
            },
            .partitions_of => |record| {
                self.section = .partitions;
                self.page = 0;
                self.selected[0] = 0;
                self.filter = record.object;
            },
            .inspect => |record| self.selected = record.object,
            .back => self.selected[0] = 0,
            .previous => self.page -|= 1,
            .next => self.page = @min(self.page + 1, self.pages - 1),
            .refresh => return self.refresh(),
        }
        self.invalidate();
    }

    pub fn cancelDrag(self: *App) void {
        self.px = -1;
        self.py = -1;
        self.dispatcher.reset();
        self.invalidate();
    }
    pub fn cursorName(self: *App) [*:0]const u8 {
        return if (self.dispatcher.hovered) |widget| (if (widget.kind == .button) "pointer" else "default") else "default";
    }
    pub fn handleMotion(self: *App, x: f64, y: f64) void {
        self.ensureLayout();
        self.px = @floatCast(x);
        self.py = @floatCast(y);
        const previous = self.dispatcher.hovered;
        self.dispatcher.pointerMotion(&self.root, self.px, self.py);
        if (self.dispatcher.hovered != previous) self.dirty = true;
    }
    pub fn handleButton(self: *App, code: u32, pressed: bool) void {
        if (code != 0x110) return;
        self.ensureLayout();
        if (pressed) self.dispatcher.pointerButtonDown(&self.root, self.px, self.py) else self.dispatcher.pointerButtonUp(&self.root, self.px, self.py);
        self.dirty = true;
    }
    pub fn handleKey(self: *App, sym: u32, _: []const u8) void {
        self.ensureLayout();
        if (self.ctrl and (sym == c.XKB_KEY_q or sym == c.XKB_KEY_w)) return self.requestClose();
        if (sym == c.XKB_KEY_F5 or (self.ctrl and sym == c.XKB_KEY_r)) return self.refresh();
        switch (sym) {
            c.XKB_KEY_Tab, c.XKB_KEY_ISO_Left_Tab => _ = self.dispatcher.focusNext(&self.root, self.shift or sym == c.XKB_KEY_ISO_Left_Tab),
            c.XKB_KEY_Return, c.XKB_KEY_KP_Enter, c.XKB_KEY_space => if (self.dispatcher.focused) |widget| ui.widgets.button.press(widget),
            c.XKB_KEY_Escape, c.XKB_KEY_BackSpace => {
                self.selected[0] = 0;
                self.invalidate();
            },
            c.XKB_KEY_Page_Down, c.XKB_KEY_Page_Up => if (self.selected[0] == 0) {
                self.page = if (sym == c.XKB_KEY_Page_Up) self.page -| 1 else @min(self.page + 1, self.pages - 1);
                self.invalidate();
            },
            else => return,
        }
        self.dirty = true;
    }
    pub fn keyRepeats(_: *App, _: u32, _: []const u8) bool {
        return false;
    }

    pub fn render(self: *App, cr: *c.cairo_t) void {
        self.ensureLayout();
        c.cairo_set_operator(cr, c.CAIRO_OPERATOR_SOURCE);
        ui.cairo.setSource(cr, ui.theme.global.app_bg);
        c.cairo_paint(cr);
        c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);
        ui.input.active_dispatcher = &self.dispatcher;
        defer ui.input.active_dispatcher = null;
        var layer = ui.cairo.Layer.begin(cr, .{ .x = 0, .y = 0, .w = @floatFromInt(self.w), .h = @floatFromInt(self.h) }) orelse return;
        ui.paint.paint(&self.root, &layer.renderer);
        layer.finish();
    }
};
