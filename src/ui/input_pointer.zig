//! Dispatcher pointer handling: motion and hover, presses (including into text), releases and the wheel.

const std = @import("std");
const anim = @import("anim.zig");
const layout = @import("layout.zig");
const Widget = layout.Widget;
const button_widget = @import("widgets/button.zig");
const checkbox_widget = @import("widgets/checkbox.zig");
const scroll_widget = @import("widgets/scroll_container.zig");
const text_input_widget = @import("widgets/text_input.zig");
const toggle_widget = @import("widgets/toggle.zig");
const slider_widget = @import("widgets/slider.zig");
const select_widget = @import("widgets/select.zig");
const segmented_widget = @import("widgets/segmented.zig");
const swatch_widget = @import("widgets/swatch.zig");
const stepper_widget = @import("widgets/stepper.zig");
const arrangement_widget = @import("widgets/arrangement.zig");
const input_mod = @import("input.zig");
const Dispatcher = input_mod.Dispatcher;
const hitTest = input_mod.hitTest;
const hitTestWithScrollAncestor = input_mod.hitTestWithScrollAncestor;
const openSelect = input_mod.openSelect;
const dragCoord = input_mod.dragCoord;
const findInteractive = input_mod.findInteractive;
const isInteractiveButtonOrRow = input_mod.isInteractiveButtonOrRow;
const setButtonOrRowState = input_mod.setButtonOrRowState;
const fireRowClick = input_mod.fireRowClick;
const text_selection = @import("text_selection.zig");
const composition = @import("composition.zig");
const setThumbHover = input_mod.setThumbHover;
const findScrollContainer = input_mod.findScrollContainer;

fn ownsGeometry(self: *const Dispatcher, widget: *const Widget) bool {
    const metrics = self.caret.field orelse return false;
    return metrics.owner == @as(*const anyopaque, widget);
}

pub fn pointerMotion(self: *Dispatcher, root: *Widget, x: f32, y: f32) void {
    self.bindTree(root);
    _ = input_mod.updateInteractiveProximity(root, x, y, .{
        .x = root.computed_x,
        .y = root.computed_y,
        .w = root.computed_width,
        .h = root.computed_height,
    });
    if (self.text_drag) |field| {
        _ = self.text_clicks.dragMotion(x, y, text_selection.multi_click_slop);
        // Sweeping a selection: the pointer may be well outside the field
        // by now, and `offsetAtX` clamps to the ends, so no hit test.
        if (!ownsGeometry(self, field)) return;
        const value = field.kind.text_input.value;
        if (self.caret.offsetAt(value, x)) |offset| {
            const before = field.kind.text_input;
            text_input_widget.setCursor(field, offset, true);
            const after = field.kind.text_input;
            if (before.cursor_pos != after.cursor_pos or before.selection_anchor != after.selection_anchor)
                field.markDirty();
        }
        return;
    }
    if (self.slider_drag) |slider| {
        slider_widget.dragTo(slider, x);
        return;
    }
    if (self.arrangement_drag) |arrangement| {
        arrangement_widget.dragTo(arrangement, x, y);
        return;
    }
    if (self.scroll_drag) |scroll| {
        scroll_widget.dragTo(scroll, dragCoord(scroll, x, y));
        return;
    }

    if (openSelect(root)) |w| {
        if (select_widget.optionAt(w, x, y)) |index| select_widget.highlight(w, index);
    }
    const result = hitTestWithScrollAncestor(root, x, y);
    const target = findInteractive(result.widget);
    const change = self.surface.pointerMotion(input_mod.interactionHit(root, target, x, y));
    if (change.hover_changed or self.hovered != target) self.setHovered(target);
    if (target) |w| {
        if (w.kind == .segmented) segmented_widget.setHover(w, x);
    }

    // Safer than `.?` on `scroll_ancestor`: over_thumb is only true when
    // that pointer is non-null, but a hit-test race must not crash.
    if (result.scroll_ancestor) |scroll| {
        const over_thumb = scroll_widget.hitTestThumb(scroll, x, y);
        if (self.thumb_hover) |prev| {
            if (!over_thumb or prev != scroll) setThumbHover(prev, false);
        }
        if (over_thumb) {
            setThumbHover(scroll, true);
            self.thumb_hover = scroll;
        } else {
            self.thumb_hover = null;
        }
    } else {
        if (self.thumb_hover) |prev| setThumbHover(prev, false);
        self.thumb_hover = null;
    }
}

pub fn pointerButtonDown(self: *Dispatcher, root: *Widget, x: f32, y: f32) void {
    pointerButtonDownWithMods(self, root, x, y, .{});
}

