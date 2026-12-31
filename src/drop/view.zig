//! RediDrop's two panes share one widget tree. Only the drop pattern,
//! phone illustration and live invitation need Cairo artwork.
const std = @import("std");
const kit = @import("app_kit");
const c = kit.c;
const ui = kit.ui;
const cairo = ui.cairo;
const tr = kit.i18n.tr;
const form = @import("../utility.zig");
const style = @import("../utility_style.zig");
const put = style.put;
const number = style.number;
const box = form.box;
const Rect = form.Rect;
const Panel = form.Panel;
const App = @import("app.zig").App;
const transport = @import("transport.zig");
const net = transport.net;

const margin = 18;
const toolbar = 46;
const footer = 36;

fn title(panel: *Panel, area: Rect, label: []const u8, factor: f32, centered: bool) void {
    var part = style.text(area, label, ui.theme.global.window_fg, true);
    part.kind.text.font_size = cairo.headingSize() * factor;
    part.kind.text.centered = centered;
    put(panel, part);
}

fn online(x: f32, y: f32) Panel.Part {
    const theme = ui.theme.global;
    const color = theme.success orelse theme.app_git_added;
    return style.rect(box(x, y - 4.5, 9, 9), color, color, 5);
}

pub fn main(self: *App, panel: *Panel) void {
    const theme = ui.theme.global;
    const fg = theme.window_fg;
    const bottom = panel.h - footer;
    const split = @floor(panel.w * 0.56);
    const right = panel.w - margin;
    const ready = self.job == null and self.chooser == null;
    panel.visual(box(0, 0, panel.w, toolbar), .{ .rect = .{ .color = theme.app_toolbar } });
    style.line(panel, box(0, toolbar - 1, panel.w, 1));
    style.line(panel, box(split, toolbar, 1, bottom - toolbar));
    put(panel, style.icon(margin, toolbar / 2, 23, .display, fg));
    put(panel, online(37, 29));
    const address = panel.translated(tr("This computer  ·  {address}"), .{ .address = self.address(panel) });
    const width = @min(right - 394, @ceil(ui.text.measureWidthF(address, .manrope_bold, cairo.textSize(), 1) catch 260) + 6);
    put(panel, style.text(box(56, 0, width, toolbar), address, fg, true));
    panel.button(box(56 + width, 7, 32, 32), "copy-address", "", .{ .icon = .copy, .ghost = true });
    panel.button(box(right - 309, 7, 140, 32), "inbox", tr("Open inbox"), .{ .icon = .folder });
    panel.button(box(right - 160, 7, 111, 32), "history", tr("History"), .{ .icon = .clock, .enabled = ready });
    panel.button(box(right - 40, 7, 40, 32), "settings", "", .{ .icon = .settings, .enabled = ready });

    self.phone_card = null;
    outgoing(self, panel, split - 2 * margin, bottom - margin, ready);
    const x = split + margin;
    const w = right - x;
    if (self.qr.width != 0) {
        panel.button(box(x, 58, w, 38), "phone", tr("Stop sharing with phone"), .{ .primary = true });
        self.phone(panel, x, w);
    } else nearby(self, panel, x, w, bottom - margin, ready);

    panel.inline_status = true;
    panel.visual(box(0, bottom, panel.w, footer), .{ .rect = .{ .color = theme.app_toolbar } });
    style.line(panel, box(0, bottom, panel.w, 1));
    put(panel, style.icon(margin, bottom + footer / 2, 17, .folder, fg));
    const message = if (panel.status.len > 0) panel.status.get() else panel.translated(tr("Inbox     {folder}"), .{ .folder = self.service.inbox.? });
    put(panel, style.text(box(46, bottom, panel.w - 230, footer), message, fg, false));
    panel.button(box(right - 154, bottom + 3, 162, footer - 6), "trusted", tr("Trusted devices"), .{ .icon = .shield, .ghost = true, .enabled = ready });
}

