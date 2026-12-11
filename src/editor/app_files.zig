//! Messages and failures, opening and loading, syncing background operations, saving and closing tabs.

const std = @import("std");
const i18n = @import("i18n");
const tr = i18n.tr;
const op = @import("operation.zig");
const a = std.heap.c_allocator;
const app_mod = @import("app.zig");
const App = app_mod.App;
const Action = app_mod.Action;
const Tab = app_mod.Tab;

pub fn message(self: *App, value: []const u8) void {
    self.notice_len = @min(value.len, self.notice.len);
    @memcpy(self.notice[0..self.notice_len], value[0..self.notice_len]);
    self.dirty = true;
}

pub fn failure(self: *App, err: anyerror) void {
    self.message(switch (err) {
        error.FileChanged => tr("File changed on disk. Use Save As to keep your edits in another file."),
        error.BinaryFile => tr("This file contains binary data and cannot be edited as text."),
        error.UnsupportedEncoding => tr("This file is not valid UTF-8 text."),
        error.FileTooLarge => tr("Text files are limited to 4 GiB."),
        error.OutOfMemory => tr("Not enough free memory to hold this file."),
        error.Busy => tr("Saving a large file. Editing resumes when it is written."),
        error.PermissionDenied => tr("Permission denied. Try Save As in a writable folder."),
        error.HardLinkedFile => tr("This file has multiple hard links. Use Save As to create a separate copy."),
        else => @errorName(err),
    });
}

pub fn open(self: *App, path: []const u8) void {
    if (self.close_tab == null) for (self.tabs.items, 0..) |tab, i| {
        if (tab.path != null and std.mem.eql(u8, tab.path.?, path)) {
            self.selected = i;
            self.changed();
            return;
        }
    };
    const owned = a.dupeSentinel(u8, path, 0) catch return;
    self.queue.append(a, owned) catch {
        a.free(owned);
        return;
    };
}

const compare_mod = @import("compare.zig");

/// A compare that waits for its file to load into a tab.
pub const PendingCompare = struct {
    path: [:0]u8,
    compare: *compare_mod.Compare,

    pub fn deinit(self: *PendingCompare) void {
        a.free(self.path);
        self.compare.deinit();
    }
};

/// Opens `path` side by side with the text of `other`, labelled `label`.
/// Files hands over the committed version as a private file named
/// `rediwm-files-compare-*`, which is removed once read; any other file (a
/// compare asked for by hand) is only read. The tab is the file's own, so an
/// open tab of it gains the compare.
pub fn openComparing(self: *App, path: []const u8, other: []const u8, label: []const u8) void {
    const old = readCompare(other) catch {
        self.message(tr("Could not read the version to compare with."));
        self.open(path);
        return;
    };
    defer a.free(old);
    const cmp = compare_mod.Compare.init(a, old, label) catch return self.open(path);
    if (self.close_tab == null) for (self.tabs.items, 0..) |tab, i| {
        if (tab.path != null and std.mem.eql(u8, tab.path.?, path)) {
            if (tab.compare) |previous| previous.deinit();
            tab.compare = cmp;
            self.selected = i;
            self.changed();
            return;
        }
    };
    const owned = a.dupeSentinel(u8, path, 0) catch return cmp.deinit();
    self.pending_compares.append(a, .{ .path = owned, .compare = cmp }) catch {
        a.free(owned);
        cmp.deinit();
    };
    self.open(path);
}

/// Most of the other version read: the editor's own limit for drafts.
const compare_limit = 8 * 1024 * 1024;

fn readCompare(file: []const u8) ![]u8 {
    const c = @import("c_gfx");
    const file_z = try a.dupeSentinel(u8, file, 0);
    defer a.free(file_z);
    const fd = c.open(file_z, c.O_RDONLY | c.O_CLOEXEC | c.O_NOFOLLOW);
    if (fd < 0) return error.OpenFailed;
    defer _ = c.close(fd);
    var stat: c.struct_stat = undefined;
    if (c.fstat(fd, &stat) != 0 or stat.st_mode & c.S_IFMT != c.S_IFREG or stat.st_size > compare_limit) return error.NotComparable;
    const text = try a.alloc(u8, @intCast(stat.st_size));
    errdefer a.free(text);
    var got: usize = 0;
    while (got < text.len) {
        const chunk = c.read(fd, text.ptr + got, text.len - got);
        if (chunk <= 0) return error.ReadFailed;
        got += @intCast(chunk);
    }
    if (std.mem.startsWith(u8, std.fs.path.basename(file), "rediwm-files-compare-") and stat.st_uid == c.getuid()) _ = c.unlink(file_z);
    return text;
}

/// Gives a loaded tab the compare that waited for it.
fn attachCompare(self: *App, tab: *Tab) void {
    const path = tab.path orelse return;
    for (self.pending_compares.items, 0..) |pending, i| {
        if (!std.mem.eql(u8, pending.path, path)) continue;
        if (tab.compare) |previous| previous.deinit();
        tab.compare = pending.compare;
        a.free(pending.path);
        _ = self.pending_compares.orderedRemove(i);
        return;
    }
}

