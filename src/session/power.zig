//! Poweroff/reboot through systemctl (like DMS), or loginctl where systemd is
//! not init (elogind, e.g. Artix); suspend through logind.
//! FreeBSD's ConsoleKit2 backend sends all three actions over the system bus.
//! Capability probes and preparation signals still use the system bus.
//! Requests run as the logged-in user, with normal authorization and inhibitor
//! checks. Automatic power commands use --no-ask-password. Suspend uses
//! SuspendWithFlags with inhibitor checks, falling back to legacy Suspend.
//! Preparation does not log out: the session manager sends SIGTERM when ready.
//!
//! With `lock_on_suspend` a "sleep" delay inhibitor is held, so logind waits
//! until the lock covers every output before the system sleeps. A verified
//! login (REDIWM_LOGIN_SESSION) also follows logind's Lock request and keeps
//! the session's LockedHint current. logind's Unlock is deliberately ignored:
//! only the lock screen's own authentication ends a lock.
const i18n = @import("i18n");
const std = @import("std");
const Child = @import("child.zig");

const dbus = @import("dbus");
const Server = @import("../Server.zig");
const Lock = @import("lock.zig").Lock;
const Link = @import("power_link.zig");
const power_capabilities = @import("power_capabilities.zig");
const power_requests = @import("power_requests.zig");

const login = @import("login_manager.zig");

pub const call_timeout_ms = Link.call_timeout_ms;

pub const Kind = enum {
    poweroff,
    reboot,
    @"suspend",

    pub fn label(self: Kind) []const u8 {
        return switch (self) {
            .poweroff => i18n.tr("Power off"),
            .reboot => i18n.tr("Restart"),
            .@"suspend" => i18n.tr("Suspend"),
        };
    }
    pub fn loginAction(self: Kind) login.Action {
        return switch (self) {
            .poweroff => .poweroff,
            .reboot => .reboot,
            .@"suspend" => .@"suspend",
        };
    }
    pub fn inhibitorType(self: Kind) []const u8 {
        return switch (self) {
            .poweroff, .reboot => "shutdown",
            .@"suspend" => "sleep",
        };
    }
};

pub const Capability = enum {
    unknown,
    yes,
    challenge,
    no,
    na,

    pub fn isAvailable(self: Capability) bool {
        return switch (self) {
            .no, .na => false,
            .unknown, .yes, .challenge => true,
        };
    }

    pub fn parse(text: []const u8) Capability {
        return std.meta.stringToEnum(Capability, text) orelse .unknown;
    }
};

pub const Request = struct {
    kind: Kind,
    interactive: bool,
};

/// The poweroff/reboot command line, written into `buf`. systemctl needs
/// systemd as init (sd_booted's `/run/systemd/system` test); elogind systems
/// have these verbs in loginctl, which only asks logind and never waits for
/// the job, so it has no --no-block.
pub fn commandArgv(buf: *[4][]const u8, kind: Kind, ask_password: bool, no_block: bool) ?[]const []const u8 {
    return login.commandArgv(buf, kind.loginAction(), ask_password, no_block);
}

