// Runs the X11 selection bridge between a fake X server, a fake event loop
// and real pipes. Requests, replies and transferred bytes enter the trace.
// The expected hash was recorded from xselection.c at 49a3a2cd.
const std = @import("std");
const c = @import("native_scene");
const trace = @import("trace.zig");
const expect = std.testing.expect;
const Clip = c.struct_clipboard;
const Source = c.struct_data_source;
const Atom = c.xcb_atom_t;
const recorded: u64 = 3308589242868329056;
const f_setpipe_sz = 1031;

const calls = trace.Log(enum { session, change, send, convert, window, owner, property, timer, watch, replace, wayland_send, pasted, delivered, expired, full, refused, incremental, targets, start });
const log = calls.log;

var prng: std.Random.DefaultPrng = undefined;
fn below(limit: u32) u32 {
    return prng.random().uintLessThan(u32, limit);
}
fn chance(one_in: u32) bool {
    return below(one_in) == 0;
}
fn digest(bytes: []const u8) u32 {
    return @truncate(std.hash.Wyhash.hash(3, bytes));
}
var trouble: u32 = 1000;

// The X server.
const bridge_window = 50;
const other_window = 60;
const notify_event = 90;
const names = [_][]const u8{ "TARGETS", "UTF8_STRING", "text/plain;charset=utf-8", "TIMESTAMP", "INCR", "CLIPBOARD" };
const first_atom = 100;
const targets = first_atom;
const utf8 = first_atom + 1;
const clipboard_atom = first_atom + 5;
var missing_atom: usize = 99;
var extension: c.xcb_query_extension_reply_t = .{ .first_event = notify_event };
var request_words: u32 = 0;
var next_id: u32 = 1000;
const cookie_only = std.mem.zeroes(c.xcb_void_cookie_t);
var xfixes: u64 = 0;
comptime {
    @export(&xfixes, .{ .name = "xcb_xfixes_id" });
}

// Replies belong to the caller. Every one must come back through free.
var outstanding: [4]?*anyopaque = @splat(null);
var replies: usize = 0;
extern fn __libc_free(memory: ?*anyopaque) void;
export fn free(memory: ?*anyopaque) void {
    if (memory != null) for (&outstanding) |*slot| if (slot.* == memory) {
        slot.* = null;
        replies -= 1;
    };
    __libc_free(memory);
}
fn newReply(size: usize) *anyopaque {
    for (&outstanding) |*slot| if (slot.* == null) {
        slot.* = c.malloc(size);
        replies += 1;
        return slot.*.?;
    };
    std.debug.panic("replies are not freed", .{});
}

