//! Global Settings search navigates directly to matching controls. The field
//! owns its text across page rebuilds; only the visible page is built.
const i18n = @import("i18n");
const std = @import("std");
const ui = @import("ui");
const W = ui.layout.Widget;
const panel = @import("panel.zig");
const CC = panel.ControlCenter;
const index = @import("search_index.zig");
const gpa = @import("../main.zig").gpa;

pub const State = struct {
    field: W = .{ .kind = .container },
    toolbar: W = .{ .kind = .container },
    clear_button: W = .{ .kind = .container },
    initialized: bool = false,
    focused: bool = false,
    request_focus: bool = false,
    expanded: bool = false,
    active: bool = false,
    built_empty: bool = false,
    matches: [index.entries.len]usize = undefined,
    count: usize = 0,
    services_available: bool = false,
    empty_children: [2]W = undefined,
    saved_scroll: ui.layout.ScrollState = .{},
    restore_scroll: bool = false,
    pending_result: ?usize = null,
    destination: ?usize = null,
    reveal: bool = false,
    unavailable: bool = false,
    reset_scroll: bool = false,

    pub fn deinit(state: *State) void {
        if (state.initialized) gpa.free(state.field.kind.text_input.value);
    }

    pub fn capture(state: *State) void {
        state.focused = state.initialized and ui.input.current.focused == &state.field;
    }

    pub fn buildToolbar(state: *State, cc: *CC) void {
        if (!state.initialized) {
            const value = gpa.dupe(u8, "") catch return;
            state.field = .{ .name = "settings_search", .kind = .{ .text_input = .{
                .field = .{ .leading_icon = .search, .leading_icon_size = panel.metrics.sidebar_icon },
                .placeholder = i18n.tr("Search settings…"),
                .value = value,
                .owner = cc,
                .on_change = changed,
            } }, .width = .{ .percent = 1 }, .height = .{ .fixed = panel.metrics.control_height } };
            state.initialized = true;
        }
        state.field.kind.text_input.placeholder = i18n.tr("Search settings…");
        const has_query = state.query().len > 0;
        state.clear_button = .{ .name = "settings_search_clear", .kind = .{ .button = .{ .label = i18n.tr("Clear search"), .icon = .close, .variant = .ghost, .owner = cc, .on_click = clearClicked } }, .width = .{ .fixed = 30 }, .height = .{ .fixed = 30 } };
        state.field.kind.text_input.field.trailing = if (has_query) .accessory else .none;
        state.field.direction = .row;
        state.field.justify = .end;
        state.field.@"align" = .center;
        state.field.padding.right = 3;
        state.field.children = if (has_query) (&state.clear_button)[0..1] else &.{};
        state.toolbar = .{ .kind = .container, .width = .{ .percent = 1 }, .height = .{ .fixed = panel.metrics.control_height }, .children = (&state.field)[0..1] };
    }

    pub fn query(state: *const State) []const u8 {
        return if (state.initialized) state.field.kind.text_input.value else "";
    }

    pub fn empty(state: *const State) bool {
        return state.active and state.count == 0;
    }

    pub fn firstInPage(state: *const State, page: index.Page) ?usize {
        for (state.matches[0..state.count]) |id| {
            if (index.entries[id].page == page) return id;
        }
        return null;
    }

    fn collect(state: *State, cc: *CC) void {
        state.services_available = if (cc.systemd_client) |client| client.available() else false;
        state.count = 0;
        var scores: [index.entries.len]u32 = undefined;
        for (index.entries, 0..) |entry, id| {
            if (entry.page == .services and (cc.server.greeter_mode or
                (!state.services_available and std.mem.eql(u8, entry.target, "services_search")))) continue;
            const rank = index.scoreLocalized(id, state.query(), panel.pageLabel(@backingInt(entry.page))) orelse continue;
            var at = state.count;
            while (at > 0 and scores[at - 1] < rank) : (at -= 1) {
                scores[at] = scores[at - 1];
                state.matches[at] = state.matches[at - 1];
            }
            scores[at] = rank;
            state.matches[at] = id;
            state.count += 1;
        }
    }

    pub fn syncAvailability(state: *State, cc: *CC) void {
        const available = if (cc.systemd_client) |client| client.available() else false;
        if (!state.active or available == state.services_available) return;
        state.collect(cc);
        if (state.firstInPage(cc.page) == null) {
            state.pending_result = if (state.count > 0) state.matches[0] else null;
            state.destination = null;
            state.unavailable = false;
        }
        cc.refresh();
    }

    pub fn noResults(state: *State) W {
        state.empty_children = .{
            panel.sectionTitle(i18n.tr("No settings found")),
            .{ .kind = .{ .text = .{ .content = i18n.tr("Try a setting name, such as volume, wallpaper or scroll."), .font_size = panel.palette().settings_description_size, .color = panel.palette().dim } } },
        };
        return .{ .name = "settings_search_empty", .kind = .container, .direction = .column, .gap = 12, .children = &state.empty_children };
    }
};

