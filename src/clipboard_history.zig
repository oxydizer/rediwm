//! Session-only history of the seat's regular selection. Never take ownership
//! on copy. Opt-in reads can consume an unmarked one-shot offer.
const std = @import("std");
const c = @import("c");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const gpa = @import("main.zig").gpa;
const Server = @import("Server.zig");
const clipboard = @import("clipboard.zig");

const max_entries = 50;
const max_bytes = 32 << 20;
const max_text = clipboard.max_paste_bytes;
const max_png = 16 << 20;
// Limit the intermediate RGBA raster to 16 MiB. Larger PNGs still paste.
const max_preview_pixels = (16 << 20) / @sizeOf(u32);
pub const thumb_width = 144;
pub const thumb_height = 80;

const Kind = enum { text, files, png };

pub const Entry = struct {
    id: usize,
    kind: Kind,
    bytes: []u8,
    pinned: bool = false,
    timestamp: i64,
    thumbnail: ?[]u32 = null,
    tried_preview: bool = false,

    fn deinit(self: Entry, a: std.mem.Allocator) void {
        a.free(self.bytes);
        if (self.thumbnail) |pixels| std.heap.c_allocator.free(pixels);
    }
};

/// Most recent first. A stable id keeps clicks and keyboard selection on the
/// same item when a pipe completes while the picker is open.
const Store = struct {
    list: std.ArrayList(Entry) = .empty,
    bytes: usize = 0,
    next_id: usize = 1,

    fn deinit(self: *Store, a: std.mem.Allocator) void {
        for (self.list.items) |entry| entry.deinit(a);
        self.list.deinit(a);
    }

    fn remove(self: *Store, a: std.mem.Allocator, index: usize) void {
        const entry = self.list.orderedRemove(index);
        self.bytes -= entry.bytes.len;
        entry.deinit(a);
    }

    fn promote(self: *Store, index: usize) void {
        var entry = self.list.orderedRemove(index);
        entry.timestamp = c.time(null);
        self.list.insertAssumeCapacity(0, entry);
    }

    fn remember(self: *Store, a: std.mem.Allocator, kind: Kind, bytes: []const u8) !bool {
        if (bytes.len == 0) return false;
        if (kind == .png) {
            if (bytes.len < 24 or bytes.len > max_png or !std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) return false;
        } else {
            if (bytes.len > max_text or std.mem.indexOfScalar(u8, bytes, 0) != null or !std.unicode.utf8ValidateSlice(bytes)) return false;
        }
        var pinned_bytes: usize = 0;
        var pins: usize = 0;
        for (self.list.items, 0..) |entry, i| {
            if (entry.kind == kind and std.mem.eql(u8, bytes, entry.bytes)) {
                self.promote(i);
                return true;
            }
            if (entry.pinned) {
                pinned_bytes += entry.bytes.len;
                pins += 1;
            }
        }
        if (pins == max_entries or pinned_bytes + bytes.len > max_bytes) return false;
        try self.list.ensureUnusedCapacity(a, 1);
        const owned = try a.dupe(u8, bytes);
        while (self.list.items.len >= max_entries or self.bytes + bytes.len > max_bytes) {
            var last = self.list.items.len - 1;
            while (self.list.items[last].pinned) last -= 1;
            self.remove(a, last);
        }
        self.list.insertAssumeCapacity(0, .{ .id = self.next_id, .kind = kind, .bytes = owned, .timestamp = c.time(null) });
        self.next_id += 1;
        self.bytes += bytes.len;
        return true;
    }
};