export fn xwm_atom(_: ?*c.xcb_connection_t, name: [*:0]const u8) Atom {
    for (names, 0..) |known, i| {
        if (std.mem.eql(u8, known, std.mem.span(name))) return if (i == missing_atom) 0 else @intCast(first_atom + i);
    }
    unreachable;
}
export fn xcb_get_extension_data(_: ?*c.xcb_connection_t, id: *const anyopaque) ?*const c.xcb_query_extension_reply_t {
    return if (id != @as(*const anyopaque, &xfixes) or chance(20)) null else &extension;
}
export fn xcb_xfixes_query_version(_: ?*c.xcb_connection_t, major: u32, minor: u32) c.xcb_xfixes_query_version_cookie_t {
    log(.start, .{ major, minor });
    return .{};
}
export fn xcb_xfixes_query_version_reply(_: ?*c.xcb_connection_t, _: c.xcb_xfixes_query_version_cookie_t, _: ?*anyopaque) ?*anyopaque {
    return if (chance(20)) null else newReply(32);
}
export fn xcb_get_maximum_request_length(_: ?*c.xcb_connection_t) u32 {
    return request_words;
}
export fn xcb_xfixes_select_selection_input(_: ?*c.xcb_connection_t, window: u32, selection: Atom, mask: u32) c.xcb_void_cookie_t {
    log(.start, .{ window, selection, mask });
    return cookie_only;
}
export fn xcb_generate_id(_: ?*c.xcb_connection_t) u32 {
    next_id += 1;
    return next_id;
}
export fn xcb_flush(_: ?*c.xcb_connection_t) c_int {
    trace.mix("flush", .{});
    return 1;
}
export fn xcb_create_window(_: ?*c.xcb_connection_t, depth: u8, id: u32, parent: u32, x: i16, y: i16, width: u16, height: u16, border: u16, class: u16, visual: u32, mask: u32, values: *const u32) c.xcb_void_cookie_t {
    log(.window, .{ depth, id, parent, x, y, width, height, border, class, visual, mask, values.* });
    return cookie_only;
}
export fn xcb_destroy_window(_: ?*c.xcb_connection_t, id: u32) c.xcb_void_cookie_t {
    log(.window, .{id});
    return cookie_only;
}
export fn xcb_convert_selection(_: ?*c.xcb_connection_t, requestor: u32, selection: Atom, target: Atom, property: Atom, time: u32) c.xcb_void_cookie_t {
    log(.convert, .{ requestor, selection, target, property, time });
    channel(selection).requestor = requestor;
    return cookie_only;
}
export fn xcb_set_selection_owner(_: ?*c.xcb_connection_t, owner: u32, selection: Atom, time: u32) c.xcb_void_cookie_t {
    log(.owner, .{ owner, selection, time });
    return cookie_only;
}
export fn xcb_send_event(_: ?*c.xcb_connection_t, propagate: u8, target: u32, mask: u32, event: *const [32]u8) c.xcb_void_cookie_t {
    log(.send, .{ propagate, target, mask, digest(event) });
    const sent: *align(1) const c.xcb_selection_notify_event_t = @ptrCast(event);
    if (sent.property == 0) log(.refused, .{});
    return cookie_only;
}
export fn xcb_change_property(_: ?*c.xcb_connection_t, mode: u8, window: u32, property: Atom, kind: Atom, format: u8, count: u32, data: ?*const anyopaque) c.xcb_void_cookie_t {
    log(.change, .{ mode, window, property, kind, format, count });
    if (count != 0) trace.mix("data", .{digest(@as([*]const u8, @ptrCast(data.?))[0 .. count * format / 8])});
    if (format == 8 and count > 16384) log(.full, .{});
    return cookie_only;
}
export fn xcb_get_property(_: ?*c.xcb_connection_t, delete: u8, window: u32, property: Atom, kind: Atom, offset: u32, length: u32) c.xcb_get_property_cookie_t {
    log(.property, .{ delete, window, property, kind, offset, length });
    asked = property;
    return .{};
}
var asked: Atom = 0;
export fn xcb_get_property_reply(_: ?*c.xcb_connection_t, _: c.xcb_get_property_cookie_t, _: ?*anyopaque) ?*c.xcb_get_property_reply_t {
    if (chance(trouble)) return null;
    const pending = channel(asked);
    const incremental = !pending.wants_targets and !pending.incremental and chance(3);
    const count: u32 = if (pending.wants_targets) 4 * below(5) else if (incremental) 4 else if (chance(4)) 0 else if (chance(6)) below(12_000) else below(200);
    const size = @sizeOf(c.xcb_get_property_reply_t);
    const memory: [*]align(16) u8 = @ptrCast(@alignCast(newReply(size + count)));
    const reply: *c.xcb_get_property_reply_t = @ptrCast(memory);
    reply.* = .{ .bytes_after = @intFromBool(chance(40)), .format = 8, .type = utf8, .value_len = count };
    const data = memory[size..][0..count];
    for (data) |*byte| byte.* = prng.random().int(u8);
    if (pending.wants_targets) {
        reply.type = c.XCB_ATOM_ATOM;
        reply.format = 32;
        reply.value_len = count / 4;
        for (std.mem.bytesAsSlice(u32, data)) |*atom| atom.* = first_atom + below(5);
        log(.targets, .{count});
    } else if (incremental) {
        reply.type = first_atom + 4;
        reply.format = 32;
        reply.value_len = 1;
        pending.incremental = true;
        log(.incremental, .{});
    }
    if (chance(30)) reply.type = 7;
    if (chance(30)) reply.format = 16;
    return reply;
}
export fn xcb_get_property_value(reply: [*]const c.xcb_get_property_reply_t) *const anyopaque {
    return reply + 1;
}
export fn xcb_get_property_value_length(reply: *const c.xcb_get_property_reply_t) c_int {
    return @intCast(reply.value_len * reply.format / 8);
}

// The event loop. The replay fires the sources itself.
const Event = struct { active: bool = false, timer: c.wl_event_loop_timer_func_t = null, watch: c.wl_event_loop_fd_func_t = null, fd: c_int = -1, data: ?*anyopaque = null };
var events: [8]Event = @splat(.{});
fn source(event: *Event) ?*c.struct_wl_event_source {
    return @ptrCast(event);
}
fn unused() *Event {
    for (&events) |*event| if (!event.active) return event;
    unreachable;
}
export fn wl_display_get_event_loop(_: ?*c.struct_wl_display) ?*c.struct_wl_event_loop {
    return null;
}
export fn wl_event_loop_add_timer(_: ?*c.struct_wl_event_loop, callback: c.wl_event_loop_timer_func_t, data: ?*anyopaque) ?*c.struct_wl_event_source {
    log(.timer, .{});
    if (chance(trouble)) return null;
    const event = unused();
    event.* = .{ .active = true, .timer = callback, .data = data };
    return source(event);
}
export fn wl_event_source_timer_update(_: ?*c.struct_wl_event_source, delay: c_int) c_int {
    log(.timer, .{delay});
    return if (chance(trouble)) -1 else 0;
}
export fn wl_event_loop_add_fd(_: ?*c.struct_wl_event_loop, fd: c_int, mask: u32, callback: c.wl_event_loop_fd_func_t, data: ?*anyopaque) ?*c.struct_wl_event_source {
    log(.watch, .{mask});
    if (chance(trouble)) return null;
    if (c.fcntl(fd, c.F_GETFL) & c.O_NONBLOCK == 0) std.debug.panic("watching a blocking descriptor", .{});
    const event = unused();
    event.* = .{ .active = true, .watch = callback, .fd = fd, .data = data };
    return source(event);
}
export fn wl_event_source_remove(raw: *c.struct_wl_event_source) c_int {
    const event: *Event = @ptrCast(@alignCast(raw));
    if (!event.active) std.debug.panic("event source removed twice", .{});
    trace.mix("remove", .{event.fd >= 0});
    event.active = false;
    return 0;
}

