//! BlueZ settings client. Created on first use, with signal-driven snapshots,
//! bounded discovery and an application pairing agent (never the default agent).
const std = @import("std");
const dbus = @import("dbus");
const wire = dbus.wire;
const Server = @import("Server.zig");
const rfkill = @import("platform").rfkill;
const power = @import("bluetooth_power.zig");
const gpa = @import("main.zig").gpa;
const Text = @import("network/manager.zig").Text;
pub const Path = Text(256);
pub const PowerSnapshot = power.Snapshot;
const eq = std.mem.eql;
const service = "org.bluez";
const properties = "org.freedesktop.DBus.Properties";
const agent_path = "/org/rediwm/BluetoothAgent";
const wl = @import("wayland").server.wl;

pub const Adapter = struct { path: Path = .{}, name: Text(128) = .{}, powered: bool = false, discovering: bool = false };
pub const Device = struct {
    path: Path = .{},
    adapter: Path = .{},
    name: Text(256) = .{},
    address: Text(64) = .{},
    icon: Text(64) = .{},
    paired: bool = false,
    connected: bool = false,
    trusted: bool = false,
    blocked: bool = false,
    battery: ?u8 = null,
    rssi: ?i16 = null,
    audio: bool = false,
    microphone: bool = false,
    input: bool = false,
    pub fn title(device: *const Device) []const u8 {
        return if (device.name.len > 0) device.name.slice() else device.address.slice();
    }
};
pub const Prompt = enum { none, confirm, authorize, pin, passkey, display };
const Request = struct {
    manager: *Manager,
    epoch: u64,
    generation: u64 = 0,
    path: Path = .{},
    pair: bool = false,
    /// The airplane operation this restore request was issued for; only it may
    /// advance that operation's queue.
    op: u64 = 0,
    restore: bool = false,
    /// The GetManagedObjects sequence this reply answers.
    fetch_seq: u64 = 0,
};

