//! Export settings for the flattened image. Format and quality remain local
//! until the user confirms Export and selects a destination in the chooser.
const std = @import("std");
const kit = @import("app_kit");
const ui = kit.ui;
const c = kit.c;
const footer = ui.widgets.dialog_footer;
const Footer = footer.Footer(Target);

pub const Format = enum { png, jpeg, webp };
pub const Params = struct { format: Format, quality: u8 };
pub const Action = union(enum) { none, cancel, apply: Params };
pub const Rect = ui.widgets.field.Rect;
pub const Target = enum {
    png,
    jpeg,
    webp,
    quality,
    cancel,
    export_image,

    pub fn id(self: Target) []const u8 {
        return switch (self) {
            .png => "export_png",
            .jpeg => "export_jpeg",
            .webp => "export_webp",
            .quality => "export_quality",
            .cancel => "export_cancel",
            .export_image => "export_apply",
        };
    }
};
pub const targets = [_]Target{ .png, .jpeg, .webp, .quality, .cancel, .export_image };
const actions = [_]Footer.Action{
    .{ .id = .cancel, .role = .cancel, .width = 104 },
    .{ .id = .export_image, .role = .primary, .width = 112 },
};
const labels = [_][]const u8{ "PNG", "JPEG", "WebP" };

fn noopSegment(_: ?*anyopaque, _: usize, _: usize) void {}
fn noopSlider(_: ?*anyopaque, _: usize, _: f32) void {}

fn segmentWidget(rect: Rect, format: Format) ui.layout.Widget {
    return .{
        .computed_x = rect.x,
        .computed_y = rect.y,
        .computed_width = rect.w,
        .computed_height = rect.h,
        .kind = .{ .segmented = .{ .labels = &labels, .selected = @backingInt(format), .on_change = noopSegment } },
    };
}

fn sliderWidget(rect: Rect, value: u8, enabled_now: bool) ui.layout.Widget {
    return .{
        .computed_x = rect.x,
        .computed_y = rect.y,
        .computed_width = rect.w,
        .computed_height = rect.h,
        .kind = .{ .slider = .{ .value = @floatFromInt(value), .min = 1, .max = 100, .step = 1, .on_change = noopSlider, .disabled = !enabled_now } },
    };
}

fn shift(rect: Rect, x: f32, y: f32) Rect {
    return .{ .x = rect.x + x, .y = rect.y + y, .w = rect.w, .h = rect.h };
}

