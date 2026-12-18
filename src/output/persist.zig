//! Two-phase display persistence: validate/stage on the config worker, test
//! and commit hardware on the compositor, then publish on the worker.
const std = @import("std");
const Server = @import("../Server.zig");
const Output = @import("../Output.zig");
const layout = @import("layout.zig");
const wlr = @import("wlroots");
const config = @import("config");
const protocol = @import("../ipc/protocol.zig");
const allocator = std.heap.c_allocator;
const log = std.log.scoped(.output);

pub const Request = struct {
    id: usize,
    patch: config.output_config.Patch = .{},
    wayland: ?@import("../output_management.zig").Request = null,
};

pub const Reply = union(enum) {
    settings: u64,
    welcome: u64,
    wayland: u64,
    ipc: struct { client_id: u64, request_id: ?protocol.RequestId },
};

pub fn submit(server: *Server, requests: []const Request, reply: Reply) !void {
    return start(server, requests, reply, &.{});
}

/// Snapshot carrying only IDs; windows and outputs may disappear while waiting.
pub const Carried = struct { window: u64, output: usize, from: wlr.Box, x: i32, y: i32, layout_x: i32, layout_y: i32 };

pub fn start(server: *Server, requests: []const Request, reply: Reply, carried: []const Carried) !void {
    const disk = server.config_disk orelse return error.ConfigDiskUnavailable;
    const lease = try disk.beginExclusive();
    errdefer disk.endExclusive(lease);
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const owned = try a.dupe(Request, requests);
    // The connector name is captured from the live output before staging.
    for (owned) |*request| request.patch.output = "";
    var reply_owned = reply;
    if (reply_owned == .ipc) {
        if (reply_owned.ipc.request_id) |request_id| if (request_id == .string) {
            reply_owned.ipc.request_id = .{ .string = try a.dupe(u8, request_id.string) };
        };
    }
    const owned_carried = try a.dupe(Carried, carried);
    const tx = try a.create(Transaction);
    tx.* = .{
        .arena = arena,
        .lease = lease,
        .requests = owned,
        .reply = reply_owned,
        .carried = owned_carried,
    };
    if (!try enqueueNext(server, tx)) {
        finish(server, tx, null);
        tx.destroy();
        return;
    }
}

fn liveOutput(server: *Server, id: usize) ?*Output {
    var outputs = server.outputs.iterator(.forward);
    while (outputs.next()) |output| if (output.id == id) return output;
    return null;
}

const Transaction = struct {
    arena: std.heap.ArenaAllocator,
    lease: u64,
    requests: []const Request,
    reply: Reply,
    carried: []const Carried,
    cursor: usize = 0,

    fn destroy(self: *Transaction) void {
        var arena = self.arena;
        arena.deinit();
    }
};

const Snapshot = struct {
    width: i32,
    height: i32,
    refresh: i32,
    scale: f32,
    transform: @FieldType(wlr.Output, "transform"),
    enabled: bool,
    blanked: bool,
    custom: bool,

    fn from(output: *Output) Snapshot {
        const out = output.wlr_output;
        return .{ .width = out.width, .height = out.height, .refresh = out.refresh, .scale = out.scale, .transform = out.transform, .enabled = out.enabled, .blanked = output.idle_blanked, .custom = out.current_mode == null };
    }

    fn rollback(self: Snapshot, output: *Output) bool {
        const out = output.wlr_output;
        var state = wlr.Output.State.init();
        defer state.finish();
        state.setScale(self.scale);
        state.setTransform(self.transform);
        if (self.custom) {
            state.setCustomMode(self.width, self.height, self.refresh);
        } else {
            const mode = Output.resolveDisplayMode(out, self.width, self.height, self.refresh) orelse return false;
            mode.setState(&state);
        }
        return out.commitState(&state);
    }
};

