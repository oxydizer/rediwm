//! A window's consumption of Live Search validation observations, through
//! prepared publication and recovery intents (MOD-0041; contract in
//! `search_publication.zig`).
//!
//! `prepare` reads the projection and decides, without changing anything,
//! the commit, its dependency union and the recovery intents. Intents are
//! reserved before the lease. Under a granted registered publication lease
//! the window revalidates and runs `commit`, which only rewrites or releases
//! projection rows and arms the reserved intents. The obligations bound to the
//! attempt resolve only after that commit; every other outcome returns them to
//! `reserved`. Intents run after release, in order, outside any lease.
const std = @import("std");
const c = @import("c_gfx");
const App = @import("app.zig").App;
const app_search = @import("app_search.zig");
const search_validation = @import("search_validation.zig");
const publication = @import("search_publication.zig");
const coverage = @import("mutation_coverage.zig");

const Observation = search_validation.Observation;

/// Projection changes allowed inside the lease: row rewrites and releases.
/// None allocates, performs I/O, calls back or restarts traversal.
const Commit = union(enum) {
    none,
    prune_removal: struct { path: []const u8, recursive: bool },
    prune_descendants: []const u8,
    /// A replaced parent directory: drop its descendants and rebind its row.
    rebind_directory: struct { path: []const u8, observed: search_validation.Identity },
    update_metadata: struct { path: []const u8, observation: Observation },
    replace_entry: struct { path: []const u8, observation: Observation, prune_descendants: bool },
};

const Plan = struct {
    /// Root replacement and unavailability retire the whole projection instead
    /// of publishing observed state, so they need no grant.
    gated: bool = true,
    commit: Commit = .none,
    deps: [2]coverage.Dependency = undefined,
    dep_count: usize = 0,
    intents: [publication.max_per_publication]publication.Spec = undefined,
    intent_count: usize = 0,
    /// Row whose identity-bound UI state (selection, focus) is dropped once
    /// the commit is published.
    clear_identity: ?[]const u8 = null,

    fn depend(self: *Plan, path: []const u8, kind: coverage.Kind) void {
        self.deps[self.dep_count] = .{ .path = path, .kind = kind };
        self.dep_count += 1;
    }

    fn intend(self: *Plan, spec: publication.Spec) void {
        self.intents[self.intent_count] = spec;
        self.intent_count += 1;
    }
};

const Prepared = union(enum) {
    /// `failed` also marks the search incomplete.
    rejected: struct { failed: bool = false },
    plan: Plan,
};

/// Consumes one delivered validation observation; ownership ends here.
pub fn acceptValidationResult(self: *App, result: search_validation.Result) void {
    var owned = result;
    defer owned.deinit();

    const plan = switch (prepare(self, &owned)) {
        .rejected => |rejection| return reject(self, owned.attempt_id, rejection.failed),
        .plan => |plan| plan,
    };
    const fence: publication.Fence = .{
        .session_id = owned.lease.id,
        .generation = owned.lease.generation,
        .mutation_revision = owned.mutation_revision,
    };
    // Reserve recovery before any lease. Capacity or allocation refusal
    // rejects the observation; its obligation stays owned for a retry.
    const reservation = self.recovery_intents.reserve(self.allocator, fence, plan.intents[0..plan.intent_count]) catch
        return reject(self, owned.attempt_id, false);

    if (plan.gated) {
        if (!publish(self, &owned, &plan, reservation)) {
            self.recovery_intents.cancel(self.allocator, reservation);
            return reject(self, owned.attempt_id, false);
        }
    } else {
        self.recovery_intents.arm(reservation);
    }

    if (plan.clear_identity) |path| app_search.clearProjectedIdentity(self, path);
    _ = self.validation_obligations.resolveAttemptId(self.allocator, owned.attempt_id);
    runRecoveryIntents(self, publication.max_per_publication);
}

fn reject(self: *App, attempt_id: u64, failed: bool) void {
    if (failed) self.recursive_search_failed = true;
    _ = self.validation_obligations.retryAttemptId(attempt_id);
}

