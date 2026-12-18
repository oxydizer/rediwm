//! Files keyboard input: file view, location bar and text editing keys.

const std = @import("std");
const App = @import("app.zig").App;
const c = @import("c_gfx");
const recent = @import("recent.zig");
const shell_key_repeat = @import("ui").key_repeat;
const fold = @import("ui").fold;
const nowMs = @import("app_draw.zig").nowMs;
const open_with = @import("open_with.zig");
const properties = @import("properties.zig");
const Editor = @import("editor.zig").Editor;

/// Which held keys the client repeats: typing and caret keys in the
/// search box, the location bar and dialog fields; moving through menus
/// and the file list. Delete, Return, Space and every shortcut fire once:
/// a held Delete must not trash file after file.
pub fn keyRepeats(self: *const App, sym: u32, utf8: []const u8) bool {
    if (sym == c.XKB_KEY_F4 and !self.ctrl and !self.alt and !self.shift) return false;
    if (self.dialog == null and self.menu == null and self.focus == .terminal) return !(self.ctrl and self.shift and (sym == c.XKB_KEY_c or sym == c.XKB_KEY_C or sym == c.XKB_KEY_v or sym == c.XKB_KEY_V));
    if (self.ctrl or self.alt) return false;
    const vertical = sym == c.XKB_KEY_Up or sym == c.XKB_KEY_Down;
    if (vertical and @import("app_chooser_completion.zig").repeatVertical(self)) return true;
    const typing = shell_key_repeat.editingKey(switch (sym) {
        c.XKB_KEY_BackSpace, c.XKB_KEY_Delete, c.XKB_KEY_Left, c.XKB_KEY_Right => true,
        else => false,
    }, utf8);
    if (self.dialog) |dlg| return if (dlg.kind == .open_with)
        vertical or (dlg.applications.?.focus == .search and typing)
    else if (dlg.kind == .git_commit)
        typing or vertical or sym == c.XKB_KEY_Return
    else
        dlg.kind != .properties and dlg.kind != .trash_properties and dlg.kind != .trash_confirm and dlg.kind != .conflict and dlg.kind != .terminal_close and dlg.kind != .quit_jobs and dlg.kind != .git_switch and typing;
    if (@import("app_search_filter_ui.zig").popupOpen(self)) return @import("app_search_filter_ui.zig").activeEditor(@constCast(self)) != null and typing;
    if (self.menu != null) return vertical;
    if (self.focus == .playlist) return vertical;
    if (self.focus == .search or self.focus == .location_bar or self.focus == .filename) return typing;
    return vertical or sym == c.XKB_KEY_Left or sym == c.XKB_KEY_Right or
        sym == c.XKB_KEY_Page_Up or sym == c.XKB_KEY_Page_Down;
}

const type_select_timeout_ms: i64 = 1000;

fn sameFoldedText(first: []const u8, second: []const u8) bool {
    const options: fold.Options = .{ .turkish = @import("i18n").isTurkish() };
    return fold.startsWith(first, second, options) and fold.startsWith(second, first, options);
}

/// Select a matching visible name without opening it. The timestamp parameter
/// keeps timeout and cycling behavior deterministic in tests.
pub fn typeSelectAt(self: *App, utf8: []const u8, now_ms: i64) bool {
    if (utf8.len == 0 or self.focus != .file_view or self.ctrl or self.alt or
        self.items.items.len == 0)
    {
        return false;
    }

    const expired = self.type_select_len == 0 or
        now_ms - self.type_select_last_ms > type_select_timeout_ms;

    // Repeating the current single-character prefix cycles through matches.
    if (!expired and self.type_select_len == utf8.len and
        sameFoldedText(self.type_select_buffer[0..self.type_select_len], utf8))
    {
        self.type_select_last_ms = now_ms;
        const start = if (self.focused_index) |index|
            (index + 1) % self.items.items.len
        else
            0;
        const options: fold.Options = .{ .turkish = @import("i18n").isTurkish() };
        for (0..self.items.items.len) |offset| {
            const index = (start + offset) % self.items.items.len;
            if (fold.startsWith(self.items.items[index].text(), utf8, options)) {
                self.selectIndex(index);
                return true;
            }
        }
        return true;
    }

    if (expired or utf8.len > self.type_select_buffer.len - self.type_select_len) {
        self.type_select_len = 0;
    }
    if (utf8.len > self.type_select_buffer.len) return true;

    @memcpy(
        self.type_select_buffer[self.type_select_len..][0..utf8.len],
        utf8,
    );
    self.type_select_len += utf8.len;
    self.type_select_last_ms = now_ms;

    const prefix = self.type_select_buffer[0..self.type_select_len];
    const options: fold.Options = .{ .turkish = @import("i18n").isTurkish() };
    for (self.items.items, 0..) |item, index| {
        if (fold.startsWith(item.text(), prefix, options)) {
            self.selectIndex(index);
            break;
        }
    }
    return true;
}

