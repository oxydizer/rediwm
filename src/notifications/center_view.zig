//! Notification-specific content for the shared taskbar cards popup.
const std = @import("std");
const i18n = @import("i18n");
const ui = @import("ui");
const manager = @import("manager.zig");
const model = @import("center_model.zig");
const geometry = @import("deck_geometry.zig");
const panel = @import("../transfers/popup.zig");
const Popup = panel.Popup;
const Rect = ui.widgets.field.Rect;
const button = ui.widgets.button;
const width = panel.width;
const card_height: f32 = 96;
const older_heights: [model.capacity]f32 = @splat(card_height);
const inset: f32 = 14;
const deck_gap: f32 = 8;

const Slot = struct {
    anchor: u32 = 0,
    open: bool = false,
    motion: geometry.Motion = .{},
};

pub const State = struct {
    grouping: model.Grouping = .by_app,
    projection: model.Projection = .{},
    slots: [model.capacity]Slot = @splat(.{}),
    revision: u64 = 0,
    dnd: bool = false,

    fn slotFor(self: *const State, deck: *const model.Deck) ?usize {
        for (self.slots, 0..) |slot, i| {
            if (slot.anchor != 0 and std.mem.indexOfScalar(u32, deck.items(), slot.anchor) != null) return i;
        }
        return null;
    }

    pub fn prepare(self: *State, mgr: ?*manager.Manager) void {
        const m = mgr orelse {
            self.projection = .{};
            self.slots = @splat(.{});
            return;
        };
        self.projection = m.centerProjection(self.grouping);
        self.revision = m.history_revision;
        self.dnd = m.dnd;
        // Preserve motion for a deck as long as one of its records survives.
        // Resolve by notification id rather than retaining borrowed strings.
        var kept: [model.capacity]Slot = @splat(.{});
        for (self.projection.items(), 0..) |*deck, index| {
            if (deck.len <= 1) continue;
            if (self.slotFor(deck)) |previous| {
                kept[index] = self.slots[previous];
            } else kept[index].motion.snap(false);
            kept[index].anchor = deck.ids[0];
        }
        self.slots = kept;
    }

    pub fn step(self: *State, now: i64, mgr: ?*manager.Manager) bool {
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
            .front_height = card_height,
            .older_heights = older_heights[0 .. deck.len - 1],
            .fraction = if (deck.len > 1) slot.motion.fraction(slot.open) else 0,
        };
    }

    pub fn contentHeight(self: *const State) f32 {
        if (self.projection.len == 0) return 132;
        var h: f32 = deck_gap;
        for (self.projection.items(), 0..) |*deck, i| h += self.deckGeometry(deck, i).height() + deck_gap;
        return h;
    }

    pub fn run(self: *State, h: panel.Hit, mgr: ?*manager.Manager, now: i64) void {
        const m = mgr orelse return;
        switch (h.focus) {
            .deck_toggle => {
                for (&self.slots) |*slot| {
                    if (slot.anchor != h.id) continue;
                    slot.open = !slot.open;
                    _ = slot.motion.step(now, slot.open);
                    break;
                }
            },
            .notification_read => m.markHistoryRead(@intCast(h.id)),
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

pub fn paintHeader(popup: *Popup, renderer: *ui.paint.Renderer) void {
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
    button.paint(renderer, dnd_box, .{ .variant = if (popup.center.dnd) .primary else .ghost, .size = .sm, .icon = .notification, .label = i18n.tr("Do Not Disturb") }, popup.hitGlow(dnd_box, .notifications_dnd, 0, null));
    renderer.fillRect(20, panel.header - 1, width - 40, 1, .{ .color = colors.border });
}

pub fn paintFooter(popup: *Popup, renderer: *ui.paint.Renderer) void {
    const colors = renderer.palette.?;
    const top = popup.height - popup.footer_height;
    renderer.fillRect(20, top + 2, width - 40, 1, .{ .color = colors.border });
    const read_box: Rect = .{ .x = 22, .y = top + 10, .w = 172, .h = 40 };
    const clear_box: Rect = .{ .x = width - 160, .y = top + 10, .w = 138, .h = 40 };
    button.paint(renderer, read_box, .{ .variant = .ghost, .leading_icon = .checkmark, .label = i18n.tr("Mark all read") }, popup.hitGlow(read_box, .notifications_mark_all, 0, null));
    button.paint(renderer, clear_box, .{ .variant = .ghost, .leading_icon = .trash, .label = i18n.tr("Clear all") }, popup.hitGlow(clear_box, .notifications_clear, 0, null));
}

fn recordFor(m: *const manager.Manager, id: u32) ?*const manager.NotificationRecord {
    for (m.history.items) |*record| if (record.id == id) return record;
    return null;
}

pub fn paintList(popup: *Popup, renderer: *ui.paint.Renderer) void {
    const colors = renderer.palette.?;
    const mgr = popup.output.server.notifications;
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
        var layer = visual.peekCount();
        while (layer > 0) {
            layer -= 1;
            const offset = visual.peekOffset(layer);
            if (offset <= 0) continue;
            const shrink = @as(f32, @floatFromInt(layer + 1)) * 6;
            renderer.fillRect(inset + shrink, y + offset, width - 2 * (inset + shrink), card_height, .{
                .color = colors.surface_hover,
                .radius = colors.notification_radius,
            });
        }
        if (recordFor(m, deck.ids[0])) |record| paintCard(popup, renderer, record, y, card_height, if (deck.len > 1) deck.len else 0, state.slots[i].open);
        const visible = visual.visibleOlderHeight();
        if (visible > 0) {
            const previous_clip = renderer.clip;
            const list_clip = popup.listClip();
            const clip_top = @max(y + card_height, list_clip.y);
            const clip_bottom = @min(y + card_height + visible, list_clip.y + list_clip.h);
            if (clip_bottom > clip_top) {
                renderer.clip = .{ .x = list_clip.x, .y = clip_top, .w = list_clip.w, .h = clip_bottom - clip_top };
                var older_y = y + card_height + geometry.row_gap;
                for (deck.items()[1..]) |id| {
                    if (older_y >= clip_bottom) break;
                    // Partial cards paint during the reveal, but only the
                    // exposed part accepts pointer input.
                    const hit_h = @max(0, @min(card_height, clip_bottom - older_y));
                    if (recordFor(m, id)) |record| paintCard(popup, renderer, record, older_y, hit_h, 0, false);
                    older_y += card_height + geometry.row_gap;
                }
                renderer.clip = previous_clip;
            }
        }
        y += visual.height() + deck_gap;
    }
}

fn paintCard(popup: *Popup, renderer: *ui.paint.Renderer, record: *const manager.NotificationRecord, y: f32, hit_h: f32, count: usize, expanded: bool) void {
    const colors = renderer.palette.?;
    const box: Rect = .{ .x = inset, .y = y, .w = width - inset * 2, .h = hit_h };
    const role: panel.Focus = if (count > 1) .deck_toggle else .notification_read;
    const row_state = popup.addHit(box, role, record.id);
    const card: Rect = .{ .x = inset, .y = y, .w = width - inset * 2, .h = card_height };
    const color = if (row_state.pointer == .hover) colors.surface_hover else colors.notification_bg orelse colors.surface;
    renderer.fillRect(card.x, card.y, card.w, card.h, .{ .color = color, .radius = colors.notification_radius });
    if (record.unread or record.urgency == 2) {
        renderer.fillRect(card.x + 3, card.y + 9, 3, card_height - 18, .{ .color = if (record.urgency == 2) colors.notification_border orelse colors.accent else colors.accent, .radius = 1.5 });
    }
    const sample = popup.addGlow(box, true, colors.notification_radius, popup.listClip());
    ui.interaction_surface.paintGlow(renderer, card, colors.notification_radius, sample);
    renderer.drawIcon(card.x + 12, y + 10, 20, 20, .{ .id = .notification, .color = colors.window_dim });
    renderer.drawText(card.x + 40, y + 6, card.w - 120, 20, .{ .content = record.app_name, .font_size = 11, .color = colors.window_dim });
    renderer.drawText(card.x + 40, y + 28, card.w - 60, 22, .{ .content = record.summary, .font_size = 14, .weight = 700, .color = colors.window_fg });
    const body_style: ui.layout.TextStyle = .{ .content = record.body, .font_size = 12, .color = colors.window_dim };
    var wrapped = ui.measure.TextLines.init(body_style, card.w - 60, popup.output.wlr_output.scale);
    for (0..2) |line_no| {
        const line = wrapped.next() orelse break;
        renderer.drawText(card.x + 40, y + 50 + @as(f32, @floatFromInt(line_no)) * 18, card.w - 60, 18, .{ .content = line, .font_size = 12, .color = colors.window_dim });
    }
    const dismiss_box: Rect = .{ .x = width - inset - 32, .y = y + 3, .w = 28, .h = 28 };
    if (hit_h >= 31) button.paint(renderer, dismiss_box, .{ .variant = .ghost, .size = .sm, .icon = .close, .label = i18n.tr("Dismiss") }, popup.hitGlow(dismiss_box, .notification_dismiss, record.id, popup.listClip()));
    if (count > 1) {
        var count_buf: [8]u8 = undefined;
        const text = std.fmt.bufPrint(&count_buf, "{d}", .{count}) catch "";
        renderer.drawText(width - inset - 88, y + 6, 22, 22, .{ .content = text, .font_size = 12, .color = colors.window_dim });
        const fold_box: Rect = .{ .x = width - inset - 64, .y = y + 3, .w = 28, .h = 28 };
        button.paint(renderer, fold_box, .{ .variant = .ghost, .size = .sm, .icon = if (expanded) .chevron_up else .chevron_down }, popup.hitGlow(fold_box, .deck_toggle, record.id, popup.listClip()));
    }
}
