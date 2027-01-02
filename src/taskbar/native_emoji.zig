//! Native host of the production Unicode emoji view. Selection yields an
//! explicit intent so the seat, not the widget tree, may authorize paste.
const std = @import("std");
const ui = @import("ui");
const c = @import("c_gfx");
const model = @import("../emoji/model.zig");
const view = @import("../start_menu/emoji_view.zig");
const Box = @import("native.zig").Box;
const Widget = ui.layout.Widget;
const Scroll = ui.widgets.scroll_container;
const Inspection = ui.client_inspection;
const a = std.heap.c_allocator;
const Menu = @This();
const Raster = @import("../shell_surface_geometry.zig").Raster;
pub const Choice = struct { id: usize, insert: bool };
const Action = union(enum) { close, category: usize, tones, next: bool, favorite: usize, choose: Choice };

open: bool = false,
ime_epoch: u64 = 0,
box: Box = .{},
factor: f32 = 1,
// Layout still uses the 520 x 550 logical model; the output raster has
// its own density in addition to the logical fit factor.
raster_density: f32 = 1,
painted: ?struct { raster: Raster, epoch: u64, box: Box } = null,
emoji_picker: model.Picker(void) = .{},
history: model.History = .{},
query_cursor: usize = 0,
query_anchor: ?usize = null,
root: ?Widget = null,
arena: std.heap.ArenaAllocator = .init(a),
dispatch: ui.input.Dispatcher = .{},
pointer: ?[2]f32 = null,
pending: ?Action = null,
choice: ?Choice = null,
rebuild: bool = true,
reset_scroll: bool = true,
reveal: bool = false,
caret_shown: bool = true,

pub fn show(self: *Menu) void {
    self.painted = null;
    self.ime_epoch +%= 1;
    _ = self.dispatch.setPreedit("", 0);
    self.dispatch.caret.place = null;
    self.open = true;
    self.emoji_picker = .{};
    if (self.history.recent[0] != 0) self.emoji_picker.category = .recent;
    self.query_cursor = 0;
    self.query_anchor = null;
    self.pending = null;
    self.choice = null;
    self.pointer = null;
    self.reset_scroll = true;
    self.reveal = false;
    self.rebuild = true;
    self.dispatch.reset();
    self.dispatch.caret.noteJump(ui.anim.nowMs());
}

pub fn dismiss(self: *Menu) void {
    self.painted = null;
    if (self.open) self.ime_epoch +%= 1;
    _ = self.dispatch.setPreedit("", 0);
    self.dispatch.caret.place = null;
    self.open = false;
    self.box = .{};
    self.pending = null;
    self.choice = null;
    self.dispatch.reset();
    self.pointer = null;
}

pub fn deinit(self: *Menu) void {
    self.dispatch.reset();
    self.arena.deinit();
}

pub fn layoutWidth(_: *const Menu) f32 {
    return 520;
}

pub fn layout(self: *Menu, output: Box) void {
    self.painted = null;
    if (!self.open or output.width <= 0 or output.height <= 0) {
        self.box = .{};
        return;
    }
    self.factor = @min(1, @min(@as(f32, @floatFromInt(@max(1, output.width - 16))) / 520, @as(f32, @floatFromInt(@max(1, output.height - 16))) / 550));
    const width: i32 = @max(1, @as(i32, @intFromFloat(@round(520 * self.factor))));
    const height: i32 = @max(1, @as(i32, @intFromFloat(@round(550 * self.factor))));
    self.box = .{ .x = output.x + @divTrunc(output.width - width, 2), .y = output.y + @divTrunc(output.height - height, 2), .width = width, .height = height };
    if (self.rebuild or self.root == null) {
        self.build() catch self.dismiss();
    } else if (self.root) |*root| self.remeasure(root);
}