pub fn handleKey(self: *App, sym: u32, utf8: []const u8) void {
    self.filename.interruptClicks();
    if (self.dialog) |*dlg| dlg.edit.interruptClicks();
    self.text_dragging = false;
    self.cancelWheel();
    if (sym == c.XKB_KEY_Escape and self.selection_band != null) {
        for (self.items.items) |*item| item.selected = item.selected_before_band;
        _ = @import("app_chooser_multiple.zig").rowsChanged(self);
        self.cancelDrag();
        return;
    }
    self.cancelDrag();
    self.edit_revision += 1;
    if (@import("app_search_filter_ui.zig").handleKey(self, sym, utf8)) return;
    if (self.dialog != null) {
        @import("app_chooser_completion.zig").dismiss(self);
        self.handleDialogKey(sym, utf8);
        return;
    }
    if (sym == c.XKB_KEY_F4 and !self.ctrl and !self.alt and !self.shift and self.chooser == null) {
        self.terminalToggle();
        return;
    }

    if (self.menu != null) {
        const count = self.validatedMenuCount();
        if (count == 0) return;
        switch (sym) {
            c.XKB_KEY_Escape => self.dismissMenu(),
            c.XKB_KEY_Down => self.menu_selected = (self.menu_selected + 1) % count,
            c.XKB_KEY_Up => self.menu_selected = (self.menu_selected + count - 1) % count,
            c.XKB_KEY_Return => self.runMenu(self.menu_selected),
            else => {},
        }
        self.invalidate();
        return;
    }
    // The queue's explicit focus: handled keys stop here; everything else
    // falls through to the window without touching the file view.
    if (self.focus == .playlist and @import("app_audio_playlist.zig").key(self, sym)) return;
    if (self.chooser != null and self.chooserKey(sym, utf8)) return;
    if (self.focus == .terminal) {
        self.terminalKey(sym, utf8);
        return;
    }
    if (self.ctrl and self.tabs_visible) {
        if (sym == c.XKB_KEY_t or sym == c.XKB_KEY_T) {
            self.newTab();
            return;
        }
        if (sym == c.XKB_KEY_w or sym == c.XKB_KEY_W) {
            self.closeTab(self.tab_selected);
            return;
        }
        if (sym == c.XKB_KEY_Tab or sym == c.XKB_KEY_ISO_Left_Tab) {
            self.stepTabs(sym == c.XKB_KEY_Tab and !self.shift);
            return;
        }
    }
    if (self.ctrl and (sym == c.XKB_KEY_f or sym == c.XKB_KEY_F)) {
        self.search_visible = true;
        self.focus = .search;
        @import("app_search_filter_ui.zig").focusName(self);
        self.search.select_all = true;
        self.invalidate();
        return;
    }
    if (self.ctrl and (sym == c.XKB_KEY_l or sym == c.XKB_KEY_L)) {
        @import("app_search_filter_ui.zig").clear(self);
        self.restored_search_scope = null;
        self.search_visible = false;
        self.search.text.clearRetainingCapacity();
        self.search.cursor = 0;
        self.rebuildView();
        self.focus = .location_bar;
        self.location.select_all = true;
        self.invalidate();
        return;
    }
    if (self.focus == .search) {
        self.handleSearchKey(sym, utf8);
        return;
    }
    if (sym == c.XKB_KEY_Menu or (self.shift and sym == c.XKB_KEY_F10)) {
        self.openMenu(if (self.hasSelection()) .file else .background, @floatFromInt(self.sidebarWidth() + 24), @floatFromInt(self.contentTop() + 24));
        return;
    }
    if (self.focus == .location_bar) {
        self.handleLocationKey(sym, utf8);
        return;
    }

    if (!self.ctrl and !self.alt and sym == c.XKB_KEY_space) {
        // Inside a torrent, Space ticks what is selected.
        if (@import("app_torrent_browse.zig").toggleSelected(self)) return;
        if (self.focused_index) |index| if (self.torrentForItem(index)) |transfer| {
            self.toggleTorrent(transfer);
            return;
        };
    }

    // Navigation shortcuts with Alt
    if (self.alt) {
        if (sym == c.XKB_KEY_Return) {
            self.openSelectedProperties();
            return;
        }
        if (sym == c.XKB_KEY_Left) {
            self.back();
            return;
        } else if (sym == c.XKB_KEY_Right) {
            self.forward();
            return;
        } else if (sym == c.XKB_KEY_Up) {
            self.up();
            return;
        }
    }

    // Ctrl shortcuts
    if (self.ctrl) {
        if (self.shift and !self.alt and self.focus == .file_view and (sym == c.XKB_KEY_i or sym == c.XKB_KEY_I)) {
            self.applyBulkSelection(.invert);
            return;
        } else if (self.shift and (sym == c.XKB_KEY_n or sym == c.XKB_KEY_N)) {
            self.openNewFolderDialog();
            return;
        } else if (sym == c.XKB_KEY_n or sym == c.XKB_KEY_N) {
            self.openNewFileDialog();
            return;
        } else if (sym == c.XKB_KEY_o or sym == c.XKB_KEY_O) {
            self.activateSelected();
            return;
        } else if (sym == c.XKB_KEY_c or sym == c.XKB_KEY_C) {
            self.copySelected();
            return;
        } else if (sym == c.XKB_KEY_x or sym == c.XKB_KEY_X) {
            self.cutSelected();
            return;
        } else if (sym == c.XKB_KEY_v or sym == c.XKB_KEY_V) {
            if (!self.isRecent()) self.paste_requested = true;
            return;
        } else if (sym == c.XKB_KEY_l or sym == c.XKB_KEY_L) {
            self.focus = .location_bar;
            self.location.select_all = true;
            self.invalidate();
            return;
        } else if (sym == c.XKB_KEY_h or sym == c.XKB_KEY_H) {
            self.toggleHidden();
            return;
        } else if (sym == c.XKB_KEY_a or sym == c.XKB_KEY_A) {
            self.applyBulkSelection(.all);
            return;
        }
    }

    if (sym == c.XKB_KEY_space and !self.ctrl and !self.alt and !self.shift) {
        self.previewSelected();
        return;
    }

    // General shortcuts
    if (sym == c.XKB_KEY_F5) {
        self.refresh();
        return;
    } else if (sym == c.XKB_KEY_F2) {
        self.openRenameDialog();
        return;
    } else if (sym == c.XKB_KEY_Delete) {
        self.openTrashConfirmDialogWithMode(self.shift);
        return;
    } else if (sym == c.XKB_KEY_Return) {
        self.activateSelected();
        return;
    } else if (sym == c.XKB_KEY_Escape) {
        if (self.search_visible) {
            self.runHeader(.search);
            return;
        }
        for (self.items.items) |*item| item.selected = false;
        self.selection_anchor = null;
        self.focused_index = null;
        self.invalidate();
        return;
    } else if (sym == c.XKB_KEY_Tab) {
        self.focus = if (self.search_visible) .search else .location_bar;
        self.location.select_all = true;
        self.invalidate();
        return;
    }

    // Arrow keys and scrolling in file view
    if (self.items.items.len == 0) return;
    if (self.focus == .playlist) return;
    if (typeSelectAt(self, utf8, nowMs())) return;

    if (sym == c.XKB_KEY_Down or sym == c.XKB_KEY_Right) {
        const step: usize = if (sym == c.XKB_KEY_Down) @intCast(self.columns()) else 1;
        const next_idx = if (self.focused_index) |idx| @min(self.items.items.len - 1, idx + step) else 0;
        self.selectIndex(next_idx);
    } else if (sym == c.XKB_KEY_Up or sym == c.XKB_KEY_Left) {
        const step: usize = if (sym == c.XKB_KEY_Up) @intCast(self.columns()) else 1;
        const prev_idx = if (self.focused_index) |idx| (if (idx > step) idx - step else 0) else 0;
        self.selectIndex(prev_idx);
    } else if (sym == c.XKB_KEY_Home) {
        self.selectIndex(0);
    } else if (sym == c.XKB_KEY_End) {
        const last_idx = self.items.items.len - 1;
        self.selectIndex(last_idx);
    } else if (sym == c.XKB_KEY_Page_Down) {
        const page_rows = @max(1, @divTrunc(self.contentBottom() - self.viewTop(), self.rowHeight())) * self.columns();
        const cur = self.focused_index orelse 0;
        const new_idx = @min(self.items.items.len - 1, cur + @as(usize, @intCast(@max(1, page_rows))));
        self.selectIndex(new_idx);
    } else if (sym == c.XKB_KEY_Page_Up) {
        const page_rows = @max(1, @divTrunc(self.contentBottom() - self.viewTop(), self.rowHeight())) * self.columns();
        const cur = self.focused_index orelse 0;
        const page_u = @as(usize, @intCast(@max(1, page_rows)));
        const new_idx = if (cur > page_u) cur - page_u else 0;
        self.selectIndex(new_idx);
    }
}

