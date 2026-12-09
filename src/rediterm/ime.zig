//! Input-method composition (Fcitx5, IBus) in RediTerm, through the app
//! kit's text-input-v3 host: the selected tab composes at its cursor, the
//! preedit is drawn there until the input method commits, and the commit is
//! typed into that tab's PTY.
const std = @import("std");
const window = @import("app_kit").window;
const App = @import("app.zig").App;
const tc = @import("../files/terminal/model.zig").c;
const gpa = @import("memory").gpa;

/// The tab that takes typing, while its program runs and no menu or
/// dialog has the keyboard; the caret is its cursor cell.
pub fn composition(self: *App) ?window.Composition {
    if (!self.focused or self.closing or self.menu.isOpen() or self.find_open) return null;
    const tab = self.inputTab() orelse return null;
    const session = tab.session orelse return null;
    if (!tc.ft_running(session)) return null;
    var row: c_int = 0;
    var col: c_int = 0;
    var shape: c_int = 0;
    _ = tc.ft_cursor(session, &row, &col, &shape);
    const grid = self.selectionGrid();
    const x = grid.x + @as(f64, @floatFromInt(col)) * grid.cell_w;
    const y = grid.y + @as(f64, @floatFromInt(row)) * grid.cell_h;
    return .{
        .target = tab.id,
        .generation = self.composition_generation,
        .caret = .{
            .x = @intFromFloat(@floor(x)),
            .y = @intFromFloat(@floor(y)),
            .w = @intFromFloat(@ceil(grid.cell_w)),
            .h = @intFromFloat(@ceil(grid.cell_h)),
        },
        .purpose = .terminal,
    };
}

/// Composed text is typed, like keys. Text with line breaks or other
/// control characters (a clipboard or snippet add-on) arrives as a
/// bracketed paste instead, so a shell does not run it line by line and
/// no escape sequence reaches the program.
pub fn commitComposition(self: *App, text: []const u8) void {
    if (self.find_open) return;
    const tab = self.inputTab() orelse return;
    const session = tab.session orelse return;
    if (!tc.ft_running(session)) return;
    if (tab.selection != null) self.dirty = true;
    tab.selection = null;
    self.selection_drag.cancel();
    @import("busy.zig").input(self);
    const control = for (text) |byte| {
        if (byte < 0x20 or byte == 0x7f) break true;
    } else false;
    if (control) {
        _ = tc.ft_paste(session, text.ptr, text.len);
    } else tc.ft_key(session, 0, text.ptr, text.len, 0);
}

pub fn setPreedit(self: *App, preedit: window.Preedit) void {
    if (self.find_open) return;
    if (std.mem.eql(u8, preedit.text, self.preedit.items) and std.meta.eql(preedit.cursor, self.preedit_caret)) return;
    self.preedit.clearRetainingCapacity();
    self.preedit.appendSlice(gpa, preedit.text) catch self.preedit.clearRetainingCapacity();
    self.preedit_caret = if (self.preedit.items.len == preedit.text.len) preedit.cursor else null;
    self.preedit_changed = true;
    self.dirty = true;
    // Composing happens at the prompt: leave the history like a key does.
    if (self.preedit.items.len > 0) if (self.inputTab()) |tab| if (tab.session) |session| {
        const offset = tc.ft_offset(session);
        if (offset != 0) tc.ft_scroll(session, -offset);
    };
}
