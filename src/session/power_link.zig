//! The login manager connection, its verified signal owner, inhibitors and
//! lock reports are independent of the compositor backend. The host supplies
//! policy and presentation callbacks and outlives this link.
const std = @import("std");
const dbus = @import("dbus");
const wl = @import("wayland").server.wl;
const login = @import("login_manager.zig");
const power_inhibitors = @import("power_inhibitors.zig");
const power_session = @import("power_session.zig");
const power_bus = @import("power_bus.zig");
const Manager = @This();

pub const call_timeout_ms: u32 = 5000;
/// How long PrepareForSleep waits for the lock to reach the screen. logind
/// itself gives up on delay inhibitors after InhibitDelayMaxSec (5 s default).
pub const sleep_lock_timeout_ms: i32 = 2000;

allocator: std.mem.Allocator,
loop: *wl.EventLoop,
environ: std.process.Environ,
session_id: ?[]const u8,
context: *anyopaque,
wants: *const fn (*anyopaque, Inhibitor) bool,
/// True while the lock needs a presentation before sleep.
lock: *const fn (*anyopaque) bool,
schedule: *const fn (*anyopaque) void,
lid_acquired: ?*const fn (*anyopaque) void = null,
session_resolved: ?*const fn (*anyopaque) void = null,
sleep: ?*const fn (*anyopaque, bool) void = null,
inspect: ?*const fn (*anyopaque, *dbus.Connection) void = null,
reset: ?*const fn (*anyopaque) void = null,
unavailable: ?*const fn (*anyopaque, dbus.Connection.Failure) void = null,
closing: bool = false,
conn: ?*dbus.Connection = null,
signal_sender: ?[]const u8 = null,
hello_done: bool = false,
lid_fd: ?std.posix.fd_t = null,
lid_pending: bool = false,
/// The "sleep" delay inhibitor held while `lock_on_suspend` is on.
sleep_fd: ?std.posix.fd_t = null,
sleep_pending: bool = false,
/// PrepareForSleep(true) until the lock covers every output.
sleep_waiting: bool = false,
sleep_timer: ?*wl.EventSource = null,
/// This login's logind session object, for Lock and LockedHint.
session_path: ?[]u8 = null,
// Observed only from a complete reply by the current unique login owner.
session_generation: ?u64 = null,
session_pending: bool = false,
/// What the lock last announced, and what logind was last told.
locked: bool = false,
locked_hint: ?bool = null,
owner_generation: u64 = 0,
owner_changed: bool = false,

pub const Inhibitor = login.Inhibitor;
pub const OwnerRequest = struct { manager: *Manager, generation: u64, inhibitor: Inhibitor = .lid };

pub const inhibitorFd = power_inhibitors.inhibitorFd;
pub const inhibitorPending = power_inhibitors.inhibitorPending;
pub const releaseInhibitor = power_inhibitors.releaseInhibitor;
pub const syncInhibitors = power_inhibitors.syncInhibitors;
pub const acquireInhibitor = power_inhibitors.acquireInhibitor;
pub const resetSignalOwner = power_inhibitors.resetSignalOwner;
pub const lockForSleep = power_inhibitors.lockForSleep;
pub const lockCovered = power_inhibitors.lockCovered;
pub const finishSleepWait = power_inhibitors.finishSleepWait;
pub const lockChanged = power_inhibitors.lockChanged;

// ---- lock before sleep, logind Lock and LockedHint --------------------

pub const loginSessionId = power_session.loginSessionId;
pub const watchSession = power_session.watchSession;
pub const forgetSession = power_session.forgetSession;
pub const syncLockedHint = power_session.syncLockedHint;
pub const onDisconnect = power_session.onDisconnect;
pub const watchSignalOwner = power_session.watchSignalOwner;

pub const connection = power_bus.connection;
pub const subscribeSignals = power_bus.subscribeSignals;

pub fn deinit(self: *Manager) void {
    self.closing = true;
    self.releaseInhibitor(.lid);
    self.releaseInhibitor(.sleep);
    if (self.sleep_timer) |timer| timer.remove();
    if (self.conn) |conn| conn.destroy();
    if (self.signal_sender) |sender| self.allocator.free(sender);
    if (self.session_path) |path| self.allocator.free(path);
}
