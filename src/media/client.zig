//! Event-driven session-bus discovery for MPRIS players. The caller owns the
//! Wayland event loop; this client owns its D-Bus connection and registry.
const std = @import("std");
const wl = @import("wayland").server.wl;
const dbus = @import("dbus");
const wire = dbus.wire;
const snapshots = @import("snapshot.zig");
const root_iface = "org.mpris.MediaPlayer2";
const protocol = @import("protocol.zig");
const registry_mod = @import("registry.zig");

const recovery = @import("recovery.zig");
const nowMs = dbus.connection.nowMs;
const log = std.log.scoped(.media_dbus);
const bus_name = "org.freedesktop.DBus";
const bus_path = "/org/freedesktop/DBus";
const required_matches: u8 = 3;
// Bound failed GetNameOwner attempts so one unresolved batch cannot hold
// every owner slot and prevent the next enumeration page indefinitely.
const max_owner_retries: u8 = 3;
const player_prefix = "org.mpris.MediaPlayer2.";

pub const Client = struct {
    allocator: std.mem.Allocator,
    connection: *dbus.Connection,
    registry: registry_mod.Registry = .{},
    retry_timer: ?*wl.EventSource = null,
    enumeration_retry: recovery.Backoff = .{},
    matches_ready: u8 = 0,
    stopped: bool = false,
    commands: [32]CommandSlot = @splat(.{}),
    pending_owners: [registry_mod.max_players]OwnerRequest = @splat(.{}),
    pending_snapshots: [registry_mod.max_players]SnapshotRequest = @splat(.{}),
    deferred_snapshots: [registry_mod.max_players]u64 = @splat(0),
    reconcile_needed: bool = false,
    initial_list_needed: bool = false,
    listing: bool = false,
    listing_initial: bool = false,
    pumping: bool = false,
    next_class: WorkClass = .enumeration,
    blocked: ?Blocked = null,
    owner_ticket: u64 = 0,
    scan_after: [255]u8 = undefined,
    scan_after_len: usize = 0,
    failed: bool = false,
    on_change: ?*const fn (?*anyopaque, *const registry_mod.Registry) void = null,
    on_change_context: ?*anyopaque = null,

    const WorkClass = enum {
        enumeration,
        owner,
        snapshot,
        identity,

        fn next(self: WorkClass) WorkClass {
            return switch (self) {
                .enumeration => .owner,
                .owner => .snapshot,
                .snapshot => .identity,
                .identity => .enumeration,
            };
        }
    };
    const Work = union(WorkClass) {
        enumeration,
        owner: u64,
        snapshot: u64,
        identity: u64,
    };
    const Blocked = struct {
        work: Work,
        demand: dbus.Connection.CapacityInterest,
    };

    const SnapshotRequest = struct {
        client: ?*Client = null,
        token: u64 = 0,
        revision: u64 = 0,
        refresh: bool = false,
        identity: bool = false,
    };

    const OwnerRequest = struct {
        client: ?*Client = null,
        valid: bool = false,
        queued: bool = false,
        ticket: u64 = 0,
        retried: bool = false,
        retries: u8 = 0,
        retry: recovery.Backoff = .{},
        name: [255]u8 = undefined,
        len: usize = 0,
    };

    pub fn create(
        allocator: std.mem.Allocator,
        loop: *wl.EventLoop,
        environ: std.process.Environ,
        context: ?*anyopaque,
        on_change: ?*const fn (?*anyopaque, *const registry_mod.Registry) void,
    ) !*Client {
        const connection = try dbus.Connection.openSession(allocator, loop, environ);
        return adopt(allocator, connection, context, on_change);
    }

    /// Consumes the authenticated connection on success or failure.
    /// Registration and discovery remain asynchronous.
    pub fn adopt(
        allocator: std.mem.Allocator,
        connection: *dbus.Connection,
        context: ?*anyopaque,
        on_change: ?*const fn (?*anyopaque, *const registry_mod.Registry) void,
    ) !*Client {
        errdefer connection.destroy();
        const self = try allocator.create(Client);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .connection = connection,
            .on_change = on_change,
            .on_change_context = context,
        };
        self.retry_timer = try (connection.event_loop orelse return error.NoEventLoop).addTimer(*Client, retryTimer, self);
        errdefer self.retry_timer.?.remove();
        try self.observeCapacity();
        connection.on_disconnect = .{ .owner = self, .callback = disconnected };
        errdefer {
            connection.on_disconnect = null;
            connection.unregisterCapacityObserver();
        }
        _ = try connection.hello(self, helloReply);
        return self;
    }

    /// Call only after the Wayland event loop has returned from any callback
    /// currently dispatching this connection.
    pub fn destroy(self: *Client) void {
        if (self.stopped) return;
        self.stopped = true;
        if (self.retry_timer) |timer| timer.remove();
        self.retry_timer = null;
        self.connection.unregisterCapacityObserver();
        self.connection.on_disconnect = null;
        self.connection.unregisterSignalsByOwner(self);
        // Connection.close completes pending commands before storage is freed.
        // The callbacks see stopped=true and report transport failure.
        self.connection.destroy();
        self.allocator.destroy(self);
    }

    /// True only after Hello and all required match subscriptions succeed.
    pub fn ready(self: *const Client) bool {
        return !self.stopped and !self.failed and !self.connection.closed and self.matches_ready == required_matches;
    }

    pub fn playerRegistry(self: *const Client) *const registry_mod.Registry {
        return &self.registry;
    }

    /// Explicit selection is local policy, not a D-Bus operation.
    /// Reject a disappeared or no longer controllable owner.
    pub fn selectPlayer(self: *Client, token: ?u64) !void {
        if (!self.ready()) return error.NotReady;
        if (token) |value| {
            const entry = self.registry.find(value) orelse return error.StaleOwner;
            if (!entry.state.can_control or entry.state.playback == .unknown) return error.NotSupported;
        }
        if (self.registry.selected == token) return;
        self.registry.selected = token;
        self.changed();
    }

    pub const Command = union(enum) {
        playback: @import("selection.zig").Action,
        seek: i64,
        set_position: struct { track: []const u8, position: i64 },
    };

    pub const CommandResult = enum { accepted, rejected, transport_failure, stale_owner };
    pub const Completion = *const fn (?*anyopaque, CommandResult) void;
    const CommandSlot = struct {
        client: ?*Client = null,
        token: u64 = 0,
        context: ?*anyopaque = null,
        callback: ?Completion = null,
    };

    /// Null token selects an eligible player for hardware playback keys only.
    /// Completion context must remain valid until callback, including teardown.
    pub fn command(self: *Client, token: ?u64, action: Command, context: ?*anyopaque, callback: Completion) !void {
        if (!self.ready()) return error.NotReady;
        const entry = if (token) |t| self.registry.find(t) orelse return error.StaleOwner else switch (action) {
            .playback => |a| self.registry.target(a) orelse return error.NoEligiblePlayer,
            else => return error.NoEligiblePlayer,
        };
        var body: wire.Writer = .{ .allocator = self.allocator };
        defer body.deinit();
        var signature: []const u8 = "";
        const method: []const u8 = switch (action) {
            .playback => |a| blk: {
                if (!entry.state.eligible(a)) return error.NotSupported;
                break :blk a.method();
            },
            .seek => |offset| blk: {
                if (!entry.state.eligible(.stop) or !entry.snapshot.can_seek) return error.NotSupported;
                try body.int(i64, offset);
                signature = "x";
                break :blk "Seek";
            },
            .set_position => |position| blk: {
                if (!entry.state.eligible(.stop) or !entry.snapshot.can_seek) return error.NotSupported;
                if (position.track.len == 0 or std.mem.eql(u8, position.track, "/org/mpris/MediaPlayer2/TrackList/NoTrack") or
                    !std.mem.eql(u8, position.track, entry.snapshot.metadata.track_id.slice())) return error.StaleTrack;
                if (position.position < 0) return error.InvalidPosition;
                if (entry.snapshot.metadata.duration_us) |duration| {
                    if (position.position > duration) return error.InvalidPosition;
                }
                try body.objectPath(position.track);
                try body.int(i64, position.position);
                signature = "ox";
                break :blk "SetPosition";
            },
        };
        for (&self.commands) |*slot| {
            if (slot.client != null) continue;
            slot.* = .{ .client = self, .token = entry.state.token, .context = context, .callback = callback };
            errdefer slot.* = .{};
            _ = try self.connection.call(entry.destination(), "/org/mpris/MediaPlayer2", "org.mpris.MediaPlayer2.Player", method, signature, &body, slot, commandReply, 5000);
            return;
        }
        return error.TooManyCommands;
    }

    fn commandReply(context: ?*anyopaque, connection: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const slot: *CommandSlot = @ptrCast(@alignCast(context.?));
        const request = slot.*;
        slot.* = .{};
        const self = request.client orelse return;
        const callback = request.callback.?;
        // Ownership changes take precedence over a late success or error.
        // Closing the transport is the only exception: its completion means
        // that no reliable result can be reported.
        if (self.stopped or self.failed or self.connection != connection or connection.closed) {
            callback(request.context, .transport_failure);
            return;
        }
        const entry = self.registry.find(request.token) orelse {
            callback(request.context, .stale_owner);
            return;
        };
        const message = result catch {
            callback(request.context, .transport_failure);
            return;
        };
        if (message.kind != .method_return or message.headers.signature.len != 0 or
            !std.mem.eql(u8, message.headers.sender orelse "", entry.destination())) {
            callback(request.context, .rejected);
            return;
        }
        callback(request.context, .accepted);
    }

    fn changed(self: *Client) void {
        if (self.on_change) |callback| callback(self.on_change_context, &self.registry);
    }

    fn disconnected(context: ?*anyopaque) void {
        const self: *Client = @ptrCast(@alignCast(context.?));
        if (self.stopped or self.failed) return;
        // Disconnect invalidates the complete discovery epoch. Connection.close
        // retires pending callbacks before reporting disconnection; failDiscovery
        // also uses this path and closes the transport immediately afterward.
        // Leave command slots intact so their completion remains exactly once.
        self.registry.clear();
        self.deferred_snapshots = @splat(0);
        self.pending_snapshots = @splat(.{});
        self.pending_owners = @splat(.{});
        self.enumeration_retry.reset();
        self.scan_after_len = 0;
        self.reconcile_needed = false;
        self.initial_list_needed = false;
        self.listing = false;
        self.listing_initial = false;
        self.blocked = null;
        self.connection.cancelCapacityInterest();
        if (self.retry_timer) |timer| timer.timerUpdate(0) catch {};
        self.failed = true;
        self.matches_ready = 0;
        self.changed();
    }

    fn failDiscovery(self: *Client) void {
        disconnected(self);
        self.connection.close();
    }

    fn helloReply(context: ?*anyopaque, connection: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const self: *Client = @ptrCast(@alignCast(context.?));
        if (self.stopped or self.failed or self.connection != connection) return;
        const message = result catch |err| {
            log.warn("session bus Hello failed: {}", .{err});
            self.failDiscovery();
            return;
        };
        if (message.kind != .method_return or !std.mem.eql(u8, message.headers.signature, "s")) {
            log.warn("session bus Hello returned an invalid reply", .{});
            self.failDiscovery();
            return;
        }
        self.installMatches() catch |err| {
            log.warn("could not subscribe to MPRIS discovery: {}", .{err});
            self.failDiscovery();
        };
    }

    fn installMatches(self: *Client) !void {
        const owner_signal: dbus.Connection.SignalHandler = .{
            .sender = bus_name,
            .path = bus_path,
            .interface = bus_name,
            .member = "NameOwnerChanged",
            .owner = self,
            .callback = ownerChanged,
        };
        const property_signal: dbus.Connection.SignalHandler = .{
            .path = "/org/mpris/MediaPlayer2",
            .interface = "org.freedesktop.DBus.Properties",
            .member = "PropertiesChanged",
            .owner = self,
            .callback = propertiesChanged,
        };
        const seek_signal: dbus.Connection.SignalHandler = .{
            .path = "/org/mpris/MediaPlayer2",
            .interface = "org.mpris.MediaPlayer2.Player",
            .member = "Seeked",
            .owner = self,
            .callback = seeked,
        };
        _ = try self.connection.subscribe(seek_signal, self, matchReply);
        _ = try self.connection.subscribe(owner_signal, self, matchReply);
        _ = try self.connection.subscribe(property_signal, self, matchReply);
    }

    fn matchReply(context: ?*anyopaque, connection: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const self: *Client = @ptrCast(@alignCast(context.?));
        if (self.stopped or self.failed or self.connection != connection) return;
        const message = result catch |err| {
            log.warn("MPRIS signal subscription failed: {}", .{err});
            self.failDiscovery();
            return;
        };
        if (message.kind != .method_return) {
            log.warn("MPRIS signal subscription returned an error", .{});
            self.failDiscovery();
            return;
        }
        self.matches_ready += 1;
        if (self.matches_ready == required_matches) {
            self.initial_list_needed = true;
            self.pump();
            if (self.ready()) self.changed();
        }
    }

    fn listNames(self: *Client, required_bytes: *usize) !void {
        if (self.listing) return;
        self.listing = true;
        self.listing_initial = self.initial_list_needed;
        errdefer self.listing = false;
        var body: wire.Writer = .{ .allocator = self.allocator };
        defer body.deinit();
        _ = try self.connection.callWithCapacity(bus_name, bus_path, bus_name, "ListNames", "", &body, self, namesReply, 5000, 0, required_bytes);
    }

    fn namesReply(context: ?*anyopaque, connection: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const self: *Client = @ptrCast(@alignCast(context.?));
        if (self.stopped or self.failed or self.connection != connection) return;
        self.listing = false;
        defer self.pump();
        const message = result catch |err| {
            log.warn("MPRIS ListNames failed: {}", .{err});
            if (recovery.transient(err)) {
                self.enumeration_retry.deferUntil(nowMs());
                if (self.listing_initial) self.initial_list_needed = true else self.reconcile_needed = true;
            } else self.listFailed();
            return;
        };
        if (message.kind != .method_return or !std.mem.eql(u8, message.headers.signature, "as")) {
            self.listFailed();
            return;
        }
        var body = message.body;
        var names = body.array(4) catch {
            self.listFailed();
            return;
        };
        var validation = names;
        while (validation.offset < validation.bytes.len) {
            _ = validation.string() catch {
                self.listFailed();
                return;
            };
        }
        body.done() catch {
            self.listFailed();
            return;
        };
        self.enumeration_retry.reset();
        // Keep only the smallest names above the cursor. ListNames order
        // can change between replies and its slices expire on return.
        var batch: [registry_mod.max_players][]const u8 = undefined;
        var count: usize = 0;
        var more = false;
        const after = self.scan_after[0..self.scan_after_len];
        while (names.offset < names.bytes.len) {
            const name = names.string() catch unreachable;
            if (!std.mem.startsWith(u8, name, player_prefix) or std.mem.eql(u8, name, player_prefix ++ "playerctld")) continue;
            if (name.len <= player_prefix.len or name.len > self.scan_after.len) continue;
            if (std.mem.order(u8, name, after) != .gt or self.registry.index(name) != null) continue;
            if (count == batch.len) {
                more = true;
                if (!nameLess({}, name, batch[0])) continue;
                batch[0] = name;
                siftNamesDown(batch[0..count]);
            } else {
                var child = count;
                count += 1;
                while (child != 0) {
                    const parent = (child - 1) / 2;
                    if (!nameLess({}, batch[parent], name)) break;
                    batch[child] = batch[parent];
                    child = parent;
                }
                batch[child] = name;
            }
        }
        std.sort.heap([]const u8, batch[0..count], {}, nameLess);
        for (batch[0..count], 0..) |name, i| {
            if (i != 0 and std.mem.eql(u8, batch[i - 1], name)) continue;
            self.queueOwner(name) catch {
                self.scan_after_len = 0;
                self.reconcile_needed = true;
                return;
            };
        }
        if (more) {
            self.reconcile_needed = true;
            const last = batch[count - 1];
            @memcpy(self.scan_after[0..last.len], last);
            self.scan_after_len = last.len;
        } else {
            self.scan_after_len = 0;
        }
    }

    fn listFailed(self: *Client) void {
        if (self.listing_initial) {
            self.failDiscovery();
        } else {
            self.scan_after_len = 0;
            self.reconcile_needed = false;
        }
    }

    fn nameLess(_: void, a: []const u8, b: []const u8) bool {
        return std.mem.order(u8, a, b) == .lt;
    }

    fn siftNamesDown(batch: [][]const u8) void {
        var parent: usize = 0;
        while (parent * 2 + 1 < batch.len) {
            var child = parent * 2 + 1;
            if (child + 1 < batch.len and nameLess({}, batch[child], batch[child + 1])) child += 1;
            if (!nameLess({}, batch[parent], batch[child])) break;
            std.mem.swap([]const u8, &batch[parent], &batch[child]);
            parent = child;
        }
    }

    fn observeCapacity(self: *Client) !void {
        try self.connection.registerCapacityObserverWithWake(.{ .owner = self, .callback = capacityAvailable });
    }

    fn capacityAvailable(context: ?*anyopaque, connection: *dbus.Connection) void {
        const self: *Client = @ptrCast(@alignCast(context.?));
        if (self.connection == connection) self.pump();
    }

    fn waitForCapacity(self: *Client, work: Work, err: anyerror, required_bytes: usize) bool {
        const demand: dbus.Connection.CapacityInterest = switch (err) {
            error.TooManyPendingCalls => .{
                .pending_slot = true,
                .outbound_bytes = if (self.blocked) |blocked| blocked.demand.outbound_bytes else 0,
            },
            error.QueueFull => .{ .pending_slot = true, .outbound_bytes = required_bytes },
            else => return false,
        };
        self.blocked = .{ .work = work, .demand = demand };
        self.connection.armCapacityInterest(demand) catch |wake_err| {
            log.warn("MPRIS could not arm capacity notification: {}", .{wake_err});
            self.failDiscovery();
        };
        return true;
    }

    fn armRecovery(self: *Client) void {
        const timer = self.retry_timer orelse return;
        if (self.failed or self.stopped) return;
        var earliest: ?i64 = self.enumeration_retry.deadline;
        for (&self.pending_owners) |*slot| {
            if (slot.queued) {
                if (slot.retry.deadline) |deadline| earliest = @min(earliest orelse deadline, deadline);
            }
        }
        for (self.registry.entries[0..self.registry.count]) |*entry| {
            for ([_]?i64{ entry.snapshot_retry.deadline, entry.identity_retry.deadline }) |maybe| {
                if (maybe) |deadline| earliest = @min(earliest orelse deadline, deadline);
            }
        }
        const delay: c_int = if (earliest) |deadline| @intCast(@max(1, deadline - nowMs())) else 0;
        timer.timerUpdate(delay) catch |err| {
            log.warn("MPRIS recovery timer failed: {}", .{err});
            self.failDiscovery();
        };
    }

    fn retryTimer(self: *Client) c_int {
        if (self.failed or self.stopped or self.connection.closed) return 0;
        self.promoteRecovery(nowMs());
        self.pump();
        return 0;
    }

    fn promoteRecovery(self: *Client, now: i64) void {
        _ = self.enumeration_retry.promote(now);
        for (&self.pending_owners) |*slot| {
            if (slot.queued) _ = slot.retry.promote(now);
        }
        for (self.registry.entries[0..self.registry.count]) |*entry| {
            if (entry.snapshot_retry.promote(now)) {
                self.requestSnapshot(entry.state.token) catch |err| {
                    log.warn("MPRIS recovery queue failed: {}", .{err});
                    entry.snapshot_retry.deferUntil(now);
                };
            }
            if (entry.identity_retry.promote(now)) entry.identity_needed = true;
        }
    }

    fn pump(self: *Client) void {
        if (self.pumping or self.stopped or self.failed or self.connection.closed or self.matches_ready != required_matches) return;
        self.pumping = true;
        defer self.pumping = false;
        defer self.armRecovery();

        var owners_busy: usize = 0;
        for (&self.pending_owners) |*slot| {
            if (slot.client == null) continue;
            if (slot.queued and self.registry.count == registry_mod.max_players) {
                slot.* = .{};
                self.scan_after_len = 0;
                self.reconcile_needed = true;
            } else {
                owners_busy += 1;
            }
        }
        self.pruneSnapshots();

        var next_owner: usize = 0;
        var next_snapshot_slot: usize = 0;
        var snapshot_head: usize = 0;
        var attempts: usize = 0;
        defer if (snapshot_head != 0) {
            const remaining = self.deferred_snapshots.len - snapshot_head;
            std.mem.copyForwards(u64, self.deferred_snapshots[0..remaining], self.deferred_snapshots[snapshot_head..]);
            @memset(self.deferred_snapshots[remaining..], 0);
        };
        while (!self.failed) {
            while (next_owner < self.pending_owners.len) : (next_owner += 1) {
                const slot = &self.pending_owners[next_owner];
                if (slot.queued and !slot.retried) break;
            }
            while (next_snapshot_slot < self.pending_snapshots.len and self.pending_snapshots[next_snapshot_slot].client != null) : (next_snapshot_slot += 1) {}
            const can_list = self.enumeration_retry.deadline == null and !self.listing and (self.initial_list_needed or
                (self.reconcile_needed and owners_busy == 0 and self.registry.count < registry_mod.max_players));
            const owner = if (next_owner < self.pending_owners.len) &self.pending_owners[next_owner] else self.oldestOwnerRetry();
            const token = if (next_snapshot_slot < self.pending_snapshots.len and snapshot_head < self.deferred_snapshots.len)
                self.deferred_snapshots[snapshot_head]
            else
                0;
            const identity_token = if (next_snapshot_slot < self.pending_snapshots.len) self.nextIdentity() else 0;
            var class = self.next_class;
            const work = for (0..4) |_| {
                switch (class) {
                    .enumeration => if (can_list) break Work{ .enumeration = {} },
                    .owner => if (owner) |slot| break Work{ .owner = slot.ticket },
                    .snapshot => if (token != 0) break Work{ .snapshot = token },
                    .identity => if (identity_token != 0) break Work{ .identity = identity_token },
                }
                class = class.next();
            } else {
                self.blocked = null;
                self.connection.cancelCapacityInterest();
                return;
            };

            self.next_class = class;
            if (self.blocked) |blocked| {
                if (std.meta.eql(blocked.work, work)) {
                    if (!self.connection.capacityReady(blocked.demand)) return;
                } else {
                    self.blocked = null;
                }
            }
            if (attempts == 32) {
                self.connection.requestCapacityTurn() catch |err| {
                    log.warn("MPRIS could not schedule dispatcher continuation: {}", .{err});
                    self.failDiscovery();
                };
                return;
            }
            attempts += 1;
            self.connection.cancelCapacityInterest();

            var required_bytes: usize = 0;
            switch (work) {
                .enumeration => {
                    self.listNames(&required_bytes) catch |err| {
                        if (self.waitForCapacity(work, err, required_bytes)) return;
                        log.warn("MPRIS name enumeration submission failed: {}", .{err});
                        if (recovery.transient(err)) {
                            self.enumeration_retry.deferUntil(nowMs());
                            self.next_class = class.next();
                            self.blocked = null;
                            continue;
                        }
                        if (self.initial_list_needed) {
                            self.failDiscovery();
                            return;
                        }
                    };
                    self.initial_list_needed = false;
                    self.reconcile_needed = false;
                },
                .owner => {
                    const slot = owner.?;
                    self.submitOwner(slot, &required_bytes) catch |err| {
                        if (self.waitForCapacity(work, err, required_bytes)) return;
                        log.warn("MPRIS owner lookup submission failed for {s}: {}", .{ slot.name[0..slot.len], err });
                        if (recovery.transient(err)) {
                            if (!self.deferOwner(slot, nowMs())) owners_busy -= 1;
                        } else {
                            slot.* = .{};
                            owners_busy -= 1;
                        }
                    };
                    if (next_owner < self.pending_owners.len) next_owner += 1;
                },
                .snapshot => {
                    const entry = self.registry.find(token).?;
                    self.submitSnapshot(&self.pending_snapshots[next_snapshot_slot], entry, &required_bytes) catch |err| {
                        if (self.waitForCapacity(work, err, required_bytes)) return;
                        log.warn("MPRIS snapshot submission failed: {}", .{err});
                        if (recovery.transient(err)) entry.snapshot_retry.deferUntil(nowMs());
                    };
                    snapshot_head += 1;
                },
                .identity => {
                    const entry = self.registry.find(identity_token).?;
                    self.submitIdentity(&self.pending_snapshots[next_snapshot_slot], entry, &required_bytes) catch |err| {
                        if (self.waitForCapacity(work, err, required_bytes)) return;
                        log.warn("MPRIS identity submission failed: {}", .{err});
                        // Preserve new or unsubmitted demand. A retry deadline
                        // gates admission after a transient transport failure.
                        if (recovery.transient(err)) {
                            entry.identity_retry.deferUntil(nowMs());
                        } else {
                            // A permanent submission error cannot leave a
                            // runnable demand that loops in this dispatcher.
                            entry.identity_needed = false;
                        }
                        self.blocked = null;
                        self.next_class = class.next();
                        continue;
                    };
                    // Only an admitted request consumes the initial demand.
                    // Later PropertiesChanged signals set the bit again.
                    entry.identity_needed = false;
                },
            }
            self.blocked = null;
            self.next_class = class.next();
        }
    }

    fn queueOwner(self: *Client, name: []const u8) !void {
        if (name.len > 255 or name.len <= player_prefix.len) return error.InvalidName;
        for (&self.pending_owners) |*slot| {
            if (slot.client != null) continue;
            self.owner_ticket +%= 1;
            slot.* = .{ .client = self, .valid = true, .queued = true, .ticket = self.owner_ticket, .len = name.len };
            @memcpy(slot.name[0..name.len], name);
            return;
        }
        return error.TooManyPlayers;
    }

    /// Return false after the bounded retry budget is spent. Preserve the
    /// enumeration cursor; a later page must not be stuck behind this name.
    fn deferOwner(self: *Client, slot: *OwnerRequest, now: i64) bool {
        if (slot.retries >= max_owner_retries) {
            // Many aliases can fail together. Report one warning per recovery
            // window rather than flooding logs with up to 128 identical errors.
            if (self.enumeration_retry.deadline == null)
                log.warn("MPRIS owner lookup retry budget exhausted; discovery continues", .{});
            log.debug("MPRIS owner lookup exhausted retries for {s}", .{slot.name[0..slot.len]});
            slot.* = .{};
            self.reconcile_needed = true;
            self.enumeration_retry.deferUntil(now);
            return false;
        }
        slot.retries += 1;
        slot.queued = true;
        slot.retried = true;
        self.owner_ticket +%= 1;
        slot.ticket = self.owner_ticket;
        slot.retry.deferUntil(now);
        return true;
    }

    fn oldestOwnerRetry(self: *Client) ?*OwnerRequest {
        var oldest: ?*OwnerRequest = null;
        for (&self.pending_owners) |*slot| {
            if (!slot.queued or !slot.retried or slot.retry.deadline != null) continue;
            if (oldest == null or slot.ticket < oldest.?.ticket) oldest = slot;
        }
        return oldest;
    }

    fn submitOwner(self: *Client, slot: *OwnerRequest, required_bytes: *usize) !void {
        var body: wire.Writer = .{ .allocator = self.allocator };
        defer body.deinit();
        try body.string(slot.name[0..slot.len]);
        _ = try self.connection.callWithCapacity(bus_name, bus_path, bus_name, "GetNameOwner", "s", &body, slot, ownerReply, 5000, 0, required_bytes);
        slot.queued = false;
    }

    fn invalidateOwner(self: *Client, name: []const u8) void {
        for (&self.pending_owners) |*slot| {
            if (slot.client == null or !std.mem.eql(u8, slot.name[0..slot.len], name)) continue;
            if (slot.queued) {
                slot.* = .{};
            } else {
                slot.valid = false;
            }
        }
    }

    fn ownerReply(context: ?*anyopaque, connection: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const slot: *OwnerRequest = @ptrCast(@alignCast(context.?));
        const request = slot.*;
        slot.* = .{};
        const self = request.client orelse return;
        if (self.stopped or self.failed or self.connection != connection or connection.closed) return;
        defer self.pump();
        if (!request.valid) return;
        const name = request.name[0..request.len];
        const message = result catch |err| {
            if (recovery.transient(err) and self.matches_ready == required_matches and self.registry.index(name) == null) {
                slot.* = request;
                _ = self.deferOwner(slot, nowMs());
            } else {
                log.warn("MPRIS owner lookup failed for {s}: {}", .{ name, err });
            }
            return;
        };
        if (message.kind == .error_reply) {
            const error_name = message.headers.error_name orelse "";
            if (!std.mem.eql(u8, error_name, "org.freedesktop.DBus.Error.NameHasNoOwner")) {
                log.warn("MPRIS owner lookup returned {s} for {s}", .{ error_name, name });
            }
            return;
        }
        if (message.kind != .method_return or !std.mem.eql(u8, message.headers.signature, "s")) return;
        var body = message.body;
        const owner = body.string() catch return;
        body.done() catch return;
        if (!wire.validUniqueName(owner)) {
            log.warn("MPRIS owner lookup returned an invalid unique name for {s}", .{name});
            return;
        }
        const token = self.registry.observe(name, owner) catch |err| {
            if (err == error.RegistryFull) {
                self.scan_after_len = 0;
                self.reconcile_needed = true;
            } else log.warn("invalid MPRIS owner for {s}: {}", .{ request.name[0..request.len], err });
            return;
        };
        if (token) |t| {
            self.registry.find(t).?.identity_needed = true;
            self.requestSnapshot(t) catch |err| log.warn("MPRIS snapshot request failed: {}", .{err});
        }
        self.changed();
    }

    fn ownerChanged(context: ?*anyopaque, _: *dbus.Connection, message: wire.Message) !void {
        const self: *Client = @ptrCast(@alignCast(context.?));
        if (self.stopped or self.failed) return;
        const change = try protocol.nameOwnerChanged(message);
        if ((change.old_owner.len != 0 and !wire.validUniqueName(change.old_owner)) or
            (change.new_owner.len != 0 and !wire.validUniqueName(change.new_owner))) return error.InvalidName;
        // An MPRIS service can own hundreds of aliases. The unique-name
        // disappearance is authoritative for all of them, even if the
        // daemon has not delivered each individual NameOwnerChanged yet.
        if (std.mem.startsWith(u8, change.name, ":")) {
            if (!wire.validUniqueName(change.name)) return error.InvalidName;
            if (change.new_owner.len != 0) return;
            // Pending GetNameOwner calls do not yet know their unique owner.
            // Conservatively invalidate the whole in-flight batch: a reply
            // captured before this disconnect must not resurrect a departed
            // service. Reconciliation will re-query names against current
            // bus ownership after those callbacks release their slots.
            var invalidated_pending = false;
            for (&self.pending_owners) |*slot| {
                if (slot.client == null or slot.queued) continue;
                slot.valid = false;
                invalidated_pending = true;
            }
            const removed = self.registry.forgetOwner(change.name);
            if (removed != 0 or invalidated_pending) {
                if (invalidated_pending) self.reconcile_needed = true;
                if (self.reconcile_needed) self.scan_after_len = 0;
                self.pump();
                self.changed();
            }
            return;
        }
        if (!std.mem.startsWith(u8, change.name, player_prefix) or std.mem.eql(u8, change.name, player_prefix ++ "playerctld")) return;
        self.invalidateOwner(change.name);
        const observed = self.registry.observe(change.name, change.new_owner) catch |err| {
            if (err != error.RegistryFull) return err;
            self.scan_after_len = 0;
            self.reconcile_needed = true;
            return;
        };
        if (change.new_owner.len == 0 and self.reconcile_needed) self.scan_after_len = 0;
        if (observed) |token| {
            self.registry.find(token).?.identity_needed = true;
            self.requestSnapshot(token) catch |err| log.warn("MPRIS snapshot request failed: {}", .{err});
        }
        self.pump();
        self.changed();
    }

    fn requestSnapshot(self: *Client, token: u64) !void {
        const entry = self.registry.find(token) orelse return;
        if (entry.snapshot_retry.deadline != null) return;
        for (&self.pending_snapshots) |*slot| {
            if (slot.client != null and !slot.identity and slot.token == token) {
                slot.refresh = true;
                return;
            }
        }
        self.pruneSnapshots();
        for (&self.deferred_snapshots) |*queued| {
            if (queued.* == token) return;
            if (queued.* != 0) continue;
            queued.* = token;
            return;
        }
        return error.TooManyPendingSnapshots;
    }

    fn pruneSnapshots(self: *Client) void {
        var kept: usize = 0;
        for (self.deferred_snapshots) |token| {
            if (token == 0) break;
            if (self.registry.find(token) == null) continue;
            self.deferred_snapshots[kept] = token;
            kept += 1;
        }
        @memset(self.deferred_snapshots[kept..], 0);
    }

    fn nextIdentity(self: *Client) u64 {
        for (self.registry.entries[0..self.registry.count]) |*entry| {
            if (!entry.identity_needed or entry.identity_retry.deadline != null) continue;
            var busy = false;
            for (&self.pending_snapshots) |*slot| {
                if (slot.client != null and slot.identity and slot.token == entry.state.token) {
                    busy = true;
                    break;
                }
            }
            if (!busy) return entry.state.token;
        }
        return 0;
    }

    fn submitIdentity(self: *Client, slot: *SnapshotRequest, entry: *const registry_mod.Entry, required_bytes: *usize) !void {
        slot.* = .{ .client = self, .token = entry.state.token, .revision = entry.identity_revision, .identity = true };
        errdefer slot.* = .{};
        var body: wire.Writer = .{ .allocator = self.allocator };
        defer body.deinit();
        try body.string(root_iface);
        _ = try self.connection.callWithCapacity(entry.destination(), "/org/mpris/MediaPlayer2", "org.freedesktop.DBus.Properties", "GetAll", "s", &body, slot, identityReply, 5000, 0, required_bytes);
    }

    fn identityReply(context: ?*anyopaque, connection: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const slot: *SnapshotRequest = @ptrCast(@alignCast(context.?));
        const request = slot.*;
        slot.* = .{};
        const self = request.client orelse return;
        if (self.stopped or self.failed or self.connection != connection or connection.closed) return;
        defer self.pump();
        const entry = self.registry.find(request.token) orelse return;
        if (result) |_| {} else |err| {
            if (recovery.transient(err)) entry.identity_retry.deferUntil(nowMs());
            return;
        }
        // A signal received while GetAll was in flight is authoritative.
        // Keep the refresh demand and issue a new request after releasing
        // this slot; never replace the newer observation with a stale reply.
        if (entry.identity_revision != request.revision) {
            entry.identity_needed = true;
            return;
        }
        const message = result catch return;
        if (message.kind != .method_return or !std.mem.eql(u8, message.headers.signature, "a{sv}") or
            !std.mem.eql(u8, message.headers.sender orelse "", entry.destination())) return;
        var body = message.body;
        const update = decodeIdentity(&body) catch return;
        body.done() catch return;
        entry.identity_retry.reset();
        const changed_identity = !std.meta.eql(entry.identity, update.value);
        entry.identity = update.value;
        entry.identity_revision += 1;
        if (changed_identity) self.changed();
    }

    const IdentityUpdate = struct {
        value: snapshots.Text(512) = .{},
        observed: bool = false,
    };

    fn decodeIdentity(body: *wire.Reader) !IdentityUpdate {
        var update: IdentityUpdate = .{};
        var values = try body.array(8);
        while (values.offset < values.bytes.len) {
            try values.alignTo(8);
            const key = try values.string();
            const sig = try values.variant();
            if (std.mem.eql(u8, key, "Identity")) {
                if (!std.mem.eql(u8, sig, "s")) return error.InvalidProperty;
                _ = update.value.set(try values.string());
                update.observed = true;
            } else try values.skip(sig);
        }
        try values.done();
        return update;
    }

    fn rootChanged(self: *Client, sender: []const u8, body: *wire.Reader) !void {
        var update = try decodeIdentity(body);
        var invalidated = try body.array(4);
        var refresh = false;
        while (invalidated.offset < invalidated.bytes.len) {
            if (std.mem.eql(u8, try invalidated.string(), "Identity")) {
                update = .{ .observed = true };
                refresh = true;
            }
        }
        try invalidated.done();
        try body.done();
        if (!update.observed) return;
        var changed_any = false;
        for (self.registry.entries[0..self.registry.count]) |*entry| {
            if (!std.mem.eql(u8, sender, entry.destination())) continue;
            const identity_changed = !std.meta.eql(entry.identity, update.value);
            if (identity_changed) changed_any = true;
            // Equal-value signals still fence an older GetAll reply.
            entry.identity = update.value;
            entry.identity_revision += 1;
            entry.identity_needed = refresh or entry.identity_needed;
        }
        if (changed_any) self.changed();
        self.pump();
    }

    fn submitSnapshot(self: *Client, slot: *SnapshotRequest, entry: *const registry_mod.Entry, required_bytes: *usize) !void {
        slot.* = .{ .client = self, .token = entry.state.token, .revision = entry.revision };
        errdefer slot.* = .{};
        var body: wire.Writer = .{ .allocator = self.allocator };
        defer body.deinit();
        try body.string("org.mpris.MediaPlayer2.Player");
        _ = try self.connection.callWithCapacity(entry.destination(), "/org/mpris/MediaPlayer2", "org.freedesktop.DBus.Properties", "GetAll", "s", &body, slot, snapshotReply, 5000, 0, required_bytes);
    }

    fn snapshotReply(context: ?*anyopaque, connection: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const slot: *SnapshotRequest = @ptrCast(@alignCast(context.?));
        const request = slot.*;
        slot.* = .{};
        const self = request.client orelse return;
        if (self.stopped or self.failed or self.connection != connection or connection.closed) return;
        defer self.pump();
        const entry = self.registry.find(request.token) orelse return;
        if (result) |_| {} else |err| {
            if (recovery.transient(err)) entry.snapshot_retry.deferUntil(nowMs()) else if (request.refresh or entry.revision != request.revision) {
                self.requestSnapshot(request.token) catch |queue_err| log.warn("MPRIS refresh failed: {}", .{queue_err});
            }
            return;
        }
        if (request.refresh or entry.revision != request.revision) {
            self.requestSnapshot(request.token) catch |err| log.warn("MPRIS refresh failed: {}", .{err});
            return;
        }
        const message = result catch return;
        if (!std.mem.eql(u8, message.headers.sender orelse "", entry.destination())) return;
        const state = protocol.getAllSnapshot(message, request.token) catch return;
        if (self.registry.updateSnapshot(request.token, request.revision, state.player, state.snapshot)) {
            entry.position_sample_ms = if (state.snapshot.position_us != null) nowMs() else null;
            entry.snapshot_retry.reset();
            self.changed();
        }
    }

    fn snapshotInFlight(self: *const Client, token: u64) bool {
        for (&self.pending_snapshots) |*slot| {
            if (slot.client != null and !slot.identity and slot.token == token) return true;
        }
        return false;
    }

    fn seeked(context: ?*anyopaque, connection: *dbus.Connection, message: wire.Message) !void {
        const self: *Client = @ptrCast(@alignCast(context.?));
        if (self.stopped or self.failed or self.connection != connection) return;
        if (message.kind != .signal or
            !std.mem.eql(u8, message.headers.path orelse "", "/org/mpris/MediaPlayer2") or
            !std.mem.eql(u8, message.headers.interface orelse "", "org.mpris.MediaPlayer2.Player") or
            !std.mem.eql(u8, message.headers.member orelse "", "Seeked") or
            !std.mem.eql(u8, message.headers.signature, "x")) return error.InvalidSignal;
        const sender = message.headers.sender orelse return;
        var body = message.body;
        const position = try body.int(i64);
        try body.done();
        if (position < 0) return error.InvalidSignal;
        var changed_any = false;
        for (self.registry.entries[0..self.registry.count]) |*entry| {
            if (!std.mem.eql(u8, sender, entry.destination())) continue;
            const token = entry.state.token;
            var snapshot = entry.snapshot;
            snapshot.position_us = position;
            if (self.registry.updateSnapshot(token, entry.revision, entry.state, snapshot)) {
                entry.position_sample_ms = nowMs();
                changed_any = true;
            }
        }
        if (changed_any) self.changed();
    }

    fn propertiesChanged(context: ?*anyopaque, _: *dbus.Connection, message: wire.Message) !void {
        const self: *Client = @ptrCast(@alignCast(context.?));
        if (self.stopped or self.failed) return;
        const sender = message.headers.sender orelse return;
        if (!std.mem.eql(u8, message.headers.signature, "sa{sv}as")) return error.InvalidSignal;
        var body = message.body;
        const iface = try body.string();
        if (std.mem.eql(u8, iface, root_iface)) return self.rootChanged(sender, &body);
        if (!std.mem.eql(u8, iface, "org.mpris.MediaPlayer2.Player")) return;
        var changed_any = false;
        for (self.registry.entries[0..self.registry.count]) |*entry| {
            if (!std.mem.eql(u8, sender, entry.destination())) continue;
            const token = entry.state.token;
            const update = try protocol.propertiesChangedSnapshot(message, entry.state, entry.snapshot);
            if (!update.observed) continue;
            const state_changed = !std.meta.eql(entry.state, update.player) or !std.meta.eql(entry.snapshot, update.snapshot);
            const clock_changed = entry.state.playback != update.player.playback or entry.snapshot.rate != update.snapshot.rate;
            if (state_changed or update.position_observed or self.snapshotInFlight(token)) {
                if (self.registry.updateSnapshot(token, entry.revision, update.player, update.snapshot)) {
                    if (entry.snapshot.position_us == null or (clock_changed and !update.position_observed)) {
                        entry.position_sample_ms = null;
                    } else if (update.position_observed) {
                        entry.position_sample_ms = nowMs();
                    }
                    changed_any = changed_any or state_changed or update.position_observed;
                }
            }
            if (update.needs_refresh or (clock_changed and !update.position_observed)) self.requestSnapshot(token) catch |err| log.warn("MPRIS refresh failed: {}", .{err});
        }
        if (changed_any) self.changed();
        self.pump();
    }
};

