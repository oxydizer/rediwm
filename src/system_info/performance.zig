const std = @import("std");
const c = @import("c");
const platform = @import("platform");
const now = platform.clock.monotonicNs;
const Context = @import("context.zig");
const protocol = @import("protocol.zig");
const Text = Context.Text;
const row = Context.row;
const mib = 1 << 20;
const storage_mib = 32;
const side = 1024;
extern fn rediwm_info_gpu_start(size: c_int) ?[*:0]const u8;
extern fn rediwm_info_gpu_clear(intensity: f32) c_int;

fn speed(count: u64, elapsed: u64) f64 {
    return @as(f64, @floatFromInt(count)) * std.time.ns_per_s / @as(f64, @floatFromInt(@max(elapsed, 1)));
}

fn gpu(ctx: Context) !Text {
    const renderer = std.mem.span(rediwm_info_gpu_start(side) orelse return Context.unknown);
    const kind = @import("desktop.zig").acceleration("gles2", renderer, null);
    if (std.mem.eql(u8, kind, "Software")) return "Software EGL device. GPU test skipped.";
    const start = now();
    var clears: u64 = 0;
    while (now() -| start < std.time.ns_per_s) : (clears += 1) {
        if (rediwm_info_gpu_clear(@as(f32, @floatFromInt(clears % 255)) / 255) == 0) return Context.unknown;
    }
    return ctx.fmt("{d:.0} clears/s · {d} × {d} offscreen EGL", .{ speed(clears, now() -| start), side, side });
}

fn cpu(ctx: Context) !Text {
    const bytes = try ctx.a.alloc(u8, mib);
    ctx.io.random(bytes);
    var checksum = std.hash.Crc32.init();
    const start = now();
    var count: u64 = 0;
    while (now() -| start < std.time.ns_per_s) : (count += 1) checksum.update(bytes);
    std.mem.doNotOptimizeAway(checksum.final());
    return ctx.fmt("{d:.0} MiB/s · single-thread CRC32", .{speed(count, now() -| start)});
}

fn storage(ctx: Context) !Text {
    const cache = ctx.env.getPosix("XDG_CACHE_HOME") orelse "";
    const root = if (std.fs.path.isAbsolute(cache)) cache else try std.fs.path.join(ctx.a, &.{ ctx.env.getPosix("HOME") orelse return error.NoHome, ".cache" });
    if (!std.fs.path.isAbsolute(root)) return error.NoHome;
    try std.Io.Dir.cwd().createDirPath(ctx.io, root);
    const path = try std.fmt.allocPrintSentinel(ctx.a, "{s}/rediwm-speed-XXXXXX", .{root}, 0);
    const fd = c.mkstemp(path.ptr);
    if (fd < 0) return error.CreateFailed;
    defer _ = c.close(fd);
    // Unlink before writing so even SIGKILL leaves no benchmark data behind.
    if (c.unlink(path.ptr) != 0) return error.UnlinkFailed;
    const bytes = try ctx.a.alloc(u8, mib);
    ctx.io.random(bytes);
    const start = now();
    for (0..storage_mib) |_| try platform.fs.writeAll(fd, bytes);
    if (c.fsync(fd) != 0) return error.SyncFailed;
    const write_speed = speed(storage_mib, now() -| start);
    if (@hasDecl(c, "posix_fadvise")) _ = c.posix_fadvise(fd, 0, 0, c.POSIX_FADV_DONTNEED);
    if (c.lseek(fd, 0, c.SEEK_SET) < 0) return error.SeekFailed;
    const read_start = now();
    var total: usize = 0;
    while (total < storage_mib * mib) {
        const got = c.read(fd, bytes.ptr, bytes.len);
        if (got < 0 and std.posix.errno(got) == .INTR) continue;
        if (got <= 0) return error.ReadFailed;
        total += @intCast(got);
    }
    return ctx.fmt("{d:.0} MiB/s read · {d:.0} MiB/s write (filesystem)", .{ speed(storage_mib, now() -| read_start), write_speed });
}

pub fn run(ctx: *Context, reply: *protocol.Reply) void {
    const action = ctx.request.action;
    const result = switch (action) {
        .gpu => gpu(ctx.*),
        .cpu => cpu(ctx.*),
        .storage => storage(ctx.*),
        else => return,
    } catch Context.unknown;
    reply.benchmark = result;
    ctx.request.benchmarks[@backingInt(action) - @backingInt(protocol.Action.cpu)] = result;
}

fn sample(ctx: Context, value: protocol.Sample) !Text {
    if (value.samples == 0) return "No samples";
    return ctx.fmt("{d:.2} ms · {d} samples", .{ value.avg_ms, value.samples });
}

pub fn frames(ctx: Context) !protocol.Group {
    const request = ctx.request;
    return ctx.group("Compositor performance", &.{
        row("Average CPU frame", try sample(ctx, request.cpu_frame)),
        row("Average GPU render", try sample(ctx, request.gpu_elapsed)),
        row("Frame interval", if (request.timing.frame_time_ms > 0) try ctx.fmt("{d:.2} ms", .{request.timing.frame_time_ms}) else ""),
        row("Missed frames", if (request.timing.missed_frames) |missed| try ctx.fmt("{d}", .{missed}) else ""),
    });
}

// Only dates are allowed through. In particular, never include journal boot IDs.
fn date(bytes: Text) ?Text {
    const shape = "0000-00-00 00:00:00";
    if (bytes.len < shape.len) return null;
    for (shape, bytes[0..shape.len]) |expected, char| {
        if (if (expected == '0') !std.ascii.isDigit(char) else char != expected) return null;
    }
    return bytes[0..shape.len];
}

fn history(ctx: Context, data: Text) !protocol.Group {
    var rows: Context.Rows = .empty;
    var lines = std.mem.tokenizeScalar(u8, data, '\n');
    while (lines.next()) |line| {
        var first: ?Text = null;
        var last: ?Text = null;
        for (line, 0..) |char, index| {
            if (!std.ascii.isDigit(char)) continue;
            const stamp = date(line[index..]) orelse continue;
            if (first == null) first = stamp else last = stamp;
        }
        if (first) |start| {
            const value = if (last) |end| try ctx.fmt("{s} – {s}", .{ start, end }) else start;
            try rows.append(ctx.a, row("Boot", value));
        }
    }
    if (rows.items.len == 0) try rows.append(ctx.a, row("Journal", ""));
    return .{ .title = "Boot history", .rows = rows.items[rows.items.len -| 8..] };
}

pub fn collect(ctx: Context) ![]const protocol.Group {
    var scores: Context.Rows = .empty;
    for ([_]Text{ "CPU", "GPU", "Storage" }, ctx.request.benchmarks) |label, value| {
        try scores.append(ctx.a, row(label, if (value.len == 0) "Not run" else value));
    }
    return ctx.a.dupe(protocol.Group, &.{
        try frames(ctx),
        try ctx.group("Benchmarks", scores.items),
        try history(ctx, try ctx.run("journalctl", &.{ "--list-boots", "--no-pager", "-n", "8" })),
    });
}

test "boot history omits identifiers and unrelated text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx: Context = undefined;
    ctx.a = arena.allocator();
    const result = try history(ctx, "0 private-boot-id 2026-01-01 01:00:00 - 2026-01-01 03:00:00 private");
    try std.testing.expectEqualStrings("2026-01-01 01:00:00 – 2026-01-01 03:00:00", result.rows[0].value);
}
