//! Session-owner custody for a future provider. No installed entry point or
//! service activation is wired here. The only caller in this increment is the
//! disposable supervisor fixture with a real acquired synthetic lease.
//! Production must supply the actual verified local login Publication, an
//! independently qualified installed binary and trusted lifecycle events.
const std = @import("std");
const platform = @import("platform");
const probe = @import("../secret_service/startup_probe.zig");
const socket = @import("../secret_service/lifecycle_socket.zig");
const protocol = @import("../secret_service/lifecycle_channel.zig");
const Delay = @import("secret_delay.zig").Delay;
const transport = @import("authority_observer.zig");
const authority = @import("authority_grant.zig");
const proc = @import("../system_monitor/proc.zig");

const Pid = platform.child.Pid;
const Handle = platform.child.Handle;
const c = std.c;
extern fn rediwm_secret_supervisor_spawn([*:0]const u8, [*:null]const ?[*:0]const u8, [*:null]const ?[*:0]const u8, c_int, *Pid) c_int;

pub const inherited_fd: c_int = 3;
const first_grace_ms = 1000;
const term_grace_ms = 1000;
const kill_grace_ms = 2000;

pub const StopEvidence = struct {
    terminal_delivered: bool,
    escalated: bool,
    group_leader_only: bool,
    group_cleanup_requested: bool,
    status: u32,

    pub fn voluntaryTerminal(self: StopEvidence) bool {
        return self.terminal_delivered and !self.escalated and self.group_leader_only and !self.group_cleanup_requested and std.posix.W.IFEXITED(self.status) and std.posix.W.EXITSTATUS(self.status) == 0;
    }
};

