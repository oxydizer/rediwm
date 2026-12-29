//! Display changes from Settings, in the order `output/persist.zig` has for
//! wlroots: stage the config file on the worker, change the displays, then
//! publish the file. A refused mode or a failed save puts the displays back.
//! The lane is reserved throughout, so no other save or reload comes between.
const std = @import("std");
const native = @import("c_native");
const config = @import("config");
const Ipc = @import("ipc/native_server.zig");
const Host = @import("native_desktop.zig").Host;
const reload = @import("native_config_reload.zig");
const live = @import("native_settings.zig");
const Patch = config.output_config.Patch;
const Saved = config.loader.OutputConfig;
const Info = native.struct_desktop_output_info;
const a = std.heap.c_allocator;
const log = std.log.scoped(.output);

pub const max_outputs = 16;

const Change = struct {
    arena: std.heap.ArenaAllocator,
    lease: u64,
    caller: Ipc.Caller,
    patches: []const Patch,
    path: []const u8,
    cursor: usize = 0,

    fn destroy(self: *Change) void {
        var arena = self.arena;
        arena.deinit();
    }
};

pub fn submit(self: *Host, caller: Ipc.Caller, patches: []const Patch) !void {
    // A name that is wrong from the start stops the whole request. What only
    // goes wrong on the way (a display is unplugged) keeps what came before.
    for (patches) |patch| _ = try planLive(self, patch);
    try self.ensureCaptureDisk();
    const disk = self.capture_disk.?;
    const lease = try disk.beginExclusive();
    errdefer disk.endExclusive(lease);
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const mem = arena.allocator();
    const owned = try mem.dupe(Patch, patches);
    for (owned) |*patch| patch.output = try mem.dupe(u8, patch.output);
    const path = try config.path.resolvePath(self.env, mem);
    const caller_owned = try caller.own(mem);
    const change = try mem.create(Change);
    change.* = .{ .arena = arena, .lease = lease, .caller = caller_owned, .patches = owned, .path = path };
    if (!try next(self, change)) finish(self, change, {});
}

/// Queues the first patch from `cursor` on that changes something.
fn next(self: *Host, change: *Change) !bool {
    while (change.cursor < change.patches.len) : (change.cursor += 1) {
        const patch = (try planLive(self, change.patches[change.cursor])) orelse continue;
        try self.capture_disk.?.submitExclusive(change.lease, Task, .{ .change = change, .patch = patch, .path = change.path, .env = self.env });
        return true;
    }
    return false;
}

fn planLive(self: *Host, patch: Patch) !?Patch {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const outputs = try live.list(self, arena.allocator());
    for (outputs) |*info| {
        if (!std.mem.eql(u8, live.nameOf(info), patch.output)) continue;
        return plan(outputs, info, self.monitor(&info.name) orelse .{}, patch);
    }
    return error.UnknownOutput;
}

/// The patch as it is saved: a mode the display has, both coordinates, and
/// scale in protocol steps. Null: it is all in effect and saved already.
fn plan(outputs: []const Info, info: *const Info, saved: Saved, requested: Patch) !?Patch {
    try requested.validate();
    var patch = requested;
    if (patch.adaptive_sync != null and !info.vrr_supported) return error.Unsupported;
    if (patch.enabled == false and info.enabled) {
        var on: usize = 0;
        for (outputs) |*other| on += @intFromBool(other.enabled);
        if (on <= 1) return error.LastOutput;
    }
    if (patch.scale) |scale| patch.scale = @round(scale * 120) / 120;
    if (patch.width != null or patch.height != null or patch.refresh_mhz != null) {
        const width = patch.width orelse saved.width orelse info.width;
        const height = patch.height orelse saved.height orelse info.height;
        var found: ?i32 = null;
        for (info.modes[0..info.mode_count]) |mode| {
            if (mode.width != width or mode.height != height) continue;
            if (patch.refresh_mhz) |rate| if (rate != mode.refresh_mhz) continue;
            if (found == null or mode.refresh_mhz > found.?) found = mode.refresh_mhz;
        }
        patch.width = width;
        patch.height = height;
        patch.refresh_mhz = found orelse return error.RejectedMode;
    }
    if (patch.x != null or patch.y != null) {
        // Pin the other axis when leaving automatic placement.
        patch.x = patch.x orelse saved.x orelse info.x;
        patch.y = patch.y orelse saved.y orelse info.y;
        const only_position = std.meta.eql(patch, Patch{ .output = patch.output, .x = patch.x, .y = patch.y });
        if (only_position and saved.x == patch.x and saved.y == patch.y and info.x == patch.x.? and info.y == patch.y.?) return null;
    }
    return patch;
}

