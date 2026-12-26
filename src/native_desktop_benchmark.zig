//! Private benchmark commands and control channel.

const std = @import("std");
const native = @import("c_native");
const kit = @import("app_kit");
const wl = kit.wayland.server.wl;
const Host = @import("native_desktop.zig").Host;
const notificationChanged = Host.notificationChanged;

// Fixed, private benchmark IPC. The harness creates the connected socket
// before launch; there is no bind/listen endpoint in the user's session.
pub fn closeBenchmark(self: *Host) void {
    if (self.benchmark_source) |source| source.remove();
    self.benchmark_source = null;
    if (self.benchmark_fd) |fd| _ = std.c.close(fd);
    self.benchmark_fd = null;
    if (self.benchmark_drag_id != 0) {
        var box: native.struct_desktop_capture_window = undefined;
        _ = native.desktop_benchmark_drag(self.server, &self.benchmark_drag_id, 3, 0, 0, 0, &box);
        self.benchmark_drag_id = 0;
    }
    if (self.benchmark_recording) self.recording.stop();
    self.benchmark_recording = false;
}

pub fn benchmarkReply(self: *Host, command: []const u8, response: []u8) []const u8 {
    if (self.verifiedLogin() or !self.screenshot.active()) return "blocked";
    if (std.mem.eql(u8, command, "info")) {
        var map = self.app.?.worker.cloneChildEnv() catch return "unavailable";
        defer map.deinit();
        const display = map.get("DISPLAY") orelse return "unavailable";
        const authority = map.get("XAUTHORITY") orelse return "unavailable";
        var outputs: [2]@import("native_screenshot_host.zig").Output = undefined;
        if (self.screenshot.outputs(&outputs) != 1) return "unsupported-output-count";
        return std.fmt.bufPrint(response, "ok\n{s}\n{s}\n{d} {d}\n{d}", .{ display, authority, outputs[0].width, outputs[0].height, std.c.getpid() }) catch "unavailable";
    }
    if (std.mem.startsWith(u8, command, "idle-")) {
        var sample: native.struct_desktop_idle_sample = undefined;
        if (self.recording.status() != .idle or !native.desktop_benchmark_idle(self.server, &sample)) return "unavailable";
        if (std.mem.eql(u8, command, "idle-open-calendar")) {
            if (self.bar.menuOpen() or self.app == null) return "busy";
            self.bar.calendar.show();
            self.bar.layoutMenu();
            notificationChanged(self);
            return "ok";
        }
        if (std.mem.eql(u8, command, "idle-close-calendar")) {
            if (!self.bar.calendar.open) return "not-open";
            self.bar.dismiss();
            notificationChanged(self);
            return "ok";
        }
        if (!std.mem.eql(u8, command, "idle-sample")) return "unknown-command";
        const menu: u32 = if (self.bar.calendar.open) 1 else if (self.bar.menuOpen()) 2 else 0;
        return std.fmt.bufPrint(response, "ok {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d}", .{ sample.repaints, sample.renders, sample.damaged, sample.shell_updates, sample.shell_changes, sample.shell_timers, sample.shell_workers, sample.shell_idles, sample.short_arms, sample.publishes, sample.requests, sample.attempts, sample.kept, sample.modesets, sample.failed, sample.queued, sample.completed, sample.layout_revision, sample.pending, menu, std.c.getpid() }) catch "unavailable";
    }
    if (std.mem.startsWith(u8, command, "resize-")) {
        const scene_info = std.mem.eql(u8, command, "resize-info") and
            std.mem.eql(u8, self.env.getPosix("REDIWM_NATIVE_DRAG_BENCH") orelse "", "1") and
            (std.mem.eql(u8, self.env.getPosix("REDIWM_NATIVE_DRAG_GPU_TIMING") orelse "", "1") or
                std.mem.eql(u8, self.env.getPosix("REDIWM_NATIVE_OVERLAY_BACKGROUND_PROOF") orelse "", "1"));
        if (!scene_info and !std.mem.eql(u8, self.env.getPosix("REDIWM_NATIVE_RESIZE_BENCH") orelse "", "1")) return "blocked";
        if (std.mem.eql(u8, command, "resize-info")) {
            var outputs: [2]@import("native_screenshot_host.zig").Output = undefined;
            if (self.screenshot.outputs(&outputs) != 1) return "unsupported-output-count";
            return std.fmt.bufPrint(response, "ok\n{s}\n{d} {d}\n{d}", .{ self.socket, outputs[0].width, outputs[0].height, std.c.getpid() }) catch "unavailable";
        }
        const query = std.mem.eql(u8, command, "resize-window");
        const end_grab = std.mem.eql(u8, command, "resize-end");
        const begin_grab = std.mem.eql(u8, command, "resize-begin");
        const resize_step = std.mem.startsWith(u8, command, "resize-step ");
        if (!query and !end_grab and !begin_grab and !resize_step) return "invalid";
        var width: c_int = 320;
        var height: c_int = 240;
        if (resize_step) {
            var fields = std.mem.splitScalar(u8, command[12..], ' ');
            width = std.fmt.parseInt(c_int, fields.next() orelse return "invalid", 10) catch return "invalid";
            height = std.fmt.parseInt(c_int, fields.next() orelse return "invalid", 10) catch return "invalid";
            if (fields.next() != null) return "invalid";
        }
        const action: c_uint = if (query) 0 else if (begin_grab) 1 else if (resize_step) 2 else 3;
        var box: native.struct_desktop_capture_window = undefined;
        if (!native.desktop_benchmark_resize(self.server, &self.benchmark_drag_id, action, width, height, &box)) return "unavailable";
        if (end_grab) return "ok";
        return std.fmt.bufPrint(response, "ok {d} {d} {d} {d}", .{ box.x, box.y, box.width, box.height }) catch "unavailable";
    }
    if (std.mem.startsWith(u8, command, "drag-")) {
        if (!std.mem.eql(u8, self.env.getPosix("REDIWM_NATIVE_DRAG_BENCH") orelse "", "1")) return "blocked";
        const query = std.mem.eql(u8, command, "drag-window");
        const end_grab = std.mem.eql(u8, command, "drag-end");
        const begin_grab = std.mem.startsWith(u8, command, "drag-begin ");
        const move_grab = std.mem.startsWith(u8, command, "drag-move ");
        if (!query and !end_grab and !begin_grab and !move_grab) return "invalid";
        var x: c_int = 0;
        var y: c_int = 0;
        var request_ns: u64 = 0;
        if (begin_grab or move_grab) {
            const coordinate_offset: usize = if (begin_grab) 11 else 10;
            var fields = std.mem.splitScalar(u8, command[coordinate_offset..], ' ');
            x = std.fmt.parseInt(c_int, fields.next() orelse return "invalid", 10) catch return "invalid";
            y = std.fmt.parseInt(c_int, fields.next() orelse return "invalid", 10) catch return "invalid";
            if (move_grab) request_ns = std.fmt.parseInt(u64, fields.next() orelse return "invalid", 10) catch return "invalid";
            if (fields.next() != null) return "invalid";
        }
        const action: c_uint = if (query) 0 else if (begin_grab) 1 else if (move_grab) 2 else 3;
        var box: native.struct_desktop_capture_window = undefined;
        if (!native.desktop_benchmark_drag(self.server, &self.benchmark_drag_id, action, request_ns, x, y, &box)) return "unavailable";
        if (end_grab) return "ok";
        return std.fmt.bufPrint(response, "ok {d} {d} {d} {d}", .{ box.x, box.y, box.width, box.height }) catch "unavailable";
    }
    if (std.mem.eql(u8, command, "window") or std.mem.startsWith(u8, command, "move ") or std.mem.startsWith(u8, command, "measure-move ")) {
        const move = !std.mem.eql(u8, command, "window");
        const measure = std.mem.startsWith(u8, command, "measure-move ");
        var request_ns: u64 = 0;
        var x: c_int = 0;
        var y: c_int = 0;
        if (move) {
            const coordinate_offset: usize = if (measure) 13 else 5;
            var fields = std.mem.splitScalar(u8, command[coordinate_offset..], ' ');
            x = std.fmt.parseInt(c_int, fields.next() orelse return "invalid", 10) catch return "invalid";
            y = std.fmt.parseInt(c_int, fields.next() orelse return "invalid", 10) catch return "invalid";
            if (measure) request_ns = std.fmt.parseInt(u64, fields.next() orelse return "invalid", 10) catch return "invalid";
            if (fields.next() != null) return "invalid";
        }
        var box: native.struct_desktop_capture_window = undefined;
        if (!native.desktop_benchmark_glx(self.server, move, measure, request_ns, x, y, &box)) return "unavailable";
        return std.fmt.bufPrint(response, "ok {d} {d} {d} {d}", .{ box.x, box.y, box.width, box.height }) catch "unavailable";
    }
    if (std.mem.eql(u8, command, "record-start")) {
        if (self.recording.status() != .idle or self.benchmark_recording) return "busy";
        const output = self.screenshot.currentOutput(0) orelse return "unavailable";
        self.queueRecording(.{ .output = output }) catch return "unavailable";
        self.benchmark_recording = true;
        return "ok";
    }
    if (std.mem.eql(u8, command, "record-stop")) {
        if (!self.benchmark_recording or self.recording.status() != .recording) return "not-recording";
        self.recording.stop();
        self.benchmark_recording = false;
        return "ok";
    }
    if (std.mem.eql(u8, command, "record-status")) {
        // The manager has spawned the child before its Wayland capture
        // session exists. Do not start the timed phase on mere spawn.
        const status = self.recording.status();
        const state = if (status == .recording and !native.desktop_capturing(self.server)) "starting" else @tagName(status);
        return std.fmt.bufPrint(response, "{s} {d}", .{ state, self.recording.receipt_generation }) catch "unavailable";
    }
    return "unknown-command";
}

pub fn benchmarkFd(fd: c_int, _: wl.EventMask, self: *Host) c_int {
    var command: [64]u8 = undefined;
    const got = std.posix.system.recv(fd, &command, command.len, std.posix.MSG.DONTWAIT | std.posix.MSG.TRUNC);
    if (got < 0 and std.posix.errno(got) == .AGAIN) return 0;
    if (got <= 0 or got > command.len) {
        self.closeBenchmark();
        return 0;
    }
    var response: [4096]u8 = undefined;
    const reply = self.benchmarkReply(command[0..@intCast(got)], &response);
    if (std.posix.system.send(fd, reply.ptr, reply.len, std.posix.MSG.DONTWAIT | std.posix.MSG.NOSIGNAL) != reply.len) self.closeBenchmark();
    return 0;
}
