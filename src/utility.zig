//! A small form for standalone app-kit windows. Controls live in a single
//! shared widget tree. Names survive rebuilds and identify drag targets,
//! keyboard focus and client-inspection bounds. Callbacks only queue work.
const std = @import("std");
const kit = @import("app_kit");
const ui = kit.ui;
const tr = kit.i18n.tr;
const c = kit.c;
const Widget = ui.layout.Widget;
const inspect = ui.client_inspection;
const cairo = ui.cairo;
const a = std.heap.c_allocator;
const wake = @import("platform").wake;

pub const Menu = @import("utility_menu.zig");
pub const Rect = cairo.Rect;
pub fn eq(first: []const u8, second: []const u8) bool {
    return std.mem.eql(u8, first, second);
}

pub fn box(x: f32, y: f32, w: f32, h: f32) Rect {
    return .{ .x = x, .y = y, .w = w, .h = h };
}

pub fn bounds(node: *const Widget) Rect {
    return box(node.computed_x, node.computed_y, node.computed_width, node.computed_height);
}

pub fn suffix(id: []const u8, prefix: []const u8) ?[]const u8 {
    return if (std.mem.startsWith(u8, id, prefix)) id[prefix.len..] else null;
}

pub fn indexOf(id: []const u8, prefix: []const u8) ?usize {
    return std.fmt.parseInt(usize, suffix(id, prefix) orelse return null, 10) catch null;
}

/// A single task owned by the window. Start only after its arguments
/// have stable addresses. Poll fd and join before inspecting its result.
pub const Worker = struct {
    fd: c_int = -1,
    thread: ?std.Thread = null,

    pub fn start(self: *Worker, comptime task: anytype, args: anytype) !void {
        std.debug.assert(self.thread == null);
        const fd = wake.create() orelse return error.NoWakeDescriptor;
        errdefer _ = c.close(fd);
        self.thread = try std.Thread.spawn(.{}, struct {
            fn run(signal: c_int, parameters: @TypeOf(args)) void {
                defer wake.signal(signal);
                @call(.auto, task, parameters);
            }
        }.run, .{ fd, args });
        self.fd = fd;
    }

    pub fn finish(self: *Worker) void {
        const thread = self.thread orelse return;
        thread.join();
        _ = c.close(self.fd);
        self.* = .{};
    }
};

pub const Text = struct {
    bytes: [4096]u8 = undefined,
    len: usize = 0,

    pub fn get(self: *const Text) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn set(self: *Text, value: []const u8) !void {
        if (value.len > self.bytes.len) return error.TextTooLong;
        @memmove(self.bytes[0..value.len], value);
        self.len = value.len;
    }
};

const Button = struct {
    size: ui.widgets.button.Size = .md,
    primary: bool = false,
    ghost: bool = false,
    trailing: ?ui.layout.IconId = null,
    enabled: bool = true,
    selected: bool = false,
    icon: ?ui.layout.IconId = null,
};
const Style = enum { body, heading, detail };
const Label = struct { area: Rect, text: []const u8, style: Style };

