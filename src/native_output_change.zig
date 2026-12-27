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
const Wanted = native.struct_desktop_output_change;
const a = std.heap.c_allocator;
const log = std.log.scoped(.output);

pub const max_outputs = 16;

const Reply = union(enum) {
    ipc: Ipc.Caller,
    /// A display tool, by the ticket of its request.
    client: u64,
};

const Change = struct {
    arena: std.heap.ArenaAllocator,
    lease: u64,
    reply: Reply,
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
    try start(self, .{ .ipc = caller }, patches);
}

/// wlr-output-management, with the rules of Classic's `output_management.zig`:
/// what the client leaves out stays, and some display has to stay on.
pub fn fromClient(context: ?*anyopaque, wanted: [*c]const Wanted, count: usize, testing: bool, ticket: u64) callconv(.c) bool {
    const self: *Host = @ptrCast(@alignCast(context.?));
    configure(self, wanted[0..count], testing, ticket) catch |err| {
        log.info("refusing a display tool's settings: {t}", .{err});
        return false;
    };
    return true;
}

fn configure(self: *Host, wanted: []const Wanted, testing: bool, ticket: u64) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const outputs = try live.list(self, arena.allocator());
    var buffer: [3 * max_outputs]Patch = undefined;
    const patches = try steps(outputs, wanted, &buffer);
    // Switching one off is checked as a whole above, not as if it came first.
    for (patches) |patch| if (patch.enabled != false) {
        _ = try planLive(self, patch);
    };
    if (!testing) try start(self, .{ .client = ticket }, patches);
}

/// Displays go on before others change and go off, so that a swap never
/// passes through no display at all.
fn steps(outputs: []const Info, wanted: []const Wanted, buffer: *[3 * max_outputs]Patch) ![]Patch {
    var on: usize = 0;
    for (outputs) |*info| on += @intFromBool(if (find(wanted, info)) |change| change.enabled else info.enabled);
    if (on == 0) return error.LastOutput;
    var count: usize = 0;
    for ([_]enum { enable, change, disable }{ .enable, .change, .disable }) |step| for (outputs) |*info| {
        const change = find(wanted, info) orelse continue;
        const name = live.nameOf(info);
        const patch: Patch = switch (step) {
            .enable => if (!info.enabled and change.enabled) .{ .output = name, .enabled = true } else continue,
            .disable => if (info.enabled and !change.enabled) .{ .output = name, .enabled = false } else continue,
            .change => if (change.enabled) different(info, change) orelse continue else continue,
        };
        buffer[count] = patch;
        count += 1;
    };
    return buffer[0..count];
}

fn find(wanted: []const Wanted, info: *const Info) ?*const Wanted {
    for (wanted) |*change| if (std.mem.eql(u8, std.mem.sliceTo(&change.name, 0), live.nameOf(info))) return change;
    return null;
}

/// What differs from now. A display that is off has nothing to compare with.
fn different(info: *const Info, wanted: *const Wanted) ?Patch {
    const none: Patch = .{ .output = live.nameOf(info) };
    var patch = none;
    const rate = wanted.mode.refresh_mhz;
    if (wanted.has_mode and (!info.enabled or wanted.mode.width != info.width or wanted.mode.height != info.height or (rate != 0 and rate != info.refresh_mhz))) {
        patch.width = wanted.mode.width;
        patch.height = wanted.mode.height;
        if (rate != 0) patch.refresh_mhz = rate;
    }
    if (wanted.has_position and (!info.enabled or wanted.x != info.x or wanted.y != info.y)) {
        patch.x = wanted.x;
        patch.y = wanted.y;
    }
    // Clients see and send 256ths, the display has 120ths.
    if (wanted.has_scale and (!info.enabled or @abs(wanted.scale * 120 - @as(f64, @floatFromInt(info.scale))) > 0.5)) patch.scale = @floatCast(wanted.scale);
    if (wanted.has_transform and (!info.enabled or wanted.transform != info.transform))
        patch.transform = std.enums.fromInt(config.output_transform.Transform, wanted.transform);
    // As Classic: a client that switches it chooses Always or Off. No display
    // has it on yet, and `plan` refuses to.
    if (wanted.has_adaptive_sync and wanted.adaptive_sync) patch.adaptive_sync = .always;
    return if (std.meta.eql(patch, none)) null else patch;
}

