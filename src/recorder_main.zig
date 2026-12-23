//! rediwm-recorder: capture a monitor, region or window to a local MP4.
const std = @import("std");
const c = @import("c");
const capture = @import("recorder/capture.zig");
const destination = @import("capture/destination.zig");

const usage =
    \\rediwm-recorder is launched by RediWM's screen recording shortcut (Ctrl+Shift+R).
    \\rediwm-recorder --managed <output> <path> [x y w h scale] [--auto-destination]
    \\rediwm-recorder --managed-window <identifier> <path> [--auto-destination]
    \\
;

var stop_fd: std.atomic.Value(c_int) = .init(-1);

pub fn main(init: std.process.Init.Minimal) !void {
    var args = init.args.vector[1..];
    if (args.len == 1 and std.mem.eql(u8, std.mem.span(args[0]), "--help")) {
        std.debug.print("{s}", .{usage});
        return;
    }
    // With `--auto-destination` (always last) the path is the compositor's
    // default capture base: publication suffixes around collisions and the
    // actual destination is reported on stdout. Without it the path is the
    // exact destination, and a collision fails the recording.
    const auto_destination = args.len > 0 and std.mem.eql(u8, std.mem.span(args[args.len - 1]), "--auto-destination");
    if (auto_destination) args = args[0 .. args.len - 1];
    const window = args.len == 3 and std.mem.eql(u8, std.mem.span(args[0]), "--managed-window");
    if (!window and ((args.len != 3 and args.len != 8) or !std.mem.eql(u8, std.mem.span(args[0]), "--managed"))) {
        std.debug.print("{s}", .{usage});
        return error.InvalidArguments;
    }
    const values = args[1..];
    const region: ?capture.Region = if (values.len == 7) try parseRegion(values[2..][0..5]) else null;

    // Signal delivery can land on an FFmpeg worker. Wake the Wayland poll
    // loop via a nonblocking pipe, even if the screen has been still for hours.
    var signals: [2]c_int = undefined;
    if (c.pipe2(&signals, c.O_NONBLOCK | c.O_CLOEXEC) != 0) return error.PipeFailed;
    defer {
        stop_fd.store(-1, .monotonic);
        _ = c.close(signals[0]);
        _ = c.close(signals[1]);
    }
    stop_fd.store(signals[1], .monotonic);
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = stop },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.INT, &action, null);
    std.posix.sigaction(.TERM, &action, null);

    const published = capture.run(if (window) .{ .window = std.mem.span(values[0]) } else .{ .output = std.mem.span(values[0]) }, std.mem.span(values[1]), region, c.STDIN_FILENO, signals[0], auto_destination) catch |err| {
        // A failed capture removed its staging file and touched no
        // destination name; nothing else needs cleaning up.
        std.log.warn("recording failed: {s}", .{@errorName(err)});
        return err;
    };
    defer std.heap.c_allocator.free(published);
    // One line on stdout — where the recording actually lives, collision
    // suffix included. The compositor reads it after this process exits;
    // stdout is this protocol and nothing else.
    var line: [destination.max_path + 1]u8 = undefined;
    const reported = std.fmt.bufPrint(&line, "{s}\n", .{published}) catch {
        std.log.warn("published path too long to report", .{});
        return error.CannotReportRecording;
    };
    var offset: usize = 0;
    while (offset < reported.len) {
        const count = c.write(c.STDOUT_FILENO, reported.ptr + offset, reported.len - offset);
        if (count < 0 and std.posix.errno(count) == .INTR) continue;
        if (count <= 0) {
            std.log.warn("could not report the published recording path", .{});
            return error.CannotReportRecording;
        }
        offset += @intCast(count);
    }
}

fn stop(_: std.posix.SIG) callconv(.c) void {
    const fd = stop_fd.load(.monotonic);
    if (fd >= 0) _ = c.write(fd, &[_]u8{1}, 1);
}

fn parseRegion(values: *const [5][*:0]const u8) !capture.Region {
    var coordinates: [4]u31 = undefined;
    for (values[0..4], &coordinates) |value, *coordinate| {
        coordinate.* = try std.fmt.parseInt(u31, std.mem.span(value), 10);
    }
    const x, const y, const width, const height = coordinates;
    const scale = try std.fmt.parseFloat(f64, std.mem.span(values[4]));
    if (width == 0 or height == 0 or !(scale > 0) or !std.math.isFinite(scale)) return error.InvalidRegion;
    return .{ .x = x, .y = y, .width = width, .height = height, .scale = scale };
}
