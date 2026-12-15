//! Shared modal for Files and desktop. Own the targets until confirmation.
const i18n = @import("i18n");
const std = @import("std");
const c = @import("c_gfx");
const icons = @import("icon_cache.zig");
const shell_ui = @import("ui").cairo;
const theme = @import("ui").theme;
const chrome = @import("ui").window_chrome;
const dialog = @import("ui").widgets.dialog;
const button = @import("ui").widgets.button;
const checkbox = @import("ui").widgets.checkbox;
const Rect = shell_ui.Rect;
const a = std.heap.c_allocator;

fn inside(box: Rect, x: f32, y: f32) bool {
    return x >= box.x and x <= box.x + box.w and y >= box.y and y <= box.y + box.h;
}

pub const Action = enum { none, cancel, toggle, confirm };
pub const Target = enum { none, close, cancel, toggle, confirm };
const interaction = @import("ui").button_interaction;
const dialog_footer = @import("ui").widgets.dialog_footer;
const FooterAction = enum { cancel, confirm };
const Footer = dialog_footer.Footer(FooterAction);

pub const State = struct {
    close_button: interaction.Control = .{},
    cancel_button: interaction.Control = .{},
    confirm_button: interaction.Control = .{},
    placement: dialog.Placement = .{},
    paths: std.ArrayList([]const u8) = .empty,
    name: []const u8 = "",
    folder: bool = false,
    bytes: i64 = 0,
    preview: ?icons.Entry = null,
    permanent: bool = false,
    empty_trash: bool = false,
    sticky_note: bool = false,
    /// Deleting entries that are already in Trash: always permanent, so the
    /// checkbox is gone, as for Empty Trash.
    in_trash: bool = false,
    focus: enum { cancel, toggle, confirm } = .cancel,

    keyboard_focus: bool = false,
    /// The button order this dialog is laid out, painted and hit tested
    /// with, pinned by the host's first frame (`stepButtons`) and moved only
    /// there, so a press always lands on what was painted. Null until then:
    /// the current preference.
    order: ?dialog_footer.Order = null,

    fn currentOrder(self: *const State) dialog_footer.Order {
        return self.order orelse dialog_footer.preferred;
    }

    /// Adopts the preference; true when the buttons moved.
    pub fn followOrder(self: *State) bool {
        const moved = self.order != null and self.order.? != dialog_footer.preferred;
        self.order = dialog_footer.preferred;
        return moved;
    }

    pub fn geometry(self: *const State, w: i32, h: i32) Geometry {
        var geo = Geometry.initOrdered(w, h, self.currentOrder());
        const box = self.placement.box(geo.box(), w, h);
        geo.x = box.x;
        geo.y = box.y;
        if (self.fixedChoice()) {
            geo.toggle.w = 0;
            geo.toggle.h = 0;
        }
        return geo;
    }

    /// Nothing to choose between: the action is permanent either way.
    pub fn fixedChoice(self: *const State) bool {
        return self.empty_trash or self.in_trash or self.sticky_note;
    }

    pub fn pointerButton(self: *State, w: i32, h: i32, x: f64, y: f64, pressed: bool) bool {
        return self.placement.button(Geometry.init(w, h).box(), w, h, x, y, pressed);
    }

    pub fn motion(self: *State, w: i32, h: i32, x: f64, y: f64) bool {
        return self.placement.motion(Geometry.init(w, h).box(), w, h, x, y);
    }

    pub fn deinit(self: *State) void {
        for (self.paths.items) |path| a.free(path);
        self.paths.deinit(a);
        a.free(self.name);
        if (self.preview) |preview| a.free(preview.pixels);
        self.* = .{};
    }

    pub fn add(self: *State, path: []const u8, name: []const u8, folder: bool, bytes: i64, preview: ?icons.Entry) !void {
        const owned = try a.dupe(u8, path);
        errdefer a.free(owned);
        if (self.paths.items.len == 0) {
            const owned_name = try a.dupe(u8, name);
            a.free(self.name);
            self.name = owned_name;
            self.folder = folder;
            self.bytes = bytes;
            if (preview) |image| self.preview = .{ .pixels = try a.dupe(u32, image.pixels), .size = image.size };
        }
        try self.paths.append(a, owned);
    }

    /// Escape cancels. Tab walks the checkbox, then the buttons as shown;
    /// the first Tab only reveals focus, which starts on Cancel. Enter or
    /// Space acts on a revealed focus. Without one, Enter confirms the dialog.
    pub fn key(self: *State, sym: u32) Action {
        if (sym == c.XKB_KEY_Escape) return .cancel;
        if (sym == c.XKB_KEY_Tab or sym == c.XKB_KEY_ISO_Left_Tab) {
            if (!self.keyboard_focus) {
                self.keyboard_focus = true;
                return .none;
            }
            const order = self.tabOrder();
            const items = order.slice();
            const current = for (items, 0..) |item, i| {
                if (item == self.focus) break i;
            } else 0;
            const step = if (sym == c.XKB_KEY_Tab) @as(usize, 1) else items.len - 1;
            self.focus = items[(current + step) % items.len];
            return .none;
        }
        if (sym == c.XKB_KEY_space or ((sym == c.XKB_KEY_Return or sym == c.XKB_KEY_KP_Enter) and self.keyboard_focus)) return switch (self.focus) {
            .cancel => .cancel,
            .toggle => .toggle,
            .confirm => .confirm,
        };
        if (sym == c.XKB_KEY_Return or sym == c.XKB_KEY_KP_Enter) {
            const default: ?FooterAction = .confirm;
            return if (Footer.enterAction(&footerActions(0, 0), default) != null) .confirm else .none;
        }
        return .none;
    }

    const Focus = @FieldType(State, "focus");
    const TabOrder = struct {
        items: [3]Focus = undefined,
        len: usize = 0,
        fn slice(self: *const TabOrder) []const Focus {
            return self.items[0..self.len];
        }
    };

    fn tabOrder(self: *const State) TabOrder {
        var order: TabOrder = .{};
        if (!self.fixedChoice()) {
            order.items[0] = .toggle;
            order.len = 1;
        }
        const seq = Footer.sequence(&footerActions(0, 0), self.currentOrder());
        for (seq.slice()) |index| {
            order.items[order.len] = if (index == 0) .cancel else .confirm;
            order.len += 1;
        }
        return order;
    }

    pub fn stepButtons(self: *State, now: i64, w: i32, h: i32, x: f64, y: f64) interaction.Frame {
        // Moved buttons damage their old and new bounds through the frame.
        _ = self.followOrder();
        const geo = self.geometry(w, h);
        var frame = interaction.Frame.init(now, geo.box(), x, y);
        frame.update(&self.close_button, geo.close, .chrome, .{});
        frame.update(&self.cancel_button, geo.cancel, .secondary, .{ .focused = self.keyboard_focus and self.focus == .cancel });
        frame.update(&self.confirm_button, geo.confirm, .primary, .{ .focused = self.keyboard_focus and self.focus == .confirm });
        return frame;
    }

    pub fn draw(self: *const State, ctx: anytype, w: i32, h: i32, background: ?[4]f32) void {
        const cr: *c.cairo_t = @ptrCast(ctx);
        c.cairo_save(cr);
        defer c.cairo_restore(cr);
        @import("ui").cairo.setSource(cr, dialog.backdropColor());
        c.cairo_paint(cr);
        self.drawWindow(ctx, w, h, background);
    }

    /// Floating compositor prompts have no app-sized backdrop to dim.
    pub fn drawWindow(self: *const State, ctx: anytype, w: i32, h: i32, background: ?[4]f32) void {
        const cr: *c.cairo_t = @ptrCast(ctx);
        c.cairo_save(cr);
        defer c.cairo_restore(cr);
        const geo = self.geometry(w, h);
        c.cairo_translate(cr, geo.x, geo.y);
        var layer = shell_ui.Layer.begin(cr, .{ .x = 0, .y = 0, .w = geo.width, .h = geo.height }) orelse return;
        defer layer.finish();
        const renderer = &layer.renderer;
        var palette = theme.shellPalette();
        palette.font_size = shell_ui.textSize();
        palette.button_font_size = shell_ui.textSize();
        renderer.palette = palette;
        dialog.paintWindowFrame(renderer, layer.local(), background);
        dialog.paintWindowTitle(renderer, layer.local(), if (self.sticky_note) i18n.tr("Delete sticky note?") else if (self.empty_trash) i18n.tr("Empty Trash?") else if (self.paths.items.len > 1) i18n.tr("Delete items?") else if (self.folder) i18n.tr("Delete folder?") else i18n.tr("Delete file?"), .trash, null);
        button.paint(renderer, geo.close, .{ .variant = .chrome, .icon = .close, .label = i18n.tr("Close") }, self.close_button.state);
        // The body is the app surface: it takes the app's foreground, not the dark chrome's.
        const app = theme.global.forApp();
        palette.fg = app.window_fg;
        palette.dim = app.window_dim;
        palette.field_bg = app.field_bg;
        palette.field_border = app.field_border;
        palette.surface_hover = app.surface_hover;
        renderer.palette = palette;
        renderer.drawText(16, geo.header + 16, geo.width - 32, 24, .{
            .content = if (self.permanent) i18n.tr("This cannot be undone.") else if (self.paths.items.len == 1) i18n.tr("You can restore it later from Trash.") else i18n.tr("You can restore them later from Trash."),
            .font_size = shell_ui.textSize(),
            .color = palette.fg,
        });
        const inset_y = geo.header + 50;
        const inset_h = @min(80, geo.toggle.y - inset_y - 16);
        renderer.fillRect(16, inset_y, geo.width - 32, inset_h, .{ .color = palette.app_toolbar, .radius = palette.radius_md, .border_width = 1, .border_color = palette.app_item_border });
        const icon_size = @min(32, inset_h - 12);
        const icon_y = inset_y + (inset_h - icon_size) / 2;
        if (self.preview) |preview| {
            renderer.drawImageCover(28, icon_y, icon_size, icon_size, 0, .{ .pixels = preview.pixels, .width = @intCast(preview.size), .height = @intCast(preview.size) });
        } else renderer.drawIcon(28, icon_y, icon_size, icon_size, .{ .id = if (self.empty_trash) .trash else if (self.folder) .folder else .document, .color = palette.fg });
        var buf: [256]u8 = undefined;
        const name = if (self.sticky_note) self.name else if (self.empty_trash) i18n.tr("All items in Trash") else if (self.paths.items.len == 1) self.name else i18n.fmt(&buf, i18n.trn("{count} selected item", "{count} selected items", self.paths.items.len), .{ .count = self.paths.items.len }) catch i18n.tr("Selected items");
        renderer.drawText(76, inset_y + @max(0, (inset_h - 48) / 2), geo.width - 108, @min(24, inset_h), .{ .content = name, .font_size = shell_ui.textSize(), .weight = 600, .color = palette.fg });
        var detail_buf: [128]u8 = undefined;
        var size_buffer: [48]u8 = undefined;
        const size = std.fmt.bufPrint(&size_buffer, "{d:.1}", .{@as(f64, @floatFromInt(@max(0, self.bytes))) / (if (self.bytes >= 1048576) @as(f64, 1048576) else if (self.bytes >= 1024) @as(f64, 1024) else 1)}) catch "";
        const detail = if (self.sticky_note) i18n.tr("Sticky Note") else if (self.empty_trash) i18n.tr("Permanently delete all trashed files and folders") else if (self.paths.items.len > 1) i18n.tr("Files and folders in this selection") else if (self.folder) i18n.tr("Folder · includes its contents") else i18n.fmt(&detail_buf, i18n.tr("{kind} · {size} {unit}"), .{ .kind = if (std.ascii.eqlIgnoreCase(std.fs.path.extension(self.name), ".pdf")) i18n.tr("PDF document") else i18n.tr("File"), .size = size, .unit = if (self.bytes >= 1048576) "MB" else if (self.bytes >= 1024) "KB" else i18n.tr("bytes") }) catch i18n.tr("File");
        if (inset_h >= 48) renderer.drawText(76, inset_y + (inset_h - 48) / 2 + 28, geo.width - 108, 20, .{ .content = detail, .font_size = shell_ui.textSize(), .color = palette.fg });
        const focus = if (self.keyboard_focus) self.focus else null;
        if (!self.fixedChoice()) checkbox.paint(renderer, geo.toggle, i18n.tr("Delete permanently"), .{ .checked = self.permanent, .focused = focus == .toggle });
        button.paint(renderer, geo.cancel, .{ .size = .sm, .label = i18n.tr("Cancel") }, self.cancel_button.state);
        button.paint(renderer, geo.confirm, .{ .variant = .primary, .size = .sm, .leading_icon = .trash, .label = if (self.empty_trash) i18n.tr("Empty Trash") else if (self.permanent) i18n.tr("Delete permanently") else i18n.tr("Move to Trash") }, self.confirm_button.state);
    }
};

