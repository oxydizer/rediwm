//! Persistent Linux login-manager observation transport. It uses
//! an explicit bus address and a caller-owned verified lease/challenge.
//! There is NO installed caller, positive authority sender or input proof.
//! A complete observation is only stateComplete(), never a grant.
const std = @import("std");
const dbus = @import("dbus");
const wl = @import("wayland").server.wl;
const wire = dbus.wire;
const grant = @import("authority_grant.zig");
const checked = @import("authority_observation.zig");
const C = dbus.Connection;

const bus = "org.freedesktop.DBus";
const bus_path = "/org/freedesktop/DBus";
const manager = "org.freedesktop.login1.Manager";
const manager_path = "/org/freedesktop/login1";
const session_iface = "org.freedesktop.login1.Session";
const properties = "org.freedesktop.DBus.Properties";
pub const fixture_service = "org.rediwm.SecretService.LoginFixture";
const real_service = "org.freedesktop.login1";
const timeout_ms = 3000;

const LifecycleFence = enum { open, sleeping, terminal };
pub const Status = enum { idle, checking, observed, retired };
pub const Reason = enum { none, transport, bad_reply, bad_signal, stale_request, owner_change, selected_change, lock, removed, sleep, resume_event, shutdown, disconnect };
const Step = enum {
    hello, owner, owner_watch, owner_before_path, path,
    state_watch, lock_watch, removed_watch, sleep_watch, shutdown_watch, inhibit,
    id, uid, active, remote, locked_hint, seat, owner_after_state,
};
const Pending = struct {
    step: Step,
    generation: u64,
    serial: u32,
    /// Borrowed from immutable, owned selected path of this generation.
    path: []const u8,
    expected_sender: []const u8,
};

