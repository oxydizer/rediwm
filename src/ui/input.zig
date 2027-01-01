// Widget-tree hit-testing and pointer/keyboard dispatch. This does not touch
// wlroots at all — `scene_data.hitTest` (used by Input.zig for the existing
// chrome/taskbar/toplevel scene graph) is a separate concern; a shell
// surface built on this engine plugs into that existing pointer/keyboard
// event path by forwarding surface-local coordinates into `pointerMotion`
// etc. below, and xkb keysyms into `keyEvent`.
const std = @import("std");
const Allocator = std.mem.Allocator;

const anim = @import("anim.zig");
const text_mod = @import("text.zig");
const layout = @import("layout.zig");
const Widget = layout.Widget;

const button_widget = @import("widgets/button.zig");
const interaction_surface = @import("interaction_surface.zig");
const theme = @import("theme.zig");
const checkbox_widget = @import("widgets/checkbox.zig");
const scroll_widget = @import("widgets/scroll_container.zig");
const scrollbar = @import("widgets/scrollbar.zig");
const text_input_widget = @import("widgets/text_input.zig");
const toggle_widget = @import("widgets/toggle.zig");
const slider_widget = @import("widgets/slider.zig");
const select_widget = @import("widgets/select.zig");
const segmented_widget = @import("widgets/segmented.zig");
const swatch_widget = @import("widgets/swatch.zig");
const stepper_widget = @import("widgets/stepper.zig");
const arrangement_widget = @import("widgets/arrangement.zig");
const input_pointer = @import("input_pointer.zig");
const input_keys = @import("input_keys.zig");

/// Walks the tree in reverse paint order (topmost/last-drawn first) and
/// returns the deepest widget whose computed rect contains `(x, y)`.
pub fn hitTest(root: *Widget, x: f32, y: f32) ?*Widget {
    return hitTestWithScrollAncestor(root, x, y).widget;
}

/// Logical-pixel rectangle used to constrain proximity sampling.
pub const ProximityRect = button_widget.Rect;

fn widgetRect(widget: *const Widget) ProximityRect {
    return .{
        .x = widget.computed_x,
        .y = widget.computed_y,
        .w = widget.computed_width,
        .h = widget.computed_height,
    };
}

/// Updates proximity samples for every interactive surface in the
/// retained tree, not merely the hit-tested one. `viewport` is the host
/// panel's visible content rectangle; scroll containers add their paint clip
/// as recursion descends. Returns true only when a stored sample changes.
pub fn updateInteractiveProximity(
    root: *Widget,
    x: f32,
    y: f32,
    viewport: ProximityRect,
) bool {
    var changed = false;
    // Samples only feed the glow painter: without a visible glow, moving
    // the pointer must not dirty (and repaint) every widget in reach.
    if (!button_widget.proximityGlowVisible(theme.global)) {
        clearInteractiveProximityChanged(root, &changed);
        return changed;
    }
    const root_clip = button_widget.intersectRect(viewport, widgetRect(root));
    sampleInteractiveProximity(root, x, y, root_clip, root_clip, &changed);
    return changed;
}

/// Retain the old entry point for callers that still use the button-only name.
pub fn updateButtonProximity(
    root: *Widget,
    x: f32,
    y: f32,
    viewport: ProximityRect,
) bool {
    return updateInteractiveProximity(root, x, y, viewport);
}

const ProximityTarget = struct {
    rect: button_widget.Rect,
    clip: button_widget.Rect,
};

