//! The desktop's text fields as an input method sees them: which one has the
//! keyboard, where its caret is, and applying composed text to it. Typing goes
//! through `App.key`, so committed text meets the same limits and saves.

const ui = @import("ui");
const App = @import("app.zig").App;
const editor_field = @import("../files/editor_field.zig");

pub const TextField = enum { name, application_search, note_title, note_body };

pub fn focusedTextField(self: *App) ?TextField {
    if (self.menu) return null;
    switch (self.edit) {
        .none => {
            if (self.notes.grab != null) return null;
            return switch (self.notes.focus orelse return null) {
                .title => .note_title,
                .body => .note_body,
            };
        },
        .rename, .file, .folder => return if (self.renameGeometry() != null) .name else null,
        .open_with => {
            if (self.open_with_pending or self.open_with_launch_pending) return null;
            const picker = if (self.applications) |*value| value else return null;
            return if (picker.hasSearchFocus(self.geometry.w, self.pickerHeight())) .application_search else null;
        },
        else => return null,
    }
}

/// Which item the field edits, so moving between two notes ends a composition.
pub fn textFieldItem(self: *App, field: TextField) u64 {
    return switch (field) {
        .note_title, .note_body => self.notes.front().id,
        .name, .application_search => 0,
    };
}

pub fn pickerHeight(self: *const App) i32 {
    return self.geometry.h - self.geometry.bottom;
}

pub fn insertComposed(self: *App, text: []const u8) void {
    self.ctrl = false;
    self.key(0, text);
}

/// Shows a composition in the focused field; true when that changed anything.
/// It stands in for the selection, and the field's text changes only when the
/// method commits. Composing ends a selection drag.
pub fn setPreedit(self: *App, text: []const u8, cursor: i32) bool {
    const field = self.focusedTextField();
    if (!self.preedit.set(if (field == null) "" else text, cursor)) return false;
    if (self.preedit.len > 0) switch (field.?) {
        .name => self.rename_editor.interrupt(),
        .application_search => self.applications.?.search_dragging = false,
        .note_title => {},
        .note_body => self.notes.front().card.reveal_cursor = true,
    };
    // The rest repaint with the overlay; a note keeps a raster of its own.
    if (self.notes.focus != null) self.notes.damageFront();
    self.invalidate();
    return true;
}

/// Where the candidate window belongs, in desktop coordinates.
pub fn textFieldCaret(self: *App) ?ui.text_area_paint.Rect {
    switch (self.focusedTextField() orelse return null) {
        .name => {
            const caret = self.rename_editor.caretRect(self.renameGeometry().?, &self.preedit);
            return .{ .x = caret.x, .y = caret.y, .w = caret.w, .h = caret.h };
        },
        .application_search => {
            // Beside the field, not the caret: the picker measures text only
            // while it paints.
            const area = editor_field.textArea(self.applications.?.searchRect(self.geometry.w, self.pickerHeight()), true, false);
            return .{ .x = area.x, .y = area.y, .w = 1, .h = area.h };
        },
        .note_title, .note_body => {
            const note = self.notes.front();
            var caret = note.card.caretRect(self.notes.focus.?, note.rect.w, note.rect.h, note.scale, &self.preedit);
            caret.x += @floatFromInt(note.rect.x);
            caret.y += @floatFromInt(note.rect.y);
            return caret;
        },
    }
}