const Task = struct {
    tx: ?*Transaction,
    phase: enum { prepare, publish } = .prepare,
    id: usize,
    patch: config.output_config.Patch,
    path: []const u8,
    name: []const u8,
    env: std.process.Environ,
    before: Snapshot,
    committed: ?Snapshot = null,
    prepared: ?config.output_save.Prepared = null,
    failure: ?anyerror = null,

    pub fn finishOnShutdown(self: *const Task) bool {
        return self.phase == .publish;
    }

    pub fn run(self: *Task, io: std.Io) void {
        switch (self.phase) {
            .prepare => {
                self.prepared = config.output_save.prepare(allocator, io, self.path, self.name, self.patch, self.env) catch |err| {
                    self.failure = err;
                    return;
                };
            },
            .publish => self.prepared.?.publish() catch |err| {
                self.failure = err;
            },
        }
    }

    pub fn complete(self: *Task, server: *Server) void {
        const tx = self.tx.?;
        const output = liveOutput(server, self.id);
        switch (self.phase) {
            .prepare => self.commit(server, tx, output) catch |err| finish(server, tx, err),
            .publish => {
                if (self.failure) |err| {
                    log.warn("could not publish output settings: {}", .{err});
                    if (!self.restore(output)) return finish(server, tx, error.OutputRollbackFailed);
                    return finish(server, tx, error.OutputSaveFailed);
                }
                const prepared = &self.prepared.?;
                const loaded = prepared.config.?;
                prepared.config = null;
                @import("../config_runtime/watcher.zig").applyLoadedConfig(server, loaded);
                if (liveOutput(server, self.id)) |current| current.refreshConfiguration();
                tx.cursor += 1;
                if (tx.cursor == tx.requests.len) return finish(server, tx, null);
                if (!(enqueueNext(server, tx) catch |err| return finish(server, tx, err)))
                    return finish(server, tx, null);
                self.tx = null;
            },
        }
    }

    fn commit(self: *Task, server: *Server, tx: *Transaction, maybe_output: ?*Output) !void {
        if (self.failure) |err| {
            log.warn("could not stage output settings: {}", .{err});
            return error.OutputSaveFailed;
        }
        if (server.locker != null or server.shutting_down) return error.OutputUnavailable;
        if (tx.reply == .ipc) {
            const ipc = server.ipc orelse return error.OutputUnavailable;
            for (ipc.clients.items) |client| {
                if (client.id != tx.reply.ipc.client_id) continue;
                if (client.sandbox) |sandbox| {
                    if (!server.config.sandboxAllowGroups(sandbox.app_id, sandbox.engine).contains(.ipc))
                        return error.PermissionDenied;
                }
                break;
            } else return error.OutputUnavailable;
        }
        const output = maybe_output orelse return error.OutputUnavailable;
        if (!std.meta.eql(self.before, Snapshot.from(output)) or !std.mem.eql(u8, self.path, server.config.path))
            return error.OutputChanged;
        var state = wlr.Output.State.init();
        defer state.finish();
        const requested = (try requestPatch(server, tx, output, tx.requests[tx.cursor])) orelse return error.OutputChanged;
        var proposed = try layout.planPersist(output, requested, &state);
        proposed.patch.output = "";
        if (!std.meta.eql(proposed.patch, self.patch)) return error.OutputChanged;
        if (proposed.changes_state) {
            if (!output.wlr_output.commitState(&state)) return error.RejectedMode;
            self.committed = Snapshot.from(output);
        }

        var next = self.*;
        next.phase = .publish;
        const disk = server.config_disk.?;
        disk.submitExclusive(tx.lease, Task, next) catch |err| {
            if (!self.restore(output)) return error.OutputRollbackFailed;
            return err;
        };
        self.tx = null;
        self.prepared = null;
    }

    fn restore(self: *Task, maybe_output: ?*Output) bool {
        const committed = self.committed orelse return true;
        const output = maybe_output orelse return false;
        // Hotplug, power management and backend events still run while the
        // disk is blocked. Never undo a newer hardware state.
        if (!std.meta.eql(committed, Snapshot.from(output))) return false;
        const restored = self.before.rollback(output);
        output.refreshConfiguration();
        return restored;
    }

    pub fn deinit(self: *Task) void {
        if (self.prepared) |*prepared| prepared.deinit();
        if (self.tx) |tx| tx.destroy();
    }
};

fn requestPatch(server: *Server, tx: *Transaction, output: *Output, request: Request) !?config.output_config.Patch {
    const wayland = request.wayland orelse return request.patch;
    const manager = server.output_management orelse return error.OutputUnavailable;
    return manager.pendingPatch(tx.reply.wayland, output, wayland);
}