test "root identity reply rejects stale generation and preserves refresh demand" {
    const allocator = std.testing.allocator;
    var connection: dbus.Connection = .{ .allocator = allocator, .fd = -1 };
    var client: Client = .{ .allocator = allocator, .connection = &connection };
    const token = (try client.registry.observe(player_prefix ++ "identity", ":1.7")).?;
    const entry = client.registry.find(token).?;
    try std.testing.expect(entry.identity.set("newer signal"));
    entry.identity_revision = 1;

    const slot = &client.pending_snapshots[0];
    slot.* = .{ .client = &client, .token = token, .revision = 0, .identity = true };
    var body: wire.Writer = .{ .allocator = allocator };
    defer body.deinit();
    const values = try body.beginArray(8);
    try body.alignTo(8);
    try body.string("Identity");
    try body.variant("s");
    try body.string("stale reply");
    try body.endArray(values);
    var reply = try wire.encode(allocator, .method_return, 0, 1, .{
        .sender = ":1.7",
        .reply_serial = 1,
        .signature = "a{sv}",
    }, &body);
    defer reply.deinit();
    Client.identityReply(slot, &connection, try wire.decode(reply.bytes.items));
    try std.testing.expectEqualStrings("newer signal", entry.identity.slice());
    try std.testing.expectEqual(@as(u64, 1), entry.identity_revision);
    try std.testing.expect(entry.identity_needed);
    try std.testing.expect(slot.client == null);

    // An owner replacement also makes the old token ineligible.
    entry.identity_needed = false;
    slot.* = .{ .client = &client, .token = token, .revision = 1, .identity = true };
    const replacement = (try client.registry.observe(player_prefix ++ "identity", ":1.8")).?;
    Client.identityReply(slot, &connection, try wire.decode(reply.bytes.items));
    try std.testing.expectEqual(@as(u64, 0), client.registry.find(replacement).?.identity_revision);
    try std.testing.expectEqualStrings("", client.registry.find(replacement).?.identity.slice());
}