/// Takes the registered publication lease, revalidates and commits. Exactly
/// one release follows every grant. A window without a mutation hub (only
/// test fixtures) commits directly.
fn publish(self: *App, owned: *const search_validation.Result, plan: *const Plan, reservation: publication.Reservation) bool {
    const gate = self.publication_gate orelse {
        commit(self, plan.commit);
        self.recovery_intents.arm(reservation);
        return true;
    };
    if (gate.begin(owned.mutation_revision, plan.deps[0..plan.dep_count]) != .granted) return false;
    defer gate.end();
    if (!stillCurrent(self, owned)) return false;
    commit(self, plan.commit);
    self.recovery_intents.arm(reservation);
    return true;
}

fn stillCurrent(self: *const App, owned: *const search_validation.Result) bool {
    return self.recursive_search_active and
        owned.lease.id == self.search_session_id and
        owned.lease.generation == self.recursive_generation and
        owned.mutation_revision == self.mutation_reconcile_revision;
}

/// Decides the publication for an observation. Reads only.
fn prepare(self: *App, owned: *const search_validation.Result) Prepared {
    if (!stillCurrent(self, owned)) return .{ .rejected = .{} };

    // Root and parent replacement scopes affect more than the target row and
    // are reconciled even if that row was pruned after submission.
    switch (owned.outcome) {
        .absent => |evidence| if (evidence.parent == null) return absentParent(self, owned.parent_path),
        .replaced => |replacement| switch (replacement.scope) {
            .root => return rootRetirement(replacement.observed != null),
            .parent => return if (replacement.observed) |observed|
                replacedParent(self, owned.parent_path, observed)
            else
                // ENOTDIR: the old parent no longer resolves as a directory.
                absentParent(self, owned.parent_path),
            .entry => {},
        },
        else => {},
    }

    const indexed = self.recursive_result_index.get(owned.path) orelse
        return prepareTraversedDirectory(self, owned);
    if (indexed.device != owned.expected.device or indexed.inode != owned.expected.inode or
        indexed.ctime_sec != owned.expected.ctime_sec or indexed.ctime_nsec != owned.expected.ctime_nsec or
        indexed.birthtime_sec != owned.expected.birthtime_sec or
        indexed.birthtime_nsec != owned.expected.birthtime_nsec or
        indexed.birthtime_valid != owned.expected.birthtime_valid or
        !indexed.parent_identity_valid or
        indexed.parent_device_id != owned.expected_parent.device or
        indexed.parent_inode_id != owned.expected_parent.inode or
        indexed.parent_ctime_sec != owned.expected_parent.ctime_sec or
        indexed.parent_ctime_nsec != owned.expected_parent.ctime_nsec or
        indexed.parent_birthtime_sec != owned.expected_parent.birthtime_sec or
        indexed.parent_birthtime_nsec != owned.expected_parent.birthtime_nsec or
        indexed.parent_birthtime_valid != owned.expected_parent.birthtime_valid or
        indexed.parent_revision != owned.parent_revision or
        indexed.position >= self.recursive_results.items.len)
        return .{ .rejected = .{} };
    const current = self.recursive_results.items[indexed.position];
    if (!std.mem.eql(u8, current.path, owned.path) or
        (current.is_dir and !current.is_symlink) != owned.expected_is_directory)
        return .{ .rejected = .{} };

    var plan: Plan = .{};
    switch (owned.outcome) {
        .absent => {
            if (owned.expected_is_directory and self.search_engine == null) return .{ .rejected = .{ .failed = true } };
            plan.depend(owned.path, if (owned.expected_is_directory) .subtree else .entry);
            plan.depend(owned.parent_path, .directory);
            if (owned.expected_is_directory) plan.intend(.{ .kind = .invalidate_subtree, .path = owned.path });
            if (self.search_engine != null) plan.intend(.{ .kind = .reopen_directory, .path = owned.parent_path });
            plan.commit = .{ .prune_removal = .{ .path = owned.path, .recursive = owned.expected_is_directory } };
        },
        .present => |observation| {
            plan.depend(owned.path, .entry);
            plan.commit = .{ .update_metadata = .{ .path = owned.path, .observation = observation } };
            if (self.search_engine != null) {
                if (observation.target_changed and owned.expected_is_directory)
                    plan.intend(.{ .kind = .reopen_directory, .path = owned.path });
                if (observation.parent_changed) {
                    plan.depend(owned.parent_path, .directory);
                    plan.intend(.{ .kind = .reopen_directory, .path = owned.parent_path });
                    plan.intend(.{ .kind = .refresh_parent_revision, .path = owned.path, .parent = owned.parent_path });
                }
            }
        },
        .replaced => |replacement| {
            // Root and parent scopes returned above.
            const observation = replacement.observation orelse return .{ .rejected = .{ .failed = true } };
            const old_directory = owned.expected_is_directory;
            const new_directory = observation.mode & c.S_IFMT == c.S_IFDIR;
            if ((old_directory or new_directory) and self.search_engine == null)
                return .{ .rejected = .{ .failed = true } };
            plan.depend(owned.path, .subtree);
            plan.depend(owned.parent_path, .directory);
            if (old_directory and new_directory) {
                plan.intend(.{ .kind = .replace_directory, .path = owned.path, .parent = owned.parent_path });
            } else if (old_directory) {
                plan.intend(.{ .kind = .invalidate_subtree, .path = owned.path });
            } else if (new_directory) {
                plan.intend(.{ .kind = .enqueue_directory, .path = owned.path, .parent = owned.parent_path });
            }
            if (observation.parent_changed and self.search_engine != null) {
                plan.intend(.{ .kind = .reopen_directory, .path = owned.parent_path });
                plan.intend(.{ .kind = .refresh_parent_revision, .path = owned.path, .parent = owned.parent_path });
            }
            plan.commit = .{ .replace_entry = .{
                .path = owned.path,
                .observation = observation,
                .prune_descendants = old_directory,
            } };
            plan.clear_identity = owned.path;
        },
        .inaccessible, .transient_failure => return .{ .rejected = .{ .failed = true } },
        .cancelled, .superseded => return .{ .rejected = .{} },
    }
    return .{ .plan = plan };
}

