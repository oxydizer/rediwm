//! Pending per-peer waits and deadline-driven drag sequences.

const std = @import("std");
const wl = @import("wayland").server.wl;
const platform = @import("platform");
const protocol = @import("protocol.zig");
const a = std.heap.c_allocator;
const drag_sequence = @import("native_drag_sequence.zig");
const nowMs = platform.clock.monotonicMs;
const Server = @import("native_server.zig");
const max_backlog = Server.max_backlog;
const DragPort = Server.DragPort;
const Caller = Server.Caller;
const Client = Server.Client;

pub const Drag = struct {
    client: *Client,
    plan: drag_sequence.Plan,
    port: DragPort,
    caller: Caller,
    timer: *wl.EventSource,
    arena: std.heap.ArenaAllocator,
    next: u8 = 1,

    pub fn begin(client: *Client, id: ?protocol.RequestId, args: @FieldType(protocol.Action, "drag")) !?protocol.Response {
        const port = client.server.port.test_drag orelse return error.Unsupported;
        if (client.sandbox != null) return error.PermissionDenied;
        if (client.drag != null) return error.Busy;
        const context = client.server.port.context;
        const plan = try port.prepare(context, client.id, args);
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const caller = try (Caller{ .client = client.id, .request = id }).own(arena.allocator());
        const drag = try a.create(Drag);
        errdefer a.destroy(drag);
        const timer = try client.server.loop.addTimer(*Drag, advance, drag);
        errdefer timer.remove();
        drag.* = .{ .client = client, .plan = plan, .port = port, .caller = caller, .timer = timer, .arena = arena };
        // Preflight excluded any pre-existing button lease for this caller.
        errdefer port.cancel(context, client.id);
        try port.step(context, client.id, plan, 0);
        try timer.timerUpdate(drag_sequence.interval_ms);
        client.drag = drag;
        return null;
    }

    fn detach(self: *Drag, failed: bool) void {
        self.client.drag = null;
        self.timer.remove();
        if (failed) self.port.cancel(self.client.server.port.context, self.caller.client);
    }

    pub fn free(self: *Drag) void {
        self.arena.deinit();
        a.destroy(self);
    }

    pub fn cancel(self: *Drag) void {
        self.detach(true);
        self.free();
    }

    fn finish(self: *Drag, result: anyerror!void) void {
        const failed = if (result) |_| false else |_| true;
        const server = self.client.server;
        self.detach(failed);
        // Reply can retire the client on write failure; the drag has already
        // detached and owns its request ID until this call returns.
        server.reply(self.caller, result);
        self.free();
    }

    fn advance(self: *Drag) c_int {
        const server = self.client.server;
        if (self.client.closing or self.client.revoked) {
            self.cancel();
            return 0;
        }
        if (server.port.locked(server.port.context)) {
            self.finish(error.SessionLocked);
            return 0;
        }
        self.port.step(server.port.context, self.caller.client, self.plan, self.next) catch |err| {
            self.finish(err);
            return 0;
        };
        if (self.next == drag_sequence.release) {
            self.finish({});
            return 0;
        }
        self.next += 1;
        self.timer.timerUpdate(drag_sequence.interval_ms) catch |err| self.finish(err);
        return 0;
    }
};