test "command completion validates owner and reply without changing playback state" {
    const allocator = std.testing.allocator;
    var connection: dbus.Connection = .{ .allocator = allocator, .fd = -1, .unique_name = ":1.42" };
    var client: Client = .{ .allocator = allocator, .connection = &connection };
    const Probe = struct {
        result: ?Client.CommandResult = null,
        count: usize = 0,
        fn done(context: ?*anyopaque, outcome: Client.CommandResult) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.count += 1;
            self.result = outcome;
        }
    };
    const token = (try client.registry.observe(player_prefix ++ "command", ":1.7")).?;
    const initial = client.registry.find(token).?.state;
    var probe: Probe = .{};
    const slot = &client.commands[0];

    // A successful empty MPRIS reply is an acknowledgement, not a state update.
    slot.* = .{ .client = &client, .token = token, .context = &probe, .callback = Probe.done };
    var body: wire.Writer = .{ .allocator = allocator };
    defer body.deinit();
    var ok = try wire.encode(allocator, .method_return, 0, 1, .{
        .sender = ":1.7", .reply_serial = 1,
    }, &body);
    defer ok.deinit();
    Client.commandReply(slot, &connection, try wire.decode(ok.bytes.items));
    try std.testing.expectEqual(@as(?Client.CommandResult, .accepted), probe.result);
    try std.testing.expectEqual(@as(usize, 1), probe.count);
    try std.testing.expect(std.meta.eql(initial, client.registry.find(token).?.state));
    try std.testing.expect(slot.client == null);

    // A remote method error is not a transport error.
    probe = .{};
    slot.* = .{ .client = &client, .token = token, .context = &probe, .callback = Probe.done };
    var rejected = try wire.encode(allocator, .error_reply, 0, 2, .{
        .sender = ":1.7", .reply_serial = 2, .error_name = "org.mpris.MediaPlayer2.Player.Error",
    }, &body);
    defer rejected.deinit();
    Client.commandReply(slot, &connection, try wire.decode(rejected.bytes.items));
    try std.testing.expectEqual(@as(?Client.CommandResult, .rejected), probe.result);
    try std.testing.expectEqual(@as(usize, 1), probe.count);

    // Owner replacement fences an old reply even when its sender is valid.
    probe = .{};
    slot.* = .{ .client = &client, .token = token, .context = &probe, .callback = Probe.done };
    const next = (try client.registry.observe(player_prefix ++ "command", ":1.8")).?;
    Client.commandReply(slot, &connection, try wire.decode(ok.bytes.items));
    try std.testing.expectEqual(@as(?Client.CommandResult, .stale_owner), probe.result);
    try std.testing.expectEqual(@as(usize, 1), probe.count);
    try std.testing.expect(client.registry.find(next) != null);

    // A transport failure reports exactly once and frees the bounded slot.
    probe = .{};
    slot.* = .{ .client = &client, .token = next, .context = &probe, .callback = Probe.done };
    Client.commandReply(slot, &connection, error.Timeout);
    try std.testing.expectEqual(@as(?Client.CommandResult, .transport_failure), probe.result);
    try std.testing.expectEqual(@as(usize, 1), probe.count);
    try std.testing.expect(slot.client == null);
}

