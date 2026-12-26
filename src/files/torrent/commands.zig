//! What Files can ask: adding, choosing files, pausing, resuming and removing.

const std = @import("std");
const c = @import("c");
const deletion = @import("deletion.zig");
const engine = @import("engine.zig");
const packets = @import("packets.zig");
const state_file = @import("state_file.zig");
const storage = @import("storage.zig");
const Helper = @import("helper.zig").Helper;
const transfers = @import("transfer.zig");
const DeletionMode = transfers.DeletionMode;
const Transfer = transfers.Transfer;
const Failure = engine.Failure;
const Error = engine.Error;
const Request = packets.Request;

pub const max_transfers = 64;
const max_torrent_file = 8 * 1024 * 1024;

const Command = enum {
    list,
    inspect,
    files,
    add,
    start,
    select,
    pause,
    @"resume",
    pause_all,
    stop_seeding,
    remove,
    delete_trash,
    delete_permanent,
    probe_delete,
};

/// Runs one request. A result is a reply for the requester alone, and then nothing
/// changed that the others see.
pub fn run(self: *Helper, request: Request, failure: *Failure) Error!?[]const u8 {
    const arena = self.arena();
    const name = try request.string(arena, "op", failure);
    const command = std.meta.stringToEnum(Command, name);
    if (command) |known| switch (known) {
        .list => return null,
        .inspect => {
            const source = try request.string(arena, "source", failure);
            const info = try load(self, source, failure);
            defer info.deinit();
            return try packets.inspection(arena, info, source, failure);
        },
        .files => {
            const transfer = self.find(try request.string(arena, "id", failure)) orelse return failure.refuse("Transfer no longer exists");
            return try packets.detail(arena, transfer, failure);
        },
        else => {},
    };
    try self.wakeEngine(failure);
    if (command) |known| switch (known) {
        .add => {
            const transfer = try add(self, request, failure);
            // Files chosen with the torrent file start at once.
            if (request.has("files")) try start(self, transfer, request, failure);
            return null;
        },
        .pause_all, .stop_seeding => {
            for (self.transfers.items) |transfer| {
                if (transfer.deleting()) continue;
                const torrent = transfer.attached() orelse continue;
                if (known == .stop_seeding and !(try torrent.values(failure)).finished) continue;
                transfer.resume_after_publish = false;
                transfer.start_after_configuring = false;
                try torrent.pause(failure);
                try self.requestSave(transfer, failure);
            }
            return null;
        },
        else => {},
    };
    const transfer = self.find(try request.string(arena, "id", failure)) orelse return failure.refuse("Transfer no longer exists");
    if (transfer.deleting()) return failure.refuse("Torrent deletion is in progress");
    switch (command orelse return failure.refuse("Unknown command")) {
        .list, .inspect, .files, .add, .pause_all, .stop_seeding => unreachable,
        .probe_delete => {
            if (std.c.getenv("REDIWM_TORRENT_TEST_DELETE") == null) return failure.refuse("Unknown command");
            try delete(self, transfer, .permanent, true, failure);
        },
        .delete_trash => try delete(self, transfer, .trash, false, failure),
        .delete_permanent => try delete(self, transfer, .permanent, false, failure),
        .remove => {
            if (transfer.attached()) |torrent| try self.session.?.remove(torrent, failure);
            _ = c.unlink(try self.stateFile(transfer.id, "ini"));
            _ = c.unlink(try self.stateFile(transfer.id, "resume"));
            self.forget(transfer);
            return null;
        },
        .start => try start(self, transfer, request, failure),
        .select => try select(self, transfer, request, failure),
        .pause => {
            const torrent = try transfer.require(failure);
            transfer.resume_after_publish = false;
            transfer.start_after_configuring = false;
            try torrent.pause(failure);
            try self.save(transfer, failure);
        },
        .@"resume" => {
            if (!transfer.canResume()) return failure.refuse("Choose files and start the download first");
            if (transfer.requested.len > 0) {
                try configure(self, transfer, try arena.dupe(u8, transfer.requested), true, failure);
                return null;
            }
            const torrent = try transfer.require(failure);
            transfer.clear("failure");
            try torrent.clearError(failure);
            try torrent.setUploadMode(false, failure);
            try torrent.unpause(failure);
            try self.save(transfer, failure);
        },
    }
    return null;
}

/// Starts a deletion. `probe` is for tests: it stops before files are touched.
fn delete(self: *Helper, transfer: *Transfer, mode: DeletionMode, probe: bool, failure: *Failure) Error!void {
    transfer.deletion_mode = mode;
    transfer.deletion_phase = .waiting_storage;
    transfer.deletion_probe = probe;
    self.persist(transfer, failure) catch |err| {
        transfer.deletion_mode = .none;
        transfer.deletion_phase = .none;
        transfer.deletion_probe = false;
        return err;
    };
    try self.advanceDeletion(transfer, failure);
}

