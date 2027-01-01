//! Standalone unprivileged Secret Service. One event-loop owner serializes
//! the store, bus routes and local editor. No external unlock entry point.
const std = @import("std");
const dbus = @import("dbus");
const wl = @import("wayland").server.wl;
const model = @import("daemon_state.zig");
const registry = @import("session_registry.zig");
const records = @import("vault_records.zig");
const local = @import("local_prompt.zig");
const discovery = @import("provider_discovery.zig");
const startup = @import("startup_gate.zig");
const secure = @import("../network/secure_allocator.zig").allocator;
const channel = @import("prompt_channel.zig");
const login_unlock = @import("login_unlock_attempt.zig");
const wire = dbus.wire;
const C = dbus.Connection;
const bus = dbus.connection.bus_name;
const path_bus = dbus.connection.bus_path;
const bus_name = discovery.service_name;
const alloc = std.heap.c_allocator;

pub const UI = struct {
    owner: *anyopaque,
    open: *const fn (*anyopaque, local.Ticket) bool,
    quiet: *const fn (*anyopaque) bool,
    close: *const fn (*anyopaque) void,
    login_ready: ?*const fn (*anyopaque) void = null,
};

// Only the single filesystem socket in the login user's private runtime
// directory. No abstract sockets, alternate addresses or escaped paths.
fn privateBus(io: std.Io, runtime: []const u8, address: []const u8) !void {
    const uid = std.c.geteuid();
    if (uid == 0 or uid != std.c.getuid() or runtime.len < 2 or runtime[0] != '/' or
        std.mem.indexOfAny(u8, runtime, "%,;\x00") != null) return error.UnsafeBus;
    var buf: [128]u8 = undefined;
    const expected = try std.fmt.bufPrint(&buf, "unix:path={s}/bus", .{runtime});
    if (!std.mem.eql(u8, address, expected)) return error.UnsafeBus;
    const dir = try std.Io.Dir.openDirAbsolute(io, runtime, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io);
    const info = @import("platform").fs.statFd(dir.handle) orelse return error.UnsafeBus;
    if (info.uid != uid or info.mode & 0o077 != 0) return error.UnsafeBus;
    const socket = @import("platform").fs.statAt(dir.handle, "bus", false) orelse return error.UnsafeBus;
    if (socket.uid != uid or socket.mode & std.posix.S.IFMT != std.posix.S.IFSOCK) return error.UnsafeBus;
}

