//! The tabs an application publishes for its window, as it committed them
//! (rediwm_titlebar_tabs_v1), without the protocol objects. Classic's
//! `TitlebarTabs.zig` and Clint's `native_titlebar_tabs.zig` each hold one.
const std = @import("std");
const ui = @import("ui");
const title_tabs = ui.widgets.title_tabs;
const Published = @This();

/// Most tabs a strip holds; the toolkit strip draws at most this many.
pub const max_tabs = ui.tab_strip.max_tabs;
/// Longest title kept, in bytes.
pub const max_title = 256;
const flag_modified: u32 = 1;
const flag_attention: u32 = 2;
const flag_attention_success: u32 = 4;
const flag_attention_failure: u32 = 8;

const Item = struct {
    id: u32,
    /// What the strip shows: the title, behind a bullet when modified.
    title: []u8,
    attention: bool,
    attention_kind: title_tabs.Attention = .none,
    progress: ui.widgets.progress_ring.Progress = .{},

    fn tab(item: Item, id: u64, shown: bool) title_tabs.Tab {
        return .{ .id = id, .title = item.title, .active = shown, .attention = item.attention, .attention_kind = item.attention_kind, .progress = item.progress };
    }
};

pending: std.ArrayList(Item) = .empty,
pending_selected: ?u32 = null,
pending_leading: bool = false,
items: std.ArrayList(Item) = .empty,
selected: u32 = 0,
leading: bool = false,

pub fn deinit(self: *Published, gpa: std.mem.Allocator) void {
    free(&self.items, gpa);
    free(&self.pending, gpa);
    self.* = .{};
}

fn free(list: *std.ArrayList(Item), gpa: std.mem.Allocator) void {
    for (list.items) |item| gpa.free(item.title);
    list.deinit(gpa);
}

/// Whether a strip is shown (a committed list with at least one tab).
pub fn active(self: *const Published) bool {
    return self.items.items.len > 0;
}

/// Whether the committed strip has a tab with this id.
pub fn has(self: *const Published, id: u64) bool {
    for (self.items.items) |item| if (item.id == id) return true;
    return false;
}

/// The committed tabs into `storage` and `strip`; returns the index of the
/// selected tab (0 when none is).
pub fn fill(self: *const Published, storage: *[max_tabs]title_tabs.Tab, strip: *title_tabs.Strip) usize {
    var current: usize = 0;
    for (self.items.items, 0..) |item, i| {
        const is_selected = item.id == self.selected;
        storage[i] = item.tab(item.id, is_selected);
        if (is_selected) current = i;
    }
    strip.tabs = storage[0..self.items.items.len];
    strip.leading = self.leading;
    return current;
}

/// The committed tabs as one member's part of a tab group's strip, written
/// from `out[0]` on with ids packed with the member's `slot`. Only the shown
/// member's selected tab is active. Stops when `out` is full.
pub fn fillMember(self: *const Published, out: []title_tabs.Tab, slot: u32, shown: bool) struct { count: usize, selected: usize } {
    var selected: usize = 0;
    const count = @min(out.len, self.items.items.len);
    for (self.items.items[0..count], 0..) |item, i| {
        const is_selected = item.id == self.selected;
        out[i] = item.tab(title_tabs.memberTabId(slot, item.id), shown and is_selected);
        if (is_selected) selected = i;
    }
    return .{ .count = count, .selected = selected };
}

/// The tab next to the selected one, wrapping around; null without another.
pub fn neighbor(self: *const Published, forward: bool) ?u32 {
    const count = self.items.items.len;
    if (count < 2) return null;
    for (self.items.items, 0..) |item, i| {
        if (item.id != self.selected) continue;
        return self.items.items[if (forward) (i + 1) % count else (i + count - 1) % count].id;
    }
    return null;
}

pub const AddError = error{ InvalidId, TooManyTabs, DuplicateId, OutOfMemory };