pub fn validate(self: *Helper, info: engine.Info, failure: *Failure) Error!void {
    if (info.fileCount() > packets.max_files) return failure.refuse("This torrent exceeds the 512 file limit");
    for (0..info.fileCount()) |index| {
        const file = try info.file(self.arena(), index, failure);
        if (!safePath(file.path) or file.symlink) return failure.refuse("Unsafe torrent file path");
    }
}

fn safePath(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/') return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        // An empty part is a "/" too many, or one at the end.
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

/// A local torrent file's metadata, checked like a transfer's.
fn load(self: *Helper, source: [:0]const u8, failure: *Failure) Error!engine.Info {
    var file: c.struct_stat = undefined;
    if (!std.mem.startsWith(u8, source, "/") or c.stat(source, &file) != 0 or
        file.st_mode & c.S_IFMT != c.S_IFREG or file.st_size > max_torrent_file)
        return failure.refuse("Choose a local torrent file (maximum 8 MiB)");
    const info = try engine.Info.load(source, failure);
    errdefer info.deinit();
    try validate(self, info, failure);
    return info;
}

fn isFolder(path: [:0]const u8) bool {
    var info: c.struct_stat = undefined;
    return c.stat(path, &info) == 0 and info.st_mode & c.S_IFMT == c.S_IFDIR;
}

fn add(self: *Helper, request: Request, failure: *Failure) Error!*Transfer {
    const arena = self.arena();
    const source = try request.string(arena, "source", failure);
    const destination = try request.string(arena, "destination", failure);
    if (self.transfers.items.len >= max_transfers) return failure.refuse("Transfer limit reached (64)");
    if (!std.mem.startsWith(u8, destination, "/") or !isFolder(destination))
        return failure.refuse("Choose an existing absolute destination folder");
    const params = if (std.mem.startsWith(u8, source, "magnet:?"))
        try engine.Params.fromMagnet(source, failure)
    else from_file: {
        const info = try load(self, source, failure);
        defer info.deinit();
        break :from_file try engine.Params.fromInfo(info, failure);
    };
    defer params.deinit();
    const id = try params.id(arena, failure);
    if (self.find(id) != null) return failure.refuse("This torrent is already in Transfers");
    try deletion.clear(arena, self.state_dir, id, failure);

    // A private, exclusive staging folder avoids treating incomplete payloads as
    // ordinary files and prevents an existing file from being overwritten.
    const partials = try storage.join(arena, destination, storage.partials);
    var followed: c.struct_stat = undefined;
    if (c.stat(partials, &followed) == 0) {
        if (storage.existing(partials) != .private_folder) return failure.refuse("Unsafe partial-download directory");
    } else if (c.mkdir(partials, 0o700) != 0) return failure.refuse("Cannot create partial-download directory");
    // A download removed earlier keeps its partial data there: adding it again
    // picks up where it was (libtorrent checks what is there). Only a private
    // folder of ours is taken over.
    const staging = try storage.join(arena, partials, id);
    if (c.mkdir(staging, 0o700) != 0 and
        (std.c._errno().* != @backingInt(std.c.E.EXIST) or storage.existing(staging) != .private_folder))
        return failure.refuse("Cannot create partial-download directory");
    const identity = try storage.identify(arena, try storage.normalized(arena, staging, failure), failure);
    if (identity == null or !identity.?.ours or !identity.?.private)
        return failure.refuse("Cannot identify torrent storage directory");

    try params.setSavePath(staging, failure);
    params.setFlags(engine.Params.auto_managed, false);
    params.setFlags(engine.Params.upload_mode | engine.Params.duplicate_is_error, true);
    if (try params.info(failure)) |info| {
        defer info.deinit();
        const none = try arena.alloc(u8, info.fileCount());
        @memset(none, engine.skip);
        try params.setPriorities(none, failure);
    } else params.setFlags(engine.Params.paused, false);

    const transfer = try self.gpa.create(Transfer);
    transfer.* = .{ .gpa = self.gpa };
    {
        errdefer transfer.destroy();
        try transfer.set("id", id);
        try transfer.set("source", source);
        try transfer.set("destination", destination);
        transfer.storage_device = identity.?.device;
        transfer.storage_inode = identity.?.inode;
        try self.transfers.ensureUnusedCapacity(self.gpa, 1);
        transfer.torrent = self.session.?.add(params, failure) catch |err| {
            _ = c.rmdir(staging); // Only when empty: partial data stays.
            return err;
        };
    }
    self.insert(transfer);
    {
        errdefer {
            var ignored: Failure = .{};
            self.session.?.remove(transfer.torrent.?, &ignored) catch {};
            self.forget(transfer);
        }
        const snapshot = try packets.snapshot(arena, self.transfers.items, failure);
        if (snapshot.len > packets.max_packet - 4096)
            return failure.refuse("Transfer metadata exceeds the session limit; remove an unused transfer first");
    }
    try self.save(transfer, failure);
    return transfer;
}

fn anyWanted(priorities: []const u8) bool {
    return std.mem.indexOfNone(u8, priorities, &.{engine.skip}) != null;
}

/// Applies `priorities`. They become effective later, after disk work: until the
/// matching alert the torrent stays paused and uploads only, so unwanted files
/// never briefly inherit the default. `then_run` resumes it after that.
fn configure(self: *Helper, transfer: *Transfer, priorities: []const u8, then_run: bool, failure: *Failure) Error!void {
    const torrent = try transfer.require(failure);
    const retry = !transfer.configuring and transfer.requested.len > 0;
    try transfer.set("requested", priorities);
    transfer.configuring = true;
    transfer.start_after_configuring = then_run;
    try torrent.setUploadMode(true, failure);
    if (retry) {
        transfer.clear("failure");
        try torrent.clearError(failure);
    }
    try torrent.pause(failure);
    if (std.mem.eql(u8, try torrent.priorities(self.arena(), failure), priorities)) {
        try finishConfiguring(self, transfer, failure);
    } else try torrent.setPriorities(priorities, failure);
}

pub fn finishConfiguring(self: *Helper, transfer: *Transfer, failure: *Failure) Error!void {
    transfer.configuring = false;
    transfer.pending = false;
    transfer.clear("requested");
    if (transfer.deleting()) {
        transfer.start_after_configuring = false;
        return;
    }
    const torrent = try transfer.require(failure);
    try torrent.setUploadLimit(transfer.limit, failure);
    try torrent.setUploadMode(false, failure);
    if (transfer.start_after_configuring) {
        try torrent.unpause(failure);
        // Peers now, not at the next interval (minutes for a finished one).
        try torrent.reannounce(failure);
    }
    try self.save(transfer, failure);
}

/// Starts a pending transfer with the files in `request` and its seeding limits.
fn start(self: *Helper, transfer: *Transfer, request: Request, failure: *Failure) Error!void {
    const waiting = "Waiting for torrent metadata";
    if (!transfer.pending or transfer.configuring) return failure.refuse(waiting);
    const files = try transfer.files(failure) orelse return failure.refuse(waiting);
    defer files.deinit();
    try validate(self, files.info, failure);
    const priorities = try request.chosen(self.arena(), files.info.fileCount(), failure);
    if (!anyWanted(priorities)) return failure.refuse("Choose at least one file");
    const ratio = request.integer("ratio", 1);
    const limit = request.integer("limit", 1024 * 1024);
    if (ratio < 0 or ratio > 2 or limit < 16 * 1024 or limit > 10 * 1024 * 1024) return failure.refuse("Invalid seeding limits");
    transfer.ratio = @intCast(ratio);
    transfer.limit = @intCast(limit);
    try configure(self, transfer, priorities, true, failure);
}

/// Changes which files of a started (or starting) transfer download. Files no
/// longer wanted keep what they have; newly wanted ones make a finished, stopped
/// transfer download again. A transfer paused by the user stays paused.
fn select(self: *Helper, transfer: *Transfer, request: Request, failure: *Failure) Error!void {
    // Still starting: the new choice replaces the one being applied.
    if (transfer.pending and !transfer.configuring) return start(self, transfer, request, failure);
    const arena = self.arena();
    const files = try transfer.files(failure) orelse return failure.refuse("Waiting for torrent metadata");
    defer files.deinit();
    const priorities = try request.chosen(arena, files.info.fileCount(), failure);
    if (!anyWanted(priorities)) return failure.refuse("Keep at least one file, or remove the download");
    const torrent = try transfer.require(failure);
    const now = try torrent.values(failure);
    const old = if (transfer.configuring) transfer.requested else try torrent.priorities(arena, failure);
    var more = false;
    for (priorities, 0..) |priority, index|
        more = more or (priority != engine.skip and (index >= old.len or old[index] == engine.skip));
    const then_run = if (transfer.configuring) transfer.start_after_configuring else !now.paused or (more and now.finished);
    transfer.resume_after_publish = false;
    // A seed forgets peers that were seeds too, and never asks them again; the
    // announce after configuring finds them afresh.
    if (more and now.finished) try torrent.clearPeers(failure);
    try configure(self, transfer, priorities, then_run, failure);
}

test "paths a torrent may use" {
    for ([_][]const u8{ "a", "a/b", "a/.b", "a/..b", "a b/\u{e9}" }) |path| try std.testing.expect(safePath(path));
    for ([_][]const u8{ "", "/a", "a/", "a//b", ".", "..", "a/../b", "./a", "a/." }) |path| try std.testing.expect(!safePath(path));
}