fn proximityTarget(
    widget: *Widget,
    x: f32,
    y: f32,
    clip: button_widget.Rect,
    overlay_clip: button_widget.Rect,
) ?ProximityTarget {
    const bounds = widgetRect(widget);
    var rect = bounds;
    var target_clip = clip;

    switch (widget.kind) {
        .button => |data| {
            if (data.state == .disabled) return null;
        },
        .row => |data| {
            if (data.state == .disabled) return null;
        },
        .checkbox => |data| {
            if (data.disabled) return null;
        },
        .toggle => |data| {
            if (data.disabled) return null;
        },
        .select => |data| {
            if (data.disabled) return null;
        },
        .slider => |data| {
            if (data.disabled) return null;
        },
        .scroll_container => |data| {
            // Keep sampling the groove geometry even when its current relief is
            // flat; the painter decides whether that groove is visible.
            const geometry = scroll_widget.geometry(widget) orelse return null;
            const look = scrollbar.look(
                geometry,
                data.bar,
                theme.global.scrollbar_width,
                theme.global,
            );
            rect = .{
                .x = look.track.x,
                .y = look.track.y,
                .w = look.track.w,
                .h = look.track.h,
            };
        },
        .segmented => |data| {
            if (!data.hasChoice()) return null;
            if (data.disabled_options.len > 0 and widget.contains(x, y) and !data.optionEnabled(segmented_widget.indexAt(widget, x) orelse return null)) return null;
        },
        .text_input, .secret_input, .swatch,
        .stepper, .arrangement => {},
        else => return null,
    }

    // Dropdowns paint outside their normal tree position. Compare the
    // control and popup samples, using the root overlay clip for the popup.
    if (widget.kind == .select and widget.kind.select.open) {
        const popup = select_widget.popupBounds(widget);
        const popup_rect: button_widget.Rect = .{
            .x = popup.x,
            .y = popup.y,
            .w = popup.w,
            .h = popup.h,
        };
        const popup_clip = button_widget.intersectRect(overlay_clip, popup_rect);
        const popup_sample = interaction_surface.sampleButtonProximity(
            popup_rect, x, y, popup_clip, theme.global.border_glow_reach,
        );
        const control_sample = interaction_surface.sampleButtonProximity(
            bounds, x, y, clip, theme.global.border_glow_reach,
        );
        if (popup_sample.distance < control_sample.distance) {
            rect = popup_rect;
            target_clip = popup_clip;
        }
    }

    // A checkbox's interactive surface is its square, not the label row.
    if (widget.kind == .checkbox) {
        const side = checkbox_widget.box_size;
        rect = .{
            .x = bounds.x,
            .y = bounds.y + (bounds.h - side) / 2,
            .w = side,
            .h = side,
        };
    }

    return .{ .rect = rect, .clip = target_clip };
}

fn sameProximity(first: layout.ProximityData, second: layout.ProximityData) bool {
    return first.distance == second.distance and first.x == second.x and first.y == second.y and
        first.rect.x == second.rect.x and first.rect.y == second.rect.y and
        first.rect.w == second.rect.w and first.rect.h == second.rect.h;
}

fn clearWidgetProximity(widget: *Widget) bool {
    var dirty = false;

    if (widget.kind == .button) {
        const data = &widget.kind.button;
        if (data.proximity_distance != std.math.inf(f32) or
            data.proximity_x != 0 or data.proximity_y != 0)
        {
            data.proximity_distance = std.math.inf(f32);
            data.proximity_x = 0;
            data.proximity_y = 0;
            dirty = true;
        }
    }

    if (!sameProximity(widget.proximity, .{})) {
        widget.proximity = .{};
        dirty = true;
    }

    if (dirty) widget.markPaintDirty();
    return dirty;
}

