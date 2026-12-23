//! Files' native MPRIS link. The worker owns its bus and command delivery.
//! Only bounded requests and immutable snapshots cross to the UI thread.
const std = @import("std");
const wl = @import("wayland").server.wl;
const dbus = @import("dbus");
const wire = dbus.wire;
const platform = @import("platform");
const protocol = @import("player_link_protocol.zig");
const Observer = @import("player_link_observer.zig").Observer;
const uri_codec = @import("../player/mpris_codec.zig");
const session_address = @import("../player/session_address.zig");
const player_launch = @import("player_launch.zig");
const reaper_mod = @import("reaper.zig");
const a = std.heap.c_allocator;
const io = std.Io.Threaded.global_single_threaded;
const log = std.log.scoped(.files_player);

pub const Loop = @import("player_link_state.zig").Loop;
pub const State = @import("player_link_state.zig").State;

const service = "org.mpris.MediaPlayer2.rediwm";
const object = "/org/mpris/MediaPlayer2";
const player = "org.mpris.MediaPlayer2.Player";
const tracks = "org.mpris.MediaPlayer2.TrackList";
const properties = "org.freedesktop.DBus.Properties";
const max_commands = 64;

const Published = struct {
    refs: std.atomic.Value(usize) = .init(1),
    entries: []protocol.Track,

    fn create(entries: []const protocol.Track) !*Published {
        const self = try a.create(Published);
        errdefer a.destroy(self);
        self.* = .{ .entries = try a.dupe(protocol.Track, entries) };
        return self;
    }

    fn retain(self: *Published) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    fn release(self: *Published) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            a.free(self.entries);
            a.destroy(self);
        }
    }
};

pub const Playlist = struct {
    handle: *Published,

    pub fn deinit(self: Playlist) void {
        self.handle.release();
    }

    pub fn count(self: Playlist) usize {
        return self.handle.entries.len;
    }

    pub fn path(self: Playlist, index: usize) []const u8 {
        if (index >= self.count()) return "";
        return self.handle.entries[index].file();
    }

    pub fn id(self: Playlist, index: usize) [:0]const u8 {
        if (index >= self.count()) return "";
        const entry = &self.handle.entries[index];
        return entry.id[0..entry.trackId().len :0];
    }
};

const Kind = enum { open, toggle, stop, seek, next, previous, go_to, loop };
const Command = struct {
    worker: *Worker,
    kind: Kind,
    generation: u64 = 0,
    path: []u8 = &.{},
    executable: []u8 = &.{},
    scope: bool = false,
    offset: i64 = 0,
    repeat: Loop = .none,

    fn destroy(self: *Command) void {
        a.free(self.path);
        a.free(self.executable);
        a.destroy(self);
    }
};

fn eq(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, left, right);
}

fn missingOwner(reply: wire.Message) bool {
    if (reply.kind != .error_reply or !eq(reply.headers.sender orelse "", dbus.connection.bus_name)) return false;
    const name = reply.headers.error_name orelse return false;
    return eq(name, "org.freedesktop.DBus.Error.NameHasNoOwner") or eq(name, "org.freedesktop.DBus.Error.ServiceUnknown");
}