const Task = struct {
    change: ?*Change,
    phase: enum { prepare, publish } = .prepare,
    patch: Patch,
    path: []const u8,
    env: std.process.Environ,
    prepared: ?config.output_save.Prepared = null,
    failure: ?anyerror = null,

    pub const lock_config = true;

    pub fn finishOnShutdown(self: *const Task) bool {
        return self.phase == .publish;
    }

    pub fn run(self: *Task, io: std.Io) void {
        switch (self.phase) {
            .prepare => self.prepared = config.output_save.prepare(a, io, self.path, self.patch.output, self.patch, self.env) catch |err| {
                self.failure = err;
                return;
            },
            .publish => self.prepared.?.publish() catch |err| {
                self.failure = err;
            },
        }
    }

    pub fn complete(self: *Task, host: *Host) void {
        const change = self.change.?;
        self.advance(host, change) catch |err| {
            self.change = null;
            finish(host, change, err);
        };
    }

    fn advance(self: *Task, host: *Host, change: *Change) !void {
        if (self.failure) |err| {
            log.warn("could not {t} display settings: {t}", .{ self.phase, err });
            if (self.phase == .publish) restore(host);
            return error.OutputSaveFailed;
        }
        switch (self.phase) {
            .prepare => {
                const ipc = host.ipc orelse return error.OutputUnavailable;
                if (host.session_locked or ipc.find(change.caller.client) == null) return error.OutputUnavailable;
                // A display may have come or gone while the file was staged.
                const wanted = try planLive(host, change.patches[change.cursor]) orelse return error.OutputChanged;
                if (!samePatch(wanted, self.patch)) return error.OutputChanged;
                host.output_trial = self.prepared.?.config.?.outputs;
                switch (native.desktop_outputs_apply(host.server)) {
                    native.OUTPUTS_UNCHANGED, native.OUTPUTS_APPLIED => {},
                    native.OUTPUTS_REFUSED => {
                        restore(host);
                        return error.RejectedMode;
                    },
                    else => {
                        host.output_trial = null;
                        return error.OutputUnavailable;
                    },
                }
                // Refused before, at login for example: another mode is shown
                // for it, and that is not what was asked for.
                // On the stack: with the trial applied, nothing may fail
                // between here and `restore`.
                var shown: [max_outputs]Info = undefined;
                if (!inEffect(shown[0..native.desktop_outputs(host.server, &shown, shown.len)], wanted)) {
                    restore(host);
                    return error.RejectedMode;
                }
                var following = self.*;
                following.phase = .publish;
                host.capture_disk.?.submitExclusive(change.lease, Task, following) catch |err| {
                    restore(host);
                    return err;
                };
                self.change = null;
                self.prepared = null;
            },
            .publish => {
                const loaded = self.prepared.?.config.?;
                self.prepared.?.config = null;
                host.output_trial = null;
                reload.apply(host, loaded, null, false);
                change.cursor += 1;
                if (!try next(host, change)) finish(host, change, {});
                self.change = null;
            },
        }
    }

    pub fn deinit(self: *Task) void {
        if (self.prepared) |*prepared| prepared.deinit();
        if (self.change) |change| change.destroy();
    }
};