pub const App = struct {
    state: model.StateType(wire),
    named: bool = false,
    routes: [registry.max_sessions]Route = @splat(.{}),
    item_routes: [records.max_records]ItemRoute = @splat(.{}),
    prompt_route: PromptRoute = .{},
    prompt_timer: ?*wl.EventSource = null,
    conn: ?*C = null,
    ui: UI,
    dir: std.Io.Dir,
    io: std.Io,
    loop: *wl.EventLoop,
    opener: dbus.Opener = .{},
    gate: startup.Gate = .{},
    claim: startup.Ticket = undefined,
    controller: local.Controller,
    ticket: ?local.Ticket = null,
    remote: ?u64 = null,
    blocked: bool = false,
    retired: bool = false,
    checks: [16]Check = @splat(.{}),

    /// Takes ownership of dir on success only. Host has verified the normal
    /// desktop login and the user's enable setting before calling.
    pub fn create(io: std.Io, dir: std.Io.Dir, runtime: []const u8, address: []const u8, loop: *wl.EventLoop, ui: UI) !*App {
        try privateBus(io, runtime, address);
        const self = try alloc.create(App);
        errdefer alloc.destroy(self);
        var controller = try local.Controller.init();
        errdefer controller.deinit();
        self.* = .{ .state = try model.StateType(wire).init(dir, io, alloc), .controller = controller, .ui = ui, .dir = dir, .io = io, .loop = loop };
        errdefer self.state.deinit();
        self.state.negotiate_locked = true;
        self.claim = self.gate.begin(.{ .enabled = true, .session = .normal_desktop, .qualified_provider_installed = true }) orelse return error.Disabled;
        self.prompt_timer = try loop.addTimer(*App, timeout, self);
        errdefer self.prompt_timer.?.remove();
        try self.opener.start(alloc, loop, address, false, self, opened);
        return self;
    }

    pub fn destroy(self: *App) void {
        self.fail();
        self.opener.cancel();
        if (self.conn) |conn| conn.destroy();
        self.prompt_timer.?.remove();
        self.controller.deinit();
        self.state.deinit();
        self.dir.close(self.io);
        alloc.destroy(self);
    }

    fn fail(self: *App) void {
        if (self.retired) return;
        self.retired = true;
        self.named = false;
        self.gate.retire();
        self.dismiss();
        self.state.retireForLifecycle();
        if (self.conn) |conn| conn.close();
    }

    fn disconnected(raw: ?*anyopaque) void {
        from(raw).fail();
    }

    fn opened(raw: ?*anyopaque, result: anyerror!*C) void {
        const self = from(raw);
        const conn = result catch return self.fail();
        self.conn = conn;
        conn.on_disconnect = .{ .owner = self, .callback = disconnected };
        conn.wipe_buffers = true;
        @import("lifecycle_actor.zig").installBusSource(conn, self.loop, *App, busFd, self) catch return self.fail();
        self.register(conn) catch return self.fail();
    }

    fn quiet(self: *App) bool {
        return !self.retired and self.ui.quiet(self.ui.owner);
    }

    fn busFd(_: c_int, mask: wl.EventMask, self: *App) c_int {
        const conn = self.conn orelse return 0;
        if (!self.quiet()) return 0;
        if (mask.readable) conn.read() catch conn.close();
        if (!conn.closed and mask.writable and self.quiet()) conn.write() catch conn.close();
        if (mask.hangup or mask.@"error") conn.close();
        if (!conn.closed) conn.interest() catch conn.close();
        return 0;
    }

    fn register(app: *App, conn: *C) !void {
        inline for (.{ "ReadAlias", "SearchItems", "Lock", "OpenSession", "GetSecrets", "Unlock", "CreateCollection", "SetAlias" }) |member|
            try conn.register(.{ .path = model.service_path, .interface = model.service_interface, .member = member, .owner = app, .callback = App.method });
        inline for (.{ model.service_path, model.collection_path, model.default_path }) |path| {
            inline for (.{ "Get", "GetAll" }) |member|
                try conn.register(.{ .path = path, .interface = model.properties_interface, .member = member, .owner = app, .callback = App.method });
            try conn.register(.{ .path = path, .interface = model.introspect_interface, .member = "Introspect", .owner = app, .callback = App.method });
        }
        inline for (.{ model.collection_path, model.default_path }) |path| {
            inline for (.{ "SearchItems", "CreateItem", "Delete" }) |member|
                try conn.register(.{ .path = path, .interface = model.collection_interface, .member = member, .owner = app, .callback = App.method });
        }

        try app.syncItems(conn);
        _ = try conn.hello(app, App.hello);
    }

    fn hello(raw: ?*anyopaque, conn: *C, result: C.Failure!wire.Message) void {
        const self = from(raw);
        const msg = result catch return self.fail();
        if (!std.mem.eql(u8, msg.headers.sender orelse "", bus)) return self.fail();
        if (msg.kind != .method_return) return self.fail();
        _ = conn.subscribe(.{ .sender = bus, .path = path_bus, .interface = bus, .member = "NameOwnerChanged",
            .owner = self, .callback = ownerChanged }, self, subscribed) catch return self.fail();
    }

    fn subscribed(raw: ?*anyopaque, conn: *C, result: C.Failure!wire.Message) void {
        const self = from(raw);
        const msg = result catch return self.fail();
        if (!std.mem.eql(u8, msg.headers.sender orelse "", bus)) return self.fail();
        if (msg.kind != .method_return) return self.fail();
        self.probe(conn);
    }

    fn probe(self: *App, conn: *C) void {
        const body: wire.Writer = .{ .allocator = alloc };
        _ = conn.callWithFlags(bus, path_bus, bus, "ListActivatableNames", "", &body, self, activation, 5000, wire.flag_no_auto_start) catch return self.fail();
    }

    fn activation(raw: ?*anyopaque, conn: *C, result: C.Failure!wire.Message) void {
        const self = from(raw);
        const msg = result catch return self.fail();
        if (!std.mem.eql(u8, msg.headers.sender orelse "", bus)) return self.fail();
        if (discovery.isActivatable(msg) catch true) return self.fail();
        var body: wire.Writer = .{ .allocator = alloc };
        defer body.deinit();
        body.string(bus_name) catch return self.fail();
        _ = conn.callWithFlags(bus, path_bus, bus, "NameHasOwner", "s", &body, self, ownerReply, 5000, wire.flag_no_auto_start) catch return self.fail();
    }

    fn ownerReply(raw: ?*anyopaque, conn: *C, result: C.Failure!wire.Message) void {
        const self = from(raw);
        const msg = result catch return self.fail();
        if (!std.mem.eql(u8, msg.headers.sender orelse "", bus)) return self.fail();
        if (discovery.hasOwner(msg) catch true) return self.fail();
        if (self.gate.phase == .probing) {
            if (!self.gate.observed(self.claim, .none)) return self.fail();
            return self.probe(conn);
        }
        if (!self.gate.rechecked(self.claim, .none) or !self.gate.consume(self.claim)) return self.fail();
        _ = conn.requestName(bus_name, 4, self, nameResult) catch return self.fail();
    }

    fn nameResult(raw: ?*anyopaque, _: *C, result: C.Failure!wire.Message) void {
        const self = from(raw);
        var msg = result catch return self.fail();
        if (!std.mem.eql(u8, msg.headers.sender orelse "", bus)) return self.fail();
        if (msg.kind != .method_return or !std.mem.eql(u8, msg.headers.signature, "u")) return self.fail();
        const value = msg.body.uint32() catch return self.fail();
        msg.body.done() catch return self.fail();
        if (value != 1 or !self.gate.claimResult(self.claim, .primary_owner)) return self.fail();
        self.named = true;
        // Before servicing application requests, permit the worker's one
        // private login attempt. Ordinary test/UI hosts have no callback.
        if (self.ui.login_ready) |ready| ready(self.ui.owner);
    }

    fn ownerChanged(raw: ?*anyopaque, conn: *C, message: wire.Message) !void {
        const self = from(raw);
        if (!std.mem.eql(u8, message.headers.sender orelse "", bus)) return;
        if (!std.mem.eql(u8, message.headers.signature, "sss")) return;
        var body = message.body;
        const name = try body.string();
        const previous = try body.string();
        const next = try body.string();
        try body.done();
        if (self.named and std.mem.eql(u8, name, bus_name) and !std.mem.eql(u8, next, conn.unique_name orelse "")) return self.fail();
        if (wire.validUniqueName(name) and std.mem.eql(u8, name, previous) and next.len == 0) {
            self.invalidateChecks(name);
            self.state.retire(name);
            self.syncRoutes(conn) catch return self.fail();
            self.syncPrompt(conn) catch return self.fail();
        }
    }

    pub fn setBlocked(self: *App, blocked: bool) void {
        self.blocked = blocked;
        if (blocked) self.lock();
    }

    pub fn lock(self: *App) void {
        if (self.named) @import("lifecycle_actor.zig").rejectQueuedOutput(self.conn.?) catch return self.fail();
        self.invalidateChecks(null);
        self.dismiss();
        self.state.retireForLifecycle();
        if (self.named) self.sync(self.conn.?) catch self.fail();
    }

    fn dismiss(self: *App) void {
        self.controller.retire();
        self.remote = null;
        if (self.ticket == null) return;
        self.ticket = null;
        self.prompt_timer.?.timerUpdate(0) catch {};
        self.ui.close(self.ui.owner);
    }

    /// Only the compositor shortcut can initiate first-use setup. A client
    /// Prompt request may ask to unlock an existing vault, never initialize.
    pub fn manual(self: *App) !void {
        if (self.state.prompts.pending != null) self.cancelPrompt();
        if (!self.state.isLocked()) return self.lock();
        try self.begin(null);
    }

    /// Read-only status for the compositor's Settings UI. No secret leaves the worker.
    pub fn vaultPresent(self: *App) bool {
        return (self.state.store.vault.store.presence() catch return false) == .existing;
    }

    /// Only a trusted local compositor request initiates password rotation.
    /// Lock and retire any existing client sessions before collecting input.
    pub fn manualRotate(self: *App) !void {
        if (!self.named or self.blocked or self.ticket != null) return error.Unavailable;
        if (try self.state.store.vault.store.presence() != .existing) return error.VaultMissing;
        self.lock();
        try self.beginMode(null, .rotate);
    }

    fn begin(self: *App, id: ?u64) !void {
        if (!self.named or self.blocked or self.ticket != null) return error.Unavailable;
        const mode: local.Mode = switch (try self.state.store.vault.store.presence()) {
            .absent => if (id == null) .setup else return error.VaultMissing,
            .existing => .unlock,
            .recovery_required => return error.RecoveryRequired,
        };
        try self.beginMode(id, mode);
    }

    fn beginMode(self: *App, id: ?u64, mode: local.Mode) !void {
        if (!self.named or self.blocked or self.ticket != null or (id != null and mode == .rotate)) return error.Unavailable;
        const ticket = try self.controller.begin(&self.state.store, mode, channel.nowMs(self.io));
        errdefer self.controller.retire();
        try self.prompt_timer.?.timerUpdate(@intCast(local.lifetime_ms));
        if (!self.ui.open(self.ui.owner, ticket)) return error.Unavailable;
        self.ticket = ticket;
        self.remote = id;
    }

    pub fn submit(self: *App, password: []const u8, confirmation: []const u8) !void {
        return self.submitWithOld(password, confirmation, "");
    }

    pub fn submitWithOld(self: *App, password: []const u8, confirmation: []const u8, old_password: []const u8) !void {
        const ticket = self.ticket orelse return error.NoPrompt;
        errdefer self.cancelPrompt();
        self.invalidateChecks(null);
        const now = channel.nowMs(self.io);
        try self.controller.append(ticket, .password, now, password);
        if (ticket.mode != .unlock) try self.controller.append(ticket, .confirmation, now, confirmation);
        if (ticket.mode == .rotate) try self.controller.append(ticket, .old_password, now, old_password);
        try self.controller.submit(&self.state.store, ticket, now);
        if (!self.quiet()) {
            self.state.lock();
            return error.ControlPending;
        }
        if (self.remote) |id| {
            self.state.completeLocalPrompt(id, true) catch {
                self.fail();
                return error.NoPrompt;
            };
        } else self.state.change = .unlocked;
        self.dismiss();
        self.sync(self.conn.?) catch {
            self.fail();
            return error.Unavailable;
        };
    }

    fn loginCurrent(raw: *anyopaque) bool {
        const self: *App = @ptrCast(@alignCast(raw));
        return self.named and !self.blocked and self.ticket == null and
            self.conn != null and !self.conn.?.closed and self.quiet();
    }

    /// Internal worker entry only, never registered on the bus. The caller
    /// has already verified the originating root PAM relay and opt-in.
    pub fn loginUnlock(self: *App, attempt: *login_unlock.Attempt, credential: []u8) void {
        self.invalidateChecks(null);
        const result = attempt.run(&self.state.store, .{
            .enabled = true,
            .normal_user_session = true,
            .qualified_local_adapter = true,
            .own_provider_verified = self.named,
            .local_login_verified = true,
            .method = .password,
        }, credential, self, loginCurrent);
        if (result != .authenticated) return;
        self.state.change = .unlocked;
        self.sync(self.conn.?) catch self.fail();
    }

    pub fn cancelPrompt(self: *App) void {
        self.dismiss();
        self.state.expirePrompt();
        if (self.named) self.sync(self.conn.?) catch self.fail();
    }

    fn timeout(self: *App) c_int {
        self.cancelPrompt();
        return 0;
    }

    fn sync(self: *App, conn: *C) !void {
        try self.syncRoutes(conn);
        try self.syncPrompt(conn);
        if (self.state.change) |change| {
            self.state.change = null;
            try self.syncItems(conn);
            try notifyChange(conn, change);
        } else if (self.state.isLocked()) try self.syncItems(conn);
        try self.emitPrompt(conn);
    }

    const Route = struct {
        app: ?*App = null,
        id: u64 = 0,
        path: [128]u8 = undefined,

        fn close(owner: ?*anyopaque, conn: *C, request: wire.Message) !void {
            const route: *Route = @ptrCast(@alignCast(owner.?));
            try method(route.app.?, conn, request);
        }
    };

    const ItemRoute = struct {
        app: ?*App = null,
        id: u64 = 0,
        path: [128]u8 = undefined,

        fn dispatch(owner: ?*anyopaque, conn: *C, request: wire.Message) !void {
            const route: *ItemRoute = @ptrCast(@alignCast(owner.?));
            try method(route.app.?, conn, request);
        }
    };

    const PromptRoute = struct {
        app: ?*App = null,
        id: u64 = 0,
        path: [128]u8 = undefined,

        fn dispatch(owner: ?*anyopaque, conn: *C, request: wire.Message) !void {
            const route: *PromptRoute = @ptrCast(@alignCast(owner.?));
            try method(route.app.?, conn, request);
        }
    };

    fn syncPrompt(self: *App, conn: *C) !void {
        const id = if (self.state.prompts.pending) |request| request.id else 0;
        const route = &self.prompt_route;
        if (route.id == id) return;
        if (self.remote != null and self.remote != id) self.dismiss();
        conn.unregisterMethodsByOwner(route);
        route.id = 0;
        try self.prompt_timer.?.timerUpdate(0);
        if (id == 0) return;
        const path = try model.StateType(wire).promptPath(&route.path, id);
        route.app = self;
        errdefer conn.unregisterMethodsByOwner(route);
        inline for (.{ "Prompt", "Dismiss" }) |member|
            try conn.register(.{ .path = path, .interface = model.prompt_interface, .member = member, .owner = route, .callback = PromptRoute.dispatch });
        try conn.register(.{ .path = path, .interface = model.introspect_interface, .member = "Introspect", .owner = route, .callback = PromptRoute.dispatch });
        try self.prompt_timer.?.timerUpdate(@intCast(local.lifetime_ms));
        route.id = id;
    }

    fn emitPrompt(self: *App, conn: *C) !void {
        const completion = self.state.prompt_completion orelse return;
        self.state.prompt_completion = null;
        var buf: [128]u8 = undefined;
        const path = try model.StateType(wire).promptPath(&buf, completion.request.id);
        var body: wire.Writer = .{ .allocator = secure };
        defer body.deinit();
        try model.StateType(wire).encodePromptCompletion(completion, &body);
        // Completion is addressed only to the original unique bus owner.
        try conn.send(.signal, 0, conn.allocateSerial(), .{
            .path = path,
            .interface = model.prompt_interface,
            .member = "Completed",
            .signature = "bv",
            .destination = completion.request.ownerName(),
        }, &body);
    }

    fn syncItems(self: *App, conn: *C) !void {
        var ids: [records.max_records]u64 = undefined;
        const active = try self.state.activeItems(&ids);
        for (&self.item_routes) |*route| {
            if (route.id != 0 and std.mem.indexOfScalar(u64, active, route.id) == null) {
                conn.unregisterMethodsByOwner(route);
                route.id = 0;
            }
        }
        for (active) |id| {
            var exists = false;
            var free: ?*ItemRoute = null;
            for (&self.item_routes) |*route| {
                if (route.id == id) exists = true;
                if (route.id == 0 and free == null) free = route;
            }
            if (exists) continue;
            const route = free orelse return error.LimitExceeded;
            const path = try model.StateType(wire).itemPath(&route.path, id);
            route.app = self;
            errdefer conn.unregisterMethodsByOwner(route);
            inline for (.{ "GetSecret", "SetSecret", "Delete" }) |member|
                try conn.register(.{ .path = path, .interface = model.item_interface, .member = member, .owner = route, .callback = ItemRoute.dispatch });
            inline for (.{ "Get", "GetAll", "Set" }) |member|
                try conn.register(.{ .path = path, .interface = model.properties_interface, .member = member, .owner = route, .callback = ItemRoute.dispatch });
            try conn.register(.{ .path = path, .interface = model.introspect_interface, .member = "Introspect", .owner = route, .callback = ItemRoute.dispatch });
            route.id = id;
        }
    }

    // Each registered path owns stable storage and a distinct handler owner.
    // Reconcile before answering OpenSession, Close, or Lock, and immediately
    // after a client disconnect. No retired handler can accumulate.
    fn syncRoutes(self: *App, conn: *C) !void {
        var ids: [registry.max_sessions]u64 = undefined;
        const active = self.state.sessions.activeIds(&ids);
        for (&self.routes) |*route| {
            if (route.id != 0 and std.mem.indexOfScalar(u64, active, route.id) == null) {
                conn.unregisterMethodsByOwner(route);
                route.id = 0;
            }
        }
        for (active) |id| {
            var exists = false;
            var free: ?*Route = null;
            for (&self.routes) |*route| {
                if (route.id == id) exists = true;
                if (route.id == 0 and free == null) free = route;
            }
            if (exists) continue;
            const route = free orelse return error.LimitExceeded;
            const path = try model.StateType(wire).sessionPath(&route.path, id);
            route.app = self;
            try conn.register(.{ .path = path, .interface = model.session_interface, .member = "Close", .owner = route, .callback = Route.close });
            errdefer conn.unregisterMethodsByOwner(route);
            try conn.register(.{ .path = path, .interface = model.introspect_interface, .member = "Introspect", .owner = route, .callback = Route.close });
            route.id = id;
        }
    }

    fn from(owner: ?*anyopaque) *App {
        return @ptrCast(@alignCast(owner.?));
    }

    // Signals carry only object IDs and invalidated property names, never
    // secret bytes or the contents of labels or attribute dictionaries.
    fn invalidate(conn: *C, path: []const u8, iface: []const u8, names: []const []const u8) !void {
        var body: wire.Writer = .{ .allocator = secure };
        defer body.deinit();
        try body.string(iface);
        const changed = try body.beginArray(8);
        try body.endArray(changed);
        const invalidated = try body.beginArray(4);
        for (names) |name| try body.string(name);
        try body.endArray(invalidated);
        try conn.signal(path, model.properties_interface, "PropertiesChanged", "sa{sv}as", &body);
    }

    fn notifyChange(conn: *C, event: model.Change) !void {
        if (event == .locked or event == .unlocked) {
            try invalidate(conn, model.collection_path, model.collection_interface, &.{ "Locked", "Items", "Created", "Modified" });
            try invalidate(conn, model.default_path, model.collection_interface, &.{ "Locked", "Items", "Created", "Modified" });
            return;
        }
        const id = switch (event) {
            inline .created, .changed, .deleted, .label, .attributes => |value| value,
            .locked, .unlocked => unreachable,
        };
        var buf: [128]u8 = undefined;
        const path = try model.StateType(wire).itemPath(&buf, id);
        var body: wire.Writer = .{ .allocator = secure };
        defer body.deinit();
        try body.objectPath(path);
        const member: []const u8 = switch (event) {
            .created => "ItemCreated",
            .deleted => "ItemDeleted",
            else => "ItemChanged",
        };
        try conn.signal(model.collection_path, model.collection_interface, member, "o", &body);
        switch (event) {
            .created, .deleted => {
                try invalidate(conn, model.collection_path, model.collection_interface, &.{ "Items", "Modified" });
                try invalidate(conn, model.default_path, model.collection_interface, &.{ "Items", "Modified" });
            },
            .label => try invalidate(conn, path, model.item_interface, &.{ "Label", "Modified" }),
            .attributes => try invalidate(conn, path, model.item_interface, &.{ "Attributes", "Modified" }),
            .changed => try invalidate(conn, path, model.item_interface, &.{ "Label", "Attributes", "Modified" }),
            .locked, .unlocked => unreachable,
        }
        switch (event) {
            .label, .attributes, .changed => {
                try invalidate(conn, model.collection_path, model.collection_interface, &.{"Modified"});
                try invalidate(conn, model.default_path, model.collection_interface, &.{"Modified"});
            },
            else => {},
        }
    }

    const Check = struct {
        app: *App = undefined,
        frame: ?[]u8 = null,
        sender: []const u8 = "",
        stale: bool = false,

        fn clear(self: *Check) void {
            if (self.frame) |frame| secure.free(frame);
            self.* = .{};
        }
    };

    fn invalidateChecks(self: *App, sender: ?[]const u8) void {
        for (&self.checks) |*check| {
            if (check.frame != null and (sender == null or std.mem.eql(u8, sender.?, check.sender)))
                check.stale = true;
        }
    }

    // The decoder's reader retains the complete frame. Copy it into bounded
    // locked storage only until the bus daemon vouches for this unique name.
    fn method(raw: ?*anyopaque, conn: *C, request: wire.Message) !void {
        const self = from(raw);
        const sender = request.headers.sender orelse return error.MissingSender;
        if (!self.named or self.blocked or !wire.validUniqueName(sender))
            return conn.replyError(request, "org.freedesktop.DBus.Error.AccessDenied", "Vault unavailable");
        const check = for (&self.checks) |*slot| {
            if (slot.frame == null) break slot;
        } else return conn.replyError(request, "org.freedesktop.DBus.Error.LimitsExceeded", "Vault busy");
        if (request.body.bytes.len > 1024 * 1024) return error.MessageTooLarge;
        check.* = .{ .app = self, .frame = try secure.dupe(u8, request.body.bytes) };
        errdefer check.clear();
        const copy = try wire.decode(check.frame.?);
        check.sender = copy.headers.sender.?;
        var body: wire.Writer = .{ .allocator = alloc };
        defer body.deinit();
        try body.string(sender);
        _ = try conn.call(bus, path_bus, bus, "GetConnectionUnixUser", "s", &body, check, checked, 5000);
    }

    fn sameUser(result: C.Failure!wire.Message) bool {
        var msg = result catch return false;
        if (msg.kind != .method_return or !std.mem.eql(u8, msg.headers.sender orelse "", bus) or
            !std.mem.eql(u8, msg.headers.signature, "u")) return false;
        const uid = msg.body.uint32() catch return false;
        msg.body.done() catch return false;
        return uid == std.c.geteuid();
    }

    fn checked(raw: ?*anyopaque, conn: *C, result: C.Failure!wire.Message) void {
        const check: *Check = @ptrCast(@alignCast(raw.?));
        defer check.clear();
        if (conn.closed) return;
        const self = check.app;
        const request = wire.decode(check.frame.?) catch return self.fail();
        if (!self.quiet() or check.stale or !sameUser(result)) {
            conn.replyError(request, "org.freedesktop.DBus.Error.AccessDenied", "Caller unavailable") catch self.fail();
            return;
        }
        self.dispatchChecked(conn, request) catch self.fail();
    }

    fn dispatchChecked(self: *App, conn: *C, request: wire.Message) !void {
        // A private EXTERNAL-authenticated user bus supplies unique senders.
        // Sessionless mutations share its user boundary, never a claimed app ID.
        if (!self.named or self.blocked or !wire.validUniqueName(request.headers.sender orelse ""))
            return conn.replyError(request, "org.freedesktop.DBus.Error.AccessDenied", "Vault unavailable");
        const member = request.headers.member orelse "";
        if (self.ticket != null and self.remote == null and std.mem.eql(u8, member, "Unlock"))
            return conn.replyError(request, "org.freedesktop.DBus.Error.LimitsExceeded", "Local prompt busy");
        var out: wire.Writer = .{ .allocator = secure };
        defer out.deinit();
        const sig = self.state.handle(request, &out) catch |err| {
            self.sync(conn) catch return self.fail();
            const name = switch (err) {
                error.NoSuchItem => "org.freedesktop.Secret.Error.NoSuchObject",
                error.NoSession => "org.freedesktop.Secret.Error.NoSession",
                error.NoPrompt => "org.freedesktop.Secret.Error.NoSuchObject",
                error.PromptBusy => "org.freedesktop.DBus.Error.LimitsExceeded",
                error.CryptoUnavailable, error.EncryptionFailed, error.VaultChanged, error.VaultBusy, error.DurabilityUncertain => "org.freedesktop.DBus.Error.Failed",
                error.VaultLocked => "org.freedesktop.Secret.Error.IsLocked",
                error.NotSupported => "org.freedesktop.DBus.Error.NotSupported",
                error.UnknownMethod => "org.freedesktop.DBus.Error.UnknownMethod",
                error.PropertyReadOnly => "org.freedesktop.DBus.Error.PropertyReadOnly",
                error.UnknownProperty => "org.freedesktop.DBus.Error.UnknownProperty",
                error.LimitExceeded => "org.freedesktop.DBus.Error.LimitsExceeded",
                error.OutOfMemory => "org.freedesktop.DBus.Error.NoMemory",
                else => "org.freedesktop.DBus.Error.InvalidArgs",
            };
            return conn.replyError(request, name, "Vault request rejected");
        };
        if (!self.quiet()) return self.fail();
        if (std.mem.eql(u8, member, "Lock") and self.state.isLocked()) {
            self.invalidateChecks(null);
            self.dismiss();
        }
        self.sync(conn) catch return self.fail();
        conn.reply(request, sig, &out) catch return self.fail();
        if (self.state.prompt_to_start) |id| {
            self.state.prompt_to_start = null;
            self.begin(id) catch self.cancelPrompt();
        }
    }
};
