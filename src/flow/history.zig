//! Bounded, private history shared by the editor, shortcuts and listener.
//! Keep action kinds for the timeline, never command lines or message text.
const std = @import("std");
const kit = @import("app_kit");
const c = kit.c;
const rules = @import("rules.zig");
const a = std.heap.c_allocator;
const watch = @import("platform").watch;
const tr = kit.i18n.tr;
pub const limit = 100;
pub const filename = ".flow-history.json";

pub const Status = enum {
    succeeded,
    failed,
    skipped,

    pub fn label(self: Status) []const u8 {
        return switch (self) {
            .succeeded => tr("Succeeded"),
            .failed => tr("Failed"),
            .skipped => tr("Skipped"),
        };
    }
};
pub const Event = struct {
    path: []const u8 = "",
    sink: []const u8 = "",
    port: []const u8 = "",
    drive: []const u8 = "",
    object: []const u8 = "",

    pub fn valid(self: Event) bool {
        inline for (@typeInfo(Event).@"struct".field_names) |field| if (!rules.valid(@field(self, field))) return false;
        return true;
    }
};
pub const Entry = struct {
    id: u64,
    name: []const u8,
    trigger: rules.Trigger,
    event: Event,
    steps: []const rules.Kind,
    time: i64,
    duration: i64 = 0,
    status: Status = .succeeded,
    completed: usize = 0,
    failed_step: ?usize = null,
    reason: []const u8 = "",

    pub fn stepStatus(self: Entry, index: usize) Status {
        if (index < self.completed) return .succeeded;
        if (self.failed_step == index) return .failed;
        return .skipped;
    }
};

const Parsed = std.json.Parsed([]const Entry);
fn load(io: std.Io, path: []const u8) !Parsed {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(rules.max_file)) catch |err| switch (err) {
        error.FileNotFound => return std.json.parseFromSlice([]const Entry, a, "[]", .{}),
        else => return err,
    };
    defer a.free(bytes);
    const parsed = try std.json.parseFromSlice([]const Entry, a, bytes, .{ .allocate = .alloc_always });
    errdefer parsed.deinit();
    if (parsed.value.len > limit) return error.InvalidHistory;
    for (parsed.value) |entry| {
        if (entry.steps.len > rules.max_steps or !entry.event.valid() or !rules.valid(entry.name) or !rules.valid(entry.reason)) return error.InvalidHistory;
    }
    return parsed;
}

pub fn write(io: std.Io, env: std.process.Environ, entry: ?Entry) !void {
    const path = try kit.state.path(a, env, filename) orelse return error.NoStateDirectory;
    defer a.free(path);
    const lock = try rules.openLock(io, path);
    defer _ = c.close(lock);
    if (c.flock(lock, c.LOCK_EX) != 0) return error.HistoryBusy;
    const newest = entry orelse return kit.state.write(io, path, "[]");
    const previous = try load(io, path);
    defer previous.deinit();
    var entries: [limit]Entry = undefined;
    entries[0] = newest;
    const count = @min(previous.value.len, limit - 1);
    @memcpy(entries[1..][0..count], previous.value[0..count]);
    var end = count + 1;
    while (end > 0) : (end -= 1) {
        const bytes = try std.json.Stringify.valueAlloc(a, entries[0..end], .{});
        defer a.free(bytes);
        if (bytes.len <= rules.max_file) return kit.state.write(io, path, bytes);
    }
    return error.HistoryTooLarge;
}

pub const Log = struct {
    path: []const u8,
    data: ?Parsed = null,
    watcher: watch.Watcher = .{},
    target: watch.PathWatch = .{},

    pub fn init(io: std.Io, env: std.process.Environ) !Log {
        var self = Log{ .path = try kit.state.path(a, env, filename) orelse return error.NoStateDirectory };
        self.watcher = watch.Watcher.init() catch .{};
        if (self.watcher.fd >= 0) _ = self.target.arm(self.watcher, self.path);
        self.refresh(io);
        return self;
    }
    pub fn deinit(self: *Log) void {
        self.watcher.deinit();
        if (self.data) |data| data.deinit();
        a.free(self.path);
    }
    pub fn refresh(self: *Log, io: std.Io) void {
        const next = load(io, self.path) catch return;
        if (self.data) |data| data.deinit();
        self.data = next;
    }
    pub fn ready(self: *Log, io: std.Io) bool {
        const update = self.target.drain(self.watcher) catch {
            self.watcher.deinit();
            return false;
        };
        if (update.rearm) _ = self.target.arm(self.watcher, self.path);
        if (update.changed) self.refresh(io);
        return update.changed;
    }
    pub fn entries(self: *const Log) []const Entry {
        return if (self.data) |data| data.value else &.{};
    }
};
