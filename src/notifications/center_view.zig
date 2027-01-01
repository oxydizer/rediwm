//! Notification-specific content for the shared taskbar cards popup.
const std = @import("std");
const i18n = @import("i18n");
const ui = @import("ui");
const history = @import("history.zig");
const model = @import("center_model.zig");
const geometry = @import("deck_geometry.zig");
const countdown = @import("countdown.zig");
const typography = @import("typography.zig");
const action_layout = @import("card_actions.zig");
const panel = @import("../transfers/panel_contract.zig");
const Rect = ui.widgets.field.Rect;
const button = ui.widgets.button;
const width = panel.width;
const card_height: f32 = typography.Center.card_height;
const action_height: f32 = 34;
const action_gap: f32 = 6;
const max_actions: usize = 12;
const empty_heights: [model.capacity]f32 = @splat(card_height);
const inset: f32 = 14;
const deck_gap: f32 = 8;

const Slot = struct {
    anchor: u32 = 0,
    open: bool = false,
    motion: geometry.Motion = .{},
};

/// Look up the current action by key, never a URL or a retired card's data.
pub fn invokeDefault(m: anytype, id: u32) bool {
    for (m.liveActions(id)) |action| {
        if (!std.mem.eql(u8, action.key, "default")) continue;
        m.markHistoryRead(id);
        m.invokeAction(id, "default");
        return true;
    }
    return false;
}

/// These targets identify a specific displayed history row, not a global
/// center command. All must belong to the actual painted revision.
pub fn recordHit(focus: panel.Focus) bool {
    return switch (focus) {
        .deck_toggle, .notification_read, .notification_action, .notification_dismiss => true,
        else => false,
    };
}

/// Notification row identity for inspection. Explicit action hits pack the
/// notification ID in the high half and its action index in the low half.
pub fn recordId(hit: panel.Hit) ?u32 {
    if (!recordHit(hit.focus)) return null;
    return if (hit.focus == .notification_action) @as(u32, @truncate(hit.id >> 32)) else @as(u32, @intCast(hit.id));
}

test "notification hit inspection identifies the record, not its action index" {
    try std.testing.expectEqual(@as(?u32, 29), recordId(.{ .box = undefined, .focus = .notification_dismiss, .id = 29 }));
    try std.testing.expectEqual(@as(?u32, 29), recordId(.{ .box = undefined, .focus = .deck_toggle, .id = 29 }));
    try std.testing.expectEqual(@as(?u32, 29), recordId(.{ .box = undefined, .focus = .notification_read, .id = 29 }));
    try std.testing.expectEqual(@as(?u32, 29), recordId(.{ .box = undefined, .focus = .notification_action, .id = (@as(u64, 29) << 32) | 3 }));
    try std.testing.expectEqual(@as(?u32, null), recordId(.{ .box = undefined, .focus = .notifications_clear }));
}