test "closing a command connection reports once and releases command slots" {
    const allocator = std.testing.allocator;
    var connection: dbus.Connection = .{ .allocator = allocator, .fd = -1, .unique_name = ":1.42" };
    defer {
        connection.pending.deinit(allocator);
        connection.write_buf.deinit(allocator);
    }
    var client: Client = .{ .allocator = allocator, .connection = &connection };
    const Probe = struct {
        result: ?Client.CommandResult = null,
        count: usize = 0,
        fn done(context: ?*anyopaque, outcome: Client.CommandResult) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.result = outcome;
            self.count += 1;
        }
    };
    const token = (try client.registry.observe(player_prefix ++ "closing", ":1.7")).?;
    var probe: Probe = .{};
    client.commands[0] = .{ .client = &client, .token = token, .context = &probe, .callback = Probe.done };
    try connection.pending.append(allocator, .{
        .serial = 1, .deadline = 0, .owner = &client.commands[0], .callback = Client.commandReply,
    });
    client.stopped = true;
    connection.close();
    try std.testing.expectEqual(@as(?Client.CommandResult, .transport_failure), probe.result);
    try std.testing.expectEqual(@as(usize, 1), probe.count);
    try std.testing.expect(client.commands[0].client == null);
    connection.close();
    try std.testing.expectEqual(@as(usize, 1), probe.count);
}