pub const History = struct {
    server: ?*Server = null,
    focus_generation: u64 = 0,
    focus: wl.Listener(*wlr.Seat.event.KeyboardFocusChange) = .init(focusChanged),
    selection: wl.Listener(*wlr.Seat) = .init(selectionChanged),
    read: clipboard.Reader = .{},
    restoring: bool = false,
    store: Store = .{},
    preview: ?*Preview = null,

    pub fn start(self: *History, server: *Server) void {
        self.server = server;
        server.input.seat.events.set_selection.add(&self.selection);
        server.input.seat.keyboard_state.events.focus_change.add(&self.focus);
    }

    fn focusChanged(listener: *wl.Listener(*wlr.Seat.event.KeyboardFocusChange), _: *wlr.Seat.event.KeyboardFocusChange) void {
        const self: *History = @fieldParentPtr("focus", listener);
        self.focus_generation +%= 1;
    }

    pub fn deinit(self: *History) void {
        if (self.server == null) return;
        self.selection.link.remove();
        self.focus.link.remove();
        self.read.cancel();
        if (self.preview) |job| job.destroy();
        self.store.deinit(gpa);
        self.* = .{};
    }

    pub fn clear(self: *History) void {
        self.read.cancel();
        self.store.deinit(gpa);
        // An outstanding thumbnail belongs to a retired id. Let it finish
        // asynchronously without blocking a config reload on a large image.
        self.store = .{ .next_id = self.store.next_id };
        if (self.server) |server| {
            if (server.input.open_start_menu) |menu| if (menu.mode == .clipboard) {
                if (@import("Output.zig").fromWlr(menu.wlr_output)) |output| output.closeStartMenu();
            };
        }
    }

    pub fn entries(self: *const History) []const Entry {
        return self.store.list.items;
    }

    fn selectionChanged(listener: *wl.Listener(*wlr.Seat), seat: *wlr.Seat) void {
        const self: *History = @fieldParentPtr("selection", listener);
        const server = self.server orelse return;
        self.read.cancel();
        if (!server.config.compositor.clipboard_history or self.restoring or server.locker != null or server.polkit_dialog != null) return;
        const source = seat.selection_source orelse return;
        // A password manager can explicitly ask clipboard managers to ignore
        // the selection. Never request even the text representation in that case.
        for ([_][]const u8{ "x-kde-passwordManagerHint", "application/x-kde-passwordManagerHint", "application/x-keepassxc", "org.nspasteboard.ConcealedType" }) |hint| {
            if (clipboard.offers(source, hint)) return;
        }
        if (clipboard.offers(source, "text/uri-list")) {
            self.read.request(server, source, "text/uri-list", max_text, *History, filesReady, self);
        } else if (clipboard.offers(source, "x-special/gnome-copied-files")) {
            self.read.request(server, source, "x-special/gnome-copied-files", max_text, *History, gnomeReady, self);
        } else if (clipboard.offers(source, "image/png")) {
            self.read.request(server, source, "image/png", max_png, *History, imageReady, self);
        } else if (clipboard.pickTextMime(source)) |mime| {
            self.read.request(server, source, mime, max_text, *History, textReady, self);
        }
    }

    fn gnomeReady(self: *History, bytes: []const u8) void {
        const end = std.mem.indexOfScalar(u8, bytes, '\n') orelse return;
        const action = std.mem.trimEnd(u8, bytes[0..end], "\r");
        if (std.mem.eql(u8, action, "copy") or std.mem.eql(u8, action, "cut")) self.filesReady(bytes[end + 1 ..]);
    }

    fn textReady(self: *History, bytes: []const u8) void {
        self.remember(.text, bytes);
    }

    fn filesReady(self: *History, bytes: []const u8) void {
        self.remember(.files, bytes);
    }

    fn imageReady(self: *History, bytes: []const u8) void {
        self.remember(.png, bytes);
    }

    fn remember(self: *History, kind: Kind, bytes: []const u8) void {
        const server = self.server orelse return;
        if (server.locker != null or server.polkit_dialog != null) return;
        if (!(self.store.remember(gpa, kind, bytes) catch false)) return;
        self.changed();
        if (kind == .png) self.nextPreview();
    }

    fn changed(self: *History) void {
        const server = self.server orelse return;
        if (server.input.open_start_menu) |menu| {
            if (menu.mode == .clipboard) @import("start_menu/menu_clipboard.zig").refresh(menu);
        }
    }

    pub fn togglePin(self: *History, id: usize) void {
        for (self.store.list.items) |*entry| if (entry.id == id) {
            entry.pinned = !entry.pinned;
            return;
        };
    }

    pub fn forget(self: *History, id: usize) void {
        for (self.entries(), 0..) |entry, i| if (entry.id == id) {
            self.store.remove(gpa, i);
            return;
        };
    }

    pub fn restore(self: *History, id: usize) bool {
        const server = self.server orelse return false;
        if (server.locker != null or server.polkit_dialog != null) return false;
        for (self.entries(), 0..) |entry, i| if (entry.id == id) {
            self.restoring = true;
            defer self.restoring = false;
            switch (entry.kind) {
                .text => clipboard.publishText(server, entry.bytes) catch return false,
                .png => clipboard.copyPng(server, entry.bytes) catch return false,
                // Never replay an old cut as a destructive move.
                .files => clipboard.publishFiles(server, entry.bytes, false, false) catch return false,
            }
            self.store.promote(i);
            return true;
        };
        return false;
    }

    fn nextPreview(self: *History) void {
        if (self.preview != null) return;
        for (self.store.list.items) |*entry| {
            if (entry.kind != .png or entry.tried_preview) continue;
            entry.tried_preview = true;
            self.preview = Preview.start(self, entry) catch continue;
            return;
        }
    }
};

