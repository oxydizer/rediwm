//! Xwayland, supervisor readiness, lock and login service callbacks.

const std = @import("std");
const c = @import("c_gfx");
const native = @import("c_native");
const session_activation = @import("session/activation.zig");
const a = std.heap.c_allocator;
const PowerLink = @import("session/power_link.zig");
const Host = @import("native_desktop.zig").Host;
const from = Host.from;
const notificationChanged = Host.notificationChanged;
const benchmarkFd = Host.benchmarkFd;

/// Head zero is the same effective primary used by native Settings and
/// window placement. Output density may settle until the first X surface.
pub fn desiredX11Factor(self: *const Host, scene: *const @import("native_scene").struct_server) f64 {
    const config = if (self.preferences) |*loaded| &loaded.compositor else null;
    var highest: u32 = 120;
    for (scene.heads[0..scene.head_count]) |*head| highest = @max(highest, head.mode.scale);
    const primary: u32 = if (scene.head_count != 0) scene.heads[0].mode.scale else 120;
    return @import("xwayland_scale.zig").renderFactor(
        if (config) |cfg| cfg.xwayland_scale else 0,
        if (config) |cfg| cfg.xwayland_native_scaling else false,
        @as(f64, @floatFromInt(primary)) / 120,
        @as(f64, @floatFromInt(highest)) / 120,
    );
}

pub fn pendingX11Factor(self: *const Host, scene: *const @import("native_scene").struct_server) ?f64 {
    if (scene.xwayland == null or scene.xwm == null or scene.awaiting_x11) return null;
    const desired = desiredX11Factor(self, scene);
    return if (@abs(desired - scene.x11_scale) > 0.0001) desired else null;
}

pub fn x11Settings(context: ?*anyopaque, _: u32, result: [*c]native.struct_x11_settings) callconv(.c) void {
    const self = from(context);
    const prefs = if (self.preferences) |*value| value else null;
    const scale = @import("xwayland_scale.zig");
    const scene: *const @import("native_scene").struct_server = @ptrCast(@alignCast(self.server));
    self.xserver.native_scaling = true;
    const factor = desiredX11Factor(self, scene);
    result.*.scale = factor;
    const cursor = @import("native_session.zig").cursorSelection(self.env, prefs);
    const hints = scale.nativeCursorResources(&result.*.resources, factor, cursor.name, cursor.size) catch return;
    result.*.length = hints.len;
}

pub fn startX11(context: ?*anyopaque, sockets: [*c]c_int) callconv(.c) bool {
    const self = from(context);
    self.xserver.start(self.app.?.worker, self.loop, self.io, sockets) catch |err| {
        std.log.err("starting Xwayland: {t}", .{err});
        return false;
    };
    return true;
}

pub fn x11Display(context: ?*anyopaque, number: [*c]const u8) callconv(.c) bool {
    const self = from(context);
    if (number == null and self.verifiedLogin()) session_activation.reportX11Stopped(self.env);
    self.xserver.publish(self.app.?.worker, number) catch |err| {
        std.log.err("updating Xwayland display: {t}", .{err});
        return false;
    };
    return true;
}

pub fn startupReached(context: ?*anyopaque, step: native.enum_startup_step) callconv(.c) void {
    from(context).startup.reached(@fromBackingInt(step));
}

// Only installed by the separately built Vulkan sibling, after KMS
// confirms GPU-backed initial modesets on every active head.
pub fn vulkanStarted(context: ?*anyopaque, success: bool) callconv(.c) void {
    if (!success) return session_activation.reportRendererLost(from(context).env);
    session_activation.reportRenderer(from(context).env, true);
}

pub fn vulkanWait(context: ?*anyopaque, pending: bool) callconv(.c) void {
    session_activation.reportFrameWait(from(context).env, pending);
}

pub fn sessionReady(context: ?*anyopaque) callconv(.c) bool {
    const self = from(context);
    var map = self.app.?.worker.cloneChildEnv() catch return false;
    defer map.deinit();
    self.readiness.start(a, self.io, self.env, &map, self.loop, self, acknowledged, .native) catch return false;
    return true;
}