fn inEffect(outputs: []const Info, patch: Patch) bool {
    for (outputs) |*info| {
        if (!std.mem.eql(u8, live.nameOf(info), patch.output)) continue;
        if (patch.enabled == true and !info.enabled) return false;
        const width = patch.width orelse return true;
        return !info.enabled or (info.width == width and info.height == patch.height.? and info.refresh_mhz == patch.refresh_mhz.?);
    }
    return false;
}

fn samePatch(first: Patch, second: Patch) bool {
    var other = second;
    other.output = first.output;
    return std.mem.eql(u8, first.output, second.output) and std.meta.eql(first, other);
}

/// Back to the saved settings, which were in effect a moment ago.
fn restore(self: *Host) void {
    self.output_trial = null;
    if (native.desktop_outputs_restore(self.server) != native.OUTPUTS_REFUSED) return;
    log.err("the previous display settings were refused too", .{});
    native.desktop_session_failed(self.server);
}

fn finish(self: *Host, change: *Change, result: anyerror!void) void {
    self.capture_disk.?.endExclusive(change.lease);
    if (self.ipc) |ipc| {
        ipc.reply(change.caller, result);
        ipc.changed();
    }
    change.destroy();
}

test "native output change plans use the display's own modes and pin both axes" {
    const t = std.testing;
    var outputs: [2]Info = @splat(std.mem.zeroes(Info));
    outputs[0].enabled = true;
    outputs[0].x = -320;
    outputs[0].width = 1920;
    outputs[0].height = 1080;
    outputs[0].mode_count = 3;
    outputs[0].modes[0] = .{ .width = 1920, .height = 1080, .refresh_mhz = 60000 };
    outputs[0].modes[1] = .{ .width = 1920, .height = 1080, .refresh_mhz = 144000 };
    outputs[0].modes[2] = .{ .width = 1280, .height = 720, .refresh_mhz = 60000 };
    const first = &outputs[0];
    try t.expectEqual(@as(i32, 144000), (try plan(&outputs, first, .{}, .{ .width = 1920, .height = 1080 })).?.refresh_mhz.?);
    const rate = (try plan(&outputs, first, .{}, .{ .refresh_mhz = 60000 })).?;
    try t.expect(rate.width == 1920 and rate.height == 1080 and rate.refresh_mhz == 60000);
    try t.expectError(error.RejectedMode, plan(&outputs, first, .{}, .{ .width = 1024, .height = 768 }));
    try t.expectError(error.RejectedMode, plan(&outputs, first, .{}, .{ .width = 1280, .height = 720, .refresh_mhz = 144000 }));
    const moved = (try plan(&outputs, first, .{}, .{ .y = 40 })).?;
    try t.expect(moved.x == -320 and moved.y == 40);
    outputs[0].y = 40;
    try t.expect(try plan(&outputs, first, .{ .x = -320, .y = 40 }, .{ .x = -320, .y = 40 }) == null);
    // Placed there automatically is not saved there.
    try t.expect(try plan(&outputs, first, .{}, .{ .x = -320, .y = 40 }) != null);
    try t.expect(try plan(&outputs, first, .{ .x = -320, .y = 40 }, .{ .x = -320, .y = 40, .scale = 1.5 }) != null);
    try t.expectError(error.LastOutput, plan(&outputs, first, .{}, .{ .enabled = false }));
    outputs[1].enabled = true;
    try t.expect((try plan(&outputs, first, .{}, .{ .enabled = false })).?.enabled == false);
    try t.expectError(error.Unsupported, plan(&outputs, first, .{}, .{ .adaptive_sync = .always }));
    outputs[0].vrr_supported = true;
    try t.expect((try plan(&outputs, first, .{}, .{ .adaptive_sync = .always })).?.adaptive_sync == .always);
    try t.expectError(error.EmptyOutputConfig, plan(&outputs, first, .{}, .{}));
    try t.expectError(error.InvalidOutputConfig, plan(&outputs, first, .{}, .{ .scale = 0 }));
}
