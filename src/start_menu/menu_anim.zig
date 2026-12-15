//! The frame tick, the selection and hover highlight glides, and the search caret.

const std = @import("std");
const anim = @import("ui").anim;
const ui = @import("ui");
const layout = ui.layout;
const Widget = layout.Widget;
const theme = ui.theme;
const Anim = anim.Anim;
const panel = @import("panel.zig");
const Highlights = panel.Highlights;
const row_pitch = panel.row_pitch;
const StartMenu = @import("StartMenu.zig");
const onRowClick = StartMenu.onRowClick;

pub fn tick(menu: *StartMenu, now_ms: i64) bool {
    @import("menu_windows.zig").refreshIfChanged(menu);
    @import("menu_pointer.zig").syncFocus(menu, now_ms);
    // Before the caret check: this is what promotes `.opening` to `.open`
    // once the slide settles, and the caret only blinks while open.
    menu.applyPresentation(now_ms);
    const field_trace = menu.dispatcher.stepFieldTrace(now_ms, menu.state == .open and
        @import("../effects/laser_scene.zig").fieldTraceEnabled(menu.server));
    if (field_trace.changed) menu.dirty = true;
    const caret = menu.caretState(now_ms);
    // Both terms are edge-triggered on what would actually be drawn: a
    // blink repaints on a phase flip, a glide on a changed offset.
    // Repainting on "is animating" instead would cost a whole panel raster
    // per refresh for identical pixels — and under a pinned test clock,
    // where an in-flight glide never settles, it would repaint forever.
    const caret_quantum = anim.rasterPixelQuantum(menu.wlr_output.scale);
    if (menu.scroll_gliding) {
        const revision = ui.layout.paint_revision;
        menu.scroll_gliding = ui.widgets.scroll_container.stepGlides(&menu.root, now_ms, caret_quantum);
        if (revision != ui.layout.paint_revision) menu.dirty = true;
    }
    {
        const revision = ui.layout.paint_revision;
        menu.bars = ui.widgets.scroll_container.stepBars(&menu.root, now_ms);
        if (revision != ui.layout.paint_revision) menu.dirty = true;
    }
    const caret_moved = if (menu.dispatcher.caret.x.settled(now_ms))
        caret.offset != menu.caret_offset
    else
        @round(caret.offset / caret_quantum) != @round(menu.caret_offset / caret_quantum);
    if (caret.visible != menu.caret_shown or caret_moved) {
        menu.caret_shown = caret.visible;
        menu.caret_offset = caret.offset;
        if (menu.dispatcher.focused) |field| field.markPaintDirty();
        menu.dirty = true;
    }
    if (menu.stepHighlights(now_ms)) menu.dirty = true;
    if (menu.drill != null and @import("menu_view_windows.zig").syncActionHint(&menu.root, menu.dispatcher.focused))
        menu.dirty = true;
    if (menu.dirty) {
        menu.paintContent();
        // Painting publishes the buffer at its natural size.
        // Restore the projected geometry before rendering this frame.
        if (menu.projector.on() or menu.foreground.active) menu.applyPresentation(now_ms);
        // A blink phase flip or caret glide repaints without touching any
        // curve, so `sampleChanged` never sees it.
        anim.observeNoteChanged();
    }
    menu.previews.sync(menu, now_ms);
    _ = menu.slide.sampleChanged(now_ms, anim.quantum_alpha);
    // The blink is a phase timer, not an Anim: it holds the output awake
    // for the whole timeout window and would otherwise report nothing.
    if (caret.animating) anim.observeNoteActive(menu.dispatcher.caret.last_edit_ms, now_ms);
    const animating = !menu.slide.settled(now_ms) or !menu.projector.settled(now_ms) or caret.animating or field_trace.active or menu.scroll_gliding or menu.bars.pending() or
        !menu.sel_pos.settled(now_ms) or !menu.hover_pos.settled(now_ms) or !menu.hover_alpha.settled(now_ms);
    // A frozen test clock must not spin the output; the fixture advances
    // time and schedules the next frame itself. A failed paint stays dirty
    // so a later frame can retry.
    // Reduced motion must not keep an output awake for spatial animation
    // state retained from before a live settings change. The caret still
    // needs its separate blink timeout.
    return menu.dirty or (animating and !anim.clockOverridden() and
        (!anim.reducedMotion() or caret.animating));
}

/// Samples the highlight glides; true when what would be painted (the
/// quantised position or opacity) changed, in which case the results list
/// repaints (only it). Edge-triggered on drawn state rather than on
/// `Anim.sampleChanged`: a jump of a pinned test clock must not repaint an
/// idle list.
pub fn stepHighlights(menu: *StartMenu, now_ms: i64) bool {
    const quantum = anim.rasterPixelQuantum(menu.wlr_output.scale) / row_pitch;
    const next: Highlights = .{
        .sel = quantised(menu.sel_pos, now_ms, quantum),
        .hover = quantised(menu.hover_pos, now_ms, quantum),
        .hover_alpha = quantised(menu.hover_alpha, now_ms, anim.rasterAlphaQuantum()),
    };
    if (std.meta.eql(next, menu.hl)) return false;
    menu.hl = next;
    if (menu.resultsScroll()) |scroll| scroll.markPaintDirty();
    return true;
}

/// In flight, snapped to `quantum`; at rest, the exact endpoint.
pub fn quantised(animation: Anim, now_ms: i64, quantum: f32) f32 {
    const value = animation.value(now_ms);
    return if (animation.settled(now_ms)) value else @round(value / quantum) * quantum;
}