pub fn focus(cc: *CC) void {
    if (cc.is_welcome) return;
    const search = &cc.search;
    search.expanded = true;
    search.request_focus = true;
    search.active = std.mem.trim(u8, search.query(), " \t\r\n").len > 0;
    // Focus after the rebuild, whose dispatcher reset would otherwise lose it.
    search.buildToolbar(cc);
    cc.relayout();
    ui.input.current.focus(&cc.root, &search.field);
    _ = ui.input.current.keyEvent(gpa, .select_all, .{}) catch {};
    cc.requestWidgetRepaint();
}

pub fn focusClicked(owner: ?*anyopaque, _: usize) void {
    const cc: *CC = @ptrCast(@alignCast(owner orelse return));
    cc.search.expanded = true;
    cc.search.request_focus = true;
    cc.search.active = std.mem.trim(u8, cc.search.query(), " \t\r\n").len > 0;
    cc.refresh();
}

fn changed(owner: ?*anyopaque, _: usize, value: []const u8) void {
    const cc: *CC = @ptrCast(@alignCast(owner orelse return));
    const search = &cc.search;
    search.active = std.mem.trim(u8, value, " \t\r\n").len > 0;
    search.collect(cc);
    search.pending_result = if (search.active and search.count > 0) search.matches[0] else null;
    search.request_focus = true;
    search.reset_scroll = search.active;
    search.destination = null;
    search.unavailable = false;
    cc.refresh();
}

fn clearClicked(owner: ?*anyopaque, _: usize) void {
    const cc: *CC = @ptrCast(@alignCast(owner orelse return));
    clear(cc);
}

pub fn clear(cc: *CC) void {
    const search = &cc.search;
    if (!search.initialized) return;
    const empty = gpa.dupe(u8, "") catch return;
    gpa.free(search.field.kind.text_input.value);
    search.field.kind.text_input.value = empty;
    search.field.kind.text_input.cursor_pos = 0;
    search.field.kind.text_input.selection_anchor = null;
    search.active = false;
    search.pending_result = null;
    search.destination = null;
    search.unavailable = false;
    search.request_focus = true;
    cc.reveal_nav = true;
    cc.refresh();
}

pub fn apply(cc: *CC) void {
    const search = &cc.search;
    const id = search.pending_result orelse return;
    search.pending_result = null;
    if (id >= index.entries.len) return;
    // Navigation runs after widget dispatch, so no callback rebuilds its tree.
    search.built_empty = false;
    search.restore_scroll = false;
    search.destination = id;
    search.unavailable = false;
    search.reveal = true;
    cc.selectSearchPage(index.entries[id].page);
}

pub fn key(cc: *CC, k: ui.input.Key, shift: bool) bool {
    const search = &cc.search;
    if (cc.is_welcome or !search.initialized) return false;
    if (search.pending_result != null) apply(cc);
    if (search.active and cc.refresh_pending and (k == .up or k == .down or k == .enter or k == .tab)) cc.relayout();
    const field_focused = ui.input.current.focused == &search.field;
    if (k == .escape and (search.active or field_focused or search.destination != null)) {
        if (search.query().len > 0 or search.destination != null) clear(cc) else {
            search.expanded = false;
            search.focused = false;
            ui.input.current.focused = null;
            cc.refresh();
        }
        return true;
    }
    if (search.active and field_focused and (k == .down or k == .up)) {
        const rows = cc.sidebar_children[1].children;
        for (rows, 0..) |row, i| {
            if (row.kind.row.id != @backingInt(cc.page)) continue;
            const next = if (k == .down) @min(i + 1, rows.len - 1) else i -| 1;
            search.pending_result = search.firstInPage(@fromBackingInt(@intCast(rows[next].kind.row.id)));
            apply(cc);
            break;
        }
        cc.requestWidgetRepaint();
        return true;
    }
    if (search.active and k == .enter) {
        // Enter in the field keeps the revealed control unchanged. Tab can
        // reach the clear button and filtered navigation without losing search.
        if (field_focused) return true;
        if (ui.input.current.focused) |widget| {
            switch (widget.kind) {
                .button => |data| {
                    if (widget != &search.clear_button) return false;
                    if (data.on_click) |callback| callback(data.owner, data.id);
                },
                .row => |data| {
                    const nav = &cc.sidebar_children[1];
                    if (widget.parent != nav) return false;
                    if (data.on_click) |callback| callback(data.owner, data.id);
                },
                else => return false,
            }
            apply(cc);
            cc.requestWidgetRepaint();
            return true;
        }
    }
    if (search.active and k == .tab) {
        _ = ui.input.current.focusNext(&cc.root, shift);
        cc.requestWidgetRepaint();
        return true;
    }
    if (field_focused) {
        _ = ui.input.current.keyEvent(gpa, k, .{ .shift = shift }) catch {};
        cc.requestWidgetRepaint();
        return true;
    }
    return false;
}