fn sampleInteractiveProximity(
    widget: *Widget,
    x: f32,
    y: f32,
    clip: button_widget.Rect,
    overlay_clip: button_widget.Rect,
    changed: *bool,
) void {
    if (proximityTarget(widget, x, y, clip, overlay_clip)) |target| {
        const sample = interaction_surface.sampleButtonProximity(
            target.rect,
            x,
            y,
            target.clip,
            theme.global.border_glow_reach,
        );

        if (widget.kind == .button) {
            const data = &widget.kind.button;
            if (data.proximity_distance != sample.distance or
                data.proximity_x != sample.x or data.proximity_y != sample.y)
            {
                data.proximity_distance = sample.distance;
                data.proximity_x = sample.x;
                data.proximity_y = sample.y;
                widget.markPaintDirty();
                changed.* = true;
            }
        } else {
            var next: layout.ProximityData = .{};
            if (sample.distance < std.math.inf(f32)) {
                next = .{
                    .rect = .{
                        .x = target.rect.x,
                        .y = target.rect.y,
                        .w = target.rect.w,
                        .h = target.rect.h,
                    },
                    .distance = sample.distance,
                    .x = sample.x,
                    .y = sample.y,
                };
            }
            if (!sameProximity(widget.proximity, next)) {
                widget.proximity = next;
                widget.markPaintDirty();
                changed.* = true;
            }
        }
    } else if (clearWidgetProximity(widget)) {
        changed.* = true;
    }

    // paintScrollContainer clips all descendants to its own full rectangle.
    const child_clip = if (widget.kind == .scroll_container)
        button_widget.intersectRect(clip, widgetRect(widget))
    else
        clip;

    for (widget.children) |*child| {
        sampleInteractiveProximity(child, x, y, child_clip, overlay_clip, changed);
    }
}

/// Clears retained proximity state when the host surface loses the pointer.
pub fn clearInteractiveProximity(root: *Widget) void {
    clearInteractiveProximityTree(root);
}

fn clearInteractiveProximityTree(widget: *Widget) void {
    var changed = false;
    clearInteractiveProximityChanged(widget, &changed);
}

fn clearInteractiveProximityChanged(widget: *Widget, changed: *bool) void {
    if (clearWidgetProximity(widget)) changed.* = true;
    for (widget.children) |*child| clearInteractiveProximityChanged(child, changed);
}

pub const HitResult = struct {
    widget: ?*Widget,
    /// The nearest enclosing `.scroll_container`, if any — its scrollbar is
    /// painted as an overlay rather than a tree node, so thumb/wheel
    /// interaction needs this in addition to the plain hit target. Wheel
    /// events over a non-scrolling sibling (search box, footer) fall back
    /// to the panel's scroll container instead of being dropped.
    scroll_ancestor: ?*Widget,
};

pub fn hitTestWithScrollAncestor(root: *Widget, x: f32, y: f32) HitResult {
    if (openSelect(root)) |w| {
        const bounds = select_widget.popupBounds(w);
        if (x >= bounds.x and x < bounds.x + bounds.w and y >= bounds.y and y < bounds.y + bounds.h)
            return .{ .widget = w, .scroll_ancestor = null };
    }
    return hitTestInner(root, x, y, null);
}

pub fn openSelect(root: *Widget) ?*Widget {
    if (root.kind == .select and root.kind.select.open) return root;
    for (root.children) |*child| if (openSelect(child)) |found| return found;
    return null;
}

pub fn hitTestInner(root: *Widget, x: f32, y: f32, scroll_ancestor: ?*Widget) HitResult {
    if (!root.contains(x, y)) return .{ .widget = null, .scroll_ancestor = null };
    const next_ancestor = if (std.meta.activeTag(root.kind) == .scroll_container) root else scroll_ancestor;

    var i = root.children.len;
    while (i > 0) {
        i -= 1;
        const result = hitTestInner(&root.children[i], x, y, next_ancestor);
        if (result.widget != null) return result;
    }
    return .{ .widget = root, .scroll_ancestor = next_ancestor };
}

pub fn dragCoord(scroll: *const Widget, x: f32, y: f32) f32 {
    return if (scroll.direction == .row) x else y;
}

pub fn findInteractive(start: ?*Widget) ?*Widget {
    var cur = start;
    while (cur) |w| {
        switch (w.kind) {
            .button, .row, .toggle, .slider, .select, .segmented, .swatch, .stepper, .text_input, .secret_input, .arrangement => return w,
            .checkbox => if (!w.kind.checkbox.disabled) return w,
            .scroll_container => return null,
            else => cur = w.parent,
        }
    }
    return start;
}