pub fn add(self: *Published, gpa: std.mem.Allocator, id: u32, raw: []const u8, flags: u32) AddError!void {
    if (id == 0) return error.InvalidId;
    if (self.pending.items.len >= max_tabs) return error.TooManyTabs;
    for (self.pending.items) |item| if (item.id == id) return error.DuplicateId;
    const title = try displayTitle(gpa, raw, flags & flag_modified != 0);
    errdefer gpa.free(title);
    const attention_kind: title_tabs.Attention = if (flags & flag_attention_success != 0)
        .success
    else if (flags & flag_attention_failure != 0)
        .failure
    else if (flags & flag_attention != 0)
        .neutral
    else
        .none;
    try self.pending.append(gpa, .{ .id = id, .title = title, .attention = flags & flag_attention != 0, .attention_kind = attention_kind });
}

/// The text a tab shows: cut to `max_title` bytes on a character boundary,
/// replaced when not valid UTF-8, behind a bullet when modified. A bullet
/// leads so that a long title never pushes it out of the tab.
fn displayTitle(gpa: std.mem.Allocator, raw: []const u8, modified: bool) std.mem.Allocator.Error![]u8 {
    var end = @min(raw.len, max_title);
    while (end > 0 and end < raw.len and (raw[end] & 0xC0) == 0x80) end -= 1;
    var text = raw[0..end];
    if (!std.unicode.utf8ValidateSlice(text)) text = "?";
    return std.fmt.allocPrint(gpa, "{s}{s}", .{ if (modified) "\u{2022} " else "", text });
}

pub fn setProgress(self: *Published, id: u32, state: u32, percent: i32) void {
    const progress = ui.widgets.progress_ring.Progress.fromReport(state, percent) orelse return;
    for (self.pending.items) |*item| if (item.id == id) {
        item.progress = progress;
        return;
    };
}

pub const CommitError = error{ NoSelection, UnknownSelected };

/// Shows the pending list. Nothing changes when it is refused.
pub fn commit(self: *Published, gpa: std.mem.Allocator) CommitError!void {
    if (self.pending.items.len > 0) {
        const wanted = self.pending_selected orelse return error.NoSelection;
        for (self.pending.items) |item| {
            if (item.id == wanted) break;
        } else return error.UnknownSelected;
        self.selected = wanted;
    }
    free(&self.items, gpa);
    self.items = self.pending;
    self.pending = .empty;
    self.pending_selected = null;
    self.leading = self.pending_leading;
    self.pending_leading = false;
}

test "a published list shows only once it is committed whole, and refuses what a client may not send" {
    const t = std.testing;
    const gpa = t.allocator;
    var tabs: Published = .{};
    defer tabs.deinit(gpa);
    try tabs.add(gpa, 7, "one", 0);
    try tabs.add(gpa, 9, "two", flag_modified | flag_attention);
    try t.expectError(error.InvalidId, tabs.add(gpa, 0, "", 0));
    try t.expectError(error.DuplicateId, tabs.add(gpa, 7, "", 0));
    try t.expect(!tabs.active());
    try t.expectError(error.NoSelection, tabs.commit(gpa));
    tabs.pending_selected = 8;
    try t.expectError(error.UnknownSelected, tabs.commit(gpa));
    tabs.pending_selected = 9;
    tabs.pending_leading = true;
    try tabs.commit(gpa);
    try t.expect(tabs.active() and tabs.has(7) and !tabs.has(8) and tabs.neighbor(true) == 7 and tabs.neighbor(false) == 7);
    var storage: [max_tabs]title_tabs.Tab = undefined;
    var strip: title_tabs.Strip = .{};
    try t.expectEqual(1, tabs.fill(&storage, &strip));
    try t.expect(strip.leading and strip.tabs[1].active and !strip.tabs[0].active and strip.tabs[1].attention_kind == .neutral);
    try t.expectEqualStrings("\u{2022} two", strip.tabs[1].title);
    // As a hidden member of a group: the owner's slot in the id, none active.
    const part = tabs.fillMember(storage[0..1], 3, false);
    try t.expect(part.count == 1 and !storage[0].active and title_tabs.memberSlot(storage[0].id) == 3 and title_tabs.clientTabId(storage[0].id) == 7);
    // An empty commit takes the strip away.
    try tabs.commit(gpa);
    try t.expect(!tabs.active() and !tabs.leading and tabs.neighbor(true) == null);
    for (1..max_tabs + 1) |id| try tabs.add(gpa, @intCast(id), "", 0);
    try t.expectError(error.TooManyTabs, tabs.add(gpa, max_tabs + 1, "", 0));
}
