//! wlr-output-management-v1: wlr-randr, kanshi and nwg-displays. A client's
//! configuration becomes one persistence request per changed head,
//! the path Settings and IPC use, so it is validated and saved to the config
//! like any other display change. Heads a configuration leaves out keep
//! their state.
//!
//! Heads are applied one at a time: enables first, then changes, then
//! disables (so a swap never passes through "no outputs"). Every head is
//! validated and backend-tested before the first one is touched, but a
//! failure midway leaves the earlier heads applied; the client sees `failed`
//! and a fresh `done` with the resulting state.
const std = @import("std");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");

const Server = @import("Server.zig");
const Output = @import("Output.zig");
const Patch = @import("config").output_config.Patch;
const output_transform = @import("config").output_transform;
const gpa = @import("main.zig").gpa;
const persistence = @import("output/persist.zig");

const log = std.log.scoped(.output_management);

pub const Manager = struct {
    server: *Server,
    manager: *wlr.OutputManagerV1,
    pending: ?struct { id: u64, config: *wlr.OutputConfigurationV1 } = null,
    next_id: u64 = 0,
    apply: wl.Listener(*wlr.OutputConfigurationV1) = .init(handleApply),
    @"test": wl.Listener(*wlr.OutputConfigurationV1) = .init(handleTest),

    pub fn create(server: *Server) !*Manager {
        const self = try gpa.create(Manager);
        errdefer gpa.destroy(self);
        self.* = .{ .server = server, .manager = try wlr.OutputManagerV1.create(server.wl_server) };
        self.manager.events.apply.add(&self.apply);
        self.manager.events.@"test".add(&self.@"test");
        return self;
    }

    pub fn destroy(self: *Manager) void {
        if (self.pending) |pending| pending.config.destroy();
        self.apply.link.remove();
        self.@"test".link.remove();
        gpa.destroy(self);
    }

    /// Publishes the current heads. wlroots sends `done` only when something
    /// differs, so calling this after every layout sync is cheap.
    pub fn publish(self: *Manager) void {
        const config = wlr.OutputConfigurationV1.create() catch return;
        var iterator = self.server.outputs.iterator(.forward);
        while (iterator.next()) |output| {
            const head = wlr.OutputConfigurationV1.Head.create(config, output.wlr_output) catch {
                config.destroy();
                return;
            };
            // Idle blanking disables the wlr_output; to clients it stays on.
            head.state.enabled = output.isLogicallyEnabled();
            var box: wlr.Box = undefined;
            self.server.output_layout.getBox(output.wlr_output, &box);
            head.state.x = box.x;
            head.state.y = box.y;
        }
        self.manager.setConfiguration(config);
    }

    fn handleApply(listener: *wl.Listener(*wlr.OutputConfigurationV1), config: *wlr.OutputConfigurationV1) void {
        const self: *Manager = @fieldParentPtr("apply", listener);
        if (self.pending != null or !self.validate(config)) {
            config.sendFailed();
            config.destroy();
            return;
        }
        self.next_id +%= 1;
        const id = self.next_id;
        self.pending = .{ .id = id, .config = config };
        self.enqueue(config, id) catch |err| {
            log.warn("could not queue client output configuration: {}", .{err});
            self.finishApply(id, false);
        };
    }

    pub fn finishApply(self: *Manager, id: u64, success: bool) void {
        const pending = self.pending orelse return;
        if (pending.id != id) return;
        self.pending = null;
        if (pending.config.resource != null) {
            if (success) pending.config.sendSucceeded() else pending.config.sendFailed();
        }
        pending.config.destroy();
        self.publish();
    }

    fn enqueue(self: *Manager, config: *wlr.OutputConfigurationV1, id: u64) !void {
        var requests: std.ArrayList(persistence.Request) = .empty;
        defer requests.deinit(gpa);
        for ([_]Phase{ .enable, .change, .disable }) |phase| {
            var heads = config.heads.iterator(.forward);
            while (heads.next()) |head| {
                const output = Output.fromWlr(head.state.output) orelse return error.UnknownOutput;
                try requests.append(gpa, .{ .id = output.id, .wayland = .{ .phase = phase, .target = Target.freeze(&head.state) } });
            }
        }
        try persistence.submit(self.server, requests.items, .{ .wayland = id });
    }

    pub fn pendingPatch(self: *Manager, id: u64, output: *Output, request: Request) !?Patch {
        const pending = self.pending orelse return error.OutputUnavailable;
        if (pending.id != id) return error.OutputUnavailable;
        const patch = request.phase.select(diff(self.server, output, request.target));
        return if (isEmpty(patch)) null else patch;
    }

    fn handleTest(listener: *wl.Listener(*wlr.OutputConfigurationV1), config: *wlr.OutputConfigurationV1) void {
        const self: *Manager = @fieldParentPtr("test", listener);
        defer config.destroy();
        if (self.validate(config)) config.sendSucceeded() else config.sendFailed();
    }

    fn validate(self: *Manager, config: *wlr.OutputConfigurationV1) bool {
        var enabled_after: usize = 0;
        var outputs = self.server.outputs.iterator(.forward);
        while (outputs.next()) |output| {
            const head = findHead(config, output.wlr_output) orelse {
                if (output.isLogicallyEnabled()) enabled_after += 1;
                continue;
            };
            if (head.state.enabled) enabled_after += 1;
        }
        if (enabled_after == 0) {
            log.info("refusing client configuration: no output would stay enabled", .{});
            return false;
        }

        // Validate and backend-test everything before changing anything.
        var heads = config.heads.iterator(.forward);
        while (heads.next()) |head| {
            const output = Output.fromWlr(head.state.output) orelse return false;
            const patch = diff(self.server, output, Target.freeze(&head.state));
            if (isEmpty(patch)) continue;
            patch.validate() catch return refuse(output, "invalid settings");
            if (patch.scale != null and self.server.scale_override != null) return refuse(output, "REDIWM_SCALE overrides scale");
            if (!head.state.enabled or !output.wlr_output.enabled) continue;
            var state = wlr.Output.State.init();
            defer state.finish();
            head.state.apply(&state);
            if (!output.wlr_output.testState(&state)) return refuse(output, "rejected by the backend");
        }
        return true;
    }
};

