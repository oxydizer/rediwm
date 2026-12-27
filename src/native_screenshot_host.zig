//! Host side of presentation-qualified screenshot acquisition. No encoding,
//! destination resolution or file publication happens on the event loop.
const std = @import("std");
const native = @import("c_native");
const wl = @import("wayland").server.wl;
const i18n = @import("i18n");
const worker = @import("screenshot/worker.zig");
const History = @import("capture/folder_history.zig").History;
const a = std.heap.c_allocator;

pub const Output = native.struct_desktop_capture_output;
pub const Region = struct { x: i32, y: i32, width: i32, height: i32 };
pub const Target = union(enum) {
    output: Output,
    region: struct { output: Output, box: Region },
    window: struct { output: Output, id: u64 },
};

/// Both the one-shot screenshot and managed recorder pin precisely the
/// source that the picker selected.
pub fn rawRequest(target: Target, id: u64) native.struct_desktop_capture_request {
    const output = switch (target) {
        .output => |value| value,
        .region => |region| region.output,
        .window => |window| window.output,
    };
    var raw: native.struct_desktop_capture_request = .{ .id = id, .layout_revision = output.layout_revision, .head = output.head };
    switch (target) {
        .output => {},
        .region => |region| {
            raw.x = region.box.x;
            raw.y = region.box.y;
            raw.width = region.box.width;
            raw.height = region.box.height;
        },
        .window => |window| raw.window = window.id,
    }
    return raw;
}

pub const Port = struct {
    server: *anyopaque,
    loop: *wl.EventLoop,
    io: std.Io,
    env: std.process.Environ,
    context: *anyopaque,
    changed: *const fn (*anyopaque) void,
    report: *const fn (*anyopaque, []const u8, []const u8) void,
};

const Pending = struct {
    id: u64,
    grant: native.struct_capture_clipboard_grant,
    output: Output,
    mode: []const u8,
    destination: ?worker.AutoDestination,
    encoding: bool = false,
    retired: bool = false,
};

