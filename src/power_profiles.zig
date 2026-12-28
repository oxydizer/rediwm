//! Power profiles through the freedesktop PowerProfiles D-Bus API, served by
//! power-profiles-daemon, tuned-ppd, or on ASUS laptops RediOS's
//! redi-powerprofiles shim over asusd. Never talks to asusd directly, so the
//! daemon behind the name stays the only writer of platform_profile.
//!
//! Event-driven: NameOwnerChanged tracks the service coming and going, and
//! PropertiesChanged tracks ActiveProfile, so an idle session makes no calls.
//! Every confirmed change shows the OSD, including ones nothing here asked
//! for: asus-wmi's Fn+F5 cycles platform_profile inside the kernel, and asusd
//! and the shim relay it here.
const i18n = @import("i18n");
const std = @import("std");

const dbus = @import("dbus");
const wire = dbus.wire;
const wl = @import("wayland").server.wl;

const log = std.log.scoped(.power_profiles);

const bus_name = "org.freedesktop.UPower.PowerProfiles";
const object_path = "/org/freedesktop/UPower/PowerProfiles";
const properties_interface = "org.freedesktop.DBus.Properties";
const call_timeout_ms: u32 = 5000;

const owner_rule = "type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',path='/org/freedesktop/DBus',arg0='" ++ bus_name ++ "'";
const changed_rule = "type='signal',sender='" ++ bus_name ++ "',interface='" ++ properties_interface ++ "',member='PropertiesChanged',path='" ++ object_path ++ "',arg0='" ++ bus_name ++ "'";

pub const Profile = enum {
    power_saver,
    balanced,
    performance,

    pub fn parse(text: []const u8) ?Profile {
        for (std.meta.tags(Profile)) |profile| {
            if (std.mem.eql(u8, text, wireName(profile))) return profile;
        }
        return null;
    }

    pub fn wireName(self: Profile) []const u8 {
        return switch (self) {
            .power_saver => "power-saver",
            .balanced => "balanced",
            .performance => "performance",
        };
    }

    pub fn label(self: Profile) []const u8 {
        return switch (self) {
            .power_saver => i18n.tr("Power Saver"),
            .balanced => i18n.tr("Balanced"),
            .performance => i18n.tr("Performance"),
        };
    }
};

/// The profile after `active` among `available`, wrapping around. Every
/// daemon offers at least balanced and power-saver; an empty set means the
/// Profiles list has not arrived, so all three are assumed.
pub fn next(active: Profile, available: std.EnumSet(Profile)) Profile {
    const choices = if (available.count() == 0) std.EnumSet(Profile).full else available;
    var candidate = active;
    for (0..@typeInfo(Profile).@"enum".field_names.len) |_| {
        candidate = @fromBackingInt(@intCast((@backingInt(candidate) + 1) % @typeInfo(Profile).@"enum".field_names.len));
        if (choices.contains(candidate)) return candidate;
    }
    return active;
}

/// The owner supplies callbacks without exposing a compositor to the bus client.
pub const Port = struct {
    loop: *wl.EventLoop,
    env: std.process.Environ,
    context: *anyopaque,
    manual: *const fn (*anyopaque) void,
    refresh: *const fn (*anyopaque) void,
    failed: *const fn (*anyopaque, []const u8) void,
    ready: *const fn (*anyopaque) void,
    confirmed: *const fn (*anyopaque, Profile) void,
    announce: *const fn (*anyopaque, Profile) void,
    async_connect: bool = false,
};