pub const State = struct {
    grouping: model.Grouping = .by_app,
    projection: model.Projection = .{},
    slots: [model.capacity]Slot = @splat(.{}),
    card_heights: [model.capacity][model.capacity]f32 = @splat(empty_heights),
    revision: u64 = 0,
    dnd: bool = false,

    fn slotFor(self: *const State, deck: *const model.Deck) ?usize {
        for (self.slots, 0..) |slot, i| {
            if (slot.anchor != 0 and std.mem.indexOfScalar(u32, deck.items(), slot.anchor) != null) return i;
        }
        return null;
    }

    pub fn prepare(self: *State, mgr: anytype) void {
        const m = mgr orelse {
            self.projection = .{};
            self.slots = @splat(.{});
            self.card_heights = @splat(empty_heights);
            return;
        };
        self.projection = m.centerProjection(self.grouping);
        self.revision = m.history_revision;
        self.dnd = m.dnd;
        // Preserve motion for a deck as long as one of its records survives.
        // Resolve by notification id rather than retaining borrowed strings.
        var kept: [model.capacity]Slot = @splat(.{});
        self.card_heights = @splat(empty_heights);
        for (self.projection.items(), 0..) |*deck, index| {
            for (deck.items(), 0..) |id, row| self.card_heights[index][row] = cardHeight(m, id);
            if (deck.len <= 1) continue;
            if (self.slotFor(deck)) |previous| {
                kept[index] = self.slots[previous];
            } else kept[index].motion.snap(false);
            kept[index].anchor = deck.ids[0];
        }
        self.slots = kept;
    }

    pub fn step(self: *State, now: i64, mgr: anytype) bool {
        var changed = if (mgr) |m| m.history_revision != self.revision or m.dnd != self.dnd else self.projection.len != 0;
        for (&self.slots) |*slot| {
            if (slot.anchor == 0) continue;
            changed = slot.motion.step(now, slot.open) or changed;
        }
        return changed;
    }

    pub fn animating(self: *const State) bool {
        for (self.slots) |slot| {
            if (slot.anchor != 0 and slot.motion.curve.active()) return true;
        }
        return false;
    }

    fn deckGeometry(self: *const State, deck: *const model.Deck, i: usize) geometry.DeckGeometry {
        const slot = self.slots[i];
        return .{
            .front_height = self.card_heights[i][0],
            .older_heights = self.card_heights[i][1..deck.len],
            .fraction = if (deck.len > 1) slot.motion.fraction(slot.open) else 0,
        };
    }

    pub fn contentHeight(self: *const State) f32 {
        if (self.projection.len == 0) return 132;
        var h: f32 = deck_gap;
        for (self.projection.items(), 0..) |*deck, i| h += self.deckGeometry(deck, i).height() + deck_gap;
        return h;
    }

    pub fn run(self: *State, h: panel.Hit, mgr: anytype, now: i64) void {
        const m = mgr orelse return;
        // A cached hit describes the painted content, not a later replacement
        // that reused its ID. The next paint supplies a fresh action target.
        if (recordHit(h.focus) and self.revision != m.history_revision) return;
        switch (h.focus) {
            .deck_toggle => {
                for (&self.slots) |*slot| {
                    if (slot.anchor != h.id) continue;
                    slot.open = !slot.open;
                    _ = slot.motion.step(now, slot.open);
                    break;
                }
            },
            .notification_read => {
                const id: u32 = @intCast(h.id);
                // The body invokes only the exact live default action.
                // Without it, this is history: mark read and leave folding
                // to the separately painted count/chevron control.
                if (!invokeDefault(m, id)) m.markHistoryRead(id);
            },
            .notification_action => {
                const id: u32 = @truncate(h.id >> 32);
                const index: usize = @intCast(h.id & 0xffffffff);
                const actions = m.liveActions(id);
                if (index < actions.len and index < max_actions) {
                    m.markHistoryRead(id);
                    m.invokeAction(id, actions[index].key);
                }
            },
            .notification_dismiss => m.dismissHistory(@intCast(h.id)),
            .notifications_mark_all => m.markAllHistoryRead(),
            .notifications_clear => m.clearNotifications("all"),
            .notifications_dnd => m.setDnd(!m.dnd),
            .notifications_grouping => {
                self.grouping = if (self.grouping == .by_app) .global else .by_app;
                self.slots = @splat(.{});
            },
            else => {},
        }
    }
};

pub fn paintHeader(popup: anytype, renderer: *ui.paint.Renderer) void {
    const colors = renderer.palette.?;
    renderer.drawText(24, 10, 208, 30, .{ .content = i18n.tr("Notifications"), .font_size = 20, .weight = 700, .color = colors.window_fg });
    var count_buf: [48]u8 = undefined;
    const label = i18n.fmt(&count_buf, i18n.tr("{count} unread"), .{ .count = popup.center.projection.unread }) catch "";
    renderer.drawText(24, 41, 194, 18, .{ .content = label, .font_size = 12, .color = colors.window_dim });
    const group_box: Rect = .{ .x = width - 168, .y = 18, .w = 110, .h = 30 };
    button.paint(renderer, group_box, .{
        .variant = .ghost,
        .size = .sm,
        .label = if (popup.center.grouping == .by_app) i18n.tr("By app") else i18n.tr("Single deck"),
    }, popup.hitGlow(group_box, .notifications_grouping, 0, null));
    const dnd_box: Rect = .{ .x = width - 52, .y = 18, .w = 32, .h = 30 };
    button.paint(renderer, dnd_box, .{ .variant = if (popup.center.dnd) .primary else .ghost, .size = .sm, .icon = if (popup.center.dnd) .notification_muted else .notification, .label = i18n.tr("Do Not Disturb") }, popup.hitGlow(dnd_box, .notifications_dnd, 0, null));
    renderer.fillRect(20, panel.header - 1, width - 40, 1, .{ .color = colors.border });
}