pub fn find(root: *W, target: []const u8, heading: []const u8) ?*W {
    if (target.len == 0) return null;
    if (target[0] == '@') {
        if (root.kind == .text and std.mem.eql(u8, root.kind.text.content, heading)) return root;
    } else if (root.name) |name| {
        if (std.mem.eql(u8, name, target)) return root;
    }
    for (root.children) |*child| if (find(child, target, heading)) |found| return found;
    return null;
}

pub fn matchesDestination(cc: *const CC, content: *W) bool {
    const id = cc.search.destination orelse return false;
    return find(content, index.entries[id].target, index.targetLabel(id)) != null;
}

/// Called after layout: reveal nested targets from the inside out, and paint
/// the containing row using the shared renderer. No control receives a click.
pub fn reveal(cc: *CC) void {
    const search = &cc.search;
    removeMarker(&cc.body_children[1]);
    const id = search.destination orelse return;
    if (index.entries[id].target.len == 0) return;
    const target = find(&cc.body_children[1], index.entries[id].target, index.targetLabel(id)) orelse {
        // A hardware-dependent control may be absent; its page still explains
        // the unavailable device. Never redirect to another setting.
        search.reveal = false;
        if (!search.unavailable) {
            search.unavailable = true;
            cc.refresh();
        }
        return;
    };
    if (search.unavailable) {
        search.unavailable = false;
        cc.refresh();
    }
    var row = target;
    if (target.parent) |parent| {
        if (parent.direction == .row or target.kind == .text) row = parent;
    }
    var setting_parent = target.parent;
    while (setting_parent) |parent| : (setting_parent = parent.parent) {
        if (parent.kind == .scroll_container) break;
        if (parent.setting_row) {
            row = parent;
            break;
        }
    }
    if (row.computed_height > cc.body_children[1].computed_height) row = target;
    row.underlay = .{ .owner = cc, .paint = paintDestination };
    if (!search.reveal) return;
    search.reveal = false;
    var ancestor = row.parent;
    while (ancestor) |parent| : (ancestor = parent.parent) {
        if (parent.kind == .scroll_container) ui.widgets.scroll_container.ensureVisibleChild(parent, row);
    }
}

fn paintDestination(_: ?*anyopaque, row: *const W, renderer: *ui.paint.Renderer) void {
    const palette = renderer.palette orelse panel.palette();
    renderer.fillRect(row.computed_x, row.computed_y, row.computed_width, row.computed_height, .{
        .color = .{ palette.accent[0], palette.accent[1], palette.accent[2], 0.10 },
        .radius = palette.radius,
        .border_width = 1,
        .border_color = .{ palette.accent[0], palette.accent[1], palette.accent[2], 0.7 },
    });
}

/// Dismiss the destination marker on the next content interaction without
/// rebuilding a page or changing a control under the pointer.
pub fn dismiss(cc: *CC) void {
    if (cc.search.destination == null) return;
    cc.search.destination = null;
    if (cc.search.unavailable) {
        cc.search.unavailable = false;
        cc.refresh();
    }
    removeMarker(&cc.body_children[1]);
}

fn removeMarker(root: *W) void {
    if (root.underlay) |under| if (under.paint == paintDestination) {
        root.underlay = null;
        root.markPaintDirty();
    };
    for (root.children) |*child| removeMarker(child);
}
