//! Notification daemon managing active toasts, history, D-Bus service, and IPC.
const std = @import("std");
const wl = @import("wayland").server.wl;

const anim = @import("ui").anim;
const dbus = @import("dbus");
const wire = @import("dbus").wire;
const activation = @import("../session/activation.zig");
const settings_portal = @import("../session/settings_portal.zig");
const file_manager_service = @import("../session/file_manager_service.zig");
const Server = @import("../Server.zig");
const Output = @import("../Output.zig");
const game = @import("../output/game.zig");
const toast_mod = @import("toast.zig");
const center_model = @import("center_model.zig");
const image_mod = @import("image.zig");
const dbus_handlers = @import("dbus_handlers.zig");
const protocol = @import("../ipc/protocol.zig");
const ipc_events = @import("../ipc/events.zig");

const Toast = toast_mod.Toast;
const ActionPair = toast_mod.ActionPair;
const log = std.log.scoped(.notifications);

pub const bus_name = "org.freedesktop.Notifications";
pub const bus_path = "/org/freedesktop/Notifications";
pub const bus_interface = "org.freedesktop.Notifications";

const history_mod = @import("history.zig");
const Quiet = history_mod.Quiet;
pub const NotificationRecord = history_mod.NotificationRecord;

pub const Rule = struct {
    app_name: ?[]const []const u8 = null,
    desktop_entry: ?[]const []const u8 = null,
    mute: ?bool = null,
    urgency: ?u8 = null,
    dnd_bypass: ?bool = null,
};

