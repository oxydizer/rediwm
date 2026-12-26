//! Host the shared production power requests and probing on the native
//! login-manager connection. No extra bus or command implementation.
const std = @import("std");
const dbus = @import("dbus");
const Child = @import("child.zig");
const power = @import("power.zig");
const Link = @import("power_link.zig");
const login = @import("login_manager.zig");
const i18n = @import("i18n");

pub const Manager = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    link: *Link,
    context: *anyopaque,
    report_failure: *const fn (*anyopaque, []const u8, []const u8) void,
    changed: *const fn (*anyopaque) void,
    /// Set only by a supervised login that has the seat. Nested and
    /// inherited-DRM-fd qualification sessions cannot ask to power off. It
    /// need not be the primary login, or one with a known desktop name: the
    /// login manager decides who may, as it does for the classic session.
    managed_login: bool,
    introspect_done: bool = false,
    has_with_flags: bool = false,
    has_list_inhibitors: bool = false,
    can_poweroff: power.Capability = .unknown,
    can_reboot: power.Capability = .unknown,
    can_suspend: power.Capability = .unknown,
    probing: bool = false,
    probe_replies_pending: u8 = 0,
    want_probe: bool = false,
    pending: ?power.Request = null,
    command_child: ?*Child = null,
    command_tool: []const u8 = "",
    closing: bool = false,
    capability_generation: ?u64 = null,

    const Capabilities = @import("power_capabilities.zig").For(Manager);
    const Requests = @import("power_requests.zig").For(Manager);
    pub const isAvailable = Capabilities.isAvailable;
    pub const unavailableExplanation = Capabilities.unavailableExplanation;
    pub const setCapability = Capabilities.setCapability;
    pub const probeCapabilities = Capabilities.probeCapabilities;
    pub const maybeProbe = Capabilities.maybeProbe;
    pub const queryProbe = Capabilities.queryProbe;
    pub const finishProbeReply = Capabilities.finishProbeReply;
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
        return self.io;
    }

    pub fn reportPowerFailure(self: *Manager, title: []const u8, why: []const u8) void {
        self.report_failure(self.context, title, why);
    }

    pub fn capabilitiesChanged(self: *Manager) void {
        self.capability_generation = self.link.owner_generation;
        self.changed(self.context);
    }

    pub fn inspect(self: *Manager, conn: *dbus.Connection) void {
        Capabilities.inspectApi(self, conn);
    }

    pub fn unavailable(self: *Manager, err: dbus.Connection.Failure) void {
        const req = self.pending orelse return;
        if (login.usesCommand(req.kind.loginAction())) return;
        self.pending = null;
        self.failed(req.kind, i18n.tr("Could not reach the system's power service."), err);
    }

    pub fn reset(self: *Manager) void {
        self.introspect_done = false;
        self.has_with_flags = false;
        self.has_list_inhibitors = false;
        self.can_poweroff = .unknown;
        self.can_reboot = .unknown;
        self.can_suspend = .unknown;
        self.capabilitiesChanged();
    }

    pub fn canRequest(self: *const Manager, kind: power.Kind) bool {
        const cap = switch (kind) {
            .poweroff => self.can_poweroff,
            .reboot => self.can_reboot,
            .@"suspend" => self.can_suspend,
        };
        // Require a completed positive capability probe, which the command
        // backend otherwise bypasses, and a verified login's own session.
        const identified = self.link.session_id == null or self.link.session_path != null;
        return self.managed_login and !self.closing and self.pending == null and
            self.link.signal_sender != null and identified and
            self.capability_generation == self.link.owner_generation and
            !self.link.locked and (cap == .yes or cap == .challenge);
    }

    pub fn request(self: *Manager, kind: power.Kind) bool {
        if (!self.canRequest(kind)) return false;
        self.beginRequest(.{ .kind = kind, .interactive = true });
        return true;
    }

    pub fn open(self: *Manager) void {
        if (!self.managed_login) return;
        _ = self.link.connection() catch return;
        // A newly opened menu must not use availability from a prior
        // login-manager owner or an earlier policy probe.
        self.can_poweroff = .unknown;
        self.can_reboot = .unknown;
        self.can_suspend = .unknown;
        self.capability_generation = null;
        self.probeCapabilities();
    }

    pub fn deinit(self: *Manager) void {
        self.closing = true;
        if (self.command_child) |child| child.detach();
    }
};

fn ignoreChange(_: *anyopaque) void {}
fn ignoreFailure(_: *anyopaque, _: []const u8, _: []const u8) void {}

test "native power actions refuse nested, unknown, locked or unverified power requests" {
    var value: u8 = 0;
    var link: Link = undefined;
    link.signal_sender = null;
    link.session_path = null;
    link.session_id = "1";
    link.locked = false;
    link.owner_generation = 0;
    var mgr: Manager = .{ .allocator = std.testing.allocator, .io = undefined, .link = &link, .context = &value, .report_failure = ignoreFailure, .changed = ignoreChange, .managed_login = false };
    try std.testing.expect(!mgr.canRequest(.poweroff));
    mgr.managed_login = true;
    mgr.can_poweroff = .yes;
    try std.testing.expect(!mgr.canRequest(.poweroff));
    link.signal_sender = ":1.8";
    mgr.capability_generation = 0;
    try std.testing.expect(!mgr.canRequest(.poweroff));
    link.session_path = @constCast("/session");
    try std.testing.expect(mgr.canRequest(.poweroff));
    // A login that could not be verified has no session to wait for.
    link.session_path = null;
    link.session_id = null;
    try std.testing.expect(mgr.canRequest(.poweroff));
    mgr.managed_login = false;
    try std.testing.expect(!mgr.canRequest(.poweroff));
    mgr.managed_login = true;
    try std.testing.expect(!mgr.canRequest(.reboot));
    link.locked = true;
    try std.testing.expect(!mgr.canRequest(.poweroff));
    link.locked = false;
    mgr.pending = .{ .kind = .@"suspend", .interactive = true };
    try std.testing.expect(!mgr.canRequest(.poweroff));
    mgr.pending = null;
    mgr.can_poweroff = .challenge;
    try std.testing.expect(mgr.canRequest(.poweroff));
    mgr.can_poweroff = .no;
    try std.testing.expect(!mgr.request(.poweroff));
}