pub const Manager = struct {
    server: *Server,
    conn: ?*dbus.Connection = null,
    owner: Path = .{},
    epoch: u64 = 0,
    generation: u64 = 0,
    closing: bool = false,
    fetching: bool = false,
    again: bool = false,
    available: bool = false,
    adapters: [16]Adapter = @splat(.{}),
    adapter_count: usize = 0,
    devices: [256]Device = @splat(.{}),
    count: usize = 0,
    busy: bool = false,
    pairing: ?Path = null,
    agent_ready: bool = false,
    scan_path: Path = .{},
    scan_timer: ?*wl.EventSource = null,
    /// Bounds how long airplane mode waits for the service to answer.
    capture_timer: ?*wl.EventSource = null,
    prompt: Prompt = .none,
    code: Text(32) = .{},
    reply: ?dbus.Connection.Deferred = null,
    message: []const u8 = "Bluetooth service is unavailable",
    /// The airplane-mode capture waiting for BlueZ's adapter list.
    capturing: ?Capture = null,
    /// The adapters airplane mode has to power back on.
    restore: PowerSnapshot = .{},
    /// The operation that owns the capture and the restore.
    airplane: power.Airplane = .{},
    /// GetManagedObjects sequence: a reply may only answer the fetch an
    /// operation asked for.
    fetch_seq: u64 = 0,
    /// Tags copied onto the next request (a restore dispatch or a fetch).
    request_restore: bool = false,
    request_op: u64 = 0,
    request_fetch: u64 = 0,

    pub fn create(server: *Server) !*Manager {
        const manager = try gpa.create(Manager);
        manager.* = .{ .server = server };
        manager.opened();
        return manager;
    }
    pub fn destroy(manager: *Manager) void {
        manager.closed();
        manager.closing = true;
        if (manager.scan_timer) |timer| timer.remove();
        if (manager.capture_timer) |timer| timer.remove();
        if (manager.conn) |conn| {
            conn.flush() catch {};
            conn.destroy();
        }
        gpa.destroy(manager);
    }
    pub fn opened(manager: *Manager) void {
        if (manager.conn == null or manager.conn.?.closed) {
            if (manager.conn) |conn| conn.destroy();
            manager.conn = dbus.Connection.openSystem(gpa, manager.server.wl_server.getEventLoop(), manager.server.environ) catch {
                manager.conn = null;
                return;
            };
            manager.conn.?.on_disconnect = .{ .owner = manager, .callback = disconnected };
            _ = manager.conn.?.hello(manager, hello) catch manager.conn.?.close();
        } else manager.fetch();
    }
    pub fn closed(manager: *Manager) void {
        manager.stopScan();
        manager.cancelPair();
    }
    fn notify(manager: *Manager) void {
        if (!manager.closing) if (manager.server.input.open_control_center) |cc| if (cc.showingPage(.bluetooth)) cc.refresh();
    }
    fn clearPrompt(manager: *Manager) void {
        if (manager.reply) |*reply| if (manager.conn) |conn| conn.releaseDeferred(reply);
        manager.reply = null;
        manager.prompt = .none;
        manager.code = .{};
    }
    fn reset(manager: *Manager) void {
        // Airplane mode still switches the radios off when the service is gone.
        manager.settleCapture(false);
        manager.epoch +%= 1;
        manager.generation +%= 1;
        manager.clearPrompt();
        if (manager.scan_timer) |timer| timer.timerUpdate(0) catch {};
        manager.scan_path = .{};
        manager.owner = .{};
        manager.available = false;
        manager.agent_ready = false;
        manager.adapter_count = 0;
        manager.count = 0;
        manager.busy = false;
        manager.pairing = null;
        manager.fetching = false;
        manager.again = false;
        manager.restore = .{};
        manager.capturing = null;
        if (manager.capture_timer) |timer| timer.timerUpdate(0) catch {};
        // A fresh operation id, so answers to the old one cannot match.
        manager.airplane.clear();
        manager.request_restore = false;
        manager.request_op = 0;
        manager.request_fetch = 0;
        manager.message = "Bluetooth service is unavailable";
        manager.notify();
    }
    fn disconnected(owner: ?*anyopaque) void {
        const manager: *Manager = @ptrCast(@alignCast(owner.?));
        if (!manager.closing) manager.reset();
    }
    fn hello(owner: ?*anyopaque, conn: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const manager: *Manager = @ptrCast(@alignCast(owner.?));
        const msg = result catch return;
        if (manager.closing or msg.kind != .method_return) return;
        conn.registerSignal(.{ .sender = "org.freedesktop.DBus", .interface = "org.freedesktop.DBus", .member = "NameOwnerChanged", .owner = manager, .callback = ownerChanged }) catch return;
        _ = conn.addMatch("type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='org.bluez'", null, null) catch return;
        conn.registerSignal(.{ .owner = manager, .callback = changed }) catch return;
        _ = conn.addMatch("type='signal',sender='org.bluez'", null, null) catch return;
        inline for (.{ "Release", "Cancel", "RequestPinCode", "RequestPasskey", "DisplayPinCode", "DisplayPasskey", "RequestConfirmation", "RequestAuthorization", "AuthorizeService" }) |member| {
            conn.register(.{ .path = agent_path, .interface = "org.bluez.Agent1", .member = member, .owner = manager, .callback = agent }) catch return;
        }
        var body: wire.Writer = .{ .allocator = gpa };
        defer body.deinit();
        body.string(service) catch return;
        _ = conn.call("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "GetNameOwner", "s", &body, manager, gotOwner, 5000) catch return;
    }
    fn gotOwner(owner: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const manager: *Manager = @ptrCast(@alignCast(owner.?));
        var msg = result catch return;
        if (manager.closing or manager.owner.len != 0 or msg.kind != .method_return) return;
        manager.owner.set(msg.body.string() catch return);
        manager.serviceReady();
    }
    fn ownerChanged(owner: ?*anyopaque, _: *dbus.Connection, msg: wire.Message) !void {
        const manager: *Manager = @ptrCast(@alignCast(owner.?));
        var body = msg.body;
        if (!eq(u8, msg.headers.signature, "sss") or !eq(u8, try body.string(), service)) return;
        _ = try body.string();
        const next = try body.string();
        manager.reset();
        manager.owner.set(next);
        if (next.len > 0) manager.serviceReady();
    }
    fn serviceReady(manager: *Manager) void {
        manager.fetch();
        var body: wire.Writer = .{ .allocator = gpa };
        defer body.deinit();
        body.objectPath(agent_path) catch return;
        body.string("KeyboardDisplay") catch return;
        manager.request("/org/bluez", "org.bluez.AgentManager1", "RegisterAgent", "os", &body, .{}, false, registered, 5000) catch {
            manager.message = "Could not register the pairing agent";
        };
    }
    fn registered(owner: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const pending: *Request = @ptrCast(@alignCast(owner.?));
        defer gpa.destroy(pending);
        const manager = pending.manager;
        if (manager.closing or pending.epoch != manager.epoch) return;
        const msg = result catch {
            manager.message = "Could not register the pairing agent";
            manager.notify();
            return;
        };
        manager.agent_ready = msg.kind == .method_return and manager.fromOwner(msg);
        if (!manager.agent_ready) manager.message = "Pairing is unavailable: could not register the Bluetooth agent";
        manager.notify();
    }
    fn fromOwner(manager: *Manager, msg: wire.Message) bool {
        return manager.owner.len != 0 and eq(u8, manager.owner.slice(), msg.headers.sender orelse "");
    }
    fn changed(owner: ?*anyopaque, _: *dbus.Connection, msg: wire.Message) !void {
        const manager: *Manager = @ptrCast(@alignCast(owner.?));
        if (!manager.fromOwner(msg)) return;
        const iface = msg.headers.interface orelse "";
        if (!eq(u8, iface, properties) and !eq(u8, iface, "org.freedesktop.DBus.ObjectManager")) return;
        if (manager.server.input.open_control_center) |cc| {
            if (cc.showingPage(.bluetooth)) manager.fetch();
        } else if (manager.busy) manager.fetch();
    }
    fn request(manager: *Manager, path: []const u8, iface: []const u8, member: []const u8, sig: []const u8, body: *const wire.Writer, device: Path, pair: bool, callback: dbus.Connection.Callback, timeout: u32) !void {
        const conn = manager.conn orelse return error.Disconnected;
        if (manager.owner.len == 0) return error.Disconnected;
        const pending = try gpa.create(Request);
        errdefer gpa.destroy(pending);
        pending.* = .{
            .manager = manager,
            .epoch = manager.epoch,
            .generation = manager.generation,
            .path = device,
            .pair = pair,
            .op = manager.request_op,
            .restore = manager.request_restore,
            .fetch_seq = manager.request_fetch,
        };
        manager.request_op = 0;
        manager.request_restore = false;
        manager.request_fetch = 0;
        _ = try conn.call(manager.owner.slice(), path, iface, member, sig, body, pending, callback, timeout);
    }
    fn fetch(manager: *Manager) void {
        if (manager.closing) return;
        if (manager.owner.len == 0) {
            manager.fetchDispatchFailed();
            return;
        }
        if (manager.fetching) {
            manager.again = true;
            return;
        }
        manager.fetch_seq +%= 1;
        manager.request_fetch = manager.fetch_seq;
        const body: wire.Writer = .{ .allocator = gpa };
        manager.request("/", "org.freedesktop.DBus.ObjectManager", "GetManagedObjects", "", &body, .{}, false, gotObjects, 5000) catch {
            manager.request_fetch = 0;
            manager.fetching = false;
            manager.fetchDispatchFailed();
            return;
        };
        manager.fetching = true;
    }
    /// A list could not even be requested: an operation waiting for one fails
    /// now instead of waiting for a reply that will never come.
    fn fetchDispatchFailed(manager: *Manager) void {
        if (manager.capturing != null) {
            manager.settleCapture(false);
            return;
        }
        if (manager.airplane.restoring() and manager.airplane.listFailed(manager.airplane.current())) {
            manager.message = "Could not restore Bluetooth after airplane mode";
            manager.notify();
        }
    }
    fn gotObjects(owner: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const pending: *Request = @ptrCast(@alignCast(owner.?));
        defer gpa.destroy(pending);
        const manager = pending.manager;
        if (manager.closing or pending.epoch != manager.epoch) return;
        manager.fetching = false;
        defer {
            manager.notify();
            if (manager.again) {
                manager.again = false;
                manager.fetch();
            }
        }
        // Only the list an operation asked for may settle its capture or start
        // its restore; this reply carries the fetch sequence it answers.
        var fresh = false;
        defer manager.finishFetch(fresh, pending.fetch_seq);
        var msg = result catch {
            manager.message = "Could not read Bluetooth devices";
            return;
        };
        if (!manager.fromOwner(msg) or msg.kind != .method_return or !eq(u8, msg.headers.signature, "a{oa{sa{sv}}}")) return;
        manager.parse(&msg.body) catch {
            manager.message = "Could not read Bluetooth devices";
            return;
        };
        manager.available = true;
        if (eq(u8, manager.message, "Bluetooth service is unavailable")) manager.message = "";
        fresh = true;
    }
    fn parse(manager: *Manager, reader: *wire.Reader) !void {
        var devices: std.ArrayList(Device) = .empty;
        defer devices.deinit(gpa);
        var adapters: std.ArrayList(Adapter) = .empty;
        defer adapters.deinit(gpa);
        var objects = try reader.array(8);
        while (objects.offset < objects.bytes.len) {
            try objects.alignTo(8);
            const path = try objects.objectPath();
            var parsed_device: Device = .{ .path = Path.init(path) };
            var added: Adapter = .{ .path = Path.init(path) };
            var is_device = false;
            var is_adapter = false;
            var interfaces = try objects.array(8);
            while (interfaces.offset < interfaces.bytes.len) {
                try interfaces.alignTo(8);
                const iface = try interfaces.string();
                const device = eq(u8, iface, "org.bluez.Device1");
                const is_adapter_iface = eq(u8, iface, "org.bluez.Adapter1");
                const battery = eq(u8, iface, "org.bluez.Battery1");
                is_device = is_device or device;
                is_adapter = is_adapter or is_adapter_iface;
                var props = try interfaces.array(8);
                while (props.offset < props.bytes.len) {
                    try props.alignTo(8);
                    const key = try props.string();
                    const sig = try props.variant();
                    var value = props;
                    try props.skip(sig);
                    if (device) {
                        if (eq(u8, sig, "s")) {
                            const str = try value.string();
                            if (eq(u8, key, "Alias")) parsed_device.name.set(str) else if (eq(u8, key, "Name") and parsed_device.name.len == 0) parsed_device.name.set(str) else if (eq(u8, key, "Address")) parsed_device.address.set(str) else if (eq(u8, key, "Icon")) parsed_device.icon.set(str);
                        } else if (eq(u8, sig, "o") and eq(u8, key, "Adapter")) parsed_device.adapter.set(try value.objectPath()) else if (eq(u8, sig, "b")) {
                            const on = try value.boolean();
                            if (eq(u8, key, "Paired")) parsed_device.paired = on else if (eq(u8, key, "Connected")) parsed_device.connected = on else if (eq(u8, key, "Trusted")) parsed_device.trusted = on else if (eq(u8, key, "Blocked")) parsed_device.blocked = on;
                        } else if (eq(u8, key, "RSSI") and eq(u8, sig, "n")) parsed_device.rssi = try value.int(i16) else if (eq(u8, key, "UUIDs") and eq(u8, sig, "as")) {
                            var uuids = try value.array(4);
                            while (uuids.offset < uuids.bytes.len) {
                                const uuid = try uuids.string();
                                parsed_device.audio = parsed_device.audio or std.ascii.eqlIgnoreCase(uuid, "0000110b-0000-1000-8000-00805f9b34fb");
                                parsed_device.microphone = parsed_device.microphone or std.ascii.eqlIgnoreCase(uuid, "0000111e-0000-1000-8000-00805f9b34fb") or std.ascii.eqlIgnoreCase(uuid, "00001108-0000-1000-8000-00805f9b34fb");
                                parsed_device.input = parsed_device.input or std.ascii.eqlIgnoreCase(uuid, "00001124-0000-1000-8000-00805f9b34fb") or std.ascii.eqlIgnoreCase(uuid, "00001812-0000-1000-8000-00805f9b34fb");
                            }
                        }
                    } else if (is_adapter_iface) {
                        if (eq(u8, sig, "s") and eq(u8, key, "Alias")) added.name.set(try value.string()) else if (eq(u8, sig, "b") and eq(u8, key, "Powered")) added.powered = try value.boolean() else if (eq(u8, sig, "b") and eq(u8, key, "Discovering")) added.discovering = try value.boolean();
                    } else if (battery and eq(u8, key, "Percentage") and eq(u8, sig, "y")) parsed_device.battery = @min(100, try value.byte());
                }
            }
            if (is_device and devices.items.len < manager.devices.len) try devices.append(gpa, parsed_device);
            if (is_adapter and adapters.items.len < manager.adapters.len) try adapters.append(gpa, added);
        }
        try reader.done();
        manager.count = devices.items.len;
        @memcpy(manager.devices[0..manager.count], devices.items);
        manager.adapter_count = adapters.items.len;
        @memcpy(manager.adapters[0..manager.adapter_count], adapters.items);
    }
    pub fn find(manager: *Manager, path: Path) ?*const Device {
        for (manager.devices[0..manager.count]) |*device| if (eq(u8, path.slice(), device.path.slice())) return device;
        return null;
    }
    pub fn adapter(manager: *Manager, path: Path) ?*const Adapter {
        for (manager.adapters[0..manager.adapter_count]) |*candidate| if (eq(u8, path.slice(), candidate.path.slice())) return candidate;
        return null;
    }
    fn canAct(manager: *Manager) bool {
        return !manager.closing and manager.available and manager.server.locker == null;
    }
    pub fn set(manager: *Manager, path: Path, iface: []const u8, key: []const u8, on: bool) void {
        if (!manager.canAct() or manager.busy) return;
        // BlueZ refuses "Powered" while the adapter's radio is soft-blocked, and
        // this panel is the way back: clear that controller's block first, and
        // report a block we could not clear instead of sending a request that is
        // known to be rejected.
        if (on and eq(u8, iface, "org.bluez.Adapter1") and eq(u8, key, "Powered")) {
            rfkill.unblock(manager.server.io, rfkill.system, std.fs.path.basename(path.slice())) catch |err| switch (err) {
                // A platform without rfkill keeps powering on as before.
                error.Unsupported => {},
                else => {
                    manager.message = "Could not clear the Bluetooth radio block";
                    manager.notify();
                    return;
                },
            };
        }
        var body: wire.Writer = .{ .allocator = gpa };
        defer body.deinit();
        body.string(iface) catch return;
        body.string(key) catch return;
        body.variant("b") catch return;
        body.boolean(on) catch return;
        manager.start(path, properties, "Set", "ssv", &body, false);
    }
    fn start(manager: *Manager, path: Path, iface: []const u8, member: []const u8, sig: []const u8, body: *const wire.Writer, pair: bool) void {
        manager.generation +%= 1;
        manager.request(path.slice(), iface, member, sig, body, path, pair, completed, if (pair) 120000 else 20000) catch {
            manager.message = "Could not send Bluetooth request";
            manager.notify();
            return;
        };
        manager.busy = true;
        manager.message = "";
        if (pair) manager.pairing = path;
        manager.notify();
    }
    /// Reads the adapters BlueZ reports now and hands them to `then`. A service
    /// that cannot answer hands over an empty snapshot, so airplane mode still
    /// switches the radios off.
    pub fn capturePower(manager: *Manager, snapshot: *PowerSnapshot, then: *const fn (*Server) void) void {
        snapshot.* = .{};
        if (manager.closing) return then(manager.server);
        // Never hold the radios to a service that does not answer: without a
        // working timer the capture settles now instead of waiting for one.
        if (manager.capture_timer == null) manager.capture_timer = manager.server.wl_server.getEventLoop().addTimer(*Manager, captureExpired, manager) catch null;
        const capture_start = manager.airplane.beginCapture(manager.capture_timer != null);
        manager.capturing = .{ .snapshot = snapshot, .then = then, .op = manager.airplane.current() };
        if (capture_start == .settle_now) {
            manager.settleCapture(false);
            return;
        }
        const timer = manager.capture_timer orelse {
            manager.settleCapture(false);
            return;
        };
        timer.timerUpdate(500) catch {
            manager.settleCapture(false);
            return;
        };
        manager.airplane.wantFetch(manager.fetch_seq + 1);
        if (manager.owner.len == 0) manager.opened() else manager.fetch();
    }
    fn captureExpired(manager: *Manager) c_int {
        manager.settleCapture(false);
        return 0;
    }
    /// Drops a pending capture without switching the radios off: airplane mode
    /// was turned off again before the service answered.
    pub fn cancelCapture(manager: *Manager) void {
        if (manager.capturing == null) return;
        manager.capturing = null;
        manager.airplane.dropCapture();
        if (manager.capture_timer) |timer| timer.timerUpdate(0) catch {};
    }
    /// Answers a pending capture from the list just read (or with nothing when
    /// it could not be read) and lets airplane mode carry on.
    fn settleCapture(manager: *Manager, fresh: bool) void {
        const capture = manager.capturing orelse return;
        manager.capturing = null;
        if (manager.capture_timer) |timer| timer.timerUpdate(0) catch {};
        const accepted = if (fresh) manager.airplane.answered(capture.op, true) else manager.airplane.abandoned(capture.op);
        // A newer airplane operation owns the radios: drop this answer.
        if (!accepted) return;
        if (fresh) capture.snapshot.record(manager.adapters[0..manager.adapter_count]);
        capture.then(manager.server);
    }
    /// Uses the adapter list just read, but only when it answers the fetch this
    /// operation asked for; an older reply never settles it.
    fn finishFetch(manager: *Manager, fresh: bool, fetch_seq: u64) void {
        if (!manager.airplane.acceptsFetch(fetch_seq)) {
            // Ask again for the list the pending operation needs.
            if (manager.capturing != null or manager.airplane.restoring()) manager.again = true;
            return;
        }
        if (manager.capturing != null) manager.settleCapture(fresh);
        if (!manager.airplane.restoring()) return;
        const op = manager.airplane.current();
        if (fresh) {
            if (manager.airplane.listArrived(op)) manager.powerNext();
        } else if (manager.airplane.listFailed(op)) {
            manager.message = "Could not restore Bluetooth after airplane mode";
            manager.notify();
        }
    }
    /// Powers back on the adapters `snapshot` says were on, one request at a
    /// time: a second `Set` while one is in flight would be dropped.
    pub fn restorePower(manager: *Manager, snapshot: *const PowerSnapshot) void {
        manager.restore = snapshot.*;
        manager.restore.next_index = 0;
        // No usable service: the intent fails now instead of hanging.
        if (!manager.airplane.beginRestore(manager.canAct())) {
            manager.message = "Could not restore Bluetooth after airplane mode";
            manager.notify();
            return;
        }
        // The adapter list may predate airplane mode: read it again so adapters
        // that went away are skipped and ones already on are not asked twice.
        manager.airplane.wantFetch(manager.fetch_seq + 1);
        manager.fetch();
    }
    fn powerNext(manager: *Manager) void {
        const op = manager.airplane.current();
        if (!manager.airplane.restoring() or !manager.airplane.canStart(op) or manager.busy) return;
        if (!manager.canAct()) {
            // The service went away mid-restore: report it once and stop.
            _ = manager.airplane.finished(op, false);
            manager.endRestore();
            return;
        }
        const path = manager.restore.next(manager.adapters[0..manager.adapter_count]) orelse {
            manager.endRestore();
            return;
        };
        manager.airplane.started(op);
        manager.request_restore = true;
        manager.request_op = op;
        manager.set(path, "org.bluez.Adapter1", "Powered", true);
        manager.request_restore = false;
        manager.request_op = 0;
        if (manager.busy) return;
        // The request never started (a radio block it could not clear, say):
        // count it and carry on with the remaining adapters.
        _ = manager.airplane.finished(op, false);
        manager.powerNext();
    }
    fn endRestore(manager: *Manager) void {
        if (manager.airplane.end(manager.airplane.current())) manager.message = "Could not restore Bluetooth after airplane mode";
        manager.notify();
    }
    pub fn deviceAction(manager: *Manager, path: Path, member: []const u8) void {
        if (!manager.canAct() or manager.busy) return;
        const device = manager.find(path) orelse return;
        const owner = manager.adapter(device.adapter) orelse return;
        if (!owner.powered or (eq(u8, member, "Pair") and !manager.agent_ready)) return;
        const body: wire.Writer = .{ .allocator = gpa };
        manager.start(path, "org.bluez.Device1", member, "", &body, eq(u8, member, "Pair"));
    }
    pub fn remove(manager: *Manager, path: Path) void {
        if (!manager.canAct() or manager.busy) return;
        const device = manager.find(path) orelse return;
        var body: wire.Writer = .{ .allocator = gpa };
        defer body.deinit();
        body.objectPath(path.slice()) catch return;
        manager.start(device.adapter, "org.bluez.Adapter1", "RemoveDevice", "o", &body, false);
    }
    fn completed(owner: ?*anyopaque, conn: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const pending: *Request = @ptrCast(@alignCast(owner.?));
        defer gpa.destroy(pending);
        const manager = pending.manager;
        if (manager.closing or pending.epoch != manager.epoch) return;
        // A newer request owns the slot when the generation moved on; its own
        // completion releases it again.
        if (pending.generation != manager.generation) return;
        manager.busy = false;
        // Only the operation that issued this request may advance its restore:
        // an abandoned request releases the slot and nothing else.
        const restoring = pending.restore;
        const op = pending.op;
        if (pending.pair) {
            manager.pairing = null;
            manager.clearPrompt();
        }
        const msg = result catch {
            if (pending.pair) {
                const body: wire.Writer = .{ .allocator = gpa };
                _ = conn.call(manager.owner.slice(), pending.path.slice(), "org.bluez.Device1", "CancelPairing", "", &body, null, ignored, 5000) catch {};
            }
            manager.message = "Bluetooth request timed out or was disconnected";
            if (restoring) _ = manager.airplane.finished(op, false);
            manager.notify();
            manager.powerNext();
            return;
        };
        // The bus itself may reject a call before it reaches bluetoothd.
        const bus_error = msg.kind == .error_reply and eq(u8, msg.headers.sender orelse "", "org.freedesktop.DBus");
        if (!manager.fromOwner(msg) and !bus_error) {
            if (restoring) _ = manager.airplane.finished(op, false);
            manager.notify();
            manager.powerNext();
            return;
        }
        if (msg.kind != .method_return) {
            const name = msg.headers.error_name orelse "";
            // An adapter that went away while airplane mode was on is not an
            // error: the snapshot simply outlived it.
            const gone = std.mem.endsWith(u8, name, "DoesNotExist") or std.mem.endsWith(u8, name, "UnknownObject");
            if (restoring) {
                _ = manager.airplane.finished(op, gone);
            } else manager.message = if (std.mem.endsWith(u8, name, "NotAuthorized") or std.mem.endsWith(u8, name, "AccessDenied")) "Permission denied" else if (std.mem.endsWith(u8, name, "NotReady")) "Bluetooth is off or blocked by the hardware switch" else if (std.mem.endsWith(u8, name, "AuthenticationRejected")) "Pairing was rejected" else if (std.mem.endsWith(u8, name, "AuthenticationCanceled")) "Pairing was cancelled" else "Bluetooth request failed. Check that the device is nearby and ready.";
        } else if (pending.pair and manager.server.locker == null) {
            const body: wire.Writer = .{ .allocator = gpa };
            manager.start(pending.path, "org.bluez.Device1", "Connect", "", &body, false);
        } else if (restoring) {
            _ = manager.airplane.finished(op, true);
        }
        manager.powerNext();
        manager.fetch();
        manager.notify();
    }
    pub fn scan(manager: *Manager, path: Path) void {
        if (!manager.canAct() or manager.scan_path.len != 0) return;
        const found = manager.adapter(path) orelse return;
        if (!found.powered) return;
        if (manager.scan_timer == null) manager.scan_timer = manager.server.wl_server.getEventLoop().addTimer(*Manager, scanExpired, manager) catch return;
        const body: wire.Writer = .{ .allocator = gpa };
        manager.request(path.slice(), "org.bluez.Adapter1", "StartDiscovery", "", &body, path, false, scanned, 5000) catch return;
        manager.scan_path = path;
        manager.scan_timer.?.timerUpdate(30000) catch manager.stopScan();
        manager.notify();
    }
    fn scanned(owner: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const pending: *Request = @ptrCast(@alignCast(owner.?));
        defer gpa.destroy(pending);
        const manager = pending.manager;
        if (manager.closing or pending.epoch != manager.epoch) return;
        const msg = result catch {
            manager.stopScan();
            manager.message = "Could not start discovery";
            manager.notify();
            return;
        };
        if (msg.kind != .method_return) {
            manager.stopScan();
            manager.message = "Could not start discovery";
        } else manager.fetch();
        manager.notify();
    }
    fn scanExpired(manager: *Manager) c_int {
        manager.stopScan();
        return 0;
    }
    pub fn stopScan(manager: *Manager) void {
        if (manager.scan_timer) |timer| timer.timerUpdate(0) catch {};
        if (manager.scan_path.len != 0) if (manager.conn) |conn| {
            const body: wire.Writer = .{ .allocator = gpa };
            _ = conn.call(manager.owner.slice(), manager.scan_path.slice(), "org.bluez.Adapter1", "StopDiscovery", "", &body, null, ignored, 5000) catch {};
        };
        manager.scan_path = .{};
        manager.notify();
    }
    fn ignored(_: ?*anyopaque, _: *dbus.Connection, _: dbus.Connection.Failure!wire.Message) void {}
    pub fn cancelPair(manager: *Manager) void {
        if (manager.reply != null) manager.respond(false, "");
        if (manager.pairing) |path| if (manager.conn) |conn| {
            const body: wire.Writer = .{ .allocator = gpa };
            _ = conn.call(manager.owner.slice(), path.slice(), "org.bluez.Device1", "CancelPairing", "", &body, null, ignored, 5000) catch {};
            manager.generation +%= 1;
            manager.busy = false;
            manager.pairing = null;
        };
        manager.clearPrompt();
        manager.notify();
    }
    fn agent(owner: ?*anyopaque, conn: *dbus.Connection, msg: wire.Message) !void {
        const manager: *Manager = @ptrCast(@alignCast(owner.?));
        const member = msg.headers.member orelse "";
        if (!manager.fromOwner(msg)) {
            try conn.replyError(msg, "org.bluez.Error.Rejected", "Unexpected sender");
            return;
        }
        const empty: wire.Writer = .{ .allocator = gpa };
        if (eq(u8, member, "Cancel") or eq(u8, member, "Release")) {
            manager.clearPrompt();
            if (eq(u8, member, "Release")) manager.agent_ready = false;
            try conn.reply(msg, "", &empty);
            manager.notify();
            return;
        }
        const visible = if (manager.server.input.open_control_center) |cc| cc.showingPage(.bluetooth) and cc.toplevel.in_world and !cc.toplevel.minimized else false;
        var body = msg.body;
        const path = try body.objectPath();
        if (manager.server.locker != null or !visible or manager.pairing == null or !eq(u8, path, manager.pairing.?.slice())) {
            try conn.replyError(msg, "org.bluez.Error.Rejected", "No active pairing request");
            return;
        }
        if (manager.reply != null) {
            try conn.replyError(msg, "org.bluez.Error.Rejected", "A pairing prompt is already open");
            return;
        }
        manager.code = .{};
        if (eq(u8, member, "DisplayPinCode")) {
            manager.code.set(try body.string());
            manager.prompt = .display;
            try conn.reply(msg, "", &empty);
        } else if (eq(u8, member, "DisplayPasskey") or eq(u8, member, "RequestConfirmation")) {
            const code = try body.uint32();
            var buffer: [16]u8 = undefined;
            manager.code.set(try std.fmt.bufPrint(&buffer, "{d:0>6}", .{code}));
            if (eq(u8, member, "DisplayPasskey")) {
                _ = try body.int(u16);
                manager.prompt = .display;
                try conn.reply(msg, "", &empty);
            } else {
                manager.prompt = .confirm;
                manager.reply = try conn.deferReply(msg);
            }
        } else {
            manager.prompt = if (eq(u8, member, "RequestPinCode")) .pin else if (eq(u8, member, "RequestPasskey")) .passkey else .authorize;
            if (eq(u8, member, "AuthorizeService")) _ = try body.string();
            manager.reply = try conn.deferReply(msg);
        }
        manager.notify();
    }
    pub fn respond(manager: *Manager, accept: bool, value: []const u8) void {
        const conn = manager.conn orelse return;
        const reply = if (manager.reply) |*reply_value| reply_value else return;
        var body: wire.Writer = .{ .allocator = gpa };
        defer body.deinit();
        if (!accept or manager.server.locker != null) {
            conn.replyErrorDeferred(reply, "org.bluez.Error.Rejected", "Pairing rejected") catch {};
            manager.clearPrompt();
            manager.notify();
            return;
        }
        const sig: []const u8 = switch (manager.prompt) {
            .pin => blk: {
                if (value.len == 0 or value.len > 16) {
                    manager.message = "Enter a PIN of 1–16 characters";
                    manager.notify();
                    return;
                }
                body.string(value) catch return;
                break :blk "s";
            },
            .passkey => blk: {
                const key = std.fmt.parseInt(u32, value, 10) catch {
                    manager.message = "Enter a numeric passkey";
                    manager.notify();
                    return;
                };
                if (key > 999999 or value.len == 0 or value.len > 6) {
                    manager.message = "Enter a passkey of up to six digits";
                    manager.notify();
                    return;
                }
                body.uint32(key) catch return;
                break :blk "u";
            },
            else => "",
        };
        conn.replyDeferred(reply, sig, &body) catch {
            manager.message = "Could not answer pairing request";
        };
        manager.clearPrompt();
        manager.notify();
    }
};
/// Airplane mode's adapter snapshot, waiting for the next adapter list.
const Capture = struct { snapshot: *PowerSnapshot, then: *const fn (*Server) void, op: u64 };
