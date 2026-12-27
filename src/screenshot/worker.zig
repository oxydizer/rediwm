const std = @import("std");
const platform = @import("platform");
const posix = std.posix;
const c = std.posix.system;
const wl = @import("wayland").server.wl;

const encode = @import("encode.zig");
const protocol = @import("../ipc/protocol.zig");
const destination = @import("../capture/destination.zig");

pub const AutoDestination = struct { io: std.Io, env: std.process.Environ, epoch_sec: i64 };

pub const Job = struct {
    job_id: u64,
    client_id: ?u64 = null,
    request_id: ?protocol.RequestId = null,
    width: u32,
    height: u32,
    output_name: []const u8,
    capture_mode: []const u8,
    frame_seq: u64,
    path: ?[]const u8,
    /// `path` is the shared default-destination *base*: publishing suffixes
    /// around collisions and reports the actual path in the result.
    auto_path: bool = false,
    /// Native host defers directory lookup and creation to this worker.
    destination_request: ?AutoDestination = null,
    pixels: []u32,
    crop_applied: ?protocol.RectData = null,
    // The receiver can bound base64 allocation below the shared hard cap.
    max_inline_bytes: ?usize = null,
};

pub const Result = struct {
    job_id: u64,
    client_id: ?u64 = null,
    request_id: ?protocol.RequestId = null,
    width: u32,
    height: u32,
    output_name: []const u8,
    capture_mode: []const u8,
    frame_seq: u64,
    crop_applied: ?protocol.RectData = null,
    path: ?[]const u8 = null,
    data: ?[]const u8 = null,
    png: ?[]const u8 = null,
    err_msg: ?[]const u8 = null,

    pub fn deinit(self: *Result, allocator: std.mem.Allocator) void {
        allocator.free(self.output_name);
        allocator.free(self.capture_mode);
        if (self.path) |path| allocator.free(path);
        if (self.data) |owned| allocator.free(owned);
        if (self.png) |png| allocator.free(png);
        if (self.err_msg) |err_msg| allocator.free(err_msg);
    }
};

