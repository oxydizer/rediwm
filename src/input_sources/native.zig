//! Retained source model for the actual native keyboard keymap. The parent
//! keymap is authoritative in nested sessions; only a managed direct seat
//! uses configured labels and permits changing its groups.
const std = @import("std");
const c = @import("c_gfx");
const wl = @import("wayland").server.wl;
const config = @import("config");
const config_sources = config.input_sources;
const registry = @import("registry.zig");
const model = @import("model.zig");
const fcitx = @import("fcitx.zig");
const a = std.heap.c_allocator;
const Self = @This();

pub const Port = struct {
    context: *anyopaque,
    changed: *const fn (*anyopaque) void,
    change_group: *const fn (*anyopaque, u32) bool,
};

port: ?Port = null,
loop: ?*wl.EventLoop = null,
layout_storage: std.heap.ArenaAllocator = .init(a),
list_storage: std.heap.ArenaAllocator = .init(a),
layouts: [config_sources.max_layouts]config_sources.Layout = undefined,
layout_count: usize = 0,
group: ?u32 = null,
list: []const model.Source = &.{},
generation: u64 = 0,
managed: bool = false,
can_change: bool = false,
can_fcitx: bool = false,
client: ?*fcitx.Client = null,
catalog: ?registry.Catalog = null,
job: ?*registry.Job = null,
job_source: ?*wl.EventSource = null,
catalog_failed: bool = false,

pub fn init(self: *Self, loop: *wl.EventLoop, port: Port) void {
    self.loop = loop;
    self.port = port;
}

pub fn startMethods(self: *Self, env: std.process.Environ, managed: bool) void {
    const loop = self.loop orelse return;
    const allowed = @import("../media/native_service.zig").allowed(managed, @import("../session/launch_policy.zig").isTruthy(env.getPosix("REDIWM_FORCE_DBUS")), env.getPosix("DBUS_SESSION_BUS_ADDRESS"), env.getPosix("XDG_RUNTIME_DIR"));
    if (!allowed or self.client != null) return;
    const client = fcitx.Client.createAsync(a, loop, env) catch return;
    self.client = client;
    client.change_owner = self;
    client.on_change = methodsChanged;
}

fn methodsChanged(context: ?*anyopaque) void {
    const self: *Self = @ptrCast(@alignCast(context.?));
    self.rebuild();
}

pub fn deinit(self: *Self) void {
    if (self.client) |client| client.destroy();
    if (self.job_source) |source| source.remove();
    if (self.job) |job| if (job.finish()) |found| {
        var catalog = found;
        catalog.deinit();
    };
    if (self.catalog) |*catalog| catalog.deinit();
    self.list_storage.deinit();
    self.layout_storage.deinit();
    self.* = .{};
}

fn notify(self: *Self) void {
    if (self.port) |port| port.changed(port.context);
}

pub fn setKeymap(self: *Self, map: ?*c.xkb_keymap, managed: bool, configured: config_sources.List) void {
    self.list = &.{};
    _ = self.layout_storage.reset(.retain_capacity);
    const mem = self.layout_storage.allocator();
    self.layout_count = 0;
    self.group = null;
    self.managed = managed;
    // On the direct path the configured groups were compiled into this very
    // map. For nested sessions use the real parent names, never guess based
    // on our own configuration merely because the group counts happen to fit.
    if (map) |keymap| {
        const count = @min(c.xkb_keymap_num_layouts(keymap), config_sources.max_layouts);
        const trusted_names = managed and configured.len == count;
        for (0..count) |i| {
            const layout = if (trusted_names) configured.items[i] else blk: {
                const name = c.xkb_keymap_layout_get_name(keymap, @intCast(i));
                break :blk config_sources.Layout{ .layout = if (name) |found| std.mem.span(found) else "?" };
            };
            self.layouts[i] = .{
                .layout = mem.dupe(u8, layout.layout) catch break,
                .variant = mem.dupe(u8, layout.variant) catch break,
                .label = mem.dupe(u8, layout.label) catch break,
            };
            self.layout_count += 1;
        }
        if (trusted_names and self.layout_count > 1) self.wantCatalog();
    }
    self.rebuild();
}