pub fn paintFooter(popup: anytype, renderer: *ui.paint.Renderer) void {
    const colors = renderer.palette.?;
    const top = popup.height - popup.footer_height;
    renderer.fillRect(20, top + 2, width - 40, 1, .{ .color = colors.border });
    const read_box: Rect = .{ .x = 22, .y = top + 10, .w = 172, .h = 40 };
    const clear_box: Rect = .{ .x = width - 160, .y = top + 10, .w = 138, .h = 40 };
    button.paint(renderer, read_box, .{ .variant = .ghost, .leading_icon = .checkmark, .label = i18n.tr("Mark all read") }, popup.hitGlow(read_box, .notifications_mark_all, 0, null));
    button.paint(renderer, clear_box, .{ .variant = .ghost, .leading_icon = .trash, .label = i18n.tr("Clear all") }, popup.hitGlow(clear_box, .notifications_clear, 0, null));
}

pub fn cardHeight(m: anytype, id: u32) f32 {
    const plan = action_layout.Plan.init(m.liveActions(id), max_actions);
    return card_height + @as(f32, @floatFromInt(plan.namedRows())) * (action_height + action_gap);
}

fn recordFor(m: anytype, id: u32) ?*const history.NotificationRecord {
    for (m.history.items) |*record| if (record.id == id) return record;
    return null;
}

pub fn paintList(popup: anytype, renderer: *ui.paint.Renderer) void {
    paintListFor(popup, renderer, popup.output.server.notifications, popup.output.wlr_output.scale);
}

pub fn paintListFor(popup: anytype, renderer: *ui.paint.Renderer, mgr: anytype, scale: f32) void {
    const colors = renderer.palette.?;
    const state = &popup.center;
    var y = popup.list_top - popup.scroll + deck_gap;
    if (state.projection.len == 0 or mgr == null) {
        renderer.drawIcon(width / 2 - 16, y + 18, 32, 32, .{ .id = .notification, .color = colors.window_dim });
        renderer.drawTextCentered(24, y + 62, width - 48, 24, .{ .content = i18n.tr("No notifications"), .font_size = 15, .color = colors.window_dim });
        return;
    }
    const m = mgr.?;
    for (state.projection.items(), 0..) |*deck, i| {
        const visual = state.deckGeometry(deck, i);
        paintDeckEdges(renderer, visual, y, popup.listClip());
        if (recordFor(m, deck.ids[0])) |record| paintCard(popup, renderer, m, scale, record, y, visual.front_height, visual.front_height, if (deck.len > 1) deck.len else 0, state.slots[i].open, null);
        const visible = visual.visibleOlderHeight();
        if (visible > 0) {
            const previous_clip = renderer.clip;
            const list_clip = popup.listClip();
            const clip_top = @max(y + visual.front_height, list_clip.y);
            const clip_bottom = @min(y + visual.front_height + visible, list_clip.y + list_clip.h);
            if (clip_bottom > clip_top) {
                renderer.clip = .{ .x = list_clip.x, .y = clip_top, .w = list_clip.w, .h = clip_bottom - clip_top };
                var older_y = y + visual.front_height + geometry.row_gap;
                for (deck.items()[1..], visual.older_heights) |id, row_height| {
                    if (older_y >= clip_bottom) break;
                    // Partial cards paint during the reveal, but only the
                    // exposed part accepts pointer input.
                    const hit_h = @max(0, @min(row_height, clip_bottom - older_y));
                    if (recordFor(m, id)) |record| paintCard(popup, renderer, m, scale, record, older_y, row_height, hit_h, 0, false, null);
                    older_y += row_height + geometry.row_gap;
                }
                renderer.clip = previous_clip;
            }
        }
        y += visual.height() + deck_gap;
    }
}

