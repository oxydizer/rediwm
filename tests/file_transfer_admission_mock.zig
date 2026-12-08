//! Test-only model of the compositor-serialized admission candidate.
//! All records, evidence and jobs are synthetic. The channel has no socket.
const std = @import("std");

pub const Key = struct { epoch: u64, sequence: u64 };
pub const Origin = struct { slot: usize, generation: u64 };
pub const Binding = struct { origin: Origin, surface: u32, device: u32, offer: u32 };
pub const Publication = struct { key: Key, job: u64, source: u64, destination: u64 };
pub const Receipt = union(enum) { pending, admitted: u64, rejected, unknown };

pub const queue_capacity = 2;
pub const ready_capacity = 1;
pub const receipt_capacity = 16;
pub const evidence_capacity = 4;
pub const channel_capacity = 3;
pub const origin_capacity = 16;
pub const dispatch_budget = 16;
pub const control_timeout_ms = 2000;
pub const closing_drain_ms = 500;

pub const Audit = struct {
    publications: usize = 0,
    unpublished_releases: usize = 0,
    job_releases: usize = 0,
    last: ?Publication = null,
};

const Evidence = struct { source: u64, custody: enum { staged, reserved, job } = .staged };
const OriginState = struct {
    generation: u64 = 0,
    active: bool = false,
    delivery_open: bool = false,
};
const Hold = struct { queue: usize, evidence: usize, destination: u64, job: u64 };
const Entry = struct {
    key: Key,
    binding: Binding,
    state: union(enum) { ready: Hold, admitted: u64, rejected },
};
const Queue = union(enum) { empty, reserved, published: struct { result: Publication, evidence: usize } };