/// Adapts the tree's point-query result to the shared interaction surface.
/// The widget pointer remains host-owned; only its integer identity and
/// visible geometry cross the surface boundary.
pub fn interactionHit(
    root: *Widget,
    target: ?*Widget,
    x: f32,
    y: f32,
) ?interaction_surface.Hit {
    const widget = target orelse return null;

    const role: interaction_surface.Role = switch (widget.kind) {
        .button => .button,
        .row, .checkbox, .text_input, .secret_input, .toggle, .slider,
        .segmented, .select, .swatch, .stepper, .arrangement => .interactive,
        else => .passive,
    };

    const enabled = switch (widget.kind) {
        .button => |data| data.state != .disabled,
        .row => |data| data.state != .disabled,
        .checkbox => |data| !data.disabled,
        .toggle => |data| !data.disabled,
        .select => |data| !data.disabled,
        .slider => |data| !data.disabled,
        .segmented => |data| data.disabled_options.len == 0 or (data.hasChoice() and data.optionEnabled(segmented_widget.indexAt(widget, x) orelse return null)),
        else => true,
    };

    var rect = widgetRect(widget);
    var clip = widgetRect(root);

    // Select popups are overlays. Their hit geometry is independent
    // of the select control's normal ancestor clipping.
    if (widget.kind == .select and widget.kind.select.open) {
        const popup = select_widget.popupBounds(widget);
        if (x >= popup.x and x < popup.x + popup.w and
            y >= popup.y and y < popup.y + popup.h)
        {
            rect = .{
                .x = popup.x,
                .y = popup.y,
                .w = popup.w,
                .h = popup.h,
            };
            clip = rect;
        } else {
            // Outside the popup, use only the select control itself.
            rect = widgetRect(widget);
            var ancestor = widget.parent;
            while (ancestor) |parent| {
                clip = button_widget.intersectRect(clip, widgetRect(parent));
                if (parent == root) break;
                ancestor = parent.parent;
            }
        }
    } else {
        var ancestor = widget.parent;
        while (ancestor) |parent| {
            clip = button_widget.intersectRect(clip, widgetRect(parent));
            if (parent == root) break;
            ancestor = parent.parent;
        }
    }

    return .{
        .id = @intCast(@intFromPtr(widget)),
        .rect = rect,
        .clip = clip,
        .role = role,
        .enabled = enabled,
    };
}

/// The corner radius an interactive control is drawn with, logical px, at
/// height `h`; null for anything else. Proximity glow and the laser's
/// widget projection follow the same corners.
pub fn controlRadius(widget: *const Widget, palette: theme.Theme, h: f32) ?f32 {
    const field_widget = @import("widgets/field.zig");
    return switch (widget.kind) {
        .button => |data| data.radius orelse palette.radius,
        .row => |data| if (data.background) |style| style.radius else palette.radius,
        .checkbox => palette.checkbox_radius,
        .text_input => |data| field_widget.metrics(data.field.size, palette).radius,
        .secret_input => |data| field_widget.metrics(data.field.size, palette).radius,
        .toggle => |data| if (data.style == .settings) palette.toggle_radius else h / 2,
        .slider => h / 2,
        .select, .segmented, .stepper, .arrangement => palette.radius,
        .swatch => palette.swatch_radius,
        else => null,
    };
}

/// What a laser projection lights: the control under the pointer as the
/// interaction surface sees it, by value. `id` only tells targets apart; it
/// is never dereferenced.
pub const ProjectionTarget = struct {
    id: u64,
    /// Visible bounds in the tree's coordinates, cut to its scroll and
    /// ancestor clips.
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    radius: f32,
};

