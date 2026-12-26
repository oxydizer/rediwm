//! Screenshot and recording requests, preferences and receipts.

const std = @import("std");
const config = @import("config");
const a = std.heap.c_allocator;
const Host = @import("native_desktop.zig").Host;
const from = Host.from;
const notificationChanged = Host.notificationChanged;

pub fn captureChanged(context: *anyopaque) void {
    notificationChanged(context);
}

pub fn captureReport(context: *anyopaque, title: []const u8, body: []const u8) void {
    const self = from(context);
    _ = self.notifications.postNotification(@import("i18n").tr("Screenshot"), 0, "", title, body, &.{}, 1, false, true, 3500, "", null) catch return;
}

pub fn recordingReport(context: *anyopaque, title: []const u8, body: []const u8) void {
    const self = from(context);
    _ = self.notifications.postNotification(@import("i18n").tr("Screen recording"), 0, "", title, body, &.{}, 1, false, true, 5500, "", null) catch return;
}

pub fn recordingScope(context: *anyopaque, pid: i32) void {
    const self = from(context);
    if (self.app_scopes) |scope| scope.place(pid, "rediwm-recorder");
}

pub fn ensureCaptureDisk(self: *Host) !void {
    if (self.capture_disk == null) self.capture_disk = try @import("config_runtime/disk_lane.zig").For(Host).createWithConfigLock(self, self.io, self.loop, self.env, false);
}

pub fn queueRecording(self: *Host, target: @import("native_screenshot_host.zig").Target) !void {
    if (!@import("native_options").recorder) return error.CaptureUnavailable;
    const token = try self.recording.begin(target);
    errdefer self.recording.stop();
    try self.ensureCaptureDisk();
    try self.capture_disk.?.submit(@import("native_recording.zig").PrepareTask(Host), .{
        .token = token,
        .env = self.env,
        .epoch_sec = @intCast(@divTrunc(std.Io.Clock.real.now(self.io).nanoseconds, std.time.ns_per_s)),
    });
}

pub fn recordingPrepared(self: *Host, token: u64, path: ?[]const u8, failure: ?anyerror) void {
    self.recording.prepared(token, path, failure);
}

pub fn captureSaveValue(self: *Host) bool {
    return self.capture_save_override orelse if (self.preferences) |*prefs| prefs.compositor.screenshot_save_to_disk else true;
}

pub fn queueCapturePreference(self: *Host, desired: bool) !void {
    if (self.capture_save_pending) return error.Busy;
    if (desired == self.captureSaveValue()) {
        self.bar.picker.preferenceSaved(desired, null);
        return;
    }
    const path = try config.path.resolvePath(self.env, a);
    errdefer a.free(path);
    try self.ensureCaptureDisk();
    try self.capture_disk.?.submit(@import("native_capture_preference.zig").Task(Host), .{ .path = path, .enabled = desired });
    self.capture_save_pending = true;
}

pub fn capturePreferenceSaved(self: *Host, enabled: bool, failure: ?anyerror) void {
    self.capture_save_pending = false;
    if (failure == null) {
        self.capture_save_override = enabled;
        if (self.preferences) |*prefs| prefs.compositor.screenshot_save_to_disk = enabled;
    } else if (self.screenshot.active()) captureReport(self, @import("i18n").tr("Screenshot failed"), @errorName(failure.?));
    if (self.bar.picker.open) self.bar.picker.preferenceSaved(enabled, failure);
    captureChanged(self);
}

pub fn captureOpen(context: ?*anyopaque, head: u32, picker: bool) callconv(.c) bool {
    const self = from(context);
    if (!self.screenshot.active()) return false;
    if (self.bar.picker.open) {
        self.bar.dismiss();
        return true;
    }
    const output = self.screenshot.currentOutput(head) orelse {
        captureReport(self, @import("i18n").tr("Screenshot failed"), "");
        return true;
    };
    if (self.capture_save_pending) return true;
    const save = self.captureSaveValue();
    if (picker) {
        if (output.width < 100 or output.height < 110) {
            captureReport(self, @import("i18n").tr("Screenshot failed"), "");
            return true;
        }
        self.text_paste.cancel();
        self.bar.dismiss();
        self.bar.picker.showMode(output, save, @import("native_options").recorder and self.recording.status() == .idle, .screenshot);
        self.bar.dirty = true;
        self.keys.reset();
        return true;
    }
    self.screenshot.request(.{ .output = output }, save) catch |err|
        captureReport(self, @import("i18n").tr("Screenshot failed"), @errorName(err));
    return true;
}

pub fn recordingToggle(context: ?*anyopaque, head: u32, allow_open: bool) callconv(.c) bool {
    const self = from(context);
    if (!@import("native_options").recorder) return false;
    if (self.recording.status() != .idle) {
        self.recording.stop();
        return true;
    }
    if (!allow_open or !self.screenshot.active()) return false;
    if (self.capture_save_pending) return true;
    const output = self.screenshot.currentOutput(head) orelse return false;
    if (output.width < 100 or output.height < 110) return false;
    self.text_paste.cancel();
    self.bar.dismiss();
    self.bar.picker.showMode(output, self.captureSaveValue(), true, .recording);
    self.bar.dirty = true;
    self.keys.reset();
    return true;
}

pub fn pickerStillValid(self: *Host) bool {
    if (!self.bar.picker.open) return false;
    const original = self.bar.picker.output orelse return false;
    const current = self.screenshot.currentOutput(original.head) orelse return false;
    return std.meta.eql(current, original);
}

pub fn capturePickerOpen(context: ?*anyopaque) callconv(.c) bool {
    return from(context).pickerStillValid();
}

pub fn capturePickerHead(context: ?*anyopaque) callconv(.c) u32 {
    const self = from(context);
    return if (self.pickerStillValid()) self.bar.picker.output.?.head else 0;
}
