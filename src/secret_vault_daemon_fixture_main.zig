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
const channel = @import("secret_service/prompt_channel.zig");
const Child = @import("session/child.zig");
const lifecycle_actor = @import("secret_service/lifecycle_actor.zig");
const lifecycle_socket = @import("secret_service/lifecycle_socket.zig");
const lifecycle_policy = @import("secret_service/session_guard.zig");
const prompt_request = @import("secret_service/prompt_request.zig");
const startup_gate = @import("secret_service/startup_gate.zig");
const startup_probe = @import("secret_service/startup_probe.zig");
extern fn rediwm_prompt_fixture_spawn([*:0]const u8, u64, *platform.child.Pid, *c_int, *c_int) c_int;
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
    fixture_pipe_mode: bool = false,
    pipe_input: c_int = -1,
    pipe_status: c_int = -1,
    pipe_id: u64 = 0,
    pipe_reader: ?channel.SubmissionReader = null,
    pipe_source: ?*wl.EventSource = null,
    prompt_deadline: u64 = 0,
    loop: ?*wl.EventLoop = null,
    child_path: ?[:0]const u8 = null,
    child: ?*Child = null,
    child_timer: ?*wl.EventSource = null,
    stopping: bool = false,
    control: ?lifecycle_actor.Runtime = null,
    claim_gate: startup_gate.Gate = .{},
    claim_ticket: ?startup_gate.Ticket = null,
    control_source: ?*wl.EventSource = null,
    control_ticket: ?lifecycle_policy.Ticket = null,
    retired_completion: ?prompt_request.Completion = null,
    retired_locked_change: bool = false,

    /// Called only by the trusted lifecycle model after it has locked state.
    /// Retire actual registered method routes and owned prompt transport;
    /// Child.watch remains the sole reaper while the loop is live.
    pub fn retireRoutesAndPrompt(self: *App) !void {
        self.control_ticket = null;
        if (self.state.prompt_completion) |completion| {
            if (completion.dismissed) self.retired_completion = completion;
        }
        if (self.state.change) |event| {
            if (event == .locked) self.retired_locked_change = true;
        }
        self.retirePipe(.cancelled);
        self.prompt_deadline = 0;
        const conn = self.conn orelse return error.NoConnection;
        lifecycle_actor.retireRoutes(conn, &self.routes, &self.item_routes, &self.prompt_route);
        if (self.prompt_timer) |timer| try timer.timerUpdate(0);
        if (self.child_timer) |timer| try timer.timerUpdate(0);
        // Never flush an older success/secret frame after trusted lock.
        try lifecycle_actor.rejectQueuedOutput(conn);
    }

    pub fn dropConnection(self: *App) void {
        self.retired_completion = null;
        self.retired_locked_change = false;
        self.stopping = true;
        if (self.control_source) |source| source.remove();
        self.control_source = null;
        if (self.conn) |conn| conn.close();
    }

    fn drainControl(self: *App) lifecycle_socket.Drain {
        const control = if (self.control) |*value| value else return .quiet;
        const result = control.drain(&self.state, self);
        if (result != .retired) return result;
        const conn = self.conn orelse {
            control.stop(&self.state, self);
            return .stopped;
        };
        // A drained burst may contain more than one lock. Preserve only the
        // retired dismissal, never any previously queued success.
        self.state.prompt_completion = self.retired_completion;
        self.retired_completion = null;
        self.state.change = null;
        self.emitPrompt(conn) catch {
            control.stop(&self.state, self);
            return .stopped;
        };
        if (self.retired_locked_change) {
            self.retired_locked_change = false;
            notifyChange(conn, .locked) catch {
                control.stop(&self.state, self);
                return .stopped;
            };
        }
        return result;
    }

    fn controlReady(_: c_int, _: wl.EventMask, self: *App) c_int {
        _ = self.drainControl();
        return 0;
    }

    /// Separate drains before read and write, even if the bus fd callback
    /// was selected before the private control fd by the event loop.
    fn guardedBusFd(_: c_int, mask: wl.EventMask, self: *App) c_int {
        const conn = self.conn orelse return 0;
        if (self.drainControl() == .stopped or conn.closed) return 0;
        if (mask.readable) conn.read() catch conn.close();
        if (!conn.closed and self.drainControl() != .stopped and mask.writable)
            conn.write() catch conn.close();
        if (mask.hangup or mask.@"error") conn.close();
        if (!conn.closed) conn.interest() catch conn.close();
        if (conn.closed) if (self.control) |*control| control.stop(&self.state, self);
        return 0;
    }

    fn stopRequested(_: c_int, self: *App) c_int {
        self.stopping = true;
        return 0;
    }

    fn shutdownChild(self: *App) void {
        if (self.child) |child| {
            const pid = child.pid;
            child.signal(.KILL);
            child.cancel();
            self.child = null;
            // Only at daemon shutdown, never in the event-loop request path.
            platform.child.killAndReap(pid);
        }
    }

    fn childTimeout(self: *App) c_int {
        if (self.child) |child| child.signal(.KILL);
        return 0;
    }

    fn childExited(owner: ?*anyopaque, _: *Child, status: ?u32) void {
        const self = from(owner);
        self.child = null;
        if (self.child_timer) |timer| timer.timerUpdate(0) catch {
            self.failed = true;
        };
        std.log.info("synthetic prompt child reaped ({s})", .{if (status != null) "collected" else "no status"});
        if (self.pipe_id != 0) {
            if (self.conn) |conn| self.completePipe(conn, self.pipe_id, .cancelled);
        }
    }

    fn spawnChild(self: *App, id: u64) !void {
        const path = self.child_path orelse return error.NoPrompt;
        if (self.child != null or self.pipe_input >= 0 or self.pipe_status >= 0) return error.PromptBusy;
        var pid: platform.child.Pid = 0;
        if (rediwm_prompt_fixture_spawn(path.ptr, id, &pid, &self.pipe_input, &self.pipe_status) != 0)
            return error.PromptSpawnFailed;
        self.pipe_id = id;
        errdefer self.retirePipe(.failed);
        self.child = Child.watch(self.state.store.allocator, self.loop.?, pid, self, childExited) catch |err| {
            platform.child.killAndReap(pid);
            return err;
        };
    }

    fn retirePipe(self: *App, status: channel.Status) void {
        self.closePipe(status);
        if (self.child) |child| child.signal(.KILL);
    }

    fn closePipe(self: *App, status: channel.Status) void {
        if (self.pipe_source) |source| source.remove();
        self.pipe_source = null;
        if (self.pipe_reader) |*reader| reader.deinit();
        self.pipe_reader = null;
        if (self.pipe_input >= 0) _ = std.c.close(self.pipe_input);
        self.pipe_input = -1;
        if (self.pipe_status >= 0) {
            if (self.pipe_id != 0) {
                std.log.info("synthetic prompt retired: {s}", .{@tagName(status)});
                const packet = channel.encodeStatus(self.pipe_id, status);
                channel.writeAll(self.pipe_status, &packet) catch {};
            }
            _ = std.c.close(self.pipe_status);
        }
        self.pipe_status = -1;
        self.pipe_id = 0;
    }

    fn startPipe(self: *App, id: u64) !void {
        if (self.control) |*control| {
            self.control_ticket = control.beginPrompt() orelse return error.NoPrompt;
        }
        if (self.child_path != null) try self.spawnChild(id);
        if (self.pipe_id != id or self.pipe_input < 0 or self.pipe_status < 0 or self.pipe_source != null)
            return error.NoPrompt;
        self.pipe_reader = try channel.SubmissionReader.init();
        errdefer self.retirePipe(.failed);
        self.pipe_source = try self.loop.?.addFd(*App, self.pipe_input, .{ .readable = true }, pipeReady, self);
    }

    fn pipeReady(_: c_int, _: wl.EventMask, self: *App) c_int {
        if (self.drainControl() != .quiet) return 0;
        const conn = self.conn orelse return 0;
        const pending = self.state.prompts.pending orelse {
            self.retirePipe(.cancelled);
            return 0;
        };
        if (!pending.started or pending.id != self.pipe_id or channel.nowMs(self.state.store.io) >= self.prompt_deadline) {
            if (self.control) |*control| control.cancelPrompt();
            self.control_ticket = null;
            self.state.expirePrompt();
            self.retirePipe(.expired);
            self.syncPrompt(conn) catch {
                self.failed = true;
            };
            self.emitPrompt(conn) catch {
                self.failed = true;
            };
            return 0;
        }
        const ticket: local_prompt.Ticket = .{ .mode = .unlock, .generation = pending.id };
        const frame = self.pipe_reader.?.readReady(self.pipe_input, ticket) catch |err| {
            std.log.info("synthetic prompt frame rejected: {s}", .{@errorName(err)});
            self.completePipe(conn, pending.id, .failed);
            return 0;
        };
        const value = frame orelse return 0;
        // This is a disposable fixture, not a general password provider. No
        // arbitrary user passphrase may unlock it; only its known test value.
        const result: channel.Status = if (value.action == .cancel) .cancelled else if (!std.mem.eql(u8, value.password, test_password)) .authentication_failed else blk: {
            var controller = local_prompt.Controller.init() catch |err| {
                std.log.info("synthetic prompt controller init failed: {s}", .{@errorName(err)});
                break :blk .failed;
            };
            defer controller.deinit();
            const now = channel.nowMs(self.state.store.io);
            const local_ticket = controller.begin(&self.state.store, .unlock, now) catch |err| {
                std.log.info("synthetic prompt begin failed: {s}", .{@errorName(err)});
                break :blk .failed;
            };
            controller.append(local_ticket, .password, now, test_password) catch break :blk .failed;
            controller.submit(&self.state.store, local_ticket, now) catch |err| {
                std.log.info("synthetic prompt authentication failed: {s}", .{@errorName(err)});
                break :blk .failed;
            };
            if (channel.nowMs(self.state.store.io) >= self.prompt_deadline) {
                self.state.store.lock();
                break :blk .expired;
            }
            break :blk .success;
        };
        self.completePipe(conn, pending.id, result);
        return 0;
    }

    fn completePipe(self: *App, conn: *C, id: u64, result: channel.Status) void {
        // Authentication may have taken time. Drain before exposing its result
        // on either bus or prompt pipe. Retirement already closes that pipe.
        if (self.drainControl() != .quiet) return;
        if (self.control) |*control| {
            if (result == .success) {
                const local_ticket = self.control_ticket orelse {
                    control.stop(&self.state, self);
                    return;
                };
                if (!control.finishPrompt(&self.state, self, local_ticket)) return;
            } else control.cancelPrompt();
            self.control_ticket = null;
        }
        // Detach the status pipe while reconciling the retired request.
        // Success is never sent unless the authenticated store and bus agree.
        const status_fd = self.pipe_status;
        self.pipe_status = -1;
        defer if (status_fd >= 0) {
            _ = std.c.close(status_fd);
        };
        self.closePipe(.cancelled);
        var status = result;
        self.completePipeState(conn, id, result == .success) catch {
            self.failed = true;
            self.state.lock();
            status = .failed;
        };
        if (self.child != null) {
            if (self.child_timer) |timer| timer.timerUpdate(30000) catch {
                self.failed = true;
            };
        }
        // The status FD is detached into this stack frame. If the lifecycle
        // changes now, defer closes it without publishing a stale success.
        if (self.drainControl() != .quiet) return;
        std.log.info("synthetic graphical prompt result: {s}", .{@tagName(status)});
        if (status_fd >= 0) {
            const packet = channel.encodeStatus(id, status);
            channel.writeAll(status_fd, &packet) catch {};
        }
    }

    fn completePipeState(self: *App, conn: *C, id: u64, accepted: bool) !void {
        try self.state.completeLocalPrompt(id, accepted);
        try self.syncPrompt(conn);
        if (accepted) {
            try self.syncItems(conn);
            try notifyChange(conn, .unlocked);
        }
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
        if (self.pipe_id != 0 and self.pipe_id != id) {
            self.retirePipe(.cancelled);
            if (self.control) |*control| control.cancelPrompt();
            self.control_ticket = null;
        }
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
        self.prompt_deadline = channel.nowMs(self.state.store.io) + local_prompt.lifetime_ms;
        if (self.fixture_pipe_mode and self.pipe_input >= 0) self.pipe_id = id;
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
        if (self.drainControl() != .quiet) return 0;
        if (self.control) |*control| control.cancelPrompt();
        self.control_ticket = null;
        self.state.expirePrompt();
        if (self.pipe_id != 0) self.retirePipe(.expired);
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
        const valid = reply.kind == .method_return and std.mem.eql(u8, reply.headers.signature, "u");
        const value = if (valid) reply.body.uint32() catch 0 else 0;
        const complete = blk: {
            reply.body.done() catch break :blk false;
            break :blk true;
        };
        self.named = valid and complete and value == 1;
        if (self.claim_ticket) |ticket| {
            self.claim_ticket = null;
            self.named = self.claim_gate.claimResult(ticket, if (valid and complete) startup_probe.claimReply(value) else .unavailable);
        }
        self.failed = !self.named;
    }

    fn ownerChanged(owner: ?*anyopaque, conn: *C, message: wire.Message) !void {
        if (from(owner).drainControl() == .stopped) return;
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
        if (self.drainControl() == .stopped) return;
        if (!self.named) return conn.replyError(request, "org.freedesktop.DBus.Error.AccessDenied", "Vault fixture name is not owned");
        if (self.control) |*control| {
            const member = request.headers.member orelse "";
            if (!control.interactive() and !std.mem.eql(u8, member, "ReadAlias") and
                !std.mem.eql(u8, member, "Get") and !std.mem.eql(u8, member, "GetAll") and
                !std.mem.eql(u8, member, "Introspect"))
                return conn.replyError(request, "org.freedesktop.DBus.Error.AccessDenied", "Trusted desktop is not interactive");
        }
        var out: wire.Writer = .{ .allocator = secure };
        defer out.deinit();
        const sig = self.state.handle(request, &out) catch |err| {
            if (self.drainControl() == .stopped) return;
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
        switch (self.drainControl()) {
            .stopped => return,
            .retired => return conn.replyError(request, "org.freedesktop.DBus.Error.AccessDenied", "Trusted lifecycle retired request"),
            .quiet => {},
        }
        if (self.control) |*control| {
            if (self.state.isLocked() and std.mem.eql(u8, request.headers.member orelse "", "Lock")) control.localVaultLocked();
        }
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
        if (self.drainControl() != .quiet) return;
        if (self.state.prompt_to_start) |id| {
            self.state.prompt_to_start = null;
            if (self.fixture_pipe_mode) {
                self.startPipe(id) catch |err| {
                    std.log.info("synthetic prompt event source failed: {s}", .{@errorName(err)});
                    self.completePipe(conn, id, .failed);
                };
                return;
            }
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
    if ((args.len != 6 and args.len != 7 and args.len != 9 and args.len != 10) or !std.mem.eql(u8, std.mem.span(args[1]), "--fixture-bus") or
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
    const pipe_mode = std.mem.eql(u8, mode, "--locked-prompt-pipe");
    const controlled = std.mem.eql(u8, mode, "--locked-prompt-controlled");
    const child_mode = std.mem.eql(u8, mode, "--locked-prompt-child") or controlled;
    if (pipe_mode != (args.len == 10) or child_mode != (args.len == 7 or args.len == 9) or controlled != (args.len == 9)) return error.ExplicitFixtureRequired;
    if (!pipe_mode and !child_mode and !std.mem.eql(u8, mode, "--seed") and !std.mem.eql(u8, mode, "--reopen") and !std.mem.eql(u8, mode, "--locked") and !std.mem.eql(u8, mode, "--locked-prompt-accept"))
        return error.ExplicitFixtureRequired;
    try platform.process.denyDumps();
    platform.process.ignoreBrokenPipes();
    var inherited_control: ?lifecycle_actor.Runtime = null;
    defer if (inherited_control) |*control| control.close();
    if (controlled) {
        if (!std.mem.eql(u8, std.mem.span(args[7]), "--lifecycle-fd")) return error.ExplicitFixtureRequired;
        const fd = try std.fmt.parseInt(c_int, std.mem.span(args[8]), 10);
        inherited_control = try lifecycle_actor.Runtime.claimInherited(fd);
    }
    // Controlled synthetic provider rechecks the disposable name twice on
    // fresh connections. This does not acquire org.freedesktop.secrets or
    // read the vault. The actual claim remains DO_NOT_QUEUE on its own bus.
    var claim_gate: startup_gate.Gate = .{};
    const claim_ticket: ?startup_gate.Ticket = if (controlled) startup_probe.prepareClaim(&claim_gate, .{
        .session = .normal_desktop,
        .qualified_provider_installed = true, // disposable fixture only
    }, init.gpa, address, bus_name) orelse return error.ProviderUnavailable else null;
    const dir = try std.Io.Dir.cwd().openDir(init.io, std.mem.span(args[4]), .{ .follow_symlinks = false });
    defer dir.close(init.io);
    const app = try secure.create(App);
    defer secure.destroy(app);
    app.* = .{ .state = try model.StateType(wire).init(dir, init.io, init.gpa), .fixture_prompt_accept = std.mem.eql(u8, mode, "--locked-prompt-accept") };
    defer app.state.deinit();
    app.claim_gate = claim_gate;
    app.claim_ticket = claim_ticket;
    app.control = inherited_control;
    inherited_control = null;
    defer if (app.control) |*control| control.close();
    // The harness owns the disposable graphical child. No bus argument
    // controls descriptors, executable paths, or the fixture environment.
    if (pipe_mode) {
        if (!std.mem.eql(u8, std.mem.span(args[6]), "--input-fd") or
            !std.mem.eql(u8, std.mem.span(args[8]), "--status-fd")) return error.ExplicitFixtureRequired;
        const input = try fixtureFd(std.mem.span(args[7]), .RDONLY);
        const status = try fixtureFd(std.mem.span(args[9]), .WRONLY);
        if (input == status) return error.ExplicitFixtureRequired;
        app.fixture_pipe_mode = true;
        app.pipe_input = input;
        app.pipe_status = status;
    }
    if (child_mode) {
        const path = std.mem.span(args[6]);
        if (!std.fs.path.isAbsolute(path) or !std.mem.eql(u8, std.fs.path.basename(path), "rediwm-secret-prompt-ui-fixture"))
            return error.ExplicitFixtureRequired;
        app.child_path = path;
        app.fixture_pipe_mode = true;
    }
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
    app.loop = display.getEventLoop();
    defer app.shutdownChild();
    defer app.retirePipe(.cancelled);
    app.prompt_timer = try display.getEventLoop().addTimer(*App, App.promptTimeout, app);
    defer app.prompt_timer.?.remove();
    app.child_timer = try display.getEventLoop().addTimer(*App, App.childTimeout, app);
    defer app.child_timer.?.remove();
    const term = try display.getEventLoop().addSignal(*App, @backingInt(std.posix.SIG.TERM), App.stopRequested, app);
    defer term.remove();
    const intr = try display.getEventLoop().addSignal(*App, @backingInt(std.posix.SIG.INT), App.stopRequested, app);
    defer intr.remove();
    conn.wipe_buffers = true;
    defer if (app.control_source) |source| source.remove();
    if (app.control) |*control| {
        app.control_source = try app.loop.?.addFd(*App, control.receiver.fd.?, .{ .readable = true }, App.controlReady, app);
        try lifecycle_actor.installBusSource(conn, app.loop.?, *App, App.guardedBusFd, app);
        if (app.drainControl() == .stopped) return error.LifecycleRetired;
    }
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
    while (!app.failed and !app.stopping and !conn.closed) try display.getEventLoop().dispatch(-1);
    if (app.control) |*control| control.stop(&app.state, app);
    if (app.failed or !app.named) return error.NameNotOwned;
}

fn fixtureFd(value: []const u8, access: std.posix.ACCMODE) !c_int {
    const fd = try std.fmt.parseInt(c_int, value, 10);
    if (fd <= 2) return error.ExplicitFixtureRequired;
    const stat = platform.fs.statFd(fd) orelse return error.ExplicitFixtureRequired;
    if (stat.mode & std.posix.S.IFMT != std.posix.S.IFIFO or stat.uid != std.c.geteuid())
        return error.ExplicitFixtureRequired;
    const raw = std.c.fcntl(fd, std.posix.F.GETFL);
    if (raw < 0) return error.ExplicitFixtureRequired;
    const flags: std.posix.O = @bitCast(@as(u32, @intCast(raw)));
    if (flags.ACCMODE != access or !flags.NONBLOCK) return error.ExplicitFixtureRequired;
    return fd;
}
