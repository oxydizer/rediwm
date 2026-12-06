//! Process-owned Files I/O service boundary.
//!
//! This module contains only bounded message delivery and window identity.
//! It deliberately exposes no Manager, Runtime, executor or ledger pointer.
const std = @import("std");
const c = @import("c.zig").api;
const wake = @import("platform").wake;
const io_job_table = @import("io_job_table.zig");
const commands = @import("io_service_commands.zig");
const staging_admission = @import("io_staging_admission.zig");
const StagingPlan = @import("io_staging_submit.zig").Plan;
const staging_namespace = @import("io_staging_namespace.zig");

pub const JobRecord = io_job_table.Record;
pub const JobState = io_job_table.State;
pub const JobKind = io_job_table.Kind;
pub const FetchResult = io_job_table.FetchResult;

pub const WindowId = u64;
pub const JobId = u64;
pub const ResourceId = u64;

pub const max_windows = 16;
pub const command_capacity_per_window = 8;
pub const control_capacity_per_window = 2;
pub const aggregate_command_capacity = 64;
/// Commands the coordinator handles per loop pass before it reconciles
/// completions and publishes (threading §5, §7). Below the aggregate capacity,
/// so a full set of queues takes several passes, each with its completions.
pub const command_quota = 16;

// Job-table capacities for stage S1 (docs/plans/files-io-threading-and-ownership.md
// §6). Starting values; roadmap phase 7 calibrates them.

/// Jobs from admission until retirement. Never occupied by a consumer.
pub const max_live_jobs = io_job_table.max_live_jobs;
/// Final records of a window's own jobs, reserved at submit.
pub const outcome_slots_per_window = io_job_table.outcome_slots_per_window;
/// Final records of retired jobs for every other window.
pub const tombstone_capacity = io_job_table.tombstone_capacity;
/// Subscribers that are not windows (the shell panel, stage S6).
pub const max_external_consumers = 4;
/// Control commands from every external subscriber waiting at once.
pub const external_control_capacity = 16;
/// Submits from every endpoint client waiting at once (`SubmitJob`).
pub const external_submit_capacity = 8;
/// Job ids from here up to `torrent_job_limit` are downloads
/// (`io_torrent_bridge.zig`), far above anything the Manager hands out.
pub const torrent_job_base: JobId = 1 << 48;
/// Deletions (1 << 62) and failed submits (1 << 63) have ids above the
/// downloads' range: their pause and cancel belong to the coordinator.
pub const torrent_job_limit: JobId = 1 << 56;

pub fn isTorrentJob(id: JobId) bool {
    return id >= torrent_job_base and id < torrent_job_limit;
}

/// Operations understood by the torrent helper. Kept separate from
/// ordinary file-operation controls.
pub const TorrentControlKind = enum {
    pause,
    @"resume",
    remove_keep,
    move_to_trash,
    delete_permanently,
};

/// A typed torrent operation for the UI-thread bridge.
pub const TorrentControl = struct {
    control: TorrentControlKind,
    job_id: JobId,
};
/// Replies to metadata and small-mutation requests, reserved at admission.
pub const reply_slots_per_window = 4;
/// Borrows a window may hold on resources it does not own.
pub const max_borrows_per_window = 4;
/// Window-local queue for commands refused with ServiceBusy.
pub const outbox_capacity = 4;

comptime {
    // A queued submit must always find a live slot to reserve.
    std.debug.assert(max_live_jobs >= aggregate_command_capacity);
}

/// Debug aid: set while this thread holds a Service mutex. Relocking a
/// default mutex from its holder deadlocks with `lock` and fails forever with
/// `trylock`; this turns either into an immediate panic.
threadlocal var holding_service_mutex: bool = false;

pub const CommandKind = commands.CommandKind;
pub const CommandClass = commands.CommandClass;
pub const TransferMode = commands.TransferMode;
pub const TransferSource = commands.TransferSource;
pub const TransferRequest = commands.TransferRequest;
pub const DeletionKind = commands.DeletionKind;
pub const ArchivePurpose = commands.ArchivePurpose;
pub const ArchiveRequest = commands.ArchiveRequest;
pub const ArchiveCreateRequest = commands.ArchiveCreateRequest;
pub const DeletionRequest = commands.DeletionRequest;
pub const DiscoveryRequest = commands.DiscoveryRequest;
pub const ConflictAction = commands.ConflictAction;
pub const ConflictPolicy = commands.ConflictPolicy;
const io_job_results = @import("io_job_results.zig");
pub const ConflictResolutionRequest = commands.ConflictResolutionRequest;
pub const OwnedPayload = commands.OwnedPayload;
pub const Command = commands.Command;
pub const ExternalHandle = @import("io_service_external.zig").ExternalHandle;
pub const RoutedCommand = commands.RoutedCommand;
pub const Request = io_requests.Request;
pub const Reply = io_requests.Reply;
const io_requests = @import("io_requests.zig");
pub const io_job_views = @import("io_job_views.zig");
pub const ViewSnapshot = io_job_views.Snapshot;

