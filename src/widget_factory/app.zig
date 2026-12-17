//! RediWM Widget Factory: every shared control, every state at once, page by
//! page (`pages.zig`), in the spirit of gtk4-widget-factory. For theme authors,
//! and for the theme editor's preview session.
const std = @import("std");
const ui = @import("ui");
const i18n = @import("i18n");
const c = @import("c_gfx");
const cairo = ui.cairo;
const theme = ui.theme;
const W = ui.layout.Widget;
const gallery = @import("gallery.zig");
const pages = @import("pages.zig");
const a = std.heap.c_allocator;

const page_ids = std.enums.values(pages.Id);
const sidebar_width: f32 = 196;
const nav_row_height: f32 = 34;
const header_height: f32 = 64;
const margin: f32 = 24;
const wheel_px: f32 = 48;

pub const App = struct {
    w: i32 = 1240,
    h: i32 = 820,
    scale: i32 = 1,
    density: f64 = 1,
    dirty: bool = true,
    closed: bool = false,
    suspended: bool = false,
    focused: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,
    animating: bool = false,
    px: f32 = -1,
    py: f32 = -1,

    current: pages.Id = .buttons,
    /// A page picked from the sidebar, applied once its click has returned.
    pending: ?pages.Id = null,
    /// Owns the page and everything its widgets borrow, live text included
    /// (fields grow their value in this arena as they are typed into).
    arena: std.heap.ArenaAllocator = .init(a),
    page: ?*gallery.Page = null,
    scroll: f32 = 0,
    live: ui.input.Dispatcher = .{},

    nav_rows: [page_ids.len]W = undefined,
    nav_labels: [page_ids.len][1]W = undefined,
    nav_root: W = .{ .kind = .container },
    nav: ui.input.Dispatcher = .{},
    nav_built: bool = false,

    pub fn deinit(self: *App) void {
        self.live.reset();
        self.nav.reset();
        self.arena.deinit();
    }

    pub fn getTitle(_: *App) [*:0]const u8 {
        return i18n.trZ("Widget Factory");
    }
    pub fn requestClose(self: *App) void {
        self.closed = true;
    }
    pub fn setSuspended(self: *App, suspended: bool) void {
        self.suspended = suspended;
        if (suspended) self.cancelDrag();
        self.dirty = true;
    }
    /// A theme reload rebuilds the page: cells copy palettes (Relief) and
    /// colours (swatches) from the theme.
    pub fn themeChanged(self: *App) void {
        self.showPage(self.current);
    }

    pub fn resize(self: *App, width: i32, height: i32) void {
        self.w = width;
        self.h = height;
        self.dirty = true;
    }

    fn ensure(self: *App) void {
        if (!self.nav_built) {
            self.nav_built = true;
            const pal = theme.global;
            for (&self.nav_rows, &self.nav_labels, page_ids, 0..) |*row, *label, id, index| {
                label.* = .{.{ .kind = .{ .text = .{ .content = id.title(), .font_size = pal.app_text_size, .color = pal.sidebarForeground() } } }};
                row.* = .{ .kind = .{ .row = .{
                    .label = id.title(),
                    .selected = id == self.current,
                    .owner = self,
                    .id = index,
                    .on_click = pickPage,
                } }, .children = label, .@"align" = .center, .padding = .{ .left = 14, .right = 10 } };
            }
            self.nav_root.children = &self.nav_rows;
            self.nav_root.linkParents();
        }
        if (self.page == null) self.showPage(self.current);
    }

    fn showPage(self: *App, id: pages.Id) void {
        self.live.reset();
        self.page = null;
        _ = self.arena.reset(.retain_capacity);
        self.current = id;
        self.scroll = 0;
        self.page = pages.build(self.arena.allocator(), id, theme.global) catch |err| blk: {
            std.log.err("widget factory: cannot build the {s} page: {s}", .{ @tagName(id), @errorName(err) });
            break :blk null;
        };
        if (self.nav_built) for (&self.nav_rows, page_ids) |*row, page_id| {
            row.kind.row.selected = page_id == id;
        };
        self.dirty = true;
    }

    fn pickPage(owner: ?*anyopaque, index: usize) void {
        const self: *App = @ptrCast(@alignCast(owner.?));
        self.pending = page_ids[index];
    }

    fn applyPending(self: *App) void {
        const id = self.pending orelse return;
        self.pending = null;
        if (id != self.current) self.showPage(id);
    }

    fn content(self: *const App) gallery.Box {
        const x = sidebar_width + margin;
        return .{ .x = x, .y = header_height, .w = @as(f32, @floatFromInt(self.w)) - x - margin, .h = @as(f32, @floatFromInt(self.h)) - header_height };
    }

    fn inContent(self: *const App, x: f32, y: f32) bool {
        const box = self.content();
        return x >= sidebar_width and y >= box.y;
    }

    /// Lays out the sidebar and the page, keeping the scroll in range.
    fn layout(self: *App) void {
        const page = self.page orelse return;
        // The sidebar outlives theme reloads: take its ink from the theme now.
        for (&self.nav_labels) |*label| label[0].kind.text.color = theme.global.sidebarForeground();
        // Hit testing starts at the root and stops outside its box.
        self.nav_root.computed_x = 0;
        self.nav_root.computed_y = 0;
        self.nav_root.computed_width = sidebar_width;
        self.nav_root.computed_height = @floatFromInt(self.h);
        for (&self.nav_rows, 0..) |*row, index| {
            ui.measure.measure(row, sidebar_width - 24, nav_row_height);
            ui.arrange.arrange(row, 12, header_height + @as(f32, @floatFromInt(index)) * (nav_row_height + 2), sidebar_width - 24, nav_row_height);
        }
        const box = self.content();
        const height = page.arrange(box.x, box.y, box.w, box.h, self.scroll);
        const limit = @max(0, height - box.h);
        if (self.scroll > limit) {
            self.scroll = limit;
            _ = page.arrange(box.x, box.y, box.w, box.h, self.scroll);
        }
    }

    pub fn cancelDrag(self: *App) void {
        self.px = -1;
        self.py = -1;
        if (self.page) |page| {
            if (self.live.pressed) |widget| if (widget.kind == .button) ui.widgets.button.setState(widget, .idle);
            self.live.pressed = null;
            self.live.pointerLeave(&page.live_root);
        }
        self.nav.pointerLeave(&self.nav_root);
        self.dirty = true;
    }
    pub fn pointerLeave(self: *App) void {
        self.cancelDrag();
    }
    pub fn cursorName(self: *App) [*:0]const u8 {
        if (self.live.overText()) return "text";
        return if (self.live.hovered != null or self.nav.hovered != null) "pointer" else "default";
    }

    pub fn handleMotion(self: *App, x: f64, y: f64) void {
        self.ensure();
        self.px = @floatCast(x);
        self.py = @floatCast(y);
        const page = self.page orelse return;
        self.nav.pointerMotion(&self.nav_root, self.px, self.py);
        // Controls scrolled under the header are out of reach.
        if (self.inContent(self.px, self.py) or self.live.pressed != null or self.live.slider_drag != null)
            self.live.pointerMotion(&page.live_root, self.px, self.py)
        else
            self.live.pointerLeave(&page.live_root);
        self.dirty = true;
    }

    pub fn handleButton(self: *App, code: u32, pressed: bool) void {
        self.ensure();
        if (code != 0x110) return;
        const page = self.page orelse return;
        if (pressed) {
            self.nav.pointerButtonDown(&self.nav_root, self.px, self.py);
            if (self.inContent(self.px, self.py)) self.live.pointerButtonDown(&page.live_root, self.px, self.py);
        } else {
            self.nav.pointerButtonUp(&self.nav_root, self.px, self.py);
            self.live.pointerButtonUp(&page.live_root, self.px, self.py);
        }
        self.applyPending();
        self.dirty = true;
    }

    pub fn handleAxis(self: *App, _: f64, dy: f64) void {
        self.ensure();
        const page = self.page orelse return;
        const delta: f32 = @floatCast(dy);
        if (self.inContent(self.px, self.py) and self.live.scrollWheel(&page.live_root, self.px, self.py, delta, ui.anim.nowMs())) {
            self.dirty = true;
            return;
        }
        self.scroll = @max(0, self.scroll + delta);
        self.dirty = true;
    }

    pub fn handleKey(self: *App, sym: u32, text: []const u8) void {
        self.ensure();
        self.dirty = true;
        if (self.ctrl and (sym == c.XKB_KEY_q or sym == c.XKB_KEY_w)) return self.requestClose();
        if (self.ctrl and (sym == c.XKB_KEY_Page_Down or sym == c.XKB_KEY_Page_Up)) {
            const index = std.mem.indexOfScalar(pages.Id, page_ids, self.current).?;
            const next = if (sym == c.XKB_KEY_Page_Down) (index + 1) % page_ids.len else (index + page_ids.len - 1) % page_ids.len;
            return self.showPage(page_ids[next]);
        }
        const page = self.page orelse return;
        if (sym == c.XKB_KEY_Tab or sym == c.XKB_KEY_ISO_Left_Tab) {
            _ = self.live.focusNext(&page.live_root, self.shift or sym == c.XKB_KEY_ISO_Left_Tab);
            return;
        }
        const focused = self.live.focused orelse {
            switch (sym) {
                c.XKB_KEY_Page_Down, c.XKB_KEY_space => self.scroll += self.content().h * 0.8,
                c.XKB_KEY_Page_Up => self.scroll = @max(0, self.scroll - self.content().h * 0.8),
                c.XKB_KEY_Home => self.scroll = 0,
                else => {},
            }
            return;
        };
        if (sym == c.XKB_KEY_Escape and focused.kind != .select) return self.live.focus(&page.live_root, null);
        const activate = sym == c.XKB_KEY_Return or sym == c.XKB_KEY_KP_Enter or sym == c.XKB_KEY_space;
        if (activate) switch (focused.kind) {
            .button => return ui.widgets.button.press(focused),
            .toggle => return ui.widgets.toggle.toggle(focused),
            .checkbox => return ui.widgets.checkbox.toggle(focused),
            .row => |data| return if (data.on_click) |click| {
                focused.kind.row.selected = true;
                click(data.owner, data.id);
            },
            else => {},
        };
        const key: ?ui.input.Key = switch (sym) {
            c.XKB_KEY_BackSpace => .backspace,
            c.XKB_KEY_Delete => .delete,
            c.XKB_KEY_Left => .left,
            c.XKB_KEY_Right => .right,
            c.XKB_KEY_Up => .up,
            c.XKB_KEY_Down => .down,
            c.XKB_KEY_Home => .home,
            c.XKB_KEY_End => .end,
            c.XKB_KEY_Page_Up => .page_up,
            c.XKB_KEY_Page_Down => .page_down,
            c.XKB_KEY_Escape => .escape,
            c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => .enter,
            else => if (self.ctrl and sym == c.XKB_KEY_a) .select_all else if (!self.ctrl and !self.alt and text.len > 0) .{ .char = text } else null,
        };
        if (key) |k| {
            // Typed text grows in the page arena, which a page change frees.
            const outcome = self.live.keyEvent(self.arena.allocator(), k, .{ .shift = self.shift }) catch return;
            _ = outcome;
        }
    }

    pub fn keyRepeats(self: *App, sym: u32, text: []const u8) bool {
        if (self.ctrl or self.alt) return false;
        return sym == c.XKB_KEY_BackSpace or sym == c.XKB_KEY_Left or sym == c.XKB_KEY_Right or
            sym == c.XKB_KEY_Up or sym == c.XKB_KEY_Down or (self.live.focused != null and text.len > 0);
    }

    pub fn onLoop(self: *App, now: i64) void {
        const page = self.page orelse return;
        var active = false;
        if (ui.widgets.scroll_container.stepGlides(&page.live_root, now, 1)) active = true;
        if (ui.widgets.scroll_container.stepBars(&page.live_root, now).active) active = true;
        if (self.live.focused != null and self.live.caret.animating(now)) active = true;
        if (active) self.dirty = true;
        self.animating = active;
    }

    pub fn render(self: *App, cr: *c.cairo_t) void {
        self.ensure();
        self.layout();
        const pal = theme.global;
        const width: f32 = @floatFromInt(self.w);
        const height: f32 = @floatFromInt(self.h);
        cairo.setSource(cr, pal.app_bg);
        c.cairo_set_operator(cr, c.CAIRO_OPERATOR_SOURCE);
        c.cairo_paint(cr);
        c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);
        cairo.setSource(cr, pal.app_sidebar);
        c.cairo_rectangle(cr, 0, 0, sidebar_width, height);
        c.cairo_fill(cr);
        cairo.setSource(cr, pal.sidebarForeground());
        cairo.drawText(cr, i18n.tr("Widget Factory"), 26, 40, cairo.headingSize(), true);
        if (self.page) |page| {
            cairo.setSource(cr, pal.window_fg);
            cairo.drawText(cr, page.title, sidebar_width + margin, 42, pal.settings_title_size * 1.3, true);
        }
        const layer_value = cairo.Layer.begin(cr, .{ .x = 0, .y = 0, .w = width, .h = height }) orelse return;
        var layer = layer_value;
        const previous = ui.input.active_dispatcher;
        defer ui.input.active_dispatcher = previous;
        ui.input.active_dispatcher = &self.nav;
        ui.paint.paint(&self.nav_root, &layer.renderer);
        if (self.page) |page| {
            const box = self.content();
            layer.renderer.clip = .{ .x = sidebar_width, .y = box.y, .w = width - sidebar_width, .h = box.h };
            page.paint(&layer.renderer, &self.live);
            layer.renderer.clip = null;
        }
        layer.finish();
    }
};