fn owner(ctx: ?*anyopaque) *Menu {
    return @ptrCast(@alignCast(ctx.?));
}
fn close(ctx: ?*anyopaque, _: usize) void {
    owner(ctx).pending = .close;
}
fn category(ctx: ?*anyopaque, id: usize) void {
    owner(ctx).pending = .{ .category = id };
}
fn tones(ctx: ?*anyopaque, _: usize) void {
    owner(ctx).pending = .tones;
}
fn page(ctx: ?*anyopaque, id: usize) void {
    owner(ctx).pending = .{ .next = id != 0 };
}
fn favorite(ctx: ?*anyopaque, id: usize) void {
    owner(ctx).pending = .{ .favorite = id };
}
fn copy(ctx: ?*anyopaque, id: usize) void {
    owner(ctx).pending = .{ .choose = .{ .id = id, .insert = false } };
}
fn insert(ctx: ?*anyopaque, id: usize) void {
    owner(ctx).pending = .{ .choose = .{ .id = id, .insert = true } };
}
fn queryChanged(_: ?*anyopaque, _: usize, _: []const u8) void {}

fn find(root: *Widget, name: []const u8, id: ?usize) ?*Widget {
    if (std.mem.eql(u8, root.name orelse "", name)) {
        if (id == null or (root.kind == .row and root.kind.row.id == id.?)) return root;
    }
    for (root.children) |*child| if (find(child, name, id)) |found| return found;
    return null;
}

fn measureTree(self: *Menu, root: *Widget) void {
    ui.measure.measureAtScale(root, 520, 550, self.factor * self.raster_density);
    ui.arrange.arrange(root, 0, 0, 520, 550);
}

/// Re-measure the retained tree rather than replacing it on a density-only
/// change. The selected widget, scroll offset, press and IME composition
/// belong to the same logical tree before and after painting.
fn remeasure(self: *Menu, root: *Widget) void {
    if (root.measured_scale == self.factor * self.raster_density) return;
    self.measureTree(root);
    // Do not simulate motion here: a held scrollbar or text-selection
    // drag must not advance merely because the output density changed.
}

fn build(self: *Menu) !void {
    self.painted = null;
    const offset = if (!self.reset_scroll) if (self.root) |*r| if (find(r, "emoji_grid", null)) |grid| Scroll.restingOffset(grid) else 0 else 0 else 0;
    self.dispatch.reset();
    self.root = null;
    _ = self.arena.reset(.retain_capacity);
    self.emoji_picker.update(&self.history);
    self.root = try view.buildFor(self, self.arena.allocator(), @import("../start_menu/panel.zig").menuPalette(), &self.history, .{
        .close = close,
        .category = category,
        .toggleTones = tones,
        .page = page,
        .favorite = favorite,
        .copy = copy,
        .insert = insert,
        .query = queryChanged,
    });
    const root = &self.root.?;
    root.height = .{ .fixed = 550 };
    root.linkParents();
    self.measureTree(root);
    self.dispatch.tree = root;
    self.dispatch.focused = find(root, "search_input", null);
    if (find(root, "emoji_grid", null)) |grid| {
        Scroll.scrollBy(grid, offset);
        if (self.reveal) if (find(grid, "emoji_cell", self.emoji_picker.selected)) |cell| Scroll.ensureVisibleChild(grid, cell);
    }
    self.reset_scroll = false;
    self.reveal = false;
    self.rebuild = false;
    if (self.pointer) |p| self.dispatch.pointerMotion(root, p[0], p[1]);
}

fn syncQuery(self: *Menu) void {
    const root = if (self.root) |*r| r else return;
    const field = find(root, "search_input", null) orelse return;
    const input = field.kind.text_input;
    self.query_cursor = input.cursor_pos;
    self.query_anchor = input.selection_anchor;
    if (!std.mem.eql(u8, input.value, self.emoji_picker.text())) {
        self.emoji_picker.setQuery(input.value);
        self.reset_scroll = true;
        self.rebuild = true;
    }
}