/// A traversed directory with no result row of its own.
fn prepareTraversedDirectory(self: *App, owned: *const search_validation.Result) Prepared {
    if (!owned.expected_is_directory) return .{ .rejected = .{} };
    if (self.search_engine == null) return .{ .rejected = .{ .failed = true } };
    var plan: Plan = .{};
    switch (owned.outcome) {
        .absent => {
            plan.depend(owned.path, .subtree);
            plan.depend(owned.parent_path, .directory);
            plan.intend(.{ .kind = .invalidate_subtree, .path = owned.path });
            plan.intend(.{ .kind = .reopen_directory, .path = owned.parent_path });
            plan.commit = .{ .prune_removal = .{ .path = owned.path, .recursive = true } };
        },
        .present => |observation| {
            plan.depend(owned.path, .directory);
            if (observation.target_changed) plan.intend(.{ .kind = .reopen_directory, .path = owned.path });
            if (observation.parent_changed) {
                plan.depend(owned.parent_path, .directory);
                plan.intend(.{ .kind = .reopen_directory, .path = owned.parent_path });
            }
        },
        .replaced => |replacement| {
            const observation = replacement.observation orelse return .{ .rejected = .{ .failed = true } };
            plan.depend(owned.path, .subtree);
            plan.depend(owned.parent_path, .directory);
            if (observation.mode & c.S_IFMT == c.S_IFDIR) {
                plan.intend(.{ .kind = .replace_directory, .path = owned.path, .parent = owned.parent_path });
            } else {
                plan.intend(.{ .kind = .invalidate_subtree, .path = owned.path });
            }
            if (observation.parent_changed) plan.intend(.{ .kind = .reopen_directory, .path = owned.parent_path });
            plan.commit = .{ .prune_descendants = owned.path };
        },
        .inaccessible, .transient_failure => return .{ .rejected = .{ .failed = true } },
        .cancelled, .superseded => return .{ .rejected = .{} },
    }
    return .{ .plan = plan };
}

fn rootRetirement(observed: bool) Prepared {
    var plan: Plan = .{ .gated = false };
    plan.intend(.{ .kind = if (observed) .restart_root else .root_unavailable });
    return .{ .plan = plan };
}

