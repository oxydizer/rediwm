//! Pointer buttons in a Files window: `handleButton` routes a press or a
//! release to the dialog, the menu, the chrome or the file view.
const std = @import("std");
const App = @import("app.zig").App;
const Dialog = @import("app_model.zig").Dialog;
const scrollbar = @import("ui").widgets.scrollbar;
const header = @import("header.zig");
const nowMs = @import("app_draw.zig").nowMs;
const openFolderTab = @import("app_pointer.zig").openFolderTab;

pub fn handleButton(self: *App, button: u32, pressed: bool) void {
    if (self.chooser != null and @import("app_chooser_completion.zig").button(self, button, pressed)) return;
    if (!pressed and button == 0x110) self.text_dragging = false;
    // Preserve click runs only for another press in the same live field.
    if (pressed) {
        const same_filename = button == 0x110 and self.dialog == null and self.menu == null and
            self.chooser != null and self.chooser.?.mode != .folder and self.focus == .filename and
            self.chooserRect(0).contains(self.mouse_x, self.mouse_y);
        if (!same_filename) self.filename.interruptClicks();
        const same_header = button == 0x110 and self.dialog == null and self.menu == null and
            header.field(self.w, self.trashContext()).contains(self.mouse_x, self.mouse_y);
        if (!same_header or self.focus != .search) self.search.interruptClicks();
        if (!same_header or self.focus != .location_bar) self.location.interruptClicks();
        if (self.dialog) |*dlg| {
            const same_dialog_field = button == 0x110 and self.menu == null and
                self.activeEditor() == &dlg.edit and
                @import("app_paint.zig").editorRect(self).contains(self.mouse_x, self.mouse_y);
            if (!same_dialog_field) dlg.edit.interruptClicks();
            if (dlg.applications) |*picker| {
                const same_search_field = button == 0x110 and self.menu == null and
                    self.activeEditor() == &picker.search_edit and
                    picker.searchRect(self.w, self.h).contains(self.mouse_x, self.mouse_y);
                if (!same_search_field) picker.search_edit.interruptClicks();
            }
        }
        self.text_dragging = false;
    }
    if (@import("app_search_filter_ui.zig").button(self, button, pressed)) return;
    if (@import("app_audio_playlist.zig").button(self, button, pressed)) return;
    if (button == 0x110 and !pressed and @import("app_audio_bar.zig").release(self)) return;
    if (self.terminalButton(button, pressed)) return;
    if (button == 0x112 and pressed and self.tabs_visible and self.chooser == null and
        self.dialog == null and self.menu == null and !self.search_visible and self.focus != .location_bar)
    {
        const field = header.field(self.w, self.trashContext());
        const x = self.mouse_x;
        const y = self.mouse_y;
        if (field.contains(x, y) and y >= field.y + header.field_pad_y and y < field.y + field.h - header.field_pad_y) {
            if (self.breadcrumbs(null, x)) |hit| return @import("app_tabs.zig").openBreadcrumbTab(self, hit.path);
        }
    }
    if (pressed and self.dialog == null and self.menu == null and self.focus == .terminal) {
        self.focus = .file_view;
        self.terminalDamage();
    }
    // Mice report side buttons either as SIDE/EXTRA or BACK/FORWARD.
    if (button == 0x113 or button == 0x116 or button == 0x114 or button == 0x115) {
        if (!pressed or self.dialog != null) return;
        self.cancelWheel();
        self.cancelDrag();
        self.text_dragging = false;
        self.scroll_drag.end();
        self.sidebar_scroll_drag.end();
        self.dismissMenu();
        if (button == 0x113 or button == 0x116) self.back() else self.forward();
        return;
    }
    // Middle click on a folder (or a place in the sidebar) opens it in a new tab.
    if (button == 0x112) {
        if (pressed and self.tabs_visible) openFolderTab(self);
        return;
    }
    if (button != 0x110 and button != 0x111) return;

    if (pressed) self.transfer_hover_priority = null;
    self.cancelWheel();
    if (button == 0x110) {
        if (self.dialog) |*dlg| {
            const consumed = switch (dlg.kind) {
                .properties => dlg.properties.?.pointerButton(self.w, self.h, self.mouse_x, self.mouse_y, pressed),
                .trash_properties => dlg.trash_properties.?.pointerButton(self.w, self.h, self.mouse_x, self.mouse_y, pressed),
                .open_with => dlg.applications.?.pointerButton(self.w, self.h, self.mouse_x, self.mouse_y, pressed),
                .trash_confirm => dlg.deletion.pointerButton(self.w, self.h, self.mouse_x, self.mouse_y, pressed),
                .git_commit => dlg.git_commit.?.pointerButton(self.w, self.h, self.mouse_x, self.mouse_y, pressed),
                .create_archive => dlg.archive_create.?.pointerButton(self.w, self.h, self.mouse_x, self.mouse_y, pressed),
                .archive_password => @import("archive_password_dialog.zig").pointerButton(self, self.mouse_x, self.mouse_y, pressed),
                else => false,
            };
            if (consumed) return;
        }
    }
    if (!pressed) return releaseButton(self, button);

    self.cancelDrag();
    self.edit_revision += 1;
    const now = nowMs();
    const x = self.mouse_x;
    const y = self.mouse_y;
    if (button == 0x110) {
        if (self.overSidebarDivider(x, y)) {
            self.column_click = null;
            self.sidebar_resize = .{ .origin = x, .width = self.sidebarWidth() };
            self.sidebar_requested = self.sidebarWidth();
            self.syncSidebarWidth();
            self.last_click_index = null;
            self.damageSidebarDivider();
            return;
        }
        if (self.columnBoundary(x, y)) |column| {
            if (self.column_click) |previous| {
                if (previous.column == column and
                    now - previous.time <= 400 and
                    @abs(x - previous.x) <= 4)
                {
                    self.column_click = null;
                    self.column_resize = null;
                    self.last_click_index = null;
                    self.last_click_time = 0;
                    self.autoFitColumn(column);
                    return;
                }
            }

            self.column_click = .{
                .column = column,
                .x = x,
                .time = now,
            };
            self.column_resize = .{ .column = column, .x = x, .widths = self.listWidths() };
            self.last_click_index = null;
            return;
        }
        self.column_click = null;
    }
    if (self.chooser != null and self.dialog == null and self.menu == null) {
        if (self.chooserClick(x, y, button)) return;
        if (button == 0x111) return;
    }

    // Modal Dialog click handling
    if (self.dialog != null and button != 0x110) return;
    if (self.dialog) |dlg| return dialogClick(self, dlg, x, y);

    if (self.menu != null) {
        if (button == 0x110) {
            if (self.menuHit(x, y)) |row| {
                self.runMenu(row);
                return;
            }
        }
        self.dismissMenu();
        if (button == 0x110) return;
    }
    if (button == 0x110 and self.inlineTorrentClick(x, y)) return;
    if (button == 0x110 and @import("app_torrent_browse.zig").checkClick(self, x, y)) return;
    if (button == 0x110) {
        if (@import("app_layout.zig").statusMediaRect(self)) |area| {
            if (area.contains(x, y)) {
                @import("app_audio_playlist.zig").openFromStatus(self);
                return;
            }
        }
    }
    if (button == 0x110 and @import("app_audio_bar.zig").click(self, x, y)) return;
    if (button == 0x110 and self.audioButtonClick(x, y)) return;
    if (button == 0x111) return secondaryClick(self, x, y);
    if (chromeClick(self, button, x, y)) return;

    // File view area
    if (y >= @as(f64, @floatFromInt(self.contentTop())) and y < @as(f64, @floatFromInt(self.contentBottom())) and x < @as(f64, @floatFromInt(self.w - self.scrollbarGutter()))) {
        return contentPress(self, button, x, y, now);
    }

    // Click outside location bar unfocuses it
    if (self.focus == .location_bar) {
        self.focus = .file_view;
        self.invalidate();
    }
}

