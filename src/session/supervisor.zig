//! Compositor lifetime for one login: readiness handshake, publication, a
//! bounded crash-restart loop, and teardown of everything the compositor left
//! behind. The supervisor is a child subreaper, so double-forked helpers stay
//! in its tree even after compositor failure.
const std = @import("std");
const c = std.c;
const proc = @import("../system_monitor/proc.zig");
const login_process = @import("platform").login_process;
const sys = @import("login_sys.zig");
const log_relay = @import("log_relay.zig");
const publication = @import("publication.zig");
const platform = @import("platform");
const secret_supervision = @import("secret_service_supervision.zig");
const lifecycle_reports = @import("secret_lifecycle_reports.zig");
const authority = @import("authority_grant.zig");

const Pid = std.posix.pid_t;
const Handle = platform.child.Handle;
const PidSet = proc.Tree;

const max_crashes = 5;
const crash_window_ms = 60_000;
const readiness_timeout_ms = 30_000;

/// Abort-like deaths restart; anything else ends the session.
const crash_signals = [_]std.posix.SIG{ .ILL, .ABRT, .BUS, .FPE, .SEGV };

/// Queued ahead of everything else for a compositor whose predecessor crashed
/// while locked; `session/activation.zig` takes it before readiness.
const lock_request = "lock";

/// The compositor's lock reports, sent whenever the session locks or unlocks.
fn lockReport(packet: []const u8) ?bool {
    if (std.mem.eql(u8, packet, "locked")) return true;
    if (std.mem.eql(u8, packet, "unlocked")) return false;
    return null;
}

pub fn Options(comptime Publication: type) type {
    return struct {
        allocator: std.mem.Allocator,
        compositor: [:0]const u8,
        vulkan_sibling: ?[:0]const u8 = null,
        env: *std.process.Environ.Map,
        log_fd: i32,
        publication: ?*Publication,
        // No installed caller supplies this until provider/prompt qualification.
        // The disposable fixture exercises the actual loop with an owned child.
        secret_relay: ?*secret_supervision.Relay = null,
    };
}