fn rebuild(self: *Self) void {
    self.list = &.{};
    _ = self.list_storage.reset(.retain_capacity);
    self.list = model.build(self.list_storage.allocator(), if (self.catalog) |*found| found else null, self.layouts[0..self.layout_count], if (self.client) |client| client.methods else &.{}) catch &.{};
    self.generation +%= 1;
    self.notify();
}

fn wantCatalog(self: *Self) void {
    const loop = self.loop orelse return;
    if (self.job != null or self.catalog != null or self.catalog_failed) return;
    const job = registry.Job.start() catch {
        self.catalog_failed = true;
        return;
    };
    self.job_source = loop.addFd(*Self, job.fd, .{ .readable = true }, catalogReady, self) catch {
        if (job.finish()) |found| self.catalog = found else self.catalog_failed = true;
        return;
    };
    self.job = job;
}

fn catalogReady(_: c_int, _: wl.EventMask, self: *Self) c_int {
    if (self.job_source) |source| source.remove();
    self.job_source = null;
    const job = self.job orelse return 0;
    self.job = null;
    if (job.finish()) |found| self.catalog = found else self.catalog_failed = true;
    self.rebuild();
    return 0;
}

pub fn observe(self: *Self, group: u32) void {
    const next: ?u32 = if (group < self.layout_count) group else null;
    if (self.group == next) return;
    self.group = next;
    self.notify();
}

pub fn authorize(self: *Self, allowed: bool) void {
    if (self.can_change == allowed) return;
    self.can_change = allowed;
    self.notify();
}

pub fn authorizeMethods(self: *Self, allowed: bool) void {
    if (self.can_fcitx == allowed) return;
    self.can_fcitx = allowed;
    self.notify();
}

pub fn activeIndex(self: *const Self) ?usize {
    if (self.client) |client| if (client.activeMethod()) |method| {
        const index = self.layout_count + method;
        if (index < self.list.len and std.mem.eql(u8, self.list[index].id, client.methods[method].name)) return index;
    };
    const group = self.group orelse return null;
    return if (group < self.list.len) group else null;
}

pub fn activeLabel(self: *const Self) []const u8 {
    return self.list[self.activeIndex() orelse return ""].label;
}

pub fn activeLayoutLabel(self: *const Self) []const u8 {
    const group = self.group orelse return "";
    return if (group < self.layout_count and group < self.list.len) self.list[group].label else "";
}

pub fn enabled(self: *const Self, index: usize) bool {
    if (index >= self.list.len) return false;
    if (index < self.layout_count) {
        if (self.managed and self.can_change) return true;
        // A nested compositor cannot switch its parent's XKB group, only
        // return its own isolated input-method service to keyboard input.
        if (self.can_fcitx and self.group == @as(u32, @intCast(index))) if (self.client) |client| {
            return client.activeMethod() != null;
        };
        return false;
    }
    return self.can_fcitx and if (self.client) |client| client.running() else false;
}

pub fn select(self: *Self, index: usize) bool {
    if (!self.enabled(index)) return false;
    if (index >= self.layout_count) {
        const client = self.client orelse return false;
        return client.trySelect(self.list[index].id);
    }
    if (self.managed and self.can_change) {
        const port = self.port orelse return false;
        if (!port.change_group(port.context, @intCast(index))) return false;
    }
    if (self.can_fcitx) if (self.client) |client| {
        if (client.running() and !client.tryDeactivate()) return false;
    };
    return true;
}

pub fn cycleLayouts(self: *Self, forward: bool) bool {
    if (!self.managed or !self.can_change or self.layout_count < 2) return false;
    const current = self.group orelse return false;
    const count = self.layout_count;
    const port = self.port orelse return false;
    return port.change_group(port.context, @intCast(if (forward) (current + 1) % count else (current + count - 1) % count));
}

pub fn cycle(self: *Self, forward: bool) bool {
    const count = self.list.len;
    if (count < 2) return false;
    const current = self.activeIndex() orelse return false;
    for (1..count) |offset| {
        const index = if (forward) (current + offset) % count else (current + count - offset) % count;
        if (self.enabled(index)) return self.select(index);
    }
    return false;
}