test "pages switch from the sidebar only after the click returns" {
    var app: App = .{};
    defer app.deinit();
    app.ensure();
    try std.testing.expectEqual(pages.Id.buttons, app.current);
    App.pickPage(&app, 2);
    try std.testing.expectEqual(pages.Id.buttons, app.current);
    app.applyPending();
    try std.testing.expectEqual(pages.Id.choice, app.current);
    try std.testing.expect(app.nav_rows[2].kind.row.selected and !app.nav_rows[0].kind.row.selected);
}

test "clicking a sidebar entry opens its page" {
    var app: App = .{};
    defer app.deinit();
    app.ensure();
    app.layout();
    for (page_ids, 0..) |id, index| {
        const row = &app.nav_rows[index];
        const x = row.computed_x + row.computed_width / 2;
        const y = row.computed_y + row.computed_height / 2;
        app.handleMotion(x, y);
        app.handleButton(0x110, true);
        app.handleButton(0x110, false);
        try std.testing.expectEqual(id, app.current);
        app.layout();
    }
}

/// WCAG contrast ratio of two opaque colours.
fn contrast(first: [4]f32, second: [4]f32) f32 {
    const luminance = struct {
        fn of(color: [4]f32) f32 {
            var sum: f32 = 0;
            for (color[0..3], [_]f32{ 0.2126, 0.7152, 0.0722 }) |channel, weight| {
                const linear = if (channel <= 0.04045) channel / 12.92 else std.math.pow(f32, (channel + 0.055) / 1.055, 2.4);
                sum += weight * linear;
            }
            return sum;
        }
    }.of;
    const x = luminance(first);
    const y = luminance(second);
    return (@max(x, y) + 0.05) / (@min(x, y) + 0.05);
}

