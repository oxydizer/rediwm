//! Paint resize modal. State is independent from the document until Apply;
//! every target shares one native widget geometry for paint and hit testing.
const std = @import("std");
const model = @import("model.zig");
const kit = @import("app_kit");
const ui = kit.ui;
const c = kit.c;
const footer = ui.widgets.dialog_footer;
const Footer = footer.Footer(Target);

pub const Mode = enum { canvas, scale };
pub const Params = struct { width: u32, height: u32, mode: Mode };
pub const Action = union(enum) { none, cancel, apply: Params };
pub const Rect = ui.widgets.field.Rect;
pub const Target = enum {
    width,
    height,
    aspect,
    canvas,
    scale,
    cancel,
    apply,

    pub fn id(self: Target) []const u8 {
        return switch (self) {
            .width => "resize_width",
            .height => "resize_height",
            .aspect => "resize_aspect",
            .canvas => "resize_canvas",
            .scale => "resize_scale",
            .cancel => "resize_cancel",
            .apply => "resize_apply",
        };
    }
};

pub const targets = [_]Target{ .width, .height, .aspect, .canvas, .scale, .cancel, .apply };
const footer_actions = [_]Footer.Action{
    .{ .id = .cancel, .role = .cancel, .width = 104 },
    .{ .id = .apply, .role = .primary, .width = 112 },
};

fn shifted(rect: Rect, x: f32, y: f32) Rect {
    return .{ .x = rect.x + x, .y = rect.y + y, .w = rect.w, .h = rect.h };
}

pub const Geometry = struct {
    frame: Rect,
    width: Rect,
    height: Rect,
    aspect: Rect,
    canvas: Rect,
    scale: Rect,
    footer_layout: Footer.Layout,
    title: Rect,
    width_label: Rect,
    height_label: Rect,
    mode_label: Rect,
    note: Rect,

    pub fn init(window_w: i32, window_h: i32) Geometry {
        return initOrdered(window_w, window_h, footer.preferred);
    }

    pub fn initOrdered(window_w: i32, window_h: i32, order: footer.Order) Geometry {
        const w: f32 = @floatFromInt(window_w);
        const h: f32 = @floatFromInt(window_h);
        const card_w = std.math.clamp(w - 16, 0, 450);
        const card_h = std.math.clamp(h - 16, 0, 356);
        const x = @round((w - card_w) / 2);
        const y = @round((h - card_h) / 2);
        const scale_y = card_h / 356;
        const inset = @min(20, card_w / 8);
        const gap = @min(12, card_w / 12);
        const inner = @max(0, card_w - 2 * inset);
        const half = @max(0, (inner - gap) / 2);
        const left = x + inset;
        const right = left + half + gap;
        const button_h = 36 * scale_y;
        return .{
            .frame = .{ .x = x, .y = y, .w = card_w, .h = card_h },
            .title = .{ .x = left, .y = y + 10 * scale_y, .w = inner, .h = 38 * scale_y },
            .width_label = .{ .x = left, .y = y + 53 * scale_y, .w = half, .h = 22 * scale_y },
            .height_label = .{ .x = right, .y = y + 53 * scale_y, .w = half, .h = 22 * scale_y },
            .width = .{ .x = left, .y = y + 77 * scale_y, .w = half, .h = 42 * scale_y },
            .height = .{ .x = right, .y = y + 77 * scale_y, .w = half, .h = 42 * scale_y },
            .aspect = .{ .x = left, .y = y + 133 * scale_y, .w = inner, .h = 30 * scale_y },
            .mode_label = .{ .x = left, .y = y + 173 * scale_y, .w = inner, .h = 24 * scale_y },
            .canvas = .{ .x = left, .y = y + 200 * scale_y, .w = half, .h = button_h },
            .scale = .{ .x = right, .y = y + 200 * scale_y, .w = half, .h = button_h },
            .note = .{ .x = left, .y = y + 245 * scale_y, .w = inner, .h = 34 * scale_y },
            .footer_layout = Footer.layout(&footer_actions, order, .{
                .x = left,
                .y = y + 302 * scale_y,
                .w = inner,
                .h = button_h,
            }, .{ .height = button_h, .gap = gap }),
        };
    }

    pub fn rect(self: Geometry, target: Target) Rect {
        return switch (target) {
            .width => self.width,
            .height => self.height,
            .aspect => self.aspect,
            .canvas => self.canvas,
            .scale => self.scale,
            .cancel, .apply => self.footer_layout.rect(target) orelse .{ .x = 0, .y = 0, .w = 0, .h = 0 },
        };
    }

    pub fn hit(self: Geometry, x: f64, y: f64) ?Target {
        for (targets) |target| {
            const box = self.rect(target);
            if (x >= box.x and x < box.x + box.w and y >= box.y and y < box.y + box.h)
                return target;
        }
        return null;
    }
};

