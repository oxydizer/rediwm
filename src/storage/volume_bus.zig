//! Native UDisks transport. The worker owns the connection and cache.
//! Only the two queues and the published snapshot cross threads.
const std = @import("std");
const wl = @import("wayland").server.wl;
const dbus = @import("dbus");
const wire = dbus.wire;
const Connection = dbus.Connection;
const c = @import("c_volumes");
const platform = @import("platform");
pub const policy = @import("volume_policy.zig");
const ud = @import("udisks.zig");
const a = std.heap.c_allocator;
const io = std.Io.Threaded.global_single_threaded;
const Record = c.vol_record;
const Result = c.vol_result;
const bus = dbus.connection.bus_name;
const properties = "org.freedesktop.DBus.Properties";
const Command = struct {
    monitor: *Monitor,
    result: Result = std.mem.zeroes(Result),
    generation: u64,
    token: u64,
    sequence: u64,
    epoch: u64,
    next: ?*Command = null,
    fn finish(self: *Command, code: []const u8) void {
        ud.copy(&self.result.code, code);
        const m = self.monitor;
        m.lock();
        defer m.unlock();
        m.results.push(self);
        wake(m.output);
    }
};
const Queue = struct {
    head: ?*Command = null,
    tail: ?*Command = null,
    fn push(self: *Queue, cmd: *Command) void {
        if (self.tail) |last| last.next = cmd else self.head = cmd;
        self.tail = cmd;
    }
    fn pop(self: *Queue) ?*Command {
        const cmd = self.head orelse return null;
        self.head = cmd.next;
        if (self.head == null) self.tail = null;
        cmd.next = null;
        return cmd;
    }
};
fn wake(fd: c_int) void {
    const count: u64 = 1;
    while (std.c.write(fd, std.mem.asBytes(&count), 8) < 0) if (std.posix.errno(-1) != .INTR) break;
}
fn drain(fd: c_int) void {
    var count: u64 = undefined;
    _ = std.c.read(fd, std.mem.asBytes(&count), 8);
}

