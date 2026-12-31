const std = @import("std");
const kit = @import("app_kit");
const ui = kit.ui;
const c = kit.c;
const platform = @import("platform");
const transport = @import("transport.zig");
const net = transport.net;
const form = @import("../utility.zig");
const Panel = form.Panel;
const Chooser = @import("../files/chooser_client.zig").Chooser;
const png = @import("../png.zig");
const view = @import("view.zig");
const eq = form.eq;
const box = form.box;
const tr = kit.i18n.tr;
const a = std.heap.c_allocator;

const Job = struct {
    worker: form.Worker = .{},
    peer: transport.Peer,
    engine: *net.rd_engine,
    network: net.rd_network,
    first: usize,
    sent: usize = 0,
    result: net.rd_result = net.RD_FAILED,

    fn send(self: *Job) void {
        self.result = net.rd_send(self.engine, &self.network, &self.peer.address, self.peer.port, &self.peer.pin, self.first, &self.sent);
    }

    fn finish(self: *Job, panel: ?*Panel) void {
        self.worker.finish();
        defer a.destroy(self);
        const target = panel orelse return;
        transport.check(self.result) catch |err| {
            target.message(tr("Sent {count} · {reason}"), .{ .count = self.sent, .reason = App.explain(err) });
            return;
        };
        target.message(tr("Sent to {device} · {count}"), .{ .count = self.sent, .device = std.mem.sliceTo(&self.peer.name, 0) });
    }
};

const Qr = struct {
    modules: [net.RD_QR_WIDTH * net.RD_QR_WIDTH]u8 = undefined,
    width: usize = 0,
    area: form.Rect = undefined,

    fn refresh(self: *Qr, service: *transport.Service) void {
        std.crypto.secureZero(u8, &self.modules);
        self.width = if (service.expires > 0) @intCast(net.rd_qr(&service.url, &self.modules)) else 0;
    }

    fn luma(color: [4]f32) f32 {
        return 0.2126 * color[0] + 0.7152 * color[1] + 0.0722 * color[2];
    }

    fn paint(self: *const Qr, cr: *c.cairo_t) void {
        if (self.width == 0) return;
        const palette = ui.theme.global;
        var paper = palette.app_bg;
        var ink = palette.window_fg;
        if (luma(paper) < luma(ink)) std.mem.swap([4]f32, &paper, &ink);
        paper[3] = 1;
        ink[3] = 1;
        const quiet_zone = 4;
        const count: f64 = @floatFromInt(self.width + 2 * quiet_zone);
        const scale = ui.cairo.scaleOf(cr);
        const step = @floor(self.area.w * scale / count) / scale;
        const size = count * step;
        const x = @round((self.area.x + (self.area.w - size) / 2) * scale) / scale;
        const y = @round((self.area.y + (self.area.h - size) / 2) * scale) / scale;
        c.cairo_save(cr);
        defer c.cairo_restore(cr);
        c.cairo_set_antialias(cr, c.CAIRO_ANTIALIAS_NONE);
        ui.cairo.setSource(cr, paper);
        c.cairo_rectangle(cr, x, y, size, size);
        c.cairo_fill(cr);
        ui.cairo.setSource(cr, ink);
        for (self.modules[0 .. self.width * self.width], 0..) |dark, index| {
            if (dark == 0) continue;
            const col: f64 = @floatFromInt(index % self.width + quiet_zone);
            const row: f64 = @floatFromInt(index / self.width + quiet_zone);
            c.cairo_rectangle(cr, x + col * step, y + row * step, step, step);
        }
        c.cairo_fill(cr);
    }
};