test "unique owner disappearance clears all aliases without per-name loss signals" {
    const allocator = std.testing.allocator;
    var connection: dbus.Connection = .{ .allocator = allocator, .fd = -1 };
    var client: Client = .{ .allocator = allocator, .connection = &connection };
    const a = (try client.registry.observe(player_prefix ++ "alias_a", ":1.7")).?;
    const b = (try client.registry.observe(player_prefix ++ "alias_b", ":1.7")).?;
    client.registry.selected = b;
    const other = (try client.registry.observe(player_prefix ++ "other", ":1.8")).?;

    var signal_body: wire.Writer = .{ .allocator = allocator };
    defer signal_body.deinit();
    try signal_body.string(":1.7");
    try signal_body.string(":1.7");
    try signal_body.string("");
    var signal = try wire.encode(allocator, .signal, 0, 1, .{
        .path = bus_path,
        .interface = bus_name,
        .member = "NameOwnerChanged",
        .signature = "sss",
    }, &signal_body);
    defer signal.deinit();
    try Client.ownerChanged(&client, &connection, try wire.decode(signal.bytes.items));
    try std.testing.expectEqual(@as(usize, 1), client.registry.count);
    try std.testing.expect(client.registry.find(a) == null);
    try std.testing.expect(client.registry.find(b) == null);
    try std.testing.expect(client.registry.selected == null);
    try std.testing.expect(client.registry.find(other) != null);
}

test "unique owner loss invalidates unresolved owner lookups before stale replies" {
    const allocator = std.testing.allocator;
    var connection: dbus.Connection = .{ .allocator = allocator, .fd = -1 };
    var client: Client = .{ .allocator = allocator, .connection = &connection };
    const name = player_prefix ++ "not_yet_registered";
    const slot = &client.pending_owners[0];
    slot.* = .{ .client = &client, .valid = true, .len = name.len };
    @memcpy(slot.name[0..name.len], name);

    var signal_body: wire.Writer = .{ .allocator = allocator };
    defer signal_body.deinit();
    try signal_body.string(":1.7");
    try signal_body.string(":1.7");
    try signal_body.string("");
    var signal = try wire.encode(allocator, .signal, 0, 1, .{
        .path = bus_path,
        .interface = bus_name,
        .member = "NameOwnerChanged",
        .signature = "sss",
    }, &signal_body);
    defer signal.deinit();
    try Client.ownerChanged(&client, &connection, try wire.decode(signal.bytes.items));

    try std.testing.expect(!slot.valid);
    try std.testing.expect(client.reconcile_needed);
    var reply_body: wire.Writer = .{ .allocator = allocator };
    defer reply_body.deinit();
    try reply_body.string(":1.7");
    var reply = try wire.encode(allocator, .method_return, 0, 2, .{
        .reply_serial = 1,
        .signature = "s",
    }, &reply_body);
    defer reply.deinit();
    Client.ownerReply(slot, &connection, try wire.decode(reply.bytes.items));
    try std.testing.expect(slot.client == null);
    try std.testing.expectEqual(@as(usize, 0), client.registry.count);
    try std.testing.expect(client.reconcile_needed);
}

test "alias departure preserves replacement owner and rejects stale snapshot" {
    const allocator = std.testing.allocator;
    var connection: dbus.Connection = .{ .allocator = allocator, .fd = -1 };
    var client: Client = .{ .allocator = allocator, .connection = &connection };
    const replaced_name = player_prefix ++ "shared";
    const old_token = (try client.registry.observe(replaced_name, ":1.7")).?;
    const sibling = (try client.registry.observe(player_prefix ++ "sibling", ":1.7")).?;
    const unrelated = (try client.registry.observe(player_prefix ++ "unrelated", ":1.8")).?;
    client.registry.selected = old_token;

    // An owner replacement invalidates the old token and selection while
    // leaving other aliases of the departing service for bulk cleanup.
    const fresh = (try client.registry.observe(replaced_name, ":1.9")).?;
    try std.testing.expect(client.registry.selected == null);
    try std.testing.expect(fresh > old_token);

    // The delayed snapshot from the old ownership epoch must not change
    // the newly installed player, even if it arrives successfully.
    const slot = &client.pending_snapshots[0];
    slot.* = .{ .client = &client, .token = old_token, .revision = 0 };
    var reply_body: wire.Writer = .{ .allocator = allocator };
    defer reply_body.deinit();
    const props = try reply_body.beginArray(8);
    try reply_body.alignTo(8);
    try reply_body.string("PlaybackStatus");
    try reply_body.variant("s");
    try reply_body.string("Playing");
    try reply_body.endArray(props);
    var reply = try wire.encode(allocator, .method_return, 0, 2, .{
        .sender = ":1.7",
        .reply_serial = 1,
        .signature = "a{sv}",
    }, &reply_body);
    defer reply.deinit();
    Client.snapshotReply(slot, &connection, try wire.decode(reply.bytes.items));
    try std.testing.expect(slot.client == null);
    try std.testing.expectEqual(@as(u64, 0), client.registry.find(fresh).?.revision);
    try std.testing.expectEqual(@as(usize, 3), client.registry.count);

    var signal_body: wire.Writer = .{ .allocator = allocator };
    defer signal_body.deinit();
    try signal_body.string(":1.7");
    try signal_body.string(":1.7");
    try signal_body.string("");
    var signal = try wire.encode(allocator, .signal, 0, 3, .{
        .path = bus_path,
        .interface = bus_name,
        .member = "NameOwnerChanged",
        .signature = "sss",
    }, &signal_body);
    defer signal.deinit();
    try Client.ownerChanged(&client, &connection, try wire.decode(signal.bytes.items));
    try std.testing.expectEqual(@as(usize, 2), client.registry.count);
    try std.testing.expect(client.registry.find(sibling) == null);
    try std.testing.expect(client.registry.find(fresh) != null);
    try std.testing.expect(client.registry.find(unrelated) != null);
}

test "owner callback releases failed and invalidated request slots" {
    var connection: dbus.Connection = .{ .allocator = std.testing.allocator, .fd = -1 };
    var client: Client = .{ .allocator = std.testing.allocator, .connection = &connection };
    const name = player_prefix ++ "test";
    const slot = &client.pending_owners[0];
    slot.* = .{ .client = &client, .valid = true, .len = name.len };
    @memcpy(slot.name[0..name.len], name);
    Client.ownerReply(slot, &connection, error.Timeout);
    try std.testing.expect(slot.client == null);
    slot.* = .{ .client = &client, .valid = true, .len = name.len };
    @memcpy(slot.name[0..name.len], name);
    client.invalidateOwner(name);
    try std.testing.expect(!slot.valid);
    try std.testing.expect(slot.client != null);
    Client.ownerReply(slot, &connection, error.Disconnected);
    try std.testing.expect(slot.client == null);
    try std.testing.expectEqual(@as(usize, 0), client.registry.count);
}

test "disconnect clears registry and disables discovery" {
    var connection: dbus.Connection = .{ .allocator = std.testing.allocator, .fd = -1 };
    var client: Client = .{ .allocator = std.testing.allocator, .connection = &connection };
    _ = try client.registry.observe(player_prefix ++ "test", ":1.2");
    Client.disconnected(&client);
    try std.testing.expect(client.failed);
    try std.testing.expectEqual(@as(usize, 0), client.registry.count);
    try std.testing.expectEqual(@as(u8, 0), client.matches_ready);
}

test "disconnect retires owner and snapshot recovery state without consuming commands" {
    var connection: dbus.Connection = .{ .allocator = std.testing.allocator, .fd = -1 };
    var client: Client = .{ .allocator = std.testing.allocator, .connection = &connection, .matches_ready = required_matches };
    const token = (try client.registry.observe(player_prefix ++ "disconnect_cleanup", ":1.7")).?;
    try client.queueOwner(player_prefix ++ "queued_owner");
    client.pending_snapshots[0] = .{ .client = &client, .token = token };
    client.deferred_snapshots[0] = token;
    client.commands[0] = .{ .client = &client, .token = token };
    client.enumeration_retry.deferUntil(100);
    client.pending_owners[0].retry.deferUntil(100);
    client.scan_after[0] = 'x';
    client.scan_after_len = 1;
    client.reconcile_needed = true;
    client.initial_list_needed = true;
    client.listing = true;
    client.listing_initial = true;
    Client.disconnected(&client);
    try std.testing.expect(client.failed);
    try std.testing.expectEqual(@as(usize, 0), client.registry.count);
    try std.testing.expect(client.enumeration_retry.deadline == null);
    try std.testing.expectEqual(@as(usize, 0), client.scan_after_len);
    try std.testing.expect(!client.reconcile_needed and !client.initial_list_needed);
    try std.testing.expect(!client.listing and !client.listing_initial);
    try std.testing.expect(client.pending_owners[0].client == null);
    try std.testing.expect(client.pending_snapshots[0].client == null);
    try std.testing.expectEqual(@as(u64, 0), client.deferred_snapshots[0]);
    try std.testing.expect(client.commands[0].client == &client);
    Client.disconnected(&client);
    try std.testing.expect(client.commands[0].client == &client);
}

