//! Noninstalled test daemon for synthetic vault data. It never claims
//! org.freedesktop.secrets, locates a user's vault, or accepts a passphrase
//! from D-Bus/argv. All unlock inputs below are synthetic test constants.
const std = @import("std");
const dbus = @import("dbus");
const wl = @import("wayland").server.wl;
const platform = @import("platform");
const model = @import("secret_service/daemon_state.zig");
const registry = @import("secret_service/session_registry.zig");
const records = @import("secret_service/vault_records.zig");
const local_prompt = @import("secret_service/local_prompt.zig");
const secure = @import("network/secure_allocator.zig").allocator;
const wire = dbus.wire;
const C = dbus.Connection;
const bus_name = "org.rediwm.SecretService.VaultFixture";
const test_password = "synthetic private-bus vault password";

const App = struct {
    state: model.StateType(wire),
    named: bool = false,
    failed: bool = false,
    routes: [registry.max_sessions]Route = @splat(.{}),
    item_routes: [records.max_records]ItemRoute = @splat(.{}),
    prompt_route: PromptRoute = .{},
    prompt_timer: ?*wl.EventSource = null,
    conn: ?*C = null,
    fixture_prompt_accept: bool = false,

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
        try self.prompt_timer.?.timerUpdate(@intCast(local_prompt.lifetime_ms));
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

    fn promptTimeout(self: *App) c_int {
        self.state.expirePrompt();
        const conn = self.conn orelse return 0;
        self.syncPrompt(conn) catch {
            self.failed = true;
            return 0;
        };
        self.emitPrompt(conn) catch {
            self.failed = true;
        };
        return 0;
    }

    // Only the explicit --locked-prompt-accept fixture mode can simulate
    // accepted local consent. The default fixture dismisses instead. No
    // passwords or consent are accepted via a public bus argument.
    fn finishSyntheticPrompt(self: *App, conn: *C, id: u64) !void {
        var accepted = false;
        if (self.fixture_prompt_accept) {
            var prompt = try local_prompt.Controller.init();
            defer prompt.deinit();
            const ticket = try prompt.begin(&self.state.store, .unlock, 0);
            try prompt.append(ticket, .password, 1, test_password);
            prompt.submit(&self.state.store, ticket, 2) catch {
                try self.state.completeLocalPrompt(id, false);
                try self.syncPrompt(conn);
                return self.emitPrompt(conn);
            };
            accepted = true;
        }
        try self.state.completeLocalPrompt(id, accepted);
        try self.syncPrompt(conn);
        if (accepted) {
            try self.syncItems(conn);
            try notifyChange(conn, .unlocked);
        }
        try self.emitPrompt(conn);
    }

    // Only unlocked, existing synthetic items have individual method routes.
    // Reconcile on creation, deletion or lock, not on ordinary reads.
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

    fn hello(owner: ?*anyopaque, conn: *C, result: C.Failure!wire.Message) void {
        const self = from(owner);
        const reply = result catch {
            self.failed = true;
            return;
        };
        if (reply.kind != .method_return) {
            self.failed = true;
            return;
        }
        // Subscribe before taking the service name: no client session can
        // exist before connection retirement notifications are installed.
        _ = conn.subscribe(.{
            .sender = "org.freedesktop.DBus",
            .path = "/org/freedesktop/DBus",
            .interface = "org.freedesktop.DBus",
            .member = "NameOwnerChanged",
            .owner = self,
            .callback = ownerChanged,
        }, self, subscribed) catch {
            self.failed = true;
        };
    }

    fn subscribed(owner: ?*anyopaque, conn: *C, result: C.Failure!wire.Message) void {
        const self = from(owner);
        const reply = result catch {
            self.failed = true;
            return;
        };
        if (reply.kind != .method_return) {
            self.failed = true;
            return;
        }
        // No queueing or replacement, even on the private fixture name.
        _ = conn.requestName(bus_name, 4, self, nameResult) catch {
            self.failed = true;
        };
    }

    fn nameResult(owner: ?*anyopaque, _: *C, result: C.Failure!wire.Message) void {
        const self = from(owner);
        var reply = result catch {
            self.failed = true;
            return;
        };
        self.named = reply.kind == .method_return and (reply.body.uint32() catch 0) == 1;
        reply.body.done() catch {
            self.named = false;
        };
        self.failed = !self.named;
    }

    fn ownerChanged(owner: ?*anyopaque, conn: *C, message: wire.Message) !void {
        if (!std.mem.eql(u8, message.headers.signature, "sss")) return;
        var body = message.body;
        const name = try body.string();
        const previous = try body.string();
        const next = try body.string();
        try body.done();
        if (wire.validUniqueName(name) and std.mem.eql(u8, name, previous) and next.len == 0) {
            const self = from(owner);
            self.state.retire(name);
            self.syncRoutes(conn) catch {
                self.failed = true;
                self.state.lock();
            };
            self.syncPrompt(conn) catch {
                self.failed = true;
                self.state.lock();
            };
        }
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

    fn method(owner: ?*anyopaque, conn: *C, request: wire.Message) !void {
        const self = from(owner);
        if (!self.named) return conn.replyError(request, "org.freedesktop.DBus.Error.AccessDenied", "Vault fixture name is not owned");
        var out: wire.Writer = .{ .allocator = secure };
        defer out.deinit();
        const sig = self.state.handle(request, &out) catch |err| {
            self.syncRoutes(conn) catch {
                self.failed = true;
                self.state.lock();
            };
            self.syncPrompt(conn) catch {
                self.failed = true;
            };
            if (self.state.isLocked()) self.syncItems(conn) catch {
                self.failed = true;
            };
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
            return conn.replyError(request, name, "Vault fixture request could not be completed");
        };
        self.syncRoutes(conn) catch {
            self.failed = true;
            self.state.lock();
            return conn.replyError(request, "org.freedesktop.DBus.Error.Failed", "Session route could not be registered");
        };
        self.syncPrompt(conn) catch {
            self.failed = true;
            self.state.lock();
            return conn.replyError(request, "org.freedesktop.DBus.Error.Failed", "Prompt route could not be reconciled");
        };
        const member = request.headers.member orelse "";
        if (std.mem.eql(u8, member, "CreateItem") or std.mem.eql(u8, member, "Delete") or std.mem.eql(u8, member, "Lock")) {
            self.syncItems(conn) catch {
                self.failed = true;
                self.state.lock();
                return conn.replyError(request, "org.freedesktop.DBus.Error.Failed", "Item route could not be reconciled");
            };
        }
        if (self.state.change) |event| notifyChange(conn, event) catch {
            self.failed = true;
            self.state.lock();
            return conn.replyError(request, "org.freedesktop.DBus.Error.Failed", "Committed change could not be announced");
        };
        conn.reply(request, sig, &out) catch |err| {
            // If the success response cannot be queued, retire the session
            // rather than keeping an inaccessible key.
            self.state.retire(request.headers.sender.?);
            self.syncRoutes(conn) catch {
                self.failed = true;
            };
            self.syncPrompt(conn) catch {
                self.failed = true;
            };
            return err;
        };
        if (self.state.prompt_to_start) |id| {
            self.state.prompt_to_start = null;
            self.finishSyntheticPrompt(conn, id) catch {
                self.failed = true;
                self.state.lock();
            };
        } else self.emitPrompt(conn) catch {
            self.failed = true;
            self.state.lock();
        };
    }
};

pub fn main(init: std.process.Init) !void {
    const args = init.minimal.args.vector;
    if (args.len != 6 or !std.mem.eql(u8, std.mem.span(args[1]), "--fixture-bus") or
        !std.mem.eql(u8, std.mem.span(args[3]), "--fixture-dir")) return error.ExplicitFixtureRequired;
    if (std.c.geteuid() == 0) return error.RunAsDesktopUser;
    const address = std.mem.span(args[2]);
    if (!std.mem.startsWith(u8, address, "unix:path=")) return error.ExplicitFixtureRequired;
    // The test harness supplies a fresh, disposable runtime directory.
    // Refuse ordinary session buses and ordinary vault paths.
    const runtime = init.minimal.environ.getPosix("XDG_RUNTIME_DIR") orelse return error.ExplicitFixtureRequired;
    if (!std.fs.path.isAbsolute(runtime) or !std.mem.startsWith(u8, std.fs.path.basename(runtime), "rediwm-vault-daemon-"))
        return error.ExplicitFixtureRequired;
    const expected_bus = try std.fmt.allocPrint(init.gpa, "unix:path={s}/bus", .{runtime});
    defer init.gpa.free(expected_bus);
    const expected_dir = try std.fmt.allocPrint(init.gpa, "{s}/vault", .{runtime});
    defer init.gpa.free(expected_dir);
    if (!std.mem.eql(u8, address, expected_bus) or !std.mem.eql(u8, std.mem.span(args[4]), expected_dir))
        return error.ExplicitFixtureRequired;
    const mode = std.mem.span(args[5]);
    if (!std.mem.eql(u8, mode, "--seed") and !std.mem.eql(u8, mode, "--reopen") and !std.mem.eql(u8, mode, "--locked") and !std.mem.eql(u8, mode, "--locked-prompt-accept"))
        return error.ExplicitFixtureRequired;
    try platform.process.denyDumps();
    platform.process.ignoreBrokenPipes();
    const dir = try std.Io.Dir.cwd().openDir(init.io, std.mem.span(args[4]), .{ .follow_symlinks = false });
    defer dir.close(init.io);
    const app = try secure.create(App);
    defer secure.destroy(app);
    app.* = .{ .state = try model.StateType(wire).init(dir, init.io, init.gpa), .fixture_prompt_accept = std.mem.eql(u8, mode, "--locked-prompt-accept") };
    defer app.state.deinit();
    // Exercise the same local prompt boundary with synthetic inputs only.
    if (std.mem.eql(u8, mode, "--seed")) {
        var prompt = try local_prompt.Controller.init();
        defer prompt.deinit();
        const ticket = try prompt.begin(&app.state.store, .setup, 0);
        try prompt.append(ticket, .password, 1, test_password);
        try prompt.append(ticket, .confirmation, 1, test_password);
        try prompt.submit(&app.state.store, ticket, 2);
        _ = try app.state.store.create(.{
            .label = "Synthetic private-bus fixture",
            .content_type = "text/plain",
            .value = "synthetic private-bus test value",
            .attributes = &.{.{ .name = "fixture", .value = "durable" }},
        });
    } else if (std.mem.eql(u8, mode, "--reopen")) {
        var prompt = try local_prompt.Controller.init();
        defer prompt.deinit();
        const ticket = try prompt.begin(&app.state.store, .unlock, 0);
        try prompt.append(ticket, .password, 1, test_password);
        try prompt.submit(&app.state.store, ticket, 2);
    }

    const display = try wl.Server.create();
    defer display.destroy();
    const conn = try C.open(secure, display.getEventLoop(), address);
    defer conn.destroy();
    app.conn = conn;
    app.prompt_timer = try display.getEventLoop().addTimer(*App, App.promptTimeout, app);
    defer app.prompt_timer.?.remove();
    conn.wipe_buffers = true;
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
    while (!app.failed and !conn.closed) try display.getEventLoop().dispatch(-1);
    if (app.failed or !app.named) return error.NameNotOwned;
}