fn apply(self: *Menu) void {
    self.syncQuery();
    const action = self.pending orelse return;
    self.pending = null;
    const picker = &self.emoji_picker;
    switch (action) {
        .close => self.dismiss(),
        .category => |id| {
            if (id >= model.categories.len) return;
            self.ime_epoch +%= 1;
            _ = self.dispatch.setPreedit("", 0);
            picker.category = model.categories[id];
            picker.setQuery("");
            self.query_cursor = 0;
            self.query_anchor = null;
            self.reset_scroll = true;
            self.rebuild = true;
        },
        .tones => {
            picker.tones = !picker.tones;
            picker.result.page = 0;
            picker.selected = 0;
            self.reset_scroll = true;
            self.rebuild = true;
        },
        .next => |next| if (picker.turnPage(next)) {
            self.reset_scroll = true;
            self.rebuild = true;
        },
        .favorite => |id| {
            self.history.toggleFavorite(id);
            self.rebuild = true;
        },
        .choose => |selection| if (model.get(selection.id) != null) {
            self.choice = selection;
        },
    }
}

pub fn take(self: *Menu) ?Choice {
    const choice = self.choice;
    self.choice = null;
    return choice;
}

pub fn accepted(self: *Menu, id: usize) void {
    self.history.remember(id);
    self.dismiss();
}

pub fn motion(self: *Menu, x: f64, y: f64, inside: bool) bool {
    if (!self.open) return false;
    const lx = x - @as(f64, @floatFromInt(self.box.x));
    const ly = y - @as(f64, @floatFromInt(self.box.y));
    const next: ?[2]f32 = if (inside and lx >= 0 and ly >= 0 and lx < @as(f64, @floatFromInt(self.box.width)) and ly < @as(f64, @floatFromInt(self.box.height)))
        .{ @as(f32, @floatCast(lx)) / self.factor, @as(f32, @floatCast(ly)) / self.factor }
    else
        null;
    if (std.meta.eql(self.pointer, next)) return false;
    self.pointer = next;
    if (self.root) |*root| if (next) |p| self.dispatch.pointerMotion(root, p[0], p[1]) else {
        self.dispatch.pointerLeave(root);
        self.dispatch.setHovered(null);
    };
    return true;
}

pub fn button(self: *Menu, code: u32, pressed: bool) void {
    const root = if (self.root) |*r| r else return;
    const p = self.pointer orelse {
        if (!pressed and code == 0x110) self.dismiss();
        return;
    };
    if (code == 0x111) {
        const hit = ui.input.findInteractive(ui.input.hitTest(root, p[0], p[1]));
        const id: usize = if (hit) |cell| if (cell.kind == .row and cell.kind.row.on_click == insert) cell.kind.row.id else 0 else 0;
        if (pressed) self.emoji_picker.secondary_id = id else {
            const previous = self.emoji_picker.secondary_id;
            self.emoji_picker.secondary_id = 0;
            if (id != 0 and id == previous) {
                self.emoji_picker.selected = id;
                self.emoji_picker.navigating = true;
                self.rebuild = true;
            }
        }
        return;
    }
    if (code != 0x110) return;
    if (pressed) self.dispatch.pointerButtonDownWithMods(root, p[0], p[1], .{}) else self.dispatch.pointerButtonUp(root, p[0], p[1]);
    self.apply();
}

pub fn wheel(self: *Menu, delta: f32) bool {
    const root = if (self.root) |*r| r else return false;
    const p = self.pointer orelse return false;
    const grid = find(root, "emoji_grid", null) orelse return false;
    const before = Scroll.restingOffset(grid);
    _ = self.dispatch.scrollWheel(root, p[0], p[1], delta / self.factor, null);
    return before != Scroll.restingOffset(grid);
}