const NumberEdit = struct {
    bytes: [10]u8 = @splat(0), // decimal u32
    len: usize = 0,
    cursor: usize = 0,
    select_all: bool = true,

    fn value(self: *const NumberEdit) ?u32 {
        return std.fmt.parseInt(u32, self.text(), 10) catch null;
    }

    fn text(self: *const NumberEdit) []const u8 {
        return self.bytes[0..self.len];
    }

    fn set(self: *NumberEdit, number: u32) void {
        const result = std.fmt.bufPrint(&self.bytes, "{d}", .{number}) catch unreachable;
        self.len = result.len;
        self.cursor = result.len;
        self.select_all = true;
    }

    fn selectAll(self: *NumberEdit) void {
        self.cursor = self.len;
        self.select_all = true;
    }

    fn insert(self: *NumberEdit, digits: []const u8) bool {
        if (digits.len == 0) return false;
        for (digits) |digit| if (digit < '0' or digit > '9') return false;
        const start = if (self.select_all) 0 else self.cursor;
        const old_len = if (self.select_all) 0 else self.len;
        if (digits.len > self.bytes.len - old_len) return false;
        std.mem.copyBackwards(u8, self.bytes[start + digits.len .. old_len + digits.len], self.bytes[start..old_len]);
        @memcpy(self.bytes[start..][0..digits.len], digits);
        self.len = old_len + digits.len;
        self.cursor = start + digits.len;
        self.select_all = false;
        return true;
    }

    fn erase(self: *NumberEdit, backspace: bool) bool {
        if (self.select_all) {
            self.len = 0;
            self.cursor = 0;
            self.select_all = false;
            return true;
        }
        if (backspace and self.cursor > 0) self.cursor -= 1 else if (backspace) return false;
        if (self.cursor >= self.len) return false;
        std.mem.copyForwards(u8, self.bytes[self.cursor .. self.len - 1], self.bytes[self.cursor + 1 .. self.len]);
        self.len -= 1;
        return true;
    }
};