/// The eligible control at (`x`, `y`): the nearest interactive ancestor of
/// the deepest hit (a label inside a button gives the button), enabled and
/// at least partly visible. Null over empty space, passive or disabled
/// widgets, or a control scrolled out of view.
pub fn projectionTarget(root: *Widget, x: f32, y: f32, palette: theme.Theme) ?ProjectionTarget {
    const hit_widget = hitTestWithScrollAncestor(root, x, y).widget orelse return null;
    const widget = findInteractive(hit_widget) orelse return null;
    const hit = interactionHit(root, widget, x, y) orelse return null;
    if (hit.role == .passive or !hit.enabled) return null;
    const visible = button_widget.intersectRect(hit.rect, hit.clip);
    if (visible.w <= 0 or visible.h <= 0) return null;
    // An open dropdown lights its list; a control keeps its own corners.
    const radius = if (widget.kind == .select and widget.kind.select.open and hit.rect.h != widget.computed_height)
        palette.radius
    else
        controlRadius(widget, palette, hit.rect.h) orelse palette.radius;
    return .{ .id = hit.id, .x = visible.x, .y = visible.y, .w = visible.w, .h = visible.h, .radius = @min(radius, @min(visible.w, visible.h) / 2) };
}

pub fn isInteractiveButtonOrRow(widget: *const Widget) bool {
    return switch (widget.kind) {
        .button => |data| data.state != .disabled,
        .row => |data| data.state != .disabled,
        else => false,
    };
}

pub fn setButtonOrRowState(widget: *Widget, state: layout.ButtonState) void {
    switch (widget.kind) {
        .button => |data| {
            if (data.state != .disabled) button_widget.setState(widget, state);
        },
        .row => |*data| {
            if (data.state != .disabled and data.state != state) {
                data.state = state;
                widget.markDirty();
            }
        },
        else => {},
    }
}

pub fn fireRowClick(widget: *Widget) void {
    switch (widget.kind) {
        .row => |data| {
            if (data.state != .disabled) {
                if (data.on_click) |on_click| {
                    on_click(data.owner, data.id);
                }
            }
        },
        else => {},
    }
}

const input_caret = @import("input_caret.zig");
pub const CaretConfig = input_caret.CaretConfig;
pub const multi_click_ms = input_caret.multi_click_ms;
pub const multi_click_slop = input_caret.multi_click_slop;
pub const caret_snap_distance = input_caret.caret_snap_distance;
pub const Caret = input_caret.Caret;
pub const Preedit = input_caret.Preedit;

/// Process-wide, like `theme.global`, and for the same reason: widgets read
/// it at paint time, so there is nothing to thread through the tree.
pub var caret_config: CaretConfig = .{};

const TypeSelect = struct {
    buffer: [64]u8 = @splat(0),
    len: usize = 0,
    last_ms: i64 = 0,
};