/// Without a system bus or a PowerProfiles service the manager stays inert.
/// A lost bus connection is not retried automatically; the next explicit
/// cycle request reconnects.
pub const Manager = struct {
    port: Port,
    opener: dbus.Opener = .{},
    allocator: std.mem.Allocator,
    conn: ?*dbus.Connection = null,
    /// Unique name currently owning `bus_name`. Signals and replies from any
    /// other sender are ignored, so a stale reply from a previous owner or a
    /// forged PropertiesChanged cannot move the OSD.
    service_owner: ?[]u8 = null,
    active: ?Profile = null,
    available: std.EnumSet(Profile) = .empty,
    closing: bool = false,
    pending_sets: usize = 0,
    /// During `Port.failed`: nobody chose the mode that failed.
    failed_auto: bool = false,
    /// The automatic request that still matters. An older one says nothing.
    auto_serial: u64 = 0,
    owner_epoch: u64 = 0,

    const SetRequest = struct { manager: *Manager, epoch: u64, interactive: bool, serial: u64 };

    pub fn create(port: Port, allocator: std.mem.Allocator) !*Manager {
        const self = try allocator.create(Manager);
        self.* = .{ .port = port, .allocator = allocator };
        self.connect();
        return self;
    }

    pub fn deinit(self: *Manager) void {
        self.closing = true;
        self.opener.cancel();
        if (self.conn) |conn| conn.destroy();
        self.setOwner(null);
        self.allocator.destroy(self);
    }

    pub fn isAvailable(self: *const Manager) bool {
        return self.service_owner != null and self.active != null;
    }

    pub fn supports(self: *const Manager, profile: Profile) bool {
        return self.isAvailable() and self.available.contains(profile);
    }

    /// Reopen a disconnected bus without changing the selected profile.
    pub fn refreshConnection(self: *Manager) void {
        if (self.conn == null or self.conn.?.closed) self.connect();
    }

    /// Selection remains at the last confirmed value until the daemon replies.
    pub fn select(self: *Manager, profile: Profile) void {
        self.port.manual(self.port.context);
        self.selectMode(profile, true);
    }

    pub fn selectAuto(self: *Manager, profile: Profile) void {
        self.forgetAuto();
        self.selectMode(profile, false);
    }

    /// Nobody wants the last automatic mode any more. The service may still
    /// take it, but how that ends is no news.
    pub fn forgetAuto(self: *Manager) void {
        self.auto_serial += 1;
    }

    fn selectMode(self: *Manager, profile: Profile, interactive: bool) void {
        // A previous Set may still change the currently reported profile.
        // Send reversals even when they match the last confirmed value.
        if (!self.supports(profile) or (self.active == profile and self.pending_sets == 0)) return;
        const conn = self.conn orelse return;
        if (!conn.closed) self.request(conn, profile, interactive);
    }

    fn refreshPopup(self: *Manager) void {
        if (self.closing) return;
        self.port.refresh(self.port.context);
    }

    /// Asks the daemon for the next profile. The OSD appears only when the
    /// daemon confirms the change through PropertiesChanged.
    pub fn cycle(self: *Manager) void {
        self.port.manual(self.port.context);
        const conn = self.conn orelse {
            self.connect();
            return;
        };
        if (conn.closed) {
            self.connect();
            return;
        }
        const active = self.active orelse {
            log.info("no power profile service to switch", .{});
            return;
        };
        self.request(conn, next(active, self.available), true);
    }

    fn request(self: *Manager, conn: *dbus.Connection, profile: Profile, interactive: bool) void {
        var body: wire.Writer = .{ .allocator = self.allocator };
        defer body.deinit();
        body.string(bus_name) catch return;
        body.string("ActiveProfile") catch return;
        body.variant("s") catch return;
        body.string(profile.wireName()) catch return;
        // power-profiles-daemon checks the switch-profile polkit action, which
        // active local sessions normally hold without a prompt.
        const owner = self.service_owner orelse return;
        self.failed_auto = !interactive;
        const pending = self.allocator.create(SetRequest) catch {
            self.port.failed(self.port.context, i18n.tr("Power mode could not be changed."));
            return;
        };
        pending.* = .{ .manager = self, .epoch = self.owner_epoch, .interactive = interactive, .serial = self.auto_serial };
        self.pending_sets += 1;
        _ = conn.callWithFlags(owner, object_path, properties_interface, "Set", "ssv", &body, pending, onSet, call_timeout_ms, if (interactive) wire.flag_allow_interactive_authorization else 0) catch |err| {
            self.allocator.destroy(pending);
            self.pending_sets -= 1;
            log.warn("could not request power profile {s}: {}", .{ profile.wireName(), err });
            self.port.failed(self.port.context, i18n.tr("Power mode could not be changed."));
        };
    }

    fn onSet(owner: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const pending: *SetRequest = @ptrCast(@alignCast(owner orelse return));
        const self = pending.manager;
        defer self.allocator.destroy(pending);
        if (pending.epoch != self.owner_epoch) return;
        self.pending_sets -|= 1;
        if (self.closing) return;
        self.failed_auto = !pending.interactive;
        const stale = !pending.interactive and pending.serial != self.auto_serial;
        const msg = result catch |err| {
            log.warn("power profile change failed: {}", .{err});
            if (stale) return;
            self.port.failed(self.port.context, i18n.tr("Power mode could not be changed."));
            return;
        };
        if (msg.kind == .error_reply) {
            log.warn("power profile change refused: {s}", .{msg.headers.error_name orelse "unknown error"});
            if (stale) return;
            self.port.failed(self.port.context, i18n.tr("Power mode change was refused by the system."));
        }
    }

    fn connect(self: *Manager) void {
        if (self.closing or self.opener.callback != null) return;
        if (self.conn) |old| {
            self.conn = null;
            old.destroy();
        }
        self.setOwner(null);
        if (self.port.async_connect) {
            const address = self.port.env.getPosix("DBUS_SYSTEM_BUS_ADDRESS") orelse "unix:path=/var/run/dbus/system_bus_socket";
            self.opener.startSystem(self.allocator, self.port.loop, address, false, self, opened) catch |err|
                log.info("system bus unavailable, power profiles disabled: {}", .{err});
        } else {
            const conn = dbus.Connection.openSystem(self.allocator, self.port.loop, self.port.env) catch |err| {
                log.info("system bus unavailable, power profiles disabled: {}", .{err});
                return;
            };
            self.attach(conn);
        }
    }

    fn opened(context: ?*anyopaque, result: anyerror!*dbus.Connection) void {
        const self: *Manager = @ptrCast(@alignCast(context.?));
        const conn = result catch return;
        if (self.closing) {
            conn.destroy();
            return;
        }
        self.attach(conn);
    }

    fn attach(self: *Manager, conn: *dbus.Connection) void {
        _ = conn.hello(self, onHello) catch |err| {
            log.warn("could not register on the system bus: {}", .{err});
            conn.destroy();
            return;
        };
        conn.on_disconnect = .{ .owner = self, .callback = onDisconnect };
        self.conn = conn;
    }

    fn onDisconnect(owner: ?*anyopaque) void {
        const self: *Manager = @ptrCast(@alignCast(owner orelse return));
        if (self.closing) return;
        self.setOwner(null);
    }

    fn onHello(owner: ?*anyopaque, conn: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const self: *Manager = @ptrCast(@alignCast(owner orelse return));
        if (self.closing) return;
        const msg = result catch |err| {
            log.warn("system bus Hello failed: {}", .{err});
            conn.close();
            return;
        };
        if (msg.kind != .method_return) {
            conn.close();
            return;
        }
        self.subscribe(conn) catch |err| {
            log.warn("could not watch power profiles: {}", .{err});
            conn.close();
            return;
        };
        // Match rules are in place before the owner is asked for, so a
        // service starting in between is reported by NameOwnerChanged.
        var body: wire.Writer = .{ .allocator = self.allocator };
        defer body.deinit();
        body.string(bus_name) catch return;
        _ = conn.call("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "GetNameOwner", "s", &body, self, onNameOwner, call_timeout_ms) catch |err| {
            log.warn("could not look up the power profile service: {}", .{err});
        };
    }

    fn subscribe(self: *Manager, conn: *dbus.Connection) !void {
        // arg0 keeps the bus from waking us for every other name on the
        // system bus, which the generic subscribe() rule cannot express.
        try conn.registerSignal(.{
            .sender = "org.freedesktop.DBus",
            .path = "/org/freedesktop/DBus",
            .interface = "org.freedesktop.DBus",
            .member = "NameOwnerChanged",
            .owner = self,
            .callback = onNameOwnerChanged,
        });
        _ = try conn.addMatch(owner_rule, null, null);
        // Signals carry the owner's unique name, not the well-known one, so
        // the sender is checked against service_owner in the handler.
        try conn.registerSignal(.{
            .path = object_path,
            .interface = properties_interface,
            .member = "PropertiesChanged",
            .owner = self,
            .callback = onPropertiesChanged,
        });
        _ = try conn.addMatch(changed_rule, null, null);
    }

    fn onNameOwner(owner: ?*anyopaque, conn: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const self: *Manager = @ptrCast(@alignCast(owner orelse return));
        if (self.closing) return;
        var msg = result catch return;
        if (msg.kind != .method_return) {
            log.info("no power profile service on the system bus", .{});
            return;
        }
        const unique = msg.body.string() catch return;
        // NameOwnerChanged may already have reported a newer owner.
        if (self.service_owner != null) return;
        self.setOwner(unique);
        self.fetchAll(conn);
    }

    fn onNameOwnerChanged(owner: ?*anyopaque, conn: *dbus.Connection, msg: wire.Message) anyerror!void {
        const self: *Manager = @ptrCast(@alignCast(owner orelse return));
        if (self.closing) return;
        var body = msg.body;
        const name = try body.string();
        _ = try body.string();
        const new_owner = try body.string();
        if (!std.mem.eql(u8, name, bus_name)) return;
        if (new_owner.len == 0) {
            log.info("power profile service left the bus", .{});
            self.setOwner(null);
            return;
        }
        self.setOwner(new_owner);
        self.fetchAll(conn);
    }

    /// Drops everything learned from the previous owner; the next GetAll is
    /// a fresh baseline and shows no OSD.
    fn setOwner(self: *Manager, unique: ?[]const u8) void {
        defer self.refreshPopup();
        self.owner_epoch +%= 1;
        self.pending_sets = 0;
        if (self.service_owner) |old| self.allocator.free(old);
        self.service_owner = null;
        self.active = null;
        self.available = .empty;
        const name = unique orelse return;
        self.service_owner = self.allocator.dupe(u8, name) catch null;
    }

    fn fromOwner(self: *const Manager, msg: wire.Message) bool {
        const owner = self.service_owner orelse return false;
        const sender = msg.headers.sender orelse return false;
        return std.mem.eql(u8, owner, sender);
    }

    fn fetchAll(self: *Manager, conn: *dbus.Connection) void {
        var body: wire.Writer = .{ .allocator = self.allocator };
        defer body.deinit();
        body.string(bus_name) catch return;
        _ = conn.call(bus_name, object_path, properties_interface, "GetAll", "s", &body, self, onGetAll, call_timeout_ms) catch |err| {
            log.warn("could not read power profiles: {}", .{err});
        };
    }

    fn onGetAll(owner: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const self: *Manager = @ptrCast(@alignCast(owner orelse return));
        if (self.closing) return;
        var msg = result catch |err| {
            log.warn("reading power profiles failed: {}", .{err});
            return;
        };
        if (msg.kind != .method_return or !self.fromOwner(msg) or !std.mem.eql(u8, msg.headers.signature, "a{sv}")) return;
        const update = parseProperties(&msg.body) catch |err| {
            log.warn("invalid power profile properties: {}", .{err});
            return;
        };
        if (update.available) |set| self.available = set;
        if (update.active) |profile| {
            self.active = profile;
            log.info("power profile service ready, active profile {s}", .{profile.wireName()});
        }
        self.port.ready(self.port.context);
        self.refreshPopup();
    }

    fn onPropertiesChanged(owner: ?*anyopaque, conn: *dbus.Connection, msg: wire.Message) anyerror!void {
        const self: *Manager = @ptrCast(@alignCast(owner orelse return));
        if (self.closing or !self.fromOwner(msg)) return;
        if (!std.mem.eql(u8, msg.headers.signature, "sa{sv}as")) return;
        var body = msg.body;
        if (!std.mem.eql(u8, try body.string(), bus_name)) return;
        const update = try parseProperties(&body);
        if (update.available) |set| self.available = set;
        if (update.active) |profile| self.apply(profile);
        if (update.active == null and update.available != null) self.refreshPopup();
        var invalidated = try body.array(4);
        while (invalidated.offset < invalidated.bytes.len) {
            const name = try invalidated.string();
            if (std.mem.eql(u8, name, "ActiveProfile") or std.mem.eql(u8, name, "Profiles")) {
                // Values that are only invalidated must be read back; a
                // GetAll reply is a baseline, so announce the result here.
                self.fetchActive(conn);
                return;
            }
        }
    }

    fn fetchActive(self: *Manager, conn: *dbus.Connection) void {
        var body: wire.Writer = .{ .allocator = self.allocator };
        defer body.deinit();
        body.string(bus_name) catch return;
        body.string("ActiveProfile") catch return;
        _ = conn.call(bus_name, object_path, properties_interface, "Get", "ss", &body, self, onGetActive, call_timeout_ms) catch |err| {
            log.warn("could not read the active power profile: {}", .{err});
        };
    }

    fn onGetActive(owner: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const self: *Manager = @ptrCast(@alignCast(owner orelse return));
        if (self.closing) return;
        var msg = result catch return;
        if (msg.kind != .method_return or !self.fromOwner(msg) or !std.mem.eql(u8, msg.headers.signature, "v")) return;
        const sig = msg.body.variant() catch return;
        if (!std.mem.eql(u8, sig, "s")) return;
        const profile = Profile.parse(msg.body.string() catch return) orelse return;
        self.apply(profile);
    }

    /// A change from a known profile is announced; the first value after a
    /// (re)connect only establishes the baseline.
    fn apply(self: *Manager, profile: Profile) void {
        const previous = self.active;
        self.active = profile;
        self.port.confirmed(self.port.context, profile);
        self.refreshPopup();
        if (previous == null or previous.? == profile) return;
        log.info("power profile changed to {s}", .{profile.wireName()});
        self.port.announce(self.port.context, profile);
    }
};