/// At most one decode, with its own copy in case the item is removed in
/// flight. The worker touches no scene or history state. No polling.
const Preview = struct {
    const a = std.heap.c_allocator;
    history: *History,
    id: usize,
    data: []u8,
    fd: std.posix.fd_t,
    wake: *wl.EventSource,
    thread: std.Thread,
    pixels: ?[]u32 = null,

    fn start(history: *History, entry: *const Entry) !*Preview {
        const width = std.mem.readInt(u32, entry.bytes[16..20], .big);
        const height = std.mem.readInt(u32, entry.bytes[20..24], .big);
        if (@as(u64, width) * height > max_preview_pixels) return error.ImageTooLarge;
        const job = try a.create(Preview);
        errdefer a.destroy(job);
        const data = try a.dupe(u8, entry.bytes);
        errdefer a.free(data);
        const fd = @import("platform").wake.create() orelse return error.EventFdFailed;
        errdefer _ = std.c.close(fd);
        const wake = try history.server.?.wl_server.getEventLoop().addFd(*Preview, fd, .{ .readable = true }, ready, job);
        errdefer wake.remove();
        job.* = .{ .history = history, .id = entry.id, .data = data, .fd = fd, .wake = wake, .thread = undefined };
        job.thread = try std.Thread.spawn(.{}, run, .{job});
        return job;
    }

    fn run(job: *Preview) void {
        defer {
            const done: u64 = 1;
            _ = std.c.write(job.fd, std.mem.asBytes(&done), @sizeOf(u64));
        }
        // Any app may offer this PNG, so it never meets a decoder in here.
        const image = if (@import("builtin").os.tag == .linux)
            @import("images/full_client.zig").decodeBytes(a, job.history.server.?.io, job.data, max_preview_pixels) catch return
        else
            @import("wallpaper_codec.zig").decode(a, job.data) catch return;
        defer image.deinit(a);
        job.pixels = @import("wallpapers.zig").thumbnail(a, image.pixels, image.width, image.height, thumb_width, thumb_height) catch null;
    }

    fn ready(_: c_int, _: wl.EventMask, job: *Preview) c_int {
        const history = job.history;
        job.destroy();
        history.preview = null;
        history.changed();
        history.nextPreview();
        return 0;
    }

    fn destroy(job: *Preview) void {
        job.thread.join();
        job.wake.remove();
        _ = std.c.close(job.fd);
        a.free(job.data);
        if (job.pixels) |pixels| {
            for (job.history.store.list.items) |*entry| {
                if (entry.id != job.id) continue;
                entry.thumbnail = pixels;
                break;
            } else a.free(pixels);
        }
        a.destroy(job);
    }
};

test "recent copies deduplicate, preserve pins and evict only unpinned items" {
    const a = std.testing.allocator;
    var store: Store = .{};
    defer store.deinit(a);
    try std.testing.expect(try store.remember(a, .text, "keep"));
    store.list.items[0].pinned = true;
    const pin_id = store.list.items[0].id;
    for (0..max_entries) |i| {
        var buf: [8]u8 = undefined;
        try std.testing.expect(try store.remember(a, .text, try std.fmt.bufPrint(&buf, "{d}", .{i})));
    }
    try std.testing.expectEqual(max_entries, store.list.items.len);
    try std.testing.expectEqual(pin_id, store.list.items[max_entries - 1].id);
    try std.testing.expect(try store.remember(a, .text, "keep"));
    try std.testing.expect(store.list.items[0].pinned);
    try std.testing.expectEqual(pin_id, store.list.items[0].id);
    try std.testing.expect(!try store.remember(a, .text, "binary\x00"));
    try std.testing.expect(!try store.remember(a, .png, "broken"));
}
