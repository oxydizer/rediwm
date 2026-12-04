//! CPU and RAM cards: current values beside a bounded, gap-aware history.
//! Clicking a card grows it to the full width (`app_summary_cpu.zig`,
//! `app_summary_ram.zig`) while the other slides away; the expanded card's
//! surface or collapse button brings both back. The cards and that button are shared
//! widgets placed here after the tree is arranged; their pixels are ours.
const std = @import("std");
const i18n = @import("i18n");
const tr = i18n.tr;
const ui = @import("ui");
const cairo = ui.cairo;
const theme = ui.theme;
const c = @import("../files/c.zig").api;
const app = @import("app.zig");
const App = app.App;
const Rect = cairo.Rect;
const cpu_view = @import("app_summary_cpu.zig");
const ram_view = @import("app_summary_ram.zig");
const Position = struct { x: f64, y: f64 };

pub const top: f32 = 14;
pub const card_h: f32 = 122;
const collapse_size: f32 = 28;
/// What an expanded card keeps clear at its right for the collapse button.
pub const collapse_room: f32 = collapse_size + 22;

/// Both cards' boxes at the current expansion; the hidden one may lie
/// outside the summary area while it slides away.
fn boxes(self: *const App) [2]Rect {
    const full = @as(f32, @floatFromInt(self.w)) - 32;
    const half = (full - 16) / 2;
    const progress = std.math.clamp(self.card_t, 0, 1);
    const grow = (full - half) * progress;
    var out: [2]Rect = undefined;
    if (self.card == 0) {
        out[0] = .{ .x = 16, .y = top, .w = half + grow, .h = card_h };
        out[1] = .{ .x = 32 + half + grow, .y = top, .w = half, .h = card_h };
    } else {
        out[1] = .{ .x = 32 + half - (16 + half) * progress, .y = top, .w = half + grow, .h = card_h };
        out[0] = .{ .x = out[1].x - 16 - half, .y = top, .w = half, .h = card_h };
    }
    return out;
}

/// The visible cards toggle expansion; the hidden card cannot take clicks.
pub fn layout(self: *App) void {
    const placed = boxes(self);
    for (self.cards[0..2], placed, 0..) |*card, box, index| place(card, if (self.card_open and index != self.card) null else box);
    const open = placed[self.card];
    place(&self.cards[2], if (self.card_open) .{
        .x = open.x + open.w - collapse_size - 12,
        .y = open.y + 10,
        .w = collapse_size,
        .h = collapse_size,
    } else null);
}

fn place(widget: *ui.layout.Widget, box: ?Rect) void {
    const bounds = box orelse Rect{ .x = -1, .y = -1, .w = 0, .h = 0 };
    ui.measure.measure(widget, bounds.w, bounds.h);
    ui.arrange.arrange(widget, bounds.x, bounds.y, bounds.w, bounds.h);
}

pub fn paint(self: *App, cr: *c.cairo_t) void {
    const full = @as(f32, @floatFromInt(self.w)) - 32;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_rectangle(cr, 16, top, full, card_h);
    c.cairo_clip(cr);
    const progress = std.math.clamp(self.card_t, 0, 1);
    for (boxes(self), 0..) |box, index| {
        const leaving = progress > 0 and index != self.card;
        if (leaving and progress >= 1) continue;
        const group = leaving;
        if (group) c.cairo_push_group(cr);
        paintFrame(self, cr, index, box);
        if (index == self.card and progress > 0) {
            // Cross-fade through the midpoint: compact content out, expanded in.
            const expanded = progress >= 0.5;
            const alpha = if (expanded) 2 * progress - 1 else 1 - 2 * progress;
            if (alpha > 0) {
                if (alpha < 1) c.cairo_push_group(cr);
                if (!expanded) paintCompact(self, cr, index, box) else if (index == 0) cpu_view.paint(self, cr, box) else ram_view.paint(self, cr, box);
                if (alpha < 1) {
                    c.cairo_pop_group_to_source(cr);
                    c.cairo_paint_with_alpha(cr, alpha);
                }
            }
        } else paintCompact(self, cr, index, box);
        if (group) {
            c.cairo_pop_group_to_source(cr);
            c.cairo_paint_with_alpha(cr, 1 - progress);
        }
    }
}