pub fn Ring(comptime T: type, comptime capacity: usize) type {
    return struct {
        items: [capacity]T = undefined,
        head: usize = 0,
        count: usize = 0,

        pub fn push(self: *@This(), value: T) bool {
            if (self.count == capacity) return false;
            self.items[(self.head + self.count) % capacity] = value;
            self.count += 1;
            return true;
        }

        pub fn pop(self: *@This()) ?T {
            if (self.count == 0) return null;
            const value = self.items[self.head];
            self.head = (self.head + 1) % capacity;
            self.count -= 1;
            return value;
        }

        fn clear(self: *@This()) void {
            self.head = 0;
            self.count = 0;
        }
    };
}

/// A window slot's identity and lifecycle in one atomic word, so that
/// registering and closing a window take no lock and cannot race a reuse of
/// the slot (ABA): `(id << 2) | state`, and 0 means free.
const SlotState = enum(u2) { free = 0, active = 1, closing = 2 };

/// Window ids must leave room for the two state bits.
pub const max_window_id: WindowId = (1 << 62) - 1;

fn packSlot(id: WindowId, state: SlotState) u64 {
    std.debug.assert(id <= max_window_id);
    return (id << 2) | @backingInt(state);
}

fn slotId(word: u64) WindowId {
    return word >> 2;
}

fn slotState(word: u64) SlotState {
    return @fromBackingInt(@intCast(@as(u2, @truncate(word))));
}

const WindowSlot = struct {
    /// Written by `registerWindow` (free -> active) and `Handle.close`
    /// (active -> closing) without the Service mutex, and by the coordinator
    /// (closing -> free) under it. Every other field is guarded by the mutex.
    word: std.atomic.Value(u64) = .init(0),
    normal_commands: Ring(Command, command_capacity_per_window) = .{},
    control_commands: Ring(Command, control_capacity_per_window) = .{},
    /// Replies waiting for the window, and slots reserved for requests
    /// still in flight. Together at most `reply_slots_per_window`.
    replies: Ring(*Reply, reply_slots_per_window) = .{},
    reserved_replies: usize = 0,
    /// The newest snapshot of each watched view not yet taken.
    views: [io_job_views.slots_per_window]?*ViewSnapshot = @splat(null),

    fn freeReplies(self: *WindowSlot) void {
        while (self.replies.pop()) |reply| reply.destroy();
        self.reserved_replies = 0;
        for (&self.views) |*view| if (view.*) |snapshot| {
            snapshot.destroy();
            view.* = null;
        };
    }

    /// Called under the Service mutex on a closing slot. Clears the guarded
    /// fields first, then publishes the slot as free with release ordering,
    /// so a registrar that claims it sees empty queues.
    fn reset(self: *WindowSlot) void {
        std.debug.assert(slotState(self.word.load(.acquire)) == .closing);
        self.normal_commands = .{};
        self.control_commands = .{};
        self.freeReplies();
        self.word.store(0, .release);
    }
};

