//! Sticky notes keep the desktop pointer grab. They never enter file DnD.
const std = @import("std");
const ui = @import("ui");
const c = @import("c_gfx");
const App = @import("app.zig").App;
const nowMs = @import("app.zig").nowMs;
const Rect = @import("grid.zig").Rect;
const notes = @import("notes.zig");
const card = @import("note_card.zig");
const host = @import("host.zig");
const Edge = @import("wayland").client.xdg.Toplevel.ResizeEdge;
const a = std.heap.c_allocator;
const left_button = 272;
const right_button = 273;

pub const Grab = struct {
    kind: enum { move, resize, select, pin, close },
    edge: Edge = .none,
    start: Rect,
    x: f64,
    y: f64,
};

fn edgeAt(note: *const notes.Note, x: f64, y: f64) ?Edge {
    if (note.card.pinned) return null;
    const rect = note.rect;
    return ui.client_cursor.edgeAt(x - @as(f64, @floatFromInt(rect.x)), y - @as(f64, @floatFromInt(rect.y)), @floatFromInt(rect.w), @floatFromInt(rect.h));
}

fn hit(note: *const notes.Note, x: f64, y: f64) card.Hit {
    const rect = note.rect;
    if (!rect.contains(x, y)) return .none;
    return card.hit(rect.w, rect.h, x - @as(f64, @floatFromInt(rect.x)), y - @as(f64, @floatFromInt(rect.y)));
}

pub fn cursor(app: *App) ?host.Cursor {
    if (app.edit != .none or app.menu) return null;
    if (app.notes.grab) |grab| return switch (grab.kind) {
        .resize => .resize,
        .move => .grabbing,
        .select => .text,
        .pin, .close => .normal,
    };
    if (!app.pointer_present or app.pressed != null or app.rubber) return null;
    const index = app.notes.hit(app.x, app.y) orelse return null;
    const note = &app.notes.items.items[index];
    if (edgeAt(note, app.x, app.y) != null) return .resize;
    const part = hit(note, app.x, app.y);
    return if (part == .body or (part == .title and app.notes.focus == .title and note == app.notes.front())) .text else .normal;
}

pub fn resizeCursor(app: *App) [*:0]const u8 {
    const edge = if (app.notes.grab) |grab| grab.edge else blk: {
        const index = app.notes.hit(app.x, app.y) orelse return "default";
        break :blk edgeAt(&app.notes.items.items[index], app.x, app.y) orelse return "default";
    };
    return ui.client_cursor.nameForEdge(edge);
}

pub fn cancelGrab(app: *App) void {
    const board = &app.notes;
    const grab = board.grab orelse return;
    board.grab = null;
    if (grab.kind == .move or grab.kind == .resize) board.front().fit(app);
    board.damageFront();
}

fn focus(app: *App, field: ?card.Field) void {
    const board = &app.notes;
    if (board.focus == field) return;
    if (board.focus != null) {
        if (app.host.vtable.cancelPaste) |cancel| cancel(app.host.ctx);
        notes.flush(app);
    }
    board.front().card.glide = .{};
    board.focus = field;
    board.damageFront();
}

pub fn blur(app: *App) void {
    cancelGrab(app);
    focus(app, null);
    app.notes.last_title = null;
}

/// `composed` is set for a press on the field that shows the composition.
fn point(app: *App, field: card.Field, drag: bool, composed: bool) void {
    const note = app.notes.front();
    const rect = note.rect;
    note.card.point(field, rect.w, rect.h, note.scale, app.x - @as(f64, @floatFromInt(rect.x)), app.y - @as(f64, @floatFromInt(rect.y)), drag, app.shift, if (composed) &app.preedit else null);
    app.notes.damageFront();
}