fn releaseButton(self: *App, button: u32) void {
    if (button == 0x110) {
        if (self.endBookmarkPress()) return;
        const open_index = self.open_on_release;
        if (self.collapse_on_release) |idx| {
            for (self.items.items, 0..) |*item, i| item.selected = i == idx;
            _ = @import("app_chooser_multiple.zig").rowsChanged(self);
            self.invalidate();
        }
        if (self.deselect_on_release) |idx| {
            if (idx < self.items.items.len) self.items.items[idx].selected = false;
            self.invalidate();
        }
        self.cancelDrag();
        if (open_index) |idx| {
            if (!self.ctrl and !self.shift and !self.alt and self.singleClickItemAt(self.mouse_x, self.mouse_y) == idx) {
                self.last_click_index = null;
                self.last_click_time = 0;
                self.last_open_index = idx;
                self.last_open_time = nowMs();
                self.activateItem(idx);
            }
        }
    }
    self.text_dragging = false;
    self.scroll_drag.end();
    self.sidebar_scroll_drag.end();
}

fn dialogClick(self: *App, dlg: Dialog, x: f64, y: f64) void {
    if (dlg.kind == .properties) {
        const action = self.dialog.?.properties.?.click(self.w, self.h, x, y);
        self.propertiesAction(action);
        return;
    }
    if (dlg.kind == .trash_properties) {
        const action = self.dialog.?.trash_properties.?.click(self.w, self.h, x, y);
        self.trashPropertiesAction(action);
        return;
    }
    if (dlg.kind == .open_with) {
        const picker = &self.dialog.?.applications.?;
        if (picker.searchRect(self.w, self.h).contains(x, y)) {
            if (picker.focus != .search) picker.search_edit.scroll = 0;
            picker.focus = .search;
            @import("app_paint.zig").pressDialogEditor(self, x, y);
            self.invalidate();
        } else self.openWithAction(picker.click(self.w, self.h, x, y));
        return;
    }
    if (dlg.kind == .trash_confirm) {
        self.deleteAction(dlg.deletion.geometry(self.w, self.h).hit(x, y));
        return;
    }
    if (dlg.kind == .git_commit) {
        @import("app_git.zig").commitDialogClick(self, x, y);
        return;
    }
    if (dlg.kind == .create_archive) {
        @import("app_archive_create.zig").click(self, x, y);
        return;
    }
    if (dlg.kind == .archive_password) {
        @import("archive_password_dialog.zig").click(self, x, y);
        return;
    }
    if (self.renameCard()) |card| {
        if (card.confirm.contains(x, y)) {
            self.confirmDialog();
        } else if (card.cancel.contains(x, y)) {
            self.closeDialog();
        } else if (card.field.contains(x, y)) {
            @import("app_paint.zig").pressDialogEditor(self, x, y);
            self.invalidate();
        } else if (!card.panel.contains(x, y)) {
            self.closeDialog();
        }
        return;
    }
    const footer = @import("app_dialog_buttons.zig").Footer.init(self);
    const dx = footer.panel.x;
    const dy = footer.panel.y;
    const dw = footer.panel.w;
    const dh = footer.panel.h;

    if (dlg.kind == .conflict and dlg.service_conflict and self.applyAllRect().contains(x, y)) {
        self.toggleApplyAll();
        return;
    }
    if (footer.hit(x, y)) |action| {
        @import("app_dialog_buttons.zig").activate(self, action);
        return;
    }

    if (dlg.kind == .quit_jobs) {
        if (x < dx or x > dx + dw or y < dy or y > dy + dh) @import("app_quit.zig").choose(self, .cancel);
        return;
    }

    if (self.activeEditor() != null and self.editorRect().contains(x, y)) {
        @import("app_paint.zig").pressDialogEditor(self, x, y);
        self.invalidate();
    }
    // Click outside dialog box closes
    if (x < dx or x > dx + dw or y < dy or y > dy + dh) {
        // A stray click must not cancel part of a transfer: a conflict
        // is answered with its buttons or keys only.
        if (dlg.kind == .conflict) return;
        self.closeDialog();
    }
}