pub fn canBulkSelect(self: *App) bool {
    if (self.chooser) |chooser| if (!chooser.multiple) return false;
    if (self.recursive_search_active or @import("app_torrent_browse.zig").active(self)) return true;
    // A refresh keeps the old rows on screen, including rows from before a
    // change to Show Hidden. Wait for the current projection before selecting.
    if (self.snapshot) |snapshot| {
        if (snapshot.request_id < self.active_request_id) return false;
    }
    if (self.changedOnly() and self.git_result.?.request_id < self.active_request_id) return false;
    return true;
}

pub fn applyBulkSelection(self: *App, operation: enum { all, invert }) void {
    if (!self.canBulkSelect()) return;
    const torrent = @import("app_torrent_browse.zig").active(self);
    const git = self.repository() != null and self.git_result.?.request_id >= self.active_request_id;
    var changed = false;
    for (self.items.items) |*item| {
        // Torrent members and Git deletions are actionable in their own views.
        if (item.transfer_stub or (item.missing and !torrent and !(git and !item.transfer_ghost))) continue;
        const selected = operation == .all or !item.selected;
        changed = changed or item.selected != selected;
        item.selected = selected;
    }
    // Focus and the range anchor are row positions independent of selection.
    if (changed) {
        _ = @import("app_chooser_multiple.zig").rowsChanged(self);
        self.invalidate();
    }
}

