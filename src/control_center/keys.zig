//! Page selection, search pages and keyboard navigation.

const std = @import("std");
const wlr = @import("wlroots");
const gpa = @import("../main.zig").gpa;
const anim = @import("ui").anim;
const ui = @import("ui");
const appearance_section = @import("sections/appearance.zig");
const users_section = @import("sections/users.zig");
const bluetooth_section = @import("sections/bluetooth.zig");
const network_section = @import("sections/network.zig");
const settings_search = @import("search.zig");
const clipboard = @import("../clipboard.zig");
const Page = @import("search_index.zig").Page;
const panel = @import("panel.zig");
const default_width = panel.default_width;
const ControlCenter = @import("ControlCenter.zig");

pub fn selectPage(cc: *ControlCenter, page: Page) void {
    if (cc.search.query().len > 0) settings_search.clear(cc);
    cc.search.built_empty = false;
    cc.search.restore_scroll = false;
    cc.selectSearchPage(page);
}

/// Search and filtered sidebar navigation keep the query and its focus.
pub fn selectSearchPage(cc: *ControlCenter, page: Page) void {
    if (cc.page == .shortcuts and page != .shortcuts) {
        if (!cc.shortcuts.autosaveInline(cc)) return;
    }
    if (page != .desktop or cc.search.active) cc.desktop.header_zone = null;
    cc.shortcuts.cancel();
    // The service list is only kept live while its page is on screen.
    if (cc.page == .services and page != .services) if (cc.systemd_client) |client| client.hide();
    if (cc.page == .printers and page != .printers) cc.printers.hide();
    if (cc.page == .keys and page != .keys) cc.key_settings.hide();
    if (cc.page == .network and page != .network) {
        cc.firewall.hide();
        cc.firewall.managing = false;
    }
    if (cc.page == .network and page != .network) cc.network.clearForm();
    if (cc.page == .bluetooth and page != .bluetooth) {
        if (cc.server.bluetooth) |manager| manager.closed();
        cc.bluetooth.clearPin();
    }
    if (cc.page != page) if (cc.navIndex(page)) |row| cc.nav_selection.retargetTo(anim.nowMs(), @floatFromInt(row), anim.curveFor(.start_glide));
    cc.page = page;
    if (page == .power) cc.server.keyboard_brightness.query(cc.server);
    if (page == .bluetooth and !cc.server.greeter_mode) {
        if (cc.panel_box.width == default_width) _ = cc.toplevel.requestSize(1120, cc.panel_box.height);
        if (cc.server.bluetooth) |manager| manager.opened() else cc.server.bluetooth = @import("../bluetooth.zig").Manager.create(cc.server) catch null;
    }
    if (page == .network or page == .printers) {
        // Start wide enough for the two columns; narrower resized windows
        // stack them and keep the same controls accessible.
        if (cc.panel_box.width == default_width) _ = cc.toplevel.requestSize(1120, cc.panel_box.height);
        if (page == .network) if (cc.server.network) |manager| manager.opened();
    }
    if (cc.panel_box.width < cc.minimumWidth() or cc.panel_box.height < cc.minimumHeight()) {
        _ = cc.toplevel.requestSize(@max(cc.panel_box.width, cc.minimumWidth()), @max(cc.panel_box.height, cc.minimumHeight()));
    }
    cc.relayout();
    cc.scheduleFrame();
}

pub fn refresh(cc: *ControlCenter) void {
    cc.refresh_pending = true;
    cc.scheduleFrame();
}

pub fn selectDisplayOutput(cc: *ControlCenter, name: []const u8) void {
    cc.selected_output_name_len = @min(name.len, cc.selected_output_name.len);
    @memcpy(cc.selected_output_name[0..cc.selected_output_name_len], name[0..cc.selected_output_name_len]);
    cc.refresh();
}

pub fn selectedDisplayOutput(cc: *ControlCenter) ?*wlr.Output {
    if (cc.selected_output_name_len > 0) {
        const name = cc.selected_output_name[0..cc.selected_output_name_len];
        if (cc.server.findOutputByName(name)) |output| return output.wlr_output;
    }
    return cc.wlr_output;
}

/// A search only covers the current page when there are no matches.
pub fn showingPage(cc: *const ControlCenter, page: Page) bool {
    return !cc.is_welcome and !cc.search.empty() and cc.page == page;
}