pub const State = struct {
    original_width: u32,
    original_height: u32,
    width: NumberEdit = .{},
    height: NumberEdit = .{},
    lock_aspect: bool = true,
    mode: Mode = .scale,
    focus: Target = .width,
    last_dimension: Target = .width,
    pressed: ?struct { target: Target, order: footer.Order } = null,

    pub fn init(width: u32, height: u32) State {
        var state: State = .{ .original_width = @max(1, width), .original_height = @max(1, height) };
        state.width.set(width);
        state.height.set(height);
        return state;
    }

    pub fn params(self: *const State) ?Params {
        const width = self.width.value() orelse return null;
        const height = self.height.value() orelse return null;
        _ = model.pixelCount(width, height) catch return null;
        return .{ .width = width, .height = height, .mode = self.mode };
    }

    pub fn valid(self: *const State) bool {
        return self.params() != null;
    }

    /// Rounding to nearest, with a minimum of one pixel. Do not silently clamp
    /// to the canvas budget: leave an oversized derived value visible and
    /// disable Apply until it is corrected.
    fn partner(value: u32, from: u32, to: u32) u32 {
        const derived = (@as(u64, value) * to + from / 2) / from;
        return @intCast(std.math.clamp(derived, 1, std.math.maxInt(u32)));
    }

    fn synchronize(self: *State, edited: Target) void {
        self.last_dimension = edited;
        if (!self.lock_aspect) return;
        switch (edited) {
            .width => if (self.width.value()) |width| {
                if (width > 0) self.height.set(partner(width, self.original_width, self.original_height));
            },
            .height => if (self.height.value()) |height| {
                if (height > 0) self.width.set(partner(height, self.original_height, self.original_width));
            },
            else => unreachable,
        }
    }

    fn focusedEdit(self: *State) ?*NumberEdit {
        return switch (self.focus) {
            .width => &self.width,
            .height => &self.height,
            else => null,
        };
    }

    fn setFocus(self: *State, target: Target) void {
        self.focus = target;
        if (self.focusedEdit()) |edit| edit.selectAll();
    }

    fn cycleFocus(self: *State, backwards: bool, order: footer.Order) void {
        const sequence = Footer.sequence(&footer_actions, order);
        const ordered = [_]Target{
            .width,
            .height,
            .aspect,
            .canvas,
            .scale,
            footer_actions[sequence.indices[0]].id,
            footer_actions[sequence.indices[1]].id,
        };
        const current = std.mem.indexOfScalar(Target, &ordered, self.focus) orelse 0;
        for (1..ordered.len + 1) |step| {
            const i = if (backwards) (current + ordered.len - step % ordered.len) % ordered.len else (current + step) % ordered.len;
            if (ordered[i] == .apply and !self.valid()) continue;
            self.setFocus(ordered[i]);
            return;
        }
    }

    fn activate(self: *State, target: Target) Action {
        switch (target) {
            .width, .height => {},
            .aspect => {
                self.lock_aspect = !self.lock_aspect;
                if (self.lock_aspect) self.synchronize(self.last_dimension);
            },
            .canvas => self.mode = .canvas,
            .scale => self.mode = .scale,
            .cancel => return .cancel,
            .apply => if (self.params()) |p| return .{ .apply = p },
        }
        return .none;
    }

    /// Primary pointer events. Buttons act only on release over the same
    /// target and a changed footer order invalidates an in-flight press.
    pub fn pointer(self: *State, geometry: Geometry, x: f64, y: f64, down: bool) Action {
        const hit = geometry.hit(x, y);
        if (down) {
            self.pressed = null;
            const target = hit orelse return .none;
            if (target == .apply and !self.valid()) return .none;
            self.setFocus(target);
            if (target == .width or target == .height) return .none;
            self.pressed = .{ .target = target, .order = geometry.footer_layout.order };
            return .none;
        }
        const press = self.pressed orelse return .none;
        self.pressed = null;
        if (hit != press.target or geometry.footer_layout.order != press.order) return .none;
        return self.activate(press.target);
    }

    pub fn paste(self: *State, text: []const u8) void {
        const edit = self.focusedEdit() orelse return;
        if (edit.insert(std.mem.trim(u8, text, " \t\r\n"))) self.synchronize(self.focus);
    }

    pub fn key(self: *State, symbol: u32, utf8: []const u8, ctrl: bool, shift: bool) Action {
        if (symbol == c.XKB_KEY_Escape) return .cancel;
        if (symbol == c.XKB_KEY_Return or symbol == c.XKB_KEY_KP_Enter) return self.activate(.apply);
        if (symbol == c.XKB_KEY_Tab or symbol == c.XKB_KEY_ISO_Left_Tab) {
            self.cycleFocus(shift or symbol == c.XKB_KEY_ISO_Left_Tab, footer.preferred);
            return .none;
        }
        const edit = self.focusedEdit() orelse {
            if (symbol == c.XKB_KEY_space and !ctrl) return self.activate(self.focus);
            return .none;
        };
        if (ctrl) {
            if (symbol == c.XKB_KEY_a or symbol == c.XKB_KEY_A) edit.selectAll();
            return .none;
        }
        const changed = switch (symbol) {
            c.XKB_KEY_BackSpace => edit.erase(true),
            c.XKB_KEY_Delete => edit.erase(false),
            c.XKB_KEY_Left, c.XKB_KEY_Home => blk: {
                edit.cursor = if (edit.select_all or symbol == c.XKB_KEY_Home) 0 else edit.cursor -| 1;
                edit.select_all = false;
                break :blk false;
            },
            c.XKB_KEY_Right, c.XKB_KEY_End => blk: {
                edit.cursor = if (edit.select_all or symbol == c.XKB_KEY_End) edit.len else @min(edit.len, edit.cursor + 1);
                edit.select_all = false;
                break :blk false;
            },
            else => edit.insert(utf8),
        };
        if (changed) self.synchronize(self.focus);
        return .none;
    }

    pub fn paint(self: *const State, cr: *c.cairo_t, geometry: Geometry, cursor_x: f64, cursor_y: f64) void {
        ui.cairo.setSource(cr, ui.widgets.dialog.backdropColor());
        c.cairo_paint(cr);
        const layer = ui.cairo.Layer.beginVisible(cr, geometry.frame) orelse return;
        var surface = layer;
        defer surface.finish();
        const palette = ui.theme.shellPalette();
        surface.renderer.palette = palette;
        const renderer = &surface.renderer;
        ui.widgets.dialog.paintFrame(renderer, surface.local());
        const dx = -geometry.frame.x;
        const dy = -geometry.frame.y;
        drawLabel(renderer, shifted(geometry.title, dx, dy), "Resize", palette.font_size * 1.4, true, palette.fg);
        drawLabel(renderer, shifted(geometry.width_label, dx, dy), "Width (px)", palette.font_size, false, palette.fg);
        drawLabel(renderer, shifted(geometry.height_label, dx, dy), "Height (px)", palette.font_size, false, palette.fg);
        drawNumber(renderer, shifted(geometry.width, dx, dy), &self.width, self.focus == .width, !self.dimensionValid(.width), palette);
        drawNumber(renderer, shifted(geometry.height, dx, dy), &self.height, self.focus == .height, !self.dimensionValid(.height), palette);
        ui.widgets.checkbox.paint(renderer, shifted(geometry.aspect, dx, dy), "Keep aspect ratio", .{
            .checked = self.lock_aspect,
            .focused = self.focus == .aspect,
        });
        drawLabel(renderer, shifted(geometry.mode_label, dx, dy), "Resize mode", palette.font_size, true, palette.fg);
        for ([_]Target{ .canvas, .scale, .cancel, .apply }) |target| {
            const box = shifted(geometry.rect(target), dx, dy);
            const enabled = target != .apply or self.valid();
            const hovered = geometry.hit(cursor_x, cursor_y) == target;
            const pressed_now = if (self.pressed) |p| p.target == target and hovered else false;
            ui.widgets.button.paint(renderer, box, .{
                .label = switch (target) {
                    .canvas => "Canvas only",
                    .scale => "Scale content",
                    .cancel => "Cancel",
                    .apply => "Apply",
                    else => unreachable,
                },
                .variant = if (target == .apply) .primary else .secondary,
            }, .{
                .pointer = if (!enabled) .disabled else if (pressed_now) .press else if (hovered) .hover else .idle,
                .selected = (target == .canvas and self.mode == .canvas) or (target == .scale and self.mode == .scale),
                .focused = self.focus == target and enabled,
            });
        }
        const dimensions_valid = self.valid();
        const note = if (!dimensions_valid) "Dimensions exceed the canvas limits." else switch (self.mode) {
            .canvas => "Crop or pad the canvas without scaling.",
            .scale => "Resample the pixels in every layer.",
        };
        drawLabel(renderer, shifted(geometry.note, dx, dy), note, palette.font_size, false, if (dimensions_valid) palette.fg else palette.danger);
    }

    fn dimensionValid(self: *const State, target: Target) bool {
        const number = switch (target) {
            .width => self.width.value(),
            .height => self.height.value(),
            else => unreachable,
        } orelse return false;
        return number > 0 and number <= model.max_side;
    }
};