const Update = struct {
    active: ?Profile = null,
    available: ?std.EnumSet(Profile) = null,
};

/// Reads the ActiveProfile and Profiles entries of an a{sv}. Unknown
/// profile names (a daemon newer than this code) are skipped.
fn parseProperties(reader: *wire.Reader) !Update {
    var update: Update = .{};
    var entries = try reader.array(8);
    while (entries.offset < entries.bytes.len) {
        try entries.alignTo(8);
        const name = try entries.string();
        const sig = try entries.variant();
        if (std.mem.eql(u8, name, "ActiveProfile") and std.mem.eql(u8, sig, "s")) {
            update.active = Profile.parse(try entries.string());
        } else if (std.mem.eql(u8, name, "Profiles") and std.mem.eql(u8, sig, "aa{sv}")) {
            var set: std.EnumSet(Profile) = .empty;
            var profiles = try entries.array(4);
            while (profiles.offset < profiles.bytes.len) {
                var fields = try profiles.array(8);
                while (fields.offset < fields.bytes.len) {
                    try fields.alignTo(8);
                    const key = try fields.string();
                    const value_sig = try fields.variant();
                    if (std.mem.eql(u8, key, "Profile") and std.mem.eql(u8, value_sig, "s")) {
                        if (Profile.parse(try fields.string())) |profile| set.insert(profile);
                    } else try fields.skip(value_sig);
                }
            }
            update.available = set;
        } else try entries.skip(sig);
    }
    return update;
}