pub const Dispatcher = struct {
    surface: interaction_surface.Surface = .{},
    hovered: ?*Widget = null,
    pressed: ?*Widget = null,
    focused: ?*Widget = null,
    scroll_drag: ?*Widget = null,
    thumb_hover: ?*Widget = null,
    slider_drag: ?*Widget = null,
    arrangement_drag: ?*Widget = null,
    /// Root last bound to this dispatcher. Pointers above are into that
    /// tree; a different root (control center closed and reopened) means
    /// they dangle, and must be dropped without being dereferenced.
    tree: ?*Widget = null,
    /// Survives `reset`/`bindTree`: it holds no pointers, and the start menu
    /// rebuilds its tree (and so resets its dispatcher) on every keystroke,
    /// which is precisely when a caret must *not* forget where it was.
    caret: Caret = .{},
    /// Survives `reset`/`bindTree` like the caret; the input relay clears it.
    preedit: Preedit = .{},
    field_trace_phase: ?f32 = null,
    field_trace_strength: f32 = 0,
    /// Dropdown type-ahead survives page rebuilds without retaining tree data.
    type_select: TypeSelect = .{},
    /// Text input the pointer is currently sweeping a selection across.
    text_drag: ?*Widget = null,
    /// Click history belongs to the currently focused field in this tree.
    text_clicks: @import("text_selection.zig").ClickRun = .{},

    /// Drop every pointer into a widget tree. Safe after that tree has
    /// been freed — unlike `pointerMotion`, this does not dereference.
    pub fn reset(self: *Dispatcher) void {
        self.caret.field = null;
        self.* = .{ .caret = self.caret, .preedit = self.preedit, .type_select = self.type_select };
    }

    pub fn bindTree(self: *Dispatcher, root: *Widget) void {
        if (self.tree == root) return;
        if (self.tree != null) self.caret.field = null;
        self.* = .{ .tree = root, .caret = self.caret, .preedit = self.preedit, .type_select = self.type_select };
    }

    /// The pointer is over something else now, so no scrollbar thumb of `root`
    /// is hovered. Rows keep their last state until the next motion. A no-op
    /// while the dispatcher belongs to another tree: those pointers are not
    /// `root`'s to clear.
    pub fn pointerLeave(self: *Dispatcher, root: *Widget) void {
        if (self.tree != root) return;
        self.text_clicks.reset();
        self.text_drag = null;
        _ = self.surface.pointerLeave();
        clearInteractiveProximity(root);
        if (self.thumb_hover) |prev| setThumbHover(prev, false);
        self.thumb_hover = null;
        // A slider is only lit while the pointer is over it; forgetting it as
        // hovered lets the pointer coming back light it again.
        if (self.hovered) |prev| switch (prev.kind) {
            .slider => {
                slider_widget.setHovered(prev, false);
                self.hovered = null;
            },
            .segmented => self.setHovered(null),
            else => {},
        };
    }

    /// Shows an input method's composition in the focused field. True when
    /// that changed what is drawn; the host then repaints. Composing ends a
    /// selection drag, as a press ends a composition: never both at once.
    pub fn setPreedit(self: *Dispatcher, text: []const u8, cursor: i32) bool {
        if (!self.preedit.set(text, cursor)) return false;
        if (self.preedit.len > 0) self.text_drag = null;
        self.caret.noteEdit(anim.nowMs());
        if (self.focused) |field| field.markPaintDirty();
        return true;
    }

    /// Focus moves are jumps: the caret reappears somewhere unrelated, and a
    /// glide across that gap reads as lag.
    pub fn focus(self: *Dispatcher, root: *Widget, next: ?*Widget) void {
        self.bindTree(root);
        self.setFocused(next);
    }

    pub fn focusNext(self: *Dispatcher, root: *Widget, reverse: bool) bool {
        self.bindTree(root);
        const count = focusableCount(root);
        if (count == 0) return false;
        const current_index = focusableIndex(root, self.focused, 0) orelse if (reverse) count else count - 1;
        const next_index = if (reverse)
            if (current_index == 0) count - 1 else current_index - 1
        else
            (current_index + 1) % count;
        const next = focusableAt(root, next_index, 0).?;
        self.setFocused(next);
        var parent = next.parent;
        while (parent) |ancestor| : (parent = ancestor.parent) {
            if (ancestor.kind == .scroll_container) scroll_widget.ensureVisibleChild(ancestor, next);
        }
        return true;
    }

    pub fn setFocused(self: *Dispatcher, next: ?*Widget) void {
        if (self.focused == next) return;
        self.text_clicks.reset();
        self.text_drag = null;
        if (self.focused) |old| {
            if (old.kind == .select) select_widget.close(old);
            old.markPaintDirty();
        }
        self.focused = next;
        self.field_trace_phase = null;
        self.field_trace_strength = 0;
        if (next) |w| w.markPaintDirty();
        self.caret.noteJump(anim.nowMs());
    }

    /// Advance only the keyboard-focused field. The host verifies that this
    /// dispatcher still owns keyboard focus before permitting a loop.
    pub const FieldTraceStep = struct { changed: bool = false, active: bool = false };

    pub fn stepFieldTrace(self: *Dispatcher, now_ms: i64, allowed: bool) FieldTraceStep {
        return self.stepFieldTraceStrength(now_ms, allowed, 1);
    }

    /// Shell hosts supply an idle-fade sample. A hidden first frame must
    /// still request the next frame while the host's fade clock is running.
    pub fn stepFieldTraceStrength(self: *Dispatcher, now_ms: i64, allowed: bool, strength: f32) FieldTraceStep {
        const field = self.focused orelse return .{};
        if (field.kind != .text_input and field.kind != .secret_input) return .{};
        const visible_strength = if (allowed) std.math.clamp(strength, 0, 1.4) else 0;
        const next: ?f32 = if (visible_strength > 0) anim.outlinePhase(now_ms) else null;
        const changed = self.field_trace_phase != next or self.field_trace_strength != visible_strength;
        if (changed) {
            self.field_trace_phase = next;
            self.field_trace_strength = visible_strength;
            field.markPaintDirty();
            anim.observeNoteChanged();
        }
        return .{ .changed = changed, .active = allowed };
    }

    pub const pointerMotion = input_pointer.pointerMotion;
    pub const pointerButtonDown = input_pointer.pointerButtonDown;
    pub const pointerButtonDownWithMods = input_pointer.pointerButtonDownWithMods;
    pub const pressInText = input_pointer.pressInText;
    pub const pointerButtonUp = input_pointer.pointerButtonUp;
    pub const scrollWheel = input_pointer.scrollWheel;
    pub const overText = input_pointer.overText;
    pub const setHovered = input_pointer.setHovered;

    pub const keyEvent = input_keys.keyEvent;
};