pub const Observer = struct {
    allocator: std.mem.Allocator,
    loop: *wl.EventLoop,
    conn: ?*C = null,
    service: []const u8 = "",
    session: ?[]u8 = null,
    lease: ?grant.Lease = null,
    challenge: ?grant.Challenge = null,
    last_serial: u64 = 0,
    generation: u64 = 0,
    observation: ?grant.Observation = null,
    status: Status = .idle,
    reason: Reason = .none,
    pending: ?Pending = null,
    /// Informational only. Resume requires a newly issued challenge and
    /// full re-observation; it does not restore input or a previous grant.
    resume_seen: bool = false,
    /// Not reset by start() or transport destruction. A confirmed sleep
    /// must end on its original live owner/transport; lost proof is terminal.
    lifecycle_fence: LifecycleFence = .open,
    late_replies: usize = 0,
    // Optional, externally owned, and restricted to the mock service.
    delay: ?*@import("secret_delay.zig").Delay = null,

    // Borrowed until invalidation or explicit detachment. The callback
    // must only revoke local state, never dispatch or restart this observer.
    loss: ?Loss = null,
    pub const Loss = struct {
        context: *anyopaque,
        revoke: *const fn (*anyopaque) void,
    };

    pub fn watchLoss(self: *Observer, ticket: grant.Ticket, loss: Loss) bool {
        const obs = if (self.observation) |*value| value else return false;
        if (self.status != .observed or self.loss != null or !obs.stateComplete() or
            self.generation != ticket.manager_generation or obs.ticket.manager_generation != self.generation or
            !obs.ticket.challenge.eql(ticket.challenge)) return false;
        self.loss = loss;
        return true;
    }

    pub fn init(allocator: std.mem.Allocator, loop: *wl.EventLoop) Observer {
        return .{ .allocator = allocator, .loop = loop };
    }

    pub fn deinit(self: *Observer) void {
        self.invalidate(.disconnect);
        self.releaseTransport();
    }

    /// Called by the supervisor outside dispatch. Retire callbacks before
    /// destroying their connection and preserve any lifecycle fence.
    pub fn cancel(self: *Observer) void {
        self.invalidate(.stale_request);
        self.releaseTransport();
    }

    fn releaseTransport(self: *Observer) void {
        const old = self.conn;
        self.conn = null;
        self.pending = null;
        if (old) |conn| {
            // Destroy synchronously completes old pending callbacks. They
            // must not mutate the next generation or re-enter its loop.
            conn.on_disconnect = null;
            conn.destroy();
        }
        if (self.session) |session| self.allocator.free(session);
        self.session = null;
        self.lease = null;
        self.challenge = null;
        self.observation = null;
    }

    /// A new observation is explicit, with a fresh supervisor challenge.
    /// No host fallback address, automatic reconnect or resume grant.
    /// Call outside dispatch; the Observer must remain at a stable address.
    pub fn start(self: *Observer, address: []const u8, service: []const u8, lease: grant.Lease, challenge: grant.Challenge) !void {
        // Refuse before touching the existing subscriptions, challenge
        // serial or resume evidence. A new challenge is not a resume.
        if (self.lifecycle_fence != .open) return error.LifecyclePending;
        if (self.delay) |delay| {
            if (!std.mem.eql(u8, service, fixture_service) or delay.fd != null or delay.outcome != .pending)
                return error.InvalidDelayTarget;
        }
        if (!challenge.valid() or challenge.lease_generation != lease.generation or
            challenge.serial <= self.last_serial or lease.session.len == 0 or
            (!std.mem.eql(u8, service, fixture_service) and !std.mem.eql(u8, service, real_service)))
        {
            self.invalidate(.stale_request);
            return error.StaleObservation;
        }
        self.invalidate(.stale_request);
        self.releaseTransport();
        self.generation = std.math.add(u64, self.generation, 1) catch return error.GenerationExhausted;
        self.last_serial = challenge.serial;
        self.status = .checking;
        self.reason = .none;
        self.resume_seen = false;
        self.late_replies = 0;
        errdefer {
            self.invalidate(.transport);
            self.releaseTransport();
        }
        self.session = try self.allocator.dupe(u8, lease.session);
        self.lease = .{ .generation = lease.generation, .session = self.session.?, .uid = lease.uid };
        self.challenge = challenge;
        self.service = if (std.mem.eql(u8, service, real_service)) real_service else fixture_service;
        const conn = try C.openWithFds(self.allocator, self.loop, address, self.delay != null);
        self.conn = conn;
        conn.on_disconnect = .{ .owner = self, .callback = disconnected };
        const serial = try conn.hello(self, onReply);
        try self.track(.hello, serial, bus_path, bus);
    }

    fn invalidate(self: *Observer, reason: Reason) void {
        if (self.lifecycle_fence == .sleeping) switch (reason) {
            .owner_change, .disconnect, .bad_signal, .transport, .removed => {
                self.lifecycle_fence = .terminal;
                self.resume_seen = false;
            },
            else => {},
        };
        if (self.status == .checking or self.status == .observed) {
            self.generation +|= 1; // never reuse a stale callback epoch
            self.reason = reason;
            self.status = .retired;
        }
        if (self.observation) |*obs| obs.retire();
        self.pending = null;
        // Consume before notification, including on cancel and replacement.
        if (self.loss) |loss| {
            self.loss = null;
            loss.revoke(loss.context);
        }
    }

    fn disconnected(owner: ?*anyopaque) void {
        const self: *Observer = @ptrCast(@alignCast(owner orelse return));
        // Bus shutdown may deliver NameOwnerChanged or fail a pending call
        // before close() invokes this callback. Actual EOF is stronger
        // evidence: subscriptions are lost, so no new challenge on this
        // observer can prove a continuously watched lifecycle.
        self.lifecycle_fence = .terminal;
        self.resume_seen = false;
        self.invalidate(.disconnect);
        self.reason = .disconnect;
    }

    fn track(self: *Observer, step: Step, serial: u32, path: []const u8, expected_sender: []const u8) !void {
        if (serial == 0 or self.pending != null or self.status != .checking) return error.UnexpectedCall;
        self.pending = .{ .step = step, .serial = serial, .generation = self.generation, .path = path, .expected_sender = expected_sender };
    }

    fn call(self: *Observer, step: Step, dest: []const u8, path: []const u8, iface: []const u8, member: []const u8, signature: []const u8, body: *const wire.Writer) !void {
        if (self.pending != null or self.status != .checking) return error.UnexpectedCall;
        const conn = self.conn orelse return error.Disconnected;
        const serial = try conn.callWithFlags(dest, path, iface, member, signature, body, self, onReply, timeout_ms, wire.flag_no_auto_start);
        try self.track(step, serial, path, dest);
    }

    fn getOwner(self: *Observer, step: Step) !void {
        var body: wire.Writer = .{ .allocator = self.allocator };
        defer body.deinit();
        try body.string(self.service);
        try self.call(step, bus, bus_path, bus, "GetNameOwner", "s", &body);
    }

    fn getPath(self: *Observer) !void {
        const obs = if (self.observation) |*value| value else return error.NoObservation;
        var body: wire.Writer = .{ .allocator = self.allocator };
        defer body.deinit();
        try body.string(self.lease.?.session);
        try self.call(.path, obs.uniqueOwner(), manager_path, manager, "GetSession", "s", &body);
    }

    fn subscribe(self: *Observer, step: Step) !void {
        if (self.pending != null or self.status != .checking) return error.UnexpectedCall;
        const obs = if (self.observation) |*value| value else return error.NoObservation;
        const conn = self.conn orelse return error.Disconnected;
        const handler: C.SignalHandler = switch (step) {
            .owner_watch => .{ .sender = bus, .path = bus_path, .interface = bus, .member = "NameOwnerChanged", .owner = self, .callback = onSignal },
            .state_watch => .{ .sender = obs.uniqueOwner(), .path = obs.selectedPath() orelse return error.NoPath, .interface = properties, .member = "PropertiesChanged", .owner = self, .callback = onSignal },
            .lock_watch => .{ .sender = obs.uniqueOwner(), .path = obs.selectedPath() orelse return error.NoPath, .interface = session_iface, .member = "Lock", .owner = self, .callback = onSignal },
            .removed_watch => .{ .sender = obs.uniqueOwner(), .path = manager_path, .interface = manager, .member = "SessionRemoved", .owner = self, .callback = onSignal },
            .sleep_watch => .{ .sender = obs.uniqueOwner(), .path = manager_path, .interface = manager, .member = "PrepareForSleep", .owner = self, .callback = onSignal },
            .shutdown_watch => .{ .sender = obs.uniqueOwner(), .path = manager_path, .interface = manager, .member = "PrepareForShutdown", .owner = self, .callback = onSignal },
            else => return error.UnexpectedCall,
        };
        // subscribe registers the local handler before AddMatch and returns
        // its actual serial. Only its confirmed reply advances the observer.
        const serial = try conn.subscribe(handler, self, onReply);
        try self.track(step, serial, bus_path, bus);
    }

    fn getProperty(self: *Observer, step: Step) !void {
        const obs = if (self.observation) |*value| value else return error.NoObservation;
        const path = obs.selectedPath() orelse return error.NoPath;
        const name: []const u8 = switch (step) {
            .id => "Id", .uid => "User", .active => "Active",
            .remote => "Remote", .locked_hint => "LockedHint", .seat => "Seat",
            else => return error.UnexpectedCall,
        };
        var body: wire.Writer = .{ .allocator = self.allocator };
        defer body.deinit();
        try body.string(session_iface);
        try body.string(name);
        try self.call(step, obs.uniqueOwner(), path, properties, "Get", "ss", &body);
    }

    fn onReply(owner: ?*anyopaque, conn: *C, result: C.Failure!wire.Message) void {
        const self: *Observer = @ptrCast(@alignCast(owner orelse return));
        if (self.conn != conn) return;
        if (self.status != .checking or self.pending == null) {
            self.late_replies +|= 1;
            return;
        }
        const request = self.pending.?;
        self.pending = null;
        // Do not trust the D-Bus dispatcher as our only correlation.
        const msg = result catch |err| {
            self.invalidate(if (err == error.Disconnected) .disconnect else .transport);
            return;
        };
        if (request.generation != self.generation or (request.step != .inhibit and !checked.correlatedReply(msg, request.serial, request.expected_sender)))
        {
            self.invalidate(.bad_reply);
            return;
        }
        self.advance(request, msg) catch self.invalidate(.bad_reply);
    }

    fn advance(self: *Observer, request: Pending, msg: wire.Message) !void {
        switch (request.step) {
            .hello => {
                const unique = try checked.busOwnerReply(msg);
                if (!std.mem.eql(u8, unique, self.conn.?.unique_name orelse "")) return error.BadReply;
                try self.getOwner(.owner);
            },
            .owner => {
                self.observation = try grant.Observation.begin(self.challenge.?, self.lease.?, self.generation, msg);
                try self.subscribe(.owner_watch);
            },
            .owner_watch, .state_watch, .lock_watch, .removed_watch, .sleep_watch, .shutdown_watch => {
                const obs = if (self.observation) |*value| value else return error.NoObservation;
                const which: grant.Subscription = switch (request.step) {
                    .owner_watch => .owner_change, .state_watch => .selected_state,
                    .lock_watch => .selected_lock, .removed_watch => .session_removed,
                    .sleep_watch => .sleep, .shutdown_watch => .shutdown, else => unreachable,
                };
                if (!obs.subscribe(obs.ticket, which, msg)) return error.BadReply;
                switch (request.step) {
                    // Close the race between initial owner lookup and the
                    // confirmed match; properties will be read only later.
                    .owner_watch => try self.getOwner(.owner_before_path),
                    .state_watch => try self.subscribe(.lock_watch),
                    .lock_watch => try self.subscribe(.removed_watch),
                    .removed_watch => try self.subscribe(.sleep_watch),
                    .sleep_watch => try self.subscribe(.shutdown_watch),
                    .shutdown_watch => if (self.delay != null) {
                        // All negative watches are armed. Pin the non-activating
                        // call to the checked unique owner, then recheck state.
                        var body: wire.Writer = .{ .allocator = self.allocator };
                        defer body.deinit();
                        const target = try @import("login_manager/logind.zig").encode(.{ .inhibit = .sleep }, &body);
                        try self.call(.inhibit, obs.uniqueOwner(), target.path, target.interface, target.member, target.signature, &body);
                    } else try self.getProperty(.id),
                    else => unreachable,
                }
            },
            .inhibit => {
                const delay = self.delay orelse return error.NoDelay;
                try delay.accept(msg, request.expected_sender, request.serial, request.generation, self.generation);
                try self.getProperty(.id);
            },
            .owner_before_path, .owner_after_state => {
                const obs = if (self.observation) |*value| value else return error.NoObservation;
                const who = try checked.busOwnerReply(msg);
                if (!std.mem.eql(u8, who, obs.uniqueOwner())) return error.BadReply;
                if (request.step == .owner_before_path) {
                    try self.getPath();
                } else {
                    if (!obs.stateComplete()) return error.BadReply;
                    // State is complete, but input_confirmed remains false.
                    self.status = .observed;
                }
            },
            .path => {
                const obs = if (self.observation) |*value| value else return error.NoObservation;
                if (!obs.resolvePath(obs.ticket, msg)) return error.BadReply;
                try self.subscribe(.state_watch);
            },
            .id, .uid, .active, .remote, .locked_hint, .seat => {
                const obs = if (self.observation) |*value| value else return error.NoObservation;
                const field: grant.Field = switch (request.step) {
                    .id => .id, .uid => .uid, .active => .active, .remote => .remote, .locked_hint => .locked_hint, .seat => .seat,
                    else => unreachable,
                };
                if (!obs.property(obs.ticket, request.path, field, msg)) return error.BadReply;
                switch (request.step) {
                    .id => try self.getProperty(.uid),
                    .uid => try self.getProperty(.active),
                    .active => try self.getProperty(.remote),
                    .remote => try self.getProperty(.locked_hint),
                    .locked_hint => try self.getProperty(.seat),
                    .seat => try self.getOwner(.owner_after_state),
                    else => unreachable,
                }
            },
        }
    }

    fn onSignal(owner: ?*anyopaque, conn: *C, msg: wire.Message) anyerror!void {
        const self: *Observer = @ptrCast(@alignCast(owner orelse return));
        if (self.conn != conn) return;
        const member = msg.headers.member orelse return;
        if (std.mem.eql(u8, member, "NameOwnerChanged")) {
            const changed = checked.changedOwner(msg, self.service) catch {
                self.invalidate(.bad_signal);
                return;
            };
            if (changed != null) self.invalidate(.owner_change);
            return;
        }
        const obs = if (self.observation) |*value| value else return;
        if (msg.kind != .signal or msg.headers.unix_fds != 0 or !std.mem.eql(u8, msg.headers.sender orelse "", obs.uniqueOwner())) {
            self.invalidate(.bad_signal);
            return;
        }
        const path = msg.headers.path orelse "";
        const iface = msg.headers.interface orelse "";
        const selected = obs.selectedPath() orelse return;
        if (std.mem.eql(u8, member, "Lock") and std.mem.eql(u8, path, selected) and std.mem.eql(u8, iface, session_iface)) {
            self.invalidate(if (checked.lockSignal(msg, obs.uniqueOwner(), selected)) .lock else .bad_signal);
        } else if (std.mem.eql(u8, member, "PropertiesChanged") and std.mem.eql(u8, path, selected) and std.mem.eql(u8, iface, properties)) {
            // Any selected property mutation makes the old snapshot stale.
            // No need to interpret a partial change as an affirmative state.
            self.invalidate(.selected_change);
        } else if (std.mem.eql(u8, path, manager_path) and std.mem.eql(u8, iface, manager)) {
            var body = msg.body;
            if (std.mem.eql(u8, member, "SessionRemoved")) {
                if (!std.mem.eql(u8, msg.headers.signature, "so")) {
                    self.invalidate(.bad_signal);
                    return;
                }
                const id = body.string() catch { self.invalidate(.bad_signal); return; };
                const removed_path = body.objectPath() catch { self.invalidate(.bad_signal); return; };
                body.done() catch { self.invalidate(.bad_signal); return; };
                if (std.mem.eql(u8, id, self.lease.?.session) or std.mem.eql(u8, removed_path, selected)) self.invalidate(.removed);
            } else if (std.mem.eql(u8, member, "PrepareForSleep") or std.mem.eql(u8, member, "PrepareForShutdown")) {
                if (!std.mem.eql(u8, msg.headers.signature, "b")) {
                    self.invalidate(.bad_signal);
                    return;
                }
                const beginning = body.boolean() catch { self.invalidate(.bad_signal); return; };
                body.done() catch { self.invalidate(.bad_signal); return; };
                if (std.mem.eql(u8, member, "PrepareForSleep")) {
                    if (beginning) {
                        if (self.lifecycle_fence == .open) self.lifecycle_fence = .sleeping;
                        self.resume_seen = false;
                        self.invalidate(.sleep);
                    } else {
                        // Sender/path/interface and live connection already
                        // checked. Owner loss, EOF or malformed traffic makes
                        // this fence terminal, even if the old peer resumes.
                        if (self.lifecycle_fence == .sleeping) {
                            self.lifecycle_fence = .open;
                            self.resume_seen = true;
                        }
                        self.invalidate(.resume_event);
                    }
                } else {
                    // Even a cancellation is not qualified here. Terminal
                    // until the observer/login is explicitly replaced by its
                    // future qualified supervisory owner.
                    self.lifecycle_fence = .terminal;
                    self.resume_seen = false;
                    self.invalidate(.shutdown);
                }
            }
        }
    }
};