// Keep the exact reveal geometry. Recessive rear sheets are only their
// exposed contours, never full hover-colored plates beneath translucent cards.
fn paintDeckEdges(renderer: *ui.paint.Renderer, visual: geometry.DeckGeometry, y: f32, list: Rect) void {
    const colors = renderer.palette.?;
    const previous_clip = renderer.clip;
    defer renderer.clip = previous_clip;
    const x0 = @max(list.x, if (previous_clip) |clip| clip.x else list.x);
    const x1 = @min(list.x + list.w, if (previous_clip) |clip| clip.x + clip.w else list.x + list.w);
    const y0 = @max(y + visual.front_height, list.y, if (previous_clip) |clip| clip.y else list.y);
    const y1 = @min(list.y + list.h, if (previous_clip) |clip| clip.y + clip.h else list.y + list.h, y + visual.height());
    if (x1 <= x0 or y1 <= y0) return;
    renderer.clip = .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    var layer = visual.peekCount();
    while (layer > 0) {
        layer -= 1;
        const offset = visual.peekOffset(layer);
        if (offset <= 0) continue;
        const shrink = @as(f32, @floatFromInt(layer + 1)) * 6;
        var ink = colors.window_dim;
        ink[3] *= if (layer == 0) @as(f32, 0.32) else 0.18;
        renderer.fillRect(inset + shrink, y + offset, width - 2 * (inset + shrink), visual.front_height, .{
            .color = .{ 0, 0, 0, 0 },
            .radius = colors.notification_radius,
            .border_width = 1,
            .border_color = ink,
        });
    }
}

pub fn defaultActionLabel(name: []const u8) []const u8 {
    return if (name.len != 0) name else i18n.tr("Open");
}

fn actionOptions(key: []const u8, name: []const u8, accent: [4]f32) button.Options {
    const default = action_layout.isDefault(key);
    const label = if (default) defaultActionLabel(name) else if (name.len != 0) name else key;
    // Only the protocol's reserved default key gets an open-origin symbol.
    // An application-defined action named Activate is still a text button.
    return .{
        .variant = .ghost,
        .size = .sm,
        .label = label,
        .icon = if (default) .open else null,
        .icon_color = if (default) accent else null,
        .icon_scale = action_layout.glyph_scale,
    };
}

pub const ActionHint = struct { box: Rect, label: []const u8 };

pub fn paintActionHint(renderer: *ui.paint.Renderer, card: Rect, hint: ActionHint) void {
    const colors = renderer.palette.?;
    const tooltip = ui.widgets.tooltip;
    const font = colors.font_size;
    const text_w = ui.text.measureWidthF(hint.label, .manrope, font, 1) catch 100;
    // The label must not cover the close control immediately above the icon.
    const w = @min(hint.box.x - card.x - 10, tooltip.width(text_w));
    if (w <= 0) return;
    const h = tooltip.height(1);
    const x = hint.box.x - w - 4;
    const y = std.math.clamp(hint.box.y + (hint.box.h - h) / 2, card.y, @max(card.y, card.y + card.h - h));
    // Draw only; neither tooltip box nor its ink is an additional hit.
    tooltip.paint(renderer, .{ .x = x, .y = y, .w = w, .h = h }, &.{hint.label}, tooltip.look(colors.window_bg, colors.window_fg, colors.accent, false), font);
}

