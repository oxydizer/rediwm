//! Desktop properties, launches, clipboard and selection callbacks.

const std = @import("std");
const c = @import("c_gfx");
const native = @import("c_native");
const watcher = @import("desktop/watcher.zig");
const desktop_host = @import("desktop/host.zig");
const a = std.heap.c_allocator;
const Host = @import("native_desktop.zig").Host;
const from = Host.from;

pub fn propertiesExecutor(context: ?*anyopaque) anyerror!*@import("desktop/properties_executor.zig").Executor {
    const self = from(context);
    const app = if (self.app) |*value| value else return error.Unavailable;
    return self.properties.ensure(self.io, self.loop, .{ .app = app, .context = self, .changed = propertiesChanged });
}

pub fn propertiesChanged(context: *anyopaque) void {
    const self = from(context);
    if (self.app) |*app| watcher.Worker.signal(app.worker.wake_main);
}

pub fn newest(context: ?*anyopaque) u64 {
    return native.desktop_newest_window(from(context).server);
}

pub fn appeared(context: ?*anyopaque, pid: i32, app_id: []const u8, after: u64) bool {
    return native.desktop_window_appeared(from(context).server, pid, app_id.ptr, app_id.len, after);
}

pub fn bottom(context: ?*anyopaque) ?i32 {
    const bar = &from(context).bar;
    return bar.output.height - bar.work.y - bar.work.height;
}

pub fn notificationChanged(context: ?*anyopaque) void {
    const self = from(context);
    if (self.ipc) |ipc| ipc.shellChanged();
    self.bar.dirty = true;
    if (self.app) |*app| watcher.Worker.signal(app.worker.wake_main);
}

pub fn notify(context: ?*anyopaque, message: []const u8) void {
    const self = from(context);
    _ = self.notifications.postNotification("RediWM", 0, "", @import("i18n").tr("Desktop"), message, &.{}, 1, false, false, -1, "rediwm", null) catch |err| {
        std.log.warn("desktop notification: {t}: {s}", .{ err, message });
    };
}

pub fn publishSelection(context: ?*anyopaque, paths: []const []const u8, cut: bool) void {
    const self = from(context);
    if (paths.len == 0) return native.desktop_clipboard_clear_owned(self.server);
    const uris = @import("desktop/dnd.zig").uriList(a, paths) catch return;
    defer a.free(uris);
    if (!native.desktop_clipboard_files(self.server, uris.ptr, uris.len, cut))
        std.log.warn("native desktop clipboard: could not publish file selection", .{});
}

pub fn pasteFiles(context: ?*anyopaque, dir: []const u8) desktop_host.Paste {
    const self = from(context);
    if (self.file_paste_pending) return .ignored;
    const fd = native.desktop_clipboard_paste_files(self.server);
    if (fd == -2) return .local;
    if (fd < 0) return .ignored;
    const app = &self.app.?;
    app.worker.drop_done.store(false, .release);
    app.worker.enqueue(.{ .kind = .drop, .path = dir, .value = "paste", .fd = fd, .file_cell = app.geometry.snap(app.x, app.y) });
    self.file_paste_pending = true;
    return .transfer;
}

pub fn copyText(context: ?*anyopaque, bytes: []const u8) bool {
    const self = from(context);
    const published = native.desktop_clipboard_text(self.server, bytes.ptr, bytes.len);
    if (!published) std.log.warn("native desktop clipboard: could not publish text selection", .{});
    return published;
}

pub fn pasteText(context: ?*anyopaque) void {
    const self = from(context);
    self.text_paste.cancel();
    const app = &self.app.?;
    if (app.notes.focus == null or app.notes.items.items.len == 0 or self.bar.start.open) return;
    const fd = native.desktop_clipboard_paste_text(self.server);
    if (fd < 0) return;
    self.text_paste_note = app.notes.front().id;
    self.text_paste_target = .note;
    _ = self.text_paste.attach(self.loop, a, fd, @import("clipboard_pipe.zig").max_text_bytes, false, 5000, *Host, pasted, self);
}

pub fn pasted(self: *Host, bytes: []const u8) void {
    const app = if (self.app) |*value| value else return;
    if (!native.desktop_clipboard_text_access(self.server)) return;
    if (self.text_paste_target == .start) {
        if (!self.bar.start.open or !self.bar.start.insertPasted(app, bytes)) return;
        self.bar.layoutMenu();
        self.bar.dirty = true;
        watcher.Worker.signal(app.worker.wake_main);
        return;
    }
    if (self.bar.start.open or app.notes.focus == null or app.notes.items.items.len == 0 or
        app.notes.front().id != self.text_paste_note or app.menu or app.edit != .none) return;
    @import("desktop/note_input.zig").pasted(app, bytes);
    app.invalidate();
    watcher.Worker.signal(app.worker.wake_main);
}

pub fn copyStart(self: *Host, cut: bool) void {
    const bytes = self.bar.start.selectedText();
    if (bytes.len == 0 or !copyText(self, bytes)) return;
    if (cut) {
        self.bar.start.cutSelected(&self.app.?);
        self.bar.layoutMenu();
        self.bar.dirty = true;
    }
}

pub fn pasteStart(self: *Host) void {
    self.text_paste.cancel();
    const fd = native.desktop_clipboard_paste_text(self.server);
    if (fd < 0) return;
    self.text_paste_target = .start;
    _ = self.text_paste.attach(self.loop, a, fd, 4096, false, 5000, *Host, pasted, self);
}

pub fn cancelPaste(context: ?*anyopaque) void {
    from(context).text_paste.cancel();
}

pub fn launchAccepted(context: ?*anyopaque, token: u64) void {
    const self = from(context);
    if (self.bar.start.launchAccepted(token)) {
        self.bar.layoutMenu();
        self.bar.dirty = true;
    }
}

pub fn clipboardRetire(context: ?*anyopaque) callconv(.c) void {
    native.desktop_clipboard_clear_owned(from(context).server);
}

pub fn clipboardSend(context: ?*anyopaque, bytes: [*c]const u8, len: usize, fd: c_int) callconv(.c) void {
    const self = from(context);
    if (self.app != null) {
        _ = self.clipboard_writers.start(self.loop, a, fd, bytes[0..len], 10_000);
    } else _ = std.c.close(fd);
}