fn resize(start: Rect, edge: Edge, dx: i32, dy: i32, area: Rect) Rect {
    var x = start.x;
    var y = start.y;
    var right = x + start.w;
    var bottom = y + start.h;
    const min_w = @min(card.min_width, start.w);
    const min_h = @min(card.min_height, start.h);
    switch (edge) {
        .left, .top_left, .bottom_left => x = std.math.clamp(x + dx, area.x, right - min_w),
        .right, .top_right, .bottom_right => right = std.math.clamp(right + dx, x + min_w, area.x + area.w),
        else => {},
    }
    switch (edge) {
        .top, .top_left, .top_right => y = std.math.clamp(y + dy, area.y, bottom - min_h),
        .bottom, .bottom_left, .bottom_right => bottom = std.math.clamp(bottom + dy, y + min_h, area.y + area.h),
        else => {},
    }
    return .{ .x = x, .y = y, .w = right - x, .h = bottom - y };
}

fn displayForGrab(app: *App, grab: Grab) host.Screen {
    return if (grab.kind == .move) notes.at(app, app.x, app.y) else notes.at(app, grab.x, grab.y);
}

fn dragMotion(app: *App, grab: Grab) void {
    const board = &app.notes;
    switch (grab.kind) {
        .select => return point(app, board.focus orelse return, true, false),
        .close, .pin => return,
        .move, .resize => {},
    }
    const display = displayForGrab(app, grab);
    const slop = ui.text_selection.multi_click_slop;
    if (@abs(app.x - grab.x) > slop or @abs(app.y - grab.y) > slop) board.last_title = null;
    const dx: i32 = @intFromFloat(@round(app.x - grab.x));
    const dy: i32 = @intFromFloat(@round(app.y - grab.y));
    var rect = grab.start;
    if (grab.kind == .move) {
        rect.x += dx;
        rect.y += dy;
        rect = notes.fitted(rect, display.usable);
    } else rect = resize(rect, grab.edge, dx, dy, display.usable);
    board.front().place(rect, display.scale);
    board.pending = true;
}

pub fn clearHover(board: *notes.Board) void {
    for (board.items.items) |*note| if (note.hover != .none) {
        note.hover = .none;
        note.dirty = true;
        board.pending = true;
    };
}

pub fn motion(app: *App) bool {
    const board = &app.notes;
    if (board.grab) |grab| dragMotion(app, grab);
    const index = board.hit(app.x, app.y);
    const over = if (index) |i| hit(&board.items.items[i], app.x, app.y) else .none;
    for (board.items.items, 0..) |*note, i| {
        const part = if (index == i and (over == .close or over == .pin)) over else card.Hit.none;
        if (note.hover == part) continue;
        note.hover = part;
        note.dirty = true;
        board.pending = true;
    }
    return index != null or board.grab != null;
}

fn release(app: *App, grab: Grab) void {
    const board = &app.notes;
    const note = board.front();
    board.grab = null;
    switch (grab.kind) {
        .move, .resize => {
            if (std.meta.eql(note.rect, grab.start)) return;
            note.remember(displayForGrab(app, grab)) catch return note.fit(app);
            board.changed(false);
        },
        .select => {},
        .pin, .close => {
            board.damageFront();
            const part = hit(note, app.x, app.y);
            if (part == .close and grab.kind == .close) {
                clearHover(board);
                return notes.askDelete(app);
            }
            if (part == .pin and grab.kind == .pin) {
                note.card.pinned = !note.card.pinned;
                board.changed(false);
            }
        },
    }
}

