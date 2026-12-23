//! Desktop note ownership, output placement and persistence. The last card is
//! frontmost, and the only card that can own an edit, menu or grab.
const std = @import("std");
const App = @import("app.zig").App;
const nowMs = @import("app.zig").nowMs;
const host = @import("host.zig");
const Rect = @import("grid.zig").Rect;
const card = @import("note_card.zig");
const store = @import("note_store.zig");
const input = @import("note_input.zig");
const i18n = @import("i18n");
const a = std.heap.c_allocator;

pub const Note = struct {
    id: u64,
    card: card.Card,
    /// Preferred output and local rect survive temporary output loss.
    output: []const u8,
    preferred: Rect,
    /// Current desktop coordinates, including temporary fit and live grabs.
    rect: Rect = .{ .x = 0, .y = 0 },
    scale: f32 = 1,
    dirty: bool = true,
    hover: card.Hit = .none,

    fn deinit(self: *Note) void {
        self.card.deinit();
        a.free(self.output);
    }

    pub fn record(self: *const Note) store.Record {
        return .{
            .id = self.id,
            .output = self.output,
            .x = self.preferred.x,
            .y = self.preferred.y,
            .w = self.preferred.w,
            .h = self.preferred.h,
            .title = self.card.title.text.items,
            .body = self.card.body.text.items,
            .pinned = self.card.pinned,
            .accent = self.card.accent,
            .opacity = self.card.opacity,
        };
    }

    fn restore(saved: store.Record) !Note {
        var note: Note = .{
            .id = saved.id,
            .output = try a.dupe(u8, saved.output),
            .preferred = .{ .x = saved.x, .y = saved.y, .w = saved.w, .h = saved.h },
            .card = card.Card.init(),
        };
        errdefer note.deinit();
        note.card.pinned = saved.pinned;
        note.card.accent = saved.accent;
        note.card.opacity = saved.opacity;
        try note.card.title.set(a, saved.title);
        try note.card.body.set(a, saved.body);
        return note;
    }

    pub fn place(self: *Note, rect: Rect, scale: f32) void {
        if (self.rect.w != rect.w or self.rect.h != rect.h or self.scale != scale) self.dirty = true;
        self.rect = rect;
        self.scale = scale;
    }

    pub fn remember(self: *Note, display: host.Screen) !void {
        if (!std.mem.eql(u8, self.output, display.name)) {
            const name = try a.dupe(u8, display.name);
            a.free(self.output);
            self.output = name;
        }
        self.preferred = self.rect;
        self.preferred.x -= display.x;
        self.preferred.y -= display.y;
    }

    pub fn fit(self: *Note, app: *App) void {
        const display = screen(app, .{ .name = self.output });
        var rect = self.preferred;
        rect.x +|= display.x;
        rect.y +|= display.y;
        self.place(fitted(rect, display.usable), display.scale);
    }
};

pub const Board = struct {
    items: std.ArrayList(Note) = .empty,
    ready: bool = false,
    failed: bool = false,
    focus: ?card.Field = null,
    grab: ?input.Grab = null,
    last_title: ?u64 = null,
    last_title_ms: i64 = 0,
    /// Pending scene updates are independent of icon canvas damage.
    pending: bool = false,
    reordered: bool = false,
    save_at: ?i64 = null,
    save_by: i64 = 0,
    needs_snapshot: bool = false,
    save_failed: bool = false,

    pub fn front(self: *Board) *Note {
        return &self.items.items[self.items.items.len - 1];
    }

    pub fn hit(self: *const Board, x: f64, y: f64) ?usize {
        var i = self.items.items.len;
        while (i > 0) {
            i -= 1;
            if (self.items.items[i].rect.contains(x, y)) return i;
        }
        return null;
    }

    pub fn invalidate(self: *Board) void {
        for (self.items.items) |*note| note.dirty = true;
        self.pending = true;
    }

    pub fn damageFront(self: *Board) void {
        self.front().dirty = true;
        self.pending = true;
    }

    pub fn changed(self: *Board, typing: bool) void {
        const now = nowMs();
        const typing_pause_ms = 400;
        const continuous_typing_ms = 2500;
        if (self.save_at == null) self.save_by = now + continuous_typing_ms;
        self.needs_snapshot = true;
        self.save_at = if (typing) @min(now + typing_pause_ms, self.save_by) else now;
    }

    pub fn restack(self: *Board) void {
        self.reordered = true;
        self.pending = true;
        self.changed(false);
    }
};

pub fn screen(app: *App, target: host.ScreenTarget) host.Screen {
    if (app.host.vtable.screen) |resolve| if (resolve(app.host.ctx, target)) |display| return display;
    const geo = app.geometry;
    return .{
        .name = "",
        .x = 0,
        .y = 0,
        .scale = app.picker_scale,
        .usable = .{ .x = 0, .y = geo.top, .w = geo.w, .h = @max(1, geo.h - geo.bottom - geo.top) },
    };
}

