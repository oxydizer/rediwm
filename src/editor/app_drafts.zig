//! Keeping unsaved tabs as drafts: which tabs, when they are written, and
//! bringing them back with the next editor. The files are `drafts.zig`'s.

const std = @import("std");
const c = @import("../files/c.zig").api;
const key_repeat = @import("ui").key_repeat;
const drafts = @import("drafts.zig");
const Document = @import("document.zig").Document;
const app_mod = @import("app.zig");
const App = app_mod.App;
const Tab = app_mod.Tab;
const a = std.heap.c_allocator;

/// Every open window's `App`, in the order they were opened. The drafts cover
/// all of them; the keeper itself lives in one (the first, normally) and moves
/// on when that window closes. Only the event loop's thread touches this.
var windows: std.ArrayList(*App) = .empty;

pub fn join(self: *App) void {
    windows.append(a, self) catch std.log.warn("rediwm-editor: this window's tabs will not be kept as drafts", .{});
}

fn forget(self: *App) void {
    for (windows.items, 0..) |w, i| if (w == self) {
        _ = windows.orderedRemove(i);
        break;
    };
    if (windows.items.len == 0) {
        windows.deinit(a);
        windows = .empty;
    }
}

/// A tab with work worth keeping: changed, and not an empty new document.
fn wants(tab: *const Tab) bool {
    return tab.doc.modified() and (tab.path != null or tab.doc.text.items.len > 0);
}
fn fits(tab: *const Tab, total: usize) bool {
    return tab.doc.text.items.len <= drafts.text_limit and total + tab.doc.text.items.len <= drafts.total_limit;
}
fn anyWanted() bool {
    for (windows.items) |w| for (w.tabs.items) |tab| if (wants(tab)) return true;
    return false;
}

/// Everything a write would change, in one number: the tabs, what they hold
/// and which one is selected. Cursor moves are not in it; they only ride along
/// with the next write.
fn signature(self: *App) u64 {
    var hash = std.hash.Wyhash.init(0);
    hash.update(std.mem.asBytes(&self.selected));
    for (windows.items) |w| {
        // A window boundary, so moving a tab between windows changes the number.
        hash.update(&.{1});
        for (w.tabs.items) |tab| {
            hash.update(std.mem.asBytes(&@intFromPtr(tab)));
            hash.update(std.mem.asBytes(&tab.doc.revision));
            hash.update(&.{ @intFromBool(tab.doc.modified()), 0 });
            if (tab.path) |path| hash.update(path);
            hash.update(&.{0});
        }
    }
    return hash.final();
}

/// Copies what a write needs, so the tabs can change meanwhile.
fn snapshot(self: *App, k: *drafts.Keeper) !drafts.Snapshot {
    var items: std.ArrayList(drafts.Item) = .empty;
    errdefer {
        for (items.items) |item| item.deinit();
        items.deinit(a);
    }
    var total: usize = 0;
    var selected: usize = 0;
    for (windows.items) |w| for (w.tabs.items, 0..) |tab, i| {
        if (!wants(tab) or !fits(tab, total)) continue;
        total += tab.doc.text.items.len;
        const path = if (tab.path) |path_value| try a.dupe(u8, path_value) else null;
        errdefer if (path) |value| a.free(value);
        const text = if (tab.draft_rev == tab.doc.revision) null else try a.dupe(u8, tab.doc.text.items);
        errdefer if (text) |x| a.free(x);
        try items.append(a, .{
            .entry = .{ .name = tab.draft_name orelse k.next, .path = path, .stamp = tab.stamp, .cursor = tab.doc.cursor, .anchor = tab.doc.anchor, .top = tab.doc.top, .bom = tab.doc.bom },
            .tab_id = @intFromPtr(tab),
            .revision = tab.doc.revision,
            .text = text,
        });
        if (tab.draft_name == null) {
            tab.draft_name = k.next;
            k.next += 1;
        }
        if (w == self and i == self.selected) selected = items.items.len - 1;
    };
    return .{ .selected = selected, .next = k.next, .items = try items.toOwnedSlice(a) };
}

/// A written snapshot is what the disk holds now. Tabs that left it lost their files.
fn commit(k: *drafts.Keeper, snap: drafts.Snapshot, sig: u64) void {
    for (windows.items) |w| for (w.tabs.items) |tab| {
        const item = for (snap.items) |item| {
            if (item.tab_id == @intFromPtr(tab)) break item;
        } else null;
        if (item) |iterator| {
            if (iterator.text != null) tab.draft_rev = iterator.revision;
        } else {
            tab.draft_name = null;
            tab.draft_rev = null;
        }
    };
    k.written = sig;
    k.on_disk = snap.items.len > 0;
}

/// A failed write is tried again after the usual quiet time, not in a loop.
fn backoff(k: *drafts.Keeper, now: i64) void {
    k.last = now;
    k.since = now;
}

fn finish(k: *drafts.Keeper, job: *drafts.Job, now: i64) void {
    k.job = null;
    defer job.deinit();
    if (job.err) |err| {
        std.log.warn("rediwm-editor: cannot write drafts: {}", .{err});
        backoff(k, now);
        return;
    }
    commit(k, job.snapshot, job.signature);
}

fn startFlush(self: *App, k: *drafts.Keeper, now: i64) void {
    const snap = snapshot(self, k) catch return backoff(k, now);
    if (snap.items.len == 0 and !k.on_disk) {
        // Only tabs too large to keep: there is nothing to write or clear.
        snap.deinit();
        k.written = k.seen;
        k.since = null;
        return;
    }
    k.job = drafts.Job.start(&k.store, snap, k.seen, k.wake) catch {
        snap.deinit();
        return backoff(k, now);
    };
}