pub fn acknowledged(context: *anyopaque, result: session_activation.Readiness.Failure!void) void {
    const self = from(context);
    result catch return native.desktop_session_failed(self.server);
    std.log.info("native session ready on {s}", .{self.socket});
    self.startup.reached(.session_ready);
    @import("native_polkit.zig").start(self);
    self.vault.ready = true;
    @import("native_vault.zig").configure(self);
    self.sounds.sessionReady(self.verifiedLogin() and @import("session/launch_policy.zig").freshLogin(self.env));
    self.session_clients.start(self.verifiedLogin(), if (self.preferences) |*prefs| prefs else null, self.app.?.worker, self.loop, self.env);
    if (self.benchmark_fd) |fd| {
        self.benchmark_source = self.loop.addFd(*Host, fd, .{ .readable = true }, benchmarkFd, self) catch blk: {
            self.closeBenchmark();
            break :blk null;
        };
    }
}

pub fn announceLock(context: ?*anyopaque, locked: bool) callconv(.c) void {
    const self = from(context);
    // The supervisor must know before any teardown callback can run.
    if (self.supervised_session) session_activation.reportLocked(self.env, locked);
    @import("native_vault.zig").control(self, if (locked) .block else .unblock);
    if (self.polkit.agent) |agent| {
        if (locked) agent.pauseForLock() else agent.resumeAfterLock();
    }
    // The panel also reports quiet while the lock itself hides it.
    // Carry only genuine pre-lock game DND across release.
    const quiet = self.lock_sound_quiet.changed(locked, self.notifications.dnd, self.notifications.game_dnd);
    if (locked) retirePrivate(self);
    if (self.power) |*power| power.lockChanged(locked);
    if (locked) self.sounds.lockChanged(true, quiet);
    self.session_locked = locked;
    if (!locked) self.sounds.lockChanged(false, quiet);
    @import("native_layout_undo.zig").clear(@ptrCast(@alignCast(self.server)));
    // An input setting can have waited for the unlock.
    @import("native_settings.zig").stateChanged(self);
}

pub fn retirePrivate(self: *Host) void {
    self.closeBenchmark();
    self.screenshot.retire();
    if (@import("native_options").test_capture) @import("native_test_screenshot.zig").Manager.revoke(self);
    self.recording.retire();
    self.text_paste.cancel();
    self.clipboard_writers.cancel();
    self.bar.dismiss();
    self.osd.cancel();
    self.notifications.setPresentation(true, false, false);
}

pub fn wantsInhibitor(context: *anyopaque, which: PowerLink.Inhibitor) bool {
    if (which != .sleep) return false;
    return if (from(context).preferences) |*prefs| prefs.compositor.lock_on_suspend else true;
}

pub fn lockForSleep(context: *anyopaque) bool {
    return native.desktop_lock_pending(from(context).server);
}

pub fn scheduleCover(context: *anyopaque) void {
    native.desktop_request_cover(from(context).server);
}

pub fn powerInspect(context: *anyopaque, conn: *@import("dbus").Connection) void {
    if (from(context).power_actions) |*actions| actions.inspect(conn);
}

pub fn powerReset(context: *anyopaque) void {
    if (from(context).power_actions) |*actions| actions.reset();
}

pub fn powerUnavailable(context: *anyopaque, err: @import("dbus").Connection.Failure) void {
    if (from(context).power_actions) |*actions| actions.unavailable(err);
}

pub fn systemSleep(context: *anyopaque, starting: bool) void {
    if (starting) @import("native_vault.zig").control(from(context), .lock);
    // The timer does not run during suspend.
    if (!starting) @import("native_night_light.zig").update(from(context));
}

pub fn powerSessionResolved(context: *anyopaque) void {
    from(context).brightness.sessionResolved();
    from(context).keyboard_brightness.sessionResolved();
    powerChanged(context);
}

pub fn powerChanged(context: *anyopaque) void {
    notificationChanged(context);
}

