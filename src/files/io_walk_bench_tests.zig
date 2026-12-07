//! Opt-in baseline of the existing platform directory reader.
const std = @import("std");
const resources = @import("io_bench_resources.zig");
const c = @import("c_gfx");
const walk = @import("platform").dirwalk;
const nowNs = @import("platform").clock.monotonicNs;
const allocator = std.heap.c_allocator;

const Shape = enum { flat, deep, mixed };
const Counts = struct { files: usize = 0, dirs: usize = 0 };

fn createFiles(fd: c_int, count: usize) !void {
    for (0..count) |i| {
        var buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrintSentinel(&buf, "f{d}", .{i}, 0);
        const file = c.openat(fd, name.ptr, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_NOFOLLOW | c.O_CLOEXEC, @as(c_uint, 0o600));
        if (file < 0) return error.CreateFailed;
        if (c.close(file) != 0) return error.CloseFailed;
    }
}

fn childDir(fd: c_int, name: [*:0]const u8) !c_int {
    if (c.mkdirat(fd, name, 0o700) != 0) return error.CreateFailed;
    const child = c.openat(fd, name, c.O_RDONLY | c.O_DIRECTORY | c.O_NOFOLLOW | c.O_CLOEXEC);
    if (child < 0) return error.OpenFailed;
    return child;
}

fn populate(fd: c_int, shape: Shape, count: usize, depth: usize) !usize {
    switch (shape) {
        .flat => {
            try createFiles(fd, count);
            return 0;
        },
        .deep => {
            if (depth == 0) {
                try createFiles(fd, count);
                return 0;
            }
            const here = count / (depth + 1);
            try createFiles(fd, here);
            const child = try childDir(fd, "d");
            defer _ = c.close(child);
            return 1 + try populate(child, .deep, count - here, depth - 1);
        },
        .mixed => {
            var left = count;
            var dirs: usize = 0;
            while (left > 0) {
                var buf: [64]u8 = undefined;
                const name = try std.fmt.bufPrintSentinel(&buf, "d{d}", .{dirs}, 0);
                const child = try childDir(fd, name.ptr);
                defer _ = c.close(child);
                const n = @min(left, 100);
                try createFiles(child, n);
                left -= n;
                dirs += 1;
            }
            return dirs;
        },
    }
}

fn scan(fd: c_int, shape: Shape, metadata: bool, depth: usize, counts: *Counts) !void {
    if (depth > 64) return error.DepthExceeded;
    var buffer: [8192]u8 align(walk.buffer_align) = undefined;
    var reader = try walk.Reader.init(fd, &buffer);
    defer reader.deinit();
    while (try reader.next()) |name| {
        // Fixture grammar identifies directories without metadata lookup.
        const is_dir = shape != .flat and name[0] == 'd';
        if (metadata) {
            const entry = walk.statAt(fd, name) orelse return error.StatFailed;
            if (entry.kind != (if (is_dir) walk.Kind.directory else walk.Kind.regular)) return error.UnexpectedKind;
        }
        if (is_dir) {
            counts.dirs += 1;
            const child = c.openat(fd, name, c.O_RDONLY | c.O_DIRECTORY | c.O_NOFOLLOW | c.O_CLOEXEC);
            if (child < 0) return error.OpenFailed;
            defer _ = c.close(child);
            try scan(child, shape, metadata, depth + 1, counts);
        } else {
            counts.files += 1;
        }
    }
}

test "files traversal baseline benchmark" {
    var cleanup_failed = false;
    {
        const enabled = c.getenv("REDIWM_RUN_BENCHMARKS") orelse return error.SkipZigTest;
        if (!std.mem.eql(u8, std.mem.span(enabled), "1")) return error.SkipZigTest;
        const base = c.getenv("REDIWM_WALK_BENCH_DIR") orelse return error.ExplicitFixtureParentRequired;
        if (std.mem.span(base).len == 0) return error.InvalidBenchmarkDirectory;
        for ([_]usize{ 1000, 10000, 100000 }) |count| {
            for ([_]Shape{ .flat, .deep, .mixed }) |shape| {
                const root = try std.fmt.allocPrintSentinel(allocator, "{s}/rediwm_walk_XXXXXX", .{std.mem.span(base)}, 0);
                defer allocator.free(root);
                if (c.mkdtemp(root.ptr) == null) return error.CreateFailed;
                defer {
                    removeTree(root) catch |err| {
                        cleanup_failed = true;
                        std.debug.print("BENCH,cleanup_failed,{s},{s}\n", .{ root, @errorName(err) });
                    };
                }
                const setup = nowNs();
                const fd = c.open(root.ptr, c.O_RDONLY | c.O_DIRECTORY | c.O_NOFOLLOW | c.O_CLOEXEC);
                if (fd < 0) return error.OpenFailed;
                const dirs = populate(fd, shape, count, 32) catch |err| {
                    _ = c.close(fd);
                    return err;
                };
                _ = c.close(fd);
                std.debug.print("BENCH,walk_setup,{s},files,{d},dirs,{d},ns,{d}\n", .{ @tagName(shape), count, dirs, nowNs() - setup });
                for (0..3) |round| {
                    for (0..2) |mode| {
                        const metadata = (round + mode) % 2 != 0;
                        const scan_fd = c.open(root.ptr, c.O_RDONLY | c.O_DIRECTORY | c.O_NOFOLLOW | c.O_CLOEXEC);
                        if (scan_fd < 0) return error.OpenFailed;
                        defer _ = c.close(scan_fd);
                        var counts: Counts = .{};
                        const usage_before = try resources.Usage.read();
                        const start = nowNs();
                        try scan(scan_fd, shape, metadata, 0, &counts);
                        const elapsed = nowNs() - start;
                        (try resources.Usage.read()).reportSince(usage_before, @tagName(shape));
                        try std.testing.expectEqual(count, counts.files);
                        try std.testing.expectEqual(dirs, counts.dirs);
                        std.debug.print("BENCH,walk,{s},round,{d},metadata,{},files,{d},dirs,{d},ns,{d}\n", .{ @tagName(shape), round + 1, metadata, counts.files, counts.dirs, elapsed });
                    }
                }
            }
        }
    }
    if (cleanup_failed) return error.BenchmarkCleanupFailed;
}

fn removeTree(path: []const u8) !void {
    const argv = [_][]const u8{ "rm", "-rf", "--", path };
    var child = try std.process.spawn(std.testing.io, .{ .argv = &argv });
    const term = try child.wait(std.testing.io);
    switch (term) {
        .exited => |status| if (status != 0) return error.CleanupFailed,
        else => return error.CleanupInterrupted,
    }
}
