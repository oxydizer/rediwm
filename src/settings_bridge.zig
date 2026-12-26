//! Optional GTK compatibility process. Only the helper links GSettings.
//! Keep proxy URLs and bypass lists off the command line.
const std = @import("std");
const platform = @import("platform");
const proxy = @import("network/proxy.zig");
const a = std.heap.c_allocator;
const helper_name = "rediwm-gsettings";
pub const limit = 16384;

pub fn decode(arena: std.mem.Allocator, bytes: []const u8) !proxy.Config {
    const config = try std.json.parseFromSliceLeaky(proxy.Config, arena, bytes, .{});
    inline for (.{ config.http.host, config.https.host, config.socks.host, config.ignore, config.pac }) |field| {
        if (field.len > field.bytes.len or std.mem.indexOfScalar(u8, field.slice(), 0) != null) return error.InvalidProxy;
    }
    return config;
}

fn run(arena: std.mem.Allocator, io: std.Io, args: []const []const u8) ![]const u8 {
    var path: [platform.exe.max_path]u8 = undefined;
    const argv = try arena.alloc([]const u8, args.len + 1);
    argv[0] = platform.exe.sibling(&path, helper_name) orelse return error.FileNotFound;
    @memcpy(argv[1..], args);
    const result = try std.process.run(arena, io, .{ .argv = argv, .stdout_limit = .limited(limit), .stderr_limit = .limited(4096), .timeout = .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } } });
    if (result.term != .exited or result.term.exited != 0) return error.SettingsFailed;
    return result.stdout;
}
pub fn apply(io: std.Io, home: []const u8, border: bool) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    _ = run(arena.allocator(), io, &.{ home, if (border) "border" else "buttons" }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
}
pub fn read(io: std.Io) ?proxy.Config {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const bytes = run(arena.allocator(), io, &.{"read-proxy"}) catch return null;
    return decode(arena.allocator(), bytes) catch null;
}
fn write(config: proxy.Config) !void {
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
    var child = try std.process.spawn(io, .{ .argv = &.{ helper, "write-proxy" }, .environ_map = &map, .stdin = .pipe });
    errdefer child.kill(io);
    try child.stdin.?.writeStreamingAll(io, bytes);
    child.stdin.?.close(io);
    child.stdin = null;
    const term = try child.wait(io);
    if (term != .exited or term.exited != 0) return error.SettingsFailed;
}
fn work(config: proxy.Config, done: std.posix.fd_t) void {
    write(config) catch |err| std.log.warn("could not update system proxy: {}", .{err});
    platform.wake.signal(done);
}
/// Signals `done` once the setting is stored, or could not be.
pub fn writeAsync(config: proxy.Config, done: std.posix.fd_t) !void {
    const thread = try std.Thread.spawn(.{}, work, .{ config, done });
    thread.detach();
}