fn outgoing(self: *App, panel: *Panel, w: f32, bottom: f32, ready: bool) void {
    const x = margin;
    title(panel, box(x, toolbar + 10, w, 36), tr("Send items"), 2.15, false);
    const h = @min(280, @floor((bottom - 96) * 0.405));
    self.zone = box(x, 101, w, h);
    const y = self.zone.y + h;
    const center = x + w / 2;
    if (self.entry == .none) {
        const side = @min(170, h - 53);
        const top = @floor((self.zone.y + y - side - 66) / 2);
        if (self.artwork) |image| {
            panel.visual(box(@round(center - side / 2), top, side, side), .{ .image = .{ .pixels = image.pixels, .width = image.width, .height = image.height } });
        } else put(panel, style.icon(center - 28, top + side / 2, 56, .folder, style.accent()));
        title(panel, box(x, top + side - 8, w, 28), tr("Drop files here"), 1.78, true);
        const links = top + side + 20;
        panel.button(box(center - 136, links, 118, 30), "browse", tr("Browse files"), .{ .ghost = true, .enabled = ready });
        var join = style.text(box(center - 18, links, 36, 30), tr("or"), style.muted(), false);
        join.kind.text.centered = true;
        put(panel, join);
        panel.button(box(center + 18, links, 118, 30), "enter-path", tr("Enter path"), .{ .ghost = true, .enabled = ready });
    } else {
        const path = self.entry == .path;
        const value = if (path) self.path.get() else self.text.get();
        const mid = @floor(self.zone.y + h / 2);
        title(panel, box(x + 18, mid - 44, w - 75, 32), if (path) tr("Enter path") else tr("Text or URL"), 1.6, false);
        panel.button(box(x + w - 46, mid - 44, 32, 32), "close-entry", "", .{ .icon = .close, .ghost = true });
        panel.field(box(x + 18, mid, w - 128, 36), if (path) "path" else "text", value, if (path) tr("File path") else tr("Text or URL"));
        panel.button(box(x + w - 100, mid, 82, 36), if (path) "add" else "add-text", tr("Add"), .{ .enabled = ready and value.len > 0, .primary = true });
    }
    const half = @floor((w - 10) / 2);
    panel.button(box(x, y + 13, half, 36), "enter-text", tr("Text or URL"), .{ .icon = .link, .enabled = ready, .selected = self.entry == .text });
    panel.button(box(x + half + 10, y + 13, w - half - 10, 36), "clipboard", tr("Paste from clipboard"), .{ .icon = .paste, .enabled = ready });
    queue(self, panel, box(x, y + 66, w, bottom - y - 66), ready);
}

fn pages(panel: *Panel, comptime prefix: []const u8, x: f32, y: f32, start: usize, end: usize, count: usize) void {
    panel.button(box(x, y, 31, 29), prefix ++ "-prev", "", .{ .icon = .chevron_left, .enabled = start > 0 });
    panel.button(box(x + 36, y, 31, 29), prefix ++ "-next", "", .{ .icon = .chevron_right, .enabled = end < count });
}

fn queue(self: *App, panel: *Panel, area: Rect, ready: bool) void {
    const theme = ui.theme.global;
    const x = area.x;
    const y = area.y;
    const right = area.x + area.w;
    const count = panel.translated(tr("Queue  ·  {count} / {limit}"), .{ .count = self.count, .limit = net.RD_MAX_ITEMS });
    title(panel, box(x, y, area.w - 168, 29), count, 1.4, false);
    panel.button(box(right - 88, y, 88, 29), "clear", tr("Clear all"), .{ .enabled = ready and self.count != 0, .size = .sm });
    const top = y + 38;
    const height = area.h - 38;
    const row_h = std.math.clamp(@floor(height / 3), 34, 46);
    self.item_page = @min(28, @as(usize, @intFromFloat(@max(1, @floor(height / row_h)))));
    self.item_start = @min(self.item_start, self.count -| self.item_page);
    const end = @min(self.count, self.item_start + self.item_page);
    if (self.count > self.item_page) pages(panel, "items", right - 164, y, self.item_start, end, self.count);
    const list_h = row_h * number(@max(1, end - self.item_start));
    put(panel, style.rect(box(x, top, area.w, list_h), style.fade(theme.app_item, 0.26), theme.app_divider, 8));
    if (self.count == 0) put(panel, style.text(box(x + 16, top, area.w - 32, row_h), tr("No items queued"), style.muted(), false));
    for (self.items[self.item_start..end], 0..) |*item, i| {
        const cy = top + (number(i) + 0.5) * row_h;
        if (i > 0) style.line(panel, box(x + 6, cy - row_h / 2, area.w - 12, 1));
        const link = std.mem.sliceTo(&item.link, 0);
        const name = std.mem.sliceTo(&item.name, 0);
        const icon: ui.layout.IconId = if (link.len > 0) .link else fileIcon(name);
        const color = switch (icon) {
            .link => theme.info orelse theme.accent_3,
            .archive => theme.accent_2,
            .picture => style.accent(),
            else => theme.window_fg,
        };
        const badge_h = @min(28, row_h - 8);
        put(panel, style.badge(box(x + 14, cy - badge_h / 2, 42, badge_h), color));
        put(panel, style.icon(x + 25, cy, 20, icon, color));
        put(panel, style.text(box(x + 70, cy - 14, area.w - 206, 28), if (link.len > 0) link else name, theme.window_fg, true));
        var bytes: [32]u8 = undefined;
        const size = if (link.len > 0) tr("Link") else panel.fmt("{s}", .{ui.value_format.formatSize(@intCast(item.size), &bytes)});
        var detail = style.detail(box(right - 127, cy - 14, 73, 28), size);
        detail.kind.text.right_aligned = true;
        put(panel, detail);
        panel.button(box(right - 40, cy - 15, 30, 30), panel.fmt("unqueue-{d}", .{self.item_start + i}), "", .{ .ghost = true, .icon = .close, .enabled = ready });
    }
}