test "profiles round-trip their wire names" {
    for (std.enums.values(Profile)) |profile| {
        try std.testing.expectEqual(profile, Profile.parse(profile.wireName()).?);
    }
    try std.testing.expectEqual(@as(?Profile, null), Profile.parse("quiet"));
}

test "cycling wraps and skips profiles the daemon lacks" {
    var all: std.EnumSet(Profile) = .full;
    try std.testing.expectEqual(Profile.balanced, next(.power_saver, all));
    try std.testing.expectEqual(Profile.performance, next(.balanced, all));
    try std.testing.expectEqual(Profile.power_saver, next(.performance, all));
    all.remove(.performance);
    try std.testing.expectEqual(Profile.power_saver, next(.balanced, all));
    try std.testing.expectEqual(Profile.performance, next(.balanced, .empty));
}

test "properties parse the active profile and the offered set" {
    const gpa = std.testing.allocator;
    var w: wire.Writer = .{ .allocator = gpa };
    defer w.deinit();
    const outer = try w.beginArray(8);
    try w.alignTo(8);
    try w.string("PerformanceDegraded");
    try w.variant("s");
    try w.string("");
    try w.alignTo(8);
    try w.string("ActiveProfile");
    try w.variant("s");
    try w.string("performance");
    try w.alignTo(8);
    try w.string("Profiles");
    try w.variant("aa{sv}");
    const list = try w.beginArray(4);
    for ([_][]const u8{ "power-saver", "turbo", "performance" }) |name| {
        const dict = try w.beginArray(8);
        try w.alignTo(8);
        try w.string("Driver");
        try w.variant("s");
        try w.string("asusd");
        try w.alignTo(8);
        try w.string("Profile");
        try w.variant("s");
        try w.string(name);
        try w.endArray(dict);
    }
    try w.endArray(list);
    try w.endArray(outer);

    var reader: wire.Reader = .{ .bytes = w.bytes.items };
    const update = try parseProperties(&reader);
    try reader.done();
    try std.testing.expectEqual(Profile.performance, update.active.?);
    const set = update.available.?;
    try std.testing.expect(set.contains(.power_saver) and set.contains(.performance) and !set.contains(.balanced));
}