// The Wayland clipboard. A local source offers types by its bit mask.
const Local = struct { source: Source = .{}, mask: u32 = 0 };
var locals: [2]Local = @splat(.{});
export fn source_advertised(item: *Source, mime: [*:0]const u8) bool {
    const local: *Local = @fieldParentPtr("source", item);
    if (item.receive != null) return false;
    const bit: u5 = switch (std.mem.span(mime).len) {
        "text/plain;charset=utf-8".len => 0,
        "UTF8_STRING".len => 1,
        else => 2,
    };
    return local.mask >> bit & 1 != 0;
}
export fn source_send(item: ?*Source, mime: [*:0]const u8, fd: c_int) void {
    log(.wayland_send, .{ item != null, std.mem.span(mime).len });
    if (item.?.receive) |receive| return receive(item, fd);
    if (sender >= 0) _ = std.c.close(sender);
    sender = fd;
    _ = c.fcntl(fd, c.F_SETFL, c.O_NONBLOCK);
}
export fn clipboard_replace(clip: *Clip, item: ?*Source) void {
    log(.replace, .{ clip.primary, item != null });
    if (clip.source == item) return;
    clip.source = item;
    if (clip.changed) |notify| notify(clip);
}
// The write end of a paste into X, and the read end of one from X.
var sender: c_int = -1;
var reader: c_int = -1;

const Peer = struct { requestor: u32 = 0, wants_targets: bool = false, incremental: bool = false };
var peers: [2]Peer = @splat(.{});
fn channel(selection: Atom) *Peer {
    return &peers[@intFromBool(selection == c.XCB_ATOM_PRIMARY)];
}