/// Writes what the tabs hold now, here and now, after any write in flight.
/// Closing the editor on purpose asks about unsaved tabs first, so what is
/// written here is a session that ended some other way.
fn writeNow(self: *App, k: *drafts.Keeper) bool {
    if (k.job) |job| {
        job.wait();
        finish(k, job, key_repeat.nowMs());
    }
    const sig = signature(self);
    if (sig == k.written) return true;
    const snap = snapshot(self, k) catch return false;
    defer snap.deinit();
    if (snap.items.len > 0 or k.on_disk) k.store.write(snap) catch |err| {
        std.log.warn("rediwm-editor: cannot write drafts: {}", .{err});
        return false;
    };
    commit(k, snap, sig);
    k.seen = sig;
    k.since = null;
    return true;
}

/// Takes the drafts directory and brings back the last session's tabs. Without
/// a home, or while another editor owns the directory, there are no drafts and
/// closing asks about unsaved work as it always did.
pub fn openDrafts(self: *App, env: std.process.Environ) void {
    start(self, env) catch |err| std.log.warn("rediwm-editor: unsaved text will not be kept: {}", .{err});
}
fn start(self: *App, env: std.process.Environ) !void {
    var store = try drafts.Store.open(self.io, try drafts.directory(env));
    errdefer store.deinit();
    const wake = c.eventfd(0, c.EFD_CLOEXEC | c.EFD_NONBLOCK);
    if (wake < 0) return error.EventFailed;
    errdefer _ = c.close(wake);
    const k = try a.create(drafts.Keeper);
    errdefer a.destroy(k);
    var loaded = store.load();
    defer loaded.deinit();
    k.* = .{ .store = store, .wake = wake, .next = loaded.next, .on_disk = loaded.tabs.items.len > 0 };
    restore(self, &loaded);
    k.seen = signature(self);
    k.written = k.seen;
    self.keeper = k;
    drafts.catchSignals(wake);
}

fn clampToChar(text: []const u8, pos: usize) usize {
    var at = @min(pos, text.len);
    while (at > 0 and at < text.len and text[at] & 0xc0 == 0x80) at -= 1;
    return at;
}

fn restore(self: *App, loaded: *drafts.Loaded) void {
    const blank = self.tabs.items.len == 1 and self.tabs.items[0].path == null and
        self.tabs.items[0].doc.text.items.len == 0 and !self.tabs.items[0].doc.modified();
    var selected: usize = 0;
    var count: usize = 0;
    for (loaded.tabs.items, 0..) |*draft, i| {
        const tab = a.create(Tab) catch continue;
        tab.* = .{ .id = self.next_id, .doc = Document.adopt(draft.text, draft.bom) catch {
            a.destroy(tab);
            continue;
        } };
        draft.text = .empty;
        tab.path = draft.path;
        draft.path = null;
        tab.stamp = draft.stamp;
        const text = tab.doc.text.items;
        tab.doc.cursor = clampToChar(text, draft.cursor);
        tab.doc.anchor = clampToChar(text, draft.anchor);
        tab.doc.top = tab.doc.lineStart(clampToChar(text, draft.top));
        // The history did not survive, so there is no state to undo back to.
        tab.doc.saved = null;
        tab.draft_name = draft.name;
        tab.draft_rev = tab.doc.revision;
        self.tabs.append(a, tab) catch {
            tab.deinit();
            continue;
        };
        self.next_id += 1;
        if (i == loaded.selected) selected = self.tabs.items.len - 1;
        count += 1;
    }
    if (count == 0) return;
    if (blank) {
        self.tabs.orderedRemove(0).deinit();
        selected -|= 1;
    }
    self.selected = selected;
    self.changed();
}

/// Called after every event: notices changes, collects a finished write and
/// starts the next one once typing has paused.
pub fn stepDrafts(self: *App, now: i64) void {
    const k = self.keeper orelse return;
    if (k.job) |job| if (job.done.load(.acquire)) finish(k, job, now);
    const sig = signature(self);
    if (sig != k.seen) {
        k.seen = sig;
        k.last = now;
    }
    if (k.seen == k.written) {
        k.since = null;
    } else if (!k.on_disk and !anyWanted()) {
        // Nothing to keep and nothing to clear: no timer for a tab switch.
        k.written = k.seen;
        k.since = null;
    } else if (k.since == null) k.since = k.last;
    if (k.due(now)) |wait| if (wait == 0) startFlush(self, k, now);
}

/// Milliseconds until `stepDrafts` has something to do, for the poll timeout.
pub fn draftTimeout(self: *App, now: i64) ?i64 {
    const k = self.keeper orelse return null;
    return k.due(now);
}

pub fn draftWake(self: *App) c_int {
    return if (self.keeper) |k| k.wake else -1;
}

pub fn drainDrafts(self: *App) void {
    const k = self.keeper orelse return;
    var count: u64 = 0;
    _ = c.read(k.wake, &count, 8);
}

/// A signal that ends the session arrived.
pub fn signaled(self: *App) bool {
    return self.keeper != null and drafts.stopping.load(.acquire);
}

pub fn deinitDrafts(self: *App) void {
    defer forget(self);
    const k = self.keeper orelse return;
    self.keeper = null;
    // Another window is still open: it takes over the keeper, and the next
    // step notices that this window's tabs are gone.
    for (windows.items) |w| if (w != self) {
        w.keeper = k;
        return;
    };
    drafts.releaseSignals();
    _ = writeNow(self, k);
    k.store.deinit();
    _ = c.close(k.wake);
    a.destroy(k);
}