pub fn supervise(comptime Publication: type, options: Options(Publication)) !u8 {
    const allocator = options.allocator;
    const secret = options.secret_relay;
    defer if (secret) |relay| relay.shutdown(.session_ended, options.publication) catch |err|
        sys.diagnostic("secret provider retirement incomplete: {t}", .{err});
    if (secret) |relay| {
        if (options.publication == null or !options.publication.?.hasPrimaryLease())
            try relay.stop(.bus_lost);
    }
    const previous_subreaper = try platform.process.childSubreaper();
    if (!previous_subreaper) try platform.process.setChildSubreaper(true);
    defer if (!previous_subreaper) platform.process.setChildSubreaper(false) catch {};

    var preexisting = try descendants(allocator, c.getpid());
    defer preexisting.deinit(allocator);

    var signals = try login_process.Signals.init();
    defer signals.deinit();

    const session_log = try log_relay.Relay.init(options.log_fd);
    defer session_log.deinit();
    sys.diag_fd = session_log.producer;
    defer sys.diag_fd = 2;

    var attempts: std.ArrayList(i64) = .empty;
    defer attempts.deinit(allocator);
    // A crash must never unlock the session: whoever is at the keyboard
    // would otherwise get the desktop back without a password.
    var locked = false;
    var force_gles = false;
    var stopping = false;
    while (!stopping) {
        const now = sys.monotonicMs();
        var kept: usize = 0;
        for (attempts.items) |stamp| {
            if (now - stamp < crash_window_ms) {
                attempts.items[kept] = stamp;
                kept += 1;
            }
        }
        attempts.items.len = kept;
        if (attempts.items.len == max_crashes) {
            sys.diagnostic("{d} crashes within 60s, giving up", .{max_crashes});
            return 1;
        }
        if (attempts.items.len > 0) sys.diagnostic("restart {d}/{d} after compositor crash", .{ attempts.items.len + 1, max_crashes });
        try attempts.append(allocator, now);

        var pair: [2]i32 = undefined;
        _ = try sys.check(c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.SEQPACKET | std.posix.SOCK.CLOEXEC, 0, &pair));
        const parent = pair[0];
        var parent_open = true;
        defer if (parent_open) sys.close(parent);
        const child = pair[1];
        if (locked) _ = sys.retry(c.sendto, .{ parent, lock_request, lock_request.len, std.posix.MSG.NOSIGNAL, null, 0 }) catch |err| {
            sys.close(child);
            sys.diagnostic("cannot restart the compositor locked ({t}); ending the session", .{err});
            return 1;
        };
        // Native renderers are different executables. The wlroots-only
        // renderer-fallback packet would poison native readiness.
        const native_vk = options.vulkan_sibling != null and !force_gles;
        if (force_gles and options.vulkan_sibling == null) {
            const fallback = "renderer-fallback";
            _ = sys.retry(c.sendto, .{ parent, fallback, fallback.len, std.posix.MSG.NOSIGNAL, null, 0 }) catch |err| {
                sys.close(child);
                return err;
            };
            options.env.put("WLR_RENDERER", "gles2") catch |err| {
                sys.close(child);
                return err;
            };
        }
        var renderer_state: RendererState = .{};
        // This requests private reports only; it is not login authority.
        _ = options.env.swapRemove(lifecycle_reports.opt_in);
        if (secret) |relay| if (relay.active()) try options.env.put(lifecycle_reports.opt_in, "1");
        const executable = if (native_vk) options.vulkan_sibling.? else options.compositor;
        if (options.vulkan_sibling != null) sys.diagnostic("native compositor launch: {s}", .{executable});
        const pid = spawn(allocator, executable, options.env, child, session_log.producer, &signals.old_mask) catch |err| {
            sys.close(child);
            return err;
        };
        sys.close(child);
        // A compositor restart cannot repeat a login-time vault attempt.
        _ = options.env.swapRemove("REDIWM_VAULT_LOGIN_RENDEZVOUS");
        const process = try Handle.open(pid);
        // Whatever this loop starts next continues the login, it is none.
        try options.env.put(@import("launch_policy.zig").restarted_env, "1");

        var status: ?u32 = null;
        var secret_stop_failed = false;
        {
            defer {
                // Retire the independently owned provider before generic
                // compositor descendant cleanup or any crash restart.
                if (secret) |relay| relay.shutdown(if (stopping) .session_ended else .compositor_lost, options.publication) catch |err| {
                    secret_stop_failed = true;
                    sys.diagnostic("secret provider retirement incomplete: {t}", .{err});
                };
                // A first-frame timeout can stop a still-running compositor.
                // Keep the channel open for any last lock report until exit.
                status = stopGroup(allocator, pid, process, &preexisting);
                drainReports(parent, &locked, &renderer_state);
                // A secret-enabled predecessor can lose its last lock
                // report on a full socket or crash before sending it. A
                // replacement must not trust any stale unlocked report.
                // Apply after draining even if process exit won the poll
                // race with channel EOF. Ordinary null-relay sessions keep
                // their existing restart policy; there is no live provider
                // restart or automatic unlock in this private fixture.
                if (secret != null) locked = true;
                sys.close(parent);
                parent_open = false;
                process.close();
                if (options.publication) |publication_value| publication_value.restore() catch |err| sys.diagnostic("activation cleanup pending: {t}", .{err});
            }
            stopping = try waitForExit(allocator, pid, parent, process, &signals, options.publication, &locked, &renderer_state, secret, native_vk);
        }
        if (secret_stop_failed) return 1;
        if (stopping) return 0;
        const raw = status orelse return 1;
        const crashed = std.posix.W.IFSIGNALED(raw) and std.mem.indexOfScalar(std.posix.SIG, &crash_signals, std.posix.W.TERMSIG(raw)) != null;
        if (native_vk and (!renderer_state.ready or !renderer_state.vulkan or renderer_state.lost or crashed)) {
            // Includes exec failure and timeout before any renderer report.
            // Cleanup and publication restoration have completed above.
            sys.diagnostic("native Vulkan failed, restarting locked with GLES2", .{});
            force_gles = true;
            locked = true;
            continue;
        }
        if (options.vulkan_sibling != null and force_gles and !renderer_state.ready) return 1;
        if (options.vulkan_sibling == null and renderer_state.vulkan and !force_gles and (!renderer_state.ready or renderer_state.lost or crashed)) {
            force_gles = true;
            continue;
        }
        if (std.posix.W.IFSIGNALED(raw)) {
            const sig = std.posix.W.TERMSIG(raw);
            if (std.mem.indexOfScalar(std.posix.SIG, &crash_signals, sig) != null) continue;
            return @truncate(128 + @backingInt(sig));
        }
        return std.posix.W.EXITSTATUS(raw);
    }
    return 0;
}

const RendererState = @import("renderer_state.zig");

