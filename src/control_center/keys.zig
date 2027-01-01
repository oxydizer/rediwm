//! Page selection, search pages and keyboard navigation.

const std = @import("std");
const gpa = @import("memory").gpa;
const anim = @import("ui").anim;
const ui = @import("ui");
const appearance_section = @import("sections/appearance.zig");
const users_section = @import("sections/users.zig");
const bluetooth_section = @import("sections/bluetooth.zig");
const network_section = @import("sections/network.zig");
const settings_search = @import("search.zig");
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
        if (!cc.shortcuts.autosaveInline(cc)) {
            if (cc.shortcuts.savingInline()) cc.shortcuts.page_after_saves = page;
            return;
        }
    }
    if (page != .desktop or cc.search.active) cc.desktop.header_zone = null;
    cc.shortcuts.cancel();
    // The service list is only kept live while its page is on screen.
    if (cc.page == .services and page != .services) if (cc.systemd_client) |client| client.hide();
    if (cc.page == .printers and page != .printers) cc.printers.hide();
    if (cc.page == .system_info and page != .system_info) cc.system_info.hide();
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
    cc.reveal_nav = true;
    cc.page = page;
    if (page == .power) cc.server.link.act(.query_brightness, null);
    if (page == .bluetooth) {
        if (cc.panel_box.width == default_width) _ = cc.window.requestSize(1120, cc.panel_box.height);
        if (cc.server.bluetooth) |manager| manager.opened() else cc.server.bluetooth = @import("../bluetooth.zig").Manager.create(cc.server) catch null;
    }
    if (page == .network or page == .printers or (page == .system_info and !cc.search.active)) {
        // Start wide enough for the two columns; narrower resized windows
        // stack them and keep the same controls accessible.
        if (cc.panel_box.width == default_width) _ = cc.window.requestSize(1120, cc.panel_box.height);
        if (page == .network) if (cc.server.network) |manager| manager.opened();
    }
    if (cc.panel_box.width < cc.minimumWidth() or cc.panel_box.height < cc.minimumHeight()) {
        _ = cc.window.requestSize(@max(cc.panel_box.width, cc.minimumWidth()), @max(cc.panel_box.height, cc.minimumHeight()));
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

pub fn selectedDisplayOutput(cc: *const ControlCenter) *const @import("../ipc/protocol_settings.zig").Output {
    if (cc.selected_output_name_len > 0) {
        if (cc.server.findOutput(cc.selected_output_name[0..cc.selected_output_name_len])) |output| return output;
    }
    return cc.homeOutput();
}

/// A search only covers the current page when there are no matches.
pub fn showingPage(cc: *const ControlCenter, page: Page) bool {
    return !cc.is_welcome and !cc.search.empty() and cc.page == page;
}

pub fn focusSearch(cc: *ControlCenter) void {
    if (@import("number.zig").focused(ui.input.current.focused)) |editor| editor.update();
    settings_search.focus(cc);
}

pub fn focusedTextField(cc: *const ControlCenter) ?*ui.layout.Widget {
    const dispatcher = &ui.input.current;
    if (dispatcher.tree != &cc.root) return null;
    const field = dispatcher.focused orelse return null;
    return if (field.kind == .text_input or field.kind == .secret_input) field else null;
}

pub fn cancelPaste(cc: *ControlCenter) void {
    cc.paste_requested = false;
    cc.paste_target = null;
}

pub fn pasteText(cc: *ControlCenter) void {
    const target = cc.focusedTextField() orelse return;
    if (target.kind != .text_input) return;
    cc.paste_target = target;
    cc.paste_requested = true;
}

/// The clipboard's text arrived (`app.zig`).
pub fn pasted(cc: *ControlCenter, body: []const u8) void {
    const target = cc.paste_target orelse return;
    cc.paste_target = null;
    if (cc.focusedTextField() != target or !cc.hasKeyboardFocus() or cc.server.locker != null) return;
    const line = body[0 .. std.mem.indexOfAny(u8, body, "\x00\r\n") orelse body.len];
    if (line.len > 0 and std.unicode.utf8ValidateSlice(line)) _ = cc.selectKey(.{ .paste = line }, false);
}

/// Puts text on the clipboard; the window host publishes it.
pub fn copyText(cc: *ControlCenter, text: []const u8) void {
    const owned = gpa.dupe(u8, text) catch return;
    gpa.free(cc.copied);
    cc.copied = owned;
    cc.copied_revision += 1;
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
            cc.copyText(body);
        }
        cc.requestWidgetRepaint();
        return true;
    }
    if (@import("number.zig").focused(ui.input.current.focused)) |editor| {
        if (@import("number.zig").key(editor, key)) {
            cc.requestWidgetRepaint();
            return true;
        }
    }
    if (settings_search.key(cc, key, shift)) return true;
    const dispatcher = &ui.input.current;
    const focused = dispatcher.focused;
    const select_open = if (focused) |widget| widget.kind == .select and widget.kind.select.open else false;
    if (cc.page == .appearance and appearance_section.itemKey(&cc.appearance, key)) return true;
    if (cc.page == .shortcuts and key == .enter and cc.shortcuts.commitInline(cc, focused)) return true;
    if (cc.page == .keys and key == .escape and cc.key_settings.form != .none) {
        @import("sections/keys.zig").cancel(cc, 0);
        return true;
    }
    if (cc.page == .bluetooth and bluetooth_section.key(cc, key)) return true;
    if (cc.page == .network and !select_open and network_section.key(cc, key)) return true;
    if (cc.page == .users and key == .escape and !select_open and users_section.escapeForm(cc)) return true;
    if (key == .tab) {
        if (cc.page == .shortcuts) _ = cc.shortcuts.commitInline(cc, focused);
        _ = dispatcher.focusNext(&cc.root, shift);
        cc.requestWidgetRepaint();
        return true;
    }
    const widget = focused orelse return false;
    if (cc.page == .displays and widget.kind == .row and widget.kind.row.radio) {
        const list = &cc.display.rendering.list;
        const next = switch (key) {
            .up, .left => list.adjacent(widget, false),
            .down, .right => list.adjacent(widget, true),
            else => null,
        };
        if (next) |row| {
            dispatcher.focus(&cc.root, row);
            ui.input.fireRowClick(row);
            cc.requestWidgetRepaint();
            return true;
        }
    }
    const activate = key == .enter or (key == .char and std.mem.eql(u8, key.char, " "));
    if (activate and activateControl(widget)) {
        cc.applyPending();
        cc.requestWidgetRepaint();
        return true;
    }
    switch (widget.kind) {
        .select => if (key == .escape and !select_open) return false,
        .text_input, .secret_input, .slider, .segmented, .stepper => {},
        else => return false,
    }
    _ = dispatcher.keyEvent(gpa, key, .{ .shift = shift }) catch return true;
    cc.applyPending();
    cc.requestWidgetRepaint();
    return true;
}

fn activateControl(widget: *ui.layout.Widget) bool {
    switch (widget.kind) {
        .button => |button| {
            if (button.state != .disabled) if (button.on_click) |callback| callback(button.owner, button.id);
        },
        .row => ui.input.fireRowClick(widget),
        .checkbox => ui.widgets.checkbox.toggle(widget),
        .toggle => ui.widgets.toggle.toggle(widget),
        else => return false,
    }
    return true;
}