pub fn isTabFocusable(widget: *const Widget) bool {
    return switch (widget.kind) {
        .button => |data| data.state != .disabled,
        .row => |data| data.state != .disabled,
        .toggle => |data| !data.disabled,
        .slider => |data| !data.disabled,
        .segmented => |data| data.hasChoice(),
        .swatch, .stepper, .text_input, .secret_input => true,
        .checkbox => |data| !data.disabled,
        .select => |data| !data.disabled,
        else => false,
    };
}

pub fn focusableCount(root: *const Widget) usize {
    var count: usize = @intFromBool(isTabFocusable(root));
    for (root.children) |*child| count += focusableCount(child);
    return count;
}

pub fn focusableIndex(root: *const Widget, target: ?*Widget, before: usize) ?usize {
    var index = before;
    if (isTabFocusable(root)) {
        if (target == root) return index;
        index += 1;
    }
    for (root.children) |*child| {
        if (focusableIndex(child, target, index)) |found| return found;
        index += focusableCount(child);
    }
    return null;
}

pub fn focusableAt(root: *Widget, wanted: usize, before: usize) ?*Widget {
    var index = before;
    if (isTabFocusable(root)) {
        if (index == wanted) return root;
        index += 1;
    }
    for (root.children) |*child| {
        const count = focusableCount(child);
        if (wanted >= index and wanted < index + count) return focusableAt(child, wanted, index);
        index += count;
    }
    return null;
}

pub fn setThumbHover(scroll: *Widget, hover: bool) void {
    switch (scroll.kind) {
        .scroll_container => |*state| {
            if (state.thumb_hover == hover) return;
            state.thumb_hover = hover;
            scroll.markDirty();
        },
        else => {},
    }
}

/// One process-wide dispatcher, matching this codebase's other singletons
/// (text.zig's font slots, theme.zig's `global`) — there is one compositor
/// and one shell per process. Build a private `Dispatcher` instead if a
/// second, independent widget tree ever needs its own hover/focus state.
pub var current: Dispatcher = .{};
/// The dispatcher a panel paint or key dispatch is currently running under.
/// Mutable because the caret's target offset is only known to the paint pass
/// — it is the shaped width of the value's prefix, which nothing above paint
/// measures.
pub var active_dispatcher: ?*Dispatcher = null;