/// Declared once: Cancel, and the destructive primary action. Widths are the
/// measured natural widths.
fn footerActions(cancel_w: f32, confirm_w: f32) [2]Footer.Action {
    return .{
        .{ .id = .cancel, .role = .cancel, .width = cancel_w },
        .{ .id = .confirm, .role = .primary, .destructive = true, .width = confirm_w },
    };
}

pub const Geometry = struct {
    x: f64,
    y: f64,
    width: f32,
    height: f32,
    header: f32,
    close: Rect,
    toggle: Rect,
    cancel: Rect,
    confirm: Rect,

    pub fn init(w: i32, h: i32) Geometry {
        return initOrdered(w, h, dialog_footer.preferred);
    }

    pub fn initOrdered(w: i32, h: i32, order: dialog_footer.Order) Geometry {
        const width = @min(480, @as(f32, @floatFromInt(w)) - 24);
        const header: f32 = @floatFromInt((chrome.Metrics{}).titlebarHeight());
        var palette = theme.shellPalette();
        palette.font_size = shell_ui.textSize();
        palette.button_font_size = shell_ui.textSize();
        const text = @import("ui").text;
        const permanent_width = text.measureWidthF(i18n.tr("Delete permanently"), .manrope, palette.font_size, 1) catch 146;
        const toggle_width = checkbox.box_size + checkbox.gap + permanent_width + 4;
        const cancel_label_width = text.measureWidthF(i18n.tr("Cancel"), .manrope_bold, palette.button_font_size, 1) catch 58;
        const cancel_width = @max(80, button.naturalSize(.{ .size = .sm }, palette, cancel_label_width).w + 4);
        var confirm_width: f32 = 164;
        for ([_][]const u8{ i18n.tr("Empty Trash"), i18n.tr("Delete permanently"), i18n.tr("Move to Trash") }) |label| {
            const label_width = text.measureWidthF(label, .manrope_bold, palette.button_font_size, 1) catch 120;
            confirm_width = @max(confirm_width, button.naturalSize(.{ .size = .sm, .leading_icon = .trash }, palette, label_width).w + 4);
        }
        const available = @max(1, width - 32);
        // Keep the checkbox label whole. Expanded translations get their own
        // row; every pointer target uses this same measured geometry.
        const stacked = width < 440 or toggle_width + cancel_width + confirm_width + 16 > available;
        const stacked_buttons = cancel_width + confirm_width + 8 > available;
        const height = @min(header + 222 + @as(f32, if (stacked) 42 else 0) + @as(f32, if (stacked_buttons) 42 else 0), @as(f32, @floatFromInt(h)) - 16);
        const footer = height - 58;
        const confirm_w = @min(available, confirm_width);
        const cancel_w = @min(available, cancel_width);
        // One row right-aligned, or a column (one button a row) when the
        // two do not fit side by side.
        const column_w = @max(confirm_w, cancel_w);
        const area: Rect = if (stacked_buttons)
            .{ .x = width - 16 - column_w, .y = footer - 42, .w = column_w, .h = 34 + 8 + 34 }
        else
            .{ .x = 16, .y = footer, .w = available, .h = 34 };
        const placed = Footer.layout(&footerActions(cancel_w, confirm_w), order, area, .{
            .arrangement = if (stacked_buttons) .stacked else .compact,
            .gap = 8,
            .height = 34,
            .min_width = 0,
        });
        const cancel = placed.rect(.cancel) orelse Rect{ .x = 0, .y = 0, .w = 0, .h = 0 };
        const confirm = placed.rect(.confirm) orelse Rect{ .x = 0, .y = 0, .w = 0, .h = 0 };
        // The checkbox ends before the leftmost button on the bottom row.
        const buttons_left = if (placed.bounds()) |bounds| bounds.x else width - 16;
        const cancel_y = if (stacked_buttons) footer - 42 else footer;
        return .{
            .x = (@as(f64, @floatFromInt(w)) - width) / 2,
            .y = (@as(f64, @floatFromInt(h)) - height) / 2,
            .width = width,
            .height = height,
            .header = header,
            .close = dialog.closeBox(width),
            .toggle = .{ .x = 16, .y = cancel_y - @as(f32, if (stacked) 42 else 0), .w = if (stacked) available else @max(toggle_width, buttons_left - 24), .h = 34 },
            .cancel = cancel,
            .confirm = confirm,
        };
    }

    pub fn box(self: Geometry) Rect {
        return .{ .x = @floatCast(self.x), .y = @floatCast(self.y), .w = self.width, .h = self.height };
    }

    pub fn hit(self: Geometry, px: f64, py: f64) Action {
        return switch (self.target(px, py)) {
            .none => .none,
            .close, .cancel => .cancel,
            .toggle => .toggle,
            .confirm => .confirm,
        };
    }

    pub fn target(self: Geometry, px: f64, py: f64) Target {
        const x: f32 = @floatCast(px - self.x);
        const y: f32 = @floatCast(py - self.y);
        if (inside(self.close, x, y)) return .close;
        if (inside(self.cancel, x, y)) return .cancel;
        if (inside(self.toggle, x, y)) return .toggle;
        if (inside(self.confirm, x, y)) return .confirm;
        return .none;
    }
};