test "native input source model follows actual keymap and does not pretend nested or failed switches work" {
    const t = std.testing;
    const context = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS) orelse return error.XkbContext;
    defer c.xkb_context_unref(context);
    const names: c.struct_xkb_rule_names = .{ .layout = "us,de" };
    const map = c.xkb_keymap_new_from_names(context, &names, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return error.Keymap;
    defer c.xkb_keymap_unref(map);
    const Fixture = struct {
        requested: ?u32 = null,
        accept: bool = true,
        fn changed(_: *anyopaque) void {}
        fn change(ctx: *anyopaque, group: u32) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.requested = group;
            return self.accept;
        }
    };
    var fixture: Fixture = .{};
    var sources: Self = .{ .port = .{ .context = &fixture, .changed = Fixture.changed, .change_group = Fixture.change } };
    defer sources.deinit();
    const configured = config_sources.split(.{ .xkb_layout = "us,de", .xkb_variant = "", .xkb_labels = "EN,DE" });
    sources.setKeymap(map, true, configured);
    sources.authorize(true);
    try t.expect(sources.activeIndex() == null);
    sources.observe(0);
    try t.expectEqualStrings("EN", sources.activeLabel());
    try t.expect(sources.select(1));
    try t.expectEqual(@as(?u32, 1), fixture.requested);
    try t.expectEqualStrings("EN", sources.activeLabel());
    sources.observe(1);
    try t.expectEqualStrings("DE", sources.activeLabel());
    fixture.accept = false;
    try t.expect(!sources.cycle(true));
    try t.expectEqualStrings("DE", sources.activeLabel());
    sources.authorize(false);
    try t.expect(!sources.select(0));
    const wrong = config_sources.split(.{ .xkb_layout = "ru,jp", .xkb_variant = "", .xkb_labels = "RU,JP" });
    sources.setKeymap(map, false, wrong);
    sources.observe(1);
    sources.authorize(true);
    try t.expect(!sources.enabled(0));
    try t.expect(std.mem.indexOf(u8, sources.list[1].name, "German") != null);
    try t.expect(!std.mem.eql(u8, sources.activeLabel(), "JP"));
    sources.setKeymap(null, false, wrong);
    try t.expectEqual(@as(usize, 0), sources.list.len);
    try t.expectEqualStrings("", sources.activeLabel());
}

