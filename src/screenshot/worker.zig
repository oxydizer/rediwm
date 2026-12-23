const std = @import("std");
const platform = @import("platform");
const posix = std.posix;
const c = std.posix.system;
const wl = @import("wayland").server.wl;

const encode = @import("encode.zig");
const protocol = @import("../ipc/protocol.zig");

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
    pixels: []u32,
    crop_applied: ?protocol.RectData = null,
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
    on_complete: *const fn (res: Result) void,

    pub fn init(
        allocator: std.mem.Allocator,
        event_loop: *wl.EventLoop,
        on_complete: *const fn (res: Result) void,
    ) !*WorkerPool {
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
            .on_complete = on_complete,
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
        for (&pool.threads) |*thread| {
            thread.* = try std.Thread.spawn(.{}, workerThreadMain, .{pool});
            started += 1;
        }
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
        pool.stopWorkers(&pool.threads);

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

    fn processJob(allocator: std.mem.Allocator, job: Job) Result {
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

        pool.on_complete(res);
        res.deinit(pool.allocator);
    }
    return 0;
}