pub fn at(app: *App, x: f64, y: f64) host.Screen {
    return screen(app, .{ .point = .{ .x = x, .y = y } });
}

pub fn fitted(rect: Rect, area: Rect) Rect {
    const w = @min(area.w, @max(card.min_width, rect.w));
    const h = @min(area.h, @max(card.min_height, rect.h));
    return .{
        .x = std.math.clamp(rect.x, area.x, area.x + area.w - w),
        .y = std.math.clamp(rect.y, area.y, area.y + area.h - h),
        .w = w,
        .h = h,
    };
}

pub fn syncLayout(app: *App) void {
    const board = &app.notes;
    if (board.grab != null) input.cancelGrab(app);
    for (board.items.items) |*note| note.fit(app);
    board.pending = true;
}

pub fn load(app: *App) void {
    const board = &app.notes;
    const failed = app.worker.notes_save_failed.load(.acquire);
    if (board.save_failed != failed) {
        board.save_failed = failed;
        board.invalidate();
    }
    if (board.ready or board.failed) return;
    var result = app.worker.takeNotes() orelse return;
    defer result.deinit();
    if (!result.failed) restore(app, result.notes) catch {
        board.failed = true;
    };
    if (result.failed or board.failed) {
        board.failed = true;
        for (board.items.items) |*note| note.deinit();
        board.items.clearRetainingCapacity();
        app.notify("{s}", .{i18n.tr("Could not load sticky notes. The saved file was left untouched.")});
        return;
    }
    board.ready = true;
    board.reordered = true;
    syncLayout(app);
}

fn restore(app: *App, saved: []const store.Record) !void {
    const items = &app.notes.items;
    try items.ensureTotalCapacity(a, saved.len);
    for (saved) |record| items.appendAssumeCapacity(try Note.restore(record));
}

pub fn create(app: *App) void {
    const board = &app.notes;
    if (!board.ready) {
        app.notify("{s}", .{if (board.failed) i18n.tr("Could not load sticky notes. The saved file was left untouched.") else i18n.tr("Sticky notes are still loading.")});
        return;
    }
    if (board.items.items.len >= store.max_notes) {
        app.notify("{s}", .{i18n.tr("Too many sticky notes. Delete a note to make room.")});
        return;
    }
    const origin = app.menu_origin;
    const display = at(app, @floatFromInt(origin.x), @floatFromInt(origin.y));
    const rect = fitted(.{ .x = origin.x, .y = origin.y, .w = 360, .h = 180 }, display.usable);
    var id: u64 = 1;
    while (true) : (id += 1) {
        for (board.items.items) |note| {
            if (note.id == id) break;
        } else break;
    }
    const output = a.dupe(u8, display.name) catch return;
    board.items.append(a, .{
        .id = id,
        .card = card.Card.init(),
        .output = output,
        .preferred = .{ .x = rect.x - display.x, .y = rect.y - display.y, .w = rect.w, .h = rect.h },
        .rect = rect,
        .scale = display.scale,
    }) catch {
        a.free(output);
        return;
    };
    board.focus = .body;
    board.restack();
    app.host.keyboard(true);
}

pub fn removeFront(app: *App) void {
    const board = &app.notes;
    input.blur(app);
    var note = board.items.pop().?;
    note.deinit();
    board.restack();
    flush(app);
}

pub fn askDelete(app: *App) void {
    const note = app.notes.front();
    const title = note.card.title.text.items;
    const body = note.card.body.text.items;
    if (title.len == 0 and body.len == 0) return removeFront(app);
    input.blur(app);
    const name = if (title.len > 0) title else std.mem.sliceTo(body, '\n');
    const owned = a.dupe(u8, if (name.len == 0) i18n.tr("Sticky Note") else name) catch return;
    app.deletion.deinit();
    app.deletion = .{ .permanent = true, .sticky_note = true, .name = owned, .keyboard_focus = true };
    app.edit = .trash;
    app.invalidate();
}

pub fn flush(app: *App) void {
    const board = &app.notes;
    board.save_at = null;
    if (!board.needs_snapshot or !board.ready) return;
    var records: [store.max_notes]store.Record = undefined;
    for (board.items.items, 0..) |*note, i| records[i] = note.record();
    app.worker.saveNotes(records[0..board.items.items.len]) catch {
        app.notify("{s}", .{i18n.tr("Could not save sticky notes.")});
        return;
    };
    board.needs_snapshot = false;
}

pub fn deinit(app: *App) void {
    input.blur(app);
    flush(app);
    for (app.notes.items.items) |*note| note.deinit();
    app.notes.items.deinit(a);
}
