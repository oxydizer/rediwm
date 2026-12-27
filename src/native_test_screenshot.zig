//! Presentation-qualified screenshot IPC for the private simulated KMS seat.
//! Shares native acquisition and the Classic PNG worker. No clipboard,
//! notification, new frame scheduler, or real-session capture authority.
const std = @import("std");
const native = @import("c_native");
const p = @import("ipc/protocol.zig");
const Ipc = @import("ipc/native_server.zig");
const worker = @import("screenshot/worker.zig");
const Host = @import("native_desktop.zig").Host;
const Target = @import("native_screenshot_host.zig");
const a = std.heap.c_allocator;
const wl = @import("wayland").server.wl;
const options = @import("native_options");

pub fn enabled(host: *Host) bool {
    return options.test_capture and options.test_waits and options.kms and
        @import("native_test_motion.zig").fixture(host);
}

/// Sample already-presented synthetic software scanout. No screenshot
/// request, encoder, disk access, renderer call or frame scheduling.
pub fn sample(context: *anyopaque, allocator: std.mem.Allocator, args: p.SamplePixelsParams) !p.Response {
    const host = Host.from(context);
    if (!enabled(host)) return error.PermissionDenied;
    const ipc = @import("native_ipc.zig");
    const epoch = try ipc.epoch(host);
    const layout = try ipc.frameLayout(host);
    const c = @import("native_scene");
    const scene: *c.struct_server = @ptrCast(@alignCast(host.server));
    const read = scene.test_sample_presented orelse return error.Unsupported;
    if (host.recording.status() != .idle or host.bar.picker.open or host.test_screenshot.pending != null or
        scene.guard_view != null or scene.desktop_capture_pending != null or c.desktop_capturing(scene))
        return error.CaptureUnavailable;
    if (args.x < 0 or args.y < 0 or args.width == 0 or args.height == 0 or args.width > 1024 or args.height > 1024 or
        @as(usize, args.width) * args.height > 32768) return error.InvalidCoordinates;
    var outputs: [16]Target.Output = undefined;
    const count = host.screenshot.outputs(&outputs);
    if (count == 0) return error.NoOutput;
    const output = if (args.output) |name| blk: {
        for (outputs[0..count]) |candidate| {
            if (std.mem.eql(u8, name, std.mem.sliceTo(&candidate.name, 0))) break :blk candidate;
        }
        return error.UnknownOutput;
    } else outputs[0];
    if (output.layout_revision != layout) return error.CaptureUnavailable;
    if (@as(i64, args.x) + args.width > output.pixel_width or @as(i64, args.y) + args.height > output.pixel_height)
        return error.InvalidCoordinates;
    const pixels = try allocator.alloc(u32, @as(usize, args.width) * args.height);
    errdefer allocator.free(pixels);
    if (!read(scene, output.head, args.x, args.y, args.width, args.height, pixels.ptr, pixels.len, epoch, layout))
        return error.CaptureUnavailable;
    // The backend accepts SDR software scanout only. Raw and converted
    // requests both name those same displayed RGB bytes, never HDR/PQ.
    return .{ .ok = .{ .sample_pixels = .{
        .output = try allocator.dupe(u8, std.mem.sliceTo(&output.name, 0)),
        .x = args.x,
        .y = args.y,
        .width = args.width,
        .height = args.height,
        .pixels = pixels,
        .gpu_readback = false,
    } } };
}

fn validate(args: p.ScreenshotParams) !void {
    // First tranche: real full output only. Do not pass an isolated-window,
    // cursor or cropped request off as a successful full-output shot.
    if (args.window_id != null or args.include_cursor or args.crop != null or args.crop_space != null)
        return error.Unsupported;
    if (args.mode) |mode| if (!std.mem.eql(u8, mode, "output")) return error.Unsupported;
    if (args.path) |path| if (!std.fs.path.isAbsolute(path) or path.len >= 4096 or std.mem.indexOfScalar(u8, path, 0) != null)
        return error.InvalidPath;
}