const Worker = struct {
    address: []u8,
    // Files owns this I/O context until every window worker is joined.
    process_io: std.Io,
    mutex: std.Io.Mutex = .init,
    input: c_int,
    output: c_int,
    stopping: bool = false,
    available: bool = true,
    stopped_condition: std.Io.Condition = .init,
    thread: ?std.Thread = null,
    commands: std.ArrayList(*Command) = .empty,
    state: State = .{},
    dirty: bool = false,
    published: ?*Published = null,
    generation: u64 = 0,

    // Worker loop only.
    observer: Observer = .{ .allocator = a },
    playlist_revision: u64 = 0,

    fn lock(self: *Worker) void {
        self.mutex.lockUncancelable(io.io());
    }

    fn unlock(self: *Worker) void {
        self.mutex.unlock(io.io());
    }

    fn stopped(self: *Worker) bool {
        self.lock();
        defer self.unlock();
        return self.stopping;
    }

    fn start(process_io: std.Io, environ: std.process.Environ) !*Worker {
        const address = try session_address.resolve(a, environ);
        errdefer a.free(address);
        const self = try a.create(Worker);
        errdefer a.destroy(self);
        const input = platform.wake.create() orelse return error.WakeUnavailable;
        errdefer _ = std.posix.system.close(input);
        const output = platform.wake.create() orelse return error.WakeUnavailable;
        errdefer _ = std.posix.system.close(output);
        self.* = .{ .address = address, .process_io = process_io, .input = input, .output = output };
        self.observer.context = self;
        self.observer.on_change = publish;
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }

    fn requestStop(self: *Worker) void {
        self.lock();
        defer self.unlock();
        self.stopping = true;
        self.stopped_condition.signal(io.io());
        platform.wake.signal(self.input);
    }

    fn deinit(self: *Worker) void {
        if (self.thread) |thread| thread.join();
        self.observer.deinit();
        if (self.published) |value| value.release();
        for (self.commands.items) |cmd| cmd.destroy();
        self.commands.deinit(a);
        a.free(self.address);
        _ = std.posix.system.close(self.input);
        _ = std.posix.system.close(self.output);
        a.destroy(self);
    }

    fn run(self: *Worker) void {
        self.serve() catch |err| {
            log.debug("native player bus unavailable: {s}", .{@errorName(err)});
            self.lock();
            defer self.unlock();
            self.available = false;
            self.state = .{};
            if (self.published) |value| value.release();
            self.published = null;
            self.dirty = true;
            platform.wake.signal(self.output);
            for (self.commands.items) |cmd| cmd.destroy();
            self.commands.clearRetainingCapacity();
            // Retain the UI-owned handle until its nonblocking retirement.
            // No timer or system polling while offline.
            while (!self.stopping) self.stopped_condition.waitUncancelable(io.io(), &self.mutex);
        };
    }

    fn serve(self: *Worker) !void {
        const loop = try wl.EventLoop.create();
        defer loop.destroy();
        const input = try loop.addFd(*Worker, self.input, .{ .readable = true }, inputReady, self);
        defer input.remove();
        const conn = try dbus.Connection.open(a, loop, self.address);
        defer conn.destroy();
        _ = try conn.hello(self, hello);
        while (!self.stopped()) {
            if (conn.closed) return error.Disconnected;
            if (self.observer.discovery_ready) self.process(conn);
            try loop.dispatch(-1);
        }
    }

    fn inputReady(fd: c_int, _: wl.EventMask, _: *Worker) c_int {
        platform.wake.drain(fd);
        return 0;
    }

    fn hello(ptr: ?*anyopaque, conn: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const self: *Worker = @ptrCast(@alignCast(ptr.?));
        const reply = result catch return conn.close();
        if (reply.kind != .method_return) return conn.close();
        self.observer.attach(conn) catch conn.close();
    }

    fn publish(ptr: ?*anyopaque, observation: *const Observer) void {
        const self: *Worker = @ptrCast(@alignCast(ptr.?));
        const replace = self.playlist_revision != observation.playlist_revision;
        const replacement = if (replace and observation.playlist != null)
            Published.create(observation.playlist.?) catch null
        else
            null;
        self.lock();
        defer self.unlock();
        if (replace) {
            if (self.published) |value| value.release();
            self.published = replacement;
            // A future change may retry allocation; never expose old-owner data.
            if (observation.playlist == null or replacement != null) self.playlist_revision = observation.playlist_revision;
        }
        self.state = observation.state;
        self.generation = observation.generation;
        self.dirty = true;
        platform.wake.signal(self.output);
    }

    fn submit(self: *Worker, cmd: *Command) void {
        self.lock();
        defer self.unlock();
        if (self.stopping or !self.available or self.commands.items.len == max_commands) {
            cmd.destroy();
            return;
        }
        cmd.generation = self.generation;
        self.commands.append(a, cmd) catch {
            cmd.destroy();
            return;
        };
        platform.wake.signal(self.input);
    }

    fn make(self: *Worker, kind: Kind) ?*Command {
        const cmd = a.create(Command) catch return null;
        cmd.* = .{ .worker = self, .kind = kind };
        return cmd;
    }

    fn process(self: *Worker, conn: *dbus.Connection) void {
        self.lock();
        var commands = self.commands;
        self.commands = .empty;
        self.unlock();
        defer commands.deinit(a);
        for (commands.items) |cmd| {
            if (self.stopped()) {
                cmd.destroy();
                continue;
            }
            const retained = self.send(conn, cmd) catch |err| blk: {
                log.debug("player command not queued: {s}", .{@errorName(err)});
                break :blk false;
            };
            if (!retained) cmd.destroy();
        }
    }

    /// Only explicit no-owner errors justify starting the executable. A
    /// timeout or a broken decoder must never result in a duplicate launch.
    fn openDone(ptr: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const cmd: *Command = @ptrCast(@alignCast(ptr.?));
        defer cmd.destroy();
        const reply = result catch return;
        if (!missingOwner(reply) or cmd.worker.stopped()) return;
        spawn(cmd) catch |err| log.warn("could not start audio player: {s}", .{@errorName(err)});
    }

    fn spawn(cmd: *const Command) !void {
        // Spawning allocates argv and inherits the Files process environment.
        // The allocation-free global I/O context is only for synchronization.
        var child = try player_launch.spawn(cmd.worker.process_io, cmd.executable, cmd.scope, cmd.path);
        const thread = std.Thread.spawn(.{}, reapChild, .{child}) catch |err| {
            child.kill(cmd.worker.process_io);
            return err;
        };
        thread.detach();
    }

    fn reapChild(value: std.process.Child) void {
        var child = value;
        // A detached child may outlive its window. POSIX wait needs no allocator
        // or window-owned I/O context.
        _ = child.wait(io.io()) catch return;
    }

    /// True transfers ownership of cmd to the pending OpenUri callback.
    fn send(self: *Worker, conn: *dbus.Connection, cmd: *Command) !bool {
        var body: wire.Writer = .{ .allocator = a };
        defer body.deinit();
        if (cmd.kind == .open) {
            const uri = try uri_codec.fileUri(a, cmd.path);
            defer a.free(uri);
            try body.string(uri);
            _ = try conn.callWithFlags(service, object, player, "OpenUri", "s", &body, cmd, openDone, 3000, wire.flag_no_auto_start);
            return true;
        }
        if (cmd.generation != self.observer.generation or self.observer.name().len == 0) return false;
        var iface: []const u8 = player;
        var member: []const u8 = "";
        var sig: []const u8 = "";
        switch (cmd.kind) {
            .open => unreachable,
            .toggle => member = "PlayPause",
            .stop => member = "Stop",
            .seek => {
                member = "Seek";
                sig = "x";
                try body.int(i64, cmd.offset);
            },
            .next => member = "Next",
            .previous => member = "Previous",
            .go_to => {
                if (!wire.validPath(cmd.path)) return false;
                iface = tracks;
                member = "GoTo";
                sig = "o";
                try body.objectPath(cmd.path);
            },
            .loop => {
                iface = properties;
                member = "Set";
                sig = "ssv";
                try body.string(player);
                try body.string("LoopStatus");
                try body.variant("s");
                try body.string(switch (cmd.repeat) {
                    .none => "None",
                    .track => "Track",
                    .playlist => "Playlist",
                });
            },
        }
        _ = try conn.callWithFlags(self.observer.name(), object, iface, member, sig, &body, null, null, 3000, wire.flag_no_auto_start);
        return false;
    }
};