pub fn selectIndex(self: *App, index: usize) void {
    if (self.shift and (self.chooser == null or self.chooser.?.multiple)) {
        const anchor = self.selection_anchor orelse self.focused_index orelse index;
        self.selection_anchor = anchor;
        for (self.items.items, 0..) |*item, i| {
            const in_range = i >= @min(anchor, index) and i <= @max(anchor, index);
            item.selected = in_range or (self.ctrl and item.selected);
        }
    } else if (!self.ctrl or (self.chooser != null and !self.chooser.?.multiple)) {
        for (self.items.items, 0..) |*item, i| item.selected = i == index;
        self.selection_anchor = index;
    }
    self.focused_index = index;
    if (@import("app_chooser_multiple.zig").enabled(self)) {
        if (!self.ctrl or self.shift) _ = @import("app_chooser_multiple.zig").rowsChanged(self);
    } else if (self.chooser != null and !self.items.items[index].is_dir) self.setChooserName(self.items.items[index].name);
    self.revealIndex(index);
}

pub fn handleLocationKey(self: *App, sym: u32, utf8: []const u8) void {
    if (sym == c.XKB_KEY_Escape) {
        self.location.text.clearRetainingCapacity();
        self.location.text.appendSlice(self.allocator, self.history.current) catch {};
        self.location.cursor = self.location.text.items.len;
        self.location.select_all = false;
        self.focus = .file_view;
        self.invalidate();
        return;
    } else if (sym == c.XKB_KEY_Return) {
        var raw = std.mem.trim(u8, self.location.text.items, " \t\r\n");
        if (raw.len == 0) raw = "/";

        // Expand ~ to home_dir
        var target_buf: [4096]u8 = undefined;
        var target: []const u8 = raw;
        if (std.mem.startsWith(u8, raw, "~")) {
            target = std.fmt.bufPrint(&target_buf, "{s}{s}", .{ self.home_dir, raw[1..] }) catch raw;
        }

        // Clean path
        const resolved = if (recent.isLocation(target)) target else std.fs.path.resolve(self.allocator, &.{target}) catch target;
        defer if (resolved.ptr != target.ptr) self.allocator.free(resolved);

        self.navigate(resolved);
        self.focus = .file_view;
        self.invalidate();
        return;
    } else if (sym == c.XKB_KEY_Tab) {
        self.focus = .file_view;
        self.invalidate();
        return;
    }
    self.editKey(&self.location, sym, utf8);
}