pub const Service = struct {
    epoch: u64,
    sequence: u64 = 0,
    next_job: u64 = 0,
    source_high_water: u64 = 0,
    alive: bool = true,
    accepting: bool = true,
    preparing: bool = true,
    ready_limit: usize = ready_capacity,
    entries: [receipt_capacity]?Entry = @splat(null),
    queue: [queue_capacity]Queue = @splat(.empty),
    evidence: [evidence_capacity]?Evidence = @splat(null),
    origins: [origin_capacity]OriginState = @splat(.{}),
    audit: *Audit,

    pub fn init(epoch: u64, audit: *Audit) Service {
        return .{ .epoch = epoch, .audit = audit };
    }

    pub fn openOrigin(self: *Service, slot: usize) !Origin {
        if (!self.alive or !self.accepting or !self.preparing or slot >= self.origins.len) return error.InvalidOrigin;
        const state = &self.origins[slot];
        if (state.active) return error.OriginBusy;
        state.generation = std.math.add(u64, state.generation, 1) catch return error.GenerationExhausted;
        state.active = true;
        state.delivery_open = true;
        return .{ .slot = slot, .generation = state.generation };
    }

    fn findOrigin(self: *Service, origin: Origin) ?*OriginState {
        if (origin.slot >= self.origins.len) return null;
        const state = &self.origins[origin.slot];
        if (!state.active or state.generation != origin.generation) return null;
        return state;
    }

    /// UI closure suppresses delivery and new prepares. An ordered decision
    /// still owns each ready route until commit, retire or epoch shutdown.
    pub fn closeUi(self: *Service, origin: Origin) void {
        if (self.findOrigin(origin)) |state| state.delivery_open = false;
    }

    pub fn stage(self: *Service, source: u64) !void {
        if (!self.alive or !self.accepting or !self.preparing) return error.DeadEpoch;
        if (source <= self.source_high_water) return error.StaleEvidence;
        for (&self.evidence) |*slot| {
            if (slot.* != null) continue;
            slot.* = .{ .source = source };
            self.source_high_water = source;
            return;
        }
        return error.EvidenceCapacity;
    }

    /// For a staged record whose preparation was rejected or abandoned.
    /// A ready or job-owned lease can only retire through its decision or job.
    pub fn retireStaged(self: *Service, source: u64) bool {
        if (!self.alive) return false;
        for (&self.evidence) |*slot| {
            const item = slot.* orelse continue;
            if (item.source != source or item.custody != .staged) continue;
            slot.* = null;
            self.audit.unpublished_releases += 1;
            return true;
        }
        return false;
    }

    /// A complete ready record owns one reserved queue slot, terminal receipt
    /// slot, staged evidence record and a route that cannot be independently
    /// retired while the compositor's decision is outstanding.
    pub fn prepare(self: *Service, key: Key, binding: Binding, source: u64, destination: u64) !void {
        if (!self.alive or !self.accepting or !self.preparing or key.epoch != self.epoch) return error.DeadEpoch;
        if (key.sequence <= self.sequence) return error.Replay;
        self.sequence = key.sequence;
        const origin = self.findOrigin(binding.origin) orelse return error.InvalidOrigin;
        if (!origin.delivery_open) return error.InvalidOrigin;
        if (destination == 0) return error.InvalidDestination;
        const evidence = for (self.evidence, 0..) |maybe_item, index| {
            if (maybe_item) |item| {
                if (item.source == source and item.custody == .staged) break index;
            }
        } else return error.NoEvidence;
        const entry = for (&self.entries) |*slot| {
            if (slot.* == null) break slot;
        } else return error.ReceiptCapacity;
        const queue = for (self.queue, 0..) |slot, index| {
            if (slot == .empty) break index;
        } else return error.QueueCapacity;
        var ready_count: usize = 0;
        for (self.entries) |maybe_entry| {
            const existing = maybe_entry orelse continue;
            if (existing.state == .ready) ready_count += 1;
        }
        if (ready_count >= self.ready_limit) return error.ReadyCapacity;
        const job = std.math.add(u64, self.next_job, 1) catch return error.JobIdExhausted;

        self.next_job = job;
        self.queue[queue] = .reserved;
        self.evidence[evidence].?.custody = .reserved;
        entry.* = .{ .key = key, .binding = binding, .state = .{ .ready = .{
            .queue = queue,
            .evidence = evidence,
            .destination = destination,
            .job = job,
        } } };
    }

    fn find(self: *Service, key: Key) ?*Entry {
        if (!self.alive or !self.accepting or key.epoch != self.epoch) return null;
        for (&self.entries) |*slot| {
            if (slot.*) |*entry| {
                if (std.meta.eql(entry.key, key)) return entry;
            }
        }
        return null;
    }

    /// Dispatch has already checked the epoch and reservation identity.
    /// Inserting a reserved slot needs neither allocation nor another check
    /// of origin liveness or time. The receipt is published last.
    fn publish(self: *Service, entry: *Entry, hold: Hold) void {
        const evidence = &self.evidence[hold.evidence].?;
        std.debug.assert(evidence.custody == .reserved);
        std.debug.assert(self.queue[hold.queue] == .reserved);
        const result: Publication = .{
            .key = entry.key,
            .job = hold.job,
            .source = evidence.source,
            .destination = hold.destination,
        };
        evidence.custody = .job;
        self.queue[hold.queue] = .{ .published = .{ .result = result, .evidence = hold.evidence } };
        self.audit.publications += 1;
        self.audit.last = result;
        entry.state = .{ .admitted = result.job };
    }

    fn abort(self: *Service, entry: *Entry) void {
        const hold = switch (entry.state) {
            .ready => |value| value,
            else => return,
        };
        self.queue[hold.queue] = .empty;
        self.evidence[hold.evidence] = null;
        self.audit.unpublished_releases += 1;
        entry.state = .rejected;
    }

    fn orderedRetire(self: *Service, origin: Origin) void {
        const state = self.findOrigin(origin) orelse return;
        for (&self.entries) |*slot| {
            if (slot.*) |*entry| {
                if (std.meta.eql(entry.binding.origin, origin)) self.abort(entry);
            }
        }
        state.active = false;
        state.delivery_open = false;
    }

    pub fn process(self: *Service, frame: Frame) void {
        if (!self.alive or !self.accepting) return;
        switch (frame) {
            .commit => |key| if (self.find(key)) |entry| {
                if (entry.state == .ready) self.publish(entry, entry.state.ready);
            },
            .abort => |key| if (self.find(key)) |entry| self.abort(entry),
            .retire_origin => |message| if (message.epoch == self.epoch) self.orderedRetire(message.origin),
            .malformed => unreachable,
        }
    }

    pub fn receipt(self: *Service, key: Key, binding: Binding) Receipt {
        const entry = self.find(key) orelse return .unknown;
        if (!std.meta.eql(binding, entry.binding)) return .unknown;
        const origin = self.findOrigin(binding.origin) orelse return .unknown;
        if (!origin.delivery_open) return .unknown;
        return switch (entry.state) {
            .ready => .pending,
            .admitted => |job| .{ .admitted = job },
            .rejected => .rejected,
        };
    }

    pub fn retireReceipt(self: *Service, key: Key) bool {
        const entry = self.find(key) orelse return false;
        if (entry.state == .ready) return false;
        for (&self.entries) |*slot| {
            if (slot.*) |*candidate| {
                if (candidate != entry) continue;
                slot.* = null;
                return true;
            }
        }
        unreachable;
    }

    /// Job-owned evidence survives receipt and origin retirement.
    pub fn retireJob(self: *Service, key: Key) bool {
        if (!self.alive) return false;
        for (&self.queue) |*slot| {
            switch (slot.*) {
                .published => |job| if (std.meta.eql(job.result.key, key)) {
                    self.evidence[job.evidence] = null;
                    slot.* = .empty;
                    self.audit.job_releases += 1;
                    return true;
                },
                else => {},
            }
        }
        return false;
    }

    pub fn beginDrain(self: *Service) void {
        self.preparing = false;
    }

    pub fn closeEpoch(self: *Service) void {
        if (!self.alive or !self.accepting) return;
        for (&self.entries) |*slot| {
            if (slot.*) |*entry| self.abort(entry);
            slot.* = null;
        }
        for (&self.evidence) |*slot| {
            if (slot.*) |item| {
                if (item.custody == .staged) {
                    slot.* = null;
                    self.audit.unpublished_releases += 1;
                }
            }
        }
        self.accepting = false;
    }

    /// Simulated abrupt process death. A new service gets a new epoch and
    /// cannot recover this volatile receipt or infer the executor's effects.
    pub fn die(self: *Service) void {
        self.alive = false;
    }
};