pub const Owned = struct {
    pid: Pid,
    handle: ?Handle,
    sender: socket.Sender,
    status: ?u32 = null,
    stop_evidence: ?StopEvidence = null,

    /// A report comes from the verified session owner, not a provider client.
    /// Send failure retires the channel and stops its owned process.
    pub fn report(self: *Owned, event: protocol.Event) !void {
        if (self.handle == null) return error.ProviderRetired;
        self.sender.send(event) catch |err| {
            _ = self.stop(null) catch {};
            return err;
        };
    }

    /// Poll this handle alongside the session's existing process/signal
    /// sources. The original child remains unreaped until this owner stops.
    pub fn exited(self: *const Owned) bool {
        return if (self.handle) |handle| handle.exited() else true;
    }

    /// EOF and terminal reports both inhibit further publishing. Keep the
    /// process identity until it exits, stop the group if it is stuck, and
    /// never wait indefinitely in a session shutdown.
    pub fn stop(self: *Owned, terminal_event: ?protocol.Event) !u32 {
        return self.stopImpl(terminal_event, false);
    }

    fn stopImpl(self: *Owned, terminal_event: ?protocol.Event, request_proof: bool) !u32 {
        if (self.handle == null) return self.status orelse error.ProviderNotReaped;
        self.stop_evidence = null;
        const terminal_delivered = if (terminal_event) |event| blk: {
            self.sender.send(event) catch break :blk false;
            break :blk true;
        } else false;
        self.sender.close();
        var escalated = false;
        if (!self.awaitExit(first_grace_ms)) {
            // Record the escalation attempt before signaling. Even if the
            // child races this signal or handles TERM with exit(0), it did
            // not meet the voluntary terminal-retirement deadline.
            escalated = true;
            self.handle.?.signal(.TERM) catch {};
            if (!self.awaitExit(term_grace_ms)) {
                // The unreaped leader reserves its group identity.
                platform.child.signalGroup(self.pid, .KILL);
                self.handle.?.signal(.KILL) catch {};
                if (!self.awaitExit(kill_grace_ms)) return error.ProviderStopTimedOut;
            }
        }
        // Inspect only while the original leader is still reserved. A known
        // survivor or incomplete scan refuses the proof. For the one eligible
        // voluntary candidate, do NOT kill the group: forced cleanup must
        // not make the subsequent absence check falsely positive.
        const group_leader_only = request_proof and terminal_delivered and !escalated and self.groupLeaderOnly();
        const group_cleanup_requested = !group_leader_only;
        if (group_cleanup_requested) platform.child.signalGroup(self.pid, .KILL);
        // If the candidate still has a group after collection, refuse the
        // barrier. Never signal or reap a possibly recycled numeric PGID.
        // This private fixture does not qualify escaped production children.
        const status = platform.child.reap(self.pid) orelse return error.ProviderNotReaped;
        self.handle.?.close();
        self.handle = null;
        self.status = status;
        self.stop_evidence = .{ .terminal_delivered = terminal_delivered, .escalated = escalated, .group_leader_only = group_leader_only, .group_cleanup_requested = group_cleanup_requested, .status = status };
        return status;
    }

    fn terminalReceipt(self: *Owned, event: ?protocol.Event) !bool {
        _ = try self.stopImpl(event, true);
        switch (event orelse return false) {
            .session_ended, .bus_lost, .compositor_lost => {},
            else => return false,
        }
        const evidence = self.stop_evidence orelse return false;
        return evidence.voluntaryTerminal() and self.groupRetired();
    }

    fn awaitExit(self: *const Owned, timeout_ms: i32) bool {
        const handle = self.handle orelse return true;
        const deadline = platform.clock.monotonicMs() + timeout_ms;
        while (true) {
            if (handle.exited()) return true;
            const remaining = deadline - platform.clock.monotonicMs();
            if (remaining <= 0) return false;
            var fds = [_]std.posix.pollfd{.{ .fd = handle.fd, .events = std.posix.POLL.IN, .revents = 0 }};
            const result = c.poll(&fds, 1, @intCast(remaining));
            if (result == 0) return handle.exited();
            if (result < 0 and std.posix.errno(result) != .INTR) return false;
        }
    }

    /// A bounded process-group snapshot while the unreaped leader reserves
    /// its identity. A known other group member or an ambiguous lookup
    /// prevents a positive barrier. This is a private fixture prerequisite,
    /// not a containment proof for arbitrary escaping production helpers.
    fn groupLeaderOnly(self: *const Owned) bool {
        if (self.handle == null or !self.exited()) return false;
        var list = proc.List.open() orelse return false;
        defer list.close();
        const Inspector = struct {
            deadline: i64,

            pub fn withinDeadline(inspector: @This()) bool {
                return platform.clock.monotonicMs() < inspector.deadline;
            }

            pub fn group(_: @This(), pid: i32) error{UnknownGroup}!?i32 {
                const value = proc.c.getpgid(pid);
                if (value >= 0) return value;
                if (std.posix.errno(value) == .SRCH) return null;
                return error.UnknownGroup;
            }
        };
        return proc.onlyGroupLeader(&list, self.pid, Inspector{ .deadline = platform.clock.monotonicMs() + kill_grace_ms });
    }

    /// After leader collection, use only a read-only, immediate absence
    /// check. Never signal or waitpid by a numeric PGID after leader release:
    /// it may have been reused. Presence or ambiguity refuses acknowledgement.
    fn groupRetired(self: *const Owned) bool {
        if (self.handle != null or self.status == null) return false;
        const result = c.kill(-self.pid, @enumFromInt(0));
        return result < 0 and std.posix.errno(result) == .SRCH;
    }

    pub fn deinit(self: *Owned) void {
        _ = self.stop(null) catch {};
        // A stuck provider must never cause a replacement launch; caller
        // must treat stop failure as terminal for its supervised session.
        if (self.handle) |handle| handle.close();
        self.handle = null;
    }
};