fn fileIcon(name: []const u8) ui.layout.IconId {
    const mime = @import("../files/worker_scan.zig").mimeIcon(name, false, false, false);
    if (form.eq(mime, "image-x-generic")) return .picture;
    if (form.eq(mime, "package-x-generic")) return .archive;
    if (form.eq(mime, "audio-x-generic")) return .music;
    if (form.eq(mime, "video-x-generic")) return .play;
    return .document;
}

fn nearby(self: *App, panel: *Panel, x: f32, w: f32, bottom: f32, ready: bool) void {
    const theme = ui.theme.global;
    const right = x + w;
    const count = self.service.count;
    const top = 130;
    const card_h = @min(178, @floor((bottom - top) * 0.408));
    const card_y = bottom - card_h - @min(20, @max(0, bottom - 500) * 0.3);
    const send_y = card_y - 81;
    const stride = std.math.clamp(@floor((send_y - top - 4) / 2), 58, 72);
    self.peer_page = @min(12, @as(usize, @intFromFloat(@max(1, @floor((send_y - top - 4) / stride)))));
    self.peer_start = @min(self.peer_start, count -| self.peer_page);
    const end = @min(count, self.peer_start + self.peer_page);
    const paging = count > self.peer_page;
    title(panel, box(x, toolbar + 10, w - 45, 36), tr("Nearby computers"), if (w < 350) 1.65 else 1.9, false);
    panel.button(box(right - 36, toolbar + 12, 36, 31), "refresh", "", .{ .icon = .refresh });
    const hint = if (paging) panel.translated(tr("Computers {first}–{last} of {count}"), .{ .first = self.peer_start + 1, .last = end, .count = count }) else if (w < 350) tr("Choose a computer or drop files onto it.") else tr("Choose a computer or drop files directly onto it.");
    put(panel, style.text(box(x, 91, if (paging) w - 78 else w, 25), hint, theme.window_fg, false));
    if (paging) pages(panel, "peers", right - 67, 94, self.peer_start, end, count);

    if (count == 0) {
        const center = (top + send_y - 8) / 2;
        put(panel, style.icon(x + w / 2 - 16, center - 26, 32, .display, style.muted()));
        title(panel, box(x, center - 3, w, 26), if (self.service.beacon < 0) tr("Discovery unavailable") else tr("No computers nearby"), 1.28, true);
        var help = style.text(box(x, center + 22, w, 24), tr("Open RediDrop on the same network."), style.muted(), false);
        help.kind.text.centered = true;
        put(panel, help);
    }
    for (self.service.peers[self.peer_start..end], 0..) |*peer, i| {
        device(self, panel, peer, box(x, top + number(i) * stride, w, stride - 9), ready);
    }
    const target = self.selectedPeer();
    const sending = self.job != null;
    const label = if (sending) tr("Cancel transfer") else if (target) |peer| blk: {
        // Buttons interpret underscores as keyboard mnemonics.
        const name = deviceLabel(self, panel, peer);
        const escaped = std.mem.replaceOwned(u8, panel.arena.allocator(), name, "_", "__") catch name;
        break :blk panel.translated(tr("Send to {device}"), .{ .device = escaped });
    } else tr("Send");
    panel.button(box(x, send_y, w, 41), if (sending) "cancel-send" else "send", label, .{
        .icon = if (sending) .close else .send,
        .primary = true,
        .enabled = sending or (ready and target != null and self.count > 0),
        .size = .lg,
    });
    style.line(panel, box(x, card_y - 20, w, 1));
    const card = box(x, card_y, w, card_h);
    self.phone_card = card;
    const art = phoneArea(card);
    const content = art.x + art.w;
    const room = right - content - 12;
    const mid = @floor(card.y + card.h / 2);
    title(panel, box(content, mid - 58, room, 30), tr("Share with phone"), if (room < 210) 1.45 else 1.67, false);
    var hint_text = style.text(box(content, mid - 24, room, 36), tr("Scan a QR code on the same network."), theme.window_fg, false);
    hint_text.kind.text.font_size = cairo.statusSize();
    hint_text.kind.text.wrap = true;
    put(panel, hint_text);
    panel.button(box(content, mid + 21, room, 36), "phone", tr("Show QR code"), .{ .icon = .qr_code, .enabled = ready });
    put(panel, style.icon(art.x + art.w / 2 - 21, mid + 2, 42, .qr_code, style.accent()));
}