pub const Geometry = struct {
    frame: Rect,
    title: Rect,
    format_label: Rect,
    formats: Rect,
    quality_label: Rect,
    quality: Rect,
    note: Rect,
    footer_layout: Footer.Layout,

    pub fn init(window_w: i32, window_h: i32) Geometry {
        return initOrdered(window_w, window_h, footer.preferred);
    }
    pub fn initOrdered(window_w: i32, window_h: i32, order: footer.Order) Geometry {
        const w: f32 = @floatFromInt(window_w);
        const h: f32 = @floatFromInt(window_h);
        const card_w = std.math.clamp(w - 16, 0, 450);
        const card_h = std.math.clamp(h - 16, 0, 316);
        const x = @round((w - card_w) / 2);
        const y = @round((h - card_h) / 2);
        const scale_y = card_h / 316;
        const inset = @min(20, card_w / 8);
        const gap = @min(12, card_w / 12);
        const inner = @max(0, card_w - 2 * inset);
        const left = x + inset;
        const button_h = 36 * scale_y;
        return .{
            .frame = .{ .x = x, .y = y, .w = card_w, .h = card_h },
            .title = .{ .x = left, .y = y + 10 * scale_y, .w = inner, .h = 38 * scale_y },
            .format_label = .{ .x = left, .y = y + 53 * scale_y, .w = inner, .h = 22 * scale_y },
            .formats = .{ .x = left, .y = y + 79 * scale_y, .w = inner, .h = 36 * scale_y },
            .quality_label = .{ .x = left, .y = y + 131 * scale_y, .w = inner, .h = 22 * scale_y },
            .quality = .{ .x = left, .y = y + 154 * scale_y, .w = inner, .h = 30 * scale_y },
            .note = .{ .x = left, .y = y + 195 * scale_y, .w = inner, .h = 46 * scale_y },
            .footer_layout = Footer.layout(&actions, order, .{ .x = left, .y = y + 260 * scale_y, .w = inner, .h = button_h }, .{ .height = button_h, .gap = gap }),
        };
    }
    pub fn rect(self: Geometry, target: Target) Rect {
        return switch (target) {
            .png, .jpeg, .webp => blk: {
                const widget = segmentWidget(self.formats, .png);
                break :blk ui.widgets.segmented.geometry(&widget, labels.len).cell(@backingInt(target));
            },
            .quality => self.quality,
            .cancel, .export_image => self.footer_layout.rect(target) orelse .{ .x = 0, .y = 0, .w = 0, .h = 0 },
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

pub const State = struct {
    format: Format = .png,
    quality: u8 = 90,
    focus: Target = .png,
    pressed: ?struct { target: Target, order: footer.Order } = null,

    pub fn init() State {
        return .{};
    }
    pub fn params(self: State) Params {
        return .{ .format = self.format, .quality = self.quality };
    }
    pub fn enabled(self: State, target: Target) bool {
        return target != .quality or self.format != .png;
    }

    fn activate(self: *State, target: Target) Action {
        switch (target) {
            .png, .jpeg, .webp => self.format = @fromBackingInt(@intCast(@backingInt(target))),
            .quality => {},
            .cancel => return .cancel,
            .export_image => return .{ .apply = self.params() },
        }
        return .none;
    }

    fn setQuality(self: *State, geometry: Geometry, x: f64) void {
        if (!self.enabled(.quality) or !std.math.isFinite(x) or geometry.quality.w <= 0) return;
        var widget = sliderWidget(geometry.quality, self.quality, true);
        ui.widgets.slider.setFromPointer(&widget, @floatCast(x));
        self.quality = @intFromFloat(widget.kind.slider.value);
    }

    pub fn motion(self: *State, geometry: Geometry, x: f64, _: f64) void {
        if (self.pressed) |press| {
            if (press.target == .quality) self.setQuality(geometry, x);
        }
    }

    pub fn pointer(self: *State, geometry: Geometry, x: f64, y: f64, down: bool) Action {
        const hit = geometry.hit(x, y);
        if (down) {
            self.pressed = null;
            if (hit) |target| {
                if (!self.enabled(target)) return .none;
                self.focus = target;
                self.pressed = .{ .target = target, .order = geometry.footer_layout.order };
                if (target == .quality) self.setQuality(geometry, x);
            }
            return .none;
        }
        const press = self.pressed orelse return .none;
        self.pressed = null;
        if (press.target == .quality) {
            self.setQuality(geometry, x);
            return .none;
        }
        if (hit != press.target or press.order != geometry.footer_layout.order) return .none;
        return self.activate(press.target);
    }

    fn stepFocus(self: *State, reverse: bool) void {
        // The segmented format choice is one keyboard stop. Arrow keys
        // choose another format; Tab advances to the next control.
        const selected: Target = @fromBackingInt(@intCast(@backingInt(self.format)));
        const order = footer.preferred;
        const left: Target = if (order == .leading) .export_image else .cancel;
        const right: Target = if (order == .leading) .cancel else .export_image;
        const sequence = [_]Target{ selected, .quality, left, right };
        var i: usize = 0;
        for (sequence, 0..) |target, index| {
            if (target == self.focus) i = index;
        }
        for (0..sequence.len) |_| {
            i = if (reverse) (i + sequence.len - 1) % sequence.len else (i + 1) % sequence.len;
            if (self.enabled(sequence[i])) {
                self.focus = sequence[i];
                return;
            }
        }
    }
    pub fn key(self: *State, symbol: u32, _: []const u8, _: bool, shift_down: bool) Action {
        if (symbol == c.XKB_KEY_Escape) return .cancel;
        if (symbol == c.XKB_KEY_Return or symbol == c.XKB_KEY_KP_Enter) return .{ .apply = self.params() };
        if (symbol == c.XKB_KEY_Tab or symbol == c.XKB_KEY_ISO_Left_Tab) {
            self.stepFocus(shift_down or symbol == c.XKB_KEY_ISO_Left_Tab);
            return .none;
        }
        if (symbol == c.XKB_KEY_space) return self.activate(self.focus);
        if (self.focus == .quality and self.enabled(.quality)) {
            switch (symbol) {
                c.XKB_KEY_Left, c.XKB_KEY_Down => self.quality = @max(1, self.quality -| 1),
                c.XKB_KEY_Right, c.XKB_KEY_Up => self.quality = @min(100, self.quality + 1),
                c.XKB_KEY_Home => self.quality = 1,
                c.XKB_KEY_End => self.quality = 100,
                else => {},
            }
        } else if (@backingInt(self.focus) <= @backingInt(Target.webp)) {
            const i: usize = @backingInt(self.focus);
            switch (symbol) {
                c.XKB_KEY_Left => self.focus = targets[(i + 2) % 3],
                c.XKB_KEY_Right => self.focus = targets[(i + 1) % 3],
                else => return .none,
            }
            return self.activate(self.focus);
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
        drawLabel(renderer, shift(geometry.title, dx, dy), "Export image", palette.font_size * 1.4, true, palette.fg);
        drawLabel(renderer, shift(geometry.format_label, dx, dy), "Format", palette.font_size, true, if (@backingInt(self.focus) <= @backingInt(Target.webp)) palette.accent else palette.fg);
        const segment = segmentWidget(shift(geometry.formats, dx, dy), self.format);
        ui.paint.paintSegmented(&segment, segment.kind.segmented, renderer);
        var quality_buf: [32]u8 = undefined;
        const quality_text = if (self.enabled(.quality)) std.fmt.bufPrint(&quality_buf, "Quality: {d}%", .{self.quality}) catch unreachable else "Quality: lossless";
        drawLabel(renderer, shift(geometry.quality_label, dx, dy), quality_text, palette.font_size, true, if (self.focus == .quality) palette.accent else palette.fg);
        if (self.enabled(.quality)) {
            const slider = sliderWidget(shift(geometry.quality, dx, dy), self.quality, true);
            ui.widgets.slider.paintShaded(&slider, slider.kind.slider, renderer);
        } else {
            drawLabel(renderer, shift(geometry.quality, dx, dy), "Not applicable to PNG.", palette.font_size, false, palette.fg);
        }
        const note = switch (self.format) {
            .png => "Lossless image. Transparency is preserved.",
            .jpeg => "Transparent areas are exported on white.",
            .webp => "Compressed image. Transparency is preserved.",
        };
        drawLabel(renderer, shift(geometry.note, dx, dy), note, palette.font_size, false, palette.fg);
        for ([_]Target{ .cancel, .export_image }) |target| {
            const hover = geometry.hit(cursor_x, cursor_y) == target;
            const press = if (self.pressed) |p| p.target == target and hover else false;
            ui.widgets.button.paint(renderer, shift(geometry.rect(target), dx, dy), .{
                .label = if (target == .cancel) "Cancel" else "Export",
                .variant = if (target == .export_image) .primary else .secondary,
            }, .{ .pointer = if (press) .press else if (hover) .hover else .idle, .focused = self.focus == target });
        }
    }
};

fn drawLabel(renderer: *ui.paint.Renderer, box: Rect, content: []const u8, font_size: f32, bold: bool, color: [4]f32) void {
    renderer.drawText(box.x, box.y, box.w, box.h, .{ .content = content, .font_size = font_size, .weight = if (bold) 700 else 400, .color = color });
}

test "export selection, quality drag, keyboard and cancel" {
    var state = State.init();
    const g = Geometry.init(640, 430);
    try std.testing.expect(!state.enabled(.quality));
    const jpeg = g.rect(.jpeg);
    _ = state.pointer(g, jpeg.x + jpeg.w / 2, jpeg.y + 2, true);
    _ = state.pointer(g, jpeg.x + jpeg.w / 2, jpeg.y + 2, false);
    try std.testing.expectEqual(Format.jpeg, state.format);
    try std.testing.expect(state.enabled(.quality));
    _ = state.pointer(g, g.quality.x + 1, g.quality.y + 2, true);
    state.motion(g, g.quality.x + g.quality.w + 10, g.quality.y);
    _ = state.pointer(g, g.quality.x + g.quality.w + 10, g.quality.y, false);
    try std.testing.expectEqual(@as(u8, 100), state.quality);
    _ = state.key(c.XKB_KEY_Left, "", false, false);
    try std.testing.expectEqual(@as(u8, 99), state.quality);
    _ = state.key(c.XKB_KEY_Home, "", false, false);
    try std.testing.expectEqual(@as(u8, 1), state.quality);
    try std.testing.expectEqual(Format.jpeg, state.key(c.XKB_KEY_Return, "", false, false).apply.format);
    try std.testing.expect(state.key(c.XKB_KEY_Escape, "", false, false) == .cancel);
}

test "export geometry hit agrees with each painted target" {
    const geometry = Geometry.init(640, 430);
    for (targets) |target| {
        const box = geometry.rect(target);
        try std.testing.expectEqual(target, geometry.hit(box.x + box.w / 2, box.y + box.h / 2).?);
    }
    var state = State.init();
    const first: Target = if (footer.preferred == .leading) .export_image else .cancel;
    _ = state.key(c.XKB_KEY_Tab, "", false, false);
    try std.testing.expectEqual(first, state.focus);
    _ = state.key(c.XKB_KEY_Tab, "", false, true);
    try std.testing.expectEqual(Target.png, state.focus);
    _ = state.key(c.XKB_KEY_Right, "", false, false);
    try std.testing.expectEqual(Format.jpeg, state.format);
    _ = state.key(c.XKB_KEY_Tab, "", false, false);
    try std.testing.expectEqual(Target.quality, state.focus);
}