pub fn paintCard(popup: anytype, renderer: *ui.paint.Renderer, m: anytype, scale: f32, record: *const history.NotificationRecord, y: f32, row_height: f32, hit_h: f32, count: usize, expanded: bool, artwork: ?ui.paint.Image) void {
    const colors = renderer.palette.?;
    const card: Rect = .{ .x = inset, .y = y, .w = width - inset * 2, .h = row_height };
    const actions = m.liveActions(record.id);
    const plan = action_layout.Plan.init(actions, max_actions);
    const controls = cardControls(card, count > 1, plan.default_index != null);
    // No partially revealed control can turn into a body-action target.
    const body_width = if (hit_h < control_height + control_inset)
        controls.text_right - card.x
    else if (controls.default) |open_box|
        if (hit_h < open_box.y + open_box.h - y) controls.body_right - card.x else card.w
    else
        card.w;
    const box: Rect = .{ .x = card.x, .y = card.y, .w = body_width, .h = if (hit_h < row_height) @min(hit_h, card_height - 3) else hit_h };
    const row_state = popup.addHit(box, .notification_read, record.id);
    const color = if (row_state.pointer == .hover) colors.surface_hover else colors.notification_bg orelse colors.surface;
    renderer.fillRect(card.x, card.y, card.w, card.h, .{ .color = color, .radius = colors.notification_radius });
    if (record.unread or record.urgency == 2) {
        renderer.fillRect(card.x + 3, card.y + 9, 3, row_height - 18, .{ .color = if (record.urgency == 2) colors.notification_border orelse colors.accent else colors.accent, .radius = 1.5 });
    }
    const sample = popup.addGlow(box, true, colors.notification_radius, popup.listClip());
    ui.interaction_surface.paintGlow(renderer, card, colors.notification_radius, sample);
    if (artwork) |image| renderer.drawImageSmooth(card.x + 12, y + 10, 20, 20, 3, image) else renderer.drawIcon(card.x + 12, y + 10, 20, 20, .{ .id = .notification, .color = colors.window_dim });
    paintCardText(renderer, card, controls.text_right, controls.body_right, record.app_name, record.summary, record.body, scale, colors.window_fg, colors.window_dim);
    var hint: ?ActionHint = null;
    // Named actions keep their usual grid; the compact default uses its
    // original protocol index, never its position in the painted layout.
    var named: usize = 0;
    const action_w = (card.w - 80 - action_gap) / 2;
    for (actions[0..plan.limit], 0..) |action, index| {
        const action_box: Rect = if (action_layout.isDefault(action.key)) blk: {
            if (plan.default_index != index) continue;
            break :blk controls.default.?;
        } else blk: {
            const col: f32 = @floatFromInt(named % 2);
            const row: f32 = @floatFromInt(named / 2);
            named += 1;
            break :blk .{ .x = card.x + 40 + col * (action_w + action_gap), .y = y + card_height - 3 + row * (action_height + action_gap), .w = action_w, .h = action_height };
        };
        const options = actionOptions(action.key, action.label, colors.accent);
        const action_id = (@as(u64, record.id) << 32) | @as(u64, @intCast(index));
        // Partially revealed buttons paint but never accept input.
        const visual_box = if (options.icon != null) action_layout.compactVisual(action_box) else action_box;
        const action_state = if (action_box.y + action_box.h > y + hit_h)
            button.State{}
        else if (options.icon != null) blk: {
            var state = popup.addHit(action_box, .notification_action, action_id);
            const glow = popup.addGlow(visual_box, true, 0, popup.listClip());
            state.proximity_distance = glow.distance;
            state.proximity_x = glow.x;
            state.proximity_y = glow.y;
            break :blk state;
        } else popup.hitGlow(action_box, .notification_action, action_id, popup.listClip());
        button.paint(renderer, visual_box, options, action_state);
        if (options.icon != null and (action_state.focused or (action_state.pointer == .hover and popup.focus == null)))
            hint = .{ .box = visual_box, .label = options.label };
    }

    if (hit_h >= control_height + control_inset) {
        if (controls.fold) |fold_box| {
            var count_buf: [8]u8 = undefined;
            const label = std.fmt.bufPrint(&count_buf, "{d}", .{count}) catch "";
            button.paint(renderer, fold_box, .{ .variant = .ghost, .size = .sm, .alignment = .left, .trailing_icon = if (expanded) .chevron_up else .chevron_down, .label = label }, popup.hitGlow(fold_box, .deck_toggle, record.id, popup.listClip()));
        }
        const close_visual = action_layout.compactVisual(controls.dismiss);
        var close_state = popup.addHit(controls.dismiss, .notification_dismiss, record.id);
        const close_glow = popup.addGlow(close_visual, true, 0, popup.listClip());
        close_state.proximity_distance = close_glow.distance;
        close_state.proximity_x = close_glow.x;
        close_state.proximity_y = close_glow.y;
        button.paint(renderer, close_visual, .{ .variant = .ghost, .size = .sm, .icon = .close, .icon_scale = action_layout.glyph_scale }, close_state);
        if (m.countdown(record.id, popup.countdown_painted_ms)) |current| {
            if (countdown.paint(renderer, controls.dismiss, current) and current.running) popup.countdown_running = true;
        }
    }
    if (hint) |value| paintActionHint(renderer, card, value);
}

// The wrap and paint use the same size and density. Mark hidden body text
// on the last visible line, with no heap allocation from countdown frames.
fn bodyLine(wrapped: *ui.measure.TextLines, line_no: usize, storage: []u8) ?[]const u8 {
    const line = wrapped.next() orelse return null;
    return if (line_no + 1 == typography.Center.body_lines and std.mem.trim(u8, wrapped.remaining, " \t\r\n").len > 0)
        typography.markOverflow(line, storage)
    else
        line;
}