pub const WorkerPool = struct {
    pub const max_jobs = 2;
    // Main-thread count, from handoff to delivery of the completed result.
    outstanding: usize = 0,
    job_slots: [max_jobs]Job = undefined,
    result_slots: [max_jobs]Result = undefined,
    allocator: std.mem.Allocator,
    eventfd: posix.fd_t,
    event_source: ?*wl.EventSource = null,
    mutex: c.pthread_mutex_t = c.PTHREAD_MUTEX_INITIALIZER,
    cond: c.pthread_cond_t = c.PTHREAD_COND_INITIALIZER,
    job_queue: std.ArrayList(Job),
    result_queue: std.ArrayList(Result),
    running: bool = true,
    threads: [max_jobs]std.Thread = undefined,
    thread_count: usize = 0,
    completion: Completion,

    const Completion = union(enum) {
        plain: *const fn (Result) void,
        contextual: struct { owner: *anyopaque, callback: *const fn (*anyopaque, Result) void },
    };

    pub fn init(
        allocator: std.mem.Allocator,
        event_loop: *wl.EventLoop,
        on_complete: *const fn (res: Result) void,
    ) !*WorkerPool {
        return initInternal(allocator, event_loop, .{ .plain = on_complete }, max_jobs);
    }

    // One native interactive capture at a time. The owning host can retire
    // its idle pool after completion without starting permanent threads.
    pub fn initWithContext(allocator: std.mem.Allocator, event_loop: *wl.EventLoop, owner: *anyopaque, callback: *const fn (*anyopaque, Result) void) !*WorkerPool {
        return initInternal(allocator, event_loop, .{ .contextual = .{ .owner = owner, .callback = callback } }, 1);
    }

    fn initInternal(allocator: std.mem.Allocator, event_loop: *wl.EventLoop, completion: Completion, thread_count: usize) !*WorkerPool {
        const pool = try allocator.create(WorkerPool);
        errdefer allocator.destroy(pool);

        const efd: posix.fd_t = platform.wake.create() orelse return error.EventFdFailed;
        errdefer _ = c.close(efd);

        pool.* = .{
            .allocator = allocator,
            .eventfd = efd,
            .job_queue = .initBuffer(&pool.job_slots),
            .result_queue = .initBuffer(&pool.result_slots),
            .running = true,
            .completion = completion,
        };

        errdefer pool.destroySync();
        const source = event_loop.addFd(
            *WorkerPool,
            efd,
            .{ .readable = true },
            handleEventFd,
            pool,
        ) catch return error.EventLoopFailed;
        pool.event_source = source;

        errdefer source.remove();
        var started: usize = 0;
        errdefer pool.stopWorkers(pool.threads[0..started]);
        for (pool.threads[0..thread_count]) |*thread| {
            thread.* = try std.Thread.spawn(.{}, workerThreadMain, .{pool});
            started += 1;
        }
        pool.thread_count = started;
        return pool;
    }

    fn lock(pool: *WorkerPool) void {
        _ = c.pthread_mutex_lock(&pool.mutex);
    }
    fn unlock(pool: *WorkerPool) void {
        _ = c.pthread_mutex_unlock(&pool.mutex);
    }
    fn wait(pool: *WorkerPool) void {
        _ = c.pthread_cond_wait(&pool.cond, &pool.mutex);
    }
    fn signal(pool: *WorkerPool) void {
        _ = c.pthread_cond_signal(&pool.cond);
    }
    fn broadcast(pool: *WorkerPool) void {
        _ = c.pthread_cond_broadcast(&pool.cond);
    }

    fn stopWorkers(pool: *WorkerPool, threads: []std.Thread) void {
        pool.lock();
        pool.running = false;
        pool.broadcast();
        pool.unlock();

        for (threads) |thread| thread.join();
    }

    fn destroySync(pool: *WorkerPool) void {
        _ = c.pthread_cond_destroy(&pool.cond);
        _ = c.pthread_mutex_destroy(&pool.mutex);
    }

    pub fn deinit(pool: *WorkerPool) void {
        pool.stopWorkers(pool.threads[0..pool.thread_count]);

        if (pool.event_source) |source| {
            source.remove();
        }
        _ = c.close(pool.eventfd);

        pool.lock();
        for (pool.job_queue.items) |*job| {
            pool.allocator.free(job.output_name);
            pool.allocator.free(job.capture_mode);
            if (job.path) |path| pool.allocator.free(path);
            pool.allocator.free(job.pixels);
        }

        for (pool.result_queue.items) |*res| {
            res.deinit(pool.allocator);
        }
        pool.unlock();
        pool.destroySync();
        pool.allocator.destroy(pool);
    }

    pub fn enqueue(pool: *WorkerPool, job: Job) !void {
        pool.lock();
        defer pool.unlock();

        if (pool.outstanding == max_jobs) return error.Busy;
        pool.outstanding += 1;
        pool.job_queue.appendAssumeCapacity(job);
        pool.signal();
    }

    fn workerThreadMain(pool: *WorkerPool) void {
        while (true) {
            pool.lock();
            while (pool.running and pool.job_queue.items.len == 0) {
                pool.wait();
            }
            if (!pool.running and pool.job_queue.items.len == 0) {
                pool.unlock();
                break;
            }
            const job = pool.job_queue.orderedRemove(0);
            pool.unlock();

            const res = processJob(pool.allocator, job);

            pool.lock();
            pool.result_queue.appendAssumeCapacity(res);
            pool.unlock();

            // Notify event loop
            const val: u64 = 1;
            _ = c.write(pool.eventfd, std.mem.asBytes(&val), @sizeOf(u64));
        }
    }

    fn processJob(allocator: std.mem.Allocator, original: Job) Result {
        var job = original;
        if (job.destination_request) |request| {
            std.debug.assert(job.path == null and !job.auto_path);
            job.path = destination.defaultDestination(allocator, request.io, request.env, destination.screenshot, request.epoch_sec) catch |err| {
                allocator.free(job.pixels);
                return .{
                    .job_id = job.job_id,
                    .client_id = job.client_id,
                    .request_id = job.request_id,
                    .width = job.width,
                    .height = job.height,
                    .output_name = job.output_name,
                    .capture_mode = job.capture_mode,
                    .frame_seq = job.frame_seq,
                    .crop_applied = job.crop_applied,
                    .err_msg = std.fmt.allocPrint(allocator, "CaptureFailed: could not prepare screenshot destination ({s})", .{@errorName(err)}) catch null,
                };
            };
            job.auto_path = true;
        }
        const result = processJobInner(allocator, job);
        // The base of an auto destination is consumed by the published path
        // in the result; an explicit path's ownership only moves on success.
        if (job.auto_path) {
            if (job.path) |base| allocator.free(base);
        } else if (result.path == null) {
            if (job.path) |path| allocator.free(path);
        }
        return result;
    }

    fn processJobInner(allocator: std.mem.Allocator, job: Job) Result {
        defer allocator.free(job.pixels);

        const png_bytes = encode.encodePng(
            allocator,
            job.width,
            job.height,
            job.pixels,
            job.width,
        ) catch |err| {
            const msg = std.fmt.allocPrint(allocator, "CaptureFailed: PNG encoding failed ({s})", .{@errorName(err)}) catch null;
            return .{
                .job_id = job.job_id,
                .client_id = job.client_id,
                .request_id = job.request_id,
                .width = job.width,
                .height = job.height,
                .output_name = job.output_name,
                .capture_mode = job.capture_mode,
                .frame_seq = job.frame_seq,
                .crop_applied = job.crop_applied,
                .err_msg = msg,
            };
        };
        var owns_png = true;
        defer if (owns_png) allocator.free(png_bytes);

        if (png_bytes.len > 64 * 1024 * 1024) {
            const msg = std.fmt.allocPrint(allocator, "CaptureFailed: encoded PNG exceeds 64 MiB limit", .{}) catch null;
            return .{
                .job_id = job.job_id,
                .client_id = job.client_id,
                .request_id = job.request_id,
                .width = job.width,
                .height = job.height,
                .output_name = job.output_name,
                .capture_mode = job.capture_mode,
                .frame_seq = job.frame_seq,
                .crop_applied = job.crop_applied,
                .err_msg = msg,
            };
        }

        if (job.path) |dest_path| {
            if (job.auto_path) {
                // The shared default destination: publish onto the first
                // free candidate and report where the capture really landed.
                const published = @import("save.zig").writePngAuto(allocator, dest_path, png_bytes) catch |err| {
                    const msg = std.fmt.allocPrint(allocator, "CaptureFailed: could not save {s}: {s}", .{ dest_path, @errorName(err) }) catch null;
                    return .{
                        .job_id = job.job_id,
                        .client_id = job.client_id,
                        .request_id = job.request_id,
                        .width = job.width,
                        .height = job.height,
                        .output_name = job.output_name,
                        .capture_mode = job.capture_mode,
                        .frame_seq = job.frame_seq,
                        .crop_applied = job.crop_applied,
                        .err_msg = msg,
                    };
                };
                return .{
                    .job_id = job.job_id,
                    .client_id = job.client_id,
                    .request_id = job.request_id,
                    .width = job.width,
                    .height = job.height,
                    .output_name = job.output_name,
                    .capture_mode = job.capture_mode,
                    .frame_seq = job.frame_seq,
                    .crop_applied = job.crop_applied,
                    .path = published,
                    .data = null,
                    .png = if (job.client_id == null) allocator.dupe(u8, png_bytes) catch null else null,
                };
            }
            // Write PNG to file
            @import("save.zig").writePngFile(dest_path, png_bytes) catch |err| {
                const msg = std.fmt.allocPrint(allocator, "CaptureFailed: could not save {s}: {s}", .{ dest_path, @errorName(err) }) catch null;
                return .{
                    .job_id = job.job_id,
                    .client_id = job.client_id,
                    .request_id = job.request_id,
                    .width = job.width,
                    .height = job.height,
                    .output_name = job.output_name,
                    .capture_mode = job.capture_mode,
                    .frame_seq = job.frame_seq,
                    .crop_applied = job.crop_applied,
                    .err_msg = msg,
                };
            };
            return .{
                .job_id = job.job_id,
                .client_id = job.client_id,
                .request_id = job.request_id,
                .width = job.width,
                .height = job.height,
                .output_name = job.output_name,
                .capture_mode = job.capture_mode,
                .frame_seq = job.frame_seq,
                .crop_applied = job.crop_applied,
                .path = dest_path,
                .data = null,
                .png = if (job.client_id == null) allocator.dupe(u8, png_bytes) catch null else null,
            };
        } else {
            if (job.client_id == null) {
                // Clipboard-only interactive capture: publish the owned PNG
                // directly, without allocating IPC base64 or touching disk.
                owns_png = false;
                return .{
                    .job_id = job.job_id,
                    .width = job.width,
                    .height = job.height,
                    .output_name = job.output_name,
                    .capture_mode = job.capture_mode,
                    .frame_seq = job.frame_seq,
                    .crop_applied = job.crop_applied,
                    .png = png_bytes,
                };
            }
            // A bounded private receiver must not allocate an oversized
            // base64 string just to reject it on its main thread.
            if (job.max_inline_bytes) |limit| if (std.base64.standard.Encoder.calcSize(png_bytes.len) > limit) {
                return .{
                    .job_id = job.job_id,
                    .client_id = job.client_id,
                    .request_id = job.request_id,
                    .width = job.width,
                    .height = job.height,
                    .output_name = job.output_name,
                    .capture_mode = job.capture_mode,
                    .frame_seq = job.frame_seq,
                    .crop_applied = job.crop_applied,
                    .err_msg = allocator.dupe(u8, "CaptureTooLarge: use an explicit path") catch null,
                };
            };
            // Encode base64
            const base64_str = encode.encodeBase64(allocator, png_bytes) catch |err| {
                const msg = std.fmt.allocPrint(allocator, "CaptureFailed: base64 encoding failed ({s})", .{@errorName(err)}) catch null;
                return .{
                    .job_id = job.job_id,
                    .client_id = job.client_id,
                    .request_id = job.request_id,
                    .width = job.width,
                    .height = job.height,
                    .output_name = job.output_name,
                    .capture_mode = job.capture_mode,
                    .frame_seq = job.frame_seq,
                    .crop_applied = job.crop_applied,
                    .err_msg = msg,
                };
            };

            if (base64_str.len > 96 * 1024 * 1024) {
                allocator.free(base64_str);
                const msg = std.fmt.allocPrint(allocator, "CaptureFailed: base64 payload exceeds 96 MiB limit", .{}) catch null;
                return .{
                    .job_id = job.job_id,
                    .client_id = job.client_id,
                    .request_id = job.request_id,
                    .width = job.width,
                    .height = job.height,
                    .output_name = job.output_name,
                    .capture_mode = job.capture_mode,
                    .frame_seq = job.frame_seq,
                    .crop_applied = job.crop_applied,
                    .err_msg = msg,
                };
            }

            return .{
                .job_id = job.job_id,
                .client_id = job.client_id,
                .request_id = job.request_id,
                .width = job.width,
                .height = job.height,
                .output_name = job.output_name,
                .capture_mode = job.capture_mode,
                .frame_seq = job.frame_seq,
                .crop_applied = job.crop_applied,
                .path = null,
                .data = base64_str,
            };
        }
    }
};