pub fn focusSearch(cc: *ControlCenter) void {
    settings_search.focus(cc);
}

pub fn focusedTextField(cc: *const ControlCenter) ?*ui.layout.Widget {
    const dispatcher = &ui.input.current;
    if (dispatcher.tree != &cc.root) return null;
    const field = dispatcher.focused orelse return null;
    return if (field.kind == .text_input or field.kind == .secret_input) field else null;
}

pub fn cancelPaste(cc: *ControlCenter) void {
    clipboard.cancelFor(cc);
    cc.paste_target = null;
}

pub fn pasteText(cc: *ControlCenter) void {
    const target = cc.focusedTextField() orelse return;
    if (target.kind != .text_input) return;
    cc.paste_target = target;
    clipboard.requestText(cc.server, *ControlCenter, onPasted, cc);
}

fn onPasted(cc: *ControlCenter, body: []const u8) void {
    const target = cc.paste_target orelse return;
    cc.paste_target = null;
    if (cc.focusedTextField() != target or !cc.hasKeyboardFocus() or cc.server.locker != null or
        cc.server.polkit_dialog != null or cc.server.input.open_start_menu != null) return;
    const line = body[0 .. std.mem.indexOfAny(u8, body, "\x00\r\n") orelse body.len];
    if (line.len > 0 and std.unicode.utf8ValidateSlice(line)) _ = cc.selectKey(.{ .paste = line }, false);
}