fn paintCardText(renderer: *ui.paint.Renderer, card: Rect, text_right: f32, body_right: f32, app: []const u8, title: []const u8, body: []const u8, scale: f32, fg: [4]f32, dim: [4]f32) void {
    const metrics = typography.Center;
    const x = card.x + 40;
    renderer.drawText(x, card.y + metrics.metadata.y, text_right - x, metrics.metadata.height, .{ .content = app, .font_size = typography.metadata_size, .color = dim });
    renderer.drawText(x, card.y + metrics.title.y, text_right - x, metrics.title.height, .{ .content = title, .font_size = typography.title_size, .weight = 700, .color = fg });
    const body_style: ui.layout.TextStyle = .{ .content = body, .font_size = typography.body_size, .color = dim };
    var wrapped = ui.measure.TextLines.init(body_style, body_right - x, scale);
    var overflow: [4096]u8 = undefined;
    for (0..metrics.body_lines) |line_no| {
        const line = bodyLine(&wrapped, line_no, &overflow) orelse break;
        const slot = metrics.bodyLine(line_no).?;
        var style = body_style;
        style.content = line;
        renderer.drawText(x, card.y + slot.y, body_right - x, slot.height, style);
    }
}

const control_height: f32 = action_layout.hit_side;
const control_inset: f32 = action_layout.inset;

const CardControls = struct {
    dismiss: Rect,
    fold: ?Rect,
    default: ?Rect,
    text_right: f32,
    body_right: f32,
};

fn cardControls(card: Rect, grouped: bool, has_default: bool) CardControls {
    const dismiss = action_layout.dismissBox(card);
    const fold: ?Rect = if (grouped) .{ .x = dismiss.x - control_inset - 64, .y = dismiss.y, .w = 64, .h = control_height } else null;
    return .{
        .dismiss = dismiss,
        .fold = fold,
        .default = if (has_default) action_layout.defaultBox(card) else null,
        .text_right = (if (fold) |box| box.x else dismiss.x) - control_inset,
        .body_right = if (has_default) dismiss.x - control_inset else card.x + card.w - 20,
    };
}

test "notification body and grouped controls maintain logical geometry" {
    const card: Rect = .{ .x = 14, .y = 20, .w = 440, .h = 96 };
    const grouped = cardControls(card, true, true);
    try std.testing.expectEqual(@as(f32, 64), grouped.fold.?.w);
    try std.testing.expectEqual(@as(f32, 44), grouped.fold.?.h);
    try std.testing.expectEqual(@as(f32, 44), grouped.dismiss.w);
    try std.testing.expectEqual(@as(f32, 44), grouped.dismiss.h);
    try std.testing.expect(grouped.fold.?.x + grouped.fold.?.w < grouped.dismiss.x);
    try std.testing.expect(grouped.text_right < grouped.fold.?.x);
    try std.testing.expect(grouped.dismiss.y + grouped.dismiss.h <= card.y + 50);
    try std.testing.expect(cardControls(card, false, false).fold == null);
    const open_box = grouped.default.?;
    try std.testing.expectEqual(grouped.dismiss.x, open_box.x);
    try std.testing.expectEqual(grouped.dismiss.y + grouped.dismiss.h, open_box.y);
    try std.testing.expect(grouped.body_right < open_box.x);
    try std.testing.expect(cardControls(card, false, false).default == null);
}