// A native queue submit and the following fence wait are distinct scopes.
// Packets arriving between poll timeout and drain may end one and arm the
// next. Only the deadline we polled can have expired. Loss survives idle.
const NativeWait = enum { lost, expired, repoll };
fn nativeAfterDrain(state: *const RendererState, polled: ?i64) NativeWait {
    if (state.lost) return .lost;
    if (polled == null or state.frame_deadline != polled) return .repoll;
    return .expired;
}

test "native Vulkan timeout drain distinguishes a replacement wait and sticky loss" {
    const expect = std.testing.expect;
    var state: RendererState = .{ .ready = true, .vulkan = true, .frame_deadline = 0 };
    const expired = state.frame_deadline;
    try expect(nativeAfterDrain(&state, expired) == .expired);
    try expect(state.report("frame-idle"));
    try expect(nativeAfterDrain(&state, expired) == .repoll);
    try expect(state.report("frame-pending"));
    try expect(state.frame_deadline != null and nativeAfterDrain(&state, expired) == .repoll);
    const next = state.frame_deadline;
    try expect(state.report("renderer-lost"));
    try expect(state.report("frame-idle"));
    try expect(nativeAfterDrain(&state, next) == .lost);
}

fn reapUnprotected(compositor: Pid, secret: ?*secret_supervision.Relay) void {
    // Preserve the entire process-group snapshot while the worker inspects
    // the unreaped leader. Its completion wake retries skipped SIGCHLD work.
    if (secret) |relay| {
        if (relay.retirement) |job| {
            if (job.thread != null and !job.done.load(.acquire)) return;
        }
    }
    const protected: ?Pid = if (secret) |relay| if (relay.owned.handle != null) relay.owned.pid else null else null;
    login_process.reapAdoptedExcept(compositor, protected);
}

