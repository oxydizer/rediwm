//! rediwm-transfers: one torrent session for each user. Files' windows subscribe
//! to it and never own a transfer. Everything runs on one loop; libtorrent and the
//! notification have threads of their own.
//!
//! The parts: this file holds the engine, its alerts, the timers and the loop;
//! `commands.zig` does what Files asks; `deletion.zig` says what a deletion may
//! touch and `cleanup.zig` touches it, on a thread of its own; `restore.zig` brings back saved transfers;
//! `packets.zig` and `state_file.zig` are the two formats; `storage.zig` checks
//! folders; `engine.zig` wraps libtorrent (`bridge.h`).

const std = @import("std");
const c = @import("c");
const dbus = @import("dbus");
const platform = @import("platform");
const cleanup = @import("cleanup.zig");
const commands = @import("commands.zig");
const deletion = @import("deletion.zig");
const engine = @import("engine.zig");
const packets = @import("packets.zig");
const restore = @import("restore.zig");
const state_file = @import("state_file.zig");
const storage = @import("storage.zig");
const Transfer = @import("transfer.zig").Transfer;
const Allocator = std.mem.Allocator;
const Failure = engine.Failure;
const Error = engine.Error;

const max_peers = 32;
/// A window that is just opening may still connect.
const starting_ms = 5000;
const idle_exit_ms = 250;
const quit_ms = 5000;
const tick_ms = 1000;
const ticks_per_save = 30;