/// Only one request may be in flight; a second action while one is
/// pending is reported and dropped rather than queued. There is no automatic
/// retry after a lost connection — the next explicit user action reconnects.
pub const Manager = struct {
    server: *Server,
    allocator: std.mem.Allocator,
    link: Link,
    introspect_done: bool = false,
    has_with_flags: bool = false,
    has_list_inhibitors: bool = false,
    can_poweroff: Capability = .unknown,
    can_reboot: Capability = .unknown,
    can_suspend: Capability = .unknown,
    probing: bool = false,
    probe_replies_pending: u8 = 0,
    want_probe: bool = false,
    pending: ?Request = null,
    command_child: ?*Child = null,
    /// argv[0] of `command_child`, for its log lines.
    command_tool: []const u8 = "",
    closing: bool = false,
    pub fn create(server: *Server, allocator: std.mem.Allocator) !*Manager {
        const mgr = try allocator.create(Manager);
        mgr.* = .{
            .server = server,
            .allocator = allocator,
            .link = .{
                .allocator = allocator,
                .loop = server.wl_server.getEventLoop(),
                .environ = server.environ,
                .session_id = if (server.greeter_mode) null else server.environ.getPosix("REDIWM_LOGIN_SESSION"),
                .context = mgr,
                .wants = wantsInhibitor,
                .lid_acquired = lidAcquired,
                .session_resolved = sessionResolved,
                .lock = startLock,
                .schedule = schedule,
                .sleep = sleep,
                .inspect = inspect,
                .reset = reset,
                .unavailable = unavailable,
            },
        };
        mgr.ensureConnected();
        return mgr;
    }

    const Capabilities = power_capabilities.For(Manager);
    const Requests = power_requests.For(Manager);
    pub const isAvailable = Capabilities.isAvailable;
    pub const unavailableExplanation = Capabilities.unavailableExplanation;
    pub const setCapability = Capabilities.setCapability;
    pub const probeCapabilities = Capabilities.probeCapabilities;
    pub const maybeProbe = Capabilities.maybeProbe;
    pub const queryProbe = Capabilities.queryProbe;
    pub const finishProbeReply = Capabilities.finishProbeReply;

    pub fn ensureConnected(self: *Manager) void {
        _ = self.link.connection() catch {};
    }

    pub fn deinit(self: *Manager) void {
        self.closing = true;
        if (self.command_child) |child| child.detach();
        self.link.deinit();
        self.allocator.destroy(self);
    }

    pub const requestPowerOff = Requests.requestPowerOff;
    pub const requestReboot = Requests.requestReboot;
    pub const requestSuspend = Requests.requestSuspend;
    pub const requestPowerOffAuto = Requests.requestPowerOffAuto;
    pub const requestRebootAuto = Requests.requestRebootAuto;
    pub const requestSuspendAuto = Requests.requestSuspendAuto;
    pub const request = Requests.request;
    pub const beginRequest = Requests.beginRequest;
    pub const startCommand = Requests.startCommand;
    pub const queryCapability = Requests.queryCapability;
    pub const callAction = Requests.callAction;
    pub const queryInhibitors = Requests.queryInhibitors;
    pub const handleInhibitors = Requests.handleInhibitors;
    pub const failed = Requests.failed;
    pub const failedMsg = Requests.failedMsg;
    pub const report = Requests.report;

    pub fn powerIo(self: *Manager) std.Io {
        return self.server.io;
    }

    pub fn reportPowerFailure(self: *Manager, title: []const u8, why: []const u8) void {
        if (self.server.notifications) |notifications|
            _ = notifications.postNotification(i18n.tr("Power"), 0, "", title, why, &.{}, 1, false, true, 4000, "", null) catch {};
    }

    pub fn capabilitiesChanged(self: *Manager) void {
        var iterator = self.server.outputs.iterator(.forward);
        while (iterator.next()) |out| if (out.power_menu) |menu| menu.refreshCapabilities();
    }

    fn from(context: *anyopaque) *Manager {
        return @ptrCast(@alignCast(context));
    }

    fn reset(context: *anyopaque) void {
        const self = from(context);
        self.introspect_done = false;
        self.has_with_flags = false;
        self.has_list_inhibitors = false;
    }

    fn inspect(context: *anyopaque, conn: *dbus.Connection) void {
        Capabilities.inspectApi(from(context), conn);
    }

    fn unavailable(context: *anyopaque, err: dbus.Connection.Failure) void {
        const self = from(context);
        const req = self.pending orelse return;
        if (login.usesCommand(req.kind.loginAction())) return;
        self.pending = null;
        self.failed(req.kind, i18n.tr("Could not reach the system's power service."), err);
    }

    fn wantsInhibitor(context: *anyopaque, which: login.Inhibitor) bool {
        const self = from(context);
        if (self.server.greeter_mode) return false;
        // Let logind (or the new active desktop) own lid events after a VT switch.
        if (which == .lid) if (self.server.session) |session| if (!session.active) return false;
        return switch (which) {
            .lid => self.server.power_policy.enabled() or switch (self.server.config.compositor.lid_close) {
                .ignore, .power_off => true,
                else => false,
            },
            .sleep => self.server.power_policy.lockOnSuspend(self.server),
        };
    }

    fn sessionResolved(context: *anyopaque) void {
        const server = from(context).server;
        server.brightness.sessionResolved();
        server.keyboard_brightness.sessionResolved();
    }

    fn lidAcquired(context: *anyopaque) void {
        from(context).server.power_policy.reconcileLid();
    }

    fn startLock(context: *anyopaque) bool {
        const server = from(context).server;
        if (server.locker == null) Lock.start(server);
        const lock = server.locker orelse return false;
        return !lock.covered();
    }

    fn schedule(context: *anyopaque) void {
        from(context).server.scheduleFrames();
    }

    fn sleep(context: *anyopaque, starting: bool) void {
        const server = from(context).server;
        if (starting) server.deactivateSession() else server.reactivateSession();
    }
};