pub const Link = struct {
    handle: *Worker,
    reaper: ?*reaper_mod.Reaper = null,

    pub fn start(process_io: std.Io, environ: std.process.Environ, reaper: ?*reaper_mod.Reaper) ?Link {
        if (reaper) |owner| owner.reserve() catch return null;
        const worker = Worker.start(process_io, environ) catch {
            if (reaper) |owner| owner.releaseReservation();
            return null;
        };
        return .{ .handle = worker, .reaper = reaper };
    }

    /// Retire without joining on the window thread. A reserved reaper slot
    /// makes this allocation-free even when memory is exhausted.
    pub fn stop(self: Link) void {
        self.handle.requestStop();
        if (self.reaper) |owner| {
            owner.handReserved(reaper_mod.Item.of(self.handle, Worker.deinit));
        } else self.handle.deinit(); // Apps constructed directly by tests.
    }

    pub fn wakeFd(self: Link) c_int {
        return self.handle.output;
    }

    pub fn clearWake(self: Link) void {
        platform.wake.drain(self.handle.output);
    }

    pub fn take(self: Link, state: *State) bool {
        const worker = self.handle;
        worker.lock();
        defer worker.unlock();
        if (!worker.dirty) return false;
        state.* = worker.state;
        worker.dirty = false;
        return true;
    }

    pub fn playlist(self: Link) ?Playlist {
        const worker = self.handle;
        worker.lock();
        defer worker.unlock();
        const value = worker.published orelse return null;
        value.retain();
        return .{ .handle = value };
    }

    pub fn play(self: Link, path: [*:0]const u8, executable: [*:0]const u8, scope: bool) void {
        const cmd = self.handle.make(.open) orelse return;
        cmd.path = a.dupe(u8, std.mem.span(path)) catch {
            cmd.destroy();
            return;
        };
        cmd.executable = a.dupe(u8, std.mem.span(executable)) catch {
            cmd.destroy();
            return;
        };
        cmd.scope = scope;
        self.handle.submit(cmd);
    }

    fn simple(self: Link, kind: Kind) void {
        self.handle.submit(self.handle.make(kind) orelse return);
    }

    pub fn stopPlayback(self: Link) void {
        self.simple(.stop);
    }

    pub fn playPause(self: Link) void {
        self.simple(.toggle);
    }

    pub fn next(self: Link) void {
        self.simple(.next);
    }

    pub fn previous(self: Link) void {
        self.simple(.previous);
    }

    pub fn seek(self: Link, offset: i64) void {
        const cmd = self.handle.make(.seek) orelse return;
        cmd.offset = offset;
        self.handle.submit(cmd);
    }

    pub fn goTo(self: Link, track_id: [:0]const u8) void {
        const cmd = self.handle.make(.go_to) orelse return;
        cmd.path = a.dupe(u8, track_id) catch {
            cmd.destroy();
            return;
        };
        self.handle.submit(cmd);
    }

    pub fn setLoop(self: Link, repeat: Loop) void {
        const cmd = self.handle.make(.loop) orelse return;
        cmd.repeat = repeat;
        self.handle.submit(cmd);
    }
};