test "successful stale owner reply cannot resurrect a departed player" {
    const allocator = std.testing.allocator;
    var connection: dbus.Connection = .{ .allocator = allocator, .fd = -1 };
    var client: Client = .{ .allocator = allocator, .connection = &connection };
    const name = player_prefix ++ "test";
    _ = try client.registry.observe(name, ":1.2");
    const slot = &client.pending_owners[0];
    slot.* = .{ .client = &client, .valid = true, .len = name.len };
    @memcpy(slot.name[0..name.len], name);

    var signal_body: wire.Writer = .{ .allocator = allocator };
    defer signal_body.deinit();
    try signal_body.string(name);
    try signal_body.string(":1.2");
    try signal_body.string("");
    var signal = try wire.encode(allocator, .signal, 0, 1, .{
        .path = bus_path,
        .interface = bus_name,
        .member = "NameOwnerChanged",
        .signature = "sss",
    }, &signal_body);
    defer signal.deinit();
    try Client.ownerChanged(&client, &connection, try wire.decode(signal.bytes.items));

    var reply_body: wire.Writer = .{ .allocator = allocator };
    defer reply_body.deinit();
    try reply_body.string(":1.2");
    var reply = try wire.encode(allocator, .method_return, 0, 2, .{
        .reply_serial = 1,
        .signature = "s",
    }, &reply_body);
    defer reply.deinit();
    Client.ownerReply(slot, &connection, try wire.decode(reply.bytes.items));
    try std.testing.expect(slot.client == null);
    try std.testing.expectEqual(@as(usize, 0), client.registry.count);
}

test "owner discovery requests complete through event loop transport" {
    const allocator = std.testing.allocator;
    const c = std.posix.system;
    const display = try wl.Server.create();
    defer display.destroy();
    const loop = display.getEventLoop();
    var fds: [2]c_int = undefined;
    if (c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC, 0, &fds) != 0) return error.SocketFailed;
    defer _ = c.close(fds[1]);
    var connection: dbus.Connection = .{ .allocator = allocator, .fd = fds[0] };
    var client: Client = .{ .allocator = allocator, .connection = &connection };
    defer {
        connection.close();
        connection.read_buf.deinit(allocator);
        connection.write_buf.deinit(allocator);
        connection.pending.deinit(allocator);
        connection.handlers.deinit(allocator);
        connection.signals.deinit(allocator);
    }
    connection.event_loop = loop;
    try client.observeCapacity();
    connection.unique_name = ":1.42";
    connection.on_disconnect = .{ .owner = &client, .callback = Client.disconnected };
    connection.source = try loop.addFd(*dbus.Connection, connection.fd, .{ .readable = true }, dbus.Connection.onFd, &connection);
    connection.timer = try loop.addTimer(*dbus.Connection, dbus.Connection.onTimer, &connection);

    const name = player_prefix ++ "transport";
    client.matches_ready = required_matches;
    try client.queueOwner(name);
    client.pump();
    try std.testing.expectEqual(@as(usize, 1), connection.pending.items.len);
    const serial = connection.pending.items[0].serial;
    try connection.flush();
    var request_bytes: [4096]u8 = undefined;
    const n = c.read(fds[1], &request_bytes, request_bytes.len);
    try std.testing.expect(n > 0);
    var request = try wire.decode(request_bytes[0..@intCast(n)]);
    try std.testing.expectEqualStrings("GetNameOwner", request.headers.member.?);
    try std.testing.expectEqualStrings(name, try request.body.string());

    var body: wire.Writer = .{ .allocator = allocator };
    defer body.deinit();
    try body.string(":1.7");
    var reply = try wire.encode(allocator, .method_return, 0, 1, .{
        .reply_serial = serial,
        .signature = "s",
    }, &body);
    defer reply.deinit();
    const bytes = reply.bytes.items;
    try std.testing.expectEqual(@as(isize, @intCast(bytes.len)), c.write(fds[1], bytes.ptr, bytes.len));
    try loop.dispatch(100);
    try std.testing.expectEqual(@as(usize, 1), client.registry.count);
    // Discovery schedules both root identity and player GetAll requests.
    try std.testing.expectEqual(@as(usize, 2), connection.pending.items.len);
    var identity_requests: usize = 0;
    var player_requests: usize = 0;
    for (&client.pending_snapshots) |*slot| {
        if (slot.client == null) continue;
        if (slot.identity) identity_requests += 1 else player_requests += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), identity_requests);
    try std.testing.expectEqual(@as(usize, 1), player_requests);
    for (0..10) |_| {
        if (connection.pending.items.len == 0) break;
        for (connection.pending.items) |*pending| pending.deadline = 0;
        _ = dbus.Connection.onTimer(&connection);
    }
    try std.testing.expectEqual(@as(usize, 0), connection.pending.items.len);
    for (&client.pending_snapshots) |*slot| try std.testing.expect(slot.client == null);
    try std.testing.expect(client.pending_owners[0].client == null);

    try client.queueOwner(player_prefix ++ "timeout");
    client.pump();
    for (0..3) |attempt| {
        try std.testing.expectEqual(@as(usize, 1), connection.pending.items.len);
        try std.testing.expectEqual(attempt != 0, client.pending_owners[0].retried);
        connection.pending.items[0].deadline = 0;
        _ = dbus.Connection.onTimer(&connection);
        try std.testing.expectEqual(@as(usize, 0), connection.pending.items.len);
        const owner_slot = &client.pending_owners[0];
        try std.testing.expect(owner_slot.queued);
        try std.testing.expect(owner_slot.retry.deadline != null);
        client.pump();
        try std.testing.expectEqual(@as(usize, 0), connection.pending.items.len);
        if (attempt != 2) {
            try std.testing.expect(owner_slot.retry.promote(owner_slot.retry.deadline.?));
            client.pump();
        }
    }
    client.invalidateOwner(player_prefix ++ "timeout");
    try std.testing.expect(client.pending_owners[0].client == null);

    // Both refresh classes retained independent demand after timeout.
    const recovered = &client.registry.entries[0];
    try std.testing.expect(recovered.snapshot_retry.deadline != null);
    try std.testing.expect(recovered.identity_retry.deadline != null);
    recovered.snapshot_retry.reset();
    recovered.identity_retry.reset();

    // Occupied slots may belong to departed owners. A current owner must
    // retain its snapshot demand until one of those callbacks completes.
    const token = client.registry.entries[0].state.token;
    for (&client.pending_snapshots) |*slot| slot.* = .{ .client = &client, .token = 999 };
    try client.requestSnapshot(token);
    try client.requestSnapshot(token);
    try std.testing.expectEqual(token, client.deferred_snapshots[0]);
    try std.testing.expectEqual(@as(u64, 0), client.deferred_snapshots[1]);
    Client.snapshotReply(&client.pending_snapshots[0], &connection, error.Timeout);
    try std.testing.expectEqual(@as(u64, 0), client.deferred_snapshots[0]);
    try std.testing.expectEqual(token, client.pending_snapshots[0].token);
    try std.testing.expectEqual(@as(usize, 1), connection.pending.items.len);
    // Synthetic occupied slots have no transport callbacks.
    for (client.pending_snapshots[1..]) |*slot| slot.* = .{};

    // A saturated owner pool requests reconciliation, but cannot enumerate
    // until the previous batch has completed.
    client.matches_ready = required_matches;
    client.reconcile_needed = true;
    client.pending_owners[0] = .{ .client = &client };
    client.pump();
    try std.testing.expect(!client.listing);
    Client.ownerReply(&client.pending_owners[0], &connection, error.Timeout);
    // Releasing the saturated owner slot starts the queued enumeration.
    // Its transport failure is delivered asynchronously by the test below.
    try std.testing.expect(client.listing);
    try std.testing.expect(!client.reconcile_needed);

    // Fill the real pending-call table, not merely the media slot arrays.
    // The outstanding snapshot remains live while reconciliation is deferred.
    const Filler = struct {
        fn complete(_: ?*anyopaque, _: *dbus.Connection, _: dbus.Connection.Failure!wire.Message) void {}
    };
    var empty: wire.Writer = .{ .allocator = allocator };
    defer empty.deinit();
    while (true) {
        _ = connection.call(bus_name, bus_path, bus_name, "ListNames", "", &empty, null, Filler.complete, 5000) catch |err| {
            try std.testing.expectEqual(error.TooManyPendingCalls, err);
            break;
        };
    }
    const overflow_token = (try client.registry.observe(player_prefix ++ "transport_overflow", ":1.8")).?;
    try client.requestSnapshot(overflow_token);
    try std.testing.expectEqual(overflow_token, client.deferred_snapshots[0]);
    client.pump();
    try std.testing.expectEqual(overflow_token, client.deferred_snapshots[0]);
    // Only the unrelated filler expires. No media completion can drive
    // this retry, and the timer handler must not deliver it synchronously.
    connection.pending.items[connection.pending.items.len - 1].deadline = 0;
    _ = dbus.Connection.onTimer(&connection);
    try std.testing.expectEqual(overflow_token, client.deferred_snapshots[0]);
    try loop.dispatch(0);
    try std.testing.expectEqual(@as(u64, 0), client.deferred_snapshots[0]);
    try std.testing.expectEqual(overflow_token, client.pending_snapshots[1].token);
    // An owner lookup rejected by the full transport keeps its copied name
    // until the next pump can admit it.
    try client.queueOwner(player_prefix ++ "queued_transport");
    client.pump();
    try std.testing.expect(client.pending_owners[0].queued);
    try std.testing.expectEqualStrings(player_prefix ++ "queued_transport", client.pending_owners[0].name[0..client.pending_owners[0].len]);
    // The older owner lookup keeps its turn even when this completion
    // generates a new snapshot refresh.
    try client.requestSnapshot(token);
    for (connection.pending.items) |*pending| {
        if (pending.owner == @as(?*anyopaque, @ptrCast(&client.pending_snapshots[0]))) {
            pending.deadline = 0;
            break;
        }
    }
    _ = dbus.Connection.onTimer(&connection);
    try std.testing.expect(client.pending_owners[0].client == &client);
    try std.testing.expect(!client.pending_owners[0].queued);
    const retry = &client.registry.find(token).?.snapshot_retry;
    try std.testing.expect(retry.deadline != null);
    try std.testing.expectEqual(@as(u64, 0), client.deferred_snapshots[0]);
    client.promoteRecovery(retry.deadline.?);
    client.pump();
    try std.testing.expectEqual(token, client.deferred_snapshots[0]);
    connection.pending.items[2].deadline = 0; // Release one unrelated filler.
    _ = dbus.Connection.onTimer(&connection);
    try loop.dispatch(0);
    try std.testing.expectEqual(@as(u64, 0), client.deferred_snapshots[0]);
    try std.testing.expectEqual(token, client.pending_snapshots[0].token);
    connection.close();
    try std.testing.expect(client.failed);
    try std.testing.expectEqual(@as(usize, 0), client.registry.count);
    try std.testing.expectEqual(@as(usize, 0), connection.pending.items.len);
    try std.testing.expect(client.pending_owners[0].client == null);
}

