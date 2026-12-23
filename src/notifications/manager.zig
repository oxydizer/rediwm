//! Notification daemon managing active toasts, history, D-Bus service, and IPC.
const std = @import("std");
const wl = @import("wayland").server.wl;

const anim = @import("ui").anim;
const dbus = @import("dbus");
const wire = @import("dbus").wire;
const activation = @import("../session/activation.zig");
const settings_portal = @import("../session/settings_portal.zig");
const Server = @import("../Server.zig");
const Output = @import("../Output.zig");
const game = @import("../output/game.zig");
const toast_mod = @import("toast.zig");
const center_model = @import("center_model.zig");
const image_mod = @import("image.zig");
const dbus_handlers = @import("dbus_handlers.zig");
const window_rules = @import("config").window_rules;
const protocol = @import("../ipc/protocol.zig");
const ipc_events = @import("../ipc/events.zig");

const Toast = toast_mod.Toast;
const ActionPair = toast_mod.ActionPair;
const log = std.log.scoped(.notifications);

pub const bus_name = "org.freedesktop.Notifications";
pub const bus_path = "/org/freedesktop/Notifications";
pub const bus_interface = "org.freedesktop.Notifications";

/// Quiet notifications have no scene node. Their application-owned lifetime
/// still exists just like a presented notification, until close or expiry.
const Quiet = struct {
    arena: std.heap.ArenaAllocator,
    actions: []const ActionPair,
    resident: bool,
    expire_at_ms: ?i64,

    fn init(allocator: std.mem.Allocator, actions: []const ActionPair, resident: bool, expire_at_ms: ?i64) !Quiet {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const owned = try a.alloc(ActionPair, actions.len);
        for (actions, 0..) |action, i| owned[i] = .{
            .key = try a.dupe(u8, action.key),
            .label = try a.dupe(u8, action.label),
        };
        return .{ .arena = arena, .actions = owned, .resident = resident, .expire_at_ms = expire_at_ms };
    }

    fn deinit(self: Quiet) void {
        var arena = self.arena;
        arena.deinit();
    }
};

