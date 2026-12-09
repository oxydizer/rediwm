//! Keyboard link hints (Ctrl+Shift+O, as in foot): every link on screen gets
//! a label over its first cells; typing the label opens the link as
//! Ctrl+click does, typing it with Shift copies it instead. Escape, the
//! shortcut again, a click, another tab or a resize leaves.
const std = @import("std");
const ui = @import("ui");
const shell = ui.cairo;
const c = @import("c_gfx");
const gpa = @import("memory").gpa;
const App = @import("app.zig").App;
const model = @import("../files/terminal/model.zig");
const links = @import("../files/terminal/links.zig");
const tc = model.c;

/// Home row first. Labels are one letter, or two once there are more links
/// than letters, so no label is the start of another.
const alphabet = "asdfjklghqweruiopzxcvbnmty";
const max_hints = alphabet.len * alphabet.len;

const Hint = struct { line: i64, col: i32, start: usize, len: usize };

pub const State = struct {
    active: bool = false,
    tab: u32 = 0,
    cols: c_int = 0,
    hints: std.ArrayList(Hint) = .empty,
    /// The links' text, which the screen may overwrite while hints show.
    uris: std.ArrayList(u8) = .empty,
    typed: [2]u8 = undefined,
    typed_len: usize = 0,

    pub fn deinit(self: *State) void {
        self.hints.deinit(gpa);
        self.uris.deinit(gpa);
    }

    fn label(self: *const State, index: usize, out: *[2]u8) []const u8 {
        if (self.hints.items.len <= alphabet.len) {
            out[0] = alphabet[index];
            return out[0..1];
        }
        out[0] = alphabet[index / alphabet.len];
        out[1] = alphabet[index % alphabet.len];
        return out[0..2];
    }
};

/// Lists the links on screen, the newest (lowest) first so they get the
/// first labels, and shows the labels. Nothing happens without links.
pub fn open(self: *App) void {
    const tab = self.inputTab() orelse return;
    const session = tab.session orelse return;
    const state = &self.hints;
    state.hints.clearRetainingCapacity();
    state.uris.clearRetainingCapacity();
    collect(state, session) catch {};
    if (state.hints.items.len == 0) return;
    if (self.find_open) @import("find.zig").close(self);
    state.active = true;
    state.tab = tab.id;
    state.cols = tc.ft_cols(session);
    state.typed_len = 0;
    redraw(self);
}

fn collect(state: *State, session: *tc.FT) !void {
    const top = tc.ft_line(session) - tc.ft_offset(session);
    const cols = tc.ft_cols(session);
    var buffer: [links.buffer_size]u8 = undefined;
    var row = tc.ft_rows(session);
    while (row > 0) {
        row -= 1;
        var col: i32 = 0;
        while (col < cols) : (col += 1) {
            if (state.hints.items.len == max_hints) return;
            const point: model.Point = .{ .line = top + row, .col = col };
            const uri = links.startingAt(session, point, &buffer) orelse continue;
            try state.hints.ensureUnusedCapacity(gpa, 1);
            const start = state.uris.items.len;
            try state.uris.appendSlice(gpa, uri);
            state.hints.appendAssumeCapacity(.{ .line = point.line, .col = col, .start = start, .len = uri.len });
        }
    }
}

pub fn close(self: *App) void {
    if (!self.hints.active) return;
    self.hints.active = false;
    redraw(self);
}

fn redraw(self: *App) void {
    self.damage = .whole;
    self.dirty = true;
}

/// Leaves when the labels no longer fit the screen: another tab or a resize.
pub fn check(self: *App) void {
    const state = &self.hints;
    if (!state.active) return;
    const tab = self.inputTab() orelse return close(self);
    const session = tab.session orelse return close(self);
    if (tab.id != state.tab or tc.ft_cols(session) != state.cols) close(self);
}

pub fn onKey(self: *App, sym: u32, text: []const u8) void {
    const state = &self.hints;
    if (sym == c.XKB_KEY_Escape or @import("input.zig").shortcutOf(self, sym) == .hints) return close(self);
    if (sym == c.XKB_KEY_BackSpace) {
        if (state.typed_len == 0) return close(self);
        state.typed_len -= 1;
        return redraw(self);
    }
    if (text.len != 1 or self.ctrl or self.alt) return;
    const letter = std.ascii.toLower(text[0]);
    if (std.mem.indexOfScalar(u8, alphabet, letter) == null) return;
    state.typed[state.typed_len] = letter;
    const typed = state.typed[0 .. state.typed_len + 1];
    var matched = false;
    for (0..state.hints.items.len) |i| {
        var buffer: [2]u8 = undefined;
        const name = state.label(i, &buffer);
        if (!std.mem.startsWith(u8, name, typed)) continue;
        matched = true;
        if (name.len != typed.len) continue;
        const hint = state.hints.items[i];
        const uri = state.uris.items[hint.start..][0..hint.len];
        if (self.shift) self.copyText(uri) else self.openLink(uri);
        return close(self);
    }
    // A letter no label continues with is ignored.
    if (!matched) return;
    state.typed_len += 1;
    redraw(self);
}

/// Labels over their links' first cells, accent badges like the selection's
/// colour family; typed letters fade.
pub fn paint(self: *App, cr: *c.cairo_t) void {
    const state = &self.hints;
    if (!state.active) return;
    const tab = self.current() orelse return;
    const session = tab.session orelse return;
    const grid = self.selectionGrid();
    const metrics = self.metrics;
    const top = tc.ft_line(session) - tc.ft_offset(session);
    const rows = tc.ft_rows(session);
    const palette = ui.theme.shellPalette();
    const typed = state.typed[0..state.typed_len];
    for (state.hints.items, 0..) |hint, i| {
        var buffer: [2]u8 = undefined;
        const name = state.label(i, &buffer);
        if (!std.mem.startsWith(u8, name, typed)) continue;
        const row = hint.line - top;
        if (row < 0 or row >= rows) continue;
        const x = grid.x + @as(f64, @floatFromInt(hint.col)) * metrics.cell_w;
        const y = grid.y + @as(f64, @floatFromInt(row)) * metrics.cell_h;
        const right = @min(x + @as(f64, @floatFromInt(name.len)) * metrics.cell_w, grid.x + @as(f64, @floatFromInt(state.cols)) * metrics.cell_w);
        shell.setSource(cr, palette.accent);
        shell.pixelRect(cr, x, y, right, y + metrics.cell_h);
        c.cairo_fill(cr);
        var faded = palette.on_accent;
        faded[3] *= 0.5;
        for (name, 0..) |letter, k| {
            shell.setSource(cr, if (k < typed.len) faded else palette.on_accent);
            const pen = x + @as(f64, @floatFromInt(k)) * metrics.cell_w;
            if (pen >= right) break;
            shell.drawStyledText(cr, &.{letter}, pen, y + metrics.ascent, metrics.fontSize(), .mono_bold, false);
        }
    }
}