fn handleEventFd(fd: c_int, mask: wl.EventMask, pool: *WorkerPool) c_int {
    _ = mask;
    var buf: [8]u8 = undefined;
    _ = c.read(fd, &buf, buf.len);

    while (true) {
        pool.lock();
        if (pool.result_queue.items.len == 0) {
            pool.unlock();
            break;
        }
        var res = pool.result_queue.orderedRemove(0);
        pool.outstanding -= 1;
        pool.unlock();

        switch (pool.completion) {
            .plain => |callback| callback(res),
            .contextual => |context| context.callback(context.owner, res),
        }
        res.deinit(pool.allocator);
    }
    return 0;
}

// Exercise the exact worker used by both compositors, without a display or
// a real clipboard. The fixture only writes inside its disposable HOME.
test "native screenshot worker saves the actual PNG and clipboard-only does not create a destination" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(home);
    const home_entry = try std.fmt.allocPrintSentinel(a, "HOME={s}", .{home}, 0);
    defer a.free(home_entry);
    const config_entry = try std.fmt.allocPrintSentinel(a, "XDG_CONFIG_HOME={s}/config", .{home}, 0);
    defer a.free(config_entry);
    const env_entries = [_:null]?[*:0]const u8{ home_entry.ptr, config_entry.ptr };
    const env: std.process.Environ = .{ .block = .{ .slice = env_entries[0..2 :null] } };
    for ([_]bool{ false, true }) |save| {
        const pixels = try a.dupe(u32, &.{0xffab3412});
        const name = try a.dupe(u8, "NATIVE-1");
        const mode = try a.dupe(u8, "output");
        var result = WorkerPool.processJob(a, .{
            .job_id = 1,
            .width = 1,
            .height = 1,
            .output_name = name,
            .capture_mode = mode,
            .frame_seq = 1,
            .path = null,
            .pixels = pixels,
            .destination_request = if (save) .{ .io = t.io, .env = env, .epoch_sec = 1704067200 } else null,
        });
        defer result.deinit(a);
        try t.expect(result.err_msg == null and result.png != null);
        try t.expect(std.mem.startsWith(u8, result.png.?, "\x89PNG\r\n\x1a\n"));
        if (save) {
            const actual = result.path orelse return error.NoPublishedFile;
            try t.expect(std.mem.startsWith(u8, actual, home));
            const bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, actual, a, .limited(4096));
            defer a.free(bytes);
            try t.expectEqualSlices(u8, result.png.?, bytes);
        } else {
            try t.expect(result.path == null);
            try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "Pictures", .{}));
        }
    }
}

