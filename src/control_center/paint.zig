//! The frame tick, the sidebar's animated highlight and painting content.

const std = @import("std");
const gpa = @import("memory").gpa;
const anim = @import("ui").anim;
const ui = @import("ui");
const layout = ui.layout;
const Widget = layout.Widget;
const log = std.log.scoped(.control_center);
const settings_search = @import("search.zig");
const panel = @import("panel.zig");
const palette = panel.palette;
const pageClicked = panel.pageClicked;
const ControlCenter = @import("ControlCenter.zig");

/// Lays out and steps what is due (`App.onLoop`); painting is `paintContent`.
/// Returns whether an animation needs another frame.
pub fn tick(cc: *ControlCenter, now_ms: i64) bool {
    cc.search.syncAvailability(cc);
    if (cc.search.pending_result != null) settings_search.apply(cc);
    // A live update must not wait for an open dropdown: that leaves the
    // page permanently unsettled. rebuildTree preserves compatible menus.
    const scale_changed = cc.root.measured_scale != cc.window.scale;
    // Remeasure on the new output. Rebuild wrapped lines and fixed text
    // columns once a pressed control can release its widget.
    if (scale_changed) cc.refresh_pending = true;
    const rebuild = cc.refresh_pending and !cc.pointer_down;
    if ((cc.layout_pending or scale_changed or rebuild) and cc.panel_box.width > 0 and cc.panel_box.height > 0) {
        cc.layout_pending = false;
        if (rebuild or cc.resizeNeedsTree()) cc.rebuildTree();
        cc.resizeLayout();
        cc.layoutContent();
    }
    if (cc.scroll_gliding) {
        const revision = ui.layout.paint_revision;
        cc.scroll_gliding = ui.widgets.scroll_container.stepGlides(&cc.root, now_ms, anim.rasterPixelQuantum(cc.window.scale));
        if (revision != ui.layout.paint_revision) cc.dirty = true;
    }
    {
        const revision = ui.layout.paint_revision;
        cc.bars = ui.widgets.scroll_container.stepBars(&cc.root, now_ms);
        if (revision != ui.layout.paint_revision) cc.dirty = true;
    }
    const caret_moving = cc.focused and ui.input.current.focused != null and ui.input.current.caret.animating(now_ms);
    if (caret_moving) cc.dirty = true;
    const nav_changed = cc.stepNavHighlights(now_ms);
    if (nav_changed) cc.dirty = true;
    const selection_moving = anim.observeUnsettled(cc.nav_selection, now_ms);
    const hover_moving = anim.observeUnsettled(cc.nav_hover.row, now_ms);
    const hover_fading = anim.observeUnsettled(cc.nav_hover.alpha, now_ms);
    const nav_moving = selection_moving or hover_moving or hover_fading;
    return cc.layout_pending or ((cc.scroll_gliding or cc.bars.pending() or nav_moving or caret_moving) and !anim.clockOverridden());
}

pub fn syncNavHover(cc: *ControlCenter) void {
    const cell: ?ui.hover_glide.Cell = if (ui.input.current.hovered) |widget| switch (widget.kind) {
        .row => |data| if (data.owner == @as(?*anyopaque, cc) and data.on_click == pageClicked)
            .{ .col = 0, .row = @intCast(cc.navIndex(@fromBackingInt(@intCast(data.id))) orelse return) }
        else
            null,
        else => null,
    } else null;
    if (std.meta.eql(cc.nav_hover.target, cell)) return;
    cc.nav_hover.setTarget(anim.nowMs(), cell);
    cc.scheduleFrame();
}

pub fn stepNavHighlights(cc: *ControlCenter, now_ms: i64) bool {
    if (cc.is_welcome) return false;
    const list = &cc.sidebar_children[1];
    if (list.children.len == 0) return false;
    const pitch = panel.metrics.sidebar_row;
    const quantum = anim.rasterPixelQuantum(cc.window.scale) / pitch;
    const pos = cc.nav_selection.value(now_ms);
    const selected = if (cc.nav_selection.settled(now_ms)) pos else @round(pos / quantum) * quantum;
    const before = cc.nav_hover.frame;
    const hover_changed = cc.nav_hover.step(now_ms, 1, quantum);
    const selection_changed = selected != cc.nav_selected_row;
    if (!selection_changed and !hover_changed) return false;
    // Repaint the rows the highlights left and reached, not the whole
    // list: the hover's opacity also depends on the selection.
    if (selection_changed) {
        markNavRows(list, cc.nav_selected_row);
        markNavRows(list, selected);
    }
    if (hover_changed or (selection_changed and before.alpha > 0)) {
        markNavRows(list, before.row);
        markNavRows(list, cc.nav_hover.frame.row);
    }
    cc.nav_selected_row = selected;
    anim.observeNoteChanged();
    return true;
}

/// The one or two rows a highlight at fractional row `pos` covers.
pub fn markNavRows(list: *Widget, pos: f32) void {
    const clamped = std.math.clamp(pos, 0, @as(f32, @floatFromInt(list.children.len - 1)));
    list.children[@intFromFloat(@floor(clamped))].markPaintDirty();
    list.children[@intFromFloat(@ceil(clamped))].markPaintDirty();
}