test "Enter confirms deletion; Tab follows the displayed buttons" {
    var state: State = .{};
    try std.testing.expectEqual(Action.confirm, state.key(c.XKB_KEY_Return));
    state.permanent = true;
    try std.testing.expectEqual(Action.confirm, state.key(c.XKB_KEY_Return));
    try std.testing.expectEqual(Action.confirm, state.key(c.XKB_KEY_KP_Enter));
    state = .{ .empty_trash = true };
    try std.testing.expectEqual(Action.confirm, state.key(c.XKB_KEY_Return));
    try std.testing.expectEqual(Action.confirm, state.key(c.XKB_KEY_KP_Enter));
    try std.testing.expectEqual(Action.cancel, state.key(c.XKB_KEY_Escape));
    for ([_]dialog_footer.Order{ .trailing, .leading }, [_][3]Action{ .{ .toggle, .cancel, .confirm }, .{ .toggle, .confirm, .cancel } }) |order, expected| {
        state = .{ .permanent = true, .order = order };
        try std.testing.expectEqual(Action.none, state.key(c.XKB_KEY_Tab));
        try std.testing.expectEqual(Action.cancel, state.key(c.XKB_KEY_space));
        // From Cancel, Tab visits the rest in order and wraps.
        var seen: [3]Action = undefined;
        for (&seen) |*slot| {
            _ = state.key(c.XKB_KEY_Tab);
            slot.* = state.key(c.XKB_KEY_space);
        }
        const start = std.mem.indexOfScalar(Action, &expected, .cancel).?;
        for (seen, 0..) |action, i| try std.testing.expectEqual(expected[(start + 1 + i) % 3], action);
    }
}