test "native screenshot worker calls the context owner exactly once" {
    const t = std.testing;
    const Fixture = struct {
        calls: usize = 0,
        png: bool = false,
        fn complete(raw: *anyopaque, result: Result) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            self.png = result.png != null and result.path == null;
        }
    };
    const loop = try wl.EventLoop.create();
    defer loop.destroy();
    var fixture: Fixture = .{};
    const pool = try WorkerPool.initWithContext(t.allocator, loop, &fixture, Fixture.complete);
    defer pool.deinit();
    try pool.enqueue(.{ .job_id = 1, .width = 1, .height = 1, .output_name = try t.allocator.dupe(u8, "NATIVE-1"), .capture_mode = try t.allocator.dupe(u8, "output"), .frame_seq = 1, .path = null, .pixels = try t.allocator.dupe(u32, &.{0xffaabbcc}) });
    for (0..10) |_| {
        if (fixture.calls != 0) break;
        try loop.dispatch(100);
    }
    try t.expectEqual(@as(usize, 1), fixture.calls);
    try t.expect(fixture.png);
    try t.expectEqual(@as(usize, 0), pool.outstanding);
}

test "native read IPC screenshot worker caps base64 before allocation" {
    const t = std.testing;
    const a = t.allocator;
    var result = WorkerPool.processJob(a, .{
        .job_id = 1,
        .client_id = 5,
        .width = 1,
        .height = 1,
        .output_name = try a.dupe(u8, "NATIVE-1"),
        .capture_mode = try a.dupe(u8, "output"),
        .frame_seq = 7,
        .path = null,
        .pixels = try a.dupe(u32, &.{0xffaabbcc}),
        .max_inline_bytes = 1,
    });
    defer result.deinit(a);
    try t.expect(result.data == null and result.png == null and result.err_msg != null);
    try t.expectEqualStrings("CaptureTooLarge: use an explicit path", result.err_msg.?);
}