fn deviceLabel(self: *App, panel: *Panel, peer: *const transport.Peer) []const u8 {
    const name = std.mem.sliceTo(&peer.name, 0);
    for (self.service.peers[0..self.service.count]) |*other| {
        if (other != peer and std.mem.eql(u8, &other.pin, &peer.pin))
            return panel.fmt("{s}:{d} · {s}", .{ std.mem.sliceTo(&peer.address, 0), peer.port, name });
    }
    return name;
}

fn device(self: *App, panel: *Panel, peer: *transport.Peer, area: Rect, ready: bool) void {
    const theme = ui.theme.global;
    const fg = theme.window_fg;
    const trusted = net.rd_trusted(self.service.engine, &peer.pin);
    const selected = trusted and self.selectedPeer() == peer;
    const accent = style.accent();
    const x = area.x;
    const cy = area.y + area.h / 2;
    const right = x + area.w;
    const label = deviceLabel(self, panel, peer);
    const side = @min(41, area.h - 12);
    const tint = if (selected) accent else theme.window_fg;
    var name = style.text(box(x + 70, cy - 24, area.w - 117, 25), label, fg, true);
    name.kind.text.font_size = cairo.textSize() * 1.15;
    const marker = style.rect(box(right - 36, cy - 10, 20, 20), if (selected) accent else style.fade(fg, 0), if (selected) accent else style.muted(), 10);
    const info = if (trusted) tr("Trusted") else tr("Pair");
    const parts = [_]Panel.Part{
        style.badge(box(x + 14, cy - side / 2, side, side), style.fade(tint, 0.55)),
        style.icon(x + 14 + (side - 25) / 2, cy, 25, .display, fg),
        name,
        online(x + 70, cy + 11),
        style.detail(box(x + 86, cy + 1, 54, 20), tr("Online")),
        style.rect(box(x + 143, cy + 5, 1, 12), theme.app_divider, theme.app_divider, 0),
        style.icon(x + 158, cy + 11, 14, if (trusted) .shield else .plus, style.muted()),
        style.detail(box(x + 179, cy + 1, area.w - 224, 20), info),
        marker,
        style.icon(right - 33, cy, 14, .checkmark, ui.theme.shellPalette().on_accent),
    };
    var key: [96]u8 = undefined;
    panel.row(area, panel.fmt("device-{s}", .{peer.key(&key)}), selected, parts[0..if (selected) parts.len else parts.len - 1]);
    const row = &panel.widgets[panel.count - 1].kind.row;
    row.state = if (ready) .idle else .disabled;
    row.background = style.rect(area, style.fade(theme.app_item, 0.55), theme.app_divider, 8).kind.rect;
    row.hover_background = style.rect(area, if (selected) style.fade(accent, 0.14) else theme.app_item_hover, accent, 8).kind.rect;
}

pub fn settings(self: *App, panel: *Panel) void {
    const w = panel.w - 72;
    title(panel, box(36, 28, w - 140, 40), tr("Settings"), 2, false);
    panel.button(box(panel.w - 140, 28, 104, 36), "done", tr("Cancel"), .{});
    panel.label(box(36, 94, w, 30), tr("Computer name on this network"), .heading);
    panel.field(box(36, 134, w - 128, 36), "device-name", self.device_name.get(), tr("Computer name"));
    panel.button(box(panel.w - 152, 134, 116, 36), "save-name", tr("Save"), .{ .primary = true, .enabled = self.device_name.len != 0 });
    panel.label(box(36, 178, w, 26), tr("The name applies until you close RediDrop."), .body);
    panel.label(box(36, 246, w, 30), tr("This computer’s SHA-256 fingerprint"), .heading);
    panel.label(box(36, 284, w, 30), self.service.fingerprint(), .body);
    panel.label(box(36, 340, w, 30), tr("Inbox"), .heading);
    panel.label(box(36, 376, w, 30), self.service.inbox.?, .body);
}

