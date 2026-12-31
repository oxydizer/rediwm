//! Window events of Clint's `event_stream`. After the event loop turn in which
//! windows changed, each stream compares the windows with the ones it last
//! told and sends the difference. Between turns it keeps only digests, IDs and
//! positions, never pointers to a client's title or app ID.
//!
//! Nothing is sent while the session is locked. After unlocking, a stream gets
//! the difference to what it knew before, so it never misses a closed window.
const std = @import("std");
const Server = @import("native_server.zig");
const p = @import("protocol.zig");
const A = std.mem.Allocator;

pub const Kind = enum { window_opened, window_changed, window_closed, window_moved, window_focused, window_urgency_changed };
pub const Filter = std.EnumSet(Kind);
pub const max_windows = 512;
const Row = struct { id: u64, digest: u64, x: i32, y: i32, urgent: bool };

fn hashValue(hasher: *std.hash.Wyhash, value: anytype) void {
    switch (@typeInfo(@TypeOf(value))) {
        .optional => if (value) |inner| {
            hasher.update(&.{1});
            hashValue(hasher, inner);
        } else hasher.update(&.{0}),
        .@"struct" => |info| inline for (info.field_names) |name| hashValue(hasher, @field(value, name)),
        .pointer => {
            std.hash.autoHash(hasher, value.len);
            hasher.update(value);
        },
        else => std.hash.autoHash(hasher, value),
    }
}

fn row(win: p.WindowData) Row {
    var h = std.hash.Wyhash.init(0);
    // That alone has an event of its own, as in Classic.
    var other = win;
    other.is_urgent = false;
    hashValue(&h, other);
    return .{ .id = win.id, .digest = h.final(), .x = win.x, .y = win.y, .urgent = win.is_urgent };
}

fn find(rows: []const Row, id: u64) ?Row {
    for (rows) |r| if (r.id == id) return r;
    return null;
}

pub const Stream = struct {
    filter: Filter,
    window_id: ?u64,
    rows: std.ArrayList(Row) = .empty,
    focus: ?u64 = null,

    pub fn deinit(self: *Stream, a: A) void {
        self.rows.deinit(a);
    }

    pub fn wanted(self: *const Stream, kind: Kind, id: ?u64) bool {
        return self.filter.contains(kind) and (id == null or self.window_id == null or id == self.window_id);
    }

    pub fn seed(self: *Stream, a: A, wins: []const p.WindowData, focus: ?u64) !void {
        if (wins.len > max_windows) return error.EventSnapshotTooLarge;
        try self.rows.ensureTotalCapacity(a, wins.len);
        self.rows.clearRetainingCapacity();
        for (wins) |win| self.rows.appendAssumeCapacity(row(win));
        self.focus = focus;
    }

    /// Several changes within one turn become one event with the final state.
    /// On an error the output may end in a partial line: close the connection.
    pub fn publish(self: *Stream, a: A, wins: []const p.WindowData, focus: ?u64, seq: *u64, session: []const u8, writer: p.BufferWriter) !void {
        if (wins.len > max_windows) return error.EventSnapshotTooLarge;
        for (self.rows.items) |previous| {
            const remains = for (wins) |win| {
                if (win.id == previous.id) break true;
            } else false;
            if (!remains and self.wanted(.window_closed, previous.id)) {
                seq.* += 1;
                try p.stringifyEvent(.{ .window_closed = .{ .seq = seq.*, .session_id = session, .id = previous.id } }, writer);
            }
        }
        for (wins) |win| {
            const now = row(win);
            if (find(self.rows.items, win.id)) |old| {
                if (old.digest != now.digest and self.wanted(.window_changed, win.id)) {
                    seq.* += 1;
                    try p.stringifyEvent(.{ .window_changed = .{ .seq = seq.*, .session_id = session, .window = win } }, writer);
                }
                if ((old.x != now.x or old.y != now.y) and self.wanted(.window_moved, win.id)) {
                    seq.* += 1;
                    try p.stringifyEvent(.{ .window_moved = .{ .seq = seq.*, .session_id = session, .id = win.id, .x = now.x, .y = now.y } }, writer);
                }
                if (old.urgent != now.urgent and self.wanted(.window_urgency_changed, win.id)) {
                    seq.* += 1;
                    try p.stringifyEvent(.{ .window_urgency_changed = .{ .seq = seq.*, .id = win.id, .urgent = now.urgent } }, writer);
                }
            } else if (self.wanted(.window_opened, win.id)) {
                seq.* += 1;
                try p.stringifyEvent(.{ .window_opened = .{ .seq = seq.*, .session_id = session, .window = win } }, writer);
            }
        }
        if (focus != self.focus and self.wanted(.window_focused, focus)) {
            seq.* += 1;
            try p.stringifyEvent(.{ .window_focused = .{ .seq = seq.*, .session_id = session, .id = focus } }, writer);
        }
        try self.seed(a, wins, focus);
    }
};