test "native notification center larger shared text raster fits at three physical densities" {
    const t = std.testing;
    const metrics = typography.Center;
    const card: Rect = .{ .x = 0, .y = 0, .w = width - 2 * inset, .h = metrics.card_height };
    const controls = cardControls(card, true, true);
    const white: [4]f32 = .{ 1, 1, 1, 1 };
    const title = "Notification update";
    const body = "The download is ready; please save your work.\n更新が完了しました。保存してください。\nA third line must not escape the card.";
    for ([_]f32{ 1, 1.25, 1.5 }) |scale| {
        // Measured glyph dimensions, not just constants. Fail if a font size
        // is restored to the old one, or its slot is too short for descenders.
        const newer = ui.measure.textNaturalAtScale(title, .sans, 700, typography.title_size, scale);
        const older = ui.measure.textNaturalAtScale(title, .sans, 700, 14, scale);
        try t.expect(newer.w > older.w);
        try t.expect(newer.h <= metrics.title.height);
        const body_new = ui.measure.textNaturalAtScale("Save your work", .sans, 400, typography.body_size, scale);
        try t.expect(body_new.w > ui.measure.textNaturalAtScale("Save your work", .sans, 400, 12, scale).w);
        try t.expect(body_new.h <= metrics.body_line_height);
        try t.expect(ui.measure.textNaturalAtScale("Messaging", .sans, 400, typography.metadata_size, scale).h <= metrics.metadata.height);

        var lines = ui.measure.TextLines.init(.{ .content = body, .font_size = typography.body_size, .color = white }, controls.body_right - card.x - 40, scale);
        var storage: [4096]u8 = undefined;
        const first = bodyLine(&lines, 0, &storage).?;
        try t.expect(!std.mem.endsWith(u8, first, typography.ellipsis));
        const last = bodyLine(&lines, 1, &storage).?;
        try t.expect(std.mem.endsWith(u8, last, typography.ellipsis));
        try t.expect(std.unicode.utf8ValidateSlice(last));

        const w = ui.text.devicePixels(@intFromFloat(card.w), scale);
        const h = ui.text.devicePixels(@intFromFloat(card.h), scale);
        const pixels = try t.allocator.alloc(u32, @intCast(w * h));
        defer t.allocator.free(pixels);
        @memset(pixels, 0);
        var renderer = ui.paint.Renderer.init(pixels, w, h, scale);
        paintCardText(&renderer, card, controls.text_right, controls.body_right, "Messaging", title ++ " – a very long notification title that must ellipsize 更新", body, scale, white, white);
        for ([_]typography.Band{ metrics.metadata, metrics.title, metrics.bodyLine(0).?, metrics.bodyLine(1).? }) |slot| {
            const top: usize = @intCast(ui.text.devicePixels(@intFromFloat(slot.y), scale));
            const bottom: usize = @intCast(ui.text.devicePixels(@intFromFloat(slot.bottom()), scale));
            const stride: usize = @intCast(w);
            try t.expect(!std.mem.allEqual(u32, pixels[top * stride .. bottom * stride], 0));
        }
        // An overlong title must not paint through the X or deck controls.
        const control_x: usize = @intCast(ui.text.devicePixels(@intFromFloat(controls.text_right), scale));
        const title_top: usize = @intCast(ui.text.devicePixels(@intFromFloat(metrics.title.y), scale));
        const title_bottom: usize = @intCast(ui.text.devicePixels(@intFromFloat(metrics.title.bottom()), scale));
        const stride: usize = @intCast(w);
        for (title_top..title_bottom) |py| try t.expect(std.mem.allEqual(u32, pixels[py * stride + control_x .. (py + 1) * stride], 0));
        // The body may not paint underneath the compact default control.
        const body_x: usize = @intCast(ui.text.devicePixels(@intFromFloat(controls.body_right), scale));
        const body_top: usize = @intCast(ui.text.devicePixels(@intFromFloat(metrics.body_top), scale));
        const body_bottom: usize = @intCast(ui.text.devicePixels(@intFromFloat(metrics.bodyLine(1).?.bottom()), scale));
        for (body_top..body_bottom) |py| try t.expect(std.mem.allEqual(u32, pixels[py * stride + body_x .. (py + 1) * stride], 0));
        // Nothing associated with larger text enters the action row.
        const action_y: usize = @intCast(ui.text.devicePixels(@intFromFloat(metrics.card_height - 3), scale));
        try t.expect(std.mem.allEqual(u32, pixels[action_y * @as(usize, @intCast(w)) ..], 0));
    }
}

test "reserved default uses an accent open symbol while named actions retain their text" {
    const t = std.testing;
    const accent: [4]f32 = .{ 0.2, 0.7, 1, 1 };
    const def = actionOptions("default", "Activate", accent);
    try t.expectEqual(@as(?ui.layout.IconId, .open), def.icon);
    try t.expectEqual(@as(?[4]f32, accent), def.icon_color);
    try t.expectEqualStrings("Activate", def.label);
    try t.expect(actionOptions("default", "", accent).label.len != 0);
    const explicit = actionOptions("archive", "Activate", accent);
    try t.expect(explicit.icon == null and explicit.icon_color == null);
    try t.expectEqualStrings("Activate", explicit.label);
    try t.expectEqualStrings("archive", actionOptions("archive", "", accent).label);
}