fn paintFrame(self: *App, cr: *c.cairo_t, index: usize, box: Rect) void {
    const card = &self.cards[index];
    const lit = card.kind.row.state == .hover or card.kind.row.state == .press or self.dispatcher.focused == card;
    var border = theme.global.app_divider;
    if (lit) {
        border = theme.shellPalette().accent;
        border[3] *= 0.7;
    }
    if (cairo.Layer.begin(cr, box)) |value| {
        var layer = value;
        layer.renderer.fillRect(0.5, 0.5, box.w - 1, box.h - 1, .{
            .color = theme.global.app_bar,
            .radius = theme.global.radius_md,
            .border_width = 1,
            .border_color = border,
        });
        layer.finish();
    }
}

/// The icon badge at a card's top-left; `compact` is the narrow layout.
pub fn paintBadge(cr: *c.cairo_t, index: usize, box: Rect, compact: bool) void {
    const accent = theme.shellPalette().accent;
    const badge: f32 = if (compact) 28 else 36;
    if (cairo.Layer.begin(cr, .{ .x = box.x + 12, .y = box.y + 12, .w = badge, .h = badge })) |value| {
        var layer = value;
        var tint = accent;
        tint[3] *= 0.14;
        layer.renderer.fillRect(0, 0, badge, badge, .{ .color = tint, .radius = theme.global.radius });
        layer.renderer.drawIcon(5, 5, badge - 10, badge - 10, .{ .id = if (index == 0) .cpu else .ram, .color = accent });
        layer.finish();
    }
}

pub fn cpuPercent(self: *const App) ?f64 {
    return if (self.model.snapshot) |snapshot| snapshot.cpu_percent else null;
}

pub fn memoryPercent(self: *const App) ?f64 {
    const memory = (self.model.snapshot orelse return null).memory orelse return null;
    return if (memory.total > 0) @as(f64, @floatFromInt(memory.used())) * 100 / @as(f64, @floatFromInt(memory.total)) else null;
}

/// The card's large current percentage.
pub fn paintPercent(cr: *c.cairo_t, percent: ?f64, box: Rect, scale: f32) void {
    var buf: [32]u8 = undefined;
    const text = if (percent) |value| std.fmt.bufPrint(&buf, "{d:.1}%", .{value}) catch "—" else "—";
    label(cr, text, box, cairo.headingSize() * scale, true);
}

fn paintCompact(self: *App, cr: *c.cairo_t, index: usize, box: Rect) void {
    const compact = box.w < 420;
    const info_width = std.math.clamp(box.w * 0.38, 200, 260);
    const snap = self.model.snapshot;
    const mem = if (snap) |current| current.memory else null;
    const percent = if (index == 0) cpuPercent(self) else memoryPercent(self);
    paintBadge(cr, index, box, compact);
    const text_x = box.x + (if (compact) @as(f32, 48) else 62);
    const text_w = if (compact) box.w - 166 else info_width - 76;
    label(cr, if (index == 0) tr("CPU") else tr("RAM"), .{ .x = text_x, .y = box.y + 10, .w = text_w, .h = 24 }, cairo.headingSize() * 1.25, true);
    var buf: [128]u8 = undefined;
    const number_box: Rect = if (compact)
        .{ .x = box.x + box.w - 118, .y = box.y + 8, .w = 106, .h = 36 }
    else
        .{ .x = text_x, .y = box.y + (if (index == 0) @as(f32, 36) else 58), .w = text_w, .h = 40 };
    paintPercent(cr, percent, number_box, if (compact) 2.2 else 2.6);
    const details: Rect = if (compact)
        .{ .x = box.x + 12, .y = box.y + 43, .w = box.w - 24, .h = 22 }
    else
        .{ .x = text_x, .y = box.y + (if (index == 0) @as(f32, 84) else 34), .w = text_w, .h = 24 };
    if (index == 0) {
        label(cr, cpuLine(self, &buf), details, cairo.textSize(), false);
    } else {
        const text = if (mem) |usage| app.bytesPair(&buf, usage.used(), usage.total) else "—";
        label(cr, text, details, cairo.textSize(), false);
        const meter: Rect = if (compact)
            .{ .x = box.x + 12, .y = box.y + 66, .w = box.w - 24, .h = 4 }
        else
            .{ .x = text_x, .y = box.y + 101, .w = text_w, .h = 8 };
        paintMeter(cr, meter, percent);
    }
    const axis_w = axisWidth(cr, index, if (mem) |usage| usage.total else null);
    const graph: Rect = if (compact)
        .{ .x = box.x + 12, .y = box.y + 78, .w = box.w - 32 - axis_w, .h = 32 }
    else
        .{ .x = box.x + info_width, .y = box.y + 18, .w = box.w - info_width - axis_w - 20, .h = 84 };
    paintGraph(self, cr, index, graph, compact);
}