pub const Frame = union(enum) {
    commit: Key,
    abort: Key,
    retire_origin: struct { epoch: u64, origin: Origin },
    malformed,
};

pub const SendMode = enum { normal, ambiguous_lost, ambiguous_delivered };
pub const Send = enum { accepted, backpressure, ambiguous };
pub const WatchdogTicket = struct { epoch: u64, generation: u64 };

pub const Watchdog = struct {
    generation: u64 = 0,
    active: ?struct { ticket: WatchdogTicket, soft: u64, hard: u64 } = null,

    pub const Phase = enum { open, draining, expired };

    pub fn arm(self: *Watchdog, epoch: u64, soft: u64, hard: u64) !WatchdogTicket {
        if (soft >= hard) return error.InvalidWatchdog;
        const generation = try std.math.add(u64, self.generation, 1);
        const ticket: WatchdogTicket = .{ .epoch = epoch, .generation = generation };
        self.generation = generation;
        self.active = .{ .ticket = ticket, .soft = soft, .hard = hard };
        return ticket;
    }

    pub fn phase(self: *const Watchdog, epoch: u64, ticket: WatchdogTicket, sample: u64) Phase {
        const active = self.active orelse return .open;
        if (ticket.epoch != epoch or !std.meta.eql(ticket, active.ticket) or sample < active.soft) return .open;
        return if (sample < active.hard) .draining else .expired;
    }

    pub fn current(self: *const Watchdog) ?WatchdogTicket {
        return if (self.active) |active| active.ticket else null;
    }

    pub fn disarm(self: *Watchdog) void {
        self.active = null;
    }
};