test "native input source model uses actual Fcitx commands, confirmed method and layout-only lock cycling" {
    const t = std.testing;
    const sys = std.posix.system;
    const dbus = @import("dbus");
    const wire = dbus.wire;
    const display = try wl.Server.create();
    defer display.destroy();
    const loop = display.getEventLoop();
    const entries = [_:null]?[*:0]const u8{"DBUS_SESSION_BUS_ADDRESS=unix:path=/dev/null/not-a-socket"};
    const env: std.process.Environ = .{ .block = .{ .slice = entries[0..1 :null] } };
    const Fixture = struct {
        requested: ?u32 = null,
        fn changed(_: *anyopaque) void {}
        fn change(ctx: *anyopaque, group: u32) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.requested = group;
            return true;
        }
        fn readCalls(conn: *dbus.Connection, fd: c_int, buf: []u8) ![]u8 {
            try conn.flush();
            const n = sys.recv(fd, buf.ptr, buf.len, 0);
            if (n <= 0) return error.NoMessage;
            return buf[0..@intCast(n)];
        }
        fn next(bytes: *[]u8) !wire.Message {
            const len = (try wire.frameLength(bytes.*)) orelse return error.MissingFrame;
            const msg = try wire.decode(bytes.*[0..len]);
            bytes.* = bytes.*[len..];
            return msg;
        }
        fn answer(fd: c_int, event_loop: *wl.EventLoop, serial: u32, sender: []const u8, name: []const u8) !void {
            var body: wire.Writer = .{ .allocator = t.allocator };
            defer body.deinit();
            try body.string(name);
            var reply = try wire.encode(t.allocator, .method_return, 0, 30, .{ .sender = sender, .reply_serial = serial, .signature = "s" }, &body);
            defer reply.deinit();
            try t.expectEqual(@as(isize, @intCast(reply.bytes.items.len)), sys.write(fd, reply.bytes.items.ptr, reply.bytes.items.len));
            try event_loop.dispatch(20);
        }
    };
    var fixture: Fixture = .{};
    var sources: Self = .{};
    defer sources.deinit();
    sources.init(loop, .{ .context = &fixture, .changed = Fixture.changed, .change_group = Fixture.change });
    sources.startMethods(env, false);
    try t.expect(sources.client == null);
    sources.startMethods(env, true);
    const client = sources.client.?;
    try t.expect(client.conn == null and !client.running());

    var fds: [2]c_int = undefined;
    if (sys.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC, 0, &fds) != 0) return error.SocketFailed;
    defer _ = sys.close(fds[1]);
    const conn = try dbus.Connection.adoptAuthenticated(client.allocator, loop, fds[0], false);
    client.conn = conn;
    conn.unique_name = try client.allocator.dupe(u8, ":1.42");
    client.owner = try client.allocator.dupe(u8, ":1.7");
    var methods = [_]fcitx.Method{.{ .name = "pinyin", .display = "Pinyin", .label = "拼", .language = "zh_CN" }};
    client.methods = &methods;
    sources.layouts[0] = .{ .layout = "us", .label = "EN" };
    sources.layouts[1] = .{ .layout = "de", .label = "DE" };
    sources.layout_count = 2;
    sources.managed = true;
    sources.rebuild();
    sources.observe(0);
    sources.authorize(true);
    try t.expect(!sources.select(2));
    sources.authorizeMethods(true);
    try t.expect(!client.trySelect("not-in-current-group"));
    try t.expect(sources.select(2));
    try t.expectEqualStrings("EN", sources.activeLabel());
    var buf: [4096]u8 = undefined;
    var frames = try Fixture.readCalls(conn, fds[1], &buf);
    var command = try Fixture.next(&frames);
    try t.expectEqualStrings(":1.7", command.headers.destination.?);
    try t.expectEqualStrings("SetCurrentIM", command.headers.member.?);
    try t.expectEqualStrings("pinyin", try command.body.string());
    const query = try Fixture.next(&frames);
    try t.expectEqualStrings(":1.7", query.headers.destination.?);
    try t.expectEqualStrings("CurrentInputMethod", query.headers.member.?);
    try t.expectEqual(@as(usize, 0), frames.len);
    try Fixture.answer(fds[1], loop, query.serial, ":1.7", "pinyin");
    try t.expectEqualStrings("拼", sources.activeLabel());
    try t.expectEqualStrings("EN", sources.activeLayoutLabel());
    // The lock path can change the physical keyboard layout only.
    sources.authorizeMethods(false);
    try t.expect(sources.cycleLayouts(true));
    try t.expectEqual(@as(?u32, 1), fixture.requested);
    try t.expectError(error.NoMessage, Fixture.readCalls(conn, fds[1], &buf));
    sources.observe(1);
    try t.expectEqualStrings("DE", sources.activeLayoutLabel());
    try t.expectEqualStrings("拼", sources.activeLabel());
    // A normal unlocked layout selection retires Fcitx by a real command.
    sources.authorizeMethods(true);
    try t.expect(sources.select(0));
    frames = try Fixture.readCalls(conn, fds[1], &buf);
    command = try Fixture.next(&frames);
    try t.expectEqualStrings("Deactivate", command.headers.member.?);
    try t.expectEqualStrings(":1.7", command.headers.destination.?);
    const keyboard_query = try Fixture.next(&frames);
    try t.expectEqualStrings("CurrentInputMethod", keyboard_query.headers.member.?);
    try t.expectEqualStrings("拼", sources.activeLabel());
    sources.observe(0);
    try Fixture.answer(fds[1], loop, keyboard_query.serial, ":1.7", "keyboard-us");
    try t.expectEqualStrings("EN", sources.activeLabel());
    // Nested mode never alters the parent keymap.
    sources.managed = false;
    try t.expect(!sources.select(1));
    try t.expect(!sources.cycleLayouts(true));
}