/// "3.2 GHz · 16 CPUs", or just the count without a frequency.
pub fn cpuLine(self: *const App, buf: []u8) []const u8 {
    var count_buf: [48]u8 = undefined;
    const system = if (self.model.snapshot) |snapshot| snapshot.system else @import("proc.zig").System{};
    const count = if (system.logical_cpus) |logical_cpus| i18n.fmt(&count_buf, i18n.trn("{n} CPU", "{n} CPUs", logical_cpus), .{ .n = logical_cpus }) catch "—" else "—";
    return if (system.frequency_ghz) |ghz| std.fmt.bufPrint(buf, "{d:.1} GHz · {s}", .{ ghz, count }) catch "—" else std.fmt.bufPrint(buf, "{s}", .{count}) catch "—";
}

/// The 60-second history with its grid, axis and caption (not when compact).
pub fn paintGraph(self: *const App, cr: *c.cairo_t, index: usize, graph: Rect, compact: bool) void {
    const total = if (self.model.snapshot) |snapshot| if (snapshot.memory) |memory| memory.total else null else null;
    paintGrid(cr, graph, index, total, compact);
    paintHistory(self, cr, index, graph);
    if (!compact) label(cr, tr("60 seconds"), .{ .x = graph.x, .y = graph.y + graph.h + 2, .w = graph.w, .h = 16 }, cairo.statusSize(), false);
}

pub fn label(cr: *c.cairo_t, text: []const u8, box: Rect, size: f32, bold: bool) void {
    app.textBox(cr, text, box, size, bold, theme.global.window_fg);
}

/// Like `label`, ending at the box's right edge.
pub fn labelRight(cr: *c.cairo_t, text: []const u8, box: Rect, size: f32, bold: bool) void {
    const width: f32 = @floatCast(cairo.measureText(cr, text, size, bold));
    const x = @max(box.x, box.x + box.w - width);
    label(cr, text, .{ .x = x, .y = box.y, .w = box.x + box.w - x, .h = box.h }, size, bold);
}

pub fn paintMeter(cr: *c.cairo_t, box: Rect, percent: ?f64) void {
    if (box.w <= 0 or box.h <= 0) return;
    if (cairo.Layer.begin(cr, box)) |value| {
        var layer = value;
        drawMeter(&layer.renderer, .{ .x = 0, .y = 0, .w = box.w, .h = box.h }, percent);
        layer.finish();
    }
}

/// A rounded track filled to `percent`, in the renderer's coordinates.
pub fn drawMeter(renderer: *ui.paint.Renderer, box: Rect, percent: ?f64) void {
    if (box.w <= 0 or box.h <= 0) return;
    renderer.fillRect(box.x, box.y, box.w, box.h, .{ .color = theme.global.app_divider, .radius = box.h / 2 });
    const value = percent orelse return;
    const width = box.w * @as(f32, @floatCast(std.math.clamp(value / 100, 0, 1)));
    if (width > 0) renderer.fillRect(box.x, box.y, width, box.h, .{ .color = theme.shellPalette().accent, .radius = @min(width, box.h) / 2 });
}

fn axisLabel(buf: []u8, index: usize, total: ?u64, quarter: usize) []const u8 {
    if (index == 0) return std.fmt.bufPrint(buf, "{d}%", .{quarter * 25}) catch "—";
    const bytes = total orelse return "—";
    if (quarter == 0) return "0 B";
    // Divide before multiplying so very large capacities cannot overflow.
    return app.bytesLabel(buf, bytes / 4 * quarter + bytes % 4 * quarter / 4);
}

pub fn axisWidth(cr: *c.cairo_t, index: usize, total: ?u64) f32 {
    var width: f32 = 0;
    var buf: [32]u8 = undefined;
    for (0..5) |quarter| width = @max(width, @as(f32, @floatCast(cairo.measureText(cr, axisLabel(&buf, index, total, quarter), cairo.statusSize(), false))));
    return width;
}