pub fn powerFailure(context: *anyopaque, title: []const u8, why: []const u8) void {
    const self = from(context);
    _ = self.notifications.postNotification(@import("i18n").tr("Power"), 0, "", title, why, &.{}, 1, false, true, 4000, "", null) catch {};
}

pub fn lockCovered(context: ?*anyopaque) callconv(.c) void {
    if (from(context).power) |*power| power.lockCovered();
}

pub fn allowGlobal(context: ?*anyopaque, engine: [*c]const u8, app: [*c]const u8, name: [*c]const u8) callconv(.c) bool {
    const policy = @import("global_filter.zig");
    const allowed = if (from(context).preferences) |*prefs|
        prefs.sandboxAllowGroups(if (app != null) std.mem.span(app) else null, if (engine != null) std.mem.span(engine) else null)
    else
        policy.GroupSet.empty;
    return policy.pureFilterDecision(null, true, allowed, std.mem.span(name));
}

pub fn guardPaint(context: ?*anyopaque, pixels: [*c]u32, width: c_int, height: c_int) callconv(.c) bool {
    const self = from(context);
    if (self.polkit.response != null or self.vault.editor != null) return @import("native_polkit.zig").paint(self, pixels, width, height);
    const guard = self.guard orelse return false;
    guard.paint(pixels, width, height);
    return true;
}

pub fn guardKey(context: ?*anyopaque, code: u32) callconv(.c) void {
    if (code > std.math.maxInt(u32) - 8) return;
    const self = from(context);
    const state = self.keys.xkb_state orelse return;
    // While locked, only a configured plain XKB layout action is allowed.
    // No input-method or other shell action receives these password keys.
    if (self.preferences) |*prefs| {
        const logo = c.xkb_state_mod_name_is_active(state, "Mod4", c.XKB_STATE_MODS_EFFECTIVE) > 0;
        const mods = .{ .ctrl = self.target.ctrl, .alt = self.target.alt, .shift = self.target.shift, .logo = logo };
        const sym = c.xkb_state_key_get_one_sym(state, code + 8);
        if (prefs.lookupKeybind(mods, @fromBackingInt(sym))) |action| {
            if (action == .input_source_next or action == .input_source_prev) {
                self.updateSourceAuthorization();
                _ = self.sources.cycleLayouts(action == .input_source_next);
                return;
            }
        }
    }
    self.guard.?.key(state, self.target.ctrl or self.target.alt, code);
}

pub fn guardClear(context: ?*anyopaque) callconv(.c) void {
    const guard = from(context).guard orelse return;
    guard.clear();
    guard.changed();
}

/// The supervisor asked the login manager about this login: a local Wayland
/// login of this user and desktop. Another graphical session of the user may
/// be the primary one.
pub fn localLogin(self: *const Host) bool {
    const view = session_activation.viewFromEnviron(self.env);
    return self.supervised_session and self.managed_seat and !session_activation.isNested(view) and session_activation.isTruthy(view.login_session);
}

/// The primary login: it also owns what the user's sessions share.
/// What the shared file dialogs need from Clint.
pub fn chooserHost(self: *Host) @import("session/file_chooser.zig").Host {
    return .{ .context = self, .io = self.io, .loop = self.loop, .available = appsAvailable, .environment = chooserEnvironment };
}

pub fn folderHost(self: *Host) @import("session/file_manager_service.zig").Host {
    return .{ .context = self, .available = appsAvailable, .open = openFolder };
}

fn openFolder(context: *anyopaque, folder: []const u8, items: []const []const u8) void {
    const app = if (from(context).app) |*app| app else return;
    if (!app.worker.showFolder(folder, items)) std.log.warn("could not open a folder", .{});
}

fn appsAvailable(context: *anyopaque) bool {
    return !from(context).session_locked;
}

fn chooserEnvironment(context: *anyopaque) !std.process.Environ.Map {
    const app = if (from(context).app) |*app| app else return error.Unavailable;
    return app.worker.cloneChildEnv();
}

pub fn verifiedLogin(self: *const Host) bool {
    return self.supervised_session and self.managed_seat and session_activation.shouldPublish(session_activation.viewFromEnviron(self.env));
}
