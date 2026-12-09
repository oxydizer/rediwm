//! wlr-output-management-v1: wlr-randr, kanshi and nwg-displays. A client's
//! configuration becomes one `Output.applyAndPersist` patch per changed head,
//! the path Settings and IPC use, so it is validated and saved to the config
//! like any other display change. Heads a configuration leaves out keep
//! their state.
//!
//! Heads are physical displays (`Head.zig`): a split display is one head with
//! its connector name, modes and position, never its monitors (proxies),
//! and a change to it applies through its first monitor (`applyAndPersist`
//! acts on the display).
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
const Head = @import("Head.zig");
const Patch = @import("config").output_config.Patch;
const output_transform = @import("config").output_transform;
const gpa = @import("main.zig").gpa;

const log = std.log.scoped(.output_management);

pub const Manager = struct {
    server: *Server,
    manager: *wlr.OutputManagerV1,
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
        self.apply.link.remove();
        self.@"test".link.remove();
        gpa.destroy(self);
    }

    /// Publishes the current heads. wlroots sends `done` only when something
    /// differs, so calling this after every layout sync is cheap.
    pub fn publish(self: *Manager) void {
        const config = wlr.OutputConfigurationV1.create() catch return;
        var it = self.server.heads.iterator(.forward);
        while (it.next()) |display| {
            const output = display.outputs.first() orelse continue;
            const head = wlr.OutputConfigurationV1.Head.create(config, display.wlr_output) catch {
                config.destroy();
                return;
            };
            // Idle blanking disables the wlr_output; to clients it stays on.
            head.state.enabled = output.isLogicallyEnabled();
            const at = position(self.server, display);
            head.state.x = at[0];
            head.state.y = at[1];
        }
        self.manager.setConfiguration(config);
    }

    fn handleApply(listener: *wl.Listener(*wlr.OutputConfigurationV1), config: *wlr.OutputConfigurationV1) void {
        const self: *Manager = @fieldParentPtr("apply", listener);
        defer config.destroy();
        if (self.run(config, true)) config.sendSucceeded() else config.sendFailed();
        self.publish();
    }

    fn handleTest(listener: *wl.Listener(*wlr.OutputConfigurationV1), config: *wlr.OutputConfigurationV1) void {
        const self: *Manager = @fieldParentPtr("test", listener);
        defer config.destroy();
        if (self.run(config, false)) config.sendSucceeded() else config.sendFailed();
    }

    fn run(self: *Manager, config: *wlr.OutputConfigurationV1, commit: bool) bool {
        var enabled_after: usize = 0;
        var displays = self.server.heads.iterator(.forward);
        while (displays.next()) |display| {
            const output = display.outputs.first() orelse continue;
            const head = findHead(config, display.wlr_output) orelse {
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
            const display = Head.fromWlr(self.server, head.state.output) orelse return false;
            const output = display.outputs.first() orelse return false;
            const patch = diff(self.server, display, &head.state);
            if (isEmpty(patch)) continue;
            patch.validate() catch return refuse(output, "invalid settings");
            if (patch.scale != null and self.server.scale_override != null) return refuse(output, "REDIWM_SCALE overrides scale");
            if (!head.state.enabled or !display.wlr_output.enabled) continue;
            var state = wlr.Output.State.init();
            defer state.finish();
            head.state.apply(&state);
            if (!display.wlr_output.testState(&state)) return refuse(output, "rejected by the backend");
        }
        if (!commit) return true;

        for ([_]Phase{ .enable, .change, .disable }) |phase| {
            heads = config.heads.iterator(.forward);
            while (heads.next()) |head| {
                const display = Head.fromWlr(self.server, head.state.output) orelse return false;
                const output = display.outputs.first() orelse return false;
                var patch = phase.select(diff(self.server, display, &head.state));
                if (isEmpty(patch)) continue;
                // applyAndPersist takes the monitor's position: add its offset.
                const offset = @import("output/auto_place.zig").offsetOf(output);
                if (patch.x) |x| patch.x = x + offset[0];
                if (patch.y) |y| patch.y = y + offset[1];
                output.applyAndPersist(patch) catch |err| {
                    log.warn("{s}: could not apply client configuration: {}", .{ output.wlr_output.name, err });
                    return false;
                };
            }
        }
        return true;
    }
};

fn refuse(output: *Output, reason: []const u8) bool {
    log.info("{s}: refusing client configuration: {s}", .{ output.wlr_output.name, reason });
    return false;
}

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

/// Where the display is: its own layout position, or a split display's first
/// monitor's less that monitor's offset.
fn position(server: *Server, display: *Head) [2]i32 {
    const output = display.outputs.first() orelse return .{ 0, 0 };
    var box: wlr.Box = undefined;
    server.output_layout.getBox(output.wlr_output, &box);
    const offset = @import("output/auto_place.zig").offsetOf(output);
    return .{ box.x - offset[0], box.y - offset[1] };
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
fn diff(server: *Server, display: *Head, state: *const wlr.OutputHeadV1.State) Patch {
    const out = display.wlr_output;
    var patch: Patch = .{ .output = std.mem.span(out.name) };
    const enabled = if (display.outputs.first()) |output| output.isLogicallyEnabled() else false;
    if (state.enabled != enabled) patch.enabled = state.enabled;
    if (!state.enabled) return patch;

    const width, const height, const refresh = if (state.mode) |mode|
        .{ mode.width, mode.height, mode.refresh }
    else
        .{ state.custom_mode.width, state.custom_mode.height, state.custom_mode.refresh };
    if (width != out.width or height != out.height or (refresh != 0 and refresh != out.refresh)) {
        patch.width = width;
        patch.height = height;
        if (refresh != 0) patch.refresh_mhz = refresh;
    }
    const at = position(server, display);
    if (state.x != at[0] or state.y != at[1]) {
        patch.x = state.x;
        patch.y = state.y;
    }
    if (@abs(state.scale - out.scale) > 0.001) patch.scale = state.scale;
    if (state.transform != out.transform) {
        patch.transform = @enumFromInt(@intFromEnum(state.transform));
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
        const wl_value = @intFromEnum(@field(wl.Output.Transform, name));
        if (wl_value != value) @compileError("output_transform.Transform must match wl_output.transform");
    }
}