pub const Panel = struct {
    arena: std.heap.ArenaAllocator = .init(a),
    root: Widget = .{ .kind = .container },
    widgets: [240]Widget = undefined,
    labels: [80]Label = undefined,
    count: usize = 0,
    label_count: usize = 0,
    input: ui.input.Dispatcher = .{},
    clicked: ?usize = null,
    edited: ?usize = null,
    status: Text = .{},
    inline_status: bool = false,
    focus_after: ?[]const u8 = null,
    copy: ?[]const u8 = null,
    paste: bool = false,
    status_inset: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    pub fn fmt(self: *Panel, comptime format: []const u8, args: anytype) []const u8 {
        return std.fmt.allocPrint(self.arena.allocator(), format, args) catch "";
    }

    pub fn translated(self: *Panel, format: []const u8, args: anytype) []const u8 {
        return kit.i18n.allocPrint(self.arena.allocator(), format, args) catch "";
    }

    pub fn message(self: *Panel, format: []const u8, args: anytype) void {
        const rendered = kit.i18n.fmt(&self.status.bytes, format, args) catch {
            self.status.set(tr("Message too long")) catch unreachable;
            return;
        };
        self.status.len = rendered.len;
    }

    pub fn report(self: *Panel, comptime Model: type, err: anyerror) void {
        const reason: []const u8 = switch (err) {
            error.ExpectedRegularFile => tr("Choose a regular file."),
            error.AccessDenied, error.PermissionDenied => tr("Permission denied"),
            error.NoSpaceLeft => tr("Not enough disk space"),
            error.CannotConnect => tr("Could not connect"),
            error.FileNotFound => tr("File not found"),
            error.PathAlreadyExists => tr("The destination already exists"),
            error.DriveDisconnected => tr("The selected drive is no longer available"),
            else => if (@hasDecl(Model, "explain")) Model.explain(err) else @errorName(err),
        };
        self.message("{reason}", .{ .reason = reason });
    }

    pub fn label(self: *Panel, area: Rect, text: []const u8, style: Style) void {
        std.debug.assert(self.label_count < self.labels.len);
        self.labels[self.label_count] = .{ .area = area, .text = text, .style = style };
        self.label_count += 1;
    }

    fn add(self: *Panel, area: Rect, name: ?[]const u8, kind: ui.layout.WidgetKind) void {
        std.debug.assert(self.count < self.widgets.len);
        const node = &self.widgets[self.count];
        self.count += 1;
        node.* = .{ .kind = kind, .name = name };
        ui.arrange.arrange(node, area.x, area.y, @max(1, area.w), @max(1, area.h));
    }

    pub fn button(self: *Panel, area: Rect, name: []const u8, text: []const u8, options: Button) void {
        self.add(area, name, .{ .button = .{
            .owner = self,
            .id = self.count,
            .on_click = click,
            .label = text,
            .size = options.size,
            .leading_icon = if (text.len > 0) options.icon else null,
            .icon = if (text.len == 0) options.icon else null,
            .trailing_icon = options.trailing,
            .variant = if (options.primary) .primary else if (options.ghost) .ghost else .secondary,
            .state = if (options.enabled) .idle else .disabled,
            .radius = ui.theme.global.field_radius,
            .selected = options.selected,
        } });
    }

    /// Virtual lists supply only the visible rows. The ordinary scroll
    /// container owns the gutter, thumb, feedback, paging and pointer grab.
    pub fn listBar(self: *Panel, name: []const u8, area: Rect, state: ui.layout.ScrollState) void {
        self.add(area, name, .{ .scroll_container = state });
        const node = &self.widgets[self.count - 1];
        node.direction = .column;
        node.kind.scroll_container = state;
        ui.arrange.rearrange(node);
        if (state.drag.active) self.input.scroll_drag = node;
        if (state.thumb_hover) self.input.thumb_hover = node;
    }

    pub fn visual(self: *Panel, area: Rect, kind: ui.layout.WidgetKind) void {
        self.add(area, null, kind);
    }

    pub const Part = struct { area: Rect, kind: ui.layout.WidgetKind };

    pub fn row(self: *Panel, area: Rect, name: []const u8, selected: bool, parts: []const Part) void {
        self.add(area, name, .{ .row = .{ .owner = self, .id = self.count, .on_click = click, .selected = selected } });
        const children = self.arena.allocator().alloc(Widget, parts.len) catch return;
        for (children, parts) |*child, part| {
            child.* = .{ .kind = part.kind };
            const rect = part.area;
            ui.arrange.arrange(child, rect.x, rect.y, rect.w, rect.h);
        }
        self.widgets[self.count - 1].children = children;
    }

    pub fn toggle(self: *Panel, area: Rect, name: []const u8, on: bool, enabled: bool) void {
        self.add(area, name, .{ .toggle = .{ .owner = self, .id = self.count, .on_change = switched, .on = on, .disabled = !enabled } });
    }

    fn switched(owner: ?*anyopaque, id: usize, _: bool) void {
        click(owner, id);
    }

    pub fn select(self: *Panel, area: Rect, name: []const u8, labels: []const []const u8, selected: ?usize) void {
        const options = self.arena.allocator().dupe([]const u8, labels) catch return;
        for (options) |*option| option.* = self.arena.allocator().dupe(u8, option.*) catch return;
        self.add(area, name, .{ .select = .{ .owner = self, .id = self.count, .labels = options, .selected = selected, .on_change = picked } });
    }

    pub fn picker(self: *Panel, area: Rect, name: []const u8, title: []const u8, labels: []const []const u8, enabled: bool) void {
        const index = self.count;
        self.select(area, name, labels, null);
        if (self.count == index) return;
        const data = &self.widgets[index].kind.select;
        data.placeholder = title;
        data.disabled = !enabled;
    }

    fn picked(owner: ?*anyopaque, id: usize, _: usize) void {
        click(owner, id);
    }

    pub fn percent(self: *Panel, area: Rect, name: []const u8, value: u8) void {
        self.add(box(area.x, area.y, area.w - 54, area.h), name, .{ .slider = .{
            .owner = self,
            .id = self.count,
            .on_change = slide,
            .min = 0,
            .max = 100,
            .step = 1,
            .value = @floatFromInt(value),
        } });
        self.visual(box(area.x + area.w - 48, area.y, 48, area.h), .{ .text = .{
            .content = self.fmt("{d}%", .{value}),
            .centered = true,
            .color = ui.theme.global.window_fg,
            .font_size = cairo.textSize(),
        } });
    }

    fn slide(owner: ?*anyopaque, id: usize, value: f32) void {
        const self: *Panel = @ptrCast(@alignCast(owner.?));
        const readout = &self.widgets[id + 1].kind.text;
        readout.content = self.fmt("{d}%", .{@as(u8, @intFromFloat(value))});
        self.edited = id;
    }

    pub fn search(self: *Panel, area: Rect, name: []const u8, value: []const u8, placeholder: []const u8) void {
        const index = self.count;
        self.field(area, name, value, placeholder);
        if (self.count > index) self.widgets[index].kind.text_input.field.leading_icon = .search;
    }

    pub fn field(self: *Panel, area: Rect, name: []const u8, value: []const u8, placeholder: []const u8) void {
        const copy = self.arena.allocator().dupe(u8, value) catch return;
        self.add(area, name, .{ .text_input = .{
            .owner = self,
            .id = self.count,
            .on_change = edit,
            .value = copy,
            .cursor_pos = copy.len,
            .placeholder = placeholder,
            .field = .{ .size = .md },
        } });
    }

    fn click(owner: ?*anyopaque, id: usize) void {
        const self: *Panel = @ptrCast(@alignCast(owner.?));
        self.clicked = id;
    }
    fn edit(owner: ?*anyopaque, id: usize, _: []const u8) void {
        const self: *Panel = @ptrCast(@alignCast(owner.?));
        self.edited = id;
    }

    pub fn find(self: *Panel, name: []const u8) ?*Widget {
        for (self.root.children) |*node| if (eq(node.name orelse continue, name)) return node;
        return null;
    }

    fn hit(self: *Panel, x: f32, y: f32) ?[]const u8 {
        const node = ui.input.findInteractive(ui.input.hitTest(&self.root, x, y)) orelse return null;
        if (node.kind == .button and node.kind.button.state == .disabled) return null;
        return node.name;
    }

    fn editing(self: *Panel) ?*Widget {
        const node = self.input.focused orelse return null;
        return if (node.kind == .text_input) node else null;
    }

    fn rebuild(self: *Panel, model: anytype, w: i32, h: i32) void {
        var toggles: ui.widgets.toggle.Saved = .{};
        var choices: ui.widgets.select.Saved = .{};
        var sliders: ui.widgets.slider.Saved = .{};
        ui.widgets.toggle.capture(&self.root, &toggles);
        ui.widgets.select.capture(&self.root, &choices, self.input.focused);
        ui.widgets.slider.capture(&self.root, &sliders);
        // Slider capture borrows names, which can live in the layout arena.
        var names: [ui.widgets.slider.Saved.capacity][128]u8 = undefined;
        for (sliders.names[0..sliders.count], 0..) |*name, i| {
            if (name.len > names[i].len) {
                name.* = "";
                continue;
            }
            @memcpy(names[i][0..name.len], name.*);
            name.* = names[i][0..name.len];
        }
        var saved: Text = .{};
        const old = if (self.editing()) |node| node.kind.text_input else null;
        if (self.input.focused) |node| saved.set(node.name.?) catch {};
        if (@hasDecl(@TypeOf(model.*), "captureBars")) model.captureBars(self);
        self.input.reset();
        self.root.children = &.{};
        _ = self.arena.reset(.retain_capacity);
        self.w = @floatFromInt(w);
        self.h = @floatFromInt(h);
        self.count = 0;
        self.label_count = 0;
        self.inline_status = false;
        self.status_inset = 0;
        ui.arrange.arrange(&self.root, 0, 0, self.w, self.h);
        model.layout(self);
        self.root.children = self.widgets[0..self.count];
        self.root.linkParents();
        ui.widgets.toggle.restore(&self.root, &toggles);
        self.input.hovered = ui.widgets.slider.restore(&self.root, &sliders);
        const next = ui.widgets.select.restore(&self.root, &choices) orelse self.find(self.focus_after orelse saved.get());
        self.focus_after = null;
        if (next) |node| if (old) |data| {
            if (node.kind == .text_input and eq(node.name.?, saved.get())) {
                const field_data = &node.kind.text_input;
                // A new value might have different UTF-8 boundaries.
                if (data.cursor_pos <= field_data.value.len and std.unicode.utf8ValidateSlice(field_data.value[0..data.cursor_pos]))
                    field_data.cursor_pos = data.cursor_pos;
                if (data.selection_anchor) |pos| {
                    if (pos <= field_data.value.len and std.unicode.utf8ValidateSlice(field_data.value[0..pos]))
                        field_data.selection_anchor = pos;
                }
            }
        };
        self.input.focus(&self.root, next);
    }

    fn draw(self: *Panel, cr: *c.cairo_t) void {
        const tokens = ui.theme.global;
        cairo.setSource(cr, tokens.window_fg);
        for (self.labels[0..self.label_count]) |item| {
            const size = switch (item.style) {
                .heading => cairo.headingSize(),
                .body => cairo.textSize(),
                .detail => cairo.statusSize(),
            };
            const area = item.area;
            cairo.drawEllipsis(cr, item.text, area.x, area.y + area.h / 2 + size * 0.35, @max(1, area.w), size, item.style == .heading);
        }
        if (!self.inline_status) cairo.drawEllipsis(cr, self.status.get(), 18, self.h - 14, self.w - 36 - self.status_inset, cairo.statusSize(), false);
        var layer = cairo.Layer.begin(cr, box(0, 0, self.w, self.h)) orelse return;
        const previous = ui.input.active_dispatcher;
        defer ui.input.active_dispatcher = previous;
        ui.input.active_dispatcher = &self.input;
        ui.paint.paint(&self.root, &layer.renderer);
        layer.finish();
    }
};