/// Serves readiness handshakes and records lock reports until the compositor
/// exits (false) or the supervisor is asked to stop (true).
fn waitForExit(allocator: std.mem.Allocator, compositor: Pid, parent: i32, process: Handle, signals: *login_process.Signals, maybe_publication: anytype, locked: *bool, renderer_state: *RendererState, secret: ?*secret_supervision.Relay, native_vk: bool) !bool {
    const readiness_deadline = sys.monotonicMs() + readiness_timeout_ms;
    const retirement = if (secret) |relay| relay.retirement else null;
    var parent_open = true;
    var packet: [16384]u8 = undefined;
    while (true) {
        var fds = [_]std.posix.pollfd{
            .{ .fd = process.fd, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = signals.fd, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = if (parent_open) parent else -1, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = if (secret) |relay| relay.fd() else -1, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = if (secret) |relay| relay.observationFd() else -1, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = if (retirement) |job| job.fd() else -1, .events = std.posix.POLL.IN, .revents = 0 },
        };
        const deadline = if (renderer_state.ready) renderer_state.frame_deadline else readiness_deadline;
        const cutoff = if (retirement) |job| job.deadline else null;
        const next = if (cutoff) |at| @min(at, deadline orelse at) else deadline;
        const timeout: i32 = if (next) |at| @intCast(@max(0, at - sys.monotonicMs())) else -1;
        const ready = if (cutoff != null) blk: {
            // An interrupt must not restart the full retirement budget.
            const n = c.poll(&fds, fds.len, timeout);
            if (n < 0 and std.posix.errno(n) == .INTR) continue;
            break :blk try sys.check(n);
        } else try sys.retry(c.poll, .{ &fds, fds.len, timeout });
        const completed = fds[5].revents & std.posix.POLL.IN != 0;
        if (retirement) |job| {
            const current = if (maybe_publication) |target| target.verifiedLease() else null;
            job.dispatch(secret.?.publication_generation, current, completed, fds[2].revents != 0);
            if (completed and job.consumed) reapUnprotected(compositor, secret);
        }
        if (ready == 0) {
            if (cutoff != null and (deadline == null or sys.monotonicMs() < deadline.?)) continue;
            if (renderer_state.ready) {
                if (parent_open) drainReports(parent, locked, renderer_state);
                if (native_vk) {
                    switch (nativeAfterDrain(renderer_state, deadline)) {
                        .lost => return false,
                        .repoll => continue,
                        .expired => sys.diagnostic("native Vulkan driver wait timed out", .{}),
                    }
                } else {
                    if (renderer_state.frame_deadline == null) continue;
                    sys.diagnostic("no visible Vulkan frame, restarting with GLES2", .{});
                }
                renderer_state.lost = true;
            } else sys.diagnostic("compositor readiness timed out", .{});
            return false;
        }
        if (fds[0].revents != 0) return false;
        if (fds[3].revents != 0) {
            if (secret) |relay| try relay.stop(null);
            // Provider loss does not end the desktop or restart the provider.
        }
        if (secret) |relay| {
            if (maybe_publication) |target| try relay.dispatchObservation(target, fds[4].revents);
        }
        if (fds[1].revents != 0) {
            const sig = signals.next() orelse continue;
            if (sig == .CHLD) {
                reapUnprotected(compositor, secret);
                continue;
            }
            return true;
        }
        if (fds[2].revents == 0) continue;
        var iov: std.posix.iovec = .{ .base = &packet, .len = packet.len };
        var msg: c.msghdr = std.mem.zeroes(c.msghdr);
        msg.iov = @ptrCast(&iov);
        msg.iovlen = 1;
        const got = sys.retry(c.recvmsg, .{ parent, &msg, 0 }) catch |err| switch (err) {
            error.ConnectionReset => return false,
            else => return err,
        };
        if (got == 0) {
            parent_open = false;
            if (secret) |relay| try relay.stop(.compositor_lost);
            continue;
        }
        if (got > packet.len or msg.flags & (std.posix.MSG.TRUNC | std.posix.MSG.CTRUNC) != 0) {
            if (secret) |relay| try relay.stop(.compositor_lost);
            continue;
        }
        if (lockReport(packet[0..got])) |state| {
            locked.* = state;
            if (secret) |relay| {
                const lease = if (maybe_publication) |target| target.verifiedLease() else null;
                if (lease == null) {
                    try relay.stop(.bus_lost);
                } else try relay.lockChanged(state, lease);
            }
            continue;
        }
        if (authority.isAuthorityPacket(packet[0..got])) {
            if (secret) |relay| {
                const response = authority.decode(packet[0..got], .response) catch {
                    try relay.stop(.compositor_lost);
                    continue;
                };
                const lease = if (maybe_publication) |target| target.verifiedLease() else null;
                if (locked.*) {
                    try relay.stop(.compositor_lost);
                } else try relay.confirmAuthority(response, lease);
            }
            continue;
        }
        if (lifecycle_reports.parse(packet[0..got])) |report| {
            if (report == .retire_barrier) {
                // The sole inherited compositor endpoint is the requester.
                // No positive response for missing, ambiguous or already
                // retired ownership. Retire even when authority was lost.
                const lease = if (maybe_publication) |target| target.verifiedLease() else null;
                const retired = if (secret) |relay| relay.retirementBarrier(lease) catch |err| blk: {
                    sys.diagnostic("secret retirement barrier failed: {t}", .{err});
                    break :blk false;
                } else false;
                const current_lease = if (maybe_publication) |target| target.verifiedLease() else null;
                const verified = retired and lease != null and current_lease != null and lease.?.matches(current_lease.?);
                const reply: []const u8 = if (verified) lifecycle_reports.retirement_ack else lifecycle_reports.retirement_refused;
                const sent = c.sendto(parent, reply.ptr, reply.len, std.posix.MSG.DONTWAIT | std.posix.MSG.NOSIGNAL, null, 0);
                if (sent != reply.len) {
                    _ = c.shutdown(parent, c.SHUT.WR);
                }
                continue;
            }
            if (secret) |relay| switch (report) {
                .authority_ready => try relay.stop(.compositor_lost),
                .authority_request => {
                    if (locked.*) {
                        try relay.stop(.compositor_lost);
                        continue;
                    }
                    const lease = if (maybe_publication) |target| target.verifiedLease() else null;
                    var nonce: [16]u8 = undefined;
                    sys.random(&nonce) catch {
                        try relay.stop(.bus_lost);
                        continue;
                    };
                    if (try relay.requestAuthority(lease, nonce)) |challenge| {
                        const grant_packet = authority.encode(.challenge, challenge);
                        const sent = c.sendto(parent, &grant_packet, grant_packet.len, std.posix.MSG.DONTWAIT | std.posix.MSG.NOSIGNAL, null, 0);
                        if (sent != grant_packet.len) {
                            try relay.stop(.compositor_lost);
                            _ = c.shutdown(parent, c.SHUT.WR);
                        }
                    } else _ = c.shutdown(parent, c.SHUT.WR);
                },
                .suspended => try relay.suspended(),
                .authority_lost => try relay.stop(.bus_lost),
                .session_ended => try relay.stop(.session_ended),
                .retire_barrier => unreachable,
            };
            continue;
        }
        if (renderer_state.report(packet[0..got])) {
            // A failed native renderer may still be running (or stuck
            // retiring its device). Reap it before the locked fallback.
            if (native_vk and renderer_state.ready and renderer_state.lost) return false;
            continue;
        }
        // Drop both X11 retirement and replacement readiness in this
        // private lane. Neither the transaction nor a send may block here.
        if (secret) |relay| if (try relay.refusePublication()) continue;
        if (std.mem.eql(u8, packet[0..got], publication.x11_stopped)) {
            if (maybe_publication) |target| target.retireX11() catch |err|
                sys.diagnostic("Xwayland activation cleanup failed: {t}", .{err});
            continue;
        }
        if (native_vk and (!renderer_state.vulkan or renderer_state.lost)) {
            sys.diagnostic("refusing native readiness without Vulkan startup confirmation", .{});
            return false;
        }
        // Invalidate the previous authority and enqueue its lock before any
        // publication mutation, not after the new environment is visible.
        // A production service will additionally require the retirement ACK.
        if (secret) |relay| try relay.beforePublication();
        const published = if (maybe_publication) |target| publish(allocator, target, packet[0..got]) else false;
        if (secret) |relay| {
            const lease = if (maybe_publication) |target| target.verifiedLease() else null;
            try relay.publishResult(published, lease);
        }
        _ = sys.retry(c.sendto, .{ parent, "ready", 5, std.posix.MSG.NOSIGNAL, null, 0 }) catch |err| switch (err) {
            error.BrokenPipe, error.ConnectionReset => return false,
            else => return err,
        };
        renderer_state.ready = true;
    }
}