fn refuse(output: *Output, reason: []const u8) bool {
    log.info("{s}: refusing client configuration: {s}", .{ output.wlr_output.name, reason });
    return false;
}

pub const Request = struct { phase: Phase, target: Target };

const Target = struct {
    enabled: bool,
    width: i32,
    height: i32,
    refresh: i32,
    x: i32,
    y: i32,
    scale: f32,
    transform: wl.Output.Transform,
    adaptive_sync_enabled: bool,

    fn freeze(state: *const wlr.OutputHeadV1.State) Target {
        const width, const height, const refresh = if (state.mode) |mode|
            .{ mode.width, mode.height, mode.refresh }
        else
            .{ state.custom_mode.width, state.custom_mode.height, state.custom_mode.refresh };
        return .{
            .enabled = state.enabled,
            .width = width,
            .height = height,
            .refresh = refresh,
            .x = state.x,
            .y = state.y,
            .scale = state.scale,
            .transform = state.transform,
            .adaptive_sync_enabled = state.adaptive_sync_enabled,
        };
    }
};

const Phase = enum {
    enable,
    change,
    disable,

    fn select(phase: Phase, patch: Patch) Patch {
        return switch (phase) {
            .enable => if (patch.enabled == true) .{ .output = patch.output, .enabled = true } else .{},
            .change => blk: {
                var changed = patch;
                changed.enabled = null;
                break :blk changed;
            },
            .disable => if (patch.enabled == false) .{ .output = patch.output, .enabled = false } else .{},
        };
    }
};

fn isEmpty(patch: Patch) bool {
    return patch.enabled == null and patch.width == null and patch.height == null and patch.refresh_mhz == null and
        patch.x == null and patch.y == null and patch.scale == null and patch.transform == null and patch.adaptive_sync == null and
        patch.hdr == null and patch.sdr_white == null;
}

fn findHead(config: *wlr.OutputConfigurationV1, output: *wlr.Output) ?*wlr.OutputConfigurationV1.Head {
    var iterator = config.heads.iterator(.forward);
    while (iterator.next()) |head| {
        if (head.state.output == output) return head;
    }
    return null;
}

/// The fields of `state` that differ from `output` now. A disabled head only
/// reports the disable; a head being enabled also carries its other settings.
fn diff(server: *Server, output: *Output, state: Target) Patch {
    const out = output.wlr_output;
    var patch: Patch = .{ .output = std.mem.span(out.name) };
    if (state.enabled != output.isLogicallyEnabled()) patch.enabled = state.enabled;
    if (!state.enabled) return patch;

    if (state.width != out.width or state.height != out.height or (state.refresh != 0 and state.refresh != out.refresh)) {
        patch.width = state.width;
        patch.height = state.height;
        if (state.refresh != 0) patch.refresh_mhz = state.refresh;
    }
    var box: wlr.Box = undefined;
    server.output_layout.getBox(out, &box);
    if (state.x != box.x or state.y != box.y) {
        patch.x = state.x;
        patch.y = state.y;
    }
    if (@abs(state.scale - out.scale) > 0.001) patch.scale = state.scale;
    if (state.transform != out.transform) {
        patch.transform = @fromBackingInt(@intCast(@backingInt(state.transform)));
    }
    // Heads report whether variable refresh is on now; a client switching it
    // chooses Always or Off (`wlr-randr --adaptive-sync`).
    if (state.adaptive_sync_enabled != (out.adaptive_sync_status == .enabled)) {
        patch.adaptive_sync = if (state.adaptive_sync_enabled) .always else .off;
    }
    return patch;
}

comptime {
    // `diff` converts transforms by value.
    const info = @typeInfo(output_transform.Transform).@"enum";
    for (info.field_names, info.field_values) |name, value| {
        const wl_value = @backingInt(@field(wl.Output.Transform, name));
        if (wl_value != value) @compileError("output_transform.Transform must match wl_output.transform");
    }
}