pub fn activeEditor(self: *App) ?*Editor {
    const filter_ui = @import("app_search_filter_ui.zig");
    if (self.dialog == null and self.menu == null) {
        if (filter_ui.popupOpen(self)) return filter_ui.activeEditor(self);
        if (filter_ui.hasControlFocus(self)) return null;
    }
    if (self.dialog) |*dlg| return switch (dlg.kind) {
        .new_folder, .new_folder_from_selection, .new_file, .new_branch, .rename, .bookmark_label, .torrent_source, .torrent_destination => &dlg.edit,
        .create_archive => if (dlg.archive_create.?.input_focus == .name) &dlg.edit else null,
        .open_with => if (dlg.applications.?.focus == .search and self.h >= open_with.minimumContentHeight()) &dlg.applications.?.search_edit else null,
        .git_commit => if (dlg.git_commit.?.busy) null else &dlg.git_commit.?.message,
        else => null,
    };
    return switch (self.focus) {
        .location_bar => &self.location,
        .search => &self.search,
        .filename => &self.filename,
        else => null,
    };
}

pub fn editKey(self: *App, edit: *Editor, sym: u32, utf8: []const u8) void {
    edit.interruptClicks();
    const revision = edit.text_revision;
    if (self.ctrl and (sym == c.XKB_KEY_c or sym == c.XKB_KEY_C or sym == c.XKB_KEY_x or sym == c.XKB_KEY_X)) {
        const sel = edit.selection();
        if (sel[0] != sel[1]) {
            self.clipboard_text.clearRetainingCapacity();
            self.clipboard_text.appendSlice(self.allocator, edit.text.items[sel[0]..sel[1]]) catch return;
            self.clearClipboard();
            self.clipboard_cut = false;
            self.clipboard_is_text = true;
            self.clipboard_revision += 1;
            if (sym == c.XKB_KEY_x or sym == c.XKB_KEY_X) edit.insert(self.allocator, "") catch {};
        }
    } else if (self.ctrl and (sym == c.XKB_KEY_v or sym == c.XKB_KEY_V)) {
        self.text_paste_requested = true;
    } else edit.key(self.allocator, sym, utf8, self.ctrl, self.shift, self.alt);
    if (self.dialog) |*dlg| if (dlg.applications) |*picker| picker.queryChanged(revision);
    self.invalidate();
}

pub fn pasteText(self: *App, bytes: []const u8) void {
    if (self.dialog == null and self.focus == .terminal and self.terminal.visible) {
        if (self.terminal.session) |session| {
            if (!@import("terminal/model.zig").c.ft_paste(session, bytes.ptr, bytes.len)) self.setStatusNotice("Terminal paste exceeds the available input queue", true);
            self.terminal.selection = null;
            self.terminal.selection_drag.cancel();
            self.terminalDamage();
        }
        return;
    }
    const edit = self.activeEditor() orelse return;
    const revision = edit.text_revision;
    edit.paste(self.allocator, bytes) catch {
        self.setStatusNotice(@import("i18n").tr("Clipboard text is invalid or too long"), true);
        return;
    };
    self.edit_revision += 1;
    if (edit == &self.filename) @import("app_chooser_completion.zig").noteCaret(self);
    if (self.dialog) |*dlg| if (dlg.applications) |*picker| picker.queryChanged(revision);
    if (edit == &self.search and self.focus == .search and self.dialog == null) self.rebuildView();
    self.invalidate();
}

pub fn hasSelection(self: *App) bool {
    for (self.items.items) |item| {
        if (item.selected) return true;
    }
    return false;
}

pub fn handleSearchKey(self: *App, sym: u32, utf8: []const u8) void {
    if (sym == c.XKB_KEY_Escape) {
        @import("app_search_filter_ui.zig").clear(self);
        self.restored_search_scope = null;
        self.search.text.clearRetainingCapacity();
        self.search.cursor = 0;
        self.search_visible = false;
        self.focus = .file_view;
    } else if (sym == c.XKB_KEY_Return or sym == c.XKB_KEY_Tab or sym == c.XKB_KEY_Down) {
        self.focus = .file_view;
        if (self.items.items.len > 0) {
            self.focused_index = 0;
            self.selection_anchor = 0;
            for (self.items.items, 0..) |*item, i| item.selected = i == 0;
            _ = @import("app_chooser_multiple.zig").rowsChanged(self);
            self.revealIndex(0);
        }
        self.invalidate();
        return;
    } else {
        self.editKey(&self.search, sym, utf8);
        self.scroll_y = 0;
    }
    self.rebuildView();
    self.invalidate();
}
