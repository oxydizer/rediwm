//! Ownership of a pending clipboard insertion.
const App = @import("app.zig").App;

pub const Target = union(enum) {
    document: usize,
    query,
    replacement,
};

pub const Owner = struct {
    target: Target,
    activity: usize,
    revision: usize = 0,
    selection: [2]usize = .{ 0, 0 },

    pub fn matches(self: Owner, other: Owner) bool {
        if (self.activity != other.activity or self.revision != other.revision or !@import("std").meta.eql(self.selection, other.selection)) return false;
        return switch (self.target) {
            .document => |id| switch (other.target) {
                .document => |other_id| id == other_id,
                else => false,
            },
            .query => other.target == .query,
            .replacement => other.target == .replacement,
        };
    }
};

pub fn current(self: *App) ?Owner {
    if (self.close_tab != null or self.menu_open or self.tabs.items.len == 0) return null;
    const target: Target = if (self.find_open) switch (self.search_focus) {
        .query => .query,
        .replacement => if (self.replace_open) .replacement else return null,
        else => return null,
    } else .{ .document = self.current().id };
    if (self.searchEditor()) |edit| return .{ .target = target, .activity = self.caret_activity, .revision = edit.text_revision, .selection = edit.selection() };
    const doc = self.document();
    return .{ .target = target, .activity = self.caret_activity, .revision = doc.revision, .selection = doc.selection() };
}

pub fn request(self: *App) void {
    self.paste_owner = current(self);
    self.paste_requested = self.paste_owner != null;
}

pub fn invalidate(self: *App) void {
    self.paste_owner = null;
}

pub fn validate(self: *App) void {
    const owner = self.paste_owner orelse return;
    const now = current(self) orelse return invalidate(self);
    if (!owner.matches(now)) invalidate(self);
}

pub fn consume(self: *App) bool {
    const owner = self.paste_owner orelse return false;
    self.paste_owner = null;
    return owner.matches(current(self) orelse return false);
}

test "paste ownership distinguishes targets and editing activity" {
    const expect = @import("std").testing.expect;
    const owner: Owner = .{ .target = .{ .document = 7 }, .activity = 10 };
    try expect(owner.matches(owner));
    try expect(!owner.matches(.{ .target = .{ .document = 8 }, .activity = 10 }));
    try expect(!owner.matches(.{ .target = .{ .document = 7 }, .activity = 11 }));
    try expect(!owner.matches(.{ .target = .query, .activity = 10 }));
    const query: Owner = .{ .target = .query, .activity = 10 };
    try expect(!query.matches(.{ .target = .replacement, .activity = 10 }));
}