/// The validated target's parent directory itself is absent: retire its
/// subtree and recover from the grandparent.
fn absentParent(self: *App, parent_path: []const u8) Prepared {
    if (self.search_engine == null) return .{ .rejected = .{ .failed = true } };
    const grandparent = std.fs.path.dirname(parent_path) orelse return .{ .rejected = .{ .failed = true } };
    var plan: Plan = .{};
    plan.depend(parent_path, .subtree);
    plan.intend(.{ .kind = .invalidate_subtree, .path = parent_path });
    plan.intend(.{ .kind = .reopen_directory, .path = grandparent });
    plan.commit = .{ .prune_removal = .{ .path = parent_path, .recursive = true } };
    return .{ .plan = plan };
}

/// A parent replacement invalidates only that directory's descendants. The
/// replacement is rescheduled beneath its still-current parent; a matching
/// row for the directory itself is kept but rebound to the new identity.
fn replacedParent(self: *App, parent_path: []const u8, observed: search_validation.Identity) Prepared {
    const root = self.recursive_root orelse return .{ .rejected = .{ .failed = true } };
    if (std.mem.eql(u8, parent_path, root)) return rootRetirement(true);
    if (self.search_engine == null) return .{ .rejected = .{ .failed = true } };
    const grandparent = std.fs.path.dirname(parent_path) orelse return .{ .rejected = .{ .failed = true } };
    var plan: Plan = .{};
    plan.depend(parent_path, .subtree);
    plan.intend(.{ .kind = .replace_directory, .path = parent_path, .parent = grandparent });
    plan.commit = .{ .rebind_directory = .{ .path = parent_path, .observed = observed } };
    if (self.recursive_result_index.contains(parent_path)) plan.clear_identity = parent_path;
    return .{ .plan = plan };
}

/// Runs inside the publication lease: bounded, infallible, allocation-free.
/// Pruning releases rows; nothing is acquired.
fn commit(self: *App, change: Commit) void {
    switch (change) {
        .none => {},
        .prune_removal => |removal| _ = app_search.pruneConfirmedRemoval(self, removal.path, removal.recursive),
        .prune_descendants => |path| _ = app_search.pruneDescendants(self, path),
        .rebind_directory => |rebind| {
            _ = app_search.pruneDescendants(self, rebind.path);
            if (self.recursive_result_index.getPtr(rebind.path)) |entry| {
                if (entry.position >= self.recursive_results.items.len) {
                    self.recursive_search_failed = true;
                    return;
                }
                const item = &self.recursive_results.items[entry.position];
                const observed = rebind.observed;
                item.device_id = observed.device;
                item.inode_id = observed.inode;
                item.ctime_sec = observed.ctime_sec;
                item.ctime_nsec = observed.ctime_nsec;
                item.birthtime_sec = observed.birthtime_sec;
                item.birthtime_nsec = observed.birthtime_nsec;
                item.birthtime_valid = observed.birthtime_valid;
                item.is_dir = true;
                item.is_symlink = false;
                item.is_broken = false;
                entry.device = observed.device;
                entry.inode = observed.inode;
                entry.ctime_sec = observed.ctime_sec;
                entry.ctime_nsec = observed.ctime_nsec;
                entry.birthtime_sec = observed.birthtime_sec;
                entry.birthtime_nsec = observed.birthtime_nsec;
                entry.birthtime_valid = observed.birthtime_valid;
            }
            self.recursive_search_dirty = true;
        },
        .update_metadata => |update| {
            const entry = self.recursive_result_index.getPtr(update.path) orelse {
                self.recursive_search_failed = true;
                return;
            };
            if (entry.position >= self.recursive_results.items.len) {
                self.recursive_search_failed = true;
                return;
            }
            const observation = update.observation;
            const item = &self.recursive_results.items[entry.position];
            item.bytes = @intCast(@min(observation.size, @as(u64, @intCast(std.math.maxInt(i64)))));
            item.mtime = observation.mtime_sec;
            item.mode = @intCast(observation.mode);
            item.ctime_sec = observation.identity.ctime_sec;
            item.ctime_nsec = observation.identity.ctime_nsec;
            item.birthtime_sec = observation.identity.birthtime_sec;
            item.birthtime_nsec = observation.identity.birthtime_nsec;
            item.birthtime_valid = observation.identity.birthtime_valid;
            entry.ctime_sec = observation.identity.ctime_sec;
            entry.ctime_nsec = observation.identity.ctime_nsec;
            entry.birthtime_sec = observation.identity.birthtime_sec;
            entry.birthtime_nsec = observation.identity.birthtime_nsec;
            entry.birthtime_valid = observation.identity.birthtime_valid;
            entry.parent_ctime_sec = observation.parent.ctime_sec;
            entry.parent_ctime_nsec = observation.parent.ctime_nsec;
            entry.parent_birthtime_sec = observation.parent.birthtime_sec;
            entry.parent_birthtime_nsec = observation.parent.birthtime_nsec;
            entry.parent_birthtime_valid = observation.parent.birthtime_valid;
            self.recursive_search_dirty = true;
        },
        .replace_entry => |replacement| {
            if (replacement.prune_descendants) _ = app_search.pruneDescendants(self, replacement.path);
            const entry = self.recursive_result_index.getPtr(replacement.path) orelse {
                self.recursive_search_failed = true;
                return;
            };
            if (entry.position >= self.recursive_results.items.len) {
                self.recursive_search_failed = true;
                return;
            }
            const observation = replacement.observation;
            const mode_type = observation.mode & c.S_IFMT;
            const item = &self.recursive_results.items[entry.position];
            item.device_id = observation.identity.device;
            item.inode_id = observation.identity.inode;
            item.ctime_sec = observation.identity.ctime_sec;
            item.ctime_nsec = observation.identity.ctime_nsec;
            item.birthtime_sec = observation.identity.birthtime_sec;
            item.birthtime_nsec = observation.identity.birthtime_nsec;
            item.birthtime_valid = observation.identity.birthtime_valid;
            item.bytes = @intCast(@min(observation.size, @as(u64, @intCast(std.math.maxInt(i64)))));
            item.mtime = observation.mtime_sec;
            item.mode = @intCast(observation.mode);
            item.is_dir = mode_type == c.S_IFDIR;
            item.is_symlink = mode_type == c.S_IFLNK;
            item.is_broken = false;
            entry.device = observation.identity.device;
            entry.inode = observation.identity.inode;
            entry.ctime_sec = observation.identity.ctime_sec;
            entry.ctime_nsec = observation.identity.ctime_nsec;
            entry.birthtime_sec = observation.identity.birthtime_sec;
            entry.birthtime_nsec = observation.identity.birthtime_nsec;
            entry.birthtime_valid = observation.identity.birthtime_valid;
            entry.parent_device_id = observation.parent.device;
            entry.parent_inode_id = observation.parent.inode;
            entry.parent_ctime_sec = observation.parent.ctime_sec;
            entry.parent_ctime_nsec = observation.parent.ctime_nsec;
            entry.parent_birthtime_sec = observation.parent.birthtime_sec;
            entry.parent_birthtime_nsec = observation.parent.birthtime_nsec;
            entry.parent_birthtime_valid = observation.parent.birthtime_valid;
            self.recursive_search_dirty = true;
        },
    }
}