pub fn activeDispatcher() *Dispatcher {
    return active_dispatcher orelse &current;
}

pub fn reset() void {
    current.reset();
}

pub fn pointerMotion(root: *Widget, x: f32, y: f32) void {
    current.pointerMotion(root, x, y);
}
pub fn pointerLeave(root: *Widget) void {
    current.pointerLeave(root);
}
/// After a rebuild that kept `widget`'s hover look: the pointer is still over
/// it, and the dispatcher must know, or it would never clear that look.
pub fn adoptHover(root: *Widget, widget: *Widget) void {
    current.bindTree(root);
    current.hovered = widget;
}
pub fn pointerButtonDown(root: *Widget, x: f32, y: f32) void {
    current.pointerButtonDown(root, x, y);
}
pub fn pointerButtonUp(root: *Widget, x: f32, y: f32) void {
    current.pointerButtonUp(root, x, y);
}
pub fn scrollWheel(root: *Widget, x: f32, y: f32, delta_px: f32, glide_now_ms: ?i64) bool {
    return current.scrollWheel(root, x, y, delta_px, glide_now_ms);
}

pub fn findScrollContainer(root: *Widget) ?*Widget {
    if (std.meta.activeTag(root.kind) == .scroll_container) return root;
    for (root.children) |*child| {
        if (findScrollContainer(child)) |found| return found;
    }
    return null;
}

pub fn isFocused(widget: *const Widget) bool {
    const focused = activeDispatcher().focused orelse return false;
    return @as(*const Widget, focused) == widget;
}

/// The caret belonging to whichever dispatcher is painting, for `paint.zig`.
pub fn activeCaret() *Caret {
    return &activeDispatcher().caret;
}

pub const Key = union(enum) {
    char: []const u8,
    backspace,
    delete,
    left,
    right,
    home,
    end,
    up,
    down,
    page_up,
    page_down,
    tab,
    escape,
    enter,
    /// Editing intents, not keys. The chord that produces each one is the
    /// shell's business (`start_menu/panel.zig` owns the xkb mapping), and
    /// keeping them as intents means `ui/` never has to know that Ctrl+A on
    /// one layout is not the `a` keysym on another.
    select_all,
    copy,
    cut,
    paste: []const u8,
};

/// Modifier state relevant to text editing. Only shift is here because it is
/// the one modifier that changes what an *existing* key does rather than
/// selecting a different intent — every other chord arrives as a `Key` above.
pub const Mods = struct { shift: bool = false };

/// What a key event asks the shell to do afterwards, beyond mutating the
/// widget. Editing is synchronous but the clipboard is not — a paste has to
/// go out to the seat's current selection source and come back down a pipe —
/// so `keyEvent` reports the intent and lets the caller, which owns the
/// compositor handles, carry it out.
pub const KeyOutcome = struct {
    /// Text the widget wants put on the clipboard. **Owned by the caller**,
    /// allocated from the `allocator` it passed in, and its own even for a
    /// plain copy: a cut has to duplicate the selection anyway (the delete
    /// frees the buffer it points into), and one ownership rule for the field
    /// is worth a redundant allocation on the copy path.
    copy: ?[]u8 = null,
};

/// Routes a key event to the focused widget. The compositor's keyboard
/// handler maps xkb keysyms onto `Key` (a printable keysym -> `.char`,
/// Backspace -> `.backspace`, ...) — no xkbcommon dependency belongs here.
pub fn keyEvent(allocator: Allocator, key: Key, mods: Mods) !KeyOutcome {
    return activeDispatcher().keyEvent(allocator, key, mods);
}

test {
    _ = @import("input_tests.zig");
    _ = input_caret;
}
