//! Brings back the transfers that were saved: at the start, and when the engine
//! wakes up.

const std = @import("std");
const c = @import("c");
const commands = @import("commands.zig");
const deletion = @import("deletion.zig");
const engine = @import("engine.zig");
const helper = @import("helper.zig");
const state_file = @import("state_file.zig");
const transfers = @import("transfer.zig");
const Helper = helper.Helper;
const Transfer = transfers.Transfer;
const Failure = engine.Failure;
const Error = engine.Error;

const max_state = 1024 * 1024;
const max_resume_data = 16 * 1024 * 1024;

pub fn all(self: *Helper) Error!void {
    const arena = self.arena();
    const folder = c.opendir(try arena.dupeSentinel(u8, self.state_dir, 0)) orelse return;
    defer _ = c.closedir(folder);
    // The names first: restoring writes no file, but the engine may.
    var ids: std.ArrayList([]const u8) = .empty;
    while (c.readdir(folder)) |entry| {
        const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&entry.*.d_name)), 0);
        if (!std.mem.endsWith(u8, name, ".ini")) continue;
        const id = name[0 .. name.len - ".ini".len];
        if (id.len == 40 or id.len == 64) try ids.append(arena, try arena.dupe(u8, id));
    }
    for (ids.items) |id| {
        if (self.find(id)) |known| {
            // It is being deleted. Restored, it would lose track of that.
            if (known.deletionActive()) continue;
            // Any other is brought back into the new session.
        } else if (self.transfers.items.len >= commands.max_transfers) continue;
        var failure: Failure = .{};
        one(self, id, &failure) catch |err| helper.log("Restore transfer: {s}", .{failure.describe(err)});
    }
}

fn one(self: *Helper, id: []const u8, failure: *Failure) Error!void {
    const arena = self.arena();
    const text = try state_file.read(arena, try self.stateFile(id, "ini"), max_state) orelse return;
    const saved = state_file.Reader.init(arena, "transfer", text) orelse return;
    const transfer = try self.gpa.create(Transfer);
    transfer.* = .{ .gpa = self.gpa };
    var kept = false;
    defer if (!kept) transfer.destroy();
    try transfer.set("id", id);
    try transfer.set("source", try saved.string("source"));
    try transfer.set("destination", try saved.string("destination"));
    try transfer.set("publication", try saved.string("publication"));
    try transfer.set("failure", try saved.string("error"));
    transfer.storage_device = saved.integer(u64, "storage_device");
    transfer.storage_inode = saved.integer(u64, "storage_inode");
    transfer.pending = saved.boolean("pending");
    transfer.published = saved.boolean("published");
    transfer.ratio = saved.integer(i32, "ratio");
    transfer.limit = saved.integer(i32, "limit");
    transfer.deletion_probe = saved.boolean("deletion_probe");
    try self.transfers.ensureUnusedCapacity(self.gpa, 1);

    // An interrupted deletion never goes back to the engine, or it would download
    // again. A manifest proves that libtorrent had let go of it: then it goes on.
    const mode = saved.integer(i32, "deletion_mode");
    if (mode != 0) {
        transfer.deletion_mode = switch (mode) {
            1 => .trash,
            2 => .permanent,
            else => .none,
        };
        transfer.deletion_phase = .failed;
        transfer.cached.values.paused = true;
        try transfer.set("failure", if (transfer.deletion_probe)
            "Test-only deletion probe interrupted; payload preserved"
        else
            "Torrent deletion interrupted; cleanup status unknown");
        if (!transfer.deletion_probe) {
            const finished = resumeDeletion(self, transfer, failure) catch |err| failed: {
                transfer.fail(try std.fmt.allocPrint(arena, "Torrent deletion recovery failed: {s}", .{failure.describe(err)}));
                break :failed false;
            };
            if (finished) {
                // One that failed before is still in the list.
                if (self.find(id)) |known| self.forget(known);
                return;
            }
        }
        self.insert(transfer);
        kept = true;
        return;
    }

    const data = try state_file.read(arena, try self.stateFile(id, "resume"), max_resume_data) orelse return;
    const params = engine.Params.fromResumeData(data, failure) catch |err| return if (err == error.Refused) {} else err;
    defer params.deinit();
    const info = try params.info(failure);
    defer if (info) |found| found.deinit();
    if (info) |found| try commands.validate(self, found, failure);
    if (transfer.failure.len > 0) {
        params.setFlags(engine.Params.paused, true);
        const choice = try saved.string("retry_files");
        if (choice.len > 0) {
            if (info == null or choice.len != info.?.fileCount() or std.mem.indexOfNone(u8, choice, "01") != null or
                std.mem.indexOfScalar(u8, choice, '1') == null)
                return failure.refuse("Invalid saved torrent file selection");
            const requested = try arena.dupe(u8, choice);
            for (requested) |*file| file.* = if (file.* == '1') engine.wanted else engine.skip;
            try transfer.set("requested", requested);
        }
    }
    // A crash between the publishing rename and the next saved resume data must not
    // download again into the staging folder, which is gone.
    if (transfer.publication.len > 0) {
        const publication = try arena.dupeSentinel(u8, transfer.publication, 0);
        var found: c.struct_stat = undefined;
        if (c.stat(try params.savePath(arena), &found) != 0 and c.stat(publication, &found) == 0 and
            found.st_mode & c.S_IFMT == c.S_IFDIR)
        {
            try params.setSavePath(publication, failure);
            transfer.published = true;
        }
    }
    params.setFlags(engine.Params.auto_managed, false);
    if (transfer.pending) {
        params.setFlags(engine.Params.upload_mode, true);
        if (info != null) params.setFlags(engine.Params.paused, true);
    }
    try self.createEngine(failure);
    transfer.torrent = self.session.?.add(params, failure) catch |err| return if (err == error.Refused) {} else err;
    self.insert(transfer);
    kept = true;
}

/// Goes on with a deletion if its manifest is there and fits. True if only the
/// registration was left. What it may touch is checked again before it does.
fn resumeDeletion(self: *Helper, transfer: *Transfer, failure: *Failure) Error!bool {
    const arena = self.arena();
    const manifest = try deletion.Manifest.open(arena, self.state_dir, transfer.id) orelse return false;
    _ = try manifest.validate(transfer, failure);
    if (try manifest.flag("cleanup_completed", failure)) {
        try deletion.finish(arena, self.state_dir, transfer.id, failure);
        return true;
    }
    transfer.deletion_phase = .ready;
    transfer.clear("failure");
    return false;
}