pub const Channel = struct {
    frames: [channel_capacity]Frame = undefined,
    head: usize = 0,
    count: usize = 0,
    closed: bool = false,
    watchdog: Watchdog = .{},

    pub fn armWatchdog(self: *Channel, epoch: u64, soft: u64, hard: u64) !WatchdogTicket {
        if (self.closed) return error.InvalidWatchdog;
        return self.watchdog.arm(epoch, soft, hard);
    }

    /// The model closes the producer and fences new preparations together.
    /// Receivers continue draining previously queued records during grace.
    pub fn watchdogExpired(self: *Channel, service: *Service, ticket: WatchdogTicket, sample: u64) void {
        const phase = self.watchdog.phase(service.epoch, ticket, sample);
        if (phase == .open) return;
        self.close();
        service.beginDrain();
        if (phase == .draining) return;

        self.count = 0;
        self.watchdog.disarm();
        service.closeEpoch();
    }

    fn enqueue(self: *Channel, frame: Frame) void {
        std.debug.assert(self.count < self.frames.len);
        self.frames[(self.head + self.count) % self.frames.len] = frame;
        self.count += 1;
    }

    pub fn send(self: *Channel, frame: Frame, mode: SendMode) Send {
        if (self.closed) return .backpressure;
        switch (mode) {
            .normal => {
                if (self.count == self.frames.len) return .backpressure;
                self.enqueue(frame);
                return .accepted;
            },
            .ambiguous_lost, .ambiguous_delivered => {
                if (mode == .ambiguous_delivered and self.count < self.frames.len) self.enqueue(frame);
                self.close();
                return .ambiguous;
            },
        }
    }

    pub fn close(self: *Channel) void {
        self.closed = true;
    }

    pub fn drainAt(self: *Channel, service: *Service, budget: usize, sample: u64) void {
        if (self.watchdog.current()) |ticket| self.watchdogExpired(service, ticket, sample);
        self.drain(service, budget);
    }

    /// A bounded turn drains an ordered prefix even if hangup is also ready.
    /// Malformation stops at that record. Its suffix never reaches the service.
    pub fn drain(self: *Channel, service: *Service, budget: usize) void {
        for (0..@min(budget, self.frames.len)) |_| {
            if (self.count == 0) break;
            const frame = self.frames[self.head];
            self.head = (self.head + 1) % self.frames.len;
            self.count -= 1;
            if (frame == .malformed) {
                self.close();
                self.count = 0;
                break;
            }
            service.process(frame);
        }
        if (self.closed and self.count == 0) {
            self.watchdog.disarm();
            service.closeEpoch();
        }
    }
};

pub const Decision = struct {
    key: Key,
    deadline: u64,
    state: enum { ready, committed, rejected, unknown } = .ready,

    /// The caller supplies one eligibility sample. The accepted send consumes
    /// the grant immediately and no other transition can run in this dispatch.
    pub fn commit(self: *Decision, channel: anytype, sample: u64, mode: SendMode) bool {
        if (self.state != .ready) return false;
        if (sample >= self.deadline) {
            self.reject(channel);
            return false;
        }
        switch (channel.send(.{ .commit = self.key }, mode)) {
            .accepted => self.state = .committed,
            .backpressure => self.reject(channel),
            .ambiguous => self.state = .unknown,
        }
        return self.state == .committed;
    }

    pub fn reject(self: *Decision, channel: anytype) void {
        if (self.state != .ready) return;
        self.state = .rejected;
        if (channel.send(.{ .abort = self.key }, .normal) != .accepted) channel.close();
    }
};
