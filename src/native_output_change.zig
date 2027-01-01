//! Display changes from Settings, in the order `output/persist.zig` has for
//! wlroots: stage the config file on the worker, change the displays, then
//! publish the file. A refused mode or a failed save puts the displays back.
//! The lane is reserved throughout, so no other save or reload comes between.
//!
//! Display tools (`native_output_manager.zig`) take the same way with all
//! displays at once, and also wait for the first frame of each before the file
//! is published. So either all of it is in effect and saved, or none.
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

const Tool = struct { reply: *const native.struct_desktop_outputs_reply, ticket: u64 };

pub const Change = struct {
    arena: std.heap.ArenaAllocator,
    lease: u64,
    from: union(enum) { ipc: Ipc.Caller, tool: Tool },
    patches: []const Patch,
    path: []const u8,
    cursor: usize = 0,
    /// In effect, and to be published once it was seen.
    trial: ?Task = null,

    /// IPC requests go one display at a time, and keep what came before.
    fn step(self: *const Change) usize {
        return if (self.from == .tool) self.patches.len else 1;
    }

    fn plan(self: *Change, host: *Host) ![]const Patch {
        const mem = self.arena.allocator();
        if (self.from == .tool) return planAll(host, mem, self.patches);
        const patch = (try planLive(host, self.patches[self.cursor])) orelse return &.{};
        return mem.dupe(Patch, &.{patch});
    }

    fn destroy(self: *Change) void {
        if (self.trial) |*trial| trial.dropPrepared();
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

/// As in Classic, what a tool leaves out stays, and some display has to stay
/// on. `reply` null: a test, which looks at the settings and the modes that the
/// displays offer. The driver is not asked.
pub fn fromClient(context: ?*anyopaque, wanted: [*c]const Wanted, count: usize, reply: [*c]const native.struct_desktop_outputs_reply, ticket: u64) callconv(.c) bool {
    const self: *Host = @ptrCast(@alignCast(context.?));
    configure(self, wanted[0..count], if (reply == null) null else .{ .reply = reply, .ticket = ticket }) catch |err| {
        log.info("refusing a display tool's settings: {t}", .{err});
        return false;
    };
    return true;
}

fn configure(self: *Host, wanted: []const Wanted, tool: ?Tool) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const outputs = try live.list(self, arena.allocator());
    var buffer: [max_outputs]Patch = undefined;
    const patches = differences(outputs, wanted, &buffer);
    _ = try planAll(self, arena.allocator(), patches);
    if (tool) |asking| try start(self, .{ .tool = asking }, patches);
}

/// What differs from now, by display.
fn differences(outputs: []const Info, wanted: []const Wanted, buffer: *[max_outputs]Patch) []Patch {
    var count: usize = 0;
    var moves = false;
    for (outputs) |*info| {
        const patch = different(info, find(wanted, info) orelse continue);
        if (patch.enabled != null or patch.width != null or patch.scale != null or patch.transform != null or patch.x != null) moves = true;
        buffer[count] = patch;
        count += 1;
    }
    const all = buffer[0..count];
    // One that is placed automatically would follow the others.
    if (moves) for (all) |*patch| {
        const change = for (wanted) |*change| {
            if (std.mem.eql(u8, std.mem.sliceTo(&change.name, 0), patch.output)) break change;
        } else unreachable;
        if (!change.enabled or !change.has_position) continue;
        patch.x = change.x;
        patch.y = change.y;
    };
    count = 0;
    for (all) |patch| if (!std.meta.eql(patch, Patch{ .output = patch.output })) {
        buffer[count] = patch;
        count += 1;
    };
    return buffer[0..count];
}

fn find(wanted: []const Wanted, info: *const Info) ?*const Wanted {
    for (wanted) |*change| if (std.mem.eql(u8, std.mem.sliceTo(&change.name, 0), live.nameOf(info))) return change;
    return null;
}

/// A display that is off has nothing to compare with.
fn different(info: *const Info, wanted: *const Wanted) Patch {
    var patch: Patch = .{ .output = live.nameOf(info) };
    if (wanted.enabled != info.enabled) patch.enabled = wanted.enabled;
    if (!wanted.enabled) return patch;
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
    // Tools see and send 256ths, the display has 120ths.
    if (wanted.has_scale and (!info.enabled or @abs(wanted.scale * 120 - @as(f64, @floatFromInt(info.scale))) > 0.5)) patch.scale = @floatCast(wanted.scale);
    if (wanted.has_transform and (!info.enabled or wanted.transform != info.transform))
        patch.transform = std.enums.fromInt(config.output_transform.Transform, wanted.transform);
    // As in Classic: tools see whether the rate varies now. One that switches
    // it chooses Always or Off, and Automatic stays if nobody does.
    if (wanted.has_adaptive_sync and wanted.adaptive_sync != info.vrr_active) patch.adaptive_sync = if (wanted.adaptive_sync) .always else .off;
    return patch;
}

/// All of a tool's patches as they are saved, for the displays as they are now.
fn planAll(self: *Host, arena: std.mem.Allocator, patches: []const Patch) ![]const Patch {
    const outputs = try live.list(self, arena);
    var on: usize = 0;
    for (outputs) |*info| {
        const enabled = for (patches) |patch| {
            if (std.mem.eql(u8, patch.output, live.nameOf(info))) break patch.enabled orelse info.enabled;
        } else info.enabled;
        on += @intFromBool(enabled);
    }
    if (on == 0) return error.LastOutput;
    const planned = try arena.alloc(Patch, patches.len);
    var count: usize = 0;
    for (patches) |patch| {
        const info = for (outputs) |*info| {
            if (std.mem.eql(u8, live.nameOf(info), patch.output)) break info;
        } else return error.UnknownOutput;
        planned[count] = try settle(info, self.monitor(&info.name) orelse .{}, patch) orelse continue;
        planned[count].output = patch.output;
        count += 1;
    }
    return planned[0..count];
}

fn start(self: *Host, from: @FieldType(Change, "from"), patches: []const Patch) !void {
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
    const from_owned: @TypeOf(from) = switch (from) {
        .ipc => |caller| .{ .ipc = try caller.own(mem) },
        .tool => from,
    };
    const change = try mem.create(Change);
    change.* = .{ .arena = arena, .lease = lease, .from = from_owned, .patches = owned, .path = path };
    if (!try next(self, change)) finish(self, change, {});
}

/// Queues the first patch from `cursor` on that changes something, or all of
/// a tool's.
fn next(self: *Host, change: *Change) !bool {
    while (change.cursor < change.patches.len) : (change.cursor += change.step()) {
        const patches = try change.plan(self);
        if (patches.len == 0) continue;
        try self.capture_disk.?.submitExclusive(change.lease, Task, .{ .change = change, .patches = patches, .path = change.path, .env = self.env });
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
    if (requested.enabled == false and info.enabled) {
        var on: usize = 0;
        for (outputs) |*other| on += @intFromBool(other.enabled);
        if (on <= 1) return error.LastOutput;
    }
    return settle(info, saved, requested);
}

fn settle(info: *const Info, saved: Saved, requested: Patch) !?Patch {
    try requested.validate();
    var patch = requested;
    if (patch.adaptive_sync != null and !info.vrr_supported) return error.Unsupported;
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
    /// In the arena of `change`.
    patches: []const Patch,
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
            .prepare => self.prepared = config.output_save.prepareAll(a, io, self.path, self.patches, self.env) catch |err| {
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
                if (host.session_locked) return error.OutputUnavailable;
                switch (change.from) {
                    .ipc => |caller| {
                        const ipc = host.ipc orelse return error.OutputUnavailable;
                        if (ipc.find(caller.client) == null) return error.OutputUnavailable;
                    },
                    .tool => |tool| if (!tool.reply.wanted.?(tool.ticket)) return error.OutputUnavailable,
                }
                // A display may have come or gone while the file was staged.
                const wanted = try change.plan(host);
                if (wanted.len != self.patches.len) return error.OutputChanged;
                for (wanted, self.patches) |now, before| if (!samePatch(now, before)) return error.OutputChanged;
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
                const outputs = shown[0..native.desktop_outputs(host.server, &shown, shown.len)];
                for (wanted) |patch| if (!inEffect(outputs, patch)) {
                    restore(host);
                    return error.RejectedMode;
                };
                var following = self.*;
                following.phase = .publish;
                if (change.from == .tool) {
                    const tool = change.from.tool;
                    if (!tool.reply.present.?(tool.ticket)) {
                        restore(host);
                        return error.OutputUnavailable;
                    }
                    change.trial = following;
                    host.output_shown = change;
                    self.change = null;
                    self.prepared = null;
                    return;
                }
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
                change.cursor += change.step();
                if (!try next(host, change)) finish(host, change, {});
                self.change = null;
            },
        }
    }

    fn dropPrepared(self: *Task) void {
        if (self.prepared) |*prepared| prepared.deinit();
        self.prepared = null;
    }

    pub fn deinit(self: *Task) void {
        self.dropPrepared();
        if (self.change) |change| change.destroy();
    }
};