test "the sidebar takes its colours from the theme in use, also after a reload" {
    const saved = theme.global;
    defer theme.global = saved;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var app: App = .{};
    defer app.deinit();
    // A dark theme first, then a live switch to a light one: the labels built
    // under the first must not keep its ink.
    for ([_][]const u8{ "rediwm-dark", "rediwm-light" }) |id| for (ui.theme_presets.every) |preset| if (std.mem.eql(u8, preset.id, id)) {
        theme.global = (try theme.parse(arena.allocator(), preset.bytes)).forApp();
        app.themeChanged();
        app.ensure();
        app.layout();
        for (app.nav_labels) |label| try std.testing.expectEqual(theme.global.sidebarForeground(), label[0].kind.text.color);
    };
    // Every shipped theme keeps the sidebar and page text readable.
    for (ui.theme_presets.every) |preset| {
        const palette = (try theme.parse(arena.allocator(), preset.bytes)).forApp();
        var sidebar = palette.app_sidebar;
        var page = palette.app_bg;
        sidebar[3] = 1;
        page[3] = 1;
        std.testing.expect(contrast(palette.sidebarForeground(), sidebar) >= 3) catch |err| {
            std.debug.print("{s}: sidebar text contrast {d:.2}\n", .{ preset.id, contrast(palette.sidebarForeground(), sidebar) });
            return err;
        };
        std.testing.expect(contrast(palette.window_fg, page) >= 3) catch |err| {
            std.debug.print("{s}: page text contrast {d:.2}\n", .{ preset.id, contrast(palette.window_fg, page) });
            return err;
        };
    }
}