/// The secondary button: the menu of a place, a file or the background.
/// In playlist mode `placeAt` answers nothing, so the file view keeps its
/// own menu and the hidden rows take none.
fn secondaryClick(self: *App, x: f64, y: f64) void {
    if (self.placeAt(x, y)) |index| {
        self.menu_place = index;
        self.openMenu(if (self.isDeviceRow(index)) .device else .sidebar, x, y);
        return;
    }
    if (y >= @as(f64, @floatFromInt(self.contentTop())) and y < @as(f64, @floatFromInt(self.h - self.footerHeight())) and x >= @as(f64, @floatFromInt(self.sidebarWidth()))) {
        const hit = self.itemAt(x, y);
        if (hit) |idx| {
            if (!self.items.items[idx].selected) {
                for (self.items.items, 0..) |*item, i| item.selected = i == idx;
            }
            self.focused_index = idx;
            self.selection_anchor = idx;
        } else {
            for (self.items.items) |*item| item.selected = false;
            self.focused_index = null;
            self.selection_anchor = null;
        }
        self.focus = .file_view;
        self.openMenu(if (hit != null) .file else .background, x, y);
    }
}

/// The header, the sidebar, column titles and scrollbars. True when the
/// press landed there (or anywhere in the sidebar), so the file view is not
/// asked.
fn chromeClick(self: *App, button: u32, x: f64, y: f64) bool {
    const filter_ui = @import("app_search_filter_ui.zig");
    if (header.hit(self.w, self.trashContext(), x, y)) |action| {
        if (action == .search and header.searchChevronHit(self.w, self.trashContext(), x, y) and self.toolbarButtonEnabled(.search)) {
            self.openSearchScopeMenu();
        } else if (action == .list and header.chevronHit(self.w, self.trashContext(), x, y) and self.toolbarButtonEnabled(.list)) {
            self.openDetailsMenu();
        } else self.runHeader(action);
        return true;
    }
    if (header.field(self.w, self.trashContext()).contains(x, y)) {
        if (!self.search_visible and self.focus != .location_bar) {
            if (self.breadcrumbs(null, x)) |hit| {
                self.navigate(hit.path);
                return true;
            }
        }
        const next_focus: @TypeOf(self.focus) = if (self.search_visible) .search else .location_bar;
        if (self.focus != next_focus) {
            self.search.interruptClicks();
            self.location.interruptClicks();
        }
        self.focus = next_focus;
        if (next_focus == .search) filter_ui.focusName(self);
        @import("app_paint.zig").pressDialogEditor(self, x, y);
        self.invalidate();
        return true;
    }

    // The queue replaced the sidebar's rows, headers and scrollbar: none of
    // them answer while it shows (the queue takes its region's presses
    // earlier in the dispatch).
    const queue_shown = @import("app_audio_playlist.zig").mode(self);
    if (!queue_shown) {
        if (self.sidebarScrollbar()) |bar| {
            if (scrollbar.press(bar, @floatCast(x), @floatCast(y), @floatFromInt(self.sidebar_scroll))) |action| {
                switch (action) {
                    .grab => self.sidebar_scroll_drag.begin(bar, @floatCast(x), @floatCast(y), @floatFromInt(self.sidebar_scroll)),
                    .page => |offset| {
                        self.sidebar_scroll = @intFromFloat(@round(offset));
                        self.invalidate();
                    },
                }
                return true;
            }
        }
    }
    if (!queue_shown and button == 0x110) {
        if (self.sidebarHeaderAt(x, y)) |section| {
            if (section == .places) {
                const lock = self.bookmarkLockRect();
                if (lock != null and lock.?.contains(x, y)) {
                    self.toggleBookmarksLocked();
                    return true;
                }
            }
            if (section == .places) return true;
            const index = @backingInt(section);
            self.sidebar_expanded[index] = !self.sidebar_expanded[index];
            self.clampSidebarScroll();
            self.invalidate();
            return true;
        }
    }
    if (!queue_shown) {
        if (self.ejectAt(x, y)) |k| {
            self.ejectDevice(k);
            return true;
        }
    }
    if (self.placeAt(x, y)) |index| {
        if (button == 0x110 and self.beginBookmarkPress(index, x, y)) return true;
        self.openPlace(index);
        return true;
    }
    if (!queue_shown) {
        if (self.gitRowAt(x, y)) |row| {
            self.openGitRow(row);
            return true;
        }
    }
    if (x < @as(f64, @floatFromInt(self.sidebarWidth()))) return true;

    if (self.list_view and y >= @as(f64, @floatFromInt(self.contentTop())) and y < @as(f64, @floatFromInt(self.viewTop()))) {
        for (self.columnLabels(), 0..) |_, i| {
            if (self.listColumn(i).contains(x, y)) {
                self.sortByColumn(i);
                return true;
            }
        }
    }

    if (self.horizontalScrollbar()) |bar| {
        if (bar.track.contains(@floatCast(x), @floatCast(y))) {
            if (button == 0x110) {
                if (scrollbar.press(bar, @floatCast(x), @floatCast(y), @floatCast(self.horizontalOffset()))) |action| switch (action) {
                    .grab => self.horizontal_drag.begin(bar, @floatCast(x), @floatCast(y), @floatCast(self.horizontalOffset())),
                    .page => |offset| {
                        self.scroll_x = offset;
                        self.invalidate();
                    },
                };
            }
            return true;
        }
    }
    // Use the same scrollbar gutter for input and content layout.
    if (x >= @as(f64, @floatFromInt(self.w - self.scrollbarGutter())) and y >= @as(f64, @floatFromInt(self.contentTop())) and y < @as(f64, @floatFromInt(self.h - self.footerHeight()))) {
        if (self.scrollbarGeometry()) |bar| {
            if (scrollbar.press(bar, @floatCast(x), @floatCast(y), @floatFromInt(self.scroll_y))) |action| {
                switch (action) {
                    .grab => self.scroll_drag.begin(bar, @floatCast(x), @floatCast(y), @floatFromInt(self.scroll_y)),
                    .page => |offset| {
                        self.scroll_y = @intFromFloat(@round(offset));
                        self.invalidate();
                    },
                }
            }
        }
        return true;
    }
    return false;
}