fn paintGrid(cr: *c.cairo_t, graph: Rect, index: usize, total: ?u64, compact: bool) void {
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_set_line_width(cr, 1);
    cairo.setSource(cr, theme.global.app_divider);
    for (0..5) |line| {
        const x = graph.x + graph.w * @as(f32, @floatFromInt(line)) / 4;
        c.cairo_move_to(cr, x, graph.y);
        c.cairo_line_to(cr, x, graph.y + graph.h);
        if (!compact or line % 2 == 0) {
            const y = graph.y + graph.h * @as(f32, @floatFromInt(line)) / 4;
            c.cairo_move_to(cr, graph.x, y);
            c.cairo_line_to(cr, graph.x + graph.w, y);
        }
    }
    c.cairo_stroke(cr);
    var buf: [32]u8 = undefined;
    for (0..5) |line| {
        if (compact and line % 2 != 0) continue;
        const y = graph.y + graph.h * @as(f32, @floatFromInt(line)) / 4;
        label(cr, axisLabel(&buf, index, total, 4 - line), .{ .x = graph.x + graph.w + 8, .y = y - 8, .w = 80, .h = 16 }, cairo.statusSize(), false);
    }
}

fn paintHistory(self: *const App, cr: *c.cairo_t, index: usize, graph: Rect) void {
    const snap = self.model.snapshot orelse return;
    var points: [60]Position = undefined;
    var count: usize = 0;
    var last: ?u64 = null;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_rectangle(cr, graph.x, graph.y - 1, graph.w, graph.h + 2);
    c.cairo_clip(cr);
    for (self.history.points[0..self.history.count]) |point| {
        const value = if (index == 0) point.cpu else point.memory;
        const age = snap.at_ns -| point.at_ns;
        if (value == null or age >= 60_000_000_000 or (last != null and point.at_ns -| last.? > 2_000_000_000)) {
            paintSegment(cr, points[0..count], graph.y + graph.h);
            count = 0;
            last = null;
        }
        if (value == null or age >= 60_000_000_000) continue;
        points[count] = .{
            .x = graph.x + graph.w * (1 - @as(f64, @floatFromInt(age)) / 60_000_000_000),
            .y = graph.y + graph.h * (1 - std.math.clamp(value.?, 0, 100) / 100),
        };
        count += 1;
        last = point.at_ns;
    }
    paintSegment(cr, points[0..count], graph.y + graph.h);
}

fn paintSegment(cr: *c.cairo_t, points: []const Position, bottom: f64) void {
    if (points.len == 0) return;
    const accent = theme.shellPalette().accent;
    if (points.len == 1) {
        cairo.setSource(cr, accent);
        c.cairo_arc(cr, points[0].x, points[0].y, 1.5, 0, 2 * std.math.pi);
        c.cairo_fill(cr);
        return;
    }
    var top_y = bottom;
    c.cairo_move_to(cr, points[0].x, bottom);
    for (points) |point| {
        c.cairo_line_to(cr, point.x, point.y);
        top_y = @min(top_y, point.y);
    }
    c.cairo_line_to(cr, points[points.len - 1].x, bottom);
    c.cairo_close_path(cr);
    const gradient = c.cairo_pattern_create_linear(0, top_y, 0, @max(top_y + 1, bottom));
    defer c.cairo_pattern_destroy(gradient);
    c.cairo_pattern_add_color_stop_rgba(gradient, 0, accent[0], accent[1], accent[2], accent[3] * 0.28);
    c.cairo_pattern_add_color_stop_rgba(gradient, 1, accent[0], accent[1], accent[2], accent[3] * 0.025);
    c.cairo_set_source(cr, gradient);
    c.cairo_fill(cr);
    c.cairo_move_to(cr, points[0].x, points[0].y);
    for (points[1..]) |point| c.cairo_line_to(cr, point.x, point.y);
    cairo.setSource(cr, accent);
    c.cairo_set_line_width(cr, 2);
    c.cairo_set_line_cap(cr, c.CAIRO_LINE_CAP_ROUND);
    c.cairo_set_line_join(cr, c.CAIRO_LINE_JOIN_ROUND);
    c.cairo_stroke(cr);
}