/// The supervisor is a child subreaper, so every orphan of the session (a
/// double-forked helper, an app whose launcher exited first) becomes its child
/// and stays a zombie until someone waits for it. Nothing did, so a day of use
/// left hundreds. Peek first (`NOWAIT`): the compositor's own status is
/// collected by `stopGroup` and must not be consumed here. A zombie compositor
/// can hide others behind it, but then the loop is already ending.

/// A compositor that locked and then crashed may die before its report is
/// read; what it left queued still decides how the next one starts.
fn drainReports(parent: i32, locked: *bool, renderer_state: *RendererState) void {
    var packet: [16]u8 = undefined;
    while (true) {
        const got = sys.retry(c.recvfrom, .{ parent, &packet, packet.len, std.posix.MSG.DONTWAIT, null, null }) catch return;
        if (got == 0) return;
        if (lockReport(packet[0..got])) |state| locked.* = state else {
            _ = renderer_state.report(packet[0..got]);
        }
    }
}

/// Publication failures never block direct launches: the ack is sent regardless.
fn publish(allocator: std.mem.Allocator, target: anytype, packet: []const u8) bool {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const values = parseReadiness(arena.allocator(), packet) catch |err| {
        sys.diagnostic("activation unavailable: invalid readiness message ({t}); direct launches remain usable", .{err});
        return false;
    };
    target.publish(values) catch |err| {
        sys.diagnostic("activation unavailable: {t}; direct launches remain usable", .{err});
        target.restore() catch |cleanup| sys.diagnostic("activation rollback pending: {t}", .{cleanup});
        return false;
    };
    return true;
}

fn parseReadiness(arena: std.mem.Allocator, packet: []const u8) ![]publication.Pair {
    const parsed = try std.json.parseFromSliceLeaky(std.json.ArrayHashMap([]const u8), arena, packet, .{ .allocate = .alloc_always });
    const out = try arena.alloc(publication.Pair, parsed.map.count());
    for (parsed.map.keys(), parsed.map.values(), out) |key, value, *pair| pair.* = .{ .key = key, .value = value };
    return out;
}

fn spawn(allocator: std.mem.Allocator, compositor: [:0]const u8, env: *std.process.Environ.Map, session_fd: i32, log_fd: i32, old_mask: *const std.posix.sigset_t) !Pid {
    var fd_text: [16]u8 = undefined;
    try env.put("REDIWM_SESSION_FD", try std.fmt.bufPrint(&fd_text, "{d}", .{session_fd}));
    const envp = try env.createPosixBlock(allocator, .{});
    defer envp.deinit(allocator);
    return login_process.spawn(compositor, envp.slice.ptr, session_fd, log_fd, old_mask);
}

const descendants = proc.descendants;