fn start(self: *Host, reply: Reply, patches: []const Patch) !void {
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
    const reply_owned: Reply = switch (reply) {
        .ipc => |caller| .{ .ipc = try caller.own(mem) },
        .client => reply,
    };
    const change = try mem.create(Change);
    change.* = .{ .arena = arena, .lease = lease, .reply = reply_owned, .patches = owned, .path = path };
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
    // Nothing here drives a display with a variable rate yet.
    if (patch.adaptive_sync != null) return error.Unsupported;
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
                switch (change.reply) {
                    .ipc => |caller| {
                        const ipc = host.ipc orelse return error.OutputUnavailable;
                        if (host.session_locked or ipc.find(caller.client) == null) return error.OutputUnavailable;
                    },
                    // As in Classic, also while locked: kanshi, for a dock.
                    .client => {},
                }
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

fn samePatch(first: Patch, second: Patch) bool {
    var other = second;
    other.output = first.output;
    return std.mem.eql(u8, first.output, second.output) and std.meta.eql(first, other);
}

/// Back to the saved settings, which were in effect a moment ago.
fn restore(self: *Host) void {
    self.output_trial = null;
    if (native.desktop_outputs_apply(self.server) != native.OUTPUTS_REFUSED) return;
    log.err("the previous display settings were refused too", .{});
    native.desktop_session_failed(self.server);
}

fn finish(self: *Host, change: *Change, result: anyerror!void) void {
    self.capture_disk.?.endExclusive(change.lease);
    if (self.ipc) |ipc| {
        if (change.reply == .ipc) ipc.reply(change.reply.ipc, result);
        ipc.changed();
    }
    if (change.reply == .client) native.desktop_outputs_changed(self.server, change.reply.client, if (result) |_| true else |_| false);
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
    try t.expectError(error.EmptyOutputConfig, plan(&outputs, first, .{}, .{}));
    try t.expectError(error.InvalidOutputConfig, plan(&outputs, first, .{}, .{ .scale = 0 }));
}

test "display tools change what differs, and displays go on before others go off" {
    const t = std.testing;
    var outputs: [2]Info = @splat(std.mem.zeroes(Info));
    var wanted: [2]Wanted = @splat(std.mem.zeroes(Wanted));
    for (&outputs, &wanted, [_][]const u8{ "eDP-1", "DP-1" }) |*info, *change, name| {
        @memcpy(info.name[0..name.len], name);
        change.name = info.name;
    }
    outputs[0].enabled = true;
    outputs[0].width = 1920;
    outputs[0].height = 1080;
    outputs[0].refresh_mhz = 60000;
    outputs[0].scale = 150;
    var buffer: [3 * max_outputs]Patch = undefined;
    // Closing the lid with a monitor plugged in.
    wanted[1].enabled = true;
    wanted[1].has_mode = true;
    wanted[1].mode = .{ .width = 2560, .height = 1440, .refresh_mhz = 0 };
    const swap = try steps(&outputs, &wanted, &buffer);
    try t.expectEqual(@as(usize, 3), swap.len);
    try t.expect(swap[0].enabled == true and swap[1].width == 2560 and swap[1].refresh_mhz == null and swap[2].enabled == false);
    try t.expectEqualStrings("DP-1", swap[1].output);
    try t.expectEqualStrings("eDP-1", swap[2].output);
    // As they are now: nothing to do. One left out stays as it is.
    wanted[0] = .{ .name = outputs[0].name, .enabled = true, .has_mode = true, .mode = .{ .width = 1920, .height = 1080, .refresh_mhz = 60000 }, .has_position = true, .has_scale = true, .scale = 1.25, .has_transform = true, .has_adaptive_sync = true };
    try t.expectEqual(@as(usize, 0), (try steps(&outputs, wanted[0..1], &buffer)).len);
    wanted[0].scale = 1.5;
    const scaled = try steps(&outputs, wanted[0..1], &buffer);
    try t.expect(scaled.len == 1 and scaled[0].scale == 1.5 and scaled[0].x == null and scaled[0].transform == null);
    wanted[0].enabled = false;
    try t.expectError(error.LastOutput, steps(&outputs, wanted[0..1], &buffer));
}