/// Paint once beneath the rows so the fills can move through their gaps.
pub fn paintNavHighlights(owner: ?*anyopaque, list: *const Widget, renderer: *ui.paint.Renderer) void {
    const cc: *ControlCenter = @ptrCast(@alignCast(owner orelse return));
    if (list.children.len == 0) return;
    const colors = renderer.palette orelse palette();
    const hover = cc.nav_hover.frame;
    const apart = std.math.clamp(@abs(hover.row - cc.nav_selected_row), 0, 1);
    const alpha = std.math.clamp(hover.alpha, 0, 1) * apart;
    if (alpha > 0) {
        const box = navRowBox(list, hover.row);
        ui.widgets.highlight.paint(renderer, box, .{
            .color = scaleAlpha(colors.sidebarHover(), alpha),
            .radius = colors.radius,
            .border_width = 1,
            .border_color = scaleAlpha(colors.border_soft, alpha),
        });
    }
    if (cc.navIndex(cc.page) == null) return;
    const box = navRowBox(list, cc.nav_selected_row);
    ui.widgets.highlight.paint(renderer, box, .{
        .color = colors.sidebarSelected(),
        .radius = colors.radius,
        .border_width = 1,
        .border_color = colors.start_menu_selected_border,
    });
    ui.widgets.row.paintMarker(renderer, box, colors.start_menu_selected_marker);
}

pub fn navRowBox(list: *const Widget, pos: f32) ui.paint.ClipRect {
    const clamped = std.math.clamp(pos, 0, @as(f32, @floatFromInt(list.children.len - 1)));
    const low: usize = @intFromFloat(@floor(clamped));
    const lower = &list.children[low];
    const upper = &list.children[@min(low + 1, list.children.len - 1)];
    const fraction = clamped - @as(f32, @floatFromInt(low));
    return .{ .x = lower.computed_x, .y = lower.computed_y + (upper.computed_y - lower.computed_y) * fraction, .w = lower.computed_width, .h = lower.computed_height };
}

pub fn scaleAlpha(color: [4]f32, alpha: f32) [4]f32 {
    return .{ color[0], color[1], color[2], color[3] * alpha };
}

pub fn requestWidgetRepaint(cc: *ControlCenter) void {
    cc.dirty = true;
    cc.scheduleFrame();
}

pub fn requestRepaint(cc: *ControlCenter) void {
    cc.background.invalidate();
    cc.dirty = true;
    cc.scheduleFrame();
}

/// Device pixels of the body at the window's scale.
pub fn pixelSize(cc: *const ControlCenter) struct { i32, i32 } {
    const scale = cc.window.scale;
    return .{
        @max(1, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(cc.panel_box.width)) * scale)))),
        @max(1, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(cc.panel_box.height)) * scale)))),
    };
}

/// Paints what changed into `cc.pixels` and adds it to `cc.unshown`.
pub fn paintContent(cc: *ControlCenter) void {
    if (cc.panel_box.width <= 0 or cc.panel_box.height <= 0) return;
    if (cc.built_page == null) cc.relayout();
    const scale = cc.window.scale;
    if (cc.painted_scale != scale) cc.background.invalidate();
    const width, const height = cc.pixelSize();
    const count = @as(usize, @intCast(width)) * @as(usize, @intCast(height));
    if (cc.pixels.len != count) {
        const pixels = gpa.alloc(u32, count) catch |err| {
            log.err("could not paint Settings: {}", .{err});
            return;
        };
        gpa.free(cc.pixels);
        cc.pixels = pixels;
        cc.pixel_stamp = .{};
        cc.background.invalidate();
    }
    var renderer = ui.paint.Renderer.init(cc.pixels, width, height, scale);
    renderer.palette = palette();
    cc.background.paintIncremental(gpa, &cc.root, &renderer, &cc.pixel_stamp);
    if (cc.painted_scale == scale) {
        if (cc.background.damage) |box| cc.unshown.add(.{
            .x = @intFromFloat(@floor(box.x)),
            .y = @intFromFloat(@floor(box.y)),
            .w = @intFromFloat(@ceil(box.w) + 1),
            .h = @intFromFloat(@ceil(box.h) + 1),
        }) else cc.unshown = .whole;
    } else cc.unshown = .whole;
    cc.painted_scale = scale;
    cc.dirty = false;
    if (cc.idle_timer) |timer| timer.timerUpdate(idle_release_ms) catch {};
}

/// How long Settings keeps its repaint caches after its last paint.
const idle_release_ms = 15_000;

/// Settings left open keeps three window-sized images; an idle window gives
/// them back, and the next change paints it whole once.
pub fn releaseIdlePixels(cc: *ControlCenter) void {
    if (cc.dirty) return;
    cc.background.deinit(gpa);
    gpa.free(cc.pixels);
    cc.pixels = &.{};
    cc.pixel_stamp = .{};
}