/// Wayland heads can change relative positions when an earlier head moves or
/// changes mode. Compute each diff against the live layout, not the initial one.
fn enqueueNext(server: *Server, tx: *Transaction) !bool {
    while (tx.cursor < tx.requests.len) : (tx.cursor += 1) {
        const request = tx.requests[tx.cursor];
        const output = liveOutput(server, request.id) orelse return error.OutputUnavailable;
        const requested = (try requestPatch(server, tx, output, request)) orelse continue;
        var state = wlr.Output.State.init();
        defer state.finish();
        var proposed = try layout.planPersist(output, requested, &state);
        proposed.patch.output = "";
        const a = tx.arena.allocator();
        try server.config_disk.?.submitExclusive(tx.lease, Task, .{
            .tx = tx,
            .id = request.id,
            .patch = proposed.patch,
            .path = try a.dupe(u8, server.config.path),
            .name = try a.dupe(u8, std.mem.span(output.wlr_output.name)),
            .env = server.environ,
            .before = Snapshot.from(output),
        });
        return true;
    }
    return false;
}

fn finish(server: *Server, tx: *Transaction, failure: ?anyerror) void {
    server.config_disk.?.endExclusive(tx.lease);
    if (tx.carried.len > 0)
        log.debug("arrange-carry: finish entries={d} error={s}", .{ tx.carried.len, if (failure) |err| @errorName(err) else "none" });
    for (tx.carried) |entry| {
        const output = liveOutput(server, entry.output) orelse continue;
        const top = server.findToplevelById(entry.window) orelse continue;
        if (!top.in_world or !output.isAvailable()) continue;
        var to: wlr.Box = undefined;
        server.output_layout.getBox(output.wlr_output, &to);
        const pos = server.world.toLayout(@floatFromInt(top.x), @floatFromInt(top.y));
        log.debug("arrange-carry: finish id={d} from=({d},{d}) to=({d},{d}) before_world=({d},{d}) now_world=({d},{d}) now_layout=({d},{d}) forced={}", .{
            top.id, entry.from.x, entry.from.y, to.x, to.y, entry.x, entry.y, top.x, top.y, pos.x, pos.y,
            top.isMaximized() or top.isFullscreen() or top.tile != null,
        });
        if (to.x == entry.from.x and to.y == entry.from.y) continue;
        if (top.isMaximized() or top.isFullscreen() or top.tile != null) {
            _ = top.moveToOutput(output);
        } else if (top.x == entry.x and top.y == entry.y) {
            top.finishMoveAnimation();
            const world = server.world.toWorld(@floatFromInt(entry.layout_x + to.x - entry.from.x), @floatFromInt(entry.layout_y + to.y - entry.from.y));
            top.setPosition(@intFromFloat(@round(world.x)), @intFromFloat(@round(world.y)));
            log.debug("arrange-carry: moved id={d} to_world=({d},{d})", .{ top.id, top.x, top.y });
        }
    }
    if (tx.carried.len > 0) server.scheduleFrames();
    switch (tx.reply) {
        .settings, .welcome => |id| {
            const cc = server.input.open_control_center orelse return;
            if (cc.toplevel.id != id) return;
            if (tx.reply == .welcome) {
                if (failure != null) cc.welcome.message = @import("i18n").tr("Could not apply or save the display scale.");
            } else {
                const save_failed = if (failure) |err| err == error.OutputSaveFailed else false;
                cc.display.failed = failure != null and !save_failed;
                cc.display.save_failed = save_failed;
            }
            cc.refresh();
        },
        .wayland => |serial| {
            if (server.output_management) |manager| manager.finishApply(serial, failure == null);
        },
        .ipc => |reply| {
            const ipc = server.ipc orelse return;
            for (ipc.clients.items) |client| {
                if (client.id != reply.client_id) continue;
                var response: protocol.Response = if (failure) |err| .{ .err = @errorName(err) } else .{ .ok = .handled };
                if (server.locker != null) response = .{ .err = "SessionLocked" };
                if (client.sandbox) |sandbox| if (!server.config.sandboxAllowGroups(sandbox.app_id, sandbox.engine).contains(.ipc)) {
                    response = .{ .err = "PermissionDenied" };
                };
                const writer = protocol.BufferWriter{ .list = &client.write_buf, .allocator = ipc.allocator };
                protocol.stringifyResponseWithId(reply.request_id, response, writer) catch {};
                client.updateFdInterest() catch {};
                break;
            }
        },
    }
}