fn drawLabel(renderer: *ui.paint.Renderer, box: Rect, content: []const u8, font_size: f32, bold: bool, color: [4]f32) void {
    renderer.drawText(box.x, box.y, box.w, box.h, .{
        .content = content,
        .font_size = font_size,
        .weight = if (bold) 700 else 400,
        .color = color,
    });
}

fn drawNumber(renderer: *ui.paint.Renderer, box: Rect, edit: *const NumberEdit, focused: bool, invalid: bool, palette: ui.theme.Theme) void {
    const field = ui.widgets.field.paintFrame(renderer, box, .{}, .{ .focused = focused, .invalid = invalid });
    const text_box = field.text;
    const style: ui.layout.TextStyle = .{
        .content = edit.text(),
        .font_size = field.font_size,
        .color = palette.fg,
    };
    if (focused and edit.select_all and edit.len > 0) {
        const width = @min(text_box.w, renderer.textWidth(style));
        renderer.fillRect(text_box.x, text_box.y + 4, width, @max(0, text_box.h - 8), .{ .color = palette.surface_hover, .radius = 2 });
    }
    renderer.drawText(text_box.x, text_box.y, text_box.w, text_box.h, style);
    if (focused and (!edit.select_all or edit.len == 0)) {
        var prefix = style;
        prefix.content = edit.text()[0..edit.cursor];
        const caret = @min(@max(0, text_box.w - 1), renderer.textWidth(prefix));
        renderer.fillRect(text_box.x + caret, text_box.y + 5, 1, @max(0, text_box.h - 10), .{ .color = palette.accent });
    }
}