/// A press in the file view: select, open, start a drag or a rubber band.
fn contentPress(self: *App, button: u32, x: f64, y: f64, now: i64) void {
    self.focus = .file_view;
    if (button == 0x110) {
        if (self.permissionHit(x, y)) |hit| {
            self.toggleInlinePermission(hit);
            return;
        }
    }
    if (self.itemAt(x, y)) |idx| {
        if (button == 0x110) {
            if (self.sizeButtonRect(idx)) |rect| {
                if (rect.contains(x, y) and self.folderSizeClickable(self.items.items[idx])) {
                    self.toggleFolderSize(idx);
                    return;
                }
            }
        }

        // Running an AppImage requires the second click even in single-click mode.
        const single_click = self.single_click_open and button == 0x110 and !self.ctrl and !self.shift and !self.alt and
            self.singleClickItemAt(x, y) == idx and !self.canRunAppImage(self.items.items[idx]);
        // A single click opens on release, so a double-click would open
        // the item twice: the second click only selects.
        const just_opened = single_click and self.last_open_index == idx and now - self.last_open_time < 400;
        // Icon clicks activate on release so they can still start a drag.
        if (!single_click and button == 0x110 and !self.ctrl and !self.shift and !self.alt and self.last_click_index == idx and (now - self.last_click_time < 400)) {
            self.activateDoubleClick(idx);
            self.last_click_index = null;
            self.last_click_time = 0;
            return;
        }

        self.last_click_index = if (single_click or button != 0x110 or self.ctrl or self.shift or self.alt) null else idx;
        self.last_click_time = now;
        self.focused_index = idx;

        if (self.shift and self.selection_anchor != null and (self.chooser == null or self.chooser.?.multiple)) {
            const start = @min(self.selection_anchor.?, idx);
            const end = @max(self.selection_anchor.?, idx);
            for (self.items.items, 0..) |*item, i| {
                item.selected = (i >= start and i <= end);
            }
        } else if (self.ctrl and (self.chooser == null or self.chooser.?.multiple)) {
            if (button == 0x110 and self.chooser == null and self.items.items[idx].selected) {
                self.deselect_on_release = idx;
            } else {
                self.items.items[idx].selected = !self.items.items[idx].selected;
            }
            self.selection_anchor = idx;
        } else {
            if (button == 0x110 and self.items.items[idx].selected) {
                self.collapse_on_release = idx;
            } else {
                for (self.items.items, 0..) |*item, i| item.selected = i == idx;
            }
            self.selection_anchor = idx;
        }
        if (self.chooser != null and !@import("app_chooser_multiple.zig").enabled(self) and !self.items.items[idx].is_dir) self.setChooserName(self.items.items[idx].name);
        if (self.chooser == null and button == 0x110 and self.items.items[idx].selected and !self.items.items[idx].missing) self.drag_origin = .{ .x = x, .y = y };
        if (single_click and !just_opened) self.open_on_release = idx;
    } else {
        // A background press starts a rubber-band selection; pressing
        // an item still starts an outgoing file drag.
        if (button == 0x110 and (self.chooser == null or self.chooser.?.multiple)) {
            for (self.items.items) |*item| item.selected_before_band = item.selected;
            self.selection_band = .{ .x = x, .y = y + @as(f64, @floatFromInt(self.scroll_y)), .toggle = self.ctrl, .extend = self.shift, .last_ms = now };
            self.last_click_index = null;
        }
        if (!self.ctrl and !self.shift) {
            for (self.items.items) |*item| item.selected = false;
            self.selection_anchor = null;
            self.focused_index = null;
        }
    }
    _ = @import("app_chooser_multiple.zig").rowsChanged(self);
    self.invalidate();
}