/// Runs armed recovery intents of this window's session in reservation order,
/// outside any lease, at most `budget` per call. Intents of an older
/// generation retire unexecuted. A failed intent stays at the head and is
/// retried on a later call; once its attempts are spent it retires and the
/// search is reported incomplete.
pub fn runRecoveryIntents(self: *App, budget: usize) void {
    const intents = &self.recovery_intents;
    var used: usize = 0;
    while (used < budget) : (used += 1) {
        const index = intents.next(self.search_session_id) orelse return;
        const intent = intents.get(index);
        if (!self.recursive_search_active or intent.generation != self.recursive_generation) {
            intents.complete(self.allocator, index);
            continue;
        }
        switch (intent.kind) {
            // Both replace the generation and retire every remaining intent.
            .restart_root => {
                intents.complete(self.allocator, index);
                return app_search.restartRecursiveRoot(self);
            },
            .root_unavailable => {
                intents.complete(self.allocator, index);
                return app_search.markRecursiveRootUnavailable(self);
            },
            else => {},
        }
        if (execute(self, intent.*)) {
            intents.complete(self.allocator, index);
        } else {
            if (intents.fail(self.allocator, index)) self.recursive_search_failed = true;
            return;
        }
    }
}

fn execute(self: *App, intent: publication.Intent) bool {
    const engine = self.search_engine orelse return false;
    const session_id = self.search_session_id;
    switch (intent.kind) {
        .reopen_directory => _ = engine.reopenDirectory(session_id, intent.path) catch return false,
        .invalidate_subtree => _ = engine.invalidateSubtree(session_id, intent.path) catch return false,
        .replace_directory => engine.replaceDirectoryUnderParent(session_id, intent.path, intent.parent) catch return false,
        .enqueue_directory => engine.enqueueDirectoryUnderParent(session_id, intent.path, intent.parent) catch return false,
        .refresh_parent_revision => app_search.refreshResultParentRevision(self, engine, intent.path, intent.parent),
        .restart_root, .root_unavailable => unreachable,
    }
    return true;
}