pub fn Window(comptime Model: type) type {
    return struct {
        const Self = @This();
        model: *Model,
        panel: Panel = .{},
        menu: ?Menu = null,
        w: i32 = Model.options.default_width,
        h: i32 = Model.options.default_height,
        scale: i32 = 1,
        density: f64 = 1,
        dirty: bool = true,
        closed: bool = false,
        suspended: bool = false,
        focused: bool = false,
        ctrl: bool = false,
        shift: bool = false,
        alt: bool = false,
        animating: bool = false,
        px: f32 = -1,
        py: f32 = -1,
        damage: ui.repaint.Region = .whole,
        paste_requested: bool = false,
        media_paste: bool = false,
        clipboard_revision: u64 = 0,
        clipboard: []u8 = &.{},
        caret_visible: bool = true,
        bars: ui.widgets.scroll_container.BarStep = .{},

        pub fn deinit(self: *Self) void {
            self.panel.input.reset();
            self.panel.arena.deinit();
            a.free(self.clipboard);
        }
        pub fn getTitle(_: *Self) [*:0]const u8 {
            return Model.title;
        }
        pub fn requestClose(self: *Self) void {
            if (@hasDecl(Model, "allowClose") and !self.model.allowClose(&self.panel)) {
                self.invalidate();
                return;
            }
            self.closed = true;
        }
        pub fn setSuspended(self: *Self, value: bool) void {
            self.suspended = value;
            if (value) self.cancelDrag();
            self.invalidate();
        }
        fn invalidate(self: *Self) void {
            self.dirty = true;
            self.damage = .whole;
        }
        fn rebuild(self: *Self) void {
            // A worker or resize can rebuild the tree mid-drag. Commit the
            // pending value before its widget slot changes identity.
            if (self.panel.input.slider_drag != null) self.applyEdit();
            self.panel.rebuild(self.model, self.w, self.h);
            self.invalidate();
        }
        pub fn themeChanged(self: *Self) void {
            self.rebuild();
        }
        pub fn resize(self: *Self, w: i32, h: i32) void {
            self.menu = null;
            self.w = w;
            self.h = h;
            self.rebuild();
        }
        pub fn cancelDrag(self: *Self) void {
            self.px = -1;
            self.py = -1;
            const input = &self.panel.input;
            if (input.scroll_drag) |node| {
                ui.widgets.scroll_container.endDrag(node);
                input.scroll_drag = null;
            }
            if (input.pressed) |node| ui.input.setButtonOrRowState(node, .idle);
            input.pressed = null;
            if (input.slider_drag) |node| {
                ui.widgets.slider.endDrag(node);
                input.slider_drag = null;
                self.flush();
            }
            input.pointerLeave(&self.panel.root);
            input.setHovered(null);
            self.invalidate();
        }
        pub fn pointerLeave(self: *Self) void {
            self.cancelDrag();
        }
        pub fn cursorName(self: *Self) [*:0]const u8 {
            if (self.panel.input.overText()) return "text";
            if (self.panel.input.hovered) |node| if (node.kind == .button or node.kind == .row) return "pointer";
            return "default";
        }
        pub fn repaintPending(self: *const Self) bool {
            return !self.damage.isEmpty();
        }
        pub fn frameDamage(self: *Self) ui.repaint.Region {
            const damage = self.damage;
            self.damage.clear();
            return damage;
        }
        fn damageNode(self: *Self, node: ?*Widget) void {
            const area = bounds(node orelse return);
            self.damage.add(.around(area.x, area.y, area.w, area.h));
        }
        pub fn handleMotion(self: *Self, x: f64, y: f64) void {
            const input = &self.panel.input;
            self.damageNode(input.hovered);
            self.damageNode(input.text_drag);
            const old_x = self.px;
            const old_y = self.py;
            self.px = @floatCast(x);
            self.py = @floatCast(y);
            if (self.menu) |*menu| {
                const over = menu.row.contains(x, y);
                if (menu.hovered != over) {
                    menu.hovered = over;
                    self.damage.add(.around(@floatCast(menu.row.x), @floatCast(menu.row.y), @floatCast(menu.row.w), @floatCast(menu.row.h)));
                }
                return;
            }
            input.pointerMotion(&self.panel.root, self.px, self.py);
            if (@hasDecl(Model, "updateBars") and input.scroll_drag != null and self.model.updateBars(&self.panel)) return self.rebuild();
            if (input.slider_drag) |node| {
                self.damageNode(node);
                self.damageNode(&self.panel.widgets[node.kind.slider.id + 1]);
            }
            if (ui.input.openSelect(&self.panel.root)) |node| {
                const popup = ui.widgets.select.popupBounds(node);
                self.damage.add(.around(popup.x, popup.y, popup.w, popup.h));
            }
            self.damageNode(input.hovered);
            for (self.panel.root.children) |*node| self.damage.addProximity(bounds(node), old_x, old_y, x, y);
        }
        pub fn handleButton(self: *Self, code: u32, pressed: bool) void {
            const panel = &self.panel;
            if (self.menu) |menu| {
                if (pressed) self.closeMenu(code == 0x110 and menu.row.contains(self.px, self.py));
                return;
            }
            if (@hasDecl(Model, "context") and code == 0x111 and pressed and ui.input.openSelect(&panel.root) == null) {
                const id = panel.hit(self.px, self.py) orelse return;
                const action = self.model.context(id) orelse return;
                self.menu = Menu.open(action, self.px, self.py, panel.w, panel.h);
                return self.invalidate();
            }
            if (code != 0x110) return;
            if (pressed) {
                panel.input.pointerButtonDown(&panel.root, self.px, self.py);
                if (@hasDecl(Model, "updateBars") and self.model.updateBars(panel)) return self.rebuild();
            } else {
                const source = if (panel.input.pressed) |node| node.name else null;
                panel.input.pointerButtonUp(&panel.root, self.px, self.py);
                if (@hasDecl(Model, "drag") and source != null) {
                    if (panel.hit(self.px, self.py)) |target| if (!eq(source.?, target)) {
                        if (self.model.drag(panel, source.?, target)) {
                            panel.clicked = null;
                            return self.rebuild();
                        }
                    };
                }
            }
            self.flush();
        }
        fn closeMenu(self: *Self, activate: bool) void {
            const action = self.menu.?.action;
            self.menu = null;
            if (activate) self.model.action(&self.panel, action.id) catch |err| self.panel.report(Model, err);
            self.rebuild();
        }
        pub fn handleAxis(self: *Self, _: f64, dy: f64) void {
            if (self.menu != null) return;
            if (ui.input.openSelect(&self.panel.root)) |node| {
                ui.widgets.select.scroll(node, @floatCast(dy));
                return self.invalidate();
            }
            if (@hasDecl(Model, "scroll") and dy != 0 and self.model.scroll(self.px, self.py, dy)) self.rebuild();
        }
        fn applyEdit(self: *Self) void {
            const panel = &self.panel;
            const id = panel.edited orelse return;
            panel.edited = null;
            if (@hasDecl(Model, "edit")) {
                const node = &panel.widgets[id];
                const value = if (node.kind == .slider) panel.fmt("{d}", .{@as(u8, @intFromFloat(node.kind.slider.value))}) else node.kind.text_input.value;
                self.model.edit(node.name.?, value) catch |err| panel.report(Model, err);
            }
        }
        fn flush(self: *Self) void {
            const panel = &self.panel;
            if (panel.input.slider_drag != null) return self.invalidate();
            const clicked = panel.clicked;
            const edited = panel.edited;
            panel.clicked = null;
            self.applyEdit();
            if (clicked) |id| self.model.action(panel, panel.widgets[id].name.?) catch |err| panel.report(Model, err);
            if (panel.copy) |bytes| {
                self.copyText(bytes);
                panel.copy = null;
            }
            if (@hasField(Model, "closed")) self.closed = self.model.closed;
            if (clicked != null and panel.paste) {
                self.paste_requested = true;
                self.media_paste = true;
                panel.paste = false;
            }
            if (clicked != null or edited != null) self.rebuild() else self.invalidate();
        }
        fn dispatch(self: *Self, key: ui.input.Key) void {
            const node = self.panel.editing() orelse return;
            const data = node.kind.text_input;
            const selected = if (data.selection()) |r| r.end - r.start else 0;
            switch (key) {
                .char, .paste => |bytes| if (data.value.len - selected + bytes.len > 4096 or
                    !std.unicode.utf8ValidateSlice(bytes) or std.mem.indexOfAny(u8, bytes, "\x00\r\n") != null) return,
                else => {},
            }
            const result = self.panel.input.keyEvent(self.panel.arena.allocator(), key, .{ .shift = self.shift }) catch return;
            if (result.copy) |copy| self.copyText(copy);
            self.flush();
        }
        fn copyText(self: *Self, bytes: []const u8) void {
            const owned = a.dupe(u8, bytes) catch return;
            a.free(self.clipboard);
            self.clipboard = owned;
            self.clipboard_revision +%= 1;
        }
        pub fn handleKey(self: *Self, sym: u32, text: []const u8) void {
            const panel = &self.panel;
            const input = &panel.input;
            defer self.invalidate();
            if (self.ctrl and (sym == c.XKB_KEY_q or sym == c.XKB_KEY_w)) return self.requestClose();
            if (self.menu != null) return self.closeMenu(sym == c.XKB_KEY_Return);
            if (@hasDecl(Model, "shortcut") and ui.input.openSelect(&panel.root) == null and self.model.shortcut(panel, sym, self.ctrl)) return self.rebuild();
            if (sym == c.XKB_KEY_Tab or sym == c.XKB_KEY_ISO_Left_Tab) {
                _ = input.focusNext(&panel.root, self.shift or sym == c.XKB_KEY_ISO_Left_Tab);
                return;
            }
            if (@hasDecl(Model, "submit") and panel.editing() != null and
                (sym == c.XKB_KEY_Return or sym == c.XKB_KEY_KP_Enter))
            {
                if (panel.find(self.model.submit())) |node| {
                    ui.widgets.button.press(node);
                    return self.flush();
                }
            }
            if (input.focused) |node| {
                if (node.kind == .slider or node.kind == .select) {
                    const key: ui.input.Key = switch (sym) {
                        c.XKB_KEY_Left => .left,
                        c.XKB_KEY_Right => .right,
                        c.XKB_KEY_Down => .down,
                        c.XKB_KEY_Up => .up,
                        c.XKB_KEY_Home => .home,
                        c.XKB_KEY_End => .end,
                        c.XKB_KEY_Page_Down => .page_down,
                        c.XKB_KEY_Page_Up => .page_up,
                        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => .enter,
                        c.XKB_KEY_Escape => .escape,
                        else => if (text.len != 0) .{ .char = text } else return,
                    };
                    _ = input.keyEvent(panel.arena.allocator(), key, .{}) catch return;
                    return self.flush();
                }
            }
            if (@hasDecl(Model, "keyAction")) {
                if (self.model.keyAction(sym, input.focused == null)) |id| {
                    if (panel.find(id)) |node| {
                        ui.widgets.button.press(node);
                        return self.flush();
                    }
                }
            }
            if (sym == c.XKB_KEY_Escape) return input.focus(&panel.root, null);
            if (self.ctrl) switch (sym) {
                c.XKB_KEY_a => return self.dispatch(.select_all),
                c.XKB_KEY_x => return self.dispatch(.cut),
                c.XKB_KEY_c => return self.dispatch(.copy),
                c.XKB_KEY_v => {
                    self.media_paste = panel.editing() == null and @hasDecl(Model, "paste");
                    self.paste_requested = self.media_paste or panel.editing() != null;
                    return;
                },
                else => return,
            };
            if (self.alt) return;
            if (sym == c.XKB_KEY_Return or sym == c.XKB_KEY_KP_Enter or sym == c.XKB_KEY_space) {
                if (input.focused) |node| if (node.kind != .text_input) {
                    switch (node.kind) {
                        .button => ui.widgets.button.press(node),
                        .row => ui.input.fireRowClick(node),
                        .toggle => ui.widgets.toggle.toggle(node),
                        else => return,
                    }
                    return self.flush();
                };
            }
            self.dispatch(switch (sym) {
                c.XKB_KEY_Left => .left,
                c.XKB_KEY_Right => .right,
                c.XKB_KEY_Home => .home,
                c.XKB_KEY_End => .end,
                c.XKB_KEY_BackSpace => .backspace,
                c.XKB_KEY_Delete => .delete,
                else => if (text.len > 0) .{ .char = text } else return,
            });
        }
        pub fn keyRepeats(self: *Self, sym: u32, text: []const u8) bool {
            return !self.ctrl and !self.alt and self.panel.editing() != null and ui.key_repeat.editingKey(sym == c.XKB_KEY_BackSpace or sym == c.XKB_KEY_Delete or sym == c.XKB_KEY_Left or sym == c.XKB_KEY_Right, text);
        }
        pub fn clipboardText(self: *Self) []const u8 {
            return self.clipboard;
        }
        pub fn pasteText(self: *Self, text: []const u8) void {
            if (@hasDecl(Model, "paste") and self.media_paste) return self.pasteImage("text/plain", text);
            self.dispatch(.{ .paste = text });
        }
        pub fn wantsImage(self: *Self) bool {
            return @hasDecl(Model, "paste") and self.media_paste;
        }
        pub fn pasteImage(self: *Self, mime: []const u8, bytes: []const u8) void {
            if (@hasDecl(Model, "paste") and self.media_paste) {
                self.media_paste = false;
                self.model.paste(&self.panel, mime, bytes) catch |err| self.panel.report(Model, err);
                self.rebuild();
            }
        }
        pub fn commitComposition(self: *Self, text: []const u8) void {
            _ = self.panel.input.setPreedit("", 0);
            self.dispatch(.{ .char = text });
        }
        pub fn setPreedit(self: *Self, value: kit.window.Preedit) void {
            const pos: i32 = if (value.cursor) |range| @intCast(range[1]) else -1;
            if (self.panel.input.setPreedit(value.text, pos)) self.invalidate();
        }
        pub fn composition(self: *Self) ?kit.window.Composition {
            const node = self.panel.editing() orelse return null;
            const area = bounds(node);
            const inner = ui.widgets.field.arrange(area, node.kind.text_input.field, ui.theme.shellPalette());
            const caret = self.panel.input.caret;
            return .{ .target = std.hash.Wyhash.hash(0, node.name.?), .caret = .{
                .x = @intFromFloat(inner.text.x + caret.offset(ui.anim.nowMs()) - caret.scroll),
                .y = @intFromFloat(area.y + 5),
                .w = 1,
                .h = @intFromFloat(area.h - 10),
            } };
        }
        pub fn fileDropTarget(self: *Self, x: f64, y: f64) ?u64 {
            if (!@hasDecl(Model, "dropTarget")) return null;
            return self.model.dropTarget(self.panel.hit(@floatCast(x), @floatCast(y)));
        }
        pub fn receiveFileDrop(self: *Self, token: u64, data: []const u8) bool {
            if (!@hasDecl(Model, "receive")) return false;
            defer self.rebuild();
            const uris = @import("files/clipboard.zig").decodeUris(a, data) catch return false;
            defer uris.deinit(a);
            if (uris.paths.len == 0) return false;
            self.model.receive(&self.panel, token, uris.paths) catch |err| {
                self.panel.report(Model, err);
                return false;
            };
            return true;
        }
        pub fn pollFds(self: *Self, fds: []c.struct_pollfd) usize {
            if (@hasDecl(Model, "holdUpdates") and self.model.holdUpdates(&self.panel)) return 0;
            return if (@hasDecl(Model, "pollFds")) self.model.pollFds(fds) else 0;
        }
        pub fn pollReady(self: *Self, fds: []const c.struct_pollfd) void {
            if (@hasDecl(Model, "pollReady") and self.model.pollReady(&self.panel, fds)) self.rebuild();
        }
        pub fn timeoutMs(self: *Self, now: i64) ?i64 {
            const hold = @hasDecl(Model, "holdUpdates") and self.model.holdUpdates(&self.panel);
            var timeout = if (@hasDecl(Model, "timeoutMs") and !hold) self.model.timeoutMs(now) else @as(?i64, null);
            if (self.bars.deadline) |deadline| {
                const wait = @max(0, deadline - now);
                timeout = @min(timeout orelse wait, wait);
            }
            if (!self.focused or self.panel.editing() == null) return timeout;
            const caret = self.panel.input.caret;
            const half: i64 = ui.input.caret_config.blink_ms / 2;
            if (half == 0 or caret.blinkExpired(now)) return timeout;
            const next = half - @mod(now - caret.last_edit_ms, half);
            return @min(timeout orelse next, next);
        }
        pub fn onLoop(self: *Self, now: i64) void {
            if (self.panel.w == 0) self.rebuild();
            const input = &self.panel.input;
            self.animating = self.focused and self.panel.editing() != null and input.caret.animating(now);
            const was_active = self.bars.active;
            self.bars = ui.widgets.scroll_container.stepBars(&self.panel.root, now);
            self.animating = self.animating or self.bars.active;
            if (was_active and !self.bars.active) self.invalidate();
            const visible = input.caret.visible(now);
            if (self.animating or (self.panel.editing() != null and visible != self.caret_visible)) self.invalidate();
            self.caret_visible = visible;
        }
        pub fn render(self: *Self, cr: *c.cairo_t) void {
            cairo.setSource(cr, ui.theme.global.app_bg);
            c.cairo_set_operator(cr, c.CAIRO_OPERATOR_SOURCE);
            c.cairo_paint(cr);
            c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);
            if (@hasDecl(Model, "paint")) self.model.paint(&self.panel, cr);
            self.panel.draw(cr);
            if (self.menu) |menu| menu.draw(cr);
        }
        pub fn inspectionSnapshot(self: *Self, allocator: std.mem.Allocator, titlebar: i32, _: u32, _: u32) !inspect.Snapshot {
            var result = try inspect.Snapshot.widgets(self, allocator, titlebar, self.panel.root.children);
            if (self.menu) |menu| result.menu = try menu.snapshot(allocator, titlebar);
            return result;
        }
    };
}

pub fn run(init: std.process.Init, model: anytype) !void {
    const Model = @TypeOf(model.*);
    var app: Window(Model) = .{ .model = model };
    defer app.deinit();
    try kit.window.run(Window(Model), &app, init, Model.options);
}