pub fn resultsScroll(menu: *StartMenu) ?*Widget {
    for (menu.root.children) |*kid| {
        if (std.meta.activeTag(kid.kind) == .scroll_container) return kid;
    }
    return null;
}

/// The selection glides only for keyboard navigation (`navigateResults`
/// retargets before rebuilding); any other change of selection or result
/// set jumps, since the rows underneath are different ones.
pub fn syncSelectionGlide(menu: *StartMenu) void {
    const index: f32 = @floatFromInt(menu.model.selected_index);
    if (menu.sel_pos.to != index) menu.sel_pos.cancel(index);
}

pub fn setHoverRow(menu: *StartMenu, row: ?usize) void {
    if (menu.hover_row == row) return;
    menu.hover_row = row;
    const now_ms = anim.nowMs();
    if (row) |index| {
        const pos: f32 = @floatFromInt(index);
        // Appear in place; only glide if the highlight is still visible.
        if (menu.hover_alpha.value(now_ms) <= 0.01) {
            menu.hover_pos.cancel(pos);
        } else {
            menu.hover_pos.retargetTo(now_ms, pos, anim.curveFor(.start_glide));
        }
        menu.hover_alpha.retargetTo(now_ms, 1, anim.curveFor(.start_glide_fade));
    } else {
        menu.hover_alpha.retargetTo(now_ms, 0, anim.curveFor(.start_glide_fade));
    }
    menu.wlr_output.scheduleFrame();
}

pub fn syncHoverRow(menu: *StartMenu) void {
    const row: ?usize = if (menu.dispatcher.hovered) |w| switch (w.kind) {
        .row => |data| if (data.owner == @as(?*anyopaque, menu) and data.on_click == onRowClick) data.id else null,
        else => null,
    } else null;
    menu.setHoverRow(row);
}

/// Scroll-container underlay: the selected and hover fills, drawn at
/// fractional row positions so they can sit between two rows mid-glide.
pub fn paintHighlights(owner: ?*anyopaque, scroll: *const Widget, renderer: *ui.paint.Renderer) void {
    const menu: *StartMenu = @ptrCast(@alignCast(owner orelse return));
    const palette = renderer.palette orelse theme.global;
    if (scroll.children.len == 0) return;
    // The start menu's rows are the results, one each; a note stands in for none.
    // The single-column list's rows are its children, one per entry.
    if (menu.drill != null or scroll.children.len != menu.list.len) return;
    // Fades out as it reaches the selected row, which draws its own fill.
    const apart = std.math.clamp(@abs(menu.hl.hover - menu.hl.sel), 0, 1);
    const hover_alpha = std.math.clamp(menu.hl.hover_alpha, 0, 1) * apart;
    if (hover_alpha > 0) {
        const box = rowBox(scroll, menu.hl.hover);
        renderer.fillRect(box.x, box.y, box.w, box.h, .{
            .color = scaleAlpha(palette.surface_hover, hover_alpha),
            .radius = palette.radius,
            .border_width = 1,
            .border_color = scaleAlpha(palette.border_soft, hover_alpha),
        });
    }
    if (menu.list.len == 0 or menu.card_selection != null) return;
    const box = rowBox(scroll, menu.hl.sel);
    renderer.fillRect(box.x, box.y, box.w, box.h, .{
        .color = palette.start_menu_selected_bg,
        .radius = palette.radius,
        .border_width = 1,
        .border_color = palette.start_menu_selected_border,
    });
    const marker_h = @max(10, box.h - 18);
    renderer.fillRect(box.x + 3, box.y + (box.h - marker_h) / 2, 3, marker_h, .{
        .color = palette.start_menu_selected_marker,
        .radius = 1.5,
    });
}

pub const RowBox = struct { x: f32, y: f32, w: f32, h: f32 };

/// Rect of the (possibly fractional) row `pos`, interpolated between the
/// two neighbouring rows' actual layout so scrolling stays exact.
pub fn rowBox(scroll: *const Widget, pos: f32) RowBox {
    const last: f32 = @floatFromInt(scroll.children.len - 1);
    const clamped = std.math.clamp(pos, 0, last);
    const low: usize = @intFromFloat(@floor(clamped));
    const high = @min(low + 1, scroll.children.len - 1);
    const fraction = clamped - @as(f32, @floatFromInt(low));
    const lower = &scroll.children[low];
    const upper = &scroll.children[high];
    return .{
        .x = lower.computed_x,
        .y = lower.computed_y + (upper.computed_y - lower.computed_y) * fraction,
        .w = lower.computed_width,
        .h = lower.computed_height,
    };
}

pub fn scaleAlpha(color: [4]f32, k: f32) [4]f32 {
    return .{ color[0], color[1], color[2], color[3] * k };
}

/// Blink phase and whether the caret still wants frames. Idle unless a
/// text input actually has focus in a fully open menu: nothing blinks
/// mid-slide (the caret would be repainting the panel against its own
/// open/close animation, which is what `panel_present` exists to avoid),
/// and a menu with no focused field costs no frames at all — which is what
/// makes `caret_blink_timeout` able to stop the pump.
pub fn caretState(menu: *StartMenu, now_ms: i64) CaretState {
    const idle = CaretState{ .visible = menu.caret_shown, .offset = menu.caret_offset, .animating = false };
    if (menu.state != .open) return idle;
    const focused = menu.dispatcher.focused orelse return idle;
    if (std.meta.activeTag(focused.kind) != .text_input) return idle;
    return .{
        .visible = menu.dispatcher.caret.visible(now_ms),
        .offset = menu.dispatcher.caret.offset(now_ms),
        .animating = menu.dispatcher.caret.animating(now_ms),
    };
}

pub const CaretState = struct { visible: bool, offset: f32, animating: bool };