const Delivery = @import("mutation_search_delivery.zig").Delivery;
const Engine = @import("search_engine.zig").Engine;
const monotonicNs = @import("platform").clock.monotonicNs;

/// A real engine, mutation consumer and window over a temporary tree with one
/// traversed directory, `dir`, that the test removes.
const Fixture = struct {
    temp: std.testing.TmpDir,
    root: []u8,
    directory: [:0]u8,
    engine: Engine,
    delivery: Delivery,
    app: App,

    fn init(self: *Fixture) !void {
        const allocator = std.testing.allocator;
        self.temp = std.testing.tmpDir(.{});
        errdefer self.temp.cleanup();
        const real = try self.temp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
        defer allocator.free(real);
        self.root = try allocator.dupe(u8, real);
        errdefer allocator.free(self.root);
        self.directory = try std.fmt.allocPrintSentinel(allocator, "{s}/dir", .{self.root}, 0);
        errdefer allocator.free(self.directory);
        if (c.mkdir(self.directory, 0o700) != 0) return error.DirectoryCreateFailed;
        self.engine = try Engine.init(allocator);
        errdefer self.engine.deinit();
        try self.delivery.init();
        errdefer self.delivery.deinit();
        const session_id = try self.engine.createSession();
        const generation = try self.engine.start(session_id, self.root);
        const started = monotonicNs();
        while (!self.engine.sessionIsIdle(session_id)) {
            _ = self.engine.drainResults(16, null, discardTraversal);
            try self.engine.pump();
            try pause(started);
        }
        self.app = .{
            .allocator = allocator,
            .io = undefined,
            .environ = undefined,
            .theme_cfg = undefined,
            .worker = undefined,
            .history = .{ .allocator = allocator, .current = self.root },
            .home_dir = "/",
            .items_arena = std.heap.ArenaAllocator.init(allocator),
            .search_engine = &self.engine,
            .publication_gate = self.delivery.gate(),
            .search_session_id = session_id,
            .recursive_generation = generation,
            .recursive_search_active = true,
            .recursive_root = self.root,
            .mutation_reconcile_revision = self.delivery.revision,
            .mutation_reconcile_generation = generation,
        };
    }

    fn deinit(self: *Fixture) void {
        const allocator = std.testing.allocator;
        // Deliver what is left so the engine owns nothing at shutdown.
        const started = monotonicNs();
        while (self.engine.hasRetainedValidationObservations() or !self.engine.sessionIsIdle(self.app.search_session_id)) {
            _ = self.engine.drainValidationResults(16, @ptrCast(&self.app), deliver);
            _ = self.engine.drainResults(16, null, discardTraversal);
            self.engine.pump() catch {};
            pause(started) catch break;
        }
        self.app.validation_obligations.deinit(allocator);
        self.app.recovery_intents.deinit(allocator);
        self.app.items_arena.deinit();
        self.app.items.deinit(allocator);
        app_search.clearResults(&self.app);
        self.app.recursive_results.deinit(allocator);
        self.app.search.text.deinit(allocator);
        self.delivery.deinit();
        self.engine.deinit();
        allocator.free(self.directory);
        allocator.free(self.root);
        self.temp.cleanup();
    }

    /// Delivers observations until the obligation store holds `remaining`.
    fn deliverUntil(self: *Fixture, remaining: usize, reconcile: bool) !void {
        const started = monotonicNs();
        while (self.app.validation_obligations.count != remaining) {
            if (reconcile) _ = app_search.reconcileMutations(&self.app, self.delivery.revision);
            _ = self.engine.drainValidationResults(16, @ptrCast(&self.app), deliver);
            if (self.app.validation_obligations.count == remaining) break;
            try pause(started);
        }
    }

    /// Delivers until no observation, worker attempt or traversal scheduled
    /// by a recovery intent is outstanding.
    fn deliverAll(self: *Fixture) !void {
        const started = monotonicNs();
        while (self.engine.hasRetainedValidationObservations() or !self.engine.sessionIsIdle(self.app.search_session_id)) {
            _ = self.engine.drainValidationResults(16, @ptrCast(&self.app), deliver);
            _ = self.engine.drainResults(16, null, discardTraversal);
            try self.engine.pump();
            try pause(started);
        }
    }
};