pub const Helper = struct {
    gpa: Allocator,
    /// For one turn of the loop.
    turn: std.heap.ArenaAllocator,
    state_dir: []const u8,
    listener: std.posix.fd_t,
    /// Readable when libtorrent has alerts, and after SIGTERM or SIGINT.
    alerts_ready: std.posix.fd_t,
    stop_asked: std.posix.fd_t,
    notifier: dbus.NotifyClient,
    session: ?engine.Session = null,
    /// Sorted by id.
    transfers: std.ArrayList(*Transfer) = .empty,
    peers: std.ArrayList(std.posix.fd_t) = .empty,
    /// The one deletion that touches files now: its transfer is `.cleaning`.
    worker: ?*cleanup.Worker = null,
    ticks: u32 = 0,
    next_tick: ?i64 = null,
    starting_until: ?i64 = null,
    idle_exit: ?i64 = null,
    quit_at: ?i64 = null,
    quitting: bool = false,
    done: bool = false,

    pub fn arena(self: *Helper) Allocator {
        return self.turn.allocator();
    }

    // Transfers

    fn position(self: *const Helper, id: []const u8) usize {
        return std.sort.lowerBound(*Transfer, self.transfers.items, id, struct {
            fn compare(wanted: []const u8, transfer: *Transfer) std.math.Order {
                return std.mem.order(u8, wanted, transfer.id);
            }
        }.compare);
    }

    pub fn find(self: *const Helper, id: []const u8) ?*Transfer {
        const at = self.position(id);
        if (at == self.transfers.items.len or !std.mem.eql(u8, self.transfers.items[at].id, id)) return null;
        return self.transfers.items[at];
    }

    /// Takes the place of one with the same id. The caller has reserved room.
    pub fn insert(self: *Helper, transfer: *Transfer) void {
        const at = self.position(transfer.id);
        if (self.find(transfer.id)) |old| {
            old.destroy();
            self.transfers.items[at] = transfer;
        } else self.transfers.insertAssumeCapacity(at, transfer);
    }

    pub fn forget(self: *Helper, transfer: *Transfer) void {
        _ = self.transfers.orderedRemove(self.position(transfer.id));
        transfer.destroy();
    }

    pub fn stateFile(self: *Helper, id: []const u8, extension: []const u8) Error![:0]const u8 {
        return std.fmt.allocPrintSentinel(self.arena(), "{s}/{s}.{s}", .{ self.state_dir, id, extension }, 0);
    }

    pub fn persist(self: *Helper, transfer: *Transfer, failure: *Failure) Error!void {
        const text = state_file.encode(self.arena(), transfer) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else failure.refuse("Cannot save transfer state");
        try state_file.replace(self.arena(), try self.stateFile(transfer.id, "ini"), text, failure);
    }

    pub fn requestSave(_: *Helper, transfer: *Transfer, failure: *Failure) Error!void {
        const torrent = transfer.attached() orelse return;
        if (transfer.deleting()) return;
        try torrent.requestSave(failure);
        transfer.saves += 1;
    }

    pub fn save(self: *Helper, transfer: *Transfer, failure: *Failure) Error!void {
        try self.persist(transfer, failure);
        try self.requestSave(transfer, failure);
    }

    fn saving(self: *const Helper) bool {
        for (self.transfers.items) |transfer| if (transfer.saves > 0) return true;
        return false;
    }

    /// Something must happen without anyone asking.
    fn active(self: *const Helper) bool {
        var failure: Failure = .{};
        for (self.transfers.items) |transfer| {
            if (transfer.deletionActive()) return true;
            if (transfer.deleting()) continue;
            if (transfer.moving or transfer.configuring) return true;
            if (!(transfer.resting(&failure) catch true)) return true;
            if (transfer.publicationDue(&failure) catch false) return true;
        }
        return false;
    }

    // Engine

    pub fn createEngine(self: *Helper, failure: *Failure) Error!void {
        if (self.session == null) self.session = try engine.Session.open(self.alerts_ready, failure);
    }

    /// Commands need the session. When everything rests, there is none.
    pub fn wakeEngine(self: *Helper, failure: *Failure) Error!void {
        if (self.session != null) return;
        try self.createEngine(failure);
        try restore.all(self);
    }

    fn sleepEngine(self: *Helper) void {
        const session = self.session orelse return;
        for (self.transfers.items) |transfer| {
            var failure: Failure = .{};
            transfer.detach(self.arena(), &failure) catch |err| log("Stop transfer: {s}", .{failure.describe(err)});
        }
        session.close();
        self.session = null;
    }

    /// A write error can leave a torrent in upload-only mode, and a failed choice of
    /// files may never be confirmed. Keep the choice for Resume, but let the idle
    /// engine sleep.
    fn downloadFailed(self: *Helper, transfer: *Transfer, alert: *const engine.Alert, failure: *Failure) Error!void {
        if (transfer.deleting() or !alert.failed or transfer.failure.len > 0) return;
        transfer.fail(engine.errorText(&alert.@"error"));
        transfer.configuring = false;
        transfer.start_after_configuring = false;
        try (try transfer.require(failure)).pause(failure);
        try self.requestSave(transfer, failure);
    }

    fn takeAlerts(self: *Helper) void {
        platform.wake.drain(self.alerts_ready);
        const session = self.session orelse return;
        var failure: Failure = .{};
        const count = session.takeAlerts(&failure) catch |err| failed: {
            log("Alerts: {s}", .{failure.describe(err)});
            break :failed 0;
        };
        for (0..count) |index| {
            const alert = session.alert(index, &failure) catch |err| {
                log("Alert: {s}", .{failure.describe(err)});
                continue;
            };
            const about = alert.torrent orelse continue;
            const transfer = for (self.transfers.items) |transfer| {
                if (transfer.torrent) |torrent| if (torrent.is(about)) break transfer;
            } else continue;
            self.handle(transfer, &alert, &failure) catch |err| {
                stopWith(transfer, failure.describe(err));
                transfer.saves -|= 1;
            };
        }
        self.maintain();
        self.publish();
        self.schedule();
    }

    fn stopWith(transfer: *Transfer, reason: []const u8) void {
        transfer.fail(reason);
        if (transfer.deleting()) transfer.deletion_phase = .failed;
        var ignored: Failure = .{};
        if (transfer.attached()) |torrent| torrent.pause(&ignored) catch {};
    }

    fn handle(self: *Helper, transfer: *Transfer, alert: *const engine.Alert, failure: *Failure) Error!void {
        const kind: engine.Kind = @fromBackingInt(alert.kind);
        if (try self.handleDeletion(transfer, kind, failure)) return;
        switch (kind) {
            .resume_data => {
                // Its files may be gone by now.
                if (transfer.deletion_phase == .waiting_disk or transfer.deletion_phase == .ready) {
                    transfer.saves -|= 1;
                    return;
                }
                const path = try self.stateFile(transfer.id, "resume");
                try state_file.replace(self.arena(), path, alert.data[0..alert.data_size], failure);
                if (transfer.failure.len > 0 and transfer.canResume()) try self.persist(transfer, failure);
                transfer.saves -|= 1;
            },
            .resume_data_failed => transfer.saves -|= 1,
            .file_error, .torrent_error => try self.downloadFailed(transfer, alert, failure),
            .priorities => {
                if (!transfer.configuring) return;
                if (alert.failed) return self.downloadFailed(transfer, alert, failure);
                const torrent = try transfer.require(failure);
                if (std.mem.eql(u8, try torrent.priorities(self.arena(), failure), transfer.requested))
                    try commands.finishConfiguring(self, transfer, failure);
            },
            .metadata => {
                if (transfer.deleting() or !transfer.pending) return;
                try (try transfer.require(failure)).pause(failure);
                const files = try transfer.files(failure) orelse return;
                defer files.deinit();
                try commands.validate(self, files.info, failure);
                const snapshot = try packets.snapshot(self.arena(), self.transfers.items, failure);
                if (snapshot.len > packets.max_packet - 4096) return failure.refuse("File list exceeds the session metadata limit");
                try self.requestSave(transfer, failure);
            },
            .paused => if (!transfer.deleting() and transfer.moving) self.publishStorage(transfer),
            .moved => {
                transfer.moving = false;
                transfer.move_submitted = false;
                transfer.published = true;
                if (transfer.deleting()) {
                    transfer.resume_after_publish = false;
                    return;
                }
                if (transfer.resume_after_publish) try (try transfer.require(failure)).unpause(failure);
                try self.save(transfer, failure);
                const status = try transfer.status(self.arena(), failure);
                self.notifier.enqueue("Files", "folder-download", "Download complete", status.name) catch {};
            },
            .move_failed => {
                transfer.moving = false;
                transfer.move_submitted = false;
                transfer.fail(try std.fmt.allocPrint(self.arena(), "Could not publish download: {s}", .{engine.errorText(&alert.@"error")}));
                if (transfer.deleting()) {
                    transfer.deletion_phase = .failed;
                    return;
                }
                try (try transfer.require(failure)).pause(failure);
                try self.requestSave(transfer, failure);
            },
            .flushed, .removed => {},
            _ => {},
        }
    }

    // Deletion. libtorrent lets go of the torrent in steps, each confirmed by an
    // alert: paused, flushed, removed. Only then files are touched.

    pub fn advanceDeletion(self: *Helper, transfer: *Transfer, failure: *Failure) Error!void {
        if (transfer.deletion_phase != .waiting_storage) return;
        transfer.resume_after_publish = false;
        transfer.start_after_configuring = false;
        // A move that libtorrent knows of must settle before the path is recorded.
        if (transfer.move_submitted or transfer.configuring) return;
        transfer.moving = false; // Nothing was moved before the pause.
        const torrent = transfer.attached() orelse return failure.refuse("Torrent handle unavailable for deletion");
        if (transfer.deletion_mode == .none) return failure.refuse("Missing torrent deletion mode");
        try self.persist(transfer, failure);
        if ((try torrent.values(failure)).paused) {
            // It may not say again that it is paused.
            transfer.deletion_phase = .waiting_flush;
            try torrent.flush(failure);
        } else {
            transfer.deletion_phase = .waiting_pause;
            try torrent.pause(failure);
        }
    }

    /// Whether the alert was the one a deletion waits for.
    fn handleDeletion(self: *Helper, transfer: *Transfer, kind: engine.Kind, failure: *Failure) Error!bool {
        if (transfer.deletion_phase == .waiting_disk and kind == .removed) {
            transfer.saves = 0;
            transfer.deletion_phase = .ready;
            transfer.release();
            return true;
        }
        if (transfer.deletion_phase == .waiting_pause and kind == .paused) {
            transfer.deletion_phase = .waiting_flush;
            try (try transfer.require(failure)).flush(failure);
            return true;
        }
        if (transfer.deletion_phase == .waiting_flush and kind == .flushed) {
            const torrent = try transfer.require(failure);
            if (!(try torrent.values(failure)).paused) return failure.refuse("Torrent resumed during deletion");
            {
                const files = try transfer.files(failure);
                defer if (files) |found| found.deinit();
                if (!transfer.pending) if (files) |found| try commands.validate(self, found.info, failure);
                // Before libtorrent lets go. What is ours is never worked out later
                // from what is in a folder.
                try deletion.record(self.arena(), transfer, self.state_dir, if (files) |found| found.info else null, failure);
            }
            try transfer.remember(self.arena(), failure);
            transfer.cached.values.paused = true;
            transfer.deletion_phase = .waiting_disk;
            try self.session.?.remove(torrent, failure);
            return true;
        }
        return false;
    }

    /// True when the transfer is gone, and only has to be forgotten.
    fn continueDeletion(self: *Helper, transfer: *Transfer, failure: *Failure) Error!bool {
        switch (transfer.deletion_phase) {
            .ready => {
                if (transfer.deletion_probe or self.worker != null) return false;
                try deletion.authorize(self.arena(), transfer, self.state_dir, failure);
                self.worker = try cleanup.Worker.start(self.gpa, transfer, self.state_dir, failure);
                transfer.deletion_phase = .cleaning;
            },
            .cleaning => {
                const worker = self.worker orelse return failure.refuse("Missing torrent cleanup worker");
                if (!worker.finished()) return false;
                self.worker = null;
                try worker.finish(self.gpa, failure);
                try deletion.finish(self.arena(), self.state_dir, transfer.id, failure);
                return true;
            },
            else => try self.advanceDeletion(transfer, failure),
        }
        return false;
    }

    /// A real deletion that is not done and has not failed.
    fn deletionPending(self: *const Helper) bool {
        for (self.transfers.items) |transfer| if (transfer.deletionActive() and !transfer.deletion_probe) return true;
        return false;
    }

    // Finished downloads

    /// Moves a finished, paused transfer from its staging folder to its own folder.
    fn publishStorage(self: *Helper, transfer: *Transfer) void {
        var failure: Failure = .{};
        self.renameStorage(transfer, &failure) catch |err| {
            transfer.moving = false;
            transfer.move_submitted = false;
            transfer.fail(failure.describe(err));
            const torrent = transfer.attached() orelse return;
            torrent.pause(&failure) catch return;
            self.requestSave(transfer, &failure) catch {};
        };
    }

    fn renameStorage(self: *Helper, transfer: *Transfer, failure: *Failure) Error!void {
        const allocator = self.arena();
        const torrent = try transfer.require(failure);
        const status = try torrent.status(allocator, failure);
        const target = try storage.join(allocator, transfer.destination, try std.fmt.allocPrint(allocator, "{s}.download", .{folderName(status.name, transfer.id)}));
        try transfer.set("publication", target);
        if (transfer.storage_inode != 0)
            try storage.verify(allocator, transfer, try storage.boundary(allocator, transfer, status.save_path, failure), failure);
        try self.persist(transfer, failure); // Recovery knows both places before the rename.
        // The whole folder in one rename that replaces nothing. libtorrent's own
        // check for an existing file has a race.
        platform.fs.renameNoReplaceAtomic(try allocator.dupeSentinel(u8, status.save_path, 0), target) catch |err| {
            const number = std.c._errno().*;
            if (err == error.PathAlreadyExists) return failure.refuse("Destination exists. Rename it first.");
            return failure.refuse(std.mem.span(c.strerror(number)));
        };
        try torrent.setMoved(target, failure);
        transfer.move_submitted = true;
    }

    fn maintain(self: *Helper) void {
        var index: usize = 0;
        while (index < self.transfers.items.len) {
            const transfer = self.transfers.items[index];
            var failure: Failure = .{};
            if (transfer.deleting()) {
                const gone = self.continueDeletion(transfer, &failure) catch |err| failed: {
                    transfer.fail(failure.describe(err));
                    transfer.deletion_phase = .failed;
                    break :failed false;
                };
                if (gone) self.forget(transfer) else index += 1;
                continue;
            }
            index += 1;
            if (self.session == null) continue;
            self.maintainOne(transfer, &failure) catch |err| stopWith(transfer, failure.describe(err));
        }
    }

    fn maintainOne(self: *Helper, transfer: *Transfer, failure: *Failure) Error!void {
        const torrent = transfer.attached() orelse return;
        const now: engine.Status = .{ .values = try torrent.values(failure) };
        if (transfer.pending or !now.finished()) return;
        const values = &now.values;
        if (try transfer.publicationDue(failure)) {
            transfer.moving = true;
            transfer.resume_after_publish = !values.paused and transfer.ratio != 0;
            if (values.paused) self.publishStorage(transfer) else try torrent.pause(failure);
        }
        if (!values.paused and (transfer.ratio == 0 or values.uploaded >= @max(values.wanted, 1) * @as(i64, transfer.ratio))) {
            transfer.resume_after_publish = false;
            try torrent.pause(failure);
            try self.requestSave(transfer, failure);
        }
    }

    // Files' windows

    fn accept(self: *Helper) void {
        const peer = std.c.accept4(self.listener, null, null, std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC);
        if (peer < 0) return;
        const known = platform.peer.of(peer);
        if (self.peers.items.len >= max_peers or known == null or known.?.uid != c.getuid()) {
            _ = c.close(peer);
            return;
        }
        const buffer: c_int = 512 * 1024;
        _ = c.setsockopt(peer, c.SOL_SOCKET, c.SO_SNDBUF, &buffer, @sizeOf(c_int));
        self.peers.append(self.gpa, peer) catch {
            _ = c.close(peer);
            return;
        };
        self.publish();
        self.schedule();
    }

    fn drop(self: *Helper, peer: std.posix.fd_t) void {
        const at = std.mem.indexOfScalar(std.posix.fd_t, self.peers.items, peer) orelse return;
        _ = self.peers.swapRemove(at);
        _ = c.close(peer);
    }

    const Sent = enum { sent, gone, stalled };

    fn send(peer: std.posix.fd_t, packet: []const u8) Sent {
        const count = c.send(peer, packet.ptr, packet.len, c.MSG_NOSIGNAL | c.MSG_DONTWAIT);
        if (count == packet.len) return .sent;
        return switch (std.posix.errno(count)) {
            .PIPE, .CONNRESET => .gone,
            else => .stalled,
        };
    }

    fn readPeer(self: *Helper, peer: std.posix.fd_t, hung_up: bool) void {
        const Buffer = struct {
            var data: [packets.max_packet]u8 = undefined;
        };
        const data = &Buffer.data;
        const count = c.recv(peer, data, data.len, c.MSG_DONTWAIT | c.MSG_TRUNC);
        if (count < 0) switch (std.posix.errno(count)) {
            // Closing with unread replies can report this before the requests that
            // were already queued. The error is consumed now: read them next.
            .CONNRESET, .INTR => return,
            .AGAIN => if (!hung_up) return,
            else => {},
        };
        if (count <= 0 or count >= data.len) {
            self.drop(peer);
            self.schedule();
            return;
        }
        var failure: Failure = .{};
        const reply = self.answer(data[0..@intCast(count)], &failure) catch |err| refused: {
            if (packets.refusal(self.arena(), failure.describe(err))) |packet| _ = send(peer, packet) else |_| {}
            break :refused null;
        };
        if (reply) |packet| {
            _ = send(peer, packet);
            return;
        }
        self.publish();
        self.schedule();
    }

    fn answer(self: *Helper, data: []const u8, failure: *Failure) Error!?[]const u8 {
        return commands.run(self, try packets.Request.parse(self.arena(), data, failure), failure);
    }

    /// Sends every window what there is now. One that does not read is dropped: it
    /// never blocks the engine.
    fn publish(self: *Helper) void {
        if (self.peers.items.len == 0) return;
        var failure: Failure = .{};
        const packet = packets.snapshot(self.arena(), self.transfers.items, &failure) catch |err|
            return log("Snapshot: {s}", .{failure.describe(err)});
        var index = self.peers.items.len;
        while (index > 0) {
            index -= 1;
            const peer = self.peers.items[index];
            // A window that is gone may have left commands, such as a pause before
            // it closed. They are read before its socket is closed.
            if (packet.len > packets.max_packet or send(peer, packet) == .stalled) self.drop(peer);
        }
    }

    // Timers

    fn schedule(self: *Helper) void {
        const now = platform.clock.monotonicMs();
        const busy = self.active();
        const saves = self.saving();
        if (!busy and !saves) self.sleepEngine();
        if (busy and self.next_tick == null) self.next_tick = now + tick_ms;
        if (self.quitting and !saves and !self.deletionPending()) self.done = true;
        if (self.starting_until == null and self.unused() and self.idle_exit == null) self.idle_exit = now + idle_exit_ms;
    }

    fn unused(self: *const Helper) bool {
        return self.peers.items.len == 0 and !self.saving() and !self.active();
    }

    fn tick(self: *Helper) void {
        self.ticks +%= 1;
        if (self.ticks % ticks_per_save == 0) for (self.transfers.items) |transfer| {
            var failure: Failure = .{};
            const torrent = transfer.attached() orelse continue;
            if (transfer.deleting() or !(torrent.needsSave(&failure) catch false)) continue;
            self.requestSave(transfer, &failure) catch {};
        };
        self.maintain();
        self.publish();
        if (self.active()) {
            self.next_tick = platform.clock.monotonicMs() + tick_ms;
        } else {
            self.next_tick = null;
            self.schedule();
        }
    }

    fn stop(self: *Helper) void {
        platform.wake.drain(self.stop_asked);
        if (self.quitting) return;
        self.quitting = true;
        self.quit_at = platform.clock.monotonicMs() + quit_ms;
        for (self.transfers.items) |transfer| {
            var failure: Failure = .{};
            self.requestSave(transfer, &failure) catch {};
        }
        self.schedule();
    }

    fn runTimers(self: *Helper) void {
        const now = platform.clock.monotonicMs();
        if (due(self.starting_until, now)) {
            self.starting_until = null;
            self.schedule();
        }
        if (due(self.next_tick, now)) self.tick();
        if (due(self.idle_exit, now)) {
            self.idle_exit = null;
            if (self.unused()) self.done = true;
        }
        if (due(self.quit_at, now)) {
            // Never in the middle of a cleanup.
            if (self.worker != null) self.quit_at = now + quit_ms else self.done = true;
        }
    }

    fn due(deadline: ?i64, now: i64) bool {
        return if (deadline) |at| now >= at else false;
    }

    /// Milliseconds until the next timer, or -1: nothing wakes an idle helper.
    fn timeout(self: *const Helper) i32 {
        var first: i64 = std.math.maxInt(i64);
        for ([_]?i64{ self.next_tick, self.starting_until, self.idle_exit, self.quit_at }) |deadline|
            if (deadline) |at| {
                first = @min(first, at);
            };
        if (first == std.math.maxInt(i64)) return -1;
        return @intCast(std.math.clamp(first - platform.clock.monotonicMs(), 0, std.math.maxInt(i32)));
    }

    pub fn run(self: *Helper, failure: *Failure) Error!void {
        defer self.deinit();
        try restore.all(self);
        const now = platform.clock.monotonicMs();
        self.starting_until = now + starting_ms;
        if (self.active()) self.next_tick = now + tick_ms;
        const fixed = 3;
        var polled: [fixed + max_peers]std.posix.pollfd = undefined;
        while (!self.done) {
            _ = self.turn.reset(.{ .retain_with_limit = 1024 * 1024 });
            const count = fixed + self.peers.items.len;
            for ([_]std.posix.fd_t{ self.alerts_ready, self.stop_asked, self.listener }, polled[0..fixed]) |fd, *entry|
                entry.* = .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 };
            for (self.peers.items, polled[fixed..count]) |fd, *entry|
                entry.* = .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 };
            _ = std.posix.poll(polled[0..count], self.timeout()) catch return failure.refuse("Cannot wait for Files");
            self.runTimers();
            if (polled[0].revents != 0) self.takeAlerts();
            if (polled[1].revents != 0) self.stop();
            for (polled[fixed..count]) |entry| {
                if (entry.revents == 0) continue;
                // It may have been dropped in this turn. No socket was opened since,
                // so the number still means the same one.
                if (std.mem.indexOfScalar(std.posix.fd_t, self.peers.items, entry.fd) == null) continue;
                self.readPeer(entry.fd, entry.revents & (std.posix.POLL.HUP | std.posix.POLL.ERR) != 0);
            }
            if (polled[2].revents != 0) self.accept();
        }
    }

    fn deinit(self: *Helper) void {
        if (self.worker) |worker| {
            var failure: Failure = .{};
            worker.finish(self.gpa, &failure) catch |err| log("Delete transfer: {s}", .{failure.describe(err)});
        }
        self.sleepEngine();
        self.notifier.finish();
        for (self.peers.items) |peer| _ = c.close(peer);
        self.peers.deinit(self.gpa);
        for (self.transfers.items) |transfer| transfer.destroy();
        self.transfers.deinit(self.gpa);
        self.turn.deinit();
    }
};

/// The folder for a torrent called `name`: its last part, at most 160 bytes.
fn folderName(name: []const u8, id: []const u8) []const u8 {
    const last = if (std.mem.lastIndexOfScalar(u8, name, '/')) |slash| name[slash + 1 ..] else name;
    if (std.mem.eql(u8, last, ".") or std.mem.eql(u8, last, "..")) return id;
    const result = packets.validPrefix(last, 160);
    return if (result.len == 0) id else result;
}

pub fn log(comptime format: []const u8, args: anytype) void {
    std.debug.print(format ++ "\n", args);
}

test "folder names" {
    const long = "x" ++ "\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}" ++ @as([200]u8, @splat('y'));
    for ([_][2][]const u8{
        .{ "bundle", "bundle" }, .{ "a/b", "b" }, .{ "a/", "id" },   .{ "", "id" },
        .{ ".", "id" },          .{ "..", "id" }, .{ "\xff", "id" }, .{ long, long[0..160] },
    }) |case| try std.testing.expectEqualStrings(case[1], folderName(case[0], "id"));
}
