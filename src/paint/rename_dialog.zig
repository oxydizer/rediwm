//! Native document/layer rename dialog. A stable target ID and owned name
//! leave the modal only on Apply; editing never mutates the document model.
const std = @import("std");
const kit = @import("app_kit");
const ui = kit.ui;
const c = kit.c;
const field = ui.widgets.field;
const footer = ui.widgets.dialog_footer;
const input = ui.widgets.text_input;

pub const Kind = enum {
    document,
    layer,

    pub fn limit(kind: Kind) usize {
        return switch (kind) {
            .document => 255,
            .layer => 64,
        };
    }

    fn title(kind: Kind) []const u8 {
        return switch (kind) {
            .document => "Rename document",
            .layer => "Rename layer",
        };
    }
};

pub const Target = enum {
    name,
    cancel,
    apply,

    pub fn id(self: Target) []const u8 {
        return switch (self) {
            .name => "rename_name",
            .cancel => "rename_cancel",
            .apply => "rename_apply",
        };
    }
};

pub const targets = [_]Target{ .name, .cancel, .apply };
const Footer = footer.Footer(Target);
const footer_actions = [_]Footer.Action{
    .{ .id = .cancel, .role = .cancel, .width = 104 },
    .{ .id = .apply, .role = .primary, .width = 112 },
};
pub const Rect = field.Rect;

pub const Params = struct {
    kind: Kind,
    id: u64,
    bytes: [255]u8 = @splat(0),
    len: usize,

    /// Owned result, independent from the dismissed dialog.
    pub fn name(self: *const Params) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const Action = union(enum) { none, cancel, apply: Params };

fn shifted(rect: Rect, dx: f32, dy: f32) Rect {
    return .{ .x = rect.x + dx, .y = rect.y + dy, .w = rect.w, .h = rect.h };
}

pub const Geometry = struct {
    frame: Rect,
    title: Rect,
    name: Rect,
    note: Rect,
    footer_layout: Footer.Layout,

    pub fn init(width: i32, height: i32) Geometry {
        return initOrdered(width, height, footer.preferred);
    }

    pub fn initOrdered(width: i32, height: i32, order: footer.Order) Geometry {
        const w: f32 = @floatFromInt(width);
        const h: f32 = @floatFromInt(height);
        const box_w = std.math.clamp(w - 16, 0, 440);
        const box_h = std.math.clamp(h - 16, 0, 200);
        const x = @round((w - box_w) / 2);
        const y = @round((h - box_h) / 2);
        const sy = box_h / 200;
        const inset = @min(20, box_w / 8);
        const inner = @max(0, box_w - 2 * inset);
        const left = x + inset;
        return .{
            .frame = .{ .x = x, .y = y, .w = box_w, .h = box_h },
            .title = .{ .x = left, .y = y + 10 * sy, .w = inner, .h = 38 * sy },
            .name = .{ .x = left, .y = y + 57 * sy, .w = inner, .h = 44 * sy },
            .note = .{ .x = left, .y = y + 108 * sy, .w = inner, .h = 30 * sy },
            .footer_layout = Footer.layout(&footer_actions, order, .{
                .x = left,
                .y = y + 146 * sy,
                .w = inner,
                .h = 36 * sy,
            }, .{ .height = 36 * sy, .gap = @min(12, box_w / 12) }),
        };
    }

    pub fn rect(self: Geometry, target: Target) Rect {
        return switch (target) {
            .name => self.name,
            .cancel, .apply => self.footer_layout.rect(target) orelse .{ .x = 0, .y = 0, .w = 0, .h = 0 },
        };
    }

    pub fn hit(self: Geometry, x: f64, y: f64) ?Target {
        for (targets) |target| {
            const box = self.rect(target);
            if (x >= box.x and x < box.x + box.w and y >= box.y and y < box.y + box.h) return target;
        }
        return null;
    }
};

fn allowedInput(text: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(text)) return false;
    for (text) |byte| {
        if (byte < 0x20 or byte == 0x7f) return false;
    }
    return true;
}

fn noopChange(_: ?*anyopaque, _: usize, _: []const u8) void {}

/// Own bounded storage in the modal. Adapt the shared text-input editor to a
/// temporary widget backed by a fixed allocator, so no heap ownership crosses
/// the dialog lifetime. An insertion may allocate an old, post-delete, and
/// post-insert value, each no larger than 255 bytes.
const Edit = enum { select_all, left, right, home, end, backspace, delete, insert };

