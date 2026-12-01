//! Process-wide search scope shared by every Files window.
//! Persistence belongs to preferences.zig; this store only coordinates the
//! live value and generation observed by windows.

pub const Scope = enum(u8) {
    current_folder = 0,
    recursive = 1,
};

pub const Store = struct {
    scope: Scope = .current_folder,
    generation: u64 = 0,

    pub fn get(self: *const Store) Scope {
        return self.scope;
    }

    /// Updates the process-wide value. The caller is always on the UI thread.
    pub fn set(self: *Store, scope: Scope) void {
        if (self.scope == scope) return;
        self.scope = scope;
        self.generation +%= 1;
    }
};

test "search scope defaults and changes" {
    var store: Store = .{};
    try @import("std").testing.expectEqual(Scope.current_folder, store.get());
    try @import("std").testing.expectEqual(@as(u64, 0), store.generation);

    store.set(.recursive);
    try @import("std").testing.expectEqual(Scope.recursive, store.get());
    try @import("std").testing.expectEqual(@as(u64, 1), store.generation);

    store.set(.recursive);
    try @import("std").testing.expectEqual(@as(u64, 1), store.generation);
}
