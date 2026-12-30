//! Only the trusted native Start/launcher host borrows scene window metadata.
//! Store owned strings independently of the rebuilt widget tree. No IPC,
//! previews, timers, or client pointers survive a snapshot.
const std = @import("std");
const native = @import("c_native");
const applications = @import("../start_menu/applications.zig");
const a = std.heap.c_allocator;

pub const Row = struct {
    id: u64,
    app_id: []const u8,
    title: []const u8,
    workspace: ?u8,
    focus_order: u64 = 0,
    active: bool,
    minimized: bool,
    tiling: bool = false,
    floats: bool = false,
    can_float: bool = false,
    can_split: bool = false,

    /// Classic's list: the last one used comes first, and a window that is
    /// minimized goes to the end.
    fn before(_: void, first: Row, second: Row) bool {
        if (first.minimized != second.minimized) return second.minimized;
        if (first.focus_order != second.focus_order) return (first.focus_order > second.focus_order) != first.minimized;
        return first.id > second.id;
    }

    pub fn matches(self: Row, entry: *const applications.AppEntry) bool {
        return applications.matchesWindowApp(self.app_id, entry.id, entry.startup_wm_class);
    }
};

pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator = .init(a),
    rows: []const Row = &.{},
    revision: ?u64 = null,
    reported: usize = 0,

    pub fn clear(self: *Snapshot) void {
        self.rows = &.{};
        self.revision = null;
        self.reported = 0;
        _ = self.arena.reset(.retain_capacity);
    }

    pub fn deinit(self: *Snapshot) void {
        self.arena.deinit();
    }

    /// Called from the shell event turn on open or an existing window
    /// revision change; never on an animation tick. Also check immediately
    /// before a normal app activation, so a newly mapped window wins.
    pub fn refresh(self: *Snapshot, server: *anyopaque) !bool {
        var revision: u64 = 0;
        const count = native.desktop_launcher_windows(server, null, 0, &revision);
        if (count == std.math.maxInt(usize)) return error.WindowSnapshotDenied;
        if (self.revision == revision and self.reported == count) return false;
        if (count > 2048) return error.TooManyWindows;
        var next: std.heap.ArenaAllocator = .init(a);
        errdefer next.deinit();
        const mem = next.allocator();
        const borrowed = try mem.alloc(native.struct_desktop_launcher_window, count);
        const queried_revision = revision;
        const filled = native.desktop_launcher_windows(server, borrowed.ptr, borrowed.len, &revision);
        if (filled == std.math.maxInt(usize)) return error.WindowSnapshotDenied;
        if (filled != count or revision != queried_revision) return error.WindowSnapshotChanged;
        const rows = try mem.alloc(Row, count);
        var valid: usize = 0;
        for (borrowed) |row| {
            if (row.id == 0 or row.app_id == null) continue;
            const app_id = std.mem.span(row.app_id);
            // Never truncate an identity into a different matching app.
            if (app_id.len == 0 or app_id.len > 1024 or !std.unicode.utf8ValidateSlice(app_id)) continue;
            const title = if (row.title != null) std.mem.span(row.title) else "";
            rows[valid] = .{
                .id = row.id,
                .app_id = try mem.dupe(u8, app_id),
                .title = try mem.dupe(u8, if (title.len <= 4096 and std.unicode.utf8ValidateSlice(title)) title else ""),
                .workspace = if (row.workspace > 0 and row.workspace <= 255) @as(u8, @intCast(row.workspace)) else null,
                .focus_order = row.focus_order,
                .active = row.active,
                .minimized = row.minimized,
                .tiling = row.tiling,
                .floats = row.floats,
                .can_float = row.can_float,
                .can_split = row.can_split,
            };
            valid += 1;
        }
        std.mem.sort(Row, rows[0..valid], {}, Row.before);
        self.arena.deinit();
        self.arena = next;
        self.rows = rows[0..valid];
        self.revision = revision;
        self.reported = count;
        return true;
    }

    pub fn countFor(self: *const Snapshot, entry: *const applications.AppEntry) usize {
        var count: usize = 0;
        for (self.rows) |row| if (row.matches(entry)) {
            count += 1;
        };
        return count;
    }
};

pub const Drill = @import("../start_menu/drill_model.zig").Drill;

pub const Pick = struct { id: u64, app_id: []const u8, band_mask: u32 = 0 };