fn pause(started: u64) !void {
    if (monotonicNs() - started > 10 * std.time.ns_per_s) return error.TestTimedOut;
    var delay: c.struct_timespec = .{ .tv_sec = 0, .tv_nsec = 1_000_000 };
    _ = c.nanosleep(&delay, null);
}

fn discardTraversal(_: ?*anyopaque, result: @import("search_worker.zig").Result) void {
    var owned = result;
    owned.deinit();
}

fn deliver(raw: ?*anyopaque, result: search_validation.Result) void {
    acceptValidationResult(@ptrCast(@alignCast(raw.?)), result);
}

test "a mutation after the observation rejects publication, releases the lease and keeps the obligation" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const app = &fixture.app;

    try app_search.validateRecursivePath(app, fixture.directory);
    const first_attempt = app.validation_obligations.entries[0].?.attempt_id;
    if (c.rmdir(fixture.directory) != 0) return error.DirectoryRemoveFailed;
    // A producer's mutation lifetime ends after admission; the window has not
    // reconciled it yet, so its local revision still matches the observation.
    const token = try fixture.delivery.hub.tryBeginCoverage(&.{});
    try fixture.delivery.hub.end(token);
    try fixture.delivery.dispatch();
    try fixture.deliverAll();

    // Rejected: retained, unbound, nothing reserved or armed.
    const retained = app.validation_obligations.entries[0].?;
    try std.testing.expectEqual(@as(usize, 1), app.validation_obligations.count);
    try std.testing.expectEqual(@import("search_validation_obligations.zig").State.reserved, retained.state);
    try std.testing.expectEqual(@as(u64, 0), retained.attempt_id);
    try std.testing.expectEqual(@as(usize, 0), app.recovery_intents.count);
    // The lease was released: a producer can begin at once.
    const next = try fixture.delivery.hub.tryBeginCoverage(&.{});
    try fixture.delivery.hub.end(next);
    try fixture.delivery.dispatch();

    // Reconciliation re-observes at the delivered revision; that observation
    // is granted, resolves the obligation and runs its recovery intents.
    try fixture.deliverUntil(0, true);
    try fixture.deliverAll();
    try std.testing.expect(app.mutation_reconcile_revision > retained.key.mutation_revision);
    try std.testing.expectEqual(@as(usize, 0), app.recovery_intents.count);
    try std.testing.expect(!app.recursive_search_failed);
    _ = first_attempt;
}

test "recovery intent capacity refusal rejects before any lease and keeps the obligation" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const app = &fixture.app;
    const allocator = std.testing.allocator;

    // Another session's armed intents leave no room for this publication.
    const other: publication.Fence = .{ .session_id = std.math.maxInt(u64), .generation = 1, .mutation_revision = 0 };
    const filler = [_]publication.Spec{.{ .kind = .reopen_directory, .path = "/" }};
    for (0..publication.IntentStore.capacity - 1) |_|
        app.recovery_intents.arm(try app.recovery_intents.reserve(allocator, other, &filler));

    try app_search.validateRecursivePath(app, fixture.directory);
    if (c.rmdir(fixture.directory) != 0) return error.DirectoryRemoveFailed;
    try fixture.deliverAll();
    try std.testing.expectEqual(@as(usize, 1), app.validation_obligations.count);
    try std.testing.expectEqual(@as(u64, 0), app.validation_obligations.entries[0].?.attempt_id);
    try std.testing.expectEqual(publication.IntentStore.capacity - 1, app.recovery_intents.count);

    app.recovery_intents.retireBefore(allocator, other.session_id, std.math.maxInt(u64));
    try fixture.deliverUntil(0, true);
    try std.testing.expectEqual(@as(usize, 0), app.recovery_intents.count);
}