/// The process owner creates one Service at a stable address. Window handles
/// are non-owning capabilities; they cannot access service internals.
pub const Service = struct {
    mutex: c.pthread_mutex_t = undefined,
    command_wake_fd: std.posix.fd_t = -1,
    update_wake_fd: std.posix.fd_t = -1,
    /// The coordinator has nothing in hand (stage S6): set by it each pass,
    /// read by the UI thread to tell whether a process without windows still
    /// has work, and so must stay reachable through its endpoint.
    work_idle: std.atomic.Value(bool) = .init(true),
    windows: [max_windows]WindowSlot = @splat(.{}),
    next_window_id: std.atomic.Value(WindowId) = .init(1),
    next_drain_slot: usize = 0,
    pending_normal_commands: usize = 0,
    /// Consumers 0..max_windows-1 are the window slots, in slot order; the
    /// rest are external subscribers. Guarded by the mutex.
    table: io_job_table.Table(max_windows + max_external_consumers) = .{},
    /// Windows whose slot was recycled since the coordinator last asked, so
    /// it can drop their borrows and dispose what they own. Guarded by the
    /// mutex. On overflow the coordinator sweeps every holder instead.
    closed_windows: Ring(WindowId, max_windows) = .{},
    closed_overflow: bool = false,
    external_ids: [max_external_consumers]u64 = @splat(0),
    /// Signalled with every table change, for the endpoint thread (S6b).
    external_wake_fd: std.posix.fd_t = -1,
    /// Pause, resume and cancel from external subscribers. Guarded by the
    /// mutex; taken before the windows' queues, being few and small.
    external_controls: Ring(Command, external_control_capacity) = .{},
    /// Download controls from windows and subscribers: the coordinator has
    /// no such jobs; the UI thread's bridge takes them (`takeTorrentControl`).
    torrent_controls: Ring(TorrentControl, external_control_capacity) = .{},
    /// Submits from endpoint clients, routed with their consumer id as the
    /// origin. Guarded by the mutex; drained in turn with the windows.
    external_submits: Ring(RoutedCommand, external_submit_capacity) = .{},
    /// Whether the next drain starts with an external submit, so endpoint
    /// clients and windows take turns.
    external_turn: bool = false,
    /// The next job id, assigned at admission so a submitter learns it at
    /// once. Guarded by the mutex. Downloads have their own range
    /// (`torrent_job_base`), far above.
    next_job_id: JobId = 1,
    /// Managed roots and reservations are guarded by the same mutex as the queues.
    staging: staging_admission.Registry = staging_admission.Registry.init(std.heap.c_allocator),
    /// Set before starting the coordinator and endpoint.
    preflight_enabled: bool = false,
    staging_key: ?staging_namespace.Key = null,
    staging_epoch: staging_namespace.Epoch = @splat(0),
    staging_parent: ?[]u8 = null,
    staging_parent_identity: ?staging_admission.ObjectIdentity = null,
    external_preflight: [max_external_consumers]struct {
        waiting: bool = false,
        result: ?anyerror!JobId = null,
    } = @splat(.{}),
    /// Results of endpoint clients' transfers, until their connection takes
    /// them (`io_job_results.zig`). Guarded by the mutex.
    results: io_job_results.Store = .{},
    stopping: std.atomic.Value(bool) = .init(false),
    /// An endpoint client's conflict waits for a person and no window is
    /// open: the UI thread opens one that shows only the dialog. Written by
    /// the coordinator, read by the UI thread.
    conflict_host_wanted: std.atomic.Value(bool) = .init(false),
    /// The newest activation token an endpoint client submitted with, for
    /// the conflict window (a token stands for the user's latest action).
    /// Guarded by the mutex.
    host_activation_len: u16 = 0,
    host_activation_buf: [256]u8 = undefined,

    /// Initialize in place: an initialized pthread mutex must not be copied.
    pub fn init(self: *Service) !void {
        self.* = .{};
        // Safety-checked builds use an error-checking mutex, so an unlock by
        // a thread that does not hold it is reported instead of undefined.
        var attr: c.pthread_mutexattr_t = undefined;
        if (c.pthread_mutexattr_init(&attr) != 0) return error.MutexInitFailed;
        defer std.debug.assert(c.pthread_mutexattr_destroy(&attr) == 0);
        if (std.debug.runtime_safety and
            c.pthread_mutexattr_settype(&attr, c.PTHREAD_MUTEX_ERRORCHECK) != 0)
            return error.MutexInitFailed;
        if (c.pthread_mutex_init(&self.mutex, &attr) != 0)
            return error.MutexInitFailed;
        errdefer std.debug.assert(c.pthread_mutex_destroy(&self.mutex) == 0);

        self.command_wake_fd = wake.create() orelse return error.WakeDescriptorCreateFailed;
        errdefer _ = std.posix.system.close(self.command_wake_fd);

        self.update_wake_fd = wake.create() orelse return error.WakeDescriptorCreateFailed;
        errdefer _ = std.posix.system.close(self.update_wake_fd);

        self.external_wake_fd = wake.create() orelse return error.WakeDescriptorCreateFailed;
    }

    pub fn initializeStaging(self: *Service, allocator: std.mem.Allocator, env: std.process.Environ) !void {
        self.preflight_enabled = true;
        const key_store = @import("io_staging_key.zig");
        self.staging_parent = try key_store.directoryPath(std.heap.c_allocator, env);
        const directory = try key_store.openStateDirectory(allocator, env);
        defer _ = c.close(directory);
        const info = @import("platform").dirwalk.statFd(directory) orelse return error.StagingStatFailed;
        self.staging_parent_identity = .{ .device = info.dev, .inode = info.ino };
        self.staging_epoch = try staging_namespace.generateEpoch(key_store.entropy);
        self.staging_key = try key_store.loadOrCreate(directory, true);
    }

    pub fn registerStaging(self: *Service, id: ResourceId, root: []const u8) !void {
        self.lock();
        defer self.unlock();
        try self.staging.register(id, root);
    }

    pub fn publishStaging(self: *Service, id: ResourceId, identity: staging_admission.ObjectIdentity) !void {
        self.lock();
        defer self.unlock();
        try self.staging.publish(id, identity);
    }

    pub fn deinit(self: *Service) void {
        self.lock();
        self.reapClosedSlots();
        for (&self.windows) |*slot| std.debug.assert(slot.word.load(.acquire) == 0);
        for (self.external_ids) |id| std.debug.assert(id == 0);
        std.debug.assert(self.pending_normal_commands == 0);
        self.results.deinit();
        self.staging.deinit();
        if (self.staging_parent) |path| std.heap.c_allocator.free(path);
        // Submits the coordinator never took (it did not run): their
        // payloads are still owned here.
        while (self.external_submits.pop()) |routed| {
            var command = routed.command;
            command.deinitPayload();
        }
        self.unlock();
        std.debug.assert(c.pthread_mutex_destroy(&self.mutex) == 0);
        _ = std.posix.system.close(self.command_wake_fd);
        _ = std.posix.system.close(self.update_wake_fd);
        _ = std.posix.system.close(self.external_wake_fd);
    }

    /// Shared process-wide wake descriptor for newly admitted commands.
    pub fn commandWakeFd(self: *const Service) std.posix.fd_t {
        return self.command_wake_fd;
    }

    /// Shared process-wide wake descriptor, signalled when any job record changes.
    pub fn updateWakeFd(self: *const Service) std.posix.fd_t {
        return self.update_wake_fd;
    }

    /// Drain the command wake counter after polling commandWakeFd().
    pub fn drainCommandWake(self: *Service) u64 {
        return drainWake(self.command_wake_fd);
    }

    /// Drain the update wake counter after polling updateWakeFd().
    pub fn drainUpdateWake(self: *Service) u64 {
        return drainWake(self.update_wake_fd);
    }

    /// IDs are monotonic and never reused, even when a slot is recycled.
    /// Takes no lock and never waits: safe on the UI thread. Fails only with
    /// `ServiceStopping`, `WindowIdExhausted` or `TooManyWindows`. Closing
    /// slots count toward `max_windows` until the coordinator recycles them.
    pub fn registerWindow(self: *Service) !Handle {
        if (self.stopping.load(.acquire)) return error.ServiceStopping;
        const id = self.next_window_id.fetchAdd(1, .monotonic);
        if (id > max_window_id) return error.WindowIdExhausted;
        if (self.claimFreeSlot(id)) return .{ .service = self, .window_id = id };

        // Every slot is taken or still closing. Recycle drained closing slots
        // if the mutex happens to be free; never wait for it.
        if (self.tryLock()) {
            self.reapClosedSlots();
            self.unlock();
            if (self.claimFreeSlot(id)) return .{ .service = self, .window_id = id };
        }
        return error.TooManyWindows;
    }

    fn claimFreeSlot(self: *Service, id: WindowId) bool {
        const claimed = packSlot(id, .active);
        for (&self.windows) |*slot| {
            if (slot.word.cmpxchgStrong(0, claimed, .acq_rel, .monotonic) == null)
                return true;
        }
        return false;
    }

    /// Stops new admission. Existing handles may still read the job table
    /// and unregister; the process owner controls final teardown.
    pub fn beginShutdown(self: *Service) void {
        self.lock();
        defer self.unlock();
        self.stopping.store(true, .release);
        signalWake(self.command_wake_fd);
    }

    /// Coordinator: records whether it is idle; a change wakes the UI thread.
    pub fn setWorkIdle(self: *Service, idle: bool) void {
        if (self.work_idle.swap(idle, .acq_rel) != idle) signalWake(self.update_wake_fd);
    }

    /// UI thread: whether the coordinator had nothing in hand at its last pass.
    pub fn isWorkIdle(self: *const Service) bool {
        return self.work_idle.load(.acquire);
    }

    /// UI thread: the next download control, for the torrent bridge.
    pub fn takeTorrentControl(self: *Service) ?TorrentControl {
        self.lock();
        defer self.unlock();
        return self.torrent_controls.pop();
    }

    pub fn isStopping(self: *Service) bool {
        return self.stopping.load(.acquire);
    }

    /// Called only by the service coordinator. Commands are selected
    /// round-robin across windows; control commands precede normal commands
    /// within each window.
    pub fn tryReceiveCommand(self: *Service) ?RoutedCommand {
        self.lock();
        defer self.unlock();
        return self.popCommand();
    }

    /// Takes up to `out.len` commands under one lock, in the same order as
    /// repeated `tryReceiveCommand` calls (round-robin over windows, control
    /// first within a window). The coordinator passes `command_quota` slots,
    /// so a window that keeps sending cannot hold it away from completions.
    pub fn receiveCommands(self: *Service, out: []RoutedCommand) usize {
        self.lock();
        defer self.unlock();
        var count: usize = 0;
        while (count < out.len) : (count += 1) {
            out[count] = self.popCommand() orelse break;
        }
        return count;
    }

    /// Caller holds the lock.
    fn popCommand(self: *Service) ?RoutedCommand {
        // External controls carry no window: pause, resume and cancel act on
        // the job alone.
        if (self.external_controls.pop()) |command| return .{ .window_id = 0, .command = command };
        // Endpoint submits and windows take turns, so neither starves the
        // other.
        if (self.external_turn) {
            self.external_turn = false;
            if (self.external_submits.pop()) |routed| return routed;
        }
        if (self.popWindowCommand()) |routed| {
            self.external_turn = true;
            return routed;
        }
        return self.external_submits.pop();
    }

    /// Caller holds the lock.
    fn popWindowCommand(self: *Service) ?RoutedCommand {
        for (0..max_windows) |_| {
            const index = self.next_drain_slot;
            self.next_drain_slot = (self.next_drain_slot + 1) % max_windows;
            const slot = &self.windows[index];
            const word = slot.word.load(.acquire);
            if (word == 0) continue;
            const window_id = slotId(word);

            if (slot.control_commands.pop()) |command| {
                const routed = RoutedCommand{ .window_id = window_id, .command = command };
                self.recycleClosedSlot(slot);
                return routed;
            }
            if (slot.normal_commands.pop()) |command| {
                self.pending_normal_commands -= 1;
                const routed = RoutedCommand{ .window_id = window_id, .command = command };
                self.recycleClosedSlot(slot);
                return routed;
            }
            // A slot closed with nothing queued is recycled here.
            self.recycleClosedSlot(slot);
        }
        return null;
    }

    fn enqueue(
        self: *Service,
        window_id: WindowId,
        command: *Command,
        allow_payload: bool,
        plan: ?*const StagingPlan,
    ) !void {
        if (!self.tryLock()) return error.ServiceBusy;
        defer self.unlock();

        if (!allow_payload and command.payload != null)
            return error.OwnedPayloadRequiresTransfer;
        if (self.stopping.load(.acquire)) return error.ServiceStopping;
        const slot = self.findSlot(window_id) orelse return error.WindowClosed;
        switch (command.class()) {
            .control => if (isTorrentJob(command.job_id) and (command.kind == .pause_job or command.kind == .resume_job or command.kind == .cancel_job)) {
                const control: TorrentControlKind = switch (command.kind) {
                    .pause_job => .pause,
                    .resume_job => .@"resume",
                    .cancel_job => .remove_keep,
                    else => unreachable,
                };
                if (!self.torrent_controls.push(.{ .control = control, .job_id = command.job_id }))
                    return error.ControlQueueFull;
                signalWake(self.update_wake_fd);
                return;
            } else {
                if (!slot.control_commands.push(command.*))
                    return error.ControlQueueFull;
            },
            .normal => {
                if (slot.normal_commands.count == command_capacity_per_window)
                    return error.WindowQueueFull;
                if (self.pending_normal_commands == aggregate_command_capacity)
                    return error.AggregateQueueFull;
                // An accepted submit always has a record to appear in, and
                // its window an outcome slot (threading §5).
                if (command.kind == .submit_job) {
                    const index = self.ensureConsumer(slot, window_id);
                    command.job_id = try self.reserveSubmission(index, plan);
                    command.staging_prepared = plan != null;
                    command.needs_preflight = self.preflight_enabled and plan == null;
                }
                // An accepted request always has a slot for its reply.
                if (command.kind == .request) {
                    if (slot.reserved_replies + slot.replies.count >= reply_slots_per_window)
                        return error.RepliesFull;
                    slot.reserved_replies += 1;
                }
                std.debug.assert(slot.normal_commands.push(command.*));
                self.pending_normal_commands += 1;
            },
        }
        // The queue now owns the payload. On every admission error above,
        // the caller's Command remains unchanged and retains ownership.
        command.payload = null;
        // Busy until the coordinator says otherwise: a window that sends a
        // copy and closes at once must not leave a process that looks idle.
        self.work_idle.store(false, .release);
        signalWake(self.command_wake_fd);
    }

    /// Caller holds the mutex and has already checked queue capacity. On
    /// success the remaining enqueue steps must be infallible.
    pub fn reserveSubmission(self: *Service, index: usize, plan: ?*const StagingPlan) !JobId {
        try self.table.reserveSubmit(index);
        errdefer self.table.cancelReservation(index);
        const id = self.takeJobId();
        if (plan) |staging_plan| try staging_plan.reserve(&self.staging, id);
        return id;
    }

    pub fn authorizeWindowPreflight(self: *Service, id: JobId, plan: *const StagingPlan) !void {
        self.lock();
        defer self.unlock();
        if (self.stopping.load(.acquire)) return error.ServiceStopping;
        try plan.reserve(&self.staging, id);
    }

    pub fn isStagingObject(raw: *anyopaque, identity: staging_admission.ObjectIdentity) bool {
        const self: *Service = @ptrCast(@alignCast(raw));
        self.lock();
        defer self.unlock();
        return self.staging.idForObject(identity) != null;
    }

    pub fn releaseStagingJob(self: *Service, id: JobId) void {
        self.lock();
        defer self.unlock();
        self.staging.releaseJob(id);
    }

    pub fn adoptStagingJob(self: *Service, id: JobId) bool {
        self.lock();
        defer self.unlock();
        return self.staging.adoptJob(id);
    }

    pub fn cancelQueuedStagingJob(self: *Service, id: JobId) bool {
        self.lock();
        defer self.unlock();
        return self.staging.cancelQueuedJob(id);
    }

    pub fn requestStagingDisposal(self: *Service, id: ResourceId) void {
        self.lock();
        defer self.unlock();
        if (self.staging.state(id) == null) return;
        self.staging.requestDisposal(id) catch unreachable;
    }

    pub fn trySealStaging(self: *Service, id: ResourceId) bool {
        self.lock();
        defer self.unlock();
        if (self.staging.state(id) == null) return true;
        return self.staging.trySeal(id) catch unreachable;
    }

    pub fn retireStaging(self: *Service, id: ResourceId) void {
        self.lock();
        defer self.unlock();
        if (self.staging.state(id) == null) return;
        self.staging.retire(id) catch unreachable;
    }

    /// Coordinator thread. Wakes the UI thread when it becomes true.
    pub fn setConflictHostWanted(self: *Service, wanted: bool) void {
        if (self.conflict_host_wanted.swap(wanted, .acq_rel) != wanted and wanted)
            Service.signalWake(self.update_wake_fd);
    }

    /// Endpoint thread: keeps `token` for the next conflict window.
    pub fn setHostActivation(self: *Service, token: []const u8) void {
        if (token.len == 0 or token.len > self.host_activation_buf.len) return;
        self.lock();
        defer self.unlock();
        @memcpy(self.host_activation_buf[0..token.len], token);
        self.host_activation_len = @intCast(token.len);
    }

    /// UI thread: the kept token, copied into `out`, once.
    pub fn takeHostActivation(self: *Service, out: *[256]u8) ?[]const u8 {
        self.lock();
        defer self.unlock();
        const len = self.host_activation_len;
        if (len == 0) return null;
        self.host_activation_len = 0;
        @memcpy(out[0..len], self.host_activation_buf[0..len]);
        return out[0..len];
    }

    /// UI thread: whether to open a window for an unanswered conflict.
    pub fn conflictHostWanted(self: *const Service) bool {
        return self.conflict_host_wanted.load(.acquire);
    }

    /// Caller holds the lock. Ids are never reused.
    pub fn takeJobId(self: *Service) JobId {
        const id = self.next_job_id;
        std.debug.assert(id < torrent_job_base);
        self.next_job_id += 1;
        return id;
    }

    // ---- request replies and views ----

    const replies = @import("io_service_replies.zig");
    pub const deliverReply = replies.deliverReply;
    pub const cancelReplyReservation = replies.cancelReplyReservation;
    pub const deliverView = replies.deliverView;
    const takeView = replies.takeView;
    const takeReply = replies.takeReply;

    // ---- job table: consumers ----

    /// Fail-fast table read for a window (UI thread). See
    /// `io_job_table.Table.fetch` for the ordering and resync contract.
    fn fetchChanges(self: *Service, window_id: WindowId, out: []JobRecord) !FetchResult {
        if (!self.tryLock()) return error.ServiceBusy;
        defer self.unlock();
        const slot = self.findSlot(window_id) orelse return error.WindowClosed;
        const index = self.ensureConsumer(slot, window_id);
        return self.table.fetch(index, out);
    }

    fn copyRateHistory(self: *Service, window_id: WindowId, job_id: JobId, out: []u64) !usize {
        if (!self.tryLock()) return error.ServiceBusy;
        defer self.unlock();
        _ = self.findSlot(window_id) orelse return error.WindowClosed;
        return self.table.copyRateHistory(job_id, out);
    }

    const external = @import("io_service_external.zig");
    pub const registerExternal = external.registerExternal;
    pub const externalWakeFd = external.externalWakeFd;
    pub const drainExternalWake = external.drainExternalWake;
    pub const sendControl = external.sendControl;
    pub const sendTorrentControl = external.sendTorrentControl;
    pub const submitExternal = external.submitExternal;

    // ---- job table: writer (coordinator only) ----

    const records = @import("io_service_records.zig");
    pub const createJobRecord = records.createJobRecord;
    pub const updateJobRecord = records.updateJobRecord;
    pub const retireJobRecord = records.retireJobRecord;
    pub const getJobRecord = records.getJobRecord;
    pub const appendRateSample = records.appendRateSample;
    pub const storeResults = records.storeResults;

    /// Marks the window closing with one compare-and-swap. Takes no lock,
    /// cannot fail and never waits, so window teardown cannot stall the UI
    /// thread. The id in the CAS means a stale `Handle` copy can never close
    /// a later window that reused the slot. Closing twice is harmless.
    fn unregisterWindow(self: *Service, window_id: WindowId) void {
        const active = packSlot(window_id, .active);
        const closing = packSlot(window_id, .closing);
        for (&self.windows) |*slot| {
            if (slot.word.cmpxchgStrong(active, closing, .acq_rel, .monotonic) != null)
                continue;
            // Queued commands are still processed; the coordinator recycles
            // the slot once they are. Recycle at once if nobody holds the
            // mutex, but never wait for it.
            if (self.tryLock()) {
                self.recycleClosedSlot(slot);
                self.unlock();
            }
            signalWake(self.command_wake_fd);
            return;
        }
    }

    /// Called under the mutex.
    fn reapClosedSlots(self: *Service) void {
        for (&self.windows) |*slot| self.recycleClosedSlot(slot);
    }

    /// Called under the mutex. Drops the window's table view (cursor and
    /// outcomes) with the slot; jobs are never touched.
    fn recycleClosedSlot(self: *Service, slot: *WindowSlot) void {
        if (slotState(slot.word.load(.acquire)) != .closing) return;
        if (slot.normal_commands.count != 0 or slot.control_commands.count != 0)
            return;
        self.table.detach(self.slotIndex(slot));
        if (!self.closed_windows.push(slotId(slot.word.load(.acquire)))) self.closed_overflow = true;
        slot.reset();
        signalWake(self.command_wake_fd);
    }

    /// Called by the coordinator: the next window closed since its last
    /// call, or null. `overflowed` is set when some were not recorded and
    /// every holder must be checked with `isWindowOpen`.
    pub fn takeClosedWindow(self: *Service, overflowed: *bool) ?WindowId {
        self.lock();
        defer self.unlock();
        if (self.closed_overflow) {
            self.closed_overflow = false;
            overflowed.* = true;
        }
        return self.closed_windows.pop();
    }

    /// Lock-free: how many windows are registered and not closing.
    pub fn openWindowCount(self: *const Service) usize {
        var count: usize = 0;
        for (&self.windows) |*slot| {
            if (slotState(slot.word.load(.acquire)) == .active) count += 1;
        }
        return count;
    }

    /// Lock-free: whether any window is registered and not closing.
    pub fn anyWindowOpen(self: *const Service) bool {
        for (&self.windows) |*slot| {
            if (slotState(slot.word.load(.acquire)) == .active) return true;
        }
        return false;
    }

    /// Whether any accepted command still waits in a queue.
    pub fn hasQueuedCommands(self: *Service) bool {
        self.lock();
        defer self.unlock();
        if (self.external_controls.count != 0 or self.external_submits.count != 0) return true;
        for (&self.windows) |*slot| {
            if (slot.normal_commands.count != 0 or slot.control_commands.count != 0) return true;
        }
        return false;
    }

    /// Lock-free: whether `window_id` is registered and not closing.
    pub fn isWindowOpen(self: *const Service, window_id: WindowId) bool {
        if (window_id == 0 or window_id > max_window_id) return false;
        const active = packSlot(window_id, .active);
        for (&self.windows) |*slot| {
            if (slot.word.load(.acquire) == active) return true;
        }
        return false;
    }

    fn slotIndex(self: *const Service, slot: *const WindowSlot) usize {
        return (@intFromPtr(slot) - @intFromPtr(&self.windows[0])) / @sizeOf(WindowSlot);
    }

    /// Called under the mutex. A window's table consumer is attached on its
    /// first locked call, since registration itself takes no lock.
    fn ensureConsumer(self: *Service, slot: *WindowSlot, window_id: WindowId) usize {
        const index = self.slotIndex(slot);
        if (!self.table.isAttached(index, window_id)) self.table.attach(index, window_id, true);
        return index;
    }

    /// Called under the mutex. Finds an open (not closing) window.
    pub fn findSlot(self: *Service, window_id: WindowId) ?*WindowSlot {
        const active = packSlot(window_id, .active);
        for (&self.windows) |*slot| {
            if (slot.word.load(.acquire) == active) return slot;
        }
        return null;
    }

    /// Blocking acquisition: the coordinator, and the process owner after
    /// the UI is gone. Never on the UI thread (threading §3).
    pub fn lock(self: *Service) void {
        assertNotHolding();
        const rc = c.pthread_mutex_lock(&self.mutex);
        if (rc != 0) std.debug.panic("Files service mutex lock failed: {d}", .{rc});
        holding_service_mutex = true;
    }

    /// Fail-fast acquisition for UI-side calls.
    pub fn tryLock(self: *Service) bool {
        assertNotHolding();
        const rc = c.pthread_mutex_trylock(&self.mutex);
        if (rc == c.EBUSY) return false;
        if (rc != 0) std.debug.panic("Files service mutex trylock failed: {d}", .{rc});
        holding_service_mutex = true;
        return true;
    }

    pub fn unlock(self: *Service) void {
        holding_service_mutex = false;
        const rc = c.pthread_mutex_unlock(&self.mutex);
        if (rc != 0) std.debug.panic("Files service mutex unlock failed: {d}", .{rc});
    }

    fn assertNotHolding() void {
        if (std.debug.runtime_safety and holding_service_mutex)
            std.debug.panic("Files service mutex relocked by its holder", .{});
    }

    pub fn signalWake(fd: std.posix.fd_t) void {
        const one: u64 = 1;
        while (true) {
            const rc = std.posix.system.write(fd, std.mem.asBytes(&one), @sizeOf(u64));
            switch (std.posix.errno(rc)) {
                .SUCCESS => {
                    std.debug.assert(rc == @sizeOf(u64));
                    return;
                },
                .INTR => continue,
                // A saturated eventfd is already readable.
                .AGAIN => return,
                else => std.debug.panic("Files service eventfd write failed: {s}", .{
                    @tagName(std.posix.errno(rc)),
                }),
            }
        }
    }
};