test "native power profile host sends a real request and confirms only the current service owner" {
    const t = std.testing;
    const sys = std.posix.system;
    const Fixture = struct {
        manual_count: usize = 0,
        confirmed_count: usize = 0,
        announced: ?Profile = null,
        fn from(ctx: *anyopaque) *@This() {
            return @ptrCast(@alignCast(ctx));
        }
        fn manual(ctx: *anyopaque) void {
            from(ctx).manual_count += 1;
        }
        fn refresh(_: *anyopaque) void {}
        fn failed(_: *anyopaque, _: []const u8) void {}
        fn ready(_: *anyopaque) void {}
        fn confirmed(ctx: *anyopaque, _: Profile) void {
            from(ctx).confirmed_count += 1;
        }
        fn announce(ctx: *anyopaque, profile: Profile) void {
            from(ctx).announced = profile;
        }
    };
    const display = try wl.Server.create();
    defer display.destroy();
    const loop = display.getEventLoop();
    const entries = [_:null]?[*:0]const u8{"DBUS_SYSTEM_BUS_ADDRESS=unix:path=/dev/null/not-a-socket"};
    const env: std.process.Environ = .{ .block = .{ .slice = entries[0..1 :null] } };
    var fixture: Fixture = .{};
    const manager = try Manager.create(.{ .loop = loop, .env = env, .context = &fixture, .manual = Fixture.manual, .refresh = Fixture.refresh, .failed = Fixture.failed, .ready = Fixture.ready, .confirmed = Fixture.confirmed, .announce = Fixture.announce, .async_connect = true }, t.allocator);
    defer manager.deinit();
    try t.expect(manager.conn == null and !manager.isAvailable());
    var fds: [2]c_int = undefined;
    if (sys.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC, 0, &fds) != 0) return error.SocketFailed;
    defer _ = sys.close(fds[1]);
    manager.conn = try dbus.Connection.adoptAuthenticated(t.allocator, loop, fds[0], false);
    manager.conn.?.unique_name = try t.allocator.dupe(u8, ":1.42");
    manager.setOwner(":1.7");
    manager.active = .balanced;
    manager.available = .full;
    try manager.conn.?.registerSignal(.{ .path = object_path, .interface = properties_interface, .member = "PropertiesChanged", .owner = manager, .callback = Manager.onPropertiesChanged });
    manager.select(.performance);
    try manager.conn.?.flush();
    try t.expectEqual(@as(?Profile, .balanced), manager.active);
    try t.expectEqual(@as(usize, 1), fixture.manual_count);
    var bytes: [4096]u8 = undefined;
    const n = sys.recv(fds[1], &bytes, bytes.len, 0);
    try t.expect(n > 0);
    var request = try wire.decode(bytes[0..@intCast(n)]);
    try t.expectEqualStrings(":1.7", request.headers.destination.?);
    try t.expectEqualStrings("Set", request.headers.member.?);
    try t.expectEqualStrings(bus_name, try request.body.string());
    try t.expectEqualStrings("ActiveProfile", try request.body.string());
    try t.expectEqualStrings("s", try request.body.variant());
    try t.expectEqualStrings("performance", try request.body.string());
    var empty: wire.Writer = .{ .allocator = t.allocator };
    defer empty.deinit();
    var accepted = try wire.encode(t.allocator, .method_return, 0, 21, .{ .reply_serial = request.serial, .sender = ":1.7" }, &empty);
    defer accepted.deinit();
    try t.expectEqual(@as(isize, @intCast(accepted.bytes.items.len)), sys.write(fds[1], accepted.bytes.items.ptr, accepted.bytes.items.len));
    try loop.dispatch(20);
    try t.expectEqual(@as(?Profile, .balanced), manager.active);
    try t.expectEqual(@as(?Profile, null), fixture.announced);

    var body: wire.Writer = .{ .allocator = t.allocator };
    defer body.deinit();
    try body.string(bus_name);
    const properties = try body.beginArray(8);
    try body.alignTo(8);
    try body.string("ActiveProfile");
    try body.variant("s");
    try body.string("performance");
    try body.endArray(properties);
    const invalidated = try body.beginArray(4);
    try body.endArray(invalidated);
    for ([_][]const u8{ ":1.9", ":1.7" }, 0..) |sender, index| {
        var signal = try wire.encode(t.allocator, .signal, 0, @intCast(22 + index), .{ .path = object_path, .interface = properties_interface, .member = "PropertiesChanged", .sender = sender, .signature = "sa{sv}as" }, &body);
        defer signal.deinit();
        try t.expectEqual(@as(isize, @intCast(signal.bytes.items.len)), sys.write(fds[1], signal.bytes.items.ptr, signal.bytes.items.len));
        try loop.dispatch(20);
        try t.expectEqual(@as(?Profile, if (index == 0) .balanced else .performance), manager.active);
    }
    try t.expectEqual(@as(usize, 1), fixture.confirmed_count);
    try t.expectEqual(@as(?Profile, .performance), fixture.announced);
}