pub const Wait = struct {
    client: *Client,
    slot: usize,
    id: ?protocol.RequestId,
    condition: protocol.WaitCondition,
    epoch: u64,
    start: i64,
    deadline: i64,
    timer: *wl.EventSource,
    arena: std.heap.ArenaAllocator,
    failure: ?anyerror = null,
    layout: ?u64 = null,
    after_ticket: u64 = 0,
    frame_reply: bool = false,
    launch_token: ?u64 = null,
    widget_layout: ?u64 = null,

    fn success(condition: protocol.WaitCondition, elapsed: u64) protocol.Response {
        return .{ .ok = .{ .wait_for = .{ .condition = @tagName(condition), .elapsed_ms = elapsed } } };
    }

    pub fn begin(client: *Client, id: ?protocol.RequestId, params: protocol.WaitForParams) !?protocol.Response {
        return register(client, id, params, false);
    }

    pub fn beginFrame(client: *Client, id: ?protocol.RequestId, params: protocol.WaitForFrameParams) !?protocol.Response {
        return register(client, id, .{ .condition = .{ .output_frame = .{ .output = params.output } }, .timeout_ms = params.timeout_ms }, true);
    }

    fn register(client: *Client, id: ?protocol.RequestId, params: protocol.WaitForParams, frame_reply: bool) !?protocol.Response {
        const server = client.server;
        const observer = server.port.observer orelse return error.Unsupported;
        if (client.sandbox != null) return error.PermissionDenied;
        const epoch = try observer.epoch(server.port.context);
        var condition = params.condition;
        var widget_layout: ?u64 = null;
        var launch_token: ?u64 = null;
        const layout: ?u64 = switch (condition) {
            .window_mapped, .window_closed, .window_focused, .window_geometry_settled => null,
            .notification_count => if (server.port.service_query != null) null else return error.Unsupported,
            .control_center_opened, .control_center_closed => if (server.port.shell_action != null or server.port.test_settings_panel != null) null else return error.Unsupported,
            .menu_opened, .menu_closed, .power_menu_opened, .power_menu_closed, .catalog_published => if (server.port.shell_action != null or server.port.test_motion != null) null else return error.Unsupported,
            .launch_started => |args| blk: {
                if (server.port.test_motion == null or observer.launch_started == null) return error.Unsupported;
                const token = observer.launch_token orelse return error.Unsupported;
                launch_token = try token(server.port.context, client.id, args.desktop_id);
                break :blk null;
            },
            .widget_present, .widget_absent, .widget_state, .panel_settled => blk: {
                if (server.port.test_motion == null or observer.widget_wait == null) return error.Unsupported;
                // One outstanding retained-tree predicate per connection.
                // Consume only the normal wait deadline, no polling timer.
                for (client.waits) |pending| if (pending) |existing| {
                    if (existing.widget_layout != null) return error.Busy;
                };
                const generation = observer.frame_layout orelse return error.Unsupported;
                widget_layout = try generation(server.port.context);
                break :blk null;
            },
            .wallpaper_presented => blk: {
                const generation = observer.frame_layout orelse return error.Unsupported;
                _ = try generation(server.port.context);
                break :blk null;
            },
            .output_frame => |args| blk: {
                const generation = observer.frame_layout orelse return error.Unsupported;
                const exists = observer.output_exists orelse return error.Unsupported;
                if (args.output) |name| if (!exists(server.port.context, name)) return error.UnknownOutput;
                break :blk try generation(server.port.context);
            },
            else => return error.Unsupported,
        };
        const start = nowMs();
        const ready = if (launch_token) |token|
            try observer.launch_started.?(server.port.context, client.id, token)
        else if (widget_layout != null)
            try observer.widget_wait.?(server.port.context, condition)
        else
            layout == null and observer.matches(server.port.context, condition);
        if (ready) {
            if (widget_layout) |scope| {
                if (!client.validReply() or client.revoked) return error.Closed;
                client.wait_layout = scope;
            }
            if (condition == .wallpaper_presented) {
                if (!client.validReply() or client.revoked) return error.Closed;
                client.wait_layout = try observer.frame_layout.?(server.port.context);
            }
            client.wait_epoch = epoch;
            return success(condition, 0);
        }
        if (params.timeout_ms > std.math.maxInt(i32)) return error.InvalidRequest;
        const slot = for (client.waits, 0..) |item, i| {
            if (item == null) break i;
        } else return .{ .err = "Busy: wait limit per client reached" };
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const alloc = arena.allocator();
        const owned = if (id) |rid| try rid.clone(alloc) else null;
        if (condition == .window_mapped) {
            const args = &condition.window_mapped;
            if (args.app_id) |app| args.app_id = try alloc.dupe(u8, app);
            if (args.title) |title| args.title = try alloc.dupe(u8, title);
        }
        if (condition == .launch_started) {
            if (condition.launch_started.desktop_id) |name| condition.launch_started.desktop_id = try alloc.dupe(u8, name);
        }
        switch (condition) {
            .widget_present => |*args| args.path = try alloc.dupe(u8, args.path),
            .widget_absent => |*args| args.path = try alloc.dupe(u8, args.path),
            .widget_state => |*args| {
                args.path = try alloc.dupe(u8, args.path);
                args.field = try alloc.dupe(u8, args.field);
                if (args.equals == .string) args.equals.string = try alloc.dupe(u8, args.equals.string);
            },
            .panel_settled => |*args| args.panel = try alloc.dupe(u8, args.panel),
            else => {},
        }
        if (condition == .notification_count) {
            const args = &condition.notification_count;
            if (args.app_name) |app| args.app_name = try alloc.dupe(u8, app);
            if (args.summary) |summary| args.summary = try alloc.dupe(u8, summary);
        }
        if (condition == .output_frame) {
            if (condition.output_frame.output) |name| condition.output_frame.output = try alloc.dupe(u8, name);
        }
        const wait = try a.create(Wait);
        errdefer a.destroy(wait);
        const timer = try server.loop.addTimer(*Wait, expired, wait);
        errdefer timer.remove();
        const deadline = start + @as(i64, @intCast(params.timeout_ms));
        try timer.timerUpdate(@intCast(@max(1, deadline - nowMs())));
        wait.* = .{ .client = client, .slot = slot, .epoch = epoch, .start = start, .deadline = deadline, .condition = condition, .id = owned, .arena = arena, .timer = timer, .layout = layout, .after_ticket = if (layout != null) server.frame_ticket else 0, .frame_reply = frame_reply, .launch_token = launch_token, .widget_layout = widget_layout };
        client.waits[slot] = wait;
        server.pending += 1;
        if (layout != null) server.frame_pending += 1;
        return null;
    }

    pub fn authorized(self: *Wait) !void {
        const port = &self.client.server.port;
        if (port.locked(port.context)) return error.SessionLocked;
        const observer = port.observer orelse return error.Unsupported;
        if (try observer.epoch(port.context) != self.epoch) return error.Unavailable;
        const layout_scope = if (self.layout != null) self.layout else self.widget_layout;
        if (layout_scope) |layout| {
            const generation = observer.frame_layout orelse return error.Unsupported;
            if (try generation(port.context) != layout) return error.Unavailable;
        } else if (self.condition == .wallpaper_presented) {
            // Wallpaper is a private presentation proof even without a frame
            // correlation ticket. Recheck automation on every observation.
            const generation = observer.frame_layout orelse return error.Unsupported;
            _ = try generation(port.context);
        }
    }

    pub fn present(self: *Wait, name: []const u8, seq: u64) !void {
        if (self.failure) |err| return self.finish(.{ .err = @errorName(err) });
        self.authorized() catch |err| return self.finish(.{ .err = @errorName(err) });
        const now = nowMs();
        if (now >= self.deadline) return self.timeout();
        // Do not overwrite the fence on an older queued response.
        if (!self.client.validReply() or self.client.revoked) return error.Closed;
        self.client.wait_epoch = self.epoch;
        self.client.wait_layout = self.layout;
        const elapsed: u64 = @intCast(now - self.start);
        return self.finish(if (self.frame_reply) .{ .ok = .{ .wait_for_frame = .{ .output = name, .frame_seq = seq, .elapsed_ms = elapsed } } } else success(self.condition, elapsed));
    }

    pub fn timeout(self: *Wait) !void {
        if (self.launch_token != null) return self.finish(.{ .err = "Timeout: launch not started" });
        if (self.layout != null) return self.finish(.{ .err = if (self.frame_reply) "Timeout: frame presentation not received" else "Timeout: output frame not received" });
        if (self.condition == .notification_count) return self.finish(.{ .err = "Timeout: notification count condition not met" });
        var buf: [256]u8 = undefined;
        const diagnostic = switch (self.condition) {
            .menu_opened => "Timeout: start menu not open",
            .menu_closed => "Timeout: start menu not closed",
            .power_menu_opened => "Timeout: power menu not open",
            .power_menu_closed => "Timeout: power menu not closed",
            .catalog_published => "Timeout: catalog not published",
            .wallpaper_presented => "Timeout: wallpaper not presented",
            .widget_present => "Timeout: widget not present",
            .widget_absent => "Timeout: widget still present",
            .widget_state => "Timeout: widget state not matched",
            .panel_settled => "Timeout: panel not settled",
            .control_center_opened => "Timeout: control center not open",
            .control_center_closed => "Timeout: control center not closed",
            else => @import("protocol_wait.zig").windowTimeout(self.condition, @intCast(self.deadline - self.start), &buf),
        };
        return self.finish(.{ .err = diagnostic });
    }

    fn expired(self: *Wait) c_int {
        const client = self.client;
        self.check(true) catch client.destroy();
        return 0;
    }

    pub fn check(self: *Wait, timer_fired: bool) !void {
        if (self.failure) |err| return self.finish(.{ .err = @errorName(err) });
        self.authorized() catch |err| return self.finish(.{ .err = @errorName(err) });
        const port = &self.client.server.port;
        const matched = if (self.launch_token) |token|
            (port.observer.?.launch_started orelse return self.finish(.{ .err = "Unsupported" }))(port.context, self.client.id, token) catch |err|
                return self.finish(.{ .err = @errorName(err) })
        else if (self.widget_layout != null)
            (port.observer.?.widget_wait orelse return self.finish(.{ .err = "Unsupported" }))(port.context, self.condition) catch |err| return self.finish(.{ .err = @errorName(err) })
        else
            self.layout == null and port.observer.?.matches(port.context, self.condition);
        const now = nowMs();
        if (now >= self.deadline) return self.timeout();
        if (matched) {
            if (self.widget_layout) |scope| {
                if (!self.client.validReply() or self.client.revoked) return error.Closed;
                self.client.wait_layout = scope;
            }
            if (self.condition == .wallpaper_presented) {
                if (!self.client.validReply() or self.client.revoked) return error.Closed;
                self.client.wait_layout = try port.observer.?.frame_layout.?(port.context);
            }
            self.client.wait_epoch = self.epoch;
            return self.finish(success(self.condition, @intCast(now - self.start)));
        }
        // A timer can round down. Keep the original absolute deadline.
        if (timer_fired) try self.timer.timerUpdate(@intCast(self.deadline - now));
    }

    fn finish(self: *Wait, response: protocol.Response) !void {
        const client = self.client;
        try protocol.stringifyResponseWithId(self.id, response, client.writer());
        if (client.output.items.len > max_backlog) return error.SlowReader;
        client.interest();
        self.cancel();
    }

    pub fn cancel(self: *Wait) void {
        self.client.waits[self.slot] = null;
        self.client.server.pending -= 1;
        if (self.layout != null) self.client.server.frame_pending -= 1;
        self.timer.remove();
        self.arena.deinit();
        a.destroy(self);
    }
};