pub const Manager = struct {
    port: ?Port = null,
    pool: ?*worker.WorkerPool = null,
    pending: ?Pending = null,
    next_id: u64 = 0,
    history: History = .{},
    closing: bool = false,

    pub fn active(self: *const Manager) bool {
        const port = self.port orelse return false;
        return !self.closing and native.desktop_hardware_active(port.server);
    }

    pub fn outputs(self: *const Manager, buffer: []Output) usize {
        const port = self.port orelse return 0;
        if (!self.active()) return 0;
        return @min(buffer.len, native.desktop_capture_outputs(port.server, buffer.ptr, buffer.len));
    }

    pub fn currentOutput(self: *const Manager, head: u32) ?Output {
        var storage: [16]Output = undefined;
        const len = self.outputs(&storage);
        for (storage[0..len]) |output| if (output.head == head) return output;
        return null;
    }

    pub fn request(self: *Manager, target: Target, save_to_disk: bool) !void {
        const port = self.port orelse return error.CaptureUnavailable;
        if (!self.active()) return error.CaptureUnavailable;
        if (self.pending != null) return error.Busy;
        const output = switch (target) {
            .output => |value| value,
            .region => |region| region.output,
            .window => |window| window.output,
        };
        if (self.pool == null) self.pool = try worker.WorkerPool.initWithContext(a, port.loop, self, workerComplete);
        errdefer self.retireIdle();
        var grant: native.struct_capture_clipboard_grant = undefined;
        if (!native.desktop_clipboard_capture_grant(port.server, &grant)) return error.CaptureUnavailable;
        self.next_id +%= 1;
        if (self.next_id == 0) self.next_id = 1;
        const raw = rawRequest(target, self.next_id);
        self.pending = .{
            .id = raw.id,
            .grant = grant,
            .output = output,
            .mode = if (target == .window) "window-content" else "output",
            .destination = if (save_to_disk) .{
                .io = port.io,
                .env = port.env,
                .epoch_sec = @intCast(@divTrunc(std.Io.Clock.real.now(port.io).nanoseconds, std.time.ns_per_s)),
            } else null,
        };
        if (!native.desktop_capture_request(port.server, &raw, self, captureComplete)) {
            self.pending = null;
            return error.CaptureUnavailable;
        }
    }

    /// Lock retires pending presentation and prevents any old clipboard or
    /// history feedback, even if the session unlocks before encoding ends.
    /// A pre-lock image already handed to the disk worker can finish the
    /// user-requested file save, but never captures pixels from the guard.
    pub fn retire(self: *Manager) void {
        const port = self.port orelse return;
        if (self.pending) |*pending| {
            pending.retired = true;
            if (!pending.encoding) native.desktop_capture_cancel(port.server, pending.id);
        }
    }

    // Called from a later host step, not from the worker's event callback.
    pub fn retireIdle(self: *Manager) void {
        if (self.pending == null) if (self.pool) |pool| {
            if (pool.outstanding != 0) return;
            self.pool = null;
            pool.deinit();
        };
    }

    pub fn deinit(self: *Manager) void {
        self.closing = true;
        self.retire();
        if (self.pool) |pool| pool.deinit();
        self.pool = null;
        self.pending = null;
        self.port = null;
    }

    fn changed(self: *Manager) void {
        if (self.port) |port| if (!self.closing) port.changed(port.context);
    }

    fn report(self: *Manager, title: []const u8, body: []const u8) void {
        if (self.active()) if (self.port) |port| port.report(port.context, title, body);
    }

    fn failed(self: *Manager, reason: []const u8) void {
        self.pending = null;
        self.report(i18n.tr("Screenshot failed"), reason);
        self.changed();
    }

    fn name(output: *const Output) []const u8 {
        return std.mem.sliceTo(&output.name, 0);
    }

    fn queue(self: *Manager, pending: Pending, ticket: u64, pixels: []u32, width: u32, height: u32) !void {
        const pool = self.pool orelse return error.CaptureUnavailable;
        const output_name = try a.dupe(u8, name(&pending.output));
        errdefer a.free(output_name);
        const mode = try a.dupe(u8, pending.mode);
        errdefer a.free(mode);
        try pool.enqueue(.{
            .job_id = pending.id,
            .width = width,
            .height = height,
            .output_name = output_name,
            .capture_mode = mode,
            .frame_seq = ticket,
            .path = null,
            .pixels = pixels,
            .destination_request = pending.destination,
        });
    }

    fn captureComplete(raw: ?*anyopaque, id: u64, ticket: u64, pixels: [*c]u32, width: u32, height: u32) callconv(.c) void {
        const self: *Manager = @ptrCast(@alignCast(raw.?));
        const image = if (pixels != null) pixels[0 .. @as(usize, width) * height] else null;
        var owns = true;
        defer if (owns) if (image) |owned| a.free(owned);
        const pending = self.pending orelse return;
        if (id != pending.id) return;
        if (pending.retired or self.closing or !self.active()) {
            self.pending = null;
            self.changed();
            return;
        }
        const owned = image orelse return self.failed("");
        self.queue(pending, ticket, owned, width, height) catch |err| return self.failed(@errorName(err));
        owns = false;
        self.pending.?.encoding = true;
    }

    fn workerComplete(raw: *anyopaque, result: worker.Result) void {
        const self: *Manager = @ptrCast(@alignCast(raw));
        const pending = self.pending orelse return;
        if (pending.id != result.job_id) return;
        self.pending = null;
        defer self.changed();
        if (pending.retired or !self.active()) return;
        if (result.err_msg) |message| return self.report(i18n.tr("Screenshot failed"), message);
        const port = self.port.?;
        const copied = if (result.png) |png| native.desktop_clipboard_capture_png(port.server, &pending.grant, png.ptr, png.len) else false;
        if (result.path) |path| {
            _ = self.history.remember(.screenshots, path);
            self.report(if (copied) i18n.tr("Screenshot saved and copied") else i18n.tr("Screenshot saved; clipboard failed"), path);
        } else if (copied) self.report(i18n.tr("Screenshot copied"), "") else self.report(i18n.tr("Screenshot failed"), i18n.tr("Could not copy screenshot to clipboard"));
    }
};