pub const App = struct {
    pub const title = "RediDrop";
    pub fn explain(err: anyerror) []const u8 {
        return switch (err) {
            error.InvalidDeviceName => tr("Enter a name of 1 to 63 bytes without control characters."),
            error.DiscoveryUnavailable => tr("Discovery unavailable on this network"),
            error.DeviceLeft => tr("That computer is no longer nearby."),
            error.ChooserFailed => tr("Could not open the file chooser."),
            error.FileExceeds4GiB => tr("Choose a file no larger than 4 GiB."),
            error.QueueFull => tr("The queue holds up to 64 items."),
            error.PairOnOtherDevice => tr("Pair this computer on the receiving device first."),
            error.CertificateMismatch => tr("The certificate changed. Check both fingerprints before pairing again."),
            error.CannotConnect => tr("Could not connect to the other computer."),
            error.AddFilesFirst => tr("Add a file or clipboard item first."),
            error.ClipboardUnavailable => tr("No supported text or image was available on the clipboard."),
            error.FileChanged => tr("The file changed. Add it again before sending."),
            error.TransferCanceled => tr("Transfer canceled"),
            error.TransferFailed => tr("Transfer failed. Check pairing, connection, and receiver storage."),
            error.InvalidFilename => tr("The filename cannot be transferred."),
            else => @errorName(err),
        };
    }

    pub const options: kit.window.Options = .{ .app_id = "rediwm-drop", .default_width = 980, .default_height = 620, .min_width = 780, .min_height = 540 };
    service: *transport.Service,
    path: form.Text = .{},
    text: form.Text = .{},
    items: [net.RD_MAX_ITEMS]transport.Item = undefined,
    count: usize = 0,
    item_start: usize = 0,
    peer_start: usize = 0,
    item_page: usize = 0,
    peer_page: usize = 0,
    verify: ?transport.Peer = null,
    page: enum { main, trusted, history, settings } = .main,
    entry: enum { none, path, text } = .none,
    device_name: form.Text = .{},
    selected: ?u64 = null,
    chooser: ?Chooser = null,
    artwork: ?png.Image = null,
    zone: form.Rect = undefined,
    phone_card: ?form.Rect = null,
    history: [32]form.Text = undefined,
    history_count: usize = 0,
    history_head: usize = 0,
    history_start: usize = 0,
    history_page: usize = 0,
    trusted: std.ArrayList(transport.Pin) = .empty,
    trusted_start: usize = 0,
    trusted_page: usize = 0,
    job: ?*Job = null,
    children: platform.child.Set = .{},
    qr: Qr = .{},

    pub fn init(service: *transport.Service) App {
        var self = App{ .service = service, .artwork = png.decode(a, @embedFile("drop-files.png")) catch null };
        self.refresh();
        return self;
    }
    pub fn deinit(self: *App) void {
        if (self.job) |job| {
            net.rd_cancel(self.service.engine);
            job.finish(null);
        }
        if (self.chooser) |*dialog| dialog.deinit(self.service.io);
        if (self.artwork) |image| image.deinit(a);
        self.children.deinit(a);
        self.trusted.deinit(a);
        std.crypto.secureZero(u8, &self.qr.modules);
    }
    fn refresh(self: *App) void {
        self.count = net.rd_items(self.service.engine, &self.items);
        self.qr.refresh(self.service);
    }

    pub fn pollFds(self: *App, fds: []c.struct_pollfd) usize {
        fds[slot.discovery] = .{ .fd = self.service.beacon, .events = c.POLLIN };
        fds[slot.received] = .{ .fd = self.service.wake, .events = c.POLLIN };
        fds[slot.sent] = .{ .fd = if (self.job) |job| job.worker.fd else -1, .events = c.POLLIN };
        fds[slot.children] = .{ .fd = self.children.fd, .events = c.POLLIN };
        fds[slot.chooser] = .{ .fd = if (self.chooser) |dialog| dialog.handle.fd else -1, .events = c.POLLIN };
        return 5;
    }
    const slot = struct {
        const discovery = 0;
        const received = 1;
        const sent = 2;
        const children = 3;
        const chooser = 4;
    };
    pub fn timeoutMs(self: *App, now: i64) ?i64 {
        return self.service.timeout(now);
    }
    pub fn pollReady(self: *App, panel: *Panel, fds: []const c.struct_pollfd) bool {
        const now = platform.clock.monotonicMs();
        if (fds[slot.children].revents != 0) while (self.children.next() != null) {};
        var changed = self.service.tick(now);
        if (changed) {
            self.qr.refresh(self.service);
            if (self.selectedPeer() == null) self.selected = null;
        }
        if (fds[slot.discovery].revents != 0 and self.service.readBeacons(now)) changed = true;
        if (fds[slot.received].revents != 0) {
            platform.wake.drain(self.service.wake);
            var item: transport.Item = undefined;
            while (net.rd_received(self.service.engine, &item)) {
                panel.message(tr("Received {name} in {folder}"), .{ .name = std.mem.sliceTo(&item.name, 0), .folder = self.service.inbox.? });
                self.record(panel);
                changed = true;
            }
        }
        if (fds[slot.chooser].revents != 0) {
            self.readChoice(panel) catch |err| panel.report(App, err);
            changed = true;
        }
        if (fds[slot.sent].revents != 0) {
            if (self.job) |job| {
                job.finish(panel);
                self.record(panel);
            }
            self.job = null;
            changed = true;
        }
        return changed;
    }

    fn record(self: *App, panel: *Panel) void {
        self.history_count = @min(self.history_count + 1, self.history.len);
        self.history_head = (self.history_head + self.history.len - 1) % self.history.len;
        self.history[self.history_head] = panel.status;
        self.history_start = 0;
    }

    fn readChoice(self: *App, panel: *Panel) !void {
        const dialog = if (self.chooser) |*value| value else return;
        defer {
            dialog.deinit(self.service.io);
            self.chooser = null;
        }
        const result = try dialog.take(self.service.io);
        defer result.deinit();
        if (result.value.paths.len > 0) try self.receive(panel, 0, result.value.paths);
    }

    pub fn selectedPeer(self: *App) ?*transport.Peer {
        return self.service.peerById(self.selected orelse return null);
    }

    fn send(self: *App, panel: *Panel, peer: *const transport.Peer, first: usize) !void {
        if (self.job != null) return error.AlreadySending;
        if (!net.rd_trusted(self.service.engine, &peer.pin)) {
            self.verify = peer.*;
            return;
        }
        if (first >= self.count) return error.AddFilesFirst;
        const job = try a.create(Job);
        errdefer a.destroy(job);
        job.* = .{ .peer = peer.*, .engine = self.service.engine, .network = self.service.network, .first = first };
        // Reset a late cancellation before starting, never after spawning:
        // an immediate Cancel must also reach a worker that has not run yet.
        net.rd_prepare_send(self.service.engine);
        try job.worker.start(Job.send, .{job});
        self.job = job;
        panel.message(tr("Sending to {device} · {count}"), .{ .count = self.count - first, .device = std.mem.sliceTo(&peer.name, 0) });
    }

    pub fn edit(self: *App, id: []const u8, value: []const u8) !void {
        if (eq(id, "device-name")) try self.device_name.set(value);
        if (eq(id, "path")) try self.path.set(value) else if (eq(id, "text")) try self.text.set(value);
    }

    pub fn paste(self: *App, panel: *Panel, mime: []const u8, bytes: []const u8) !void {
        if (self.busy()) return error.Busy;
        try self.service.addData(mime, bytes);
        self.refresh();
        self.item_start = self.count -| self.item_page;
        panel.message(tr("Added clipboard to the queue"), .{});
    }

    pub fn dropTarget(self: *App, target: ?[]const u8) ?u64 {
        if (self.busy()) return null;
        if (target) |id| {
            if (form.suffix(id, "device-")) |key| return (self.service.peerByKey(key) orelse return null).id();
        }
        return 0;
    }

    pub fn receive(self: *App, panel: *Panel, token: u64, paths: []const []const u8) !void {
        if (self.job != null or self.verify != null or self.page != .main) return error.Busy;
        const previous = self.count;
        errdefer {
            net.rd_truncate(self.service.engine, previous);
            self.refresh();
        }
        for (paths) |path| try self.service.addFile(path);
        self.refresh();
        self.item_start = self.count -| self.item_page;
        if (token != 0) {
            const peer = self.service.peerById(token) orelse return error.DeviceLeft;
            try self.send(panel, peer, previous);
            self.selected = peer.id();
            return;
        }
        panel.message(tr("Files added · {count}"), .{ .count = paths.len });
    }

    fn busy(self: *App) bool {
        return self.job != null or self.verify != null or self.page != .main or self.chooser != null;
    }

    pub fn keyAction(self: *App, sym: u32, _: bool) ?[]const u8 {
        if (sym == c.XKB_KEY_Escape) {
            if (self.verify != null) return "cancel";
            if (self.page != .main) return "done";
            if (self.entry != .none) return "close-entry";
        }
        return null;
    }

    pub fn submit(self: *App) []const u8 {
        if (self.page == .settings) return "save-name";
        return if (self.entry == .path) "add" else "add-text";
    }

    pub fn action(self: *App, panel: *Panel, id: []const u8) !void {
        panel.status.len = 0;
        if (self.verify) |*peer| {
            if (eq(id, "trust")) {
                if (!net.rd_trust(self.service.engine, &peer.pin, true)) return error.CannotSaveTrust;
                self.selected = peer.id();
                panel.message(tr("Paired locally. Confirm on the other computer before sending."), .{});
            }
            self.verify = null;
            return;
        }
        if (eq(id, "done")) {
            self.page = .main;
            return;
        }
        if (eq(id, "history")) {
            self.page = .history;
            self.history_start = 0;
            return;
        }
        if (self.page == .history) {
            if (eq(id, "history-prev")) self.history_start -|= self.history_page;
            if (eq(id, "history-next")) self.history_start += self.history_page;
            return;
        }
        if (eq(id, "settings")) {
            try self.device_name.set(std.mem.sliceTo(&self.service.name, 0));
            self.page = .settings;
            return;
        }
        if (eq(id, "save-name")) {
            try self.service.rename(std.mem.trim(u8, self.device_name.get(), " "));
            self.page = .main;
            return;
        }
        if (eq(id, "copy-address")) {
            panel.copy = self.address(panel);
            panel.message(tr("Address copied"), .{});
            return;
        }
        if (eq(id, "refresh")) {
            try self.service.rediscover();
            panel.message(tr("Looking for nearby computers…"), .{});
            return;
        }
        if (eq(id, "inbox")) {
            var buffer: [platform.exe.max_path]u8 = undefined;
            const scope = @import("../files/terminal/links.zig").scopes(self.service.env);
            const inbox = self.service.inbox.?;
            return @import("../files/terminal/external.zig").spawn(a, self.service.io, &self.children, scope, inbox, &.{ platform.exe.siblingOrName(&buffer, "rediwm-files"), inbox });
        }
        if (eq(id, "trusted")) {
            try self.service.trustedPins(&self.trusted);
            self.page = .trusted;
            self.trusted_start = 0;
            return;
        }
        if (self.page == .trusted) {
            if (eq(id, "trusted-prev")) self.trusted_start -|= self.trusted_page;
            if (eq(id, "trusted-next")) self.trusted_start += self.trusted_page;
            if (form.suffix(id, "remove-trust-")) |raw| {
                const pin = try transport.pinFrom(raw);
                if (!net.rd_trust(self.service.engine, &pin, false)) return error.CannotRemoveTrust;
                if (self.selectedPeer()) |selected| if (eq(&selected.pin, raw)) {
                    self.selected = null;
                };
                try self.service.trustedPins(&self.trusted);
                panel.message(tr("Removed trust for this computer"), .{});
            }
            return;
        }
        if (eq(id, "cancel-send")) {
            net.rd_cancel(self.service.engine);
            return;
        }
        if (form.suffix(id, "device-")) |key| {
            const peer = self.service.peerByKey(key) orelse return error.DeviceLeft;
            if (net.rd_trusted(self.service.engine, &peer.pin)) {
                self.selected = peer.id();
            } else self.verify = peer.*;
            return;
        }
        if (eq(id, "send")) return self.send(panel, self.selectedPeer() orelse return error.DeviceLeft, 0);
        if (eq(id, "browse")) {
            if (self.busy()) return error.Busy;
            self.chooser = try Chooser.open(self.service.io, .{ .multiple = true, .title = tr("Browse files"), .accept_label = tr("Add") });
            return;
        }
        if (eq(id, "enter-path") or eq(id, "enter-text") or eq(id, "close-entry")) {
            self.entry = if (eq(id, "close-entry")) .none else if (eq(id, "enter-path")) .path else .text;
            panel.focus_after = switch (self.entry) {
                .path => "path",
                .text => "text",
                .none => null,
            };
            return;
        }
        if (eq(id, "phone")) {
            if (self.job != null) return error.AlreadySending;
            if (self.service.expires > 0) self.service.stopShare() else try self.service.share();
            self.qr.refresh(self.service);
            if (self.service.expires > 0 and self.qr.width == 0) {
                self.service.stopShare();
                return error.CannotCreateQr;
            }
        } else if (eq(id, "items-next")) {
            self.item_start += self.item_page;
        } else if (eq(id, "items-prev")) {
            self.item_start -|= self.item_page;
        } else if (eq(id, "peers-next")) {
            self.peer_start += self.peer_page;
        } else if (eq(id, "peers-prev")) {
            self.peer_start -|= self.peer_page;
        } else try self.queueAction(panel, id);
    }

    fn queueAction(self: *App, panel: *Panel, id: []const u8) !void {
        if (self.busy()) return error.Busy;
        if (eq(id, "add")) {
            try self.service.addFile(self.path.get());
            self.path.len = 0;
            self.entry = .none;
        } else if (eq(id, "add-text")) {
            try self.service.addData("text/plain", self.text.get());
            self.text.len = 0;
            self.entry = .none;
        } else if (form.indexOf(id, "unqueue-")) |index| {
            net.rd_remove(self.service.engine, index);
            self.service.stopShare();
        } else if (eq(id, "clear")) {
            net.rd_truncate(self.service.engine, 0);
            self.service.stopShare();
        } else if (eq(id, "clipboard")) {
            panel.paste = true;
            panel.message(tr("Reading clipboard…"), .{});
            return;
        }
        self.refresh();
        self.item_start = self.count -| self.item_page;
    }

    fn confirmation(self: *App, panel: *Panel, peer: *const transport.Peer) void {
        const width = panel.w - 72;
        panel.label(box(36, 34, width, 36), tr("Pair both computers"), .heading);
        panel.label(box(36, 76, width, 32), panel.translated(tr("Nearby device  ·  {name}  ·  {ip}"), .{ .name = std.mem.sliceTo(&peer.name, 0), .ip = panel.fmt("{s}:{d}", .{ std.mem.sliceTo(&peer.address, 0), peer.port }) }), .body);
        panel.label(box(36, 132, width, 32), tr("This computer’s SHA-256 fingerprint"), .heading);
        panel.label(box(36, 164, width, 32), self.service.fingerprint(), .body);
        panel.label(box(36, 214, width, 32), tr("Other computer’s SHA-256 fingerprint"), .heading);
        panel.label(box(36, 246, width, 32), &peer.pin, .body);
        panel.label(box(36, 304, width, 32), tr("Choose Pair on the other computer. Verify both fingerprints there."), .body);
        panel.label(box(36, 336, width, 32), tr("Paired computers may send files to your inbox while RediDrop is open."), .body);
        const footer = ui.widgets.dialog_footer;
        const Actions = footer.Footer(enum { cancel, trust });
        const actions = [_]Actions.Action{
            .{ .id = .cancel, .role = .cancel, .width = 126 },
            .{ .id = .trust, .role = .primary, .width = 220 },
        };
        const buttons = Actions.layout(&actions, footer.preferred, .{ .x = 36, .y = 400, .w = width, .h = 40 }, .{ .height = 40 });
        for (buttons.displayed()) |button| {
            const area = button.rect;
            const trust = button.action.id == .trust;
            panel.button(box(area.x, area.y, area.w, area.h), @tagName(button.action.id), if (trust) tr("Fingerprints match") else tr("Cancel"), .{ .primary = trust });
        }
    }

    fn manageTrusted(self: *App, panel: *Panel) void {
        panel.label(box(18, 14, panel.w - 168, 36), tr("Trusted computers"), .heading);
        panel.button(box(panel.w - 132, 14, 114, 36), "done", tr("Done"), .{ .primary = true });
        const list = self.trusted.items;
        if (list.len == 0) return panel.label(box(18, 68, panel.w - 36, 36), tr("No paired computers"), .body);
        self.trusted_page = @min(18, @as(usize, @intFromFloat(@floor(@max(1, (panel.h - 160) / 68)))));
        self.trusted_start = @min(self.trusted_start, list.len -| self.trusted_page);
        const end = @min(list.len, self.trusted_start + self.trusted_page);
        for (list[self.trusted_start..end], 0..) |*pin, i| {
            const y = 60 + @as(f32, @floatFromInt(i)) * 68;
            const name = if (self.service.peerByPin(pin)) |peer| std.mem.sliceTo(&peer.name, 0) else tr("Offline");
            panel.label(box(18, y, panel.w - 166, 25), name, .body);
            panel.label(box(18, y + 25, panel.w - 166, 28), pin, .detail);
            panel.button(box(panel.w - 132, y + 10, 114, 36), panel.fmt("remove-trust-{s}", .{pin}), tr("Forget"), .{});
        }
        if (list.len > self.trusted_page) {
            panel.button(box(18, panel.h - 86, 90, 34), "trusted-prev", tr("Previous"), .{ .enabled = self.trusted_start > 0 });
            panel.button(box(118, panel.h - 86, 90, 34), "trusted-next", tr("Next"), .{ .enabled = end < list.len });
        }
    }

    pub fn address(self: *App, panel: *Panel) []const u8 {
        return panel.fmt("{s}:{d}", .{ std.mem.sliceTo(&self.service.network.address, 0), self.service.port });
    }

    pub fn layout(self: *App, panel: *Panel) void {
        if (self.verify) |*peer| return self.confirmation(panel, peer);
        switch (self.page) {
            .main => view.main(self, panel),
            .history => view.history(self, panel),
            .settings => view.settings(self, panel),
            .trusted => self.manageTrusted(panel),
        }
    }

    pub fn phone(self: *App, panel: *Panel, x: f32, w: f32) void {
        const size = @min(w, 320, panel.h - 290);
        self.qr.area = box(x + (w - size) / 2, 106, size, size);
        const y = 114 + size;
        panel.label(box(x, y, w, 24), tr("Scan within 10 minutes on the same LAN."), .body);
        panel.label(box(x, y + 26, w, 24), tr("Anyone with the code can send and receive."), .detail);
        panel.label(box(x, y + 52, w, 24), tr("The certificate is self-signed. Check SHA-256"), .detail);
        panel.label(box(x, y + 76, w, 24), tr("in the browser before accepting a warning."), .detail);
        panel.label(box(x, y + 102, w, 24), self.service.fingerprint()[0..32], .body);
        panel.label(box(x, y + 125, w, 24), self.service.fingerprint()[32..], .body);
    }

    pub fn paint(self: *App, _: *Panel, cr: *c.cairo_t) void {
        if (self.verify != null or self.page != .main) return;
        view.paint(self, cr);
        self.qr.paint(cr);
    }
};