pub fn key(self: *Menu, sym: u32, text: []const u8, ctrl: bool, shift: bool) void {
    const root = if (self.root) |*r| r else return;
    const picker = &self.emoji_picker;
    if (ctrl and (sym == c.XKB_KEY_c or sym == c.XKB_KEY_C) and picker.navigating) {
        copy(self, picker.selected);
        self.apply();
        return;
    }
    switch (sym) {
        c.XKB_KEY_Escape => self.dismiss(),
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => {
            insert(self, picker.selected);
            self.apply();
        },
        c.XKB_KEY_Page_Up, c.XKB_KEY_Page_Down => {
            page(self, @intFromBool(sym == c.XKB_KEY_Page_Down));
            self.apply();
        },
        c.XKB_KEY_Up, c.XKB_KEY_Down, c.XKB_KEY_Tab, c.XKB_KEY_ISO_Left_Tab => self.navigate(if (sym == c.XKB_KEY_Up) -@as(isize, @intCast(picker.column_count)) else if (sym == c.XKB_KEY_Down) @as(isize, @intCast(picker.column_count)) else if (shift or sym == c.XKB_KEY_ISO_Left_Tab) -1 else 1),
        else => {
            if (picker.navigating and !shift and (sym == c.XKB_KEY_Left or sym == c.XKB_KEY_Right)) {
                self.navigate(if (sym == c.XKB_KEY_Left) -1 else 1);
                return;
            }
            const edit: ui.input.Key = switch (sym) {
                c.XKB_KEY_BackSpace => .backspace,
                c.XKB_KEY_Delete => .delete,
                c.XKB_KEY_Left => .left,
                c.XKB_KEY_Right => .right,
                c.XKB_KEY_Home => .home,
                c.XKB_KEY_End => .end,
                c.XKB_KEY_a, c.XKB_KEY_A => if (ctrl) .select_all else if (text.len != 0) .{ .char = text } else return,
                else => if (!ctrl and text.len > 0 and text[0] >= ' ' and text[0] != 127) .{ .char = text } else return,
            };
            const field = find(root, "search_input", null) orelse return;
            if (edit == .char and field.kind.text_input.value.len - field.kind.text_input.selectedText().len + edit.char.len > picker.query.len) return;
            self.dispatch.focus(root, field);
            _ = self.dispatch.keyEvent(self.arena.allocator(), edit, .{ .shift = shift }) catch return;
            self.apply();
        },
    }
}

fn navigate(self: *Menu, delta: isize) void {
    self.emoji_picker.move(&self.history, delta);
    self.rebuild = true;
    self.reveal = true;
}

pub fn tick(self: *Menu, delay: *c_int) bool {
    if (!self.open) return false;
    const now = ui.anim.nowMs();
    const caret = &self.dispatch.caret;
    const shown = caret.visible(now);
    const changed = shown != self.caret_shown or caret.moving(now);
    self.caret_shown = shown;
    if (caret.animating(now)) {
        const next: c_int = if (caret.moving(now)) 16 else 250;
        delay.* = if (delay.* == 0) next else @min(delay.*, next);
    }
    return changed;
}

fn appendRows(self: *Menu, r: *const Widget, mem: std.mem.Allocator, rows: *std.ArrayList(Inspection.MenuRow)) !void {
    const name = r.name orelse "";
    if (r.kind == .button or (r.kind == .row and std.mem.eql(u8, name, "emoji_cell"))) {
        var x = r.computed_x;
        var y = r.computed_y;
        var right = x + r.computed_width;
        var bottom = y + r.computed_height;
        if (r.kind == .row) if (find(&self.root.?, "emoji_grid", null)) |grid| {
            x = @max(x, grid.computed_x);
            y = @max(y, grid.computed_y);
            right = @min(right, grid.computed_x + grid.computed_width);
            bottom = @min(bottom, grid.computed_y + grid.computed_height);
        };
        if (right <= x or bottom <= y) return;
        const id = if (r.kind == .row) try std.fmt.allocPrint(mem, "emoji/{d}", .{r.kind.row.id}) else try std.fmt.allocPrint(mem, "emoji/control/{s}", .{name});
        try rows.append(mem, .{ .id = id, .enabled = if (r.kind == .button) r.kind.button.state != .disabled else true, .rect = .{
            .x = @as(f64, @floatFromInt(self.box.x)) + x * self.factor,
            .y = @as(f64, @floatFromInt(self.box.y)) + y * self.factor,
            .w = (right - x) * self.factor,
            .h = (bottom - y) * self.factor,
        } });
        return;
    }
    for (r.children) |*child| try self.appendRows(child, mem, rows);
}