test "registry and owner pool capacity preserve reconciliation demand" {
    const allocator = std.testing.allocator;
    var connection: dbus.Connection = .{ .allocator = allocator, .fd = -1 };
    var client: Client = .{ .allocator = allocator, .connection = &connection };
    client.matches_ready = required_matches;
    var name_buf: [255]u8 = undefined;
    for (0..registry_mod.max_players) |i| {
        const name = try std.fmt.bufPrint(&name_buf, player_prefix ++ "capacity_{d}", .{i});
        _ = try client.registry.observe(name, ":1.7");
        client.pending_owners[i] = .{ .client = &client };
    }
    try std.testing.expectError(error.TooManyPlayers, client.queueOwner(player_prefix ++ "overflow"));
    try std.testing.expectError(error.RegistryFull, client.registry.observe(player_prefix ++ "overflow", ":1.8"));
    client.reconcile_needed = true;
    client.pump();
    try std.testing.expect(client.reconcile_needed);
    try std.testing.expect(!client.listing);
    _ = try client.registry.observe(player_prefix ++ "capacity_0", "");
    client.pump();
    try std.testing.expect(client.reconcile_needed);
    try std.testing.expect(!client.listing);
    for (&client.pending_owners) |*slot| slot.* = .{};
    // A permanent submission failure retires demand without spinning.
    client.pump();
    try std.testing.expect(!client.reconcile_needed);
    try std.testing.expect(!client.listing);
    _ = try client.registry.observe(player_prefix ++ "overflow", ":1.8");
    try std.testing.expectEqual(@as(usize, registry_mod.max_players), client.registry.count);
}

test "enumeration cursor advances past a full batch in reverse bus order" {
    const allocator = std.testing.allocator;
    var connection: dbus.Connection = .{ .allocator = allocator, .fd = -1 };
    var client: Client = .{ .allocator = allocator, .connection = &connection };
    var body: wire.Writer = .{ .allocator = allocator };
    defer body.deinit();
    const names = try body.beginArray(4);
    try body.string(player_prefix ++ "z_last");
    var name_buf: [255]u8 = undefined;
    for (0..registry_mod.max_players) |i| {
        const name = try std.fmt.bufPrint(&name_buf, player_prefix ++ "batch_{d}", .{registry_mod.max_players - i});
        try body.string(name);
    }
    try body.endArray(names);
    var reply = try wire.encode(allocator, .method_return, 0, 1, .{
        .reply_serial = 1,
        .signature = "as",
    }, &body);
    defer reply.deinit();

    Client.namesReply(&client, &connection, try wire.decode(reply.bytes.items));
    try std.testing.expect(client.reconcile_needed);
    for (&client.pending_owners) |*slot| {
        try std.testing.expect(slot.queued);
        try std.testing.expect(!std.mem.eql(u8, slot.name[0..slot.len], player_prefix ++ "z_last"));
        slot.* = .{};
    }
    client.reconcile_needed = false;
    Client.namesReply(&client, &connection, try wire.decode(reply.bytes.items));
    const remaining = &client.pending_owners[0];
    try std.testing.expect(remaining.queued);
    try std.testing.expectEqualStrings(player_prefix ++ "z_last", remaining.name[0..remaining.len]);
    try std.testing.expect(client.pending_owners[1].client == null);
    try std.testing.expect(!client.reconcile_needed);
}

test "tracked equal observation invalidates an in-flight snapshot but untracked properties do not" {
    const allocator = std.testing.allocator;
    var connection: dbus.Connection = .{ .allocator = allocator, .fd = -1 };
    var client: Client = .{ .allocator = allocator, .connection = &connection };
    const token = (try client.registry.observe(player_prefix ++ "freshness", ":1.7")).?;
    const slot = &client.pending_snapshots[0];
    slot.* = .{ .client = &client, .token = token };

    for ([_][]const u8{ "Untracked", "CanPause" }, 0..) |key, expected_revision| {
        var body: wire.Writer = .{ .allocator = allocator };
        defer body.deinit();
        try body.string("org.mpris.MediaPlayer2.Player");
        const props = try body.beginArray(8);
        try body.alignTo(8);
        try body.string(key);
        try body.variant("b");
        try body.boolean(false);
        try body.endArray(props);
        const invalidated = try body.beginArray(4);
        try body.endArray(invalidated);
        var signal = try wire.encode(allocator, .signal, 0, 1, .{
            .sender = ":1.7",
            .path = "/org/mpris/MediaPlayer2",
            .interface = "org.freedesktop.DBus.Properties",
            .member = "PropertiesChanged",
            .signature = "sa{sv}as",
        }, &body);
        defer signal.deinit();
        try Client.propertiesChanged(&client, &connection, try wire.decode(signal.bytes.items));
        try std.testing.expectEqual(@as(u64, @intCast(expected_revision)), client.registry.find(token).?.revision);
    }
    Client.snapshotReply(slot, &connection, error.Timeout);
    try std.testing.expect(client.registry.find(token).?.snapshot_retry.deadline != null);
    try std.testing.expectEqual(@as(u64, 0), client.deferred_snapshots[0]);
    try std.testing.expect(!client.registry.find(token).?.state.can_pause);
}

test "owner retry exhaustion releases scan slots and preserves pagination" {
    const allocator = std.testing.allocator;
    var connection: dbus.Connection = .{ .allocator = allocator, .fd = -1 };
    var client: Client = .{ .allocator = allocator, .connection = &connection, .matches_ready = required_matches };
    const name = player_prefix ++ "persistently_unresponsive";
    try client.queueOwner(name);
    const slot = &client.pending_owners[0];
    const player = (try client.registry.observe(player_prefix ++ "healthy", ":1.7")).?;
    client.scan_after[0] = 'z';
    client.scan_after_len = 1;
    client.reconcile_needed = true;
    for (0..max_owner_retries) |i| {
        // The real dispatcher marks an admitted request as in-flight.
        slot.queued = false;
        Client.ownerReply(slot, &connection, error.Timeout);
        try std.testing.expect(slot.client != null);
        try std.testing.expect(slot.queued);
        try std.testing.expect(slot.retried);
        try std.testing.expectEqual(@as(u8, @intCast(i + 1)), slot.retries);
        try std.testing.expect(slot.retry.deadline != null);
        try std.testing.expect(slot.retry.promote(slot.retry.deadline.?));
    }
    slot.queued = false;
    Client.ownerReply(slot, &connection, error.Timeout);
    try std.testing.expect(slot.client == null);
    try std.testing.expect(client.reconcile_needed);
    try std.testing.expectEqual(@as(usize, 1), client.scan_after_len);
    try std.testing.expectEqual(@as(u8, 'z'), client.scan_after[0]);
    try std.testing.expect(client.enumeration_retry.deadline != null);
    try std.testing.expect(client.registry.find(player) != null);
    try std.testing.expect(!client.failed);
}

test "owner submission retry budget cannot monopolize the pool" {
    const allocator = std.testing.allocator;
    var connection: dbus.Connection = .{ .allocator = allocator, .fd = -1 };
    var client: Client = .{ .allocator = allocator, .connection = &connection, .matches_ready = required_matches };
    var name_buf: [255]u8 = undefined;
    for (0..registry_mod.max_players) |i| {
        const name = try std.fmt.bufPrint(&name_buf, player_prefix ++ "stalled_{d}", .{i});
        try client.queueOwner(name);
    }
    try std.testing.expectError(error.TooManyPlayers, client.queueOwner(player_prefix ++ "newcomer"));
    for (&client.pending_owners) |*slot| {
        slot.retries = max_owner_retries;
        try std.testing.expect(!client.deferOwner(slot, 0));
    }
    try std.testing.expect(client.reconcile_needed);
    try std.testing.expect(client.enumeration_retry.deadline != null);
    try client.queueOwner(player_prefix ++ "newcomer");
    try std.testing.expect(client.pending_owners[0].client != null);
    try std.testing.expect(!client.failed);
}

test "owner submission allocation failure retains demand without losing current players" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var connection: dbus.Connection = .{ .allocator = failing.allocator(), .fd = -1, .unique_name = ":1.42" };
    var client: Client = .{ .allocator = failing.allocator(), .connection = &connection, .matches_ready = required_matches };
    const token = (try client.registry.observe(player_prefix ++ "existing", ":1.7")).?;
    try client.queueOwner(player_prefix ++ "unresolved");
    client.pump();
    try std.testing.expect(client.pending_owners[0].queued);
    try std.testing.expect(client.pending_owners[0].retry.deadline != null);
    try std.testing.expectEqual(@as(usize, 0), connection.pending.items.len);
    try std.testing.expect(client.registry.find(token) != null);
    try std.testing.expect(!client.failed);
}

test "Seeked updates aliases and fences an older snapshot even for equal position" {
    const allocator = std.testing.allocator;
    var connection: dbus.Connection = .{ .allocator = allocator, .fd = -1 };
    var client: Client = .{ .allocator = allocator, .connection = &connection };
    const a = (try client.registry.observe(player_prefix ++ "seek_a", ":1.7")).?;
    const b = (try client.registry.observe(player_prefix ++ "seek_b", ":1.7")).?;
    const other = (try client.registry.observe(player_prefix ++ "seek_other", ":1.8")).?;
    var body: wire.Writer = .{ .allocator = allocator };
    defer body.deinit();
    try body.int(i64, 42);
    var signal = try wire.encode(allocator, .signal, 0, 1, .{
        .path = "/org/mpris/MediaPlayer2",
        .interface = "org.mpris.MediaPlayer2.Player",
        .member = "Seeked",
        .sender = ":1.7",
        .signature = "x",
    }, &body);
    defer signal.deinit();
    const message = try wire.decode(signal.bytes.items);
    try Client.seeked(&client, &connection, message);
    try std.testing.expectEqual(@as(?i64, 42), client.registry.find(a).?.snapshot.position_us);
    try std.testing.expectEqual(@as(?i64, 42), client.registry.find(b).?.snapshot.position_us);
    try std.testing.expect(client.registry.find(other).?.snapshot.position_us == null);
    const revision = client.registry.find(a).?.revision;
    client.pending_snapshots[0] = .{ .client = &client, .token = a, .revision = revision };
    try Client.seeked(&client, &connection, message);
    try std.testing.expect(!client.registry.updateSnapshot(a, revision, .{ .token = a }, .{}));
}


