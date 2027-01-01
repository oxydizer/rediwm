//! Explicit app-placement requests, serialized through one disk worker.
//! The main loop changes policy only on completion, never before persistence.
//! Classic and Clint both use it, each with its own `hooks`.
const std = @import("std");
const wl = @import("wayland").server.wl;
const platform = @import("platform");
const app_float = @import("app_float.zig");
const c = std.posix.system;
const alloc = std.heap.c_allocator;
const log = std.log.scoped(.tiling);

const Request = struct {
    app_id: []u8,
    from: u64,
    action: app_float.Action,
};

const Job = struct {
    context: app_float.Context,
    request: Request,
    fd: c_int,
    work: app_float.Work,
    thread: std.Thread = undefined,
    result: anyerror!bool = error.NotFinished,

    fn run(self: *Job) void {
        self.result = blk: {
            // The caller may be running at real-time priority.
            platform.scheduling.setNormal() catch |err| break :blk err;
            break :blk self.work.run(self.context, self.request.app_id, switch (self.request.action) {
                .always_float => true,
                .always_tile => false,
                .forget => null,
            });
        };
        const signal: u64 = 1;
        while (true) {
            const n = c.write(self.fd, std.mem.asBytes(&signal), @sizeOf(u64));
            if (std.posix.errno(n) != .INTR) break;
        }
    }
};

/// `hooks` has, for a `*Host`: `context`, `loop`, `manager` (this queue in the
/// host) and `saved` (a choice changed; apply it).
pub fn Manager(comptime Host: type, comptime hooks: type) type {
    return struct {
        const Self = @This();

        job: ?*Job = null,
        source: ?*wl.EventSource = null,
        requests: std.ArrayList(Request) = .empty,

        pub fn submit(self: *Self, host: *Host, app_id: []const u8, from: u64, action: app_float.Action) !void {
            if (self.requests.items.len == 32) return error.AppPlacementQueueFull;
            const id = try alloc.dupe(u8, app_id);
            errdefer alloc.free(id);
            const request: Request = .{ .app_id = id, .from = from, .action = action };
            if (self.job != null) {
                try self.requests.append(alloc, request);
            } else try self.launch(host, request, true);
        }

        fn launch(self: *Self, host: *Host, request: Request, live: bool) !void {
            const job = try alloc.create(Job);
            errdefer alloc.destroy(job);
            const fd = platform.wake.create() orelse return error.EventFdFailed;
            errdefer _ = c.close(fd);
            job.* = .{ .context = hooks.context(host), .request = request, .fd = fd, .work = undefined };
            job.work.capture();
            errdefer job.work.deinit();
            const source = if (live) try hooks.loop(host).addFd(*Host, fd, .{ .readable = true }, ready, host) else null;
            errdefer if (source) |s| s.remove();
            job.thread = try std.Thread.spawn(.{}, Job.run, .{job});
            self.source = source;
            self.job = job;
        }

        fn complete(self: *Self, host: *Host, live: bool) void {
            const job = self.job orelse return;
            self.job = null;
            if (self.source) |source| source.remove();
            self.source = null;
            job.thread.join();
            defer {
                _ = c.close(job.fd);
                job.work.deinit();
                alloc.free(job.request.app_id);
                alloc.destroy(job);
            }
            const changed = job.result catch |err| blk: {
                log.warn("could not persist app placement: {s}", .{@errorName(err)});
                break :blk false;
            };
            job.work.publish(changed);
            if (changed and live)
                hooks.saved(host, job.request.app_id, job.request.from, job.request.action);
        }

        fn startNext(self: *Self, host: *Host, live: bool) void {
            while (self.requests.items.len > 0) {
                const request = self.requests.orderedRemove(0);
                self.launch(host, request, live) catch |err| {
                    alloc.free(request.app_id);
                    log.warn("could not start app placement save: {s}", .{@errorName(err)});
                    continue;
                };
                return;
            }
        }

        /// Called after the compositor stops dispatching events. Drain accepted
        /// requests, but do not apply their UI effects during teardown.
        pub fn finish(self: *Self, host: *Host) void {
            while (self.job != null) {
                self.complete(host, false);
                self.startNext(host, false);
            }
            self.requests.deinit(alloc);
            self.* = .{};
            app_float.deinit();
        }

        fn ready(_: c_int, _: wl.EventMask, host: *Host) c_int {
            const queue: *Self = hooks.manager(host);
            queue.complete(host, true);
            queue.startNext(host, true);
            return 0;
        }
    };
}