pub fn history(self: *App, panel: *Panel) void {
    const w = panel.w - 2 * margin;
    title(panel, box(margin, 15, w - 150, 37), tr("Transfer history"), 2, false);
    panel.button(box(panel.w - 126, 16, 108, 36), "done", tr("Done"), .{ .primary = true });
    panel.label(box(margin, 58, w, 30), tr("Recent transfers in this session"), .body);
    self.history_page = @min(self.history.len, @as(usize, @intFromFloat(@floor((panel.h - 162) / 44))));
    self.history_start = @min(self.history_start, self.history_count -| self.history_page);
    const end = @min(self.history_count, self.history_start + self.history_page);
    if (end == 0) panel.label(box(margin, 110, w, 30), tr("No transfers yet"), .body);
    for (self.history_start..end, 0..) |index, i| {
        const message = &self.history[(self.history_head + index) % self.history.len];
        const y = 100 + number(i) * 44;
        style.line(panel, box(margin, y, w, 1));
        panel.label(box(margin, y, w, 44), message.get(), .body);
    }
    if (self.history_count > self.history_page) pages(panel, "history", margin, panel.h - 62, self.history_start, end, self.history_count);
}

fn phoneArea(card: Rect) Rect {
    return box(card.x, card.y, @floor(card.w * 0.4), card.h);
}

pub fn paint(self: *App, cr: *c.cairo_t) void {
    const zone = self.zone;
    const theme = ui.theme.global;
    const accent = style.accent();
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    if (cairo.clipTouches(cr, zone)) {
        cairo.roundedPath(cr, zone.x, zone.y, zone.w, zone.h, 10);
        cairo.setSource(cr, style.fade(theme.app_item, 0.2));
        c.cairo_fill_preserve(cr);
        c.cairo_set_line_width(cr, 1.4);
        c.cairo_set_dash(cr, &[_]f64{ 5, 3 }, 2, 0);
        cairo.setSource(cr, accent);
        c.cairo_stroke(cr);
        c.cairo_set_dash(cr, null, 0, 0);
        if (self.entry == .none) {
            cairo.setSource(cr, style.fade(theme.window_fg, 0.18));
            var y = zone.y + 12;
            while (y < zone.y + zone.h - 7) : (y += 13) {
                var x = zone.x + 12;
                while (x < zone.x + zone.w - 7) : (x += 13) c.cairo_rectangle(cr, x, y, 1.2, 1.2);
            }
            c.cairo_fill(cr);
        }
    }
    const card = self.phone_card orelse return;
    const art = phoneArea(card);
    const x = art.x + art.w / 2;
    const y = @floor(art.y + art.h / 2);
    const h = @min(120, art.h - 30, art.w * 0.80);
    const w = h * 0.54;
    cairo.roundedPath(cr, art.x, art.y, card.w, art.h, 8);
    cairo.setSource(cr, style.fade(theme.app_item, 0.46));
    c.cairo_fill_preserve(cr);
    c.cairo_set_line_width(cr, 1);
    cairo.setSource(cr, theme.app_divider);
    c.cairo_stroke(cr);
    c.cairo_set_line_width(cr, 2);
    c.cairo_set_line_cap(cr, c.CAIRO_LINE_CAP_ROUND);
    // Keep the radio waves outside the handset on narrow cards too.
    c.cairo_save(cr);
    c.cairo_rectangle(cr, art.x, art.y, (art.w - w) / 2 - 3, art.h);
    c.cairo_rectangle(cr, x + w / 2 + 3, art.y, (art.w - w) / 2 - 3, art.h);
    c.cairo_clip(cr);
    const waves = c.cairo_pattern_create_linear(x, y - h * 0.41, x, y + h * 0.41);
    defer c.cairo_pattern_destroy(waves);
    for ([_]f32{ 0, 0.5, 1 }) |stop| {
        c.cairo_pattern_add_color_stop_rgba(waves, stop, accent[0], accent[1], accent[2], if (stop == 0.5) accent[3] else 0);
    }
    c.cairo_set_source(cr, waves);
    const gap = @min(12, (art.w - w - 20) / 6);
    for (1..4) |i| {
        const radius = w / 2 + number(i) * gap;
        c.cairo_arc(cr, x, y, radius, -0.86, 0.86);
        c.cairo_new_sub_path(cr);
        c.cairo_arc(cr, x, y, radius, std.math.pi - 0.86, std.math.pi + 0.86);
        c.cairo_stroke(cr);
    }
    c.cairo_restore(cr);
    cairo.roundedPath(cr, x - w / 2, y - h / 2, w, h, 10);
    cairo.setSource(cr, style.fade(accent, 0.07));
    c.cairo_fill_preserve(cr);
    cairo.setSource(cr, theme.window_fg);
    c.cairo_move_to(cr, x - 6, y - h / 2 + 8);
    c.cairo_line_to(cr, x + 6, y - h / 2 + 8);
    c.cairo_stroke(cr);
}