const Pending = struct {
    caller: Ipc.Caller,
    id: u64,
    epoch: u64,
    layout: u64,
    output: Target.Output,
    path: ?[]const u8 = null,
    encoding: bool = false,
    retired: bool = false,
    disconnected: bool = false,

    fn deinit(self: Pending) void {
        if (self.path) |path| a.free(path);
        if (self.caller.request) |request| if (request == .string) a.free(request.string);
    }
};

pub const Manager = struct {
    pending: ?Pending = null,
    pool: ?*worker.WorkerPool = null,
    retire_idle: ?*wl.EventSource = null,
    next_id: u64 = 0,

    // Keep one real native capture slot and one encoder job. A busy
    // interactive screenshot will refuse the native request normally.
    pub fn request(context: *anyopaque, caller: Ipc.Caller, args: p.ScreenshotParams) !void {
        const host = Host.from(context);
        const self = &host.test_screenshot;
        if (!enabled(host)) return error.PermissionDenied;
        try validate(args);
        const ipc = @import("native_ipc.zig");
        const epoch = try ipc.epoch(host);
        const layout = try ipc.frameLayout(host);
        if (self.pending != null) return error.Busy;
        var outputs: [16]Target.Output = undefined;
        const count = host.screenshot.outputs(&outputs);
        if (count == 0) return error.NoOutput;
        const output = if (args.output) |name| blk: {
            for (outputs[0..count]) |item| {
                if (std.mem.eql(u8, name, std.mem.sliceTo(&item.name, 0))) break :blk item;
            }
            return error.UnknownOutput;
        } else outputs[0];
        const owned_caller = try caller.own(a);
        errdefer if (owned_caller.request) |id| if (id == .string) a.free(id.string);
        const path = if (args.path) |value| try a.dupe(u8, value) else null;
        errdefer if (path) |value| a.free(value);
        if (self.retire_idle) |idle| idle.remove();
        self.retire_idle = null;
        if (self.pool == null) self.pool = try worker.WorkerPool.initWithContext(a, host.loop, host, workerComplete);
        errdefer self.scheduleRetire(host);
        self.next_id +%= 1;
        if (self.next_id == 0) self.next_id = 1;
        const raw = Target.rawRequest(.{ .output = output }, self.next_id);
        self.pending = .{ .caller = owned_caller, .id = raw.id, .epoch = epoch, .layout = layout, .output = output, .path = path };
        if (!native.desktop_capture_request(host.server, &raw, host, captureComplete)) {
            self.pending = null;
            return error.CaptureUnavailable;
        }
    }

    fn stillAllowed(host: *Host, pending: Pending) bool {
        if (!enabled(host) or pending.retired) return false;
        const ipc = @import("native_ipc.zig");
        return (ipc.epoch(host) catch return false) == pending.epoch and
            (ipc.frameLayout(host) catch return false) == pending.layout;
    }

    fn scheduleRetire(self: *Manager, host: *Host) void {
        if (self.retire_idle != null or self.pool == null) return;
        self.retire_idle = host.loop.addIdle(*Host, retirePool, host) catch null;
    }

    fn retirePool(host: *Host) void {
        const self = &host.test_screenshot;
        self.retire_idle = null;
        if (self.pending == null) if (self.pool) |pool| {
            if (pool.outstanding != 0) return;
            self.pool = null;
            pool.deinit();
        };
    }

    fn finish(host: *Host, answer: p.Response) void {
        const self = &host.test_screenshot;
        const pending = self.pending orelse return;
        self.pending = null;
        defer pending.deinit();
        defer self.scheduleRetire(host);
        if (pending.disconnected) return;
        if (host.ipc) |ipc| ipc.replyCapture(pending.caller, pending.epoch, pending.layout, if (stillAllowed(host, pending)) answer else .{ .err = "CaptureUnavailable" });
    }

    fn captureComplete(raw: ?*anyopaque, id: u64, ticket: u64, pixels: [*c]u32, width: u32, height: u32) callconv(.c) void {
        const host = Host.from(raw.?);
        const self = &host.test_screenshot;
        const image = if (pixels != null) pixels[0 .. @as(usize, width) * height] else null;
        var owns = true;
        defer if (owns) if (image) |owned| a.free(owned);
        const pending = self.pending orelse return;
        if (id != pending.id) return;
        if (!stillAllowed(host, pending) or ticket == 0 or image == null) return finish(host, .{ .err = "CaptureUnavailable" });
        const output_name = a.dupe(u8, std.mem.sliceTo(&pending.output.name, 0)) catch return finish(host, .{ .err = "OutOfMemory" });
        var name_owned = true;
        defer if (name_owned) a.free(output_name);
        const mode = a.dupe(u8, "output") catch return finish(host, .{ .err = "OutOfMemory" });
        var mode_owned = true;
        defer if (mode_owned) a.free(mode);
        const path = if (pending.path) |value| a.dupe(u8, value) catch return finish(host, .{ .err = "OutOfMemory" }) else null;
        var path_owned = true;
        defer if (path_owned) if (path) |value| a.free(value);
        const pool = self.pool orelse return finish(host, .{ .err = "CaptureUnavailable" });
        pool.enqueue(.{
            .job_id = id,
            .client_id = pending.caller.client,
            .width = width,
            .height = height,
            .output_name = output_name,
            .capture_mode = mode,
            .frame_seq = ticket,
            .max_inline_bytes = Ipc.max_capture_inline,
            .path = path,
            .pixels = image.?,
        }) catch return finish(host, .{ .err = "Busy" });
        owns = false;
        name_owned = false;
        mode_owned = false;
        path_owned = false;
        self.pending.?.encoding = true;
    }

    fn workerComplete(raw: *anyopaque, result: worker.Result) void {
        const host = Host.from(raw);
        const pending = host.test_screenshot.pending orelse return;
        if (pending.id != result.job_id) return;
        if (result.err_msg) |message| return finish(host, .{ .err = message });
        if (result.data == null and result.path == null) return finish(host, .{ .err = "CaptureUnavailable" });
        finish(host, .{ .ok = .{ .screenshot = .{
            .width = result.width,
            .height = result.height,
            .output_name = result.output_name,
            .capture_mode = result.capture_mode,
            .frame_seq = result.frame_seq,
            .path = result.path,
            .data = result.data,
        } } });
    }

    fn cancel(host: *Host, caller: ?u64, disconnected: bool) void {
        const self = &host.test_screenshot;
        const pending = if (self.pending) |*value| value else return;
        if (caller) |id| if (id != pending.caller.client) return;
        pending.retired = true;
        pending.disconnected = pending.disconnected or disconnected;
        if (!pending.encoding) native.desktop_capture_cancel(host.server, pending.id);
    }

    pub fn close(context: *anyopaque, client: u64) void {
        cancel(Host.from(context), client, true);
    }

    pub fn revoke(host: *Host) void {
        cancel(host, null, false);
    }

    pub fn deinit(host: *Host) void {
        const self = &host.test_screenshot;
        cancel(host, null, true);
        if (self.retire_idle) |idle| idle.remove();
        self.retire_idle = null;
        if (self.pool) |pool| pool.deinit();
        self.pool = null;
        if (self.pending) |pending| pending.deinit();
        self.pending = null;
    }
};

test "native read IPC screenshot refuses unimplemented modes and nonabsolute destinations" {
    try validate(.{});
    try validate(.{ .mode = "output", .path = "/tmp/rediwm-test.png" });
    try std.testing.expectError(error.Unsupported, validate(.{ .window_id = 1 }));
    try std.testing.expectError(error.Unsupported, validate(.{ .include_cursor = true }));
    try std.testing.expectError(error.Unsupported, validate(.{ .crop = .{ .x = 0, .y = 0, .width = 1, .height = 1 } }));
    try std.testing.expectError(error.Unsupported, validate(.{ .mode = "isolated-window" }));
    try std.testing.expectError(error.InvalidPath, validate(.{ .path = "relative.png" }));
    try std.testing.expectError(error.InvalidPath, validate(.{ .path = "/tmp/\x00bad.png" }));
}