test "the buttons swap with the order and keep their own actions" {
    for ([_]dialog_footer.Order{ .trailing, .leading }) |order| {
        const geo = Geometry.initOrdered(600, 500, order);
        try std.testing.expect(geo.cancel.w > 0 and geo.confirm.w > 0);
        try std.testing.expect((geo.cancel.x < geo.confirm.x) == (order == .trailing));
        try std.testing.expect(geo.cancel.x + geo.cancel.w <= geo.width - 16 + 0.01 and geo.confirm.x + geo.confirm.w <= geo.width - 16 + 0.01);
        // Beside the buttons, the checkbox ends before the leftmost one.
        if (geo.toggle.y == geo.confirm.y) try std.testing.expect(geo.toggle.x + geo.toggle.w <= @min(geo.cancel.x, geo.confirm.x));
        const at = struct {
            fn center(g: Geometry, r: Rect) Target {
                return g.target(g.x + r.x + r.w / 2, g.y + r.y + r.h / 2);
            }
        }.center;
        try std.testing.expectEqual(Target.cancel, at(geo, geo.cancel));
        try std.testing.expectEqual(Target.confirm, at(geo, geo.confirm));
    }
    // A host pins the order on its frame; painting and hit testing then
    // keep it until the next frame even if the preference changes.
    var state: State = .{};
    const saved = dialog_footer.preferred;
    defer dialog_footer.preferred = saved;
    dialog_footer.preferred = .trailing;
    try std.testing.expect(!state.followOrder());
    dialog_footer.preferred = .leading;
    const before = state.geometry(600, 500);
    try std.testing.expect(before.cancel.x < before.confirm.x);
    try std.testing.expect(state.followOrder());
    const after = state.geometry(600, 500);
    try std.testing.expect(after.cancel.x > after.confirm.x);
}
