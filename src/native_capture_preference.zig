//! Real screenshot destination setting: atomic config patch and readback
//! execute on the ordered disk lane, not on the compositor event loop.
const std = @import("std");
const config = @import("config");
const a = std.heap.c_allocator;

pub fn Task(comptime Owner: type) type {
    return struct {
        const Self = @This();
        pub const finish_on_shutdown = true;
        pub const lock_config = true;
        path: []const u8,
        enabled: bool,
        failure: ?anyerror = null,

        pub fn run(self: *Self, io: std.Io) void {
            self.save(io) catch |err| {
                self.failure = err;
            };
        }

        fn save(self: *Self, io: std.Io) !void {
            try config.setting_save.saveScreenshotDestination(a, io, self.path, self.enabled);
            const bytes = try std.Io.Dir.cwd().readFileAlloc(io, self.path, a, .limited(1 << 20));
            defer a.free(bytes);
            var parsed = try config.loader.parse(a, bytes, self.path);
            defer parsed.deinit();
            if (parsed.compositor.screenshot_save_to_disk != self.enabled) return error.PreferenceChanged;
        }

        pub fn complete(self: *Self, owner: *Owner) void {
            owner.capturePreferenceSaved(self.enabled, self.failure);
        }

        pub fn deinit(self: *Self) void {
            a.free(self.path);
        }
    };
}

test "native screenshot preference creates absent file and preserves unrelated data" {
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const path = try std.fs.path.join(a, &.{ root, "sub/config.toml" });
    defer a.free(path);
    const Owner = struct {
        value: ?bool = null,
        failure: ?anyerror = null,
        pub fn capturePreferenceSaved(self: *@This(), enabled: bool, failure: ?anyerror) void {
            self.failure = failure;
            if (failure == null) self.value = enabled;
        }
    };
    var owner: Owner = .{};
    var first = Task(Owner){ .path = try a.dupe(u8, path), .enabled = false };
    defer first.deinit();
    first.run(io);
    first.complete(&owner);
    try std.testing.expectEqual(@as(?bool, false), owner.value);
    try temp.dir.writeFile(io, .{ .sub_path = "sub/config.toml", .data = "# keep me\n[compositor]\nfiles_folders_first = false\nscreenshot_save_to_disk = false\n" });
    var next = Task(Owner){ .path = try a.dupe(u8, path), .enabled = true };
    defer next.deinit();
    next.run(io);
    next.complete(&owner);
    try std.testing.expectEqual(@as(?bool, true), owner.value);
    const bytes = try temp.dir.readFileAlloc(io, "sub/config.toml", a, .limited(4096));
    defer a.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "# keep me") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "files_folders_first = false") != null);
    var invalid = Task(Owner){ .path = try a.dupe(u8, root), .enabled = false };
    defer invalid.deinit();
    invalid.run(io);
    invalid.complete(&owner);
    try std.testing.expect(owner.failure != null and owner.value.?);
}

test "native screenshot preference worker publishes only through owner callback" {
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const Owner = struct {
        value: ?bool = null,
        failure: ?anyerror = null,
        pub fn capturePreferenceSaved(self: *@This(), enabled: bool, failure: ?anyerror) void {
            self.failure = failure;
            if (failure == null) self.value = enabled;
        }
    };
    var owner: Owner = .{};
    const server = try @import("wayland").server.wl.Server.create();
    defer server.destroy();
    const loop = server.getEventLoop();
    const disk = try @import("config_runtime/disk_lane.zig").For(Owner).createWith(&owner, io, loop);
    defer disk.destroy();
    const path = try std.fs.path.join(a, &.{ root, "config.toml" });
    disk.submit(Task(Owner), .{ .path = path, .enabled = false }) catch |err| {
        a.free(path);
        return err;
    };
    try std.testing.expect(owner.value == null);
    var attempts: usize = 0;
    while (owner.value == null and owner.failure == null and attempts < 100) : (attempts += 1) try loop.dispatch(25);
    try std.testing.expectEqual(@as(?bool, false), owner.value);
}