/// Owns only the authentication phase. Completion transfers a Client whose
/// Hello is pending; callers must check ready() before submitting commands.
/// Cancellation is silent. Keep this object at a stable address until done.
pub const Startup = struct {
    opener: dbus.Opener = .{},
    allocator: std.mem.Allocator = undefined,
    context: ?*anyopaque = null,
    on_change: ?*const fn (?*anyopaque, *const registry_mod.Registry) void = null,
    callback: ?Completion = null,

    pub const Completion = *const fn (?*anyopaque, anyerror!*Client) void;

    pub fn start(self: *Startup, allocator: std.mem.Allocator, loop: *wl.EventLoop, environ: std.process.Environ, context: ?*anyopaque, on_change: ?*const fn (?*anyopaque, *const registry_mod.Registry) void, callback: Completion) !void {
        return self.startAddress(allocator, loop, environ.getPosix("DBUS_SESSION_BUS_ADDRESS") orelse return error.NoSessionBus, context, on_change, callback);
    }

    pub fn startAddress(self: *Startup, allocator: std.mem.Allocator, loop: *wl.EventLoop, addresses: []const u8, context: ?*anyopaque, on_change: ?*const fn (?*anyopaque, *const registry_mod.Registry) void, callback: Completion) !void {
        if (self.callback != null) return error.AlreadyStarted;
        self.* = .{ .allocator = allocator, .context = context, .on_change = on_change, .callback = callback };
        errdefer self.cancel();
        try self.opener.start(allocator, loop, addresses, false, self, opened);
    }

    pub fn cancel(self: *Startup) void {
        self.opener.cancel();
        self.callback = null;
        self.context = null;
        self.on_change = null;
    }

    fn opened(context: ?*anyopaque, result: anyerror!*dbus.Connection) void {
        const self: *Startup = @ptrCast(@alignCast(context.?));
        const callback = self.callback.?;
        const owner = self.context;
        const change = self.on_change;
        const allocator = self.allocator;
        self.cancel();
        const client: anyerror!*Client = if (result) |connection| Client.adopt(allocator, connection, owner, change) else |err| err;
        callback(owner, client);
    }
};

test "enumeration timeout retains initial and reconciliation demand" {
    var connection: dbus.Connection = .{ .allocator = std.testing.allocator, .fd = -1 };
    for ([_]bool{ true, false }) |initial| {
        var client: Client = .{ .allocator = std.testing.allocator, .connection = &connection, .listing = true, .listing_initial = initial };
        client.scan_after[0] = 'a';
        client.scan_after_len = 1;
        Client.namesReply(&client, &connection, error.Timeout);
        try std.testing.expect(!client.listing);
        try std.testing.expect(!client.failed);
        try std.testing.expectEqual(initial, client.initial_list_needed);
        try std.testing.expectEqual(!initial, client.reconcile_needed);
        try std.testing.expectEqual(@as(usize, 1), client.scan_after_len);
        try std.testing.expect(client.enumeration_retry.deadline != null);
    }
}

test "refresh recovery coalesces demand and expires with owner epoch" {
    var connection: dbus.Connection = .{ .allocator = std.testing.allocator, .fd = -1 };
    var client: Client = .{ .allocator = std.testing.allocator, .connection = &connection };
    const name = player_prefix ++ "recovery";
    const token = (try client.registry.observe(name, ":1.7")).?;
    const slot = &client.pending_snapshots[0];
    slot.* = .{ .client = &client, .token = token };
    Client.snapshotReply(slot, &connection, error.Timeout);
    slot.* = .{ .client = &client, .token = token, .identity = true };
    Client.identityReply(slot, &connection, error.OutOfMemory);
    const entry = client.registry.find(token).?;
    const deadline = entry.snapshot_retry.deadline.?;
    try std.testing.expect(entry.identity_retry.deadline != null);
    try client.requestSnapshot(token);
    try std.testing.expectEqual(@as(?i64, deadline), entry.snapshot_retry.deadline);
    try std.testing.expectEqual(@as(u64, 0), client.deferred_snapshots[0]);
    const replacement = (try client.registry.observe(name, ":1.8")).?;
    try std.testing.expect(client.registry.find(token) == null);
    const fresh = client.registry.find(replacement).?;
    try std.testing.expect(fresh.snapshot_retry.deadline == null);
    try std.testing.expect(fresh.identity_retry.deadline == null);
}

test "refresh protocol failures do not schedule automatic recovery" {
    var connection: dbus.Connection = .{ .allocator = std.testing.allocator, .fd = -1 };
    var client: Client = .{ .allocator = std.testing.allocator, .connection = &connection };
    const token = (try client.registry.observe(player_prefix ++ "invalid", ":1.7")).?;
    const slot = &client.pending_snapshots[0];
    slot.* = .{ .client = &client, .token = token };
    Client.snapshotReply(slot, &connection, error.InvalidReply);
    slot.* = .{ .client = &client, .token = token, .identity = true };
    Client.identityReply(slot, &connection, error.InvalidReply);
    const entry = client.registry.find(token).?;
    try std.testing.expect(entry.snapshot_retry.deadline == null);
    try std.testing.expect(entry.identity_retry.deadline == null);
}

test "simultaneous discovery allocation failures retain all four work classes" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var connection: dbus.Connection = .{ .allocator = failing.allocator(), .fd = -1, .unique_name = ":1.42" };
    var client: Client = .{ .allocator = failing.allocator(), .connection = &connection, .matches_ready = required_matches };
    const token = (try client.registry.observe(player_prefix ++ "existing", ":1.7")).?;
    client.registry.find(token).?.identity_needed = true;
    client.initial_list_needed = true;
    try client.queueOwner(player_prefix ++ "pending");
    try client.requestSnapshot(token);
    client.pump();
    const entry = client.registry.find(token).?;
    try std.testing.expect(!client.failed);
    try std.testing.expect(client.initial_list_needed);
    try std.testing.expect(client.enumeration_retry.deadline != null);
    try std.testing.expect(client.pending_owners[0].retry.deadline != null);
    try std.testing.expect(entry.snapshot_retry.deadline != null);
    try std.testing.expect(entry.identity_retry.deadline != null);
    try std.testing.expectEqual(@as(usize, 0), connection.pending.items.len);
    client.promoteRecovery(std.math.maxInt(i64));
    try std.testing.expect(client.enumeration_retry.deadline == null);
    try std.testing.expect(client.pending_owners[0].retry.deadline == null);
    try std.testing.expectEqual(token, client.deferred_snapshots[0]);
    try std.testing.expect(entry.identity_needed);
}

test "valid recovered identity and snapshot reset independent backoff" {
    const allocator = std.testing.allocator;
    var connection: dbus.Connection = .{ .allocator = allocator, .fd = -1 };
    var client: Client = .{ .allocator = allocator, .connection = &connection };
    const token = (try client.registry.observe(player_prefix ++ "recovered", ":1.7")).?;
    const entry = client.registry.find(token).?;
    entry.identity_retry.deferUntil(0);
    entry.snapshot_retry.deferUntil(0);
    client.promoteRecovery(250);
    var body: wire.Writer = .{ .allocator = allocator };
    defer body.deinit();
    const props = try body.beginArray(8);
    try body.endArray(props);
    var reply = try wire.encode(allocator, .method_return, 0, 1, .{
        .reply_serial = 1, .sender = ":1.7", .signature = "a{sv}",
    }, &body);
    defer reply.deinit();
    const message = try wire.decode(reply.bytes.items);
    const slot = &client.pending_snapshots[0];
    slot.* = .{ .client = &client, .token = token, .identity = true };
    Client.identityReply(slot, &connection, message);
    try std.testing.expectEqual(recovery.initial_ms, entry.identity_retry.delay_ms);
    try std.testing.expectEqual(@as(u64, 1), entry.identity_revision);
    try std.testing.expect(entry.snapshot_retry.delay_ms > recovery.initial_ms);
    slot.* = .{ .client = &client, .token = token };
    Client.snapshotReply(slot, &connection, message);
    try std.testing.expectEqual(recovery.initial_ms, entry.snapshot_retry.delay_ms);
    try std.testing.expectEqual(@as(u64, 1), entry.revision);
}

test "new identity demand survives failed older request and invalid reply does not reset backoff" {
    const allocator = std.testing.allocator;
    var connection: dbus.Connection = .{ .allocator = allocator, .fd = -1 };
    var client: Client = .{ .allocator = allocator, .connection = &connection };
    const token = (try client.registry.observe(player_prefix ++ "pending_identity", ":1.7")).?;
    const entry = client.registry.find(token).?;
    const slot = &client.pending_snapshots[0];

    entry.identity_retry.deferUntil(100);
    const elevated_delay = entry.identity_retry.delay_ms;
    // The older GetAll predates a new invalidation.
    slot.* = .{ .client = &client, .token = token, .revision = 0, .identity = true };
    entry.identity_revision += 1;
    entry.identity_needed = true;
    Client.identityReply(slot, &connection, error.Timeout);
    try std.testing.expect(entry.identity_needed);
    try std.testing.expectEqual(elevated_delay, entry.identity_retry.delay_ms);
    try std.testing.expect(entry.identity_retry.deadline != null);

    // A successful D-Bus frame from an unrelated owner is not recovery.
    entry.identity_retry.deadline = null;
    var body: wire.Writer = .{ .allocator = allocator };
    defer body.deinit();
    const properties = try body.beginArray(8);
    try body.endArray(properties);
    var reply = try wire.encode(allocator, .method_return, 0, 1, .{
        .sender = ":1.8", .reply_serial = 1, .signature = "a{sv}",
    }, &body);
    defer reply.deinit();
    slot.* = .{ .client = &client, .token = token, .revision = 1, .identity = true };
    Client.identityReply(slot, &connection, try wire.decode(reply.bytes.items));
    try std.testing.expectEqual(elevated_delay, entry.identity_retry.delay_ms);
    try std.testing.expect(entry.identity_needed);
}

test "identity submission failure keeps demand pending during retry backoff" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var connection: dbus.Connection = .{ .allocator = failing.allocator(), .fd = -1, .unique_name = ":1.42" };
    var client: Client = .{ .allocator = failing.allocator(), .connection = &connection, .matches_ready = required_matches };
    const token = (try client.registry.observe(player_prefix ++ "submission", ":1.7")).?;
    const entry = client.registry.find(token).?;
    entry.identity_needed = true;
    client.pump();
    try std.testing.expect(entry.identity_needed);
    try std.testing.expect(entry.identity_retry.deadline != null);
    try std.testing.expectEqual(@as(usize, 0), connection.pending.items.len);
}

test "permanent identity submission failure clears runnable demand" {
    var connection: dbus.Connection = .{ .allocator = std.testing.allocator, .fd = -1 };
    var client: Client = .{ .allocator = std.testing.allocator, .connection = &connection, .matches_ready = required_matches };
    const token = (try client.registry.observe(player_prefix ++ "permanent_submission", ":1.7")).?;
    const entry = client.registry.find(token).?;
    entry.identity_needed = true;
    client.pump();
    try std.testing.expect(!entry.identity_needed);
    try std.testing.expect(entry.identity_retry.deadline == null);
    try std.testing.expectEqual(@as(usize, 0), connection.pending.items.len);
}

test "invalid snapshot reply cannot reset elevated recovery backoff" {
    const allocator = std.testing.allocator;
    var connection: dbus.Connection = .{ .allocator = allocator, .fd = -1 };
    var client: Client = .{ .allocator = allocator, .connection = &connection };
    const token = (try client.registry.observe(player_prefix ++ "pending_snapshot", ":1.7")).?;
    const entry = client.registry.find(token).?;
    entry.snapshot_retry.deferUntil(100);
    const elevated_delay = entry.snapshot_retry.delay_ms;
    entry.snapshot_retry.deadline = null;
    var body: wire.Writer = .{ .allocator = allocator };
    defer body.deinit();
    const properties = try body.beginArray(8);
    try body.endArray(properties);
    var reply = try wire.encode(allocator, .method_return, 0, 1, .{
        .sender = ":1.8", .reply_serial = 1, .signature = "a{sv}",
    }, &body);
    defer reply.deinit();
    const slot = &client.pending_snapshots[0];
    slot.* = .{ .client = &client, .token = token, .revision = 0 };
    Client.snapshotReply(slot, &connection, try wire.decode(reply.bytes.items));
    try std.testing.expectEqual(elevated_delay, entry.snapshot_retry.delay_ms);
    try std.testing.expectEqual(@as(u64, 0), entry.revision);
}