pub fn sync(self: *App) void {
    if (self.operation) |job| {
        if (!job.done.load(.acquire)) return;
        self.operation = null;
        defer job.deinit();
        self.dirty = true;
        if (job.kind == .save) if (self.findTab(job.tab_id)) |i| {
            self.tabs.items[i].doc.locked = false;
        };
        if (job.err) |err| {
            self.close_all = false;
            self.failure(err);
            return;
        }
        if (job.cancelled) {
            self.close_all = false;
            return;
        }
        switch (job.kind) {
            .load => {
                for (self.tabs.items, 0..) |tab, i| if (tab.path != null and std.mem.eql(u8, tab.path.?, job.path)) {
                    self.selected = i;
                    attachCompare(self, tab);
                    self.changed();
                    return;
                };
                if (self.current().path != null or self.current().doc.text.items.len > 0 or self.current().doc.modified()) self.newTab() catch return;
                const tab = self.current();
                const path = a.dupeSentinel(u8, job.path, 0) catch return;
                @import("app_paste.zig").invalidate(self);
                tab.doc.deinit();
                tab.doc = job.document.?;
                job.document = null;
                tab.path = path;
                tab.stamp = job.stamp;
                tab.dy = 0;
                tab.scroll_x = 0;
                tab.measure = .{};
                self.notice_len = 0;
                attachCompare(self, tab);
                self.recordRecent(job.path);
                self.changed();
            },
            .save => if (self.findTab(job.tab_id)) |i| {
                const tabs = self.tabs.items[i];
                const path = a.dupeSentinel(u8, job.path, 0) catch return;
                if (tabs.path) |old| a.free(old);
                tabs.path = path;
                tabs.stamp = job.stamp;
                if (tabs.doc.revision == job.revision) tabs.doc.saved = tabs.doc.position;
                self.message(tr("Saved"));
                self.recordRecent(job.path);
                self.changed();
                if (self.close_tab == tabs.id and !tabs.doc.modified()) self.finishClose();
            },
            .open_dialog => self.open(job.path),
            .save_dialog => if (self.findTab(job.tab_id)) |i| {
                for (self.tabs.items) |other| if (other.id != job.tab_id and other.path != null and std.mem.eql(u8, other.path.?, job.path)) {
                    self.message(tr("That file is open in another tab. Choose a different name."));
                    return;
                };
                self.startSave(self.tabs.items[i], job.path, job.stamp);
            },
        }
    }
    if (self.operation == null and self.queue.items.len > 0 and self.close_tab == null) {
        const path = self.queue.orderedRemove(0);
        defer a.free(path);
        self.operation = op.Operation.start(.load, self.io, 0, path, "", null) catch |err| {
            self.failure(err);
            return;
        };
        self.message(tr("Opening…"));
    }
}

pub fn choose(self: *App, saving: bool) void {
    if (self.operation != null) return;
    const tab = self.current();
    self.operation = op.Operation.start(if (saving) .save_dialog else .open_dialog, self.io, tab.id, tab.path orelse "", "", null) catch |err| {
        self.failure(err);
        return;
    };
}

pub fn startSave(self: *App, tab: *Tab, path: []const u8, stamp: ?op.Stamp) void {
    // A small document is copied so typing can continue while it is
    // written. A large one is written where it is, which needs the text to
    // stay put until the save finishes (see `Document.locked`).
    const borrow = tab.doc.text.items.len > op.copy_limit;
    self.operation = op.Operation.startSave(self.io, tab.id, path, tab.doc.bom, tab.doc.text.items, borrow, stamp) catch |err| {
        self.failure(err);
        return;
    };
    self.operation.?.revision = tab.doc.revision;
    tab.doc.locked = borrow;
    self.message(tr("Saving…"));
}

pub fn save(self: *App, save_as: bool) void {
    if (self.operation != null) return;
    const tab = self.current();
    if (save_as or tab.path == null) self.choose(true) else self.startSave(tab, tab.path.?, tab.stamp);
}

pub fn requestClose(self: *App) void {
    if (self.operation != null) {
        self.message(tr("Finish the file dialog or operation before closing."));
        return;
    }
    self.close_all = true;
    self.closeSelected();
}

pub fn closeSelected(self: *App) void {
    if (self.operation != null) return;
    self.close_tab = self.current().id;
    self.close_choice = 2;
    if (!self.current().doc.modified()) self.finishClose() else self.dirty = true;
}

pub fn finishClose(self: *App) void {
    const id = self.close_tab orelse return;
    self.close_tab = null;
    const idx = self.findTab(id) orelse return;
    self.tabs.orderedRemove(idx).deinit();
    if (self.tabs.items.len == 0) {
        self.closed = true;
        return;
    }
    self.selected = @min(idx, self.tabs.items.len - 1);
    self.changed();
    if (self.close_all) self.closeSelected();
}

pub fn act(self: *App, action: Action) void {
    switch (action) {
        .new => self.newTab() catch |err| self.failure(err),
        .new_window => self.new_window = true,
        .open => self.choose(false),
        .open_recent => {}, // the menu opens its submenu; nothing to run
        .save => self.save(false),
        .save_as => self.save(true),
        .find => {
            if (self.find_open) self.find_open = false else self.openSearch(false);
        },
        .replace => self.openSearch(true),
        .wrap => {
            self.wrap = !self.wrap;
            self.current().scroll_x = 0;
            self.port().clamp();
        },
        .line_numbers => {
            self.line_numbers = !self.line_numbers;
            self.savePreferences();
            self.port().clamp();
        },
        .always_on_top => if (self.window_on_top) |on_top| {
            self.window_on_top_request = !on_top;
        },
    }
    self.dirty = true;
}