pub fn snapshot(self: *Menu, mem: std.mem.Allocator) ?Inspection.MenuState {
    if (!self.open) return null;
    const root = if (self.root) |*r| r else return null;
    var rows: std.ArrayList(Inspection.MenuRow) = .empty;
    self.appendRows(root, mem, &rows) catch return null;
    return .{ .kind = "emoji", .rows = rows.items };
}

pub fn paint(self: *Menu, pixels: [*c]u32) bool {
    return self.paintAtScale(pixels, self.box.width, self.box.height, 1);
}

/// Paint the logical picker directly onto the output's physical image.
/// The fit factor is not a second output-scale transform for hit testing.
pub fn paintAtScale(self: *Menu, pixels: [*c]u32, width: i32, height: i32, density: f32) bool {
    self.painted = null;
    const root = if (self.root) |*r| r else return false;
    const scale = self.factor * density;
    if (!self.open or self.box.width <= 0 or self.box.height <= 0 or pixels == null or
        width <= 0 or height <= 0 or scale <= 0 or !std.math.isFinite(scale)) return false;
    const count = std.math.mul(usize, @intCast(width), @intCast(height)) catch return false;
    self.raster_density = density;
    self.remeasure(root);
    const buf = pixels[0..count];
    @memset(buf, 0);
    var renderer = ui.paint.Renderer.init(buf, width, height, scale);
    renderer.palette = @import("../start_menu/panel.zig").menuPalette();
    renderer.animate_text_caret = true;
    const previous = ui.input.active_dispatcher;
    ui.input.active_dispatcher = &self.dispatch;
    defer ui.input.active_dispatcher = previous;
    ui.paint.paintTree(root, &renderer);
    if (self.supportsSmoke()) {
        if (Raster.forMenu(self.box, Box{ .width = width, .height = height })) |ink| {
            if (ink.scale == density) self.painted = .{ .raster = ink, .epoch = self.ime_epoch, .box = self.box };
        }
    }
    return true;
}

pub fn supportsSmoke(self: *const Menu) bool {
    const root = if (self.root) |*r| r else return false;
    const bound = self.dispatch.tree orelse return false;
    return self.open and !self.rebuild and bound == root and
        self.factor == 1 and self.box.width == 520 and self.box.height == 550 and
        root.kind == .rect and root.kind.rect.bevel == 0 and root.computed_width == 520 and root.computed_height == 550;
}

pub fn paintControls(self: *const Menu, pixels: [*c]u32, raster: Raster) bool {
    const ink = self.painted orelse return false;
    if (pixels == null or !self.supportsSmoke() or self.ime_epoch != ink.epoch or
        !std.meta.eql(self.box, ink.box) or !std.meta.eql(raster, ink.raster)) return false;
    // Keep the measured children and their focus identities. Only the root
    // fill is replaced. Caret tracking during this paint belongs to a copy.
    var panel = self.root.?;
    if (panel.measured_scale != raster.scale) return false;
    panel.kind.rect.color = .{ 0, 0, 0, 0 };
    var dispatcher = self.dispatch;
    const previous = ui.input.active_dispatcher;
    ui.input.active_dispatcher = &dispatcher;
    defer ui.input.active_dispatcher = previous;
    const count = std.math.mul(usize, @intCast(raster.width), @intCast(raster.height)) catch return false;
    const buf = pixels[0..count];
    @memset(buf, 0);
    var renderer = ui.paint.Renderer.init(buf, raster.width, raster.height, raster.scale);
    renderer.palette = @import("../start_menu/panel.zig").menuPalette();
    renderer.animate_text_caret = true;
    ui.paint.paintTree(&panel, &renderer);
    return true;
}