pub const Manager = struct {
    server: *Server,
    allocator: std.mem.Allocator,
    conn: ?*dbus.Connection = null,
    file_chooser: ?*@import("../session/file_chooser.zig").Manager = null,
    file_manager: ?file_manager_service.Host = null,
    toasts: std.ArrayList(*Toast) = .empty,
    history: std.ArrayList(NotificationRecord) = .empty,
    history_revision: u64 = 0,
    action_owner_watch_ready: bool = false,
    activation_click: bool = false,
    next_id: u32 = 1,
    dnd: bool = false,
    default_timeout_ms: u32 = 5000,
    max_visible: usize = 5,
    // A presentation is independent of the active D-Bus notification.
    preview: center_model.Preview = .{},
    was_locked: bool = false,
    timer: ?*wl.EventSource = null,

    const preview_hold_ms: u32 = 5000;
    const History = history_mod.Operations(Manager);
    pub const expireQuiet = History.expireQuiet;
    pub const quietWake = History.quietWake;
    pub const actionOwnerAllows = History.actionOwnerAllows;
    pub const retireActionOwner = History.retireActionOwner;
    pub const historyIndex = History.historyIndex;
    pub const reserveHistory = History.reserveHistory;
    pub const prepareHistory = History.prepareHistory;
    pub const commitHistory = History.commitHistory;
    pub const addHistory = History.addHistory;
    pub const updateHistoryClosed = History.updateHistoryClosed;
    pub const markHistoryRead = History.markHistoryRead;
    pub const markAllHistoryRead = History.markAllHistoryRead;
    pub const dismissHistory = History.dismissHistory;
    pub const unreadCount = History.unreadCount;
    pub const centerProjection = History.centerProjection;
    pub const clearHistory = History.clearHistory;

    pub fn create(server: *Server, allocator: std.mem.Allocator) !*Manager {
        const mgr = try allocator.create(Manager);
        errdefer allocator.destroy(mgr);

        mgr.* = .{
            .server = server,
            .allocator = allocator,
            .dnd = server.config.notifications.dnd,
            .default_timeout_ms = server.config.notifications.default_timeout_ms,
        };

        mgr.timer = try server.wl_server.getEventLoop().addTimer(*Manager, onTimer, mgr);

        const env_view = activation.viewFromEnviron(server.environ);
        const force_dbus = if (server.environ.getPosix("REDIWM_FORCE_DBUS")) |value| !std.mem.eql(u8, value, "0") else false;
        const should_connect = force_dbus or activation.shouldPublish(env_view);

        if (should_connect) {
            mgr.tryConnectDbus() catch |err| {
                log.info("notifications: D-Bus session bus not connected ({s}), running in IPC-only mode", .{@errorName(err)});
            };
        } else {
            log.info("notifications: nested/headless without REDIWM_FORCE_DBUS; running in IPC-only mode", .{});
        }

        return mgr;
    }

    fn tryConnectDbus(self: *Manager) !void {
        const loop = self.server.wl_server.getEventLoop();
        const conn = try dbus.Connection.openSession(self.allocator, loop, self.server.environ);
        self.conn = conn;

        try conn.register(.{ .path = bus_path, .interface = bus_interface, .member = "GetCapabilities", .owner = self, .callback = dbus_handlers.handleGetCapabilities });
        try conn.register(.{ .path = bus_path, .interface = bus_interface, .member = "GetServerInformation", .owner = self, .callback = dbus_handlers.handleGetServerInformation });
        try conn.register(.{ .path = bus_path, .interface = bus_interface, .member = "Notify", .owner = self, .callback = dbus_handlers.handleNotify });
        try conn.register(.{ .path = bus_path, .interface = bus_interface, .member = "CloseNotification", .owner = self, .callback = dbus_handlers.handleCloseNotification });
        try settings_portal.register(conn, self.server);
        self.file_manager = .{ .context = self.server, .available = appsAvailable, .open = openFolder };
        try file_manager_service.register(conn, &self.file_manager.?);
        if (self.server.idle) |idle| try idle.serveScreenSaver(conn);
        self.file_chooser = try @import("../session/file_chooser.zig").Manager.create(chooserHost(self.server), conn);
        // Both services share this connection. Preserve chooser cleanup and
        // retire quiet notification actions immediately at bus EOF.
        conn.on_disconnect = .{ .owner = self, .callback = onDisconnect };

        _ = try conn.hello(self, onHello);
    }

    fn onDisconnect(owner: ?*anyopaque) void {
        const self: *Manager = @ptrCast(@alignCast(owner orelse return));
        if (self.file_chooser) |chooser| chooser.connectionLost();
        self.action_owner_watch_ready = false;
        self.retireActionOwner(null);
        if (self.server.idle) |idle| @import("../session/screensaver_service.zig").stop(&idle.screen_saver);
    }

    pub fn deinit(self: *Manager) void {
        if (self.conn) |conn| conn.on_disconnect = null;
        if (self.file_chooser) |chooser| chooser.destroy();
        self.file_chooser = null;
        if (self.timer) |timer| timer.remove();
        self.server.input.clearToastHover();
        for (self.toasts.items) |toast| {
            self.destroyToast(toast);
        }
        self.toasts.deinit(self.allocator);

        for (self.history.items) |rec| rec.deinit(self.allocator);
        self.history.deinit(self.allocator);

        if (self.conn) |conn| {
            conn.destroy();
            self.conn = null;
        }
        self.allocator.destroy(self);
    }

    /// Consumes the supplied image on every exit, including suppression.
    pub fn postNotification(
        self: *Manager,
        app_name: []const u8,
        replaces_id: u32,
        app_icon: []const u8,
        summary: []const u8,
        body: []const u8,
        actions: []const ActionPair,
        urgency_arg: u8,
        resident: bool,
        transient: bool,
        expire_timeout: i32,
        desktop_entry: []const u8,
        image: ?image_mod.DecodedImage,
    ) !u32 {
        var owned_image = image;
        defer if (owned_image) |*decoded| decoded.deinit(self.allocator);
        const content: toast_mod.Content = .{
            .app_name = app_name,
            .app_icon = app_icon,
            .summary = summary,
            .body = body,
            .actions = actions,
            .image = image,
        };
        const now_ms = anim.nowMs();
        const decision = @import("policy.zig").decide(self.server.config.notification_rules, app_name, desktop_entry, urgency_arg, self.dnd or self.gameShown());
        const urgency = decision.urgency;
        const should_show_toast = decision.show;

        // In-place update for replaces_id
        if (replaces_id != 0) {
            if (self.findToast(replaces_id)) |existing| if (!existing.closing) {
                // Prepare both owners before changing either published view.
                // If allocation fails, the previous toast and history remain intact.
                var record = try self.prepareHistory(replaces_id, content, urgency, now_ms, desktop_entry);
                errdefer record.deinit(self.allocator);
                if (@import("policy.zig").retainActions(expire_timeout, transient, actions))
                    record.quiet = try Quiet.init(self.allocator, actions, resident, null);
                try self.reserveHistory(replaces_id);
                const old_icon = existing.icon_entry;
                try existing.updateContent(content, urgency, resident, transient, expire_timeout, now_ms);
                owned_image = null;
                self.commitHistory(record);
                if (old_icon) |entry| self.server.iconRelease(entry.id);
                self.resolveIcon(existing);
                if (should_show_toast) {
                    self.showPreview(existing.id, now_ms);
                } else if (self.preview.id == existing.id) self.clearPreview();
                self.relayoutStack(now_ms);
                self.broadcastShown(existing.id, existing.content.app_name, existing.content.summary, urgency);
                self.retireHiddenRetained();
                self.server.scheduleFrames();
                return replaces_id;
            };
        }

        // Replacing a still-live quiet notification retains the same id.
        // A closed history record cannot be resurrected by a foreign id.
        const quiet_replacement = if (self.historyIndex(replaces_id)) |i| self.history.items[i].quiet != null else false;
        const id = if (quiet_replacement) replaces_id else self.next_id;
        if (!quiet_replacement) {
            self.next_id +%= 1;
            if (self.next_id == 0) self.next_id = 1;
        }

        if (!should_show_toast) {
            try self.reserveHistory(id);
            var record = try self.prepareHistory(id, content, urgency, now_ms, desktop_entry);
            errdefer record.deinit(self.allocator);
            record.quiet = try Quiet.init(self.allocator, actions, resident, @import("policy.zig").actionExpiry(urgency, expire_timeout, transient, actions, now_ms));
            self.commitHistory(record);
            return id;
        }

        try self.toasts.ensureUnusedCapacity(self.allocator, 1);
        const toast = try Toast.create(self.allocator, self.server.overlay_tree, self, id, content, urgency, resident, transient, expire_timeout, now_ms);
        owned_image = null;
        errdefer self.destroyToast(toast);
        try self.reserveHistory(id);
        var record = try self.prepareHistory(id, content, urgency, now_ms, desktop_entry);
        errdefer record.deinit(self.allocator);
        if (@import("policy.zig").retainActions(expire_timeout, transient, actions))
            record.quiet = try Quiet.init(self.allocator, actions, resident, null);
        self.commitHistory(record);

        if (self.toasts.items.len >= self.max_visible) {
            for (self.toasts.items) |other| {
                if (other.urgency != 2 and !other.closing and other.content.actions.len == 0) {
                    other.beginClose(now_ms, 1);
                    break;
                }
            }
        }
        self.toasts.appendAssumeCapacity(toast);
        self.resolveIcon(toast);

        toast.buffer_node.node.setEnabled(false);
        self.showPreview(id, now_ms);
        self.relayoutStack(now_ms);
        self.broadcastShown(id, app_name, summary, urgency);
        self.retireHiddenRetained();
        self.server.scheduleFrames();

        return id;
    }

    /// Whether a game (output/game.zig: the focused window filling the output,
    /// fullscreen or borderless) is on the output toasts appear on. Counts
    /// from the fullscreen request, so no toast slips in before the client commits.
    pub fn gameShown(self: *Manager) bool {
        if (!self.server.config.notifications.game_dnd) return false;
        const output = self.server.getDefaultOutput() orelse return false;
        return game.requestedWindow(output) != null;
    }

    pub fn themeChanged(self: *Manager) void {
        for (self.toasts.items) |toast| {
            toast.buildTree(toast.width) catch continue;
            toast.dirty = true;
        }
        self.relayoutStack(anim.nowMs());
    }

    fn destroyToast(self: *Manager, toast: *Toast) void {
        const icon = toast.icon_entry;
        toast.deinit(self.allocator);
        if (icon) |entry| self.server.iconRelease(entry.id);
    }

    fn resolveIcon(self: *Manager, toast: *Toast) void {
        if (toast.content.image != null or toast.content.app_icon.len == 0) return;
        const previous = toast.icon_entry;
        if (previous != null and !toast.icon_pending) return;

        const output = self.server.getDefaultOutput();
        const scale = if (output) |out| out.wlr_output.scale else 1;
        const lookup = self.server.iconLookup(toast.content.app_icon, @intFromFloat(@ceil(40 * scale)));
        toast.icon_pending = lookup == .pending;
        if (toast.icon_pending) return;
        const next = if (lookup == .ready) lookup.ready else null;
        const old_id: ?u64 = if (previous) |entry| entry.id else null;
        const new_id: ?u64 = if (next) |entry| entry.id else null;
        if (old_id == new_id) return;

        if (new_id) |id| self.server.iconAcquire(id);
        toast.setIcon(next);
        if (old_id) |id| self.server.iconRelease(id);
    }

    pub fn iconsReady(self: *Manager) void {
        for (self.toasts.items) |toast| self.resolveIcon(toast);
    }

    /// Keep a retired icon pinned until the new theme supplies a replacement.
    pub fn iconThemeChanged(self: *Manager) void {
        for (self.toasts.items) |toast| {
            if (toast.content.image != null or toast.content.app_icon.len == 0) continue;
            toast.icon_pending = true;
            self.resolveIcon(toast);
        }
    }

    pub fn closeNotification(self: *Manager, id: u32, reason: u32) void {
        const now_ms = anim.nowMs();
        const toast = self.findToast(id);
        if (toast) |t| if (t.closing) return;
        // Retained default actions are owned by history, even while their
        // presentation is still visible. Close that lifetime exactly once.
        if (self.historyIndex(id)) |i| {
            const record = &self.history.items[i];
            if (record.quiet) |quiet| {
                record.quiet = null;
                quiet.deinit();
                if (toast) |t| {
                    t.close_signal_sent = true;
                    t.beginClose(now_ms, reason);
                }
                self.updateHistoryClosed(id, reason);
                self.emitNotificationClosed(id, reason);
                self.broadcastClosed(id, reason);
                self.server.scheduleFrames();
                return;
            }
        }
        if (toast) |t| {
            t.beginClose(now_ms, reason);
            self.updateHistoryClosed(id, reason);
            self.server.scheduleFrames();
        }
    }

    // History contains closed records too; their old actions aren't usable.
    pub fn liveActions(self: *Manager, id: u32) []const ActionPair {
        if (self.historyIndex(id)) |i| {
            if (self.history.items[i].action_owner != null) if (self.conn) |conn| if (conn.closed) return &.{};
        }
        if (self.findToast(id)) |toast| {
            if (toast.closing) return &.{};
            if (toast.expire_at_ms) |deadline| {
                if (!toast.paused and anim.nowMs() >= deadline) return &.{};
            }
            return toast.content.actions;
        }
        if (self.historyIndex(id)) |i| {
            if (self.history.items[i].quiet) |quiet| {
                if (quiet.expire_at_ms) |deadline| if (anim.nowMs() >= deadline) return &.{};
                return quiet.actions;
            }
        }
        return &.{};
    }

    pub fn countdown(self: *Manager, id: u32, now_ms: i64) ?@import("countdown.zig").Sample {
        if (self.findToast(id)) |toast| return toast.countdown(now_ms);
        if (self.historyIndex(id)) |i| return self.history.items[i].countdown(now_ms);
        return null;
    }

    pub fn invokeAction(self: *Manager, id: u32, action_key: []const u8) void {
        if (self.server.locker != null) return;
        for (self.liveActions(id)) |action| {
            if (!std.mem.eql(u8, action.key, action_key)) continue;
            if (self.activation_click) {
                self.activation_click = false; // Scoped trusted click, one token.
                if (self.historyIndex(id)) |i| if (self.history.items[i].activation_owner) |owner| if (self.conn) |conn| {
                    if (!conn.closed and conn.unique_name != null and self.server.polkit_dialog == null) if (self.server.activation.createToken()) |token| {
                        token.data = @ptrCast(&self.server.activation);
                        _ = dbus_handlers.emitActivationToken(self.allocator, conn, id, owner, std.mem.span(token.name()));
                    };
                };
            }
            self.emitActionInvoked(id, action_key);
            self.broadcastAction(id, action_key);
            if (self.findToast(id)) |toast| {
                if (!toast.resident) self.closeNotification(id, 2);
            } else if (self.historyIndex(id)) |i| {
                if (self.history.items[i].quiet) |quiet| {
                    if (!quiet.resident) self.closeNotification(id, 2);
                }
            }
            return;
        }
    }

    // The quiet copy was allocated before posting. Once the presentation is
    // hidden it needs neither a scene node nor an image/icon/paint buffer.
    fn retireHiddenRetained(self: *Manager) void {
        var i: usize = 0;
        while (i < self.toasts.items.len) {
            const toast = self.toasts.items[i];
            if (self.preview.id != toast.id and !toast.closing and
                @import("policy.zig").retainActions(toast.expire_timeout_ms, toast.transient, toast.content.actions))
            {
                _ = self.toasts.orderedRemove(i);
                if (self.server.input.hovered_toast == toast) self.server.input.clearToastHover();
                self.destroyToast(toast);
            } else i += 1;
        }
    }

    /// Only for a notification that is on screen: not one that rules, do not
    /// disturb or a game sent straight to the history.
    pub fn sound(self: *Manager, id: u32, notice: @import("../audio/sound_policy.zig").Notice) void {
        if (self.findToast(id) != null) self.server.sounds.notificationShown(notice);
    }

    pub fn findToast(self: *Manager, id: u32) ?*Toast {
        for (self.toasts.items) |toast| {
            if (toast.id == id) return toast;
        }
        return null;
    }

    /// The space toasts are placed in may have changed: the taskbar, the dock,
    /// a layer-shell panel or the output itself moved.
    pub fn syncLayout(self: *Manager) void {
        if (self.toasts.items.len == 0) return;
        self.relayoutStack(anim.nowMs());
        self.server.scheduleFrames();
    }

    fn centerOpen(self: *Manager) bool {
        return if (self.server.input.open_transfers) |popup| popup.mode == .notifications else false;
    }

    pub fn visiblePreview(self: *Manager) ?*Toast {
        const id = self.preview.id orelse return null;
        return self.findToast(id);
    }

    fn applyPreviewTransition(self: *Manager, transition: center_model.Preview.Transition, now_ms: i64) void {
        switch (transition) {
            .keep => {},
            .fold => self.preview.beginFold(now_ms, false),
            .clear => self.clearPreview(),
        }
    }

    fn clearPreview(self: *Manager) void {
        const toast = self.visiblePreview();
        self.preview.clear();
        if (toast) |visible| {
            if (self.server.input.hovered_toast == visible) self.server.input.clearToastHover();
            visible.buffer_node.node.setEnabled(false);
        }
    }

    // Physical pointer edges, not repeated timer ticks, own the preview hold.
    pub fn previewHoverChanged(self: *Manager, id: u32, hovered: bool, now_ms: i64) void {
        if (!self.preview.setHovered(id, hovered, now_ms)) return;
        if (self.timer) |timer| timer.timerUpdate(1) catch {};
        self.server.scheduleFrames();
    }

    fn showPreview(self: *Manager, id: u32, now_ms: i64) void {
        self.clearPreview();
        const output = self.server.getDefaultOutput() orelse return;
        const bar = output.taskbar orelse return;
        if (bar.itemBox(.notifications) == null or self.centerOpen() or self.server.locker != null) return;
        self.preview.show(id, now_ms, preview_hold_ms, true);
        if (self.visiblePreview()) |toast| {
            toast.slide = .initCurve(0, 1, now_ms, anim.curveFor(.toast_slide));
            toast.flip.cancel(0);
        }
    }

    pub fn relayoutStack(self: *Manager, now_ms: i64) void {
        _ = now_ms;
        const toast = self.visiblePreview() orelse return;
        const output = self.server.getDefaultOutput() orelse {
            self.clearPreview();
            return;
        };
        const bar = output.taskbar orelse {
            self.clearPreview();
            return;
        };
        const anchor = bar.itemBox(.notifications) orelse {
            self.clearPreview();
            return;
        };
        const bounds = output.taskbarPopupBounds();
        const width: f32 = @min(480, @max(120, @as(f32, @floatFromInt(bounds.width)) - 24));
        if (toast.width != width) toast.buildTree(width) catch {};
        toast.relayout(toast.width);
        const w: i32 = @intFromFloat(@round(toast.width));
        const h: i32 = @intFromFloat(@round(toast.height));
        const center_x = anchor.x + @divTrunc(anchor.width, 2);
        const center_y = anchor.y + @divTrunc(anchor.height, 2);
        const x = std.math.clamp(center_x - @divTrunc(w, 2), bounds.x, @max(bounds.x, bounds.x + bounds.width - w));
        const placement = output.sideTaskbarPopup(center_y, w, h, 12);
        toast.target_x = @floatFromInt(if (placement) |box| box.x else x);
        toast.target_y = @floatFromInt(if (placement) |box| box.y else output.taskbarPopupY(h, 12));
        toast.dirty = true;
    }

    pub fn tick(self: *Manager, output: *Output, now_ms: i64) bool {
        var animating = false;

        // Quiet notifications never need a scene, but their timers still
        // expire while the center is hidden or the screen is locked.
        self.expireQuiet(now_ms);

        // Lock screen suppression
        const is_locked = self.server.locker != null;
        if (is_locked) {
            self.was_locked = true;
            self.clearPreview();
            for (self.toasts.items) |toast| {
                toast.buffer_node.node.setEnabled(false);
            }
            self.retireHiddenRetained();
            if (self.timer) |timer| {
                const delay = self.quietWake(now_ms) orelse 0;
                timer.timerUpdate(@intCast(delay)) catch {};
            }
            return false;
        }

        if (self.was_locked and !is_locked) {
            self.was_locked = false;
            // Unlock: reset pending timeouts without replaying previews.
            for (self.toasts.items) |toast| {
                if (toast.expire_timeout_ms > 0 and toast.urgency != 2) {
                    toast.expire_at_ms = now_ms + toast.expire_timeout_ms;
                }
            }
            self.relayoutStack(now_ms);
        }

        // Opening the full center consumes the temporary presentation only.
        if (self.preview.id != null and self.centerOpen()) self.clearPreview();
        const reduced = anim.reducedMotion() or !anim.enabled();
        if (self.visiblePreview()) |toast| _ = self.preview.setHovered(toast.id, toast.hovered, now_ms);
        self.applyPreviewTransition(self.preview.due(now_ms, reduced), now_ms);

        // Check auto-expiry
        for (self.toasts.items) |toast| {
            if (!toast.paused and !toast.closing and toast.expire_at_ms != null and now_ms >= toast.expire_at_ms.?) {
                self.applyPreviewTransition(self.preview.onExpiry(toast.id, reduced), now_ms);
                toast.beginClose(now_ms, 1); // 1 = expired
            }
        }

        // Clean up finished toasts
        var i: usize = 0;
        var removed_any = false;
        while (i < self.toasts.items.len) {
            const toast = self.toasts.items[i];
            if (toast.closing and switch (self.preview.retirement(toast.id)) {
                .remove => true,
                .wait_for_fold => false,
                .check_close => toast.finishedClosing(now_ms),
            }) {
                if (self.preview.id == toast.id) self.clearPreview();
                _ = self.toasts.orderedRemove(i);
                removed_any = true;

                if (!toast.close_signal_sent) {
                    self.updateHistoryClosed(toast.id, toast.close_reason);
                    self.emitNotificationClosed(toast.id, toast.close_reason);
                    self.broadcastClosed(toast.id, toast.close_reason);
                }

                if (self.server.input.hovered_toast == toast) self.server.input.clearToastHover();
                self.destroyToast(toast);
            } else {
                i += 1;
            }
        }

        if (removed_any) {
            self.relayoutStack(now_ms);
            if (self.server.ipc) |ipc| ipc.wait_mgr.checkAll();
        }

        // Only the selected preview is presented. The other active records
        // keep their own timeout, actions and close signals.
        const def_out = self.server.getDefaultOutput();
        const scale = if (def_out) |out| out.wlr_output.scale else 1.0;
        if (self.visiblePreview()) |toast| {
            if (def_out) |out| {
                if (out.taskbar) |bar| {
                    if (bar.itemBox(.notifications)) |anchor| {
                        toast.updateAge(now_ms);
                        const countdown_animating = toast.updateCountdown(now_ms);
                        if (toast.dirty) toast.paintContent(scale, self.allocator, now_ms);
                        const fold = self.preview.foldProgress(now_ms);
                        const alpha = toast.opacity(now_ms) * (1 - fold);
                        const cx: f32 = @floatFromInt(anchor.x + @divTrunc(anchor.width, 2));
                        const cy: f32 = @floatFromInt(anchor.y + @divTrunc(anchor.height, 2));
                        const rx = toast.target_x + (cx - (toast.target_x + toast.width / 2)) * fold;
                        const ry = toast.target_y + (cy - (toast.target_y + toast.height / 2)) * fold;
                        toast.configureGlass(self.server.glass_engine, alpha);
                        toast.buffer_node.node.setPosition(@intFromFloat(@round(rx)), @intFromFloat(@round(ry)));
                        toast.buffer_node.setOpacity(alpha);
                        toast.buffer_node.node.setEnabled(alpha > 0);
                        _ = toast.slide.sampleChanged(now_ms, anim.quantum_alpha);
                        animating = self.preview.needsAnimation() or !toast.slide.settled(now_ms) or (countdown_animating and output == out);
                    } else self.clearPreview();
                } else self.clearPreview();
            } else self.clearPreview();
        }

        self.retireHiddenRetained();

        // Wake idle outputs for expiration and relative timestamps without continuous frames.
        var next_wake: i64 = 60000;
        if (self.preview.deadlineWake(now_ms)) |wake| next_wake = @min(next_wake, wake);
        for (self.toasts.items) |toast| {
            if (!toast.closing) {
                if (self.preview.id == toast.id) next_wake = @min(next_wake, 60000 - @mod(@max(0, now_ms - toast.created_at_ms), 60000));
                if (!toast.paused) {
                    if (toast.expire_at_ms) |deadline| next_wake = @min(next_wake, @max(1, deadline - now_ms));
                }
            }
        }
        const quiet_wake = self.quietWake(now_ms);
        if (quiet_wake) |delay| next_wake = @min(next_wake, delay);
        if (self.timer) |timer| timer.timerUpdate(if (self.toasts.items.len == 0 and quiet_wake == null) 0 else @intCast(next_wake)) catch {};
        return animating;
    }

    fn onTimer(self: *Manager) c_int {
        self.server.scheduleFrames();
        return 0;
    }

    pub fn setDnd(self: *Manager, enabled: bool) void {
        self.dnd = enabled;
        self.refreshTray();
        if (enabled) {
            // DND retires the presentation, not the application action.
            if (self.visiblePreview()) |toast| {
                if (toast.urgency != 2) self.clearPreview();
            }
            self.server.scheduleFrames();
        }
    }

    pub fn clearNotifications(self: *Manager, which: []const u8) void {
        if (std.mem.eql(u8, which, "active") or std.mem.eql(u8, which, "all")) {
            for (self.toasts.items) |toast| {
                self.closeNotification(toast.id, 2);
            }
            for (self.history.items) |record| {
                if (record.quiet != null) self.closeNotification(record.id, 2);
            }
            self.server.scheduleFrames();
        }
        if (std.mem.eql(u8, which, "history") or std.mem.eql(u8, which, "all")) {
            self.clearHistory();
        }
    }

    fn refreshTray(self: *Manager) void {
        const unread = self.unreadCount();
        var iterator = self.server.outputs.iterator(.forward);
        while (iterator.next()) |output| {
            if (output.taskbar) |bar| bar.applyNotifications(unread, self.dnd);
        }
        self.server.scheduleFrames();
    }

    pub fn historyChanged(self: *Manager) void {
        self.history_revision +%= 1;
        self.refreshTray();
    }

    fn emitNotificationClosed(self: *Manager, id: u32, reason: u32) void {
        dbus_handlers.emitNotificationClosed(self.allocator, self.conn, id, reason);
    }

    fn emitActionInvoked(self: *Manager, id: u32, action_key: []const u8) void {
        _ = dbus_handlers.emitActionInvoked(self.allocator, self.conn, id, action_key);
    }

    fn broadcastShown(self: *Manager, id: u32, app_name: []const u8, summary: []const u8, urgency: u8) void {
        const ipc = self.server.ipc orelse return;
        ipc_events.onNotificationShown(ipc, id, app_name, summary, urgency);
    }

    fn broadcastClosed(self: *Manager, id: u32, reason: u32) void {
        const ipc = self.server.ipc orelse return;
        ipc_events.onNotificationClosed(ipc, id, reason);
    }

    fn broadcastAction(self: *Manager, id: u32, action: []const u8) void {
        const ipc = self.server.ipc orelse return;
        ipc_events.onNotificationAction(ipc, id, action);
    }

    pub fn getNotificationsResult(self: *Manager, allocator: std.mem.Allocator) !protocol.GetNotificationsResult {
        const toasts_list = try allocator.alloc(protocol.ToastData, self.toasts.items.len);
        for (self.toasts.items, 0..) |toast, i| {
            toasts_list[i] = .{
                .id = toast.id,
                .app_name = toast.content.app_name,
                .summary = toast.content.summary,
                .body = toast.content.body,
                .app_icon = toast.content.app_icon,
                .urgency = toast.urgency,
                .resident = toast.resident,
                .transient = toast.transient,
                .expire_at_ms = toast.expire_at_ms,
                .paused = toast.paused,
                .closing = toast.closing,
            };
        }

        const history_list = try allocator.alloc(protocol.NotificationRecordData, self.history.items.len);
        for (self.history.items, 0..) |rec, i| {
            history_list[i] = .{
                .id = rec.id,
                .app_name = rec.app_name,
                .summary = rec.summary,
                .body = rec.body,
                .app_icon = rec.app_icon,
                .urgency = rec.urgency,
                .time_ms = rec.time_ms,
                .closed = rec.closed,
                .close_reason = rec.close_reason,
            };
        }

        return .{
            .toasts = toasts_list,
            .history = history_list,
            .dnd = self.dnd,
        };
    }
};