pub fn selectKey(cc: *ControlCenter, key: ui.input.Key, shift: bool) bool {
    // Clipboard outcomes belong to the seat, including for the global search
    // field, which handles the rest of its keys separately.
    if (key == .copy or key == .cut or key == .paste) {
        const field = cc.focusedTextField() orelse return false;
        if (field.kind != .text_input) return true;
        const outcome = ui.input.current.keyEvent(gpa, key, .{ .shift = shift }) catch return true;
        if (outcome.copy) |body| {
            defer gpa.free(body);
            clipboard.copyText(cc.server, body);
        }
        cc.requestWidgetRepaint();
        return true;
    }
    if (settings_search.key(cc, key, shift)) return true;
    if (cc.page != .input and cc.page != .displays and cc.page != .appearance and cc.page != .desktop and cc.page != .general and cc.page != .users and cc.page != .services and cc.page != .printers and cc.page != .network and cc.page != .bluetooth and cc.page != .region and cc.page != .power and cc.page != .keys and cc.page != .shortcuts) return false;
    const dispatcher = &ui.input.current;
    if (cc.page == .appearance) {
        if (appearance_section.itemKey(&cc.appearance, key)) return true;
        if (key == .tab) {
            _ = dispatcher.focusNext(&cc.root, shift);
            cc.requestWidgetRepaint();
            return true;
        }
        if (dispatcher.focused) |widget| {
            if (widget.kind == .checkbox and (key == .enter or (key == .char and std.mem.eql(u8, key.char, " ")))) {
                @import("ui").widgets.checkbox.toggle(widget);
                cc.requestWidgetRepaint();
                return true;
            }
        }
    }
    if (cc.is_welcome or cc.page == .desktop or cc.page == .input or cc.page == .users or cc.page == .services or cc.page == .printers or cc.page == .network or cc.page == .bluetooth or cc.page == .region or cc.page == .power or cc.page == .keys or cc.page == .shortcuts) {
        const focused = dispatcher.focused;
        if (cc.page == .shortcuts and key == .enter) {
            if (cc.shortcuts.commitInline(cc, focused)) return true;
        }
        if (cc.page == .keys and key == .escape and cc.key_settings.form != .none) {
            @import("sections/keys.zig").cancel(cc, 0);
            return true;
        }
        if (cc.page == .bluetooth and bluetooth_section.key(cc, key)) return true;
        if (cc.page == .network and (focused == null or focused.?.kind != .select or !focused.?.kind.select.open)) {
            if (network_section.key(cc, key)) return true;
        }
        if (key == .tab) {
            if (focused) |widget| {
                if (widget.kind == .select and widget.kind.select.open) {
                    _ = dispatcher.keyEvent(gpa, key, .{ .shift = shift }) catch return true;
                }
            }
            if (cc.page == .shortcuts) {
                _ = cc.shortcuts.commitInline(cc, focused);
            }
            _ = dispatcher.focusNext(&cc.root, shift);
            cc.requestWidgetRepaint();
            return true;
        }
        if (cc.page == .users and key == .escape and cc.users.form != .none) {
            if (focused) |widget| {
                if (widget.kind == .select and widget.kind.select.open) {
                    _ = dispatcher.keyEvent(gpa, key, .{ .shift = shift }) catch return true;
                    cc.requestWidgetRepaint();
                    return true;
                }
            }
            if (users_section.escapeForm(cc)) return true;
        }
        if (focused) |widget| {
            const activate = key == .enter or (key == .char and std.mem.eql(u8, key.char, " "));
            if (activate and widget.kind == .button) {
                const button = widget.kind.button;
                if (button.state == .disabled) return true;
                if (button.on_click) |callback| callback(button.owner, button.id);
                if (cc.page == .shortcuts) cc.applyPending();
                cc.requestWidgetRepaint();
                return true;
            }
            if (activate and widget.kind == .row) {
                const row = widget.kind.row;
                if (row.state != .disabled) if (row.on_click) |callback| callback(row.owner, row.id);
                cc.applyPending();
                cc.requestWidgetRepaint();
                return true;
            }
            if (activate and widget.kind == .checkbox) {
                if (widget.kind.checkbox.disabled) return true;
                widget.kind.checkbox.checked = !widget.kind.checkbox.checked;
                const data = widget.kind.checkbox;
                widget.markDirty();
                data.on_change(data.owner, data.id, data.checked);
                cc.requestWidgetRepaint();
                return true;
            }
            if (activate and widget.kind == .toggle) {
                ui.widgets.toggle.toggle(widget);
                cc.requestWidgetRepaint();
                return true;
            }
            if (widget.kind == .text_input or widget.kind == .secret_input) {
                _ = dispatcher.keyEvent(gpa, key, .{ .shift = shift }) catch return true;
                cc.requestWidgetRepaint();
                return true;
            }
            if (widget.kind == .select and widget.kind.select.open) {
                _ = dispatcher.keyEvent(gpa, key, .{ .shift = shift }) catch return true;
                cc.applyPending();
                cc.requestWidgetRepaint();
                return true;
            }
        }
        if (focused) |widget| {
            if (widget.kind != .select) return false;
        } else return false;
    }
    if (cc.page == .displays) {
        if (dispatcher.focused) |focused| {
            if (focused.kind == .row and focused.kind.row.radio) {
                const list = &cc.display.rendering.list;
                const next = switch (key) {
                    .up, .left => list.adjacent(focused, false),
                    .down, .right => list.adjacent(focused, true),
                    .enter => focused,
                    .char => |chars| if (std.mem.eql(u8, chars, " ")) focused else null,
                    else => null,
                };
                if (next) |row| {
                    dispatcher.focus(&cc.root, row);
                    ui.input.fireRowClick(row);
                    cc.requestWidgetRepaint();
                    return true;
                }
            }
        }
    }
    if (key == .tab and cc.page == .displays) {
        var index: usize = if (shift) 0 else 5;
        if (dispatcher.focused) |focused| if (focused.kind == .row and focused.kind.row.radio) {
            index = 5;
        };
        for (0..5) |i| {
            if (dispatcher.focused == &cc.display.row_children[i][1]) index = i;
        }
        for (0..6) |_| {
            index = if (shift) (index + 5) % 6 else (index + 1) % 6;
            if (index == 5) {
                dispatcher.focus(&cc.root, cc.display.rendering.list.tabStop());
                break;
            }
            const next = &cc.display.row_children[index][1];
            if (next.kind == .select and !next.kind.select.disabled) {
                dispatcher.focus(&cc.root, next);
                break;
            }
        }
        cc.requestWidgetRepaint();
        return true;
    }
    const focused = dispatcher.focused orelse return false;
    if (focused.kind != .select) return false;
    if (key == .escape and !focused.kind.select.open) return false;
    _ = dispatcher.keyEvent(gpa, key, .{ .shift = shift }) catch return true;
    cc.applyPending();
    cc.requestWidgetRepaint();
    return true;
}
