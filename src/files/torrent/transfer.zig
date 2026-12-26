//! One transfer: what the user asked for, how far it is, and its torrent while
//! the engine runs.

const std = @import("std");
const engine = @import("engine.zig");
const Allocator = std.mem.Allocator;
const Failure = engine.Failure;
const Error = engine.Error;

pub const DeletionMode = enum(u8) { none = 0, trash = 1, permanent = 2 };

pub const DeletionPhase = enum { none, waiting_storage, waiting_pause, waiting_flush, waiting_disk, ready, cleaning, failed };

pub const Transfer = struct {
    gpa: Allocator,
    torrent: ?engine.Torrent = null,
    /// The torrent's hash. Transfers are kept in its order.
    id: []const u8 = "",
    source: []const u8 = "",
    destination: []const u8 = "",
    /// Where the finished folder is, or is about to be.
    publication: []const u8 = "",
    failure: []const u8 = "",
    /// The storage folder's identity, as `st_dev` and `st_ino`.
    storage_device: u64 = 0,
    storage_inode: u64 = 0,
    /// Nothing was chosen yet.
    pending: bool = true,
    published: bool = false,
    /// Publishing: from the pause until libtorrent knows the new place.
    moving: bool = false,
    move_submitted: bool = false,
    resume_after_publish: bool = false,
    /// Waiting for libtorrent to apply `requested`.
    configuring: bool = false,
    start_after_configuring: bool = false,
    /// A choice of files that libtorrent has not confirmed; empty if none.
    requested: []const u8 = "",
    ratio: i32 = 1,
    limit: i32 = 1024 * 1024,
    /// Resume data asked for and not yet answered.
    saves: u32 = 0,
    deletion_mode: DeletionMode = .none,
    deletion_phase: DeletionPhase = .none,
    deletion_probe: bool = false,
    /// What to show while the engine sleeps.
    cached: engine.Status = .{},
    cached_info: ?engine.Info = null,
    cached_progress: []const i64 = &.{},
    cached_priorities: []const u8 = "",

    pub fn destroy(self: *Transfer) void {
        const gpa = self.gpa;
        if (self.torrent) |torrent| torrent.deinit();
        inline for (.{ "id", "source", "destination", "publication", "failure", "requested" }) |field| gpa.free(@field(self, field));
        self.clearCache();
        gpa.destroy(self);
    }

    fn clearCache(self: *Transfer) void {
        self.cached.deinit(self.gpa);
        self.cached = .{};
        if (self.cached_info) |found| found.deinit();
        self.cached_info = null;
        self.gpa.free(self.cached_progress);
        self.cached_progress = &.{};
        self.gpa.free(self.cached_priorities);
        self.cached_priorities = "";
    }

    pub fn set(self: *Transfer, comptime field: []const u8, text: []const u8) Error!void {
        const copy = try self.gpa.dupe(u8, text);
        self.gpa.free(@field(self, field));
        @field(self, field) = copy;
    }

    pub fn clear(self: *Transfer, comptime field: []const u8) void {
        self.gpa.free(@field(self, field));
        @field(self, field) = "";
    }

    /// Shows `text`, or something true if there is no memory for it.
    pub fn fail(self: *Transfer, text: []const u8) void {
        self.set("failure", text) catch self.clear("failure");
    }

    pub fn deleting(self: *const Transfer) bool {
        return self.deletion_phase != .none;
    }

    pub fn deletionActive(self: *const Transfer) bool {
        return self.deleting() and self.deletion_phase != .failed;
    }

    pub fn canResume(self: *const Transfer) bool {
        return !self.deleting() and !self.configuring and !self.moving and (!self.pending or self.requested.len > 0);
    }

    /// The torrent, while it is in a session. Not while libtorrent lets go of it.
    pub fn attached(self: *const Transfer) ?engine.Torrent {
        if (self.deletion_phase == .waiting_disk) return null;
        const torrent = self.torrent orelse return null;
        return if (torrent.valid()) torrent else null;
    }

    /// For what cannot be done without a session.
    pub fn require(self: *const Transfer, failure: *Failure) Error!engine.Torrent {
        return self.attached() orelse failure.refuse("The transfer is not available. Try again.");
    }

    pub fn status(self: *const Transfer, arena: Allocator, failure: *Failure) Error!engine.Status {
        return if (self.attached()) |torrent| torrent.status(arena, failure) else self.cached;
    }

    /// It rests: the engine may stop, and what it says now stays right. Not while
    /// libtorrent has yet to look at a transfer that was just restored.
    pub fn resting(self: *const Transfer, failure: *Failure) Error!bool {
        const torrent = self.attached() orelse return self.cached.values.paused;
        const now = try torrent.values(failure);
        return now.paused and (!now.loading or now.failed);
    }

    /// Finished, and not in its own folder yet: `Helper.maintain` starts that. It may
    /// have looked just before libtorrent knew that the torrent is finished.
    pub fn publicationDue(self: *const Transfer, failure: *Failure) Error!bool {
        const torrent = self.attached() orelse return false;
        if (self.pending or self.configuring or self.published or self.moving or self.failure.len > 0) return false;
        const now: engine.Status = .{ .values = try torrent.values(failure) };
        return now.finished() and !now.failed();
    }

    pub const Files = struct {
        info: engine.Info,
        owned: bool,

        pub fn deinit(self: Files) void {
            if (self.owned) self.info.deinit();
        }
    };

    /// The file list, if it is known.
    pub fn files(self: *const Transfer, failure: *Failure) Error!?Files {
        if (self.attached()) |torrent| {
            return .{ .info = try torrent.info(failure) orelse return null, .owned = true };
        }
        return .{ .info = self.cached_info orelse return null, .owned = false };
    }

    pub fn progress(self: *const Transfer, arena: Allocator, failure: *Failure) Error![]const i64 {
        return if (self.attached()) |torrent| torrent.progress(arena, failure) else self.cached_progress;
    }

    pub fn priorities(self: *const Transfer, arena: Allocator, failure: *Failure) Error![]const u8 {
        return if (self.attached()) |torrent| torrent.priorities(arena, failure) else self.cached_priorities;
    }

    /// Keeps what the torrent says now, and lets go of it: the engine stops.
    pub fn detach(self: *Transfer, arena: Allocator, failure: *Failure) Error!void {
        defer self.release();
        try self.remember(arena, failure);
    }

    pub fn release(self: *Transfer) void {
        if (self.torrent) |torrent| torrent.deinit();
        self.torrent = null;
    }

    /// Keeps what the torrent says now.
    pub fn remember(self: *Transfer, arena: Allocator, failure: *Failure) Error!void {
        const torrent = self.attached() orelse return;
        const now = try (try torrent.status(arena, failure)).dupe(self.gpa);
        self.clearCache();
        self.cached = now;
        self.cached_info = try torrent.info(failure);
        self.cached_progress = try torrent.progress(self.gpa, failure);
        self.cached_priorities = try torrent.priorities(self.gpa, failure);
    }
};