test "rear stack contours retain geometry and paint far less ink than the old plates" {
    const t = std.testing;
    const visual: geometry.DeckGeometry = .{ .front_height = 80, .older_heights = &.{ 90, 100 }, .fraction = 0 };
    const list: Rect = .{ .x = 0, .y = 0, .w = width, .h = 120 };
    try t.expectEqual(@as(f32, 94), visual.height());
    try t.expectEqual(@as(?usize, null), visual.cardAt(91));
    for ([_]f32{ 1, 1.25, 1.5 }) |scale| {
        const w = ui.text.devicePixels(@intFromFloat(width), scale);
        const h = ui.text.devicePixels(120, scale);
        const pixels = try t.allocator.alloc(u32, @intCast(w * h));
        defer t.allocator.free(pixels);
        var colors = ui.theme.shellPalette();
        colors.window_dim = .{ 1, 1, 1, 1 };
        colors.surface_hover = .{ 1, 1, 1, 1 };
        colors.notification_radius = 10;
        @memset(pixels, 0);
        var renderer = ui.paint.Renderer.init(pixels, w, h, scale);
        renderer.palette = colors;
        const previous: Rect = .{ .x = 8, .y = 0, .w = width - 16, .h = 110 };
        renderer.clip = previous;
        paintDeckEdges(&renderer, visual, 0, list);
        try t.expectEqual(previous, renderer.clip.?);
        const first: usize = @intCast(ui.text.devicePixels(80, scale));
        const last: usize = @intCast(ui.text.devicePixels(94, scale));
        const stride: usize = @intCast(w);
        try t.expect(std.mem.allEqual(u32, pixels[0 .. first * stride], 0));
        try t.expect(std.mem.allEqual(u32, pixels[last * stride ..], 0));
        var contour_ink: usize = 0;
        for (pixels[first * stride .. last * stride]) |pixel| contour_ink += @intFromBool(pixel != 0);
        try t.expect(contour_ink > 0);
        @memset(pixels, 0);
        renderer = ui.paint.Renderer.init(pixels, w, h, scale);
        renderer.palette = colors;
        renderer.clip = previous;
        // Reference the replaced painter, at the exact same density.
        var layer = visual.peekCount();
        while (layer > 0) {
            layer -= 1;
            const shrink = @as(f32, @floatFromInt(layer + 1)) * 6;
            renderer.fillRect(inset + shrink, visual.peekOffset(layer), width - 2 * (inset + shrink), visual.front_height, .{ .color = colors.surface_hover, .radius = colors.notification_radius });
        }
        var plate_ink: usize = 0;
        for (pixels[first * stride .. last * stride]) |pixel| plate_ink += @intFromBool(pixel != 0);
        try t.expect(contour_ink * 3 < plate_ink);
    }
}

test "default action renders accent vector rather than its accessible text" {
    const t = std.testing;
    const box: Rect = .{ .x = 4, .y = 3, .w = 150, .h = action_height };
    for ([_]f32{ 1, 1.25, 1.5 }) |scale| {
        const w = ui.text.devicePixels(160, scale);
        const h = ui.text.devicePixels(40, scale);
        const first = try t.allocator.alloc(u32, @intCast(w * h));
        defer t.allocator.free(first);
        const second = try t.allocator.alloc(u32, @intCast(w * h));
        defer t.allocator.free(second);
        var colors = ui.theme.shellPalette();
        colors.accent = .{ 1, 0, 0, 1 };
        colors.fg = .{ 0, 1, 0, 1 };
        @memset(first, 0);
        @memset(second, 0);
        var a = ui.paint.Renderer.init(first, w, h, scale);
        var b = ui.paint.Renderer.init(second, w, h, scale);
        a.palette = colors;
        b.palette = colors;
        button.paint(&a, box, actionOptions("default", "Activate", colors.accent), .{});
        button.paint(&b, box, actionOptions("default", "Different name", colors.accent), .{});
        try t.expect(!std.mem.allEqual(u32, first, 0));
        // The accessible name cannot change idle icon ink.
        try t.expectEqualSlices(u32, first, second);
        @memset(second, 0);
        b = ui.paint.Renderer.init(second, w, h, scale);
        b.palette = colors;
        button.paint(&b, box, actionOptions("archive", "Activate", colors.accent), .{});
        try t.expect(!std.mem.eql(u32, first, second));
        var accent_ink: usize = 0;
        for (first) |pixel| if (pixel & 0x00ff0000 != 0 and pixel & 0x0000ffff == 0) {
            accent_ink += 1;
        };
        try t.expect(accent_ink > 0);
    }
}