pub const State = struct {
    kind: Kind,
    id: u64,
    bytes: [255]u8 = @splat(0),
    len: usize = 0,
    cursor: usize = 0,
    anchor: ?usize = null,
    focus: Target = .name,
    pressed: ?struct { target: Target, order: footer.Order } = null,

    pub fn init(kind: Kind, id: u64, name: []const u8) State {
        var state: State = .{ .kind = kind, .id = id };
        if (name.len <= kind.limit() and std.unicode.utf8ValidateSlice(name)) {
            @memcpy(state.bytes[0..name.len], name);
            state.len = name.len;
            state.cursor = name.len;
            state.anchor = 0;
        }
        return state;
    }

    pub fn text(self: *const State) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn selection(self: *const State) ?struct { start: usize, end: usize } {
        const anchor = self.anchor orelse return null;
        if (anchor == self.cursor) return null;
        return .{ .start = @min(anchor, self.cursor), .end = @max(anchor, self.cursor) };
    }

    pub fn valid(self: *const State) bool {
        return self.len > 0 and self.len <= self.kind.limit() and
            std.mem.trim(u8, self.text(), " ").len != 0 and allowedInput(self.text());
    }

    pub fn params(self: *const State) ?Params {
        if (!self.valid()) return null;
        var result: Params = .{ .kind = self.kind, .id = self.id, .len = self.len };
        @memcpy(result.bytes[0..self.len], self.text());
        return result;
    }

    fn edit(self: *State, operation: Edit, text_value: []const u8, extend: bool) void {
        if (operation == .insert) {
            if (text_value.len == 0 or !allowedInput(text_value)) return;
            const replaced = if (self.selection()) |range| range.end - range.start else 0;
            if (text_value.len > self.kind.limit() - (self.len - replaced)) return;
        }
        var scratch: [4 * 255 + 16]u8 = undefined;
        var memory = std.heap.FixedBufferAllocator.init(&scratch);
        const allocator = memory.allocator();
        var widget: ui.layout.Widget = .{ .kind = .{ .text_input = .{
            .placeholder = "",
            .value = allocator.dupe(u8, self.text()) catch return,
            .cursor_pos = self.cursor,
            .selection_anchor = self.anchor,
            .on_change = noopChange,
        } } };
        switch (operation) {
            .select_all => input.selectAll(&widget),
            .left => input.moveCursorLeft(&widget, extend),
            .right => input.moveCursorRight(&widget, extend),
            .home => input.moveCursorHome(&widget, extend),
            .end => input.moveCursorEnd(&widget, extend),
            .backspace => input.backspace(allocator, &widget) catch return,
            .delete => input.deleteForward(allocator, &widget) catch return,
            .insert => input.insertText(allocator, &widget, text_value) catch return,
        }
        const value = widget.kind.text_input;
        @memcpy(self.bytes[0..value.value.len], value.value);
        self.len = value.value.len;
        self.cursor = value.cursor_pos;
        self.anchor = value.selection_anchor;
    }

    fn setFocus(self: *State, target: Target) void {
        self.focus = target;
        if (target == .name) self.edit(.select_all, "", false);
    }

    fn cycleFocus(self: *State, backwards: bool, order: footer.Order) void {
        const sequence = Footer.sequence(&footer_actions, order);
        const ordered = [_]Target{ .name, footer_actions[sequence.indices[0]].id, footer_actions[sequence.indices[1]].id };
        const current = std.mem.indexOfScalar(Target, &ordered, self.focus) orelse 0;
        for (1..ordered.len + 1) |step| {
            const i = if (backwards) (current + ordered.len - step % ordered.len) % ordered.len else (current + step) % ordered.len;
            if (ordered[i] == .apply and !self.valid()) continue;
            self.setFocus(ordered[i]);
            return;
        }
    }

    fn activate(self: *const State, target: Target) Action {
        return switch (target) {
            .name, .apply => if (self.params()) |value| .{ .apply = value } else .none,
            .cancel => .cancel,
        };
    }

    pub fn pointer(self: *State, geometry: Geometry, x: f64, y: f64, down: bool) Action {
        const hit = geometry.hit(x, y);
        if (down) {
            self.pressed = null;
            const target = hit orelse return .none;
            if (target == .apply and !self.valid()) return .none;
            self.setFocus(target);
            if (target != .name) self.pressed = .{ .target = target, .order = geometry.footer_layout.order };
            return .none;
        }
        const press = self.pressed orelse return .none;
        self.pressed = null;
        if (hit != press.target or press.order != geometry.footer_layout.order) return .none;
        return self.activate(press.target);
    }

    pub fn paste(self: *State, text_value: []const u8) void {
        if (self.focus == .name) self.edit(.insert, text_value, false);
    }

    pub fn key(self: *State, symbol: u32, utf8: []const u8, ctrl: bool, shift: bool) Action {
        if (symbol == c.XKB_KEY_Escape) return .cancel;
        if (symbol == c.XKB_KEY_Return or symbol == c.XKB_KEY_KP_Enter) return self.activate(self.focus);
        if (symbol == c.XKB_KEY_Tab or symbol == c.XKB_KEY_ISO_Left_Tab) {
            self.cycleFocus(shift or symbol == c.XKB_KEY_ISO_Left_Tab, footer.preferred);
            return .none;
        }
        if (self.focus != .name) {
            if (symbol == c.XKB_KEY_space and !ctrl) return self.activate(self.focus);
            return .none;
        }
        if (ctrl) {
            if (symbol == c.XKB_KEY_a or symbol == c.XKB_KEY_A) self.edit(.select_all, "", false);
            return .none;
        }
        switch (symbol) {
            c.XKB_KEY_Left => self.edit(.left, "", shift),
            c.XKB_KEY_Right => self.edit(.right, "", shift),
            c.XKB_KEY_Home => self.edit(.home, "", shift),
            c.XKB_KEY_End => self.edit(.end, "", shift),
            c.XKB_KEY_BackSpace => self.edit(.backspace, "", false),
            c.XKB_KEY_Delete => self.edit(.delete, "", false),
            else => self.edit(.insert, utf8, false),
        }
        return .none;
    }

    pub fn paint(self: *const State, cr: *c.cairo_t, geometry: Geometry, cursor_x: f64, cursor_y: f64) void {
        ui.cairo.setSource(cr, ui.widgets.dialog.backdropColor());
        c.cairo_paint(cr);
        var surface = ui.cairo.Layer.beginVisible(cr, geometry.frame) orelse return;
        defer surface.finish();
        const palette = ui.theme.shellPalette();
        surface.renderer.palette = palette;
        const renderer = &surface.renderer;
        ui.widgets.dialog.paintFrame(renderer, surface.local());
        const dx = -geometry.frame.x;
        const dy = -geometry.frame.y;
        drawLabel(renderer, shifted(geometry.title, dx, dy), self.kind.title(), palette.font_size * 1.4, true, palette.fg);
        self.paintName(renderer, shifted(geometry.name, dx, dy), palette);
        var label: [84]u8 = undefined;
        const note = if (self.valid())
            std.fmt.bufPrint(&label, "{d} of {d} UTF-8 bytes", .{ self.len, self.kind.limit() }) catch unreachable
        else
            "Enter a nonempty name without control characters.";
        drawLabel(renderer, shifted(geometry.note, dx, dy), note, palette.font_size, false, if (self.valid()) palette.dim else palette.danger);
        for ([_]Target{ .cancel, .apply }) |target| {
            const box = shifted(geometry.rect(target), dx, dy);
            const enabled = target != .apply or self.valid();
            const hovered = geometry.hit(cursor_x, cursor_y) == target;
            const pressed_now = if (self.pressed) |p| p.target == target and hovered else false;
            ui.widgets.button.paint(renderer, box, .{
                .label = if (target == .apply) "Apply" else "Cancel",
                .variant = if (target == .apply) .primary else .secondary,
            }, .{
                .pointer = if (!enabled) .disabled else if (pressed_now) .press else if (hovered) .hover else .idle,
                .focused = self.focus == target and enabled,
            });
        }
    }

    fn paintName(self: *const State, renderer: *ui.paint.Renderer, box: Rect, palette: ui.theme.Theme) void {
        const focused = self.focus == .name;
        const layout = field.paintFrame(renderer, box, .{}, .{ .focused = focused, .invalid = !self.valid() });
        const body = layout.text;
        if (body.w <= 0 or body.h <= 0) return;
        const style: ui.layout.TextStyle = .{ .content = self.text(), .font_size = layout.font_size, .color = palette.fg };
        var prefix = style;
        prefix.content = self.text()[0..self.cursor];
        const caret = renderer.textWidth(prefix);
        const scroll = if (focused) @max(0, caret - body.w + 2) else 0;
        const previous = renderer.clip;
        defer renderer.clip = previous;
        renderer.clip = ui.paint.intersectClip(previous, body);
        if (focused) if (self.selection()) |range| {
            prefix.content = self.text()[0..range.start];
            const start = renderer.textWidth(prefix);
            prefix.content = self.text()[0..range.end];
            const end = renderer.textWidth(prefix);
            renderer.fillRect(body.x + start - scroll, body.y + 6, @max(0, end - start), @max(0, body.h - 12), .{
                .color = palette.selectionColor(),
                .radius = 2,
            });
        };
        renderer.drawTextScrolled(.{ .x = body.x, .y = body.y, .w = body.w, .h = body.h, .scroll_x = scroll, .style = style });
        if (focused) renderer.fillRect(body.x + caret - scroll, body.y + 6, 1, @max(0, body.h - 12), .{ .color = palette.accent });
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

test "rename edits use shared UTF-8 boundaries and own their result" {
    const t = std.testing;
    var state = State.init(.layer, 42, "Old name");
    state.paste("雪🌅café");
    try t.expectEqualStrings("雪🌅café", state.text());
    _ = state.key(c.XKB_KEY_BackSpace, "", false, false);
    try t.expectEqualStrings("雪🌅caf", state.text());
    _ = state.key(c.XKB_KEY_Home, "", false, false);
    _ = state.key(c.XKB_KEY_Right, "", false, true);
    try t.expectEqualStrings("雪", state.text()[state.selection().?.start..state.selection().?.end]);
    _ = state.key(c.XKB_KEY_Delete, "", false, false);
    try t.expectEqualStrings("🌅caf", state.text());
    const result = state.key(c.XKB_KEY_Return, "", false, false);
    try t.expect(result == .apply);
    try t.expectEqual(Kind.layer, result.apply.kind);
    try t.expectEqual(@as(u64, 42), result.apply.id);
    _ = state.key(c.XKB_KEY_a, "", true, false);
    state.paste("Other");
    try t.expectEqualStrings("🌅caf", result.apply.name());
}

test "layer and document bounds reject overlong, invalid and empty names atomically" {
    const t = std.testing;
    var state = State.init(.layer, 1, "Original");
    const long = @as([65]u8, @splat('a'));
    state.paste(&long);
    try t.expectEqualStrings("Original", state.text());
    try t.expect(state.selection() != null);
    state.paste("bad\x00value");
    state.paste("\xff");
    try t.expectEqualStrings("Original", state.text());
    state.paste("   ");
    try t.expect(!state.valid());
    try t.expect(state.key(c.XKB_KEY_Return, "", false, false) == .none);
    _ = state.key(c.XKB_KEY_a, "", true, false);
    state.paste("éééééééééééééééééééééééééééééééé");
    try t.expect(state.valid());
    try t.expectEqual(@as(usize, 64), state.len);
    state.paste("x");
    try t.expectEqual(@as(usize, 64), state.len);
    var doc = State.init(.document, 9, "Draft");
    const max_name: [255]u8 = @splat('a');
    doc.paste(&max_name);
    try t.expect(doc.valid());
    try t.expectEqual(@as(usize, 255), doc.len);
    doc.paste("b");
    try t.expectEqual(@as(usize, 255), doc.len);
    _ = doc.key(c.XKB_KEY_a, "", true, false);
    _ = doc.key(c.XKB_KEY_BackSpace, "", false, false);
    try t.expect(!doc.valid());
}

test "cancel/apply pointer release and keyboard obey footer order" {
    const t = std.testing;
    const g = Geometry.initOrdered(1000, 640, .trailing);
    const swapped = Geometry.initOrdered(1000, 640, .leading);
    var state = State.init(.document, 1, "Title");
    const apply = g.rect(.apply);
    try t.expect(state.pointer(g, apply.x + 1, apply.y + 1, true) == .none);
    const new_apply = swapped.rect(.apply);
    try t.expect(state.pointer(swapped, new_apply.x + 1, new_apply.y + 1, false) == .none);
    try t.expect(state.pointer(g, apply.x + 1, apply.y + 1, true) == .none);
    try t.expect(state.pointer(g, apply.x + 1, apply.y + 1, false) == .apply);
    state.setFocus(.cancel);
    try t.expect(state.key(c.XKB_KEY_Return, "", false, false) == .cancel);
    state.setFocus(.name);
    state.cycleFocus(false, .trailing);
    try t.expectEqual(Target.cancel, state.focus);
    state.cycleFocus(false, .trailing);
    try t.expectEqual(Target.apply, state.focus);
    try t.expect(state.key(c.XKB_KEY_space, " ", false, false) == .apply);
    try t.expect(state.key(c.XKB_KEY_Escape, "", false, false) == .cancel);
}