pub const NotificationRecord = struct {
    id: u32,
    app_name: []const u8,
    summary: []const u8,
    body: []const u8,
    app_icon: []const u8,
    urgency: u8,
    time_ms: i64,
    closed: bool = false,
    close_reason: ?u32 = null,
    app_key: []const u8 = "",
    unread: bool = true,
    quiet: ?Quiet = null,

    pub fn deinit(self: NotificationRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.app_name);
        allocator.free(self.summary);
        allocator.free(self.body);
        allocator.free(self.app_icon);
        allocator.free(self.app_key);
        if (self.quiet) |quiet| quiet.deinit();
    }
};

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
    toasts: std.ArrayList(*Toast) = .empty,
    history: std.ArrayList(NotificationRecord) = .empty,
    history_revision: u64 = 0,
    next_id: u32 = 1,
    dnd: bool = false,
    default_timeout_ms: u32 = 5000,
    max_visible: usize = 5,
    // A presentation is independent of the active D-Bus notification.
    preview: center_model.Preview = .{},
    was_locked: bool = false,
    timer: ?*wl.EventSource = null,

    const preview_hold_ms: u32 = 5000;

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
        try @import("../session/file_manager_service.zig").register(conn, self.server);
        try @import("../session/screensaver_service.zig").register(conn, self.server);
        self.file_chooser = try @import("../session/file_chooser.zig").Manager.create(self.server, conn);

        _ = try conn.hello(self, onHello);
    }

    pub fn deinit(self: *Manager) void {
        if (self.file_chooser) |chooser| chooser.destroy();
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
        var urgency = urgency_arg;
        var muted = false;
        var dnd_bypass = false;

        // Apply notification rules from config
        for (self.server.config.notification_rules) |rule| {
            var matched = false;
            if (rule.app_name) |pats| {
                for (pats) |pat| {
                    if (window_rules.matchGlob(pat, app_name)) {
                        matched = true;
                        break;
                    }
                }
            }
            if (!matched and rule.desktop_entry != null and desktop_entry.len > 0) {
                for (rule.desktop_entry.?) |pat| {
                    if (window_rules.matchGlob(pat, desktop_entry)) {
                        matched = true;
                        break;
                    }
                }
            }
            if (matched) {
                if (rule.mute) |mute| muted = mute;
                if (rule.urgency) |urgency_value| urgency = urgency_value;
                if (rule.dnd_bypass) |dnd_bypass_value| dnd_bypass = dnd_bypass_value;
            }
        }

        // DND policy: if DND is enabled, suppress toast unless critical (urgency=2) or bypassed.
        // A game where toasts appear counts as DND.
        const suppressed_by_dnd = (self.dnd or self.gameShown()) and !dnd_bypass and urgency != 2;
        const should_show_toast = !muted and !suppressed_by_dnd;

        // In-place update for replaces_id
        if (replaces_id != 0) {
            if (self.findToast(replaces_id)) |existing| {
                // Prepare both owners before changing either published view.
                // If allocation fails, the previous toast and history remain intact.
                const record = try self.prepareHistory(replaces_id, content, urgency, now_ms, desktop_entry);
                errdefer record.deinit(self.allocator);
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
                self.server.scheduleFrames();
                return replaces_id;
            }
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
            record.quiet = try Quiet.init(self.allocator, actions, resident, Toast.expiry(urgency, expire_timeout, now_ms));
            self.commitHistory(record);
            return id;
        }

        try self.toasts.ensureUnusedCapacity(self.allocator, 1);
        const toast = try Toast.create(self.allocator, self.server.overlay_tree, self, id, content, urgency, resident, transient, expire_timeout, now_ms);
        owned_image = null;
        errdefer self.destroyToast(toast);
        try self.addHistory(id, content, urgency, now_ms, desktop_entry);

        if (self.toasts.items.len >= self.max_visible) {
            for (self.toasts.items) |other| {
                if (other.urgency != 2 and !other.closing) {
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
        self.server.scheduleFrames();

        return id;
    }

    /// Whether a game (output/game.zig: the focused window filling the output,
    /// fullscreen or borderless) is on the output toasts appear on. Counts
    /// from the fullscreen request, so no toast slips in before the client commits.
    fn gameShown(self: *Manager) bool {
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
        if (self.findToast(id)) |toast| {
            toast.beginClose(now_ms, reason);
            self.updateHistoryClosed(id, reason);
            self.server.scheduleFrames();
            return;
        }
        if (self.historyIndex(id)) |i| {
            const record = &self.history.items[i];
            const quiet = record.quiet orelse return;
            record.quiet = null;
            quiet.deinit();
            self.updateHistoryClosed(id, reason);
            self.emitNotificationClosed(id, reason);
            self.broadcastClosed(id, reason);
        }
    }

    // History contains closed records too; their old actions aren't usable.
    pub fn liveActions(self: *Manager, id: u32) []const ActionPair {
        if (self.findToast(id)) |toast| {
            return if (toast.closing) &.{} else toast.content.actions;
        }
        if (self.historyIndex(id)) |i| {
            if (self.history.items[i].quiet) |quiet| return quiet.actions;
        }
        return &.{};
    }

    pub fn invokeAction(self: *Manager, id: u32, action_key: []const u8) void {
        // Emit D-Bus signal ActionInvoked(id, action_key)
        self.emitActionInvoked(id, action_key);

        // Broadcast IPC event
        self.broadcastAction(id, action_key);

        if (self.findToast(id)) |toast| {
            if (!toast.resident) {
                self.closeNotification(id, 2); // 2 = dismissed by user
            }
        } else if (self.historyIndex(id)) |i| {
            if (self.history.items[i].quiet) |quiet| {
                if (!quiet.resident) self.closeNotification(id, 2);
            }
        }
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

    fn clearPreview(self: *Manager) void {
        if (self.visiblePreview()) |toast| {
            if (self.server.input.hovered_toast == toast) self.server.input.clearToastHover();
            toast.buffer_node.node.setEnabled(false);
        }
        self.preview.clear();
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
        _ = output;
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
        if (self.visiblePreview()) |toast| {
            if (toast.hovered and self.preview.phase == .showing) {
                self.preview.deadline_ms = now_ms + preview_hold_ms;
            }
        }
        if (self.preview.phase == .folding and (reduced or now_ms -| self.preview.fold_started_ms >= center_model.Preview.fold_ms)) {
            self.clearPreview();
        } else if (self.preview.phase == .showing and now_ms >= self.preview.deadline_ms) {
            if (reduced) self.clearPreview() else self.preview.beginFold(now_ms, false);
        }

        // Check auto-expiry
        for (self.toasts.items) |toast| {
            if (!toast.paused and !toast.closing and toast.expire_at_ms != null and now_ms >= toast.expire_at_ms.?) {
                if (self.preview.id == toast.id and self.preview.phase == .showing) {
                    if (reduced) self.clearPreview() else self.preview.beginFold(now_ms, false);
                }
                toast.beginClose(now_ms, 1); // 1 = expired
            }
        }

        // Clean up finished toasts
        var i: usize = 0;
        var removed_any = false;
        while (i < self.toasts.items.len) {
            const toast = self.toasts.items[i];
            if (toast.closing and (self.preview.id != toast.id or
                (self.preview.phase != .folding and toast.finishedClosing(now_ms)))) {
                if (self.preview.id == toast.id) self.clearPreview();
                _ = self.toasts.orderedRemove(i);
                removed_any = true;

                self.updateHistoryClosed(toast.id, toast.close_reason);
                self.emitNotificationClosed(toast.id, toast.close_reason);
                self.broadcastClosed(toast.id, toast.close_reason);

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
                        if (toast.dirty) toast.paintContent(scale, self.allocator);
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
                        animating = self.preview.needsAnimation() or !toast.slide.settled(now_ms);
                    } else self.clearPreview();
                } else self.clearPreview();
            } else self.clearPreview();
        }

        // Wake idle outputs for expiration and relative timestamps without continuous frames.
        var next_wake: i64 = 60000;
        if (self.preview.phase == .showing) next_wake = @min(next_wake, @max(1, self.preview.deadline_ms - now_ms));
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

    fn expireQuiet(self: *Manager, now_ms: i64) void {
        for (self.history.items) |record| {
            if (record.quiet) |quiet| {
                if (quiet.expire_at_ms) |at| {
                    if (now_ms >= at) self.closeNotification(record.id, 1);
                }
            }
        }
    }

    fn quietWake(self: *const Manager, now_ms: i64) ?i64 {
        var delay: ?i64 = null;
        for (self.history.items) |record| {
            if (record.quiet) |quiet| {
                if (quiet.expire_at_ms) |at| delay = @min(delay orelse 60000, @max(1, at - now_ms));
            }
        }
        return delay;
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
        const now_ms = anim.nowMs();
        if (std.mem.eql(u8, which, "active") or std.mem.eql(u8, which, "all")) {
            for (self.toasts.items) |toast| {
                toast.beginClose(now_ms, 2);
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

    fn historyIndex(self: *const Manager, id: u32) ?usize {
        for (self.history.items, 0..) |record, i| {
            if (record.id == id) return i;
        }
        return null;
    }

    fn reserveHistory(self: *Manager, id: u32) !void {
        if (self.historyIndex(id) == null and self.history.items.len < @import("center_model.zig").capacity)
            try self.history.ensureUnusedCapacity(self.allocator, 1);
    }

    fn prepareHistory(self: *Manager, id: u32, content: toast_mod.Content, urgency: u8, time_ms: i64, desktop_entry: []const u8) !NotificationRecord {
        const app_name = try self.allocator.dupe(u8, content.app_name);
        errdefer self.allocator.free(app_name);
        const summary = try self.allocator.dupe(u8, content.summary);
        errdefer self.allocator.free(summary);
        const body = try self.allocator.dupe(u8, content.body);
        errdefer self.allocator.free(body);
        const app_icon = try self.allocator.dupe(u8, content.app_icon);
        errdefer self.allocator.free(app_icon);
        const app_key = try self.allocator.dupe(u8, if (desktop_entry.len != 0) desktop_entry else content.app_name);

        return .{
            .id = id,
            .app_name = app_name,
            .summary = summary,
            .body = body,
            .app_icon = app_icon,
            .urgency = urgency,
            .time_ms = time_ms,
            .app_key = app_key,
        };
    }

    // The capacity check and string copies have already succeeded. Commit
    // the new record at the end so replacements become the newest card.
    fn commitHistory(self: *Manager, record: NotificationRecord) void {
        if (self.historyIndex(record.id)) |i| {
            self.history.orderedRemove(i).deinit(self.allocator);
        } else if (self.history.items.len >= @import("center_model.zig").capacity) {
            const oldest = self.history.items[0];
            if (oldest.quiet != null) self.closeNotification(oldest.id, 1);
            self.history.orderedRemove(0).deinit(self.allocator);
        }
        self.history.appendAssumeCapacity(record);
        self.historyChanged();
    }

    fn addHistory(self: *Manager, id: u32, content: toast_mod.Content, urgency: u8, time_ms: i64, desktop_entry: []const u8) !void {
        try self.reserveHistory(id);
        const record = try self.prepareHistory(id, content, urgency, time_ms, desktop_entry);
        self.commitHistory(record);
    }

    fn updateHistoryClosed(self: *Manager, id: u32, reason: u32) void {
        const i = self.historyIndex(id) orelse return;
        const rec = &self.history.items[i];
        if (rec.closed and rec.close_reason == reason) return;
        rec.closed = true;
        rec.close_reason = reason;
        self.historyChanged();
    }

    pub fn markHistoryRead(self: *Manager, id: u32) void {
        const i = self.historyIndex(id) orelse return;
        if (!self.history.items[i].unread) return;
        self.history.items[i].unread = false;
        self.historyChanged();
    }

    pub fn markAllHistoryRead(self: *Manager) void {
        var changed = false;
        for (self.history.items) |*record| {
            changed = changed or record.unread;
            record.unread = false;
        }
        if (changed) self.historyChanged();
    }

    pub fn dismissHistory(self: *Manager, id: u32) void {
        const i = self.historyIndex(id) orelse return;
        self.closeNotification(id, 2);
        self.history.orderedRemove(i).deinit(self.allocator);
        self.historyChanged();
    }

    pub fn unreadCount(self: *const Manager) usize {
        var unread: usize = 0;
        for (self.history.items) |record| unread += @intFromBool(record.unread);
        return unread;
    }

    fn refreshTray(self: *Manager) void {
        const unread = self.unreadCount();
        var iterator = self.server.outputs.iterator(.forward);
        while (iterator.next()) |output| {
            if (output.taskbar) |bar| bar.applyNotifications(unread, self.dnd);
        }
        self.server.scheduleFrames();
    }

    fn historyChanged(self: *Manager) void {
        self.history_revision +%= 1;
        self.refreshTray();
    }

    pub fn centerProjection(self: *const Manager, grouping: @import("center_model.zig").Grouping) @import("center_model.zig").Projection {
        const model = @import("center_model.zig");
        var entries: [model.capacity]model.Entry = undefined;
        for (self.history.items, 0..) |record, i| {
            entries[i] = .{
                .id = record.id,
                .app_key = record.app_key,
                .unread = record.unread,
                .critical = record.urgency == 2,
            };
        }
        return model.Projection.build(entries[0..self.history.items.len], grouping);
    }

    fn emitNotificationClosed(self: *Manager, id: u32, reason: u32) void {
        const conn = self.conn orelse return;
        var body: wire.Writer = .{ .allocator = self.allocator };
        defer body.deinit();
        body.uint32(id) catch return;
        body.uint32(reason) catch return;
        conn.signal(bus_path, bus_interface, "NotificationClosed", "uu", &body) catch {};
    }

    fn emitActionInvoked(self: *Manager, id: u32, action_key: []const u8) void {
        const conn = self.conn orelse return;
        var body: wire.Writer = .{ .allocator = self.allocator };
        defer body.deinit();
        body.uint32(id) catch return;
        body.string(action_key) catch return;
        conn.signal(bus_path, bus_interface, "ActionInvoked", "us", &body) catch {};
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

    pub fn clearHistory(self: *Manager) void {
        if (self.history.items.len == 0) return;
        for (self.history.items) |rec| {
            if (rec.quiet != null) self.closeNotification(rec.id, 2);
        }
        for (self.history.items) |rec| rec.deinit(self.allocator);
        self.history.clearRetainingCapacity();
        self.historyChanged();
    }
};

// --- D-Bus Service Method Handlers ---

fn onHello(owner: ?*anyopaque, conn: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
    _ = result catch |err| {
        log.warn("notifications: D-Bus Hello failed: {}", .{err});
        return;
    };
    const mgr: *Manager = @ptrCast(@alignCast(owner orelse return));
    if (mgr.server.config.notifications.daemon.len == 0) {
        // DO_NOT_QUEUE only: never replace an existing notification service.
        _ = conn.requestName(bus_interface, 4, owner, onRequestName) catch |err| {
            log.warn("notifications: RequestName failed: {}", .{err});
        };
    } else {
        var body = wire.Writer{ .allocator = mgr.allocator };
        defer body.deinit();
        body.string(bus_interface) catch return;
        _ = conn.call("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "NameHasOwner", "s", &body, mgr, externalOwner, 5000) catch |err| {
            log.warn("notification daemon ownership lookup failed: {}", .{err});
        };
    }
    if (mgr.file_chooser) |chooser| chooser.start();
    settings_portal.requestName(conn);
    @import("../session/file_manager_service.zig").requestName(conn);
    @import("../session/screensaver_service.zig").start(conn, mgr.server);
    settings_portal.startWatching(conn, mgr.server);
    _ = @import("../tray.zig").Tray.create(mgr.server, conn) catch |err| {
        log.warn("could not initialize application tray: {}", .{err});
    };
}

fn externalOwner(owner: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
    const mgr: *Manager = @ptrCast(@alignCast(owner orelse return));
    const message = result catch return;
    if (message.kind != .method_return) return;
    var body = message.body;
    if (body.boolean() catch true) return;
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