pub fn button(app: *App, code: u32, pressed: bool) bool {
    const board = &app.notes;
    if (board.grab) |grab| {
        if (!pressed and code == left_button) release(app, grab);
        return true;
    }
    if (!pressed) return false;
    const index = board.hit(app.x, app.y) orelse {
        blur(app);
        return false;
    };
    if (code != left_button and code != right_button) return true;
    if (index != board.items.items.len - 1) {
        blur(app);
        const raised = board.items.orderedRemove(index);
        board.items.appendAssumeCapacity(raised);
        board.restack();
    }
    app.last_icon = null;
    const note = board.front();
    const part = hit(note, app.x, app.y);
    const edge = edgeAt(note, app.x, app.y);
    if (code == right_button or (part == .dot and edge == null)) {
        blur(app);
        clearHover(board);
        app.menu_icon = null;
        @import("app_actions.zig").openMenu(app, .note);
        return true;
    }
    var grab = Grab{ .kind = .move, .x = app.x, .y = app.y, .start = note.rect };
    const now = nowMs();
    const edit_title = (part == .title or part == .header) and
        ((board.last_title == note.id and now - board.last_title_ms <= ui.text_selection.multi_click_ms) or
            (part == .title and board.focus == .title));
    board.last_title = null;
    if (edge) |value| {
        focus(app, null);
        grab.kind = .resize;
        grab.edge = value;
    } else if (part == .body or edit_title) {
        const field: card.Field = if (edit_title) .title else .body;
        const composed = board.focus == field;
        focus(app, field);
        point(app, field, false, composed);
        _ = app.preedit.interrupt();
        grab.kind = .select;
    } else {
        focus(app, null);
        switch (part) {
            .pin => grab.kind = .pin,
            .close => grab.kind = .close,
            else => {
                board.last_title = note.id;
                board.last_title_ms = now;
                if (note.card.pinned) return true;
            },
        }
    }
    board.grab = grab;
    if (grab.kind == .pin or grab.kind == .close) board.damageFront();
    return true;
}

pub fn scroll(app: *App, delta: f64) bool {
    if (app.menu or app.edit != .none) return false;
    const index = app.notes.hit(app.x, app.y) orelse return false;
    const note = &app.notes.items.items[index];
    note.card.wheel(note.rect.w, note.rect.h, note.scale, delta);
    note.dirty = true;
    app.notes.pending = true;
    return true;
}

pub fn pasted(app: *App, text: []const u8) void {
    _ = tryPaste(app, text);
}

pub fn tryPaste(app: *App, text: []const u8) bool {
    const field = app.notes.focus orelse return false;
    if (app.notes.items.items.len == 0) return false;
    const note = app.notes.front();
    note.card.editor(field).paste(a, text) catch {
        app.notify("{s}", .{@import("i18n").tr("Clipboard text is invalid or too long")});
        return false;
    };
    app.notes.changed(true);
    app.notes.damageFront();
    return true;
}

pub fn key(app: *App, sym: u32, utf8: []const u8) bool {
    const board = &app.notes;
    if (board.grab != null) {
        if (sym == c.XKB_KEY_Escape) cancelGrab(app);
        return true;
    }
    const field = board.focus orelse return false;
    if (sym == c.XKB_KEY_Escape) {
        blur(app);
        app.host.keyboard(false);
        return true;
    }
    if (field == .title and (sym == c.XKB_KEY_Return or sym == c.XKB_KEY_KP_Enter)) {
        focus(app, .body);
        return true;
    }
    const note = board.front();
    const edit = note.card.editor(field);
    const revision = edit.text_revision;
    if (app.ctrl and (sym == c.XKB_KEY_v or sym == c.XKB_KEY_V)) {
        if (app.host.vtable.pasteText) |paste| paste(app.host.ctx);
    } else if (app.ctrl and (sym == c.XKB_KEY_c or sym == c.XKB_KEY_C or sym == c.XKB_KEY_x or sym == c.XKB_KEY_X)) {
        const range = edit.selection();
        if (range[0] != range[1]) {
            if (app.host.vtable.copyText) |copy| {
                if (copy(app.host.ctx, edit.text.items[range[0]..range[1]]) and (sym == c.XKB_KEY_x or sym == c.XKB_KEY_X))
                    edit.insert(a, "") catch {};
            }
        }
    } else note.card.key(field, note.rect.w, note.rect.h, note.scale, sym, utf8, app.ctrl, app.shift);
    if (edit.text_revision != revision) board.changed(true);
    board.damageFront();
    return true;
}