test "published audio playlist retains independent UI ownership" {
    var entry: protocol.Track = .{};
    @memcpy(entry.path[0..11], "/music/song");
    @memcpy(entry.id[0..8], "/track/1");
    const snapshot = try Published.create(&.{entry});
    snapshot.retain();
    const list: Playlist = .{ .handle = snapshot };
    defer list.deinit();
    snapshot.release(); // worker retires the snapshot
    try std.testing.expectEqual(@as(usize, 1), list.count());
    try std.testing.expectEqualStrings("/music/song", list.path(0));
    try std.testing.expectEqualStrings("/track/1", list.id(0));
}

test "audio launch requires an explicit no-owner reply from the bus" {
    var reply: wire.Message = .{
        .kind = .error_reply,
        .serial = 1,
        .headers = .{ .sender = dbus.connection.bus_name, .error_name = "org.freedesktop.DBus.Error.ServiceUnknown" },
        .body = .{ .bytes = &.{} },
    };
    try std.testing.expect(missingOwner(reply));
    reply.headers.error_name = "org.freedesktop.DBus.Error.NameHasNoOwner";
    try std.testing.expect(missingOwner(reply));
    reply.headers.error_name = "org.freedesktop.DBus.Error.NoReply";
    try std.testing.expect(!missingOwner(reply));
    reply.headers.error_name = "org.freedesktop.DBus.Error.NotSupported";
    try std.testing.expect(!missingOwner(reply));
    reply.headers.error_name = "org.freedesktop.DBus.Error.ServiceUnknown";
    reply.headers.sender = ":1.10";
    try std.testing.expect(!missingOwner(reply));
    reply.kind = .method_return;
    try std.testing.expect(!missingOwner(reply));
}
