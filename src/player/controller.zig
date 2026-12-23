//! Real Zig playback controller. The session runtime owns the loop, directory
//! listing worker, bus name and settings publication. Commands and device
//! completions are applied on its single owner thread.
const std = @import("std");
const audio = @import("engine.zig");
const queue = @import("queue_model.zig");
const policy = @import("playback_policy.zig");
const codec = @import("mpris_codec.zig");
const service = @import("mpris_service.zig");
const exec = @import("../start_menu/exec.zig");

pub const Controller = struct {
    allocator: std.mem.Allocator,
    engine: *audio.Engine,
    tracks: queue.Queue,
    playback: policy.Playback = .{},
    seek_serial: u64 = 0,
    listing_needed: bool = false,
    settings_dirty: bool = false,
    changed: bool = false,
    quit: bool = false,

    pub fn init(a: std.mem.Allocator) !Controller {
        return .{ .allocator = a, .engine = try audio.Engine.create(a), .tracks = .{ .allocator = a } };
    }

    pub fn deinit(self: *Controller) void {
        self.engine.destroy();
        self.tracks.deinit();
    }

    pub fn snapshot(self: *const Controller) codec.Snapshot {
        return .{ .queue = &self.tracks, .playback = self.playback, .position_us = self.engine.position(), .length_us = self.engine.length() };
    }

    fn generation(self: *const Controller) u64 {
        return self.playback.generation +% 1;
    }

    fn load(self: *Controller, path: []const u8, start: bool) !void {
        const terminated = try self.allocator.dupeSentinel(u8, path, 0);
        defer self.allocator.free(terminated);
        self.engine.open(terminated, start, self.generation()) catch |err| {
            if (err == error.NoOutputDevice or self.tracks.current == null) self.stop();
            return err;
        };
    }

    /// Caller has already normalized the filename. Decoder failure with a
    /// current track leaves that track and its queue untouched.
    pub fn openPath(self: *Controller, path: []const u8) !void {
        if (!std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
        try self.load(path, true);
        // Never advertise the old track when the engine already replaced it.
        _ = self.tracks.enter(path) catch |err| {
            self.stop();
            return err;
        };
        _ = self.playback.opened(true);
        self.listing_needed = true;
        self.changed = true;
    }

    fn openUri(self: *Controller, uri: []const u8) !void {
        const decoded = if (std.fs.path.isAbsolute(uri)) try self.allocator.dupe(u8, uri) else try exec.fileUriPath(self.allocator, uri);
        defer self.allocator.free(decoded);
        const path = try std.fs.path.resolve(self.allocator, &.{decoded});
        defer self.allocator.free(path);
        try self.openPath(path);
    }

    fn select(self: *Controller, id: queue.TrackId, start: bool) bool {
        const entry = self.tracks.find(id) orelse return false;
        self.load(entry.path, start) catch return false;
        if (!self.tracks.select(id)) {
            self.stop();
            return false;
        }
        _ = self.playback.opened(start);
        self.changed = true;
        return true;
    }

    fn step(self: *Controller, forward: bool) bool {
        var cursor = policy.StepCursor.init(&self.tracks, forward, self.playback.repeat) orelse return false;
        const start = self.playback.status == .playing;
        while (cursor.next(&self.tracks)) |entry| {
            if (self.select(entry.id, start)) return true;
            if (self.quit) return false;
        }
        return false;
    }

    pub fn stop(self: *Controller) void {
        self.engine.close();
        self.playback.stopped();
        self.tracks.current = null;
        self.changed = true;
        self.quit = true;
    }

    fn pause(self: *Controller) void {
        if (self.playback.status != .playing) return;
        self.engine.pause();
        self.playback.paused();
        self.changed = true;
    }

    fn play(self: *Controller) void {
        if (self.playback.status != .paused) return;
        self.engine.play() catch return;
        self.playback.resumed();
        self.changed = true;
    }

    fn canNext(self: *const Controller) bool {
        const id = self.tracks.current orelse return false;
        return self.tracks.neighbor(id, true, self.playback.repeat == .playlist) != null;
    }

    fn apply(self: *Controller, action: policy.Action) void {
        switch (action) {
            .ignore => {},
            .seek => |position_us| {
                self.engine.seek(position_us);
                self.seek_serial +%= 1;
                self.changed = true;
            },
            .advance => if (!self.step(true)) self.stop(),
            .stop => self.stop(),
        }
    }

    /// Call when the engine's wake descriptor is readable. The old device's
    /// generation remains attached to end-of-track events across replacement.
    pub fn drainEngine(self: *Controller) void {
        const ended = self.engine.takeEnded() orelse return;
        const action = self.playback.ended(ended, self.canNext());
        if (action == .seek) {
            // Preserve the old provider's repeat-track behavior: automatic
            // restart is not an explicit MPRIS Seeked command.
            self.engine.seek(action.seek);
        } else self.apply(action);
    }

    /// Only the listing worker provides sorted successful scan results.
    /// A rejected or failed scan does not overwrite the current queue.
    pub fn reconcile(self: *Controller, ticket: u64, paths: []const []const u8) !void {
        if (try self.tracks.reconcile(ticket, paths)) self.changed = true;
    }

    pub fn command(self: *Controller, cmd: service.Command) bool {
        switch (cmd) {
            .play => self.play(),
            .pause => self.pause(),
            .toggle => if (self.playback.status == .playing) self.pause() else self.play(),
            .stop => self.stop(),
            .next => _ = self.step(true),
            .previous => _ = self.step(false),
            .seek => |offset| self.apply(self.playback.seek(self.engine.position(), self.engine.length(), offset, self.canNext())),
            .set_position => |arg| self.apply(self.playback.setPosition(self.tracks.current, arg.id, arg.position_us, self.engine.length())),
            .open_uri => |uri| self.openUri(uri) catch return false,
            .go_to => |id| _ = self.select(id, true),
            .set_loop => |value| if (self.playback.repeat != value) {
                self.playback.repeat = value;
                self.settings_dirty = true;
                self.changed = true;
            },
            .set_volume => |value| if (self.playback.setVolume(value)) {
                self.engine.setVolume(self.playback.volume);
                self.changed = true;
            },
        }
        return true;
    }

    pub fn snapshotHost(ptr: *anyopaque) codec.Snapshot {
        const self: *Controller = @ptrCast(@alignCast(ptr));
        return self.snapshot();
    }

    pub fn commandHost(ptr: *anyopaque, cmd: service.Command) bool {
        const self: *Controller = @ptrCast(@alignCast(ptr));
        return self.command(cmd);
    }
};