pub fn pointerButtonDownWithMods(self: *Dispatcher, root: *Widget, x: f32, y: f32, mods: input_mod.Mods) void {
    self.bindTree(root);
    if (openSelect(root)) |w| {
        if (!w.contains(x, y) and select_widget.optionAt(w, x, y) == null) {
            self.text_clicks.reset();
            select_widget.close(w);
            self.pressed = null;
            return;
        }
    }
    const result = hitTestWithScrollAncestor(root, x, y);

    if (result.scroll_ancestor) |scroll| {
        switch (scroll_widget.pressBar(scroll, x, y)) {
            .grabbed => {
                self.text_clicks.reset();
                self.scroll_drag = scroll;
                return;
            },
            .paged => {
                self.text_clicks.reset();
                return;
            },
            .none => {},
        }
    }

    const target = findInteractive(result.widget);
    if (target == null or target.?.kind != .text_input) self.text_clicks.reset();
    if (target) |w| {
        if (w.kind == .segmented) {
            const data = w.kind.segmented;
            if (data.disabled_options.len > 0 and (!data.hasChoice() or !data.optionEnabled(segmented_widget.indexAt(w, x) orelse return))) {
                self.pressed = null;
                return;
            }
        }
        if (std.meta.activeTag(w.kind) == .slider) {
            if (w.kind.slider.disabled) return;
            self.setFocused(w);
            self.slider_drag = w;
            slider_widget.beginDrag(w, x);
            return;
        }
        if (std.meta.activeTag(w.kind) == .arrangement) {
            self.setFocused(null);
            arrangement_widget.beginDrag(w, x, y);
            if (w.kind.arrangement.drag != null) self.arrangement_drag = w;
            return;
        }
    }

    self.pressed = target;
    const widget = target orelse {
        self.setFocused(null);
        return;
    };
    switch (widget.kind) {
        .button, .row => {
            setButtonOrRowState(widget, .press);
            if (widget.kind == .row and widget.kind.row.radio and widget.kind.row.state != .disabled) self.setFocused(widget);
        },
        .checkbox => if (!widget.kind.checkbox.disabled) {
            self.setFocused(widget);
        },
        .select => if (!widget.kind.select.disabled) {
            self.setFocused(widget);
        },
        .text_input => {
            self.setFocused(widget);
            pressInTextWithMods(self, widget, x, y, mods);
        },
        .secret_input => {
            self.setFocused(widget);
            widget.kind.secret_input.input.cursor = widget.kind.secret_input.input.len;
            widget.markDirty();
        },
        else => if (self.focused) |focused| {
            if (focused != widget) self.setFocused(null);
        },
    }
}

/// Places the caret, or selects a word or the whole value on a double or
/// triple click, and arms a drag-select. A press ends a composition: the caret
/// goes where the composed text was hit, and nothing is dragged, because the
/// text moves under the pointer as the composition goes.
pub fn pressInText(self: *Dispatcher, widget: *Widget, x: f32, y: f32) void {
    pressInTextWithMods(self, widget, x, y, .{});
}

fn pressInTextWithMods(self: *Dispatcher, widget: *Widget, x: f32, y: f32, mods: input_mod.Mods) void {
    const now = anim.nowMs();
    const count = self.text_clicks.press(now, x, y, mods.shift, text_selection.multi_click_ms, text_selection.multi_click_slop);
    self.caret.noteJump(now);

    const value = widget.kind.text_input.value;
    // Without a paint there is no geometry to hit test against; putting
    // the caret at the end is what clicking an unpainted field should do
    // anyway, and the next frame fills the metrics in.
    const valid_geometry = ownsGeometry(self, widget);
    var buffer: [composition.field_limit]u8 = undefined;
    const composed = if (valid_geometry) widget.kind.text_input.composed(&self.preedit, &buffer) else null;
    const shown = if (composed) |view| view.text else value;
    var offset = if (valid_geometry) self.caret.offsetAt(shown, x) orelse shown.len else shown.len;
    const mode = widget.kind.text_input.selection_mode;
    var hit = if (valid_geometry and mode == .filename and count == 2) self.caret.characterAt(shown, x) orelse offset else offset;
    if (composed) |view| {
        offset = view.valueOffset(offset);
        hit = view.valueOffset(hit);
    }
    const interrupted = self.preedit.interrupt();
    if (interrupted) widget.markPaintDirty();
    const decision = text_selection.decide(value, mode, count, offset, hit, mods.shift);
    text_input_widget.applySelection(widget, decision);
    self.text_drag = if (decision.startsDrag() and !interrupted) widget else null;
}