/// Every display showed a frame with the new settings, or `all` is false.
pub fn presented(context: ?*anyopaque, ticket: u64, all: bool) callconv(.c) void {
    const host: *Host = @ptrCast(@alignCast(context.?));
    const change = host.output_shown orelse return;
    if (change.from.tool.ticket != ticket) return;
    host.output_shown = null;
    const failure: anyerror = if (all) blk: {
        host.capture_disk.?.submitExclusive(change.lease, Task, change.trial.?) catch |err| break :blk err;
        change.trial = null;
        return;
    } else error.OutputUnavailable;
    log.warn("a display tool's settings were not kept: {t}", .{failure});
    restore(host);
    finish(host, change, failure);
}

/// The session ends: the settings on disk are the ones from before.
pub fn abandon(host: *Host) void {
    const change = host.output_shown orelse return;
    host.output_shown = null;
    host.output_trial = null;
    host.capture_disk.?.endExclusive(change.lease);
    change.destroy();
}

fn inEffect(outputs: []const Info, patch: Patch) bool {
    for (outputs) |*info| {
        if (!std.mem.eql(u8, live.nameOf(info), patch.output)) continue;
        if (patch.enabled) |enabled| if (enabled != info.enabled) return false;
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
        if (change.from == .ipc) ipc.reply(change.from.ipc, result);
        ipc.changed();
    }
    if (change.from == .tool) change.from.tool.reply.finished.?(change.from.tool.ticket, if (result) |_| true else |_| false);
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

test "display tools change what differs, and pin the rest only if something moves" {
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
    var buffer: [max_outputs]Patch = undefined;
    // Closing the lid with a monitor plugged in.
    wanted[1].enabled = true;
    wanted[1].has_mode = true;
    wanted[1].mode = .{ .width = 2560, .height = 1440, .refresh_mhz = 0 };
    const swap = differences(&outputs, &wanted, &buffer);
    try t.expect(swap.len == 2 and swap[0].enabled == false and swap[0].width == null);
    try t.expect(swap[1].enabled == true and swap[1].width == 2560 and swap[1].refresh_mhz == null);
    // As they are now, in 256ths: nothing to do.
    wanted[0] = .{ .name = outputs[0].name, .enabled = true, .has_mode = true, .mode = .{ .width = 1920, .height = 1080, .refresh_mhz = 60000 }, .has_position = true, .has_scale = true, .scale = 1.25, .has_transform = true, .has_adaptive_sync = true };
    try t.expectEqual(@as(usize, 0), differences(&outputs, wanted[0..1], &buffer).len);
    // Its rate varies now, and the tool leaves it so.
    outputs[0].vrr_active = true;
    wanted[0].adaptive_sync = true;
    try t.expectEqual(@as(usize, 0), differences(&outputs, wanted[0..1], &buffer).len);
    wanted[0].adaptive_sync = false;
    const fixed = differences(&outputs, wanted[0..1], &buffer);
    try t.expect(fixed.len == 1 and fixed[0].adaptive_sync == .off and fixed[0].x == null);
    wanted[0].adaptive_sync = true;
    wanted[0].scale = 1.5;
    const scaled = differences(&outputs, wanted[0..1], &buffer);
    try t.expect(scaled.len == 1 and scaled[0].scale == 1.5 and scaled[0].x == 0 and scaled[0].transform == null and scaled[0].adaptive_sync == null);
}
