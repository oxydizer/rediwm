//! Classic's in-process proxy store. A single worker writes at a time;
//! a later apply replaces the pending value. The compositor uses only
//! read-back state, and the UI never claims success before the write ends.
const std = @import("std");
const wl = @import("wayland").server.wl;
const platform = @import("platform");
const Server = @import("../Server.zig");
const proxy = @import("../network/proxy.zig");
const gsettings = @import("../network/proxy_gsettings.zig");
const section = @import("../control_center/sections/network_proxy.zig");
const allocator = std.heap.c_allocator;

const Job = struct {
    config: proxy.Config,
    fd: std.posix.fd_t,
    refs: std.atomic.Value(u32) = .init(2),
    done: std.atomic.Value(bool) = .init(false),
    actual: ?proxy.Config = null,
    ok: bool = false,

    fn release(job: *Job) void {
        if (job.refs.fetchSub(1, .acq_rel) == 1) {
            _ = std.posix.system.close(job.fd);
            allocator.destroy(job);
        }
    }

    fn work(job: *Job) void {
        defer job.release();
        const wrote = if (gsettings.write(&job.config)) true else |err| failed: {
            std.log.warn("could not update system proxy: {}", .{err});
            break :failed false;
        };
        if (gsettings.available()) {
            job.actual = gsettings.read();
            job.ok = wrote and proxy.same(&job.config, &job.actual.?);
        }
        job.done.store(true, .release);
        platform.wake.signal(job.fd);
    }
};

pub const Store = struct {
    job: ?*Job = null,
    source: ?*wl.EventSource = null,
    next: ?proxy.Config = null,

    pub fn forEdit(store: *Store, server: *Server) *const proxy.Config {
        if (store.next) |*config| return config;
        if (store.job) |job| return &job.config;
        return server.systemProxy();
    }

    pub fn save(store: *Store, server: *Server, config: proxy.Config) void {
        if (store.job != null) {
            store.next = config;
            return;
        }
        store.start(server, config) catch |err| {
            std.log.warn("could not queue system proxy: {}", .{err});
            report(server, config, false);
        };
    }

    fn start(store: *Store, server: *Server, config: proxy.Config) !void {
        const fd = platform.wake.create() orelse return error.NoWakeDescriptor;
        errdefer _ = std.posix.system.close(fd);
        const job = try allocator.create(Job);
        errdefer allocator.destroy(job);
        job.* = .{ .config = config, .fd = fd };
        const source = try server.wl_server.getEventLoop().addFd(*Server, fd, .{ .readable = true }, completed, server);
        errdefer source.remove();
        const thread = try std.Thread.spawn(.{}, Job.work, .{job});
        store.job = job;
        store.source = source;
        thread.detach();
    }

    fn completed(fd: c_int, _: wl.EventMask, server: *Server) c_int {
        platform.wake.drain(fd);
        const store = &server.proxy_store;
        const job = store.job orelse return 0;
        if (!job.done.load(.acquire)) return 0;
        const config = job.config;
        const ok = job.ok;
        if (job.actual) |actual| {
            server.proxy = actual;
            server.proxy_loaded = true;
        }
        store.retire();
        if (store.next) |next| {
            store.next = null;
            store.save(server, next);
        } else report(server, config, ok);
        return 0;
    }

    fn retire(store: *Store) void {
        if (store.source) |source| source.remove();
        store.source = null;
        if (store.job) |job| job.release();
        store.job = null;
    }

    pub fn deinit(store: *Store) void {
        // A detached write never accesses Server. Its reference keeps the
        // eventfd alive until after its final signal, even after teardown.
        store.next = null;
        store.retire();
    }
};

fn report(server: *Server, config: proxy.Config, ok: bool) void {
    if (server.input.open_control_center) |cc| section.saved(cc, config, ok);
}