pub fn pointerButtonUp(self: *Dispatcher, root: *Widget, x: f32, y: f32) void {
    self.bindTree(root);
    self.text_drag = null;
    if (self.slider_drag) |slider| {
        slider_widget.endDrag(slider);
        self.slider_drag = null;
        // Hover wasn't followed during the drag: the pointer may have been
        // released well off the slider.
        self.pointerMotion(root, x, y);
        return;
    }
    if (self.arrangement_drag) |arrangement| {
        arrangement_widget.endDrag(arrangement);
        self.arrangement_drag = null;
        return;
    }
    if (self.scroll_drag) |scroll| {
        scroll_widget.endDrag(scroll);
        self.scroll_drag = null;
        return;
    }

    const pressed = self.pressed orelse return;
    self.pressed = null;
    if (pressed.kind == .select) {
        if (pressed.kind.select.open) {
            if (select_widget.optionAt(pressed, x, y)) |index| {
                select_widget.commit(pressed, index);
            } else if (pressed.contains(x, y)) select_widget.close(pressed);
        } else if (pressed.contains(x, y)) select_widget.open(pressed);
        return;
    }
    const raw_target = hitTest(root, x, y);
    const released_over = findInteractive(raw_target);

    if (isInteractiveButtonOrRow(pressed)) setButtonOrRowState(pressed, if (self.hovered == pressed) .hover else .idle);
    if (released_over) |target| {
        if (target == pressed) {
            switch (pressed.kind) {
                .button => button_widget.press(pressed),
                .row => fireRowClick(pressed),
                .checkbox => checkbox_widget.toggle(pressed),
                .toggle => toggle_widget.toggle(pressed),
                .swatch => swatch_widget.select(pressed),
                .segmented => segmented_widget.selectAt(pressed, x),
                .stepper => stepper_widget.clickAt(pressed, x),
                else => {},
            }
        }
    }
}

/// `glide_now_ms` is set for detented wheel notches, which glide there
/// (`scroll_container.glideBy`); touchpad and other continuous motion is
/// already smooth and moves 1:1. Returns whether a glide started, which
/// the host must then drive with `scroll_container.stepGlides`.
pub fn scrollWheel(self: *Dispatcher, root: *Widget, x: f32, y: f32, delta_px: f32, glide_now_ms: ?i64) bool {
    self.bindTree(root);
    if (openSelect(root)) |w| {
        select_widget.scroll(w, delta_px);
        return false;
    }
    if (!root.contains(x, y)) return false;
    const result = hitTestWithScrollAncestor(root, x, y);
    var scroll = result.scroll_ancestor orelse findScrollContainer(root) orelse return false;
    while (scroll.kind.scroll_container.chain_at_edge and !scroll_widget.canScroll(scroll, delta_px)) {
        var parent = scroll.parent;
        while (parent != null and parent.?.kind != .scroll_container) parent = parent.?.parent;
        scroll = parent orelse return false;
    }
    if (glide_now_ms) |now_ms| return scroll_widget.glideBy(scroll, delta_px, now_ms);
    scroll_widget.scrollBy(scroll, delta_px);
    return false;
}

/// The pointer is over an editable text field, or sweeping a selection
/// in one: the shell shows the text cursor there.
pub fn overText(self: *const Dispatcher) bool {
    if (self.text_drag != null) return true;
    const w = self.hovered orelse return false;
    return w.kind == .text_input;
}

fn containsDescendant(ancestor: *Widget, target: ?*Widget) bool {
    var current = if (target) |w| w.parent else null;
    while (current) |w| : (current = w.parent) {
        if (w == ancestor) return true;
    }
    return false;
}

fn syncAncestorHover(target: ?*Widget, other: ?*Widget, hovered: bool) void {
    var current = if (target) |w| w.parent else null;
    while (current) |w| : (current = w.parent) {
        if (w.kind != .row or !w.kind.row.hover_with_children) continue;
        if (containsDescendant(w, other)) continue;
        if (w.kind.row.child_hovered == hovered) continue;
        w.kind.row.child_hovered = hovered;
        w.markPaintDirty();
    }
}

pub fn setHovered(self: *Dispatcher, next: ?*Widget) void {
    if (self.hovered == next) return;
    syncAncestorHover(self.hovered, next, false);
    syncAncestorHover(next, self.hovered, true);
    if (self.hovered) |prev| {
        if (prev.kind == .select) prev.markPaintDirty();
        if (prev.kind == .segmented) segmented_widget.setHover(prev, null);
        if (prev.kind == .slider) slider_widget.setHovered(prev, false);
        if (isInteractiveButtonOrRow(prev) and prev != self.pressed) setButtonOrRowState(prev, .idle);
    }
    self.hovered = next;
    if (next) |w| {
        if (w.kind == .select) w.markPaintDirty();
        if (w.kind == .slider and !w.kind.slider.disabled) slider_widget.setHovered(w, true);
        if (isInteractiveButtonOrRow(w) and w != self.pressed) setButtonOrRowState(w, .hover);
    }
}