const World = struct {
    server: c.struct_server = .{},
    host: c.struct_desktop_host = .{},
    seat: c.struct_seat = .{},
    bridge: ?*c.struct_xselections = null,

    fn clip(self: *World, primary: bool) *Clip {
        return if (primary) &self.seat.primary else &self.seat.clipboard;
    }

    fn start(self: *World) void {
        self.bridge = c.xselections_start(&self.server, null, 40, bridge_window);
        log(.start, .{self.bridge != null});
    }

    fn send(self: *World, event: anytype) void {
        var wire: [64]u8 align(8) = @splat(0);
        @memcpy(wire[0..@sizeOf(@TypeOf(event))], std.mem.asBytes(&event));
        c.xselections_event(self.bridge, @ptrCast(&wire));
    }

    fn focus(self: *World) void {
        const clients = [_]?*c.struct_wl_client{ null, self.server.xwayland, self.server.xwayland, self.server.xwayland, @ptrCast(&events) };
        const client = clients[below(clients.len)];
        for ([_]bool{ false, true }) |primary| self.clip(primary).focus = client;
        for ([_]bool{ false, true }) |primary| if (self.clip(primary).focus_changed) |notify| notify(self.clip(primary));
    }

    fn step(self: *World) !void {
        const primary = chance(2);
        const clip_ = self.clip(primary);
        const selection: Atom = if (chance(40)) 9 else if (primary) c.XCB_ATOM_PRIMARY else clipboard_atom;
        const peer = channel(selection);
        switch (below(24)) {
            0 => self.focus(),
            1, 2 => {
                const local = &locals[@intFromBool(primary)];
                clip_.source = if (clip_.source == &local.source) null else clip_.source;
                local.mask = below(8);
                clipboard_replace(clip_, if (chance(5)) null else &local.source);
            },
            3, 4 => {
                const owner: u32 = if (chance(4)) bridge_window else if (chance(5)) 0 else other_window + below(3);
                peer.* = .{ .wants_targets = true };
                self.send(c.xcb_xfixes_selection_notify_event_t{ .response_type = notify_event, .window = if (chance(30)) 3 else bridge_window, .owner = owner, .selection = selection, .selection_timestamp = below(10_000) });
            },
            5...8 => self.send(c.xcb_selection_request_event_t{
                .response_type = @as(u8, c.XCB_SELECTION_REQUEST) | if (chance(2)) @as(u8, 0x80) else 0,
                .time = below(1000),
                .owner = if (chance(30)) 3 else bridge_window,
                .requestor = other_window,
                .selection = selection,
                .target = first_atom + if (chance(2)) 1 + below(2) else below(6),
                .property = if (chance(3)) 0 else 200 + below(9),
            }),
            9...12 => self.send(c.xcb_selection_notify_event_t{
                .response_type = c.XCB_SELECTION_NOTIFY,
                .requestor = if (chance(30)) 1 else peer.requestor,
                .selection = selection,
                .property = if (chance(12)) 0 else selection,
            }),
            13...15 => self.send(c.xcb_property_notify_event_t{
                .response_type = c.XCB_PROPERTY_NOTIFY,
                .window = if (chance(30)) 1 else peer.requestor,
                .atom = selection,
                .state = @intFromBool(chance(5)),
            }),
            16, 17 => for (&events) |*event| {
                if (event.active and event.watch != null and chance(2)) _ = event.watch.?(event.fd, 1, event.data);
            },
            18 => for (&events) |*event| if (event.active and event.timer != null and chance(12)) {
                log(.expired, .{event.timer.?(event.data)});
            },
            19, 20 => if (sender >= 0) {
                var bytes: [30_000]u8 = undefined;
                const chunk = bytes[0..below(if (chance(4)) bytes.len else 300)];
                for (chunk) |*byte| byte.* = prng.random().int(u8);
                log(.delivered, .{ std.c.write(sender, chunk.ptr, chunk.len), digest(chunk) });
                if (chance(3)) closeEnd(&sender);
            },
            21 => if (reader < 0) {
                const source_: *Source = clip_.source orelse return;
                if (source_.receive == null) return;
                var pipes: [2]c_int = undefined;
                try expect(std.c.pipe2(&pipes, .{ .CLOEXEC = true }) == 0);
                // Large pastes must survive a full pipe.
                _ = c.fcntl(pipes[1], f_setpipe_sz, @as(c_int, 4096));
                _ = c.fcntl(pipes[0], c.F_SETFL, c.O_NONBLOCK);
                reader = pipes[0];
                peer.* = .{};
                source_send(source_, "UTF8_STRING", pipes[1]);
            },
            22 => if (reader >= 0) {
                var bytes: [8192]u8 = undefined;
                const count = std.c.read(reader, &bytes, bytes.len);
                log(.pasted, .{ count, if (count > 0) digest(bytes[0..@intCast(count)]) else 0 });
                if (count == 0 or chance(12)) closeEnd(&reader);
            },
            else => switch (below(12)) {
                0 => {
                    c.xselections_finish(self.bridge);
                    self.start();
                },
                1, 2 => self.server.locker = null,
                3 => self.server.locker = @ptrCast(&events),
                4 => self.server.xwayland = null,
                5 => self.server.xwayland = @ptrCast(self),
                else => {},
            },
        }
    }
};

fn closeEnd(fd: *c_int) void {
    if (fd.* >= 0) _ = std.c.close(fd.*);
    fd.* = -1;
}
fn nextDescriptor() c_int {
    const fd = std.c.dup(2);
    _ = std.c.close(fd);
    return fd;
}
test "the selection bridge moves text between X and Wayland like the recording" {
    std.posix.sigaction(.PIPE, &.{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 }, null);
    trace.reset();
    prng = .init(541);
    const descriptor = nextDescriptor();
    for (0..200) |session| {
        trouble = ([_]u32{ 40, 400, 1_000_000_000 })[below(3)];
        missing_atom = if (chance(8)) below(names.len) else 99;
        extension.present = @intFromBool(!chance(20));
        request_words = if (chance(12)) below(9) else if (chance(3)) 2000 else 65_535;
        locals = @splat(.{});
        peers = @splat(.{});
        var world: World = .{};
        world.host.clipboard_limit = if (chance(2)) 40_000 else 5000;
        world.server.desktop_input = &world.host;
        world.server.seat = &world.seat;
        world.server.xwayland = @ptrCast(&world);
        world.seat.primary.primary = true;
        world.seat.clipboard.source = if (chance(2)) &locals[0].source else null;
        locals[0].mask = 7;
        world.start();
        log(.session, .{session});
        for (0..if (world.bridge == null) 1 else 3000) |_| try world.step();
        c.xselections_finish(world.bridge);
        closeEnd(&sender);
        closeEnd(&reader);
        for (events) |event| try expect(!event.active);
        try expect(nextDescriptor() == descriptor);
        try expect(replies == 0);
    }
    try calls.expectComplete();
    try std.testing.expectEqual(recorded, trace.hash);
}