test "native emoji view shares the production grid, query, favorites and selection intents" {
    var menu: Menu = .{};
    defer menu.deinit();
    const output: Box = .{ .width = 800, .height = 600 };
    menu.show();
    menu.layout(output);
    const pixels = try std.testing.allocator.alloc(u32, @intCast(menu.box.width * menu.box.height));
    defer std.testing.allocator.free(pixels);
    try std.testing.expect(menu.paint(pixels.ptr));
    try std.testing.expect(find(&menu.root.?, "emoji_grid", null) != null);
    for (model.categories) |cat| try std.testing.expect(find(&menu.root.?, @tagName(cat), null) != null);
    menu.key(c.XKB_KEY_g, "grinning face", false, false);
    menu.layout(output);
    try std.testing.expectEqualStrings("grinning face", menu.emoji_picker.text());
    const id = menu.emoji_picker.selected;
    try std.testing.expectEqualStrings("😀", model.get(id).?.glyph);
    const cell = find(&menu.root.?, "emoji_cell", id).?;
    _ = menu.motion(@as(f64, @floatFromInt(menu.box.x)) + (cell.computed_x + cell.computed_width / 2) * menu.factor, @as(f64, @floatFromInt(menu.box.y)) + (cell.computed_y + cell.computed_height / 2) * menu.factor, true);
    menu.button(0x111, true);
    menu.button(0x111, false);
    menu.layout(output);
    menu.key(c.XKB_KEY_c, "", true, false);
    const choice = menu.take().?;
    try std.testing.expect(choice.id == id and !choice.insert);
    try std.testing.expectEqual(@as(usize, 0), menu.history.recent[0]); // only seat acceptance promotes history
    favorite(&menu, id);
    menu.apply();
    try std.testing.expect(menu.history.isFavorite(id));
    menu.key(c.XKB_KEY_Return, "", false, false);
    const selected = menu.take().?;
    try std.testing.expect(selected.id == id and selected.insert);
    menu.accepted(id);
    try std.testing.expectEqual(id, menu.history.recent[0]);
    try std.testing.expect(!menu.open);
}