pub const Monitor = struct {
    allocator: std.mem.Allocator = a,
    mutex: std.Io.Mutex = .init,
    input: c_int,
    output: c_int,
    stopping: bool = false,
    automatic: bool = false,
    epoch: u64 = 0,
    requests: Queue = .{},
    results: Queue = .{},
    records: []Record = &.{},
    dirty: bool = false,
    ready: u64 = 0,

    // Worker only.
    cache: ud.Cache = .{},
    owner: [256]u8 = @splat(0),
    connection: ?*Connection = null,
    timer: *wl.EventSource = undefined,
    scheduled: bool = false,
    loading: bool = true,
    quit: bool = false,
    const Snapshot = struct { monitor: *Monitor, generation: u64 };

    fn lock(self: *Monitor) void {
        self.mutex.lockUncancelable(io.io());
    }
    fn unlock(self: *Monitor) void {
        self.mutex.unlock(io.io());
    }
    fn from(ptr: ?*anyopaque) *Monitor {
        return @ptrCast(@alignCast(ptr.?));
    }
    fn run(self: *Monitor) void {
        defer {
            self.cache.clear();
            a.free(self.records);
            while (self.requests.pop()) |cmd| self.allocator.destroy(cmd);
            while (self.results.pop()) |cmd| self.allocator.destroy(cmd);
            _ = std.c.close(self.input);
            _ = std.c.close(self.output);
            a.destroy(self);
        }
        self.serve() catch {
            // A failed setup still owns the handle until the caller releases it.
            self.loading = false;
            while (!self.quit) {
                self.process();
                if (self.quit) break;
                var poll = std.posix.pollfd{ .fd = self.input, .events = std.posix.POLL.IN, .revents = 0 };
                _ = std.c.poll(@ptrCast(&poll), 1, -1);
                drain(self.input);
            }
        };
    }
    fn serve(self: *Monitor) !void {
        const loop = try wl.EventLoop.create();
        defer loop.destroy();
        const source = try loop.addFd(*Monitor, self.input, .{ .readable = true }, onInput, self);
        defer source.remove();
        self.timer = try loop.addTimer(*Monitor, publish, self);
        defer self.timer.remove();
        const env: std.process.Environ = .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
        const conn = try Connection.openSystem(a, loop, env);
        self.connection = conn;
        defer {
            self.connection = null;
            conn.destroy();
        }
        _ = try conn.hello(self, hello);
        while (!self.quit) {
            try loop.dispatch(-1);
            if (conn.closed) {
                self.offline();
                return error.Disconnected;
            }
        }
    }
    fn onInput(_: c_int, _: wl.EventMask, self: *Monitor) c_int {
        drain(self.input);
        self.process();
        return 0;
    }
    pub fn process(self: *Monitor) void {
        self.lock();
        self.quit = self.stopping;
        if (self.loading or self.quit) {
            self.unlock();
            return;
        }
        var queue = self.requests;
        self.requests = .{};
        self.unlock();
        while (queue.pop()) |cmd| self.send(cmd) catch |err| cmd.finish(switch (err) {
            error.Stale => "rediwm.Error.StaleAutomaticMount",
            else => "rediwm.Error.Gone",
        });
    }
    fn hello(ptr: ?*anyopaque, conn: *Connection, result: Connection.Failure!wire.Message) void {
        const self = from(ptr);
        _ = result catch return self.offline();
        self.subscribe(conn) catch self.offline();
    }
    fn subscribe(self: *Monitor, conn: *Connection) !void {
        try conn.registerSignal(.{ .owner = self, .callback = signal });
        _ = try conn.addMatch("type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='" ++ ud.service ++ "'", null, null);
        _ = try conn.addMatch("type='signal',sender='" ++ ud.service ++ "',path_namespace='" ++ ud.root ++ "'", null, null);
        var body = wire.Writer{ .allocator = a };
        defer body.deinit();
        try body.string(ud.service);
        // Asking the bus to start UDisks also covers installations where it
        // activates on demand. The owner signal may arrive before the reply.
        try body.uint32(0);
        _ = try conn.call(bus, dbus.connection.bus_path, bus, "StartServiceByName", "su", &body, self, started, 25000);
    }
    fn started(ptr: ?*anyopaque, conn: *Connection, _: Connection.Failure!wire.Message) void {
        const self = from(ptr);
        if (self.cache.generation != 0 or conn.closed) return;
        var body = wire.Writer{ .allocator = a };
        defer body.deinit();
        body.string(ud.service) catch return self.offline();
        _ = conn.call(bus, dbus.connection.bus_path, bus, "GetNameOwner", "s", &body, self, ownerReply, 5000) catch self.offline();
    }
    fn ownerReply(ptr: ?*anyopaque, conn: *Connection, result: Connection.Failure!wire.Message) void {
        const self = from(ptr);
        if (self.cache.generation != 0) return;
        const msg = result catch return self.offline();
        if (msg.kind != .method_return) return self.offline();
        var reader = msg.body;
        self.setOwner(conn, reader.string() catch return self.offline());
    }
    fn offline(self: *Monitor) void {
        self.cache.clear();

        self.loading = false;
        self.owner[0] = 0;
        _ = self.publish();
        self.process();
    }
    fn setOwner(self: *Monitor, conn: *Connection, name: []const u8) void {
        self.cache.generation +|= 1;
        if (!wire.validUniqueName(name) or name.len >= self.owner.len) return self.offline();
        self.cache.clear();
        ud.copy(&self.owner, name);
        self.loading = true;
        _ = self.publish();
        const body = wire.Writer{ .allocator = a };
        const request = a.create(Snapshot) catch return self.offline();
        request.* = .{ .monitor = self, .generation = self.cache.generation };
        _ = conn.call(name, ud.root, ud.manager, "GetManagedObjects", "", &body, request, snapshot, 25000) catch {
            a.destroy(request);
            self.offline();
        };
    }
    fn snapshot(ptr: ?*anyopaque, conn: *Connection, result: Connection.Failure!wire.Message) void {
        const request: *Snapshot = @ptrCast(@alignCast(ptr.?));
        defer a.destroy(request);
        const self = request.monitor;
        if (conn.closed or request.generation != self.cache.generation) return;
        const msg = result catch return self.offline();
        if (msg.kind != .method_return or !ud.equal(msg.headers.sender orelse "", ud.text(&self.owner)) or !ud.equal(msg.headers.signature, "a{oa{sa{sv}}}")) return self.offline();
        var reader = msg.body;
        self.cache.snapshot(&reader) catch return self.offline();
        self.loading = false;
        _ = self.publish();
        self.process();
    }
    fn signal(ptr: ?*anyopaque, conn: *Connection, msg: wire.Message) !void {
        const self = from(ptr);
        const sender = msg.headers.sender orelse return;
        const interface = msg.headers.interface orelse return;
        const member = msg.headers.member orelse return;
        const path = msg.headers.path orelse return;
        const sig = msg.headers.signature;
        var reader = msg.body;
        if (ud.equal(sender, bus) and ud.equal(interface, bus) and ud.equal(member, "NameOwnerChanged") and ud.equal(sig, "sss")) {
            if (!ud.equal(try reader.string(), ud.service)) return;
            _ = try reader.string();
            self.setOwner(conn, try reader.string());
            return;
        }
        if (self.loading or !ud.equal(sender, ud.text(&self.owner))) return;
        if (ud.equal(interface, ud.manager) and ud.equal(path, ud.root)) {
            if (ud.equal(member, "InterfacesAdded") and ud.equal(sig, "oa{sa{sv}}")) try self.cache.add(&reader) else if (ud.equal(member, "InterfacesRemoved") and ud.equal(sig, "oas")) try self.cache.remove(&reader) else return;
        } else if (ud.equal(interface, properties) and ud.equal(member, "PropertiesChanged") and ud.equal(sig, "sa{sv}as")) {
            try self.cache.change(path, &reader);
        } else return;
        if (!self.scheduled) {
            try self.timer.timerUpdate(40);
            self.scheduled = true;
        }
    }
    fn less(_: void, left: Record, right: Record) bool {
        return std.mem.lessThan(u8, ud.text(&left.object), ud.text(&right.object));
    }
    fn publish(self: *Monitor) c_int {
        self.scheduled = false;
        var list: std.ArrayList(Record) = .empty;
        defer list.deinit(a);
        var paths = self.cache.devices.keyIterator();
        while (paths.next()) |path| if (self.cache.record(path.*)) |entry| {
            list.append(a, entry) catch return 0;
        };
        std.mem.sort(Record, list.items, {}, less);
        const generation = if (self.loading or self.owner[0] == 0) 0 else self.cache.generation;
        self.lock();
        defer self.unlock();
        if (!std.mem.eql(u8, std.mem.sliceAsBytes(list.items), std.mem.sliceAsBytes(self.records))) {
            const records = list.toOwnedSlice(a) catch return 0;
            a.free(self.records);
            self.records = records;
            self.dirty = true;
        }
        if (self.dirty or self.ready != generation) wake(self.output);
        self.ready = generation;
        return 0;
    }
    fn send(self: *Monitor, cmd: *Command) !void {
        const path = ud.text(&cmd.result.object);
        const automatic = cmd.generation != 0;
        if (automatic) {
            const record = self.cache.record(path) orelse return error.Stale;
            if (record.provider_generation != cmd.generation or cmd.generation == std.math.maxInt(u64) or record.object_incarnation != cmd.token or record.disk_sequence != cmd.sequence or !policy.eligibleUnmounted(&record)) return error.Stale;
        }
        const conn = self.connection orelse return error.Gone;
        if (!self.cache.mountable(path)) return error.Gone;
        var body = wire.Writer{ .allocator = a };
        defer body.deinit();
        const flags = try commandOptions(&body, automatic);
        self.lock();
        defer self.unlock();
        if (automatic and (!self.automatic or self.epoch != cmd.epoch or self.stopping)) return error.Stale;
        _ = try conn.callWithFlags(ud.text(&self.owner), path, ud.filesystem, if (cmd.result.unmount != 0) "Unmount" else "Mount", "a{sv}", &body, cmd, complete, 300000, flags);
    }
    fn complete(ptr: ?*anyopaque, _: *Connection, result: Connection.Failure!wire.Message) void {
        const cmd: *Command = @ptrCast(@alignCast(ptr.?));
        const msg = result catch return cmd.finish("rediwm.Error.Disconnected");
        if (msg.kind != .method_return) return cmd.finish(msg.headers.error_name orelse "rediwm.Error.Failed");
        if (cmd.result.unmount == 0) {
            var reader = msg.body;
            ud.copy(&cmd.result.path, reader.string() catch return cmd.finish("rediwm.Error.InvalidReply"));
        }
        cmd.result.ok = 1;
        cmd.finish("");
    }
};
export fn vol_start() ?*Monitor {
    const m = a.create(Monitor) catch return null;
    const input = platform.wake.create() orelse {
        a.destroy(m);
        return null;
    };
    const output = platform.wake.create() orelse {
        _ = std.c.close(input);
        a.destroy(m);
        return null;
    };
    m.* = .{ .input = input, .output = output };
    const worker = std.Thread.spawn(.{}, Monitor.run, .{m}) catch {
        _ = std.c.close(input);
        _ = std.c.close(output);
        a.destroy(m);
        return null;
    };
    worker.detach();
    return m;
}
export fn vol_stop(m: *Monitor) void {
    m.lock();
    defer m.unlock();
    m.stopping = true;
    wake(m.input);
}
export fn vol_wake_fd(m: *Monitor) c_int {
    return m.output;
}
export fn vol_clear_wake(m: *Monitor) void {
    drain(m.output);
}
export fn vol_ready_generation(m: *Monitor) u64 {
    m.lock();
    defer m.unlock();
    return m.ready;
}
export fn vol_set_automatic(m: *Monitor, enabled: c_int) void {
    m.lock();
    defer m.unlock();
    m.automatic = enabled != 0;
    m.epoch +%= 1;
}
export fn vol_take(m: *Monitor, out: *?[*]Record, count: *usize) c_int {
    m.lock();
    defer m.unlock();
    out.* = null;
    count.* = 0;
    if (!m.dirty) return 0;
    if (m.records.len != 0) {
        const data = std.c.malloc(m.records.len * @sizeOf(Record)) orelse return 0;
        const dst: [*]Record = @ptrCast(@alignCast(data));
        @memcpy(dst[0..m.records.len], m.records);
        out.* = dst;
        count.* = m.records.len;
    }
    m.dirty = false;
    return 1;
}
fn submit(m: *Monitor, object: ?[*:0]const u8, unmount: bool, generation: u64, token: u64, sequence: u64) c_int {
    const path = std.mem.span(object orelse return 0);
    if (path.len >= 160 or !wire.validPath(path)) return 0;
    m.lock();
    defer m.unlock();
    if (m.stopping or (generation != 0 and (!m.automatic or token == 0 or sequence == 0))) return 0;
    const cmd = m.allocator.create(Command) catch return 0;
    cmd.* = .{ .monitor = m, .generation = generation, .token = token, .sequence = sequence, .epoch = m.epoch };
    cmd.result.unmount = @intFromBool(unmount);
    ud.copy(&cmd.result.object, path);
    m.requests.push(cmd);
    wake(m.input);
    return 1;
}
export fn vol_try_mount(m: *Monitor, path: ?[*:0]const u8) c_int {
    return submit(m, path, false, 0, 0, 0);
}
export fn vol_try_unmount(m: *Monitor, path: ?[*:0]const u8) c_int {
    return submit(m, path, true, 0, 0, 0);
}
export fn vol_try_auto_mount(m: *Monitor, path: ?[*:0]const u8, generation: u64, token: u64, sequence: u64) c_int {
    if (generation == 0) return 0;
    return submit(m, path, false, generation, token, sequence);
}
export fn vol_next_result(m: *Monitor, out: *Result) c_int {
    m.lock();
    defer m.unlock();
    const cmd = m.results.pop() orelse return 0;
    out.* = cmd.result;
    m.allocator.destroy(cmd);
    return 1;
}

pub fn commandOptions(body: *wire.Writer, automatic: bool) !u8 {
    const options = try body.beginArray(8);
    if (automatic) {
        try body.string("auth.no_user_interaction");
        try body.variant("b");
        try body.boolean(true);
    }
    try body.endArray(options);
    return if (automatic) 0 else wire.flag_allow_interactive_authorization;
}

test {
    _ = @import("volume_bus_tests.zig");
}