pub fn drainWake(fd: std.posix.fd_t) u64 {
    var count: u64 = 0;
    while (true) {
        var value: u64 = 0;
        const rc = std.posix.system.read(fd, std.mem.asBytes(&value), @sizeOf(u64));
        switch (std.posix.errno(rc)) {
            .SUCCESS => {
                std.debug.assert(rc == @sizeOf(u64));
                count +|= value;
            },
            .INTR => continue,
            .AGAIN => return count,
            else => std.debug.panic("Files service eventfd read failed: {s}", .{
                @tagName(std.posix.errno(rc)),
            }),
        }
    }
}

/// Copyable, non-owning per-window capability. Closing it unregisters its
/// identity; stale copies then fail admission and job-table reads.
pub const Handle = struct {
    service: *Service,
    window_id: WindowId,

    pub fn trySend(self: Handle, command: Command) !void {
        var copy = command;
        try self.service.enqueue(self.window_id, &copy, false, null);
    }

    /// On success, ownership of command.payload moves into the service queue
    /// and command.payload is cleared. On failure, the caller retains it.
    pub fn trySendOwned(self: Handle, command: *Command) !void {
        try self.service.enqueue(self.window_id, command, true, null);
    }

    pub fn trySendPrepared(self: Handle, command: *Command, plan: *const StagingPlan) !void {
        if (command.kind != .submit_job or command.payload == null) return error.NotASubmit;
        try self.service.enqueue(self.window_id, command, true, plan);
    }

    /// Reads job records changed since this window's last read, its own
    /// outcomes first. Fails fast with `ServiceBusy`; retry on a later
    /// event-loop iteration (threading §3).
    pub fn fetchChanges(self: Handle, out: []JobRecord) !FetchResult {
        return self.service.fetchChanges(self.window_id, out);
    }

    /// The next reply to one of this window's requests, or null. The caller
    /// owns it (`Reply.destroy`). Fails fast with `ServiceBusy`.
    pub fn takeReply(self: Handle) !?*Reply {
        return self.service.takeReply(self.window_id);
    }

    /// The newest snapshot of view slot `view_slot`, or null when none
    /// arrived since the last take. The caller owns it (`destroy`).
    pub fn takeView(self: Handle, view_slot: u8) !?*ViewSnapshot {
        return self.service.takeView(self.window_id, view_slot);
    }

    /// Copies a live job's speed history, oldest first.
    pub fn rateHistory(self: Handle, job_id: JobId, out: []u64) !usize {
        return self.service.copyRateHistory(self.window_id, job_id, out);
    }

    /// Never fails and never waits (see `Service.unregisterWindow`).
    pub fn close(self: *Handle) void {
        self.service.unregisterWindow(self.window_id);
        self.* = undefined;
    }
};