test "native emoji view rasterizes glyph ink at physical density, retaining logical selection and IME" {
    const t = std.testing;
    ui.anim.setNowMs(1000);
    defer ui.anim.setNowMs(null);
    var bar: @import("native.zig") = .{};
    defer bar.deinit();
    const menu = &bar.emoji;
    const output: Box = .{ .x = 17, .y = 25, .width = 820, .height = 640 };
    menu.show();
    menu.layout(output);
    menu.key(c.XKB_KEY_g, "grinning face", false, false);
    menu.layout(output);
    try t.expect(bar.menuPhysicalRaster());
    const id = menu.emoji_picker.selected;
    try t.expectEqualStrings("😀", model.get(id).?.glyph);
    const root = &menu.root.?;
    const field = find(root, "search_input", null).?;
    const cell = find(root, "emoji_cell", id).?;
    const label = &cell.children[0];
    const glyph = label.kind.text.content;
    const logical = menu.box;
    try t.expectEqual(@as(f32, 1), menu.factor);
    try t.expect(menu.dispatch.setPreedit("x", 1));
    const epoch = menu.ime_epoch;

    const count: usize = @intCast(logical.width * logical.height);
    const baseline = try t.allocator.alloc(u32, count);
    defer t.allocator.free(baseline);
    const blank = try t.allocator.alloc(u32, count);
    defer t.allocator.free(blank);
    try t.expect(bar.menuPaint(baseline.ptr));
    label.kind.text.content = "";
    label.markPaintDirty();
    try t.expect(bar.menuPaint(blank.ptr));
    label.kind.text.content = glyph;
    label.markPaintDirty();

    for ([_]f32{ 1.25, 1.5, 1, 1.25 }) |density| {
        const width: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(logical.width)) * density));
        const height: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(logical.height)) * density));
        const size: usize = @intCast(width * height);
        const pixels = try t.allocator.alloc(u32, size + 1);
        defer t.allocator.free(pixels);
        const without = try t.allocator.alloc(u32, size);
        defer t.allocator.free(without);
        pixels[size] = 0x12345678;
        try t.expect(bar.menuPaintPhysical(pixels.ptr, width, height, density));
        try t.expectEqual(@as(u32, 0x12345678), pixels[size]);
        try t.expectEqual(logical, menu.box);
        try t.expectEqual(density, root.measured_scale);
        try t.expectEqual(cell, find(&menu.root.?, "emoji_cell", id).?);
        try t.expectEqual(@as(?*Widget, field), menu.dispatch.focused);
        try t.expectEqualStrings("x", menu.dispatch.preedit.text());
        try t.expectEqual(epoch, menu.ime_epoch);

        const x0: usize = @intFromFloat(@max(0, @floor(cell.computed_x * density)));
        const y0: usize = @intFromFloat(@max(0, @floor(cell.computed_y * density)));
        const x1: usize = @intFromFloat(@min(@as(f32, @floatFromInt(width)), @ceil((cell.computed_x + cell.computed_width) * density)));
        const y1: usize = @intFromFloat(@min(@as(f32, @floatFromInt(height)), @ceil((cell.computed_y + cell.computed_height) * density)));
        label.kind.text.content = "";
        label.markPaintDirty();
        try t.expect(bar.menuPaintPhysical(without.ptr, width, height, density));
        label.kind.text.content = glyph;
        label.markPaintDirty();
        var ink: usize = 0;
        var mismatch: usize = 0;
        for (y0..y1) |y| for (x0..x1) |x| {
            const at = y * @as(usize, @intCast(width)) + x;
            const previous_x = @min(@as(usize, @intCast(logical.width - 1)), @as(usize, @intFromFloat((@as(f32, @floatFromInt(x)) + 0.5) / density)));
            const previous_y = @min(@as(usize, @intCast(logical.height - 1)), @as(usize, @intFromFloat((@as(f32, @floatFromInt(y)) + 0.5) / density)));
            const previous = previous_y * @as(usize, @intCast(logical.width)) + previous_x;
            const now_ink = pixels[at] != without[at];
            const old_ink = baseline[previous] != blank[previous];
            ink += @intFromBool(now_ink);
            mismatch += @intFromBool(now_ink != old_ink);
        };
        // Compare only the actual glyph's ink, not the popup or caret.
        try t.expect(ink > 0);
        if (density != 1) try t.expect(mismatch > 0);
    }

    // Click the visible semantic cell after the fractional paint; selection
    // uses the logical fit factor, never the device raster's dimensions.
    const x = @as(f64, @floatFromInt(menu.box.x)) + (cell.computed_x + cell.computed_width / 2) * menu.factor;
    const y = @as(f64, @floatFromInt(menu.box.y)) + (cell.computed_y + cell.computed_height / 2) * menu.factor;
    try t.expect(menu.motion(x, y, true));
    menu.button(0x110, true);
    menu.button(0x110, false);
    try t.expectEqual(Choice{ .id = id, .insert = true }, menu.take().?);

    // A smaller logical output shrinks the picker without losing output
    // density: the renderer and measured tree share both factors.
    menu.layout(.{ .width = 470, .height = 470 });
    try t.expect(menu.factor < 1);
    const clipped = menu.box;
    const width: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(clipped.width)) * 1.25));
    const height: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(clipped.height)) * 1.25));
    const size: usize = @intCast(width * height);
    const pixels = try t.allocator.alloc(u32, size + 1);
    defer t.allocator.free(pixels);
    pixels[size] = 0xabcdef01;
    try t.expect(bar.menuPaintPhysical(pixels.ptr, width, height, 1.25));
    try t.expectEqual(@as(u32, 0xabcdef01), pixels[size]);
    try t.expectEqual(menu.factor * 1.25, menu.root.?.measured_scale);
}