/// Holds process handles throughout so an exiting or reused PID can never
/// redirect a signal to an unrelated process. Returns the compositor's wait
/// status, or null when it is stuck in the kernel.
fn stopGroup(allocator: std.mem.Allocator, compositor: Pid, compositor_handle: Handle, preexisting: *const PidSet) ?u32 {
    var handles: std.AutoArrayHashMapUnmanaged(Pid, Handle) = .empty;
    defer {
        for (handles.values()) |handle| handle.close();
        handles.deinit(allocator);
    }
    collect(allocator, &handles, compositor, preexisting);
    send(&handles, compositor_handle, .TERM);
    // One bounded grace period, ended early once everything has exited.
    awaitExit(allocator, &handles, compositor_handle, 1000);
    collect(allocator, &handles, compositor, preexisting);
    send(&handles, compositor_handle, .KILL);
    awaitExit(allocator, &handles, compositor_handle, 2000);

    var status: u32 = 0;
    const reaped = sys.retry(c.wait4, .{ compositor, @as(*i32, @ptrCast(&status)), std.posix.W.NOHANG, null }) catch 0;
    for (handles.keys()) |pid| {
        var ignored: u32 = 0;
        _ = c.wait4(pid, @ptrCast(&ignored), std.posix.W.NOHANG, null);
    }
    if (reaped != compositor) {
        sys.diagnostic("killed compositor remains in kernel I/O; ending supervision", .{});
        return null;
    }
    return status;
}

fn collect(allocator: std.mem.Allocator, handles: *std.AutoArrayHashMapUnmanaged(Pid, Handle), compositor: Pid, preexisting: *const PidSet) void {
    var tree = descendants(allocator, c.getpid()) catch return;
    defer tree.deinit(allocator);
    for (tree.keys(), tree.values()) |pid, stamp| {
        if (pid == compositor or preexisting.contains(pid) or handles.contains(pid)) continue;
        const handle = Handle.open(pid) catch continue;
        if (!proc.treeIdentityMatches(pid, stamp)) {
            handle.close();
            continue;
        }
        handles.put(allocator, pid, handle) catch handle.close();
    }
}

fn send(handles: *const std.AutoArrayHashMapUnmanaged(Pid, Handle), compositor_handle: Handle, sig: std.posix.SIG) void {
    signalHandle(compositor_handle, sig);
    for (handles.values()) |handle| signalHandle(handle, sig);
}

fn signalHandle(handle: Handle, sig: std.posix.SIG) void {
    handle.signal(sig) catch |err| switch (err) {
        error.PermissionDenied => sys.diagnostic("privileged descendant must be stopped by the login owner", .{}),
        else => {},
    };
}

/// Waits for every handle to become readable (exited), up to `timeout_ms`.
fn awaitExit(allocator: std.mem.Allocator, handles: *const std.AutoArrayHashMapUnmanaged(Pid, Handle), compositor_handle: Handle, timeout_ms: i64) void {
    const fds = allocator.alloc(std.posix.pollfd, handles.count() + 1) catch return;
    defer allocator.free(fds);
    fds[0] = .{ .fd = compositor_handle.fd, .events = std.posix.POLL.IN, .revents = 0 };
    for (handles.values(), fds[1..]) |handle, *poll_fd| poll_fd.* = .{ .fd = handle.fd, .events = std.posix.POLL.IN, .revents = 0 };
    const deadline = sys.monotonicMs() + timeout_ms;
    while (true) {
        const remaining = deadline - sys.monotonicMs();
        if (remaining <= 0) return;
        _ = sys.retry(c.poll, .{ fds.ptr, @as(c.nfds_t, @intCast(fds.len)), @as(i32, @intCast(remaining)) }) catch return;
        // An exited process stays readable; stop watching it.
        var live = false;
        for (fds) |*poll_fd| {
            if (poll_fd.revents != 0) poll_fd.fd = -1;
            if (poll_fd.fd >= 0) live = true;
        }
        if (!live) return;
    }
}

test "readiness packets decode to allowlist candidates" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const values = try parseReadiness(arena.allocator(), "{\"WAYLAND_DISPLAY\":\"wayland-1\",\"PATH\":\"/bin\"}");
    try std.testing.expectEqual(2, values.len);
    try std.testing.expectEqualStrings("WAYLAND_DISPLAY", values[0].key);
    try std.testing.expectEqualStrings("wayland-1", values[0].value);
    try std.testing.expectError(error.UnexpectedToken, parseReadiness(arena.allocator(), "{\"PATH\":1}"));
}
