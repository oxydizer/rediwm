//! Optional GTK compatibility process. Only the helper links GSettings.
//! Keep proxy URLs and bypass lists off the command line.
const std = @import("std");
const platform = @import("platform");
const proxy = @import("network/proxy.zig");
const a = std.heap.c_allocator;
const helper_name = "rediwm-gsettings";
pub const limit = 16384;
/// The helper ends itself after this, also when nobody waits for it any more.
pub const helper_seconds = 2;
/// Reading back what it stored.
const read_seconds = 1;
/// One value and the one applied after it, at the longest. Settings waits this
/// long before it is gone (`Host.finishSaves`).
pub const save_seconds = 2 * (helper_seconds + read_seconds);

pub fn decode(arena: std.mem.Allocator, bytes: []const u8) !proxy.Config {
    const config = try std.json.parseFromSliceLeaky(proxy.Config, arena, bytes, .{});
    inline for (.{ config.http.host, config.https.host, config.socks.host, config.ignore, config.pac }) |field| {
        if (field.len > field.bytes.len or std.mem.indexOfScalar(u8, field.slice(), 0) != null) return error.InvalidProxy;
    }
    return config;
}

fn run(arena: std.mem.Allocator, io: std.Io, env: ?*const std.process.Environ.Map, seconds: i64, args: []const []const u8) ![]const u8 {
    var path: [platform.exe.max_path]u8 = undefined;
    const argv = try arena.alloc([]const u8, args.len + 1);
    argv[0] = platform.exe.sibling(&path, helper_name) orelse return error.FileNotFound;
    @memcpy(argv[1..], args);
    const result = try std.process.run(arena, io, .{ .argv = argv, .environ_map = env, .stdout_limit = .limited(limit), .stderr_limit = .limited(4096), .timeout = .{ .duration = .{ .raw = .fromSeconds(seconds), .clock = .awake } } });
    if (result.term != .exited or result.term.exited != 0) return error.SettingsFailed;
    return result.stdout;
}
pub fn apply(io: std.Io, home: []const u8, border: bool) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    _ = run(arena.allocator(), io, null, 3, &.{ home, if (border) "border" else "buttons" }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
}
pub fn read(io: std.Io) ?proxy.Config {
    return load(io) catch null;
}
/// Null when there is nothing to read from: no helper, or no schemas. An
/// error says nothing about the setting, which may well be the old one.
pub fn load(io: std.Io) !?proxy.Config {
    return loadWith(io, null, 3);
}
fn loadWith(io: std.Io, env: ?*const std.process.Environ.Map, seconds: i64) !?proxy.Config {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const bytes = run(arena.allocator(), io, env, seconds, &.{"read-proxy"}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (std.mem.trim(u8, bytes, " \n").len == 0) return null;
    return try decode(arena.allocator(), bytes);
}
fn write(config: proxy.Config, applied: u64) !void {
    var threaded: std.Io.Threaded = .init_single_threaded;
    threaded.allocator = a;
    const env: std.process.Environ = .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
    var map = try env.createMap(a);
    defer map.deinit();
    const io = threaded.io();
    const bytes = try std.json.Stringify.valueAlloc(a, config, .{});
    defer a.free(bytes);
    var path: [platform.exe.max_path]u8 = undefined;
    const helper = platform.exe.sibling(&path, helper_name) orelse return error.FileNotFound;
    var order: [24]u8 = undefined;
    var child = try std.process.spawn(io, .{ .argv = &.{ helper, "write-proxy", try std.fmt.bufPrint(&order, "{d}", .{applied}) }, .environ_map = &map, .stdin = .pipe });
    errdefer child.kill(io);
    try child.stdin.?.writeStreamingAll(io, bytes);
    child.stdin.?.close(io);
    child.stdin = null;
    const term = try child.wait(io);
    if (term != .exited or term.exited != 0) return error.SettingsFailed;
    // Some backends lose a write without a word, for example to a read-only
    // file. Only a new process sees what is really there.
    const saved = try loadWith(io, &map, read_seconds) orelse return error.SettingsFailed;
    if (!proxy.same(&config, &saved)) return error.NotStored;
}
/// Whether the last write worked. Not with its owner, which can be gone
/// before a write is over.
var written: std.atomic.Value(bool) = .init(false);
fn work(config: proxy.Config, applied: u64, done: std.posix.fd_t) void {
    const ok = if (write(config, applied)) true else |err| failed: {
        std.log.warn("could not update system proxy: {}", .{err});
        break :failed false;
    };
    written.store(ok, .release);
    platform.wake.signal(done);
}
/// After the signal of `writeAsync`.
pub fn stored() bool {
    return written.load(.acquire);
}
/// Signals `done` once the setting is stored, or could not be; the helper
/// takes `helper_seconds` at most. One at a time. `applied`: the monotonic time
/// of the click. The helper drops a value older than the last one it stored,
/// also one from another Settings process.
pub fn writeAsync(config: proxy.Config, applied: u64, done: std.posix.fd_t) !void {
    const thread = try std.Thread.spawn(.{}, work, .{ config, applied, done });
    thread.detach();
}