test "resize dimensions and aspect lock are bounded and editable" {
    const t = std.testing;
    var state = State.init(720, 480);
    try t.expect(state.valid());
    state.paste("1000");
    try t.expectEqual(Mode.scale, state.params().?.mode);
    try t.expectEqual(@as(u32, 1000), state.params().?.width);
    try t.expectEqual(@as(u32, 667), state.params().?.height);
    state.setFocus(.height);
    state.paste("333");
    try t.expectEqual(@as(u32, 500), state.params().?.width);
    _ = state.activate(.aspect);
    state.setFocus(.width);
    state.paste("7");
    try t.expectEqual(@as(u32, 333), state.params().?.height);
    _ = state.activate(.aspect);
    try t.expectEqual(@as(u32, 5), state.params().?.height);
    _ = state.activate(.canvas);
    try t.expectEqual(Mode.canvas, state.params().?.mode);
    state.setFocus(.width);
    state.paste("0");
    try t.expect(!state.valid());
    try t.expect(state.activate(.apply) == .none);
    state.setFocus(.width);
    state.paste("4294967295");
    try t.expect(!state.valid());
    state.setFocus(.width);
    state.paste("4294967296");
    try t.expect(!state.valid());
    state.setFocus(.width);
    state.paste("12x");
    try t.expect(!state.valid());
    state.paste("600");
    try t.expectEqual(@as(u32, 400), state.params().?.height);
    try t.expectEqual(@as(u32, 600), state.activate(.apply).apply.width);
}

test "aspect math rounds without drift and pixel budget gates Apply" {
    const t = std.testing;
    try t.expectEqual(@as(u32, 1), State.partner(1, 4096, 1));
    try t.expectEqual(@as(u32, 2), State.partner(1, 2, 3));
    try t.expectEqual(@as(u32, std.math.maxInt(u32)), State.partner(std.math.maxInt(u32), 1, 4096));
    var state = State.init(1, 1);
    state.paste("4096");
    try t.expect(!state.valid()); // 4096*4096 exceeds model.max_pixels.
    state.setFocus(.width);
    state.paste("2048");
    try t.expect(state.valid());
    try t.expectEqual(@as(u32, 2048), state.params().?.height);
}

test "resize hit geometry and footer reorder protect the active button" {
    const t = std.testing;
    const trailing = Geometry.initOrdered(640, 430, .trailing);
    const leading = Geometry.initOrdered(640, 430, .leading);
    for (targets) |target| {
        const box = trailing.rect(target);
        try t.expectEqual(target, trailing.hit(box.x + box.w / 2, box.y + box.h / 2).?);
        try t.expect(box.x >= trailing.frame.x and box.y >= trailing.frame.y);
        try t.expect(box.x + box.w <= trailing.frame.x + trailing.frame.w);
        try t.expect(box.y + box.h <= trailing.frame.y + trailing.frame.h);
    }
    try t.expect(trailing.rect(.apply).x > trailing.rect(.cancel).x);
    try t.expect(leading.rect(.apply).x < leading.rect(.cancel).x);
    var state = State.init(16, 16);
    const apply = trailing.rect(.apply);
    try t.expect(state.pointer(trailing, apply.x + 1, apply.y + 1, true) == .none);
    const reordered = leading.rect(.apply);
    try t.expect(state.pointer(leading, reordered.x + 1, reordered.y + 1, false) == .none);
    state.focus = .scale;
    state.cycleFocus(false, .trailing);
    try t.expectEqual(Target.cancel, state.focus);
    state.focus = .scale;
    state.cycleFocus(false, .leading);
    try t.expectEqual(Target.apply, state.focus);
}

test "resize keyboard editing, Tab traversal and Apply use semantic actions" {
    const t = std.testing;
    var state = State.init(100, 50);
    _ = state.key(c.XKB_KEY_a, "", true, false);
    _ = state.key('3', "3", false, false);
    _ = state.key('0', "0", false, false);
    try t.expectEqual(@as(u32, 30), state.params().?.width);
    try t.expectEqual(@as(u32, 15), state.params().?.height);
    _ = state.key(c.XKB_KEY_Home, "", false, false);
    _ = state.key(c.XKB_KEY_Delete, "", false, false);
    try t.expect(!state.valid());
    try t.expect(state.key(c.XKB_KEY_Return, "", false, false) == .none);
    _ = state.key('8', "8", false, false);
    try t.expectEqual(@as(u32, 80), state.params().?.width);
    _ = state.key(c.XKB_KEY_Tab, "", false, false);
    try t.expectEqual(Target.height, state.focus);
    _ = state.key('9', "9", false, false);
    _ = state.key('0', "0", false, false);
    try t.expectEqual(@as(u32, 180), state.params().?.width);
    _ = state.key(c.XKB_KEY_ISO_Left_Tab, "", false, true);
    try t.expectEqual(Target.width, state.focus);
    try t.expectEqual(@as(u32, 180), state.key(c.XKB_KEY_Return, "", false, false).apply.width);
    try t.expect(state.key(c.XKB_KEY_Escape, "", false, false) == .cancel);
}