fn chooserHost(server: *Server) @import("../session/file_chooser.zig").Host {
    return .{
        .context = server,
        .io = server.io,
        .loop = server.wl_server.getEventLoop(),
        .available = appsAvailable,
        .environment = chooserEnvironment,
    };
}

fn appsAvailable(context: *anyopaque) bool {
    const server: *Server = @ptrCast(@alignCast(context));
    return server.locker == null and !server.greeter_mode;
}

fn openFolder(context: *anyopaque, folder: []const u8, items: []const []const u8) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    @import("../start_menu/open_folder.zig").open(@ptrCast(@alignCast(context)), arena.allocator(), folder, items);
}

fn chooserEnvironment(context: *anyopaque) !std.process.Environ.Map {
    const server: *Server = @ptrCast(@alignCast(context));
    var env = try server.environ.createMap(std.heap.c_allocator);
    errdefer env.deinit();
    try server.applyChildEnv(&env);
    return env;
}

// --- D-Bus Service Method Handlers ---

fn onHello(owner: ?*anyopaque, conn: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
    _ = result catch |err| {
        log.warn("notifications: D-Bus Hello failed: {}", .{err});
        return;
    };
    const mgr: *Manager = @ptrCast(@alignCast(owner orelse return));
    if (mgr.server.config.notifications.daemon.len == 0) {
        dbus_handlers.For(Manager).watchActionOwners(mgr, conn) catch |err| {
            log.warn("Notification owner watch failed: {t}", .{err});
        };
        // DO_NOT_QUEUE only: never replace an existing notification service.
        _ = conn.requestName(bus_interface, 4, owner, onRequestName) catch |err| {
            log.warn("notifications: RequestName failed: {}", .{err});
        };
    } else {
        dbus_handlers.queryOwner(mgr.allocator, conn, mgr, externalOwner) catch |err| {
            log.warn("notification daemon ownership lookup failed: {}", .{err});
        };
    }
    if (mgr.file_chooser) |chooser| chooser.start();
    settings_portal.requestName(conn);
    file_manager_service.requestName(conn, .replace);
    if (mgr.server.idle) |idle| @import("../session/screensaver_service.zig").start(conn, &idle.screen_saver);
    settings_portal.startWatching(conn, mgr.server);
    _ = @import("../tray.zig").Tray.create(mgr.server, conn) catch |err| {
        log.warn("could not initialize application tray: {}", .{err});
    };
}

fn externalOwner(owner: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
    const mgr: *Manager = @ptrCast(@alignCast(owner orelse return));
    if (dbus_handlers.unowned(result))
        @import("../config_runtime/actions.zig").spawnHelper(mgr.server, mgr.server.config.notifications.daemon);
}

fn onRequestName(_: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
    const msg = result catch |err| {
        log.warn("notifications: RequestName reply failed: {}", .{err});
        return;
    };
    if (msg.kind == .method_return) {
        var body = msg.body;
        const code = body.uint32() catch 0;
        if (code == 1 or code == 4) {
            log.info("notifications: acquired {s}", .{bus_interface});
        } else {
            log.warn("notifications: bus name {s} already owned (code {d})", .{ bus_interface, code });
        }
    }
}