/// Windows, or the lock, may have changed. Costs nothing without a stream.
pub fn queue(server: *Server) void {
    for (server.clients.items) |client| {
        if (client.stream != null) break;
    } else return;
    if (server.window_note != null) return;
    server.window_note = server.loop.addIdle(*Server, tell, server) catch null;
}

pub fn tell(server: *Server) void {
    server.window_note = null;
    const port = &server.port;
    if (port.locked(port.context)) return;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const response: p.Response = port.query(port.context, arena.allocator(), .windows) catch .{ .err = "Unavailable" };
    const wins: ?[]const p.WindowData = if (response == .ok and response.ok == .windows) response.ok.windows else null;
    const focus = if (wins) |rows| for (rows) |win| {
        if (win.is_focused) break win.id;
    } else null else null;
    var i = server.clients.items.len;
    while (i > 0) {
        i -= 1;
        const client = server.clients.items[i];
        const stream = if (client.stream) |*active| active else continue;
        if (client.closing) continue;
        client.sendWindows(stream, wins orelse {
            client.destroy();
            continue;
        }, focus) catch client.destroy();
    }
}

test "native read IPC window projection owns no title pointers, filters and deduplicates" {
    const t = std.testing;
    var stream: Stream = .{ .filter = Filter.full, .window_id = 2 };
    defer stream.deinit(t.allocator);
    var win: p.WindowData = .{ .id = 2, .is_focused = true, .is_minimized = false, .is_maximized = false, .x = 1, .y = 2, .width = 100, .height = 100, .title = "old" };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(t.allocator);
    var seq: u64 = 5;
    const writer: p.BufferWriter = .{ .list = &out, .allocator = t.allocator };
    try stream.seed(t.allocator, &.{win}, 2);
    try stream.publish(t.allocator, &.{win}, 2, &seq, "session", writer);
    try t.expectEqual(@as(usize, 0), out.items.len);
    win.is_urgent = true;
    try stream.publish(t.allocator, &.{win}, 2, &seq, "session", writer);
    try t.expectEqualStrings("{\"WindowUrgencyChanged\":{\"seq\":6,\"id\":2,\"urgent\":true}}\n", out.items);
    out.clearRetainingCapacity();
    seq = 5;
    win.x = 20;
    win.title = "new";
    var other = win;
    other.id = 3;
    try stream.publish(t.allocator, &.{ win, other }, 3, &seq, "session", writer);
    try t.expect(std.mem.indexOf(u8, out.items, "WindowChanged") != null);
    try t.expect(std.mem.indexOf(u8, out.items, "WindowMoved") != null);
    try t.expect(std.mem.indexOf(u8, out.items, "WindowOpened") == null);
    try t.expect(std.mem.indexOf(u8, out.items, "WindowFocused") == null);
    out.clearRetainingCapacity();
    try stream.publish(t.allocator, &.{other}, null, &seq, "session", writer);
    try t.expect(std.mem.indexOf(u8, out.items, "WindowClosed") != null);
    try t.expect(std.mem.indexOf(u8, out.items, "WindowFocused") != null);
}