/// No environment-derived primary flag. Only a successfully acquired
/// Publication from the verified login path qualifies startup. The fixture
/// instantiates the same lease type with its own synthetic login bus.
pub fn start(lease: anytype, enabled: bool, qualified_provider_installed: bool, allocator: std.mem.Allocator, address: []const u8, comptime name: []const u8, path: [:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) !?Owned {
    const primary = lease orelse return null;
    if (!enabled or !qualified_provider_installed or !primary.hasPrimaryLease()) return null;
    // A first read-only, non-activating probe at the session boundary.
    // The fresh provider independently performs two complete negative
    // probes immediately before its own one-shot no-queue claim.
    if (probe.availability(allocator, address, name) != .none or !primary.hasPrimaryLease()) return null;

    var pair = try socket.Pair.create();
    defer pair.close();
    const receiver = try pair.receiver.releaseForSpawn();
    var receiver_owned = true;
    defer if (receiver_owned) {
        _ = c.close(receiver);
    };
    var pid: Pid = 0;
    if (rediwm_secret_supervisor_spawn(path.ptr, argv, envp, receiver, &pid) != 0)
        return error.ProviderSpawnFailed;
    _ = c.close(receiver);
    receiver_owned = false;
    const handle = Handle.open(pid) catch |err| {
        pair.sender.close();
        platform.child.signalGroup(pid, .KILL);
        // No arbitrary PID signal: this is the current unreaped child.
        const deadline = platform.clock.monotonicMs() + kill_grace_ms;
        while (platform.clock.monotonicMs() < deadline) {
            if (platform.child.reap(pid) != null) return err;
            var fds = [_]std.posix.pollfd{.{ .fd = -1, .events = 0, .revents = 0 }};
            _ = c.poll(&fds, 1, 10);
        }
        return error.ProviderNotReaped;
    };
    const sender = pair.sender;
    pair.sender.fd = null;
    return .{ .pid = pid, .handle = handle, .sender = sender };
}

/// One private watch, one owned child and one terminal operation. The worker
/// alone accesses mutable Owned fields until it publishes completion. The
/// polling thread alone holds and releases the delay. No reply can grant input.
pub const Retirement = struct {
    thread: ?std.Thread = null,
    wake_fd: c_int = -1,
    consumed: bool = false,
    deadline: ?i64 = null,
    delay: *Delay = undefined,
    generation: u64 = 0,
    publication: u64 = 0,
    // Borrowed from the supervisor publication until shutdown joins.
    lease: ?authority.Lease = null,
    invalidated: bool = false,
    done: std.atomic.Value(bool) = .init(false),
    voluntary: bool = false,
    failure: ?anyerror = null,

    fn begin(self: *Retirement, owned: *Owned, event: ?protocol.Event, delay: *Delay, generation: u64, publication: u64, deadline: i64) !void {
        if (self.thread != null or self.done.load(.acquire)) return error.RetirementConsumed;
        self.wake_fd = platform.wake.create() orelse return error.NoRetirementWake;
        errdefer {
            _ = c.close(self.wake_fd);
            self.wake_fd = -1;
            self.deadline = null;
        }
        self.delay = delay;
        self.generation = generation;
        self.publication = publication;
        self.deadline = deadline;
        self.thread = try std.Thread.spawn(.{}, run, .{ self, owned, event });
    }

    fn run(self: *Retirement, owned: *Owned, event: ?protocol.Event) void {
        defer {
            self.done.store(true, .release);
            platform.wake.signal(self.wake_fd);
        }
        if (owned.handle != null) self.voluntary = owned.terminalReceipt(event) catch |err| {
            self.failure = err;
            return;
        };
    }

    pub fn fd(self: *const Retirement) c_int {
        // A late wake still unblocks deferred orphan reaping.
        return if (self.consumed) -1 else self.wake_fd;
    }

    fn verified(self: *Retirement, publication: u64, current: ?authority.Lease) bool {
        if (self.lease == null or current == null or !self.lease.?.matches(current.?) or
            self.publication == 0 or self.publication != publication or self.generation == 0 or
            self.generation != self.delay.generation) self.invalidated = true;
        return !self.invalidated and self.done.load(.acquire) and self.voluntary;
    }

    pub fn dispatch(self: *Retirement, publication: u64, current: ?authority.Lease, readable: bool, input_pending: bool) void {
        // Process queued session packets before trusting a simultaneous
        // completion. Leave its wake readable, but still enforce cutoff.
        if (readable and !input_pending) {
            platform.wake.drain(self.wake_fd);
            self.consumed = true;
        }
        const cutoff = self.deadline orelse return;
        if (self.delay.advance(self.verified(publication, current) and !input_pending, cutoff)) self.deadline = null;
    }

    // Only after leaving the poll loop, before descendant cleanup or restart.
    fn join(self: *Retirement, publication: u64, target: anytype) !void {
        const thread = self.thread orelse return;
        // Even if teardown wins the race, a slow worker must not extend
        // the delay budget. Join only after settling descriptor custody.
        if (self.deadline) |cutoff| {
            while (!self.done.load(.acquire)) {
                const left = cutoff - platform.clock.monotonicMs();
                if (left <= 0) break;
                var fds = [_]std.posix.pollfd{.{ .fd = self.wake_fd, .events = std.posix.POLL.IN, .revents = 0 }};
                const n = c.poll(&fds, 1, @intCast(left));
                if (n < 0 and std.posix.errno(n) != .INTR) break;
            }
            const current = if (target) |source| source.verifiedLease() else null;
            self.delay.finish(self.verified(publication, current), cutoff);
            self.deadline = null;
        }
        thread.join();
        self.thread = null;
        _ = c.close(self.wake_fd);
        self.wake_fd = -1;
        if (self.failure) |err| return err;
    }
};

/// Opt-in bridge inside the real login supervisor's poll loop. The caller
/// must already own both the verified primary lease and the provider handle.
/// Generic activation readiness is NOT an attestation of unlocked input.
/// Authority-ready requires a separately verified lifecycle signal source;
/// only the synthetic compositor exercises that assertion in this increment.
pub const Relay = struct {
    owned: *Owned,
    retirement: ?*Retirement = null,
    published: bool = false,
    publication_generation: u64 = 0,
    published_lease: ?authority.Lease = null,
    grant: authority.Gate = .{},
    // Private observation only. The caller owns a stable observer and
    // dedicated event loop for the lifetime of this relay.
    watch: ?struct { observer: *transport.Observer, address: []const u8 } = null,
    watch_generation: ?u64 = null,
    // Null in installed paths. The private fixture explicitly installs a
    // synthetic observation verifier; no echo or ambient token proves input.
    verifier: ?*const fn (authority.Challenge, authority.Lease) ?authority.Verification = null,
    retired: bool = false,
    receipt: ?*const fn (u64, protocol.Event) void = null,
    authority_receipt: ?*const fn () void = null,

    pub fn active(self: *const Relay) bool {
        return !self.retired and self.owned.handle != null;
    }

    pub fn fd(self: *const Relay) c_int {
        return if (self.active()) self.owned.handle.?.fd else -1;
    }

    fn revoke(self: *Relay) void {
        self.grant.revoke();
        self.watch_generation = null;
        if (self.watch) |watch| watch.observer.cancel();
    }

    fn delayCustody(self: *const Relay) ?*@import("secret_delay.zig").Delay {
        const watch = self.watch orelse return null;
        return watch.observer.delay;
    }

    pub fn observationFd(self: *const Relay) c_int {
        if (!self.active() or self.watch_generation == null) return -1;
        return self.watch.?.observer.loop.getFd();
    }

    fn bound(self: *const Relay, lease: ?authority.Lease) bool {
        const observer = self.watch.?.observer;
        const challenge = observer.challenge orelse return false;
        const selected = observer.lease orelse return false;
        return self.currentLease(lease) and selected.matches(lease.?) and
            self.watch_generation == observer.generation and
            challenge.publication_generation == self.publication_generation and
            (observer.status == .checking or observer.status == .observed);
    }

    /// Sample the actual lease on both sides of callback dispatch. Never
    /// tear down a connection from inside its own D-Bus callbacks.
    pub fn dispatchObservation(self: *Relay, target: anytype, events: i16) !void {
        if (self.watch_generation == null) return;
        if (!self.bound(target.verifiedLease()) or events & ~@as(i16, std.posix.POLL.IN) != 0)
            return self.stop(.bus_lost);
        if (events == 0) return;
        self.watch.?.observer.loop.dispatch(0) catch return self.stop(.bus_lost);
        if (!self.bound(target.verifiedLease())) return self.stop(.bus_lost);
    }

    /// Private delay custody excludes synchronous publication and its
    /// readiness reply. Pin the refusal even if the worker completes later.
    pub fn refusePublication(self: *Relay) !bool {
        const job = self.retirement orelse return false;
        const delay = self.delayCustody() orelse return false;
        if (delay.fd == null and (job.thread == null or job.consumed)) return false;
        job.invalidated = true;
        try self.stop(.session_ended);
        return true;
    }

    /// Revoke before invoking the actual publication transaction. The
    /// private actor fences dispatch before reading/writing bus traffic.
    /// Live exposure additionally requires completed retirement ACK before
    /// publication; queued control is not a production acknowledgement.
    pub fn beforePublication(self: *Relay) !void {
        if (try self.refusePublication()) return error.RetirementPending;
        const was_published = self.published_lease != null;
        if (was_published and self.delayCustody() != null) return self.stop(.session_ended);
        self.revoke();
        self.published = false;
        self.published_lease = null;
        if (was_published) try self.forward(.screen_locked);
    }

    pub fn publishResult(self: *Relay, ok: bool, lease: ?authority.Lease) !void {
        if (try self.refusePublication()) return;
        if (!self.active()) return;
        if (!ok or lease == null) return self.stop(.bus_lost);
        // A caller must revoke prior authority before publication.
        if (self.published or self.published_lease != null) return self.stop(.bus_lost);
        self.publication_generation = std.math.add(u64, self.publication_generation, 1) catch return self.stop(.bus_lost);
        self.revoke();
        self.published_lease = lease;
        self.published = true;
        if (self.watch) |watch| {
            // Observation cannot mint a response ticket or coexist with
            // synthetic positive verification. One query per publication.
            if (self.verifier != null) return self.stop(.bus_lost);
            var nonce: [16]u8 = undefined;
            @import("login_sys.zig").random(&nonce) catch return self.stop(.bus_lost);
            watch.observer.start(watch.address, transport.fixture_service, lease.?, .{
                .serial = self.publication_generation,
                .publication_generation = self.publication_generation,
                .lease_generation = lease.?.generation,
                .nonce = nonce,
            }) catch return self.stop(.bus_lost);
            self.watch_generation = watch.observer.generation;
            if (self.observationFd() < 0) return self.stop(.bus_lost);
        }
    }

    fn currentLease(self: *const Relay, lease: ?authority.Lease) bool {
        return self.published and self.published_lease != null and lease != null and self.published_lease.?.matches(lease.?);
    }

    pub fn requestAuthority(self: *Relay, lease: ?authority.Lease, nonce: [16]u8) !?authority.Challenge {
        if (!self.active()) return null;
        if (self.watch != null or self.verifier == null or !self.currentLease(lease)) {
            try self.stop(.bus_lost);
            return null;
        }
        return self.grant.begin(lease.?, self.publication_generation, nonce) catch {
            try self.stop(.compositor_lost);
            return null;
        };
    }

    pub fn confirmAuthority(self: *Relay, response: authority.Challenge, lease: ?authority.Lease) !void {
        if (!self.active()) return;
        if (!self.currentLease(lease) or !self.grant.expected(response)) return self.stop(.compositor_lost);
        // Only a separate verifier may produce evidence. The response
        // contains no booleans or claims about trust or current input state.
        const verifier = self.verifier orelse return self.stop(.compositor_lost);
        if (!self.grant.accept(response, lease.?, verifier(response, lease.?))) return self.stop(.compositor_lost);
        if (self.authority_receipt) |receipt| receipt();
    }

    fn authorityCurrent(self: *const Relay, lease: ?authority.Lease) bool {
        return self.watch == null and self.currentLease(lease) and self.grant.current(lease.?, self.publication_generation);
    }

    fn forward(self: *Relay, event: protocol.Event) !void {
        if (!self.active()) return;
        try self.owned.report(event);
        if (self.receipt) |receipt| receipt(self.owned.sender.sequence.next - 1, event);
    }

    pub fn lockChanged(self: *Relay, locked: bool, lease: ?authority.Lease) !void {
        if (locked) {
            if (self.delayCustody() != null) return self.stop(.session_ended);
            self.revoke();
            return self.forward(.screen_locked);
        }
        if (self.published and !self.currentLease(lease)) return self.stop(.bus_lost);
        if (self.authorityCurrent(lease)) try self.forward(.ready_unlocked);
    }

    pub fn suspended(self: *Relay) !void {
        // Resume is never an automatic unlock. Only a separate verified
        // compositor unlock report can make a new local prompt possible.
        if (self.delayCustody() != null) return self.stop(.session_ended);
        self.revoke();
        try self.forward(.suspended);
    }

    /// A deliberately terminal retirement fence. Refuse a positive reply
    /// unless the caller already verified primary lease and authority,
    /// terminal delivery succeeded, exit was voluntary without escalation,
    /// and the isolated group is gone. This
    /// never restarts the provider, even after later ready/unlock reports.
    pub fn retirementBarrier(self: *Relay, lease: ?authority.Lease) !bool {
        const qualified = self.active() and self.authorityCurrent(lease);
        if (!qualified) {
            try self.stop(.session_ended);
            return false;
        }
        self.retired = true;
        self.revoke();
        self.published_lease = null;
        self.published = false;
        return self.owned.terminalReceipt(.session_ended);
    }

    pub fn shutdown(self: *Relay, event: protocol.Event, target: anytype) !void {
        try self.stop(event);
        if (self.retirement) |job| try job.join(self.publication_generation, target);
    }

    pub fn stop(self: *Relay, event: ?protocol.Event) !void {
        if (self.retirement) |job| if (job.thread != null) return;
        if (self.retirement) |job| job.lease = self.published_lease;
        const generation = if (self.watch) |watch| blk: {
            const challenge = watch.observer.challenge orelse break :blk 0;
            const lease = self.published_lease orelse break :blk 0;
            if (challenge.publication_generation != self.publication_generation or challenge.lease_generation != lease.generation)
                break :blk 0;
            break :blk self.watch_generation orelse 0;
        } else 0;
        const custody = self.delayCustody();
        const deadline = if (custody != null) platform.clock.monotonicMs() + first_grace_ms + term_grace_ms + kill_grace_ms else 0;
        self.retired = true;
        self.revoke();
        self.published_lease = null;
        self.published = false;
        if (custody) |delay| {
            if (delay.fd != null) {
                if (self.retirement) |job| {
                    // If worker creation fails retain the original synchronous
                    // cleanup path and its deadline. Never abandon custody.
                    if (job.begin(self.owned, event, delay, generation, self.publication_generation, deadline)) |_| return else |_| {}
                }
                // Only this opt-in private lane holds a delay. The same
                // terminal proof gates early close, never a positive ACK.
                var receipt = false;
                defer delay.finish(receipt and generation != 0 and generation == delay.generation and
                    self.retirement == null, deadline);
                if (self.owned.handle != null) receipt = try self.owned.terminalReceipt(event);
                return;
            }
        }
        if (self.owned.handle != null) _ = try self.owned.stop(event);
    }
};
