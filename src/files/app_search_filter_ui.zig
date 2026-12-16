//! Files-only filter controls. Layout is shared by rendering and dispatch.
//! The popup owns a draft; only Apply and explicit removal affect the search.
const std = @import("std");
const app = @import("app.zig");
const App = app.App;
const header = @import("header.zig");
const Rect = header.Rect;
const filters = @import("search_filters.zig");
const Kind = filters.Kind;
const Editor = @import("editor.zig").Editor;
const field = @import("editor_field.zig");
const c = @import("c_gfx");
const tr = @import("i18n").tr;
const ui = @import("ui");
const cairo = ui.cairo;
const buttons = ui.widgets.button;
const tooltip = ui.widgets.tooltip;
const search = @import("app_search.zig");

const Control = enum { scope, funnel, modified, location, size };
const left_button = 0x110;
const right_button = 0x111;
const middle_button = 0x112;
const popup_gap = 4;
const strip_h = 30;
const button_h = 26;
const chip_min = 26;
const chip_full = 43;
const gap = 3;
const name_min = 64;
const inset = 4;

pub const State = struct {
    selected: ?Control = null,
    popup: ?Popup = null,
    edit: [2]Editor = .{ .{}, .{} },

    pub fn deinit(state: *State, allocator: std.mem.Allocator) void {
        for (&state.edit) |*editor| editor.deinit(allocator);
        state.* = .{};
    }
};

const PanelKind = enum { picker, modified, location, size };
const Key = enum {
    pick_modified, pick_location, pick_size,
    days_1, days_7, days_30, custom_range,
    from, to, path, current_path, selected_path,
    min, max, min_unit, max_unit,
    remove, cancel, apply,
};
const Unit = enum {
    bytes,
    kib,
    mib,
    gib,
    tib,
    fn amount(unit: Unit) u64 {
        return @as(u64, 1) << (@as(u6, @intFromEnum(unit)) * 10);
    }
    fn label(unit: Unit) []const u8 {
        return switch (unit) {
            .bytes => "B",
            .kib => "KiB",
            .mib => "MiB",
            .gib => "GiB",
            .tib => "TiB",
        };
    }
};
const Popup = struct {
    kind: PanelKind,
    opener: Control,
    focus: Key,
    days: ?u16 = 7,
    units: [2]Unit = .{ .mib, .mib },
    invalid: bool = false,
};

pub fn iconFor(kind: Kind) ui.layout.IconId {
    return switch (kind) {
        .modified => .file_modified,
        .location => .folder,
        .size => .file_size,
    };
}

fn title(kind: Kind) []const u8 {
    return switch (kind) {
        .modified => tr("Modified"),
        .location => tr("Location"),
        .size => tr("Size"),
    };
}
fn control(kind: Kind) Control {
    return switch (kind) {
        .modified => .modified,
        .location => .location,
        .size => .size,
    };
}
fn filterKind(target: Control) ?Kind {
    return switch (target) {
        .modified => .modified,
        .location => .location,
        .size => .size,
        else => null,
    };
}
fn editingKind(kind: PanelKind) ?Kind {
    return switch (kind) {
        .picker => null,
        .modified => .modified,
        .location => .location,
        .size => .size,
    };
}

pub fn visible(self: *const App) bool {
    return self.search_visible and search.supportsFilters(self);
}

const Chip = struct { kind: Kind, box: Rect, close: ?Rect = null };
pub const Header = struct {
    scope: Rect,
    name: Rect,
    funnel: Rect,
    chips: [3]Chip = undefined,
    count: usize = 0,
    extra: i32 = 0,

    fn rows(geo: *const Header) []const Chip {
        return geo.chips[0..geo.count];
    }

    fn rect(geo: *const Header, target: Control) ?Rect {
        return switch (target) {
            .funnel => geo.funnel,
            .scope => geo.scope,
            else => for (geo.rows()) |row| {
                if (control(row.kind) == target) break row.box;
            } else null,
        };
    }
};

fn headerGeometry(box: Rect, kinds: []const Kind) Header {
    const scope = header.searchControl(box);
    const funnel: Rect = .{ .x = box.x + box.w - inset - 24, .y = scope.y, .w = 24, .h = 24 };
    const start = header.fieldContent(box).x;
    const finish = funnel.x - gap;
    const count: f64 = @floatFromInt(kinds.len);
    const available = finish - start - name_min;
    const wide = available >= count * (chip_full + gap);
    const wrap = available < count * (chip_min + gap);
    const chip_w: f64 = if (wide) chip_full else chip_min;
    const chip_x = if (wrap) box.x + inset else finish - count * (chip_w + gap);
    var result: Header = .{
        .scope = scope,
        .name = .{ .x = start, .y = box.y, .w = @max(0, (if (wrap) finish else chip_x) - start), .h = box.h },
        .funnel = funnel,
        .extra = if (wrap) strip_h else 0,
        .count = kinds.len,
    };
    for (kinds, 0..) |kind, i| {
        const x = chip_x + @as(f64, @floatFromInt(i)) * (chip_w + gap);
        const y = if (wrap) @as(f64, @floatFromInt(header.nav_height)) - 2 else scope.y;
        result.chips[i] = .{
            .kind = kind,
            .box = .{ .x = x, .y = y, .w = chip_w, .h = 24 },
            .close = if (wide) .{ .x = x + 25, .y = y, .w = chip_w - 25, .h = 24 } else null,
        };
    }
    return result;
}

pub fn geometry(self: *const App) ?Header {
    if (!visible(self)) return null;
    return headerGeometry(header.field(self.w, self.trashRelation() == .root), self.search_filters.kinds());
}

fn controlHit(geo: *const Header, x: f64, y: f64) ?Control {
    if (geo.scope.contains(x, y)) return .scope;
    if (geo.funnel.contains(x, y)) return .funnel;
    for (geo.rows()) |row| if (row.box.contains(x, y)) return control(row.kind);
    return null;
}

fn clearPreedit(self: *App) void {
    self.preedit.clearRetainingCapacity();
    self.preedit_editor = null;
    self.ime_reset_requested = true;
    self.text_dragging = false;
    self.edit_revision +%= 1;
}

/// Reset transient control focus and the draft together when a search view
/// is retired. This deliberately does not change the committed filter model.
pub fn dismiss(self: *App) void {
    if (self.search_filter_ui.popup != null or self.search_filter_ui.selected != null) clearPreedit(self);
    self.search_filter_ui.deinit(self.allocator);
}

pub fn clear(self: *App) void {
    dismiss(self);
    self.search_filters.deinit(self.allocator);
}
fn focusControl(self: *App, which: ?Control) void {
    self.focus = .search;
    clearPreedit(self);
    self.search_filter_ui.selected = which;
    self.invalidate();
}

pub fn focusName(self: *App) void {
    if (self.search_filter_ui.selected != null) focusControl(self, null);
}

pub fn hasControlFocus(self: *const App) bool {
    return visible(self) and self.focus == .search and self.search_filter_ui.selected != null;
}

pub fn popupOpen(self: *const App) bool {
    return visible(self) and self.search_filter_ui.popup != null;
}

fn close(self: *App) void {
    const popup = self.search_filter_ui.popup orelse return;
    self.search_filter_ui.popup = null;
    var opener = popup.opener;
    if (filterKind(opener)) |kind| if (!self.search_filters.has(kind)) {
        opener = .funnel;
    };
    focusControl(self, opener);
}

fn picker(self: *App) void {
    focusControl(self, .funnel);
    self.search_filter_ui.popup = .{ .kind = .picker, .opener = .funnel, .focus = .pick_modified };
}

fn setDraft(self: *App, i: usize, text: []const u8) void {
    self.search_filter_ui.edit[i].set(self.allocator, text) catch {};
}

fn formatDate(self: *App, i: usize, date: ?filters.CivilDate) void {
    var buf: [24]u8 = undefined;
    const text = if (date) |d| std.fmt.bufPrint(&buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{ d.year, d.month, d.day }) catch "" else "";
    setDraft(self, i, text);
}

fn formatSize(self: *App, i: usize, bound: ?u64, popup: *Popup) void {
    var buf: [32]u8 = undefined;
    const bytes = bound orelse return;
    var n = std.meta.tags(Unit).len;
    while (n > 0) {
        n -= 1;
        const unit = std.meta.tags(Unit)[n];
        if (bytes == 0 or bytes % unit.amount() != 0) continue;
        popup.units[i] = unit;
        setDraft(self, i, std.fmt.bufPrint(&buf, "{d}", .{bytes / unit.amount()}) catch "");
        return;
    }
    popup.units[i] = .bytes;
    setDraft(self, i, "0");
}

fn openEditor(self: *App, kind: Kind, opener: Control) void {
    focusControl(self, opener);
    setDraft(self, 0, "");
    setDraft(self, 1, "");
    var popup: Popup = .{
        .kind = switch (kind) {
            .modified => .modified,
            .location => .location,
            .size => .size,
        },
        .opener = opener,
        .focus = switch (kind) {
            .modified => .days_7,
            .location => .path,
            .size => .min,
        },
    };
    switch (kind) {
        .modified => if (self.search_filters.modified) |value| {
            popup.days = value.days;
            popup.focus = switch (value.days orelse 0) {
                1 => .days_1,
                7 => .days_7,
                30 => .days_30,
                else => .from,
            };
            formatDate(self, 0, value.from);
            formatDate(self, 1, value.to);
        },
        .location => {
            setDraft(self, 0, self.search_filters.location orelse self.history.current);
            self.search_filter_ui.edit[0].select_all = true;
        },
        .size => if (self.search_filters.size) |value| {
            formatSize(self, 0, value.min_bytes, &popup);
            formatSize(self, 1, value.max_bytes, &popup);
        },
    }
    self.search_filter_ui.popup = popup;
}

fn remove(self: *App, kind: Kind) void {
    self.search_filters.remove(self.allocator, kind);
    focusControl(self, .funnel);
    search.filtersChanged(self);
}

fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\r\n");
}

fn parseSize(text: []const u8, unit: Unit) error{Invalid}!u64 {
    // Integer values in explicit IEC units. No rounding or silent overflow.
    if (text.len == 0) return error.Invalid;
    for (text) |ch| if (!std.ascii.isDigit(ch)) return error.Invalid;
    const number = std.fmt.parseInt(u64, text, 10) catch return error.Invalid;
    return std.math.mul(u64, number, unit.amount()) catch error.Invalid;
}

fn selectedFolder(self: *const App) ?[]const u8 {
    const i = self.focused_index orelse return null;
    if (i >= self.items.items.len) return null;
    const item = self.items.items[i];
    return if (item.is_dir and !item.missing and std.fs.path.isAbsolute(item.path)) item.path else null;
}

fn apply(self: *App) bool {
    const popup = self.search_filter_ui.popup.?;
    const a = trim(self.search_filter_ui.edit[0].text.items);
    const b = trim(self.search_filter_ui.edit[1].text.items);
    const changed = switch (popup.kind) {
        .picker => return false,
        .modified => blk: {
            const value: filters.Modified = if (popup.days) |days| .{ .days = days } else date: {
                const from = if (a.len == 0) null else filters.CivilDate.parse(a) orelse return false;
                const to = if (b.len == 0) null else filters.CivilDate.parse(b) orelse return false;
                if (from == null and to == null) return false;
                if (from != null and to != null and dateNumber(from.?) > dateNumber(to.?)) return false;
                break :date .{ .from = from, .to = to };
            };
            if (std.meta.eql(@as(?filters.Modified, value), self.search_filters.modified)) break :blk false;
            self.search_filters.putModified(value);
            break :blk true;
        },
        .location => blk: {
            if (!std.fs.path.isAbsolute(a) or std.mem.indexOfScalar(u8, a, 0) != null) return false;
            if (self.search_filters.location) |path| if (std.mem.eql(u8, a, path)) break :blk false;
            self.search_filters.putLocation(self.allocator, a) catch return false;
            break :blk true;
        },
        .size => blk: {
            const min = if (a.len == 0) null else parseSize(a, popup.units[0]) catch return false;
            const max = if (b.len == 0) null else parseSize(b, popup.units[1]) catch return false;
            if (min == null and max == null or min != null and max != null and min.? > max.?) return false;
            const value: filters.Size = .{ .min_bytes = min, .max_bytes = max };
            if (std.meta.eql(@as(?filters.Size, value), self.search_filters.size)) break :blk false;
            self.search_filters.putSize(value);
            break :blk true;
        },
    };
    close(self);
    if (changed) search.filtersChanged(self);
    return true;
}

fn dateNumber(date: filters.CivilDate) i32 {
    return date.year * 10_000 + @as(i32, date.month) * 100 + date.day;
}

const UnitStep = enum { up, down };

fn activate(self: *App, key: Key, unit_step: UnitStep) void {
    if (self.search_filter_ui.popup == null) return;
    const state = &self.search_filter_ui.popup.?;
    state.invalid = false;
    switch (key) {
        .pick_modified => openEditor(self, .modified, .funnel),
        .pick_location => openEditor(self, .location, .funnel),
        .pick_size => openEditor(self, .size, .funnel),
        .current_path => setDraft(self, 0, self.history.current),
        .selected_path => if (selectedFolder(self)) |path| setDraft(self, 0, path),
        .days_1 => state.days = 1,
        .days_7 => state.days = 7,
        .days_30 => state.days = 30,
        .custom_range => {
            state.days = null;
            state.focus = .from;
        },
        .min_unit, .max_unit => {
            const i: usize = if (key == .min_unit) 0 else 1;
            const units = std.meta.tags(Unit);
            const offset: usize = if (unit_step == .up) 1 else units.len - 1;
            state.units[i] = units[(@intFromEnum(state.units[i]) + offset) % units.len];
        },
        .cancel => close(self),
        .remove => if (editingKind(state.kind)) |kind| {
            close(self);
            remove(self, kind);
        },
        .apply => if (!apply(self)) {
            self.search_filter_ui.popup.?.invalid = true;
        },
        else => {},
    }
    self.invalidate();
}

fn index(key: Key) ?usize {
    return switch (key) {
        .path, .from, .min => 0,
        .to, .max => 1,
        else => null,
    };
}

pub fn activeEditor(self: *App) ?*Editor {
    if (!popupOpen(self)) return null;
    const popup = self.search_filter_ui.popup.?;
    return if (index(popup.focus)) |i| &self.search_filter_ui.edit[i] else null;
}

const Widget = struct {
    key: Key,
    box: Rect,
    label: []const u8 = "",
    icon: ?ui.layout.IconId = null,
    selected: bool = false,
};

const PopupLayout = struct {
    box: Rect,
    entries: [12]Widget = undefined,
    count: usize = 0,
    fn widgets(geo: *const PopupLayout) []const Widget {
        return geo.entries[0..geo.count];
    }
    fn add(geo: *PopupLayout, key: Key, x: f64, y: f64, w: f64, label: []const u8) void {
        geo.entries[geo.count] = .{
            .key = key,
            .box = .{ .x = geo.box.x + x, .y = geo.box.y + y, .w = w, .h = button_h },
            .label = label,
        };
        geo.count += 1;
    }
};

fn popupLayout(self: *const App, popup: Popup) ?PopupLayout {
    const geo = geometry(self) orelse return null;
    const anchor = geo.rect(popup.opener) orelse geo.funnel;
    const width: f64 = if (popup.kind == .picker) 210 else @min(342, @as(f64, @floatFromInt(self.w - 16)));
    const height: f64 = switch (popup.kind) {
        .picker => 100,
        .modified => if (popup.days == null) 190 else 126,
        .size => 174,
        .location => if (selectedFolder(self) != null) 181 else 153,
    };
    const x = std.math.clamp(anchor.x + anchor.w - width, 8, @max(8, @as(f64, @floatFromInt(self.w)) - width - 8));
    const y = @max(4, @min(anchor.y + anchor.h + popup_gap, @as(f64, @floatFromInt(self.h)) - height - 4));
    var result: PopupLayout = .{ .box = .{ .x = x, .y = y, .w = width, .h = height } };
    const inner_w = width - 24;
    if (popup.kind == .picker) {
        for ([_]Key{ .pick_modified, .pick_location, .pick_size }, std.meta.tags(Kind), 0..) |key, kind, i| {
            result.add(key, 12, 6 + @as(f64, @floatFromInt(i)) * 30, inner_w, title(kind));
            result.entries[i].icon = iconFor(kind);
        }
        return result;
    }
    switch (popup.kind) {
        .picker => unreachable,
        .modified => {
            const segment = (inner_w - 3 * gap) / 4;
            const keys = [_]Key{ .days_1, .days_7, .days_30, .custom_range };
            const labels = [_][]const u8{ tr("Last day"), tr("Last 7 days"), tr("Last 30 days"), tr("Custom") };
            for (keys, labels, 0..) |key, label, i| {
                result.add(key, 12 + @as(f64, @floatFromInt(i)) * (segment + gap), 33, segment, label);
                result.entries[result.count - 1].selected = popup.days == ([_]?u16{ 1, 7, 30, null })[i];
            }
            if (popup.days == null) {
                const half = (inner_w - 8) / 2;
                result.add(.from, 12, 92, half, "YYYY-MM-DD");
                result.add(.to, 20 + half, 92, half, "YYYY-MM-DD");
            }
        },
        .location => {
            result.add(.path, 12, 50, inner_w, tr("Absolute folder path"));
            result.add(.current_path, 12, 80, inner_w, tr("Use current folder"));
            if (selectedFolder(self) != null)
                result.add(.selected_path, 12, 110, inner_w, tr("Use selected folder"));
        },
        .size => {
            const text_w = inner_w - 64;
            result.add(.min, 12, 53, text_w, tr("No minimum"));
            result.add(.min_unit, 18 + text_w, 53, 58, popup.units[0].label());
            result.add(.max, 12, 101, text_w, tr("No maximum"));
            result.add(.max_unit, 18 + text_w, 101, 58, popup.units[1].label());
        },
    }
    if (self.search_filters.has(editingKind(popup.kind).?))
        result.add(.remove, 12, height - 34, 108, tr("Remove filter"));
    result.add(.cancel, width - 158, height - 34, 68, tr("Cancel"));
    result.add(.apply, width - 82, height - 34, 70, tr("Apply"));
    return result;
}

pub fn editorRect(self: *App) ?Rect {
    if (activeEditor(self) == null) return null;
    const popup = self.search_filter_ui.popup.?;
    const geo = popupLayout(self, popup) orelse return null;
    for (geo.widgets()) |widget| if (widget.key == popup.focus) return widget.box;
    return null;
}

fn popupHit(geo: *const PopupLayout, x: f64, y: f64) ?Widget {
    for (geo.widgets()) |widget| if (widget.box.contains(x, y)) return widget;
    return null;
}

pub fn button(self: *App, code: u32, pressed: bool) bool {
    const geo = geometry(self) orelse return false;
    if (self.dialog != null or self.menu != null) return false;
    const x = self.mouse_x;
    const y = self.mouse_y;
    if (self.search_filter_ui.popup) |popup| {
        if (!pressed) return true;
        const layout = popupLayout(self, popup) orelse return true;
        if (!layout.box.contains(x, y)) {
            close(self);
            return true;
        }
        if (popupHit(&layout, x, y)) |widget| {
            const reverse_unit = code == right_button and (widget.key == .min_unit or widget.key == .max_unit);
            if (code != left_button and !reverse_unit) return true;
            if (popup.focus != widget.key) clearPreedit(self);
            self.search_filter_ui.popup.?.focus = widget.key;
            if (index(widget.key) != null) {
                @import("app_paint.zig").pressDialogEditor(self, x, y);
                self.invalidate();
            } else activate(self, widget.key, if (reverse_unit) .down else .up);
        }
        return true;
    }
    const which = controlHit(&geo, x, y) orelse return false;
    if (which == .scope or !pressed or (code != left_button and code != middle_button)) return false;
    self.cancelDrag();
    self.cancelWheel();
    if (which == .funnel) {
        if (code == left_button) picker(self);
        return true;
    }
    const kind = filterKind(which).?;
    for (geo.rows()) |chip| {
        if (chip.kind != kind) continue;
        if (code == middle_button or (chip.close != null and chip.close.?.contains(x, y)))
            remove(self, kind)
        else
            openEditor(self, kind, which);
        return true;
    }
    return false;
}

fn controls(self: *const App, buf: *[6]?Control) []const ?Control {
    buf[0] = .scope;
    buf[1] = null; // Name/query editor, between scope and the chips.
    var i: usize = 2;
    for (self.search_filters.kinds()) |kind| {
        buf[i] = control(kind);
        i += 1;
    }
    buf[i] = .funnel;
    return buf[0 .. i + 1];
}

pub fn handleKey(self: *App, sym: u32, utf8: []const u8) bool {
    if (!visible(self) or self.dialog != null or self.menu != null) return false;
    const tab = !self.ctrl and !self.alt and (sym == c.XKB_KEY_Tab or sym == c.XKB_KEY_ISO_Left_Tab);
    const backward = self.shift or sym == c.XKB_KEY_ISO_Left_Tab or sym == c.XKB_KEY_Up;
    if (self.search_filter_ui.popup) |popup| {
        if (sym == c.XKB_KEY_Escape) {
            close(self);
        } else if (tab or (popup.kind == .picker and (sym == c.XKB_KEY_Down or sym == c.XKB_KEY_Up))) {
            const geo = popupLayout(self, popup) orelse return true;
            const items = geo.widgets();
            for (items, 0..) |widget, i| if (widget.key == popup.focus) {
                clearPreedit(self);
                self.search_filter_ui.popup.?.focus = items[(i + (if (backward) items.len - 1 else @as(usize, 1))) % items.len].key;
                break;
            };
            self.invalidate();
        } else if (sym == c.XKB_KEY_Return or sym == c.XKB_KEY_KP_Enter) {
            activate(self, if (index(popup.focus) == null) popup.focus else .apply, .up);
        } else if (activeEditor(self)) |edit| {
            self.search_filter_ui.popup.?.invalid = false;
            self.editKey(edit, sym, utf8);
        } else if (sym == c.XKB_KEY_space) {
            activate(self, popup.focus, .up);
        }
        return true;
    }
    if (self.focus != .search) return false;
    if (tab) {
        var buf: [6]?Control = undefined;
        const options = controls(self, &buf);
        const i = std.mem.indexOfScalar(?Control, options, self.search_filter_ui.selected) orelse 1;
        if (!backward and i == options.len - 1) {
            focusName(self);
            return false; // Existing Tab transfers from search to the result list.
        }
        focusControl(self, options[(i + (if (backward) options.len - 1 else @as(usize, 1))) % options.len]);
        return true;
    }
    const which = self.search_filter_ui.selected orelse return false;
    if (sym == c.XKB_KEY_Escape or (self.ctrl and (sym == c.XKB_KEY_l or sym == c.XKB_KEY_L or sym == c.XKB_KEY_f or sym == c.XKB_KEY_F))) {
        focusName(self);
        return false;
    }
    if (sym == c.XKB_KEY_Delete) {
        if (filterKind(which)) |kind| remove(self, kind);
        return true;
    }
    if (sym == c.XKB_KEY_Return or sym == c.XKB_KEY_KP_Enter or sym == c.XKB_KEY_space) {
        switch (which) {
            .scope => self.openSearchScopeMenu(),
            .funnel => picker(self),
            else => openEditor(self, filterKind(which).?, which),
        }
        return true;
    }
    if (utf8.len > 0 and !self.ctrl and !self.alt) {
        focusName(self);
        return false;
    }
    return true;
}

pub fn cursor(self: *App, x: f64, y: f64) ?[*:0]const u8 {
    const geo = geometry(self) orelse return null;
    if (self.dialog != null or self.menu != null) return null;
    if (self.search_filter_ui.popup) |popup| {
        const layout = popupLayout(self, popup) orelse return "default";
        const widget = popupHit(&layout, x, y) orelse return "default";
        return if (index(widget.key) == null) "pointer" else "text";
    }
    return if (controlHit(&geo, x, y) != null) "pointer" else null;
}

pub fn motion(self: *App, old_x: f64, old_y: f64) void {
    const geo = geometry(self) orelse return;
    if (self.dialog != null or self.menu != null) return;
    if (self.search_filter_ui.popup) |popup| {
        const layout = popupLayout(self, popup) orelse return;
        if (popupHit(&layout, old_x, old_y) != null or popupHit(&layout, self.mouse_x, self.mouse_y) != null) self.invalidate();
    } else {
        const old = controlHit(&geo, old_x, old_y);
        const next = controlHit(&geo, self.mouse_x, self.mouse_y);
        if (old != next or (next != null and next.? != .scope)) self.invalidate();
    }
}

fn paintButton(self: *App, cr: *c.cairo_t, box: Rect, opts: buttons.Options, selected: bool, focused: bool) void {
    var layer = cairo.Layer.beginVisible(cr, box.ui()) orelse return;
    defer layer.finish();
    const hover = self.dialog == null and self.menu == null and box.contains(self.mouse_x, self.mouse_y);
    buttons.paint(&layer.renderer, layer.local(), opts, .{
        .pointer = if (hover) .hover else .idle,
        .selected = selected or focused,
    });
}

pub fn paintControls(self: *App, cr: *c.cairo_t) void {
    const geo = geometry(self) orelse return;
    const focused = if (hasControlFocus(self)) self.search_filter_ui.selected else null;
    paintButton(self, cr, geo.scope, .{ .variant = .ghost, .leading_icon = .search, .trailing_icon = .chevron_down, .label = "", .size = .sm, .font_size = 12, .icon_gap = 6, .alignment = .left, .horizontal_padding = 4 }, false, focused == .scope);
    paintButton(self, cr, geo.funnel, .{ .variant = .ghost, .icon = .filter, .label = tr("Add search filter"), .icon_scale = 0.58 }, false, focused == .funnel);
    for (geo.rows()) |chip| {
        var buf: [4096]u8 = undefined;
        const label = self.search_filters.tooltip(chip.kind, &buf) orelse title(chip.kind);
        var body = chip.box;
        if (chip.close != null) body.w = 25;
        paintButton(self, cr, body, .{ .icon = iconFor(chip.kind), .label = label, .icon_scale = 0.6 }, true, focused == control(chip.kind));
        if (chip.close) |box| paintButton(self, cr, box, .{ .variant = .ghost, .icon = .close, .label = tr("Remove filter"), .icon_scale = 0.51 }, false, false);
    }
}

fn tooltipMeasure(cr: *c.cairo_t, line: []const u8) f64 {
    return cairo.measureText(cr, line, cairo.textSize(), false);
}

fn paintTooltip(self: *App, cr: *c.cairo_t, geo: *const Header) void {
    const hovered = controlHit(geo, self.mouse_x, self.mouse_y);
    const target = (if (hovered != .scope) hovered else null) orelse
        (if (hasControlFocus(self)) self.search_filter_ui.selected orelse return else return);
    if (target == .scope) return;
    const anchor = geo.rect(target) orelse return;
    var buf: [4096]u8 = undefined;
    const label = if (filterKind(target)) |kind| self.search_filters.tooltip(kind, &buf) orelse title(kind) else tr("Add search filter");
    const width: f64 = @floatFromInt(self.w);
    const max_line = @max(50, width - 36);
    var storage: [32][]const u8 = undefined;
    const lines = tooltip.wrap(label, max_line, &storage, cr, tooltipMeasure);
    const height: f64 = tooltip.height(lines.len);
    var line_w: f64 = 0;
    for (lines) |line| line_w = @max(line_w, tooltipMeasure(cr, line));
    const w: f64 = @min(width - 16, tooltip.width(@floatCast(line_w)));
    const box: Rect = .{
        .x = std.math.clamp(anchor.x, 8, @max(8, width - w - 8)),
        .y = anchor.y + anchor.h + 4,
        .w = w,
        .h = height,
    };
    const style = tooltip.look(ui.theme.global.app_toolbar, ui.theme.global.window_fg, ui.theme.shellPalette().accent, false);
    cairo.drawTooltip(cr, box.ui(), lines, style);
}

fn labelAt(cr: *c.cairo_t, text: []const u8, x: f64, baseline: f64, size: f64, color: [4]f32) void {
    cairo.setSource(cr, color);
    cairo.drawText(cr, text, x, baseline, size, false);
}

pub fn paintPopup(self: *App, cr: *c.cairo_t) void {
    const geo = geometry(self) orelse return;
    if (self.menu != null or self.dialog != null) return;
    const popup = self.search_filter_ui.popup orelse return paintTooltip(self, cr, &geo);
    const layout = popupLayout(self, popup) orelse return;
    const palette = ui.theme.shellPalette();
    if (cairo.Layer.beginVisible(cr, layout.box.ui())) |started| {
        var layer = started;
        const box = layer.local();
        var background = ui.theme.global.app_toolbar;
        background[3] = 1;
        layer.renderer.fillRect(box.x, box.y, box.w, box.h, .{
            .radius = 8,
            .color = background,
            .border_width = 1,
            .border_color = palette.accent,
        });
        layer.finish();
    }
    const left = layout.box.x + 12;
    const top = layout.box.y;
    if (editingKind(popup.kind)) |kind|
        labelAt(cr, title(kind), left, top + 22, 14, palette.fg);
    switch (popup.kind) {
        .modified => if (popup.days == null) {
            labelAt(cr, tr("From"), left, top + 86, 12, palette.fg);
            labelAt(cr, tr("To"), left + (layout.box.w - 24 + 8) / 2, top + 86, 12, palette.fg);
        },
        .location => labelAt(cr, tr("Folder path"), left, top + 44, 12, palette.fg),
        .size => {
            labelAt(cr, tr("At least"), left, top + 47, 12, palette.fg);
            labelAt(cr, tr("At most"), left, top + 95, 12, palette.fg);
        },
        .picker => {},
    }
    if (popup.invalid) labelAt(cr, tr("Check the filter value"), left, top + layout.box.h - 40, 12, ui.theme.global.file_broken);
    for (layout.widgets()) |widget| {
        if (index(widget.key)) |i| {
            const edit = &self.search_filter_ui.edit[i];
            field.draw(cr, edit, widget.box, .{
                .font_size = 13,
                .focused = popup.focus == widget.key,
                .trace_phase = if (popup.focus == widget.key) self.field_trace_phase else null,
                .hint = widget.label,
                .preedit = if (self.preedit_editor == edit) self.preedit.items else "",
            });
        } else {
            paintButton(self, cr, widget.box, .{
                .variant = if (widget.key == .apply) .primary else if (popup.kind == .picker) .ghost else .secondary,
                .label = widget.label,
                .leading_icon = widget.icon,
                .alignment = if (popup.kind == .picker) .left else .center,
                .font_size = 12,
            }, widget.selected, popup.focus == widget.key);
        }
    }
}

test "search filter header protects the query width and preserves chip order across wrap" {
    const kinds = [_]Kind{ .modified, .location, .size };
    for ([_]f64{ 186, 222, 274, 350 }) |width| {
        const base: Rect = .{ .x = 100, .y = 6, .w = width, .h = 30 };
        const geo = headerGeometry(base, &kinds);
        try std.testing.expect(geo.name.w >= name_min);
        try std.testing.expectEqual(base.x + base.w - inset, geo.funnel.x + geo.funnel.w);
        try std.testing.expect((geo.extra != 0) == (width < 153 + 3 * (chip_min + gap)));
        for (geo.rows(), kinds) |chip, kind| {
            try std.testing.expectEqual(kind, chip.kind);
            try std.testing.expectEqual(control(kind), controlHit(&geo, chip.box.x + 5, chip.box.y + 5).?);
            try std.testing.expect(chip.box.w >= chip_min);
        }
    }
}

test "search filter size units do not round or overflow" {
    try std.testing.expectEqual(@as(u64, 1_073_741_824), try parseSize("1", .gib));
    try std.testing.expectEqual(@as(u64, 17), try parseSize("17", .bytes));
    try std.testing.expectError(error.Invalid, parseSize("18446744073709551615", .kib));
    try std.testing.expectError(error.Invalid, parseSize("-1", .mib));
    try std.testing.expectError(error.Invalid, parseSize("1.5", .mib));
}

fn testPress(window: *App, box: Rect, code: u32) void {
    window.mouse_x = box.x + box.w / 2;
    window.mouse_y = box.y + box.h / 2;
    window.handleButton(code, true);
    window.handleButton(code, false);
}

fn testWidget(window: *App, target: Key) ?Rect {
    const popup = window.search_filter_ui.popup orelse return null;
    const layout = popupLayout(window, popup) orelse return null;
    for (layout.widgets()) |widget| if (widget.key == target) return widget.box;
    return null;
}

test "search filter draft Escape keeps the committed chip and restores focus" {
    var window = try @import("app_tests.zig").testApp();
    defer window.deinit();
    window.w = 630;
    window.h = 460;
    window.ctrl = true;
    window.handleKey(c.XKB_KEY_f, "");
    window.ctrl = false;
    try std.testing.expectEqual(window.activeEditor().?, &window.search);

    // Tab moves to the funnel. Enter opens the picker; the first row is Modified.
    window.handleKey(c.XKB_KEY_Tab, "");
    try std.testing.expectEqual(@as(?Control, .funnel), window.search_filter_ui.selected);
    window.handleKey(c.XKB_KEY_Return, "");
    try std.testing.expectEqual(PanelKind.picker, window.search_filter_ui.popup.?.kind);
    window.handleKey(c.XKB_KEY_Return, "");
    try std.testing.expectEqual(PanelKind.modified, window.search_filter_ui.popup.?.kind);
    try std.testing.expect(!window.search_filters.hasAny());
    testPress(&window, testWidget(&window, .days_30).?, left_button);
    testPress(&window, testWidget(&window, .apply).?, left_button);
    try std.testing.expectEqual(@as(?u16, 30), window.search_filters.modified.?.days);

    const geo = geometry(&window).?;
    testPress(&window, geo.rows()[0].box, left_button);
    testPress(&window, testWidget(&window, .days_1).?, left_button);
    window.handleKey(c.XKB_KEY_Escape, "");
    try std.testing.expectEqual(@as(?u16, 30), window.search_filters.modified.?.days);
    try std.testing.expectEqual(@as(?Control, .modified), window.search_filter_ui.selected);
    try std.testing.expect(window.search_filter_ui.popup == null);
    window.handleKey(c.XKB_KEY_Delete, "");
    try std.testing.expect(!window.search_filters.hasAny());
    try std.testing.expectEqual(@as(?Control, .funnel), window.search_filter_ui.selected);
}

test "search filter chips remain reachable when wrapped and preserve other filters on removal" {
    var window = try @import("app_tests.zig").testApp();
    defer window.deinit();
    window.w = 360;
    window.h = 400;
    window.search_visible = true;
    window.focus = .search;
    window.search_filters.putModified(.{ .days = 7 });
    window.search_filters.putSize(.{ .min_bytes = 32 });
    try window.search_filters.putLocation(window.allocator, "/tmp/elsewhere");
    const geo = geometry(&window).?;
    try std.testing.expect(geo.extra != 0);
    try std.testing.expectEqual(header.nav_height + geo.extra, window.contentTop());
    try std.testing.expectEqual(Kind.size, geo.rows()[1].kind);
    testPress(&window, geo.rows()[1].box, middle_button);
    try std.testing.expectEqualSlices(Kind, &.{ .modified, .location }, window.search_filters.kinds());

    // Confirm a chooser does not expose or dispatch the Files-only controls.
    const next = geometry(&window).?;
    window.chooser = .{ .mode = .open };
    try std.testing.expect(geometry(&window) == null);
    try std.testing.expectEqual(header.nav_height, window.contentTop());
    window.mouse_x = next.funnel.x;
    window.mouse_y = next.funnel.y;
    try std.testing.expect(!button(&window, left_button, true));
    try std.testing.expect(window.search_filter_ui.popup == null);
    window.chooser = null;
}

test "search split button stays under the pointer when entering and leaving search" {
    var window = try @import("app_tests.zig").testApp();
    defer window.deinit();
    window.w = 630;
    window.h = 460;
    const search_button = header.rect(window.w, window.trashContext(), .search);
    const magnifier: Rect = .{ .x = search_button.x, .y = search_button.y, .w = search_button.w / 2, .h = search_button.h };
    const chevron: Rect = .{ .x = search_button.x + magnifier.w, .y = search_button.y, .w = magnifier.w, .h = search_button.h };

    testPress(&window, chevron, left_button);
    try std.testing.expectEqual(@as(?@import("app_model.zig").MenuKind, .search_scope), window.menu);
    try std.testing.expect(!window.search_visible);
    window.dismissMenu();
    testPress(&window, magnifier, left_button);
    try std.testing.expect(window.search_visible);
    const active = geometry(&window).?;
    try std.testing.expectEqual(search_button, active.scope);
    try std.testing.expect(active.name.x > search_button.x + search_button.w);
    testPress(&window, magnifier, left_button);
    try std.testing.expect(!window.search_visible);
}

test "search filter Size units step up with left click and down with right click" {
    var window = try @import("app_tests.zig").testApp();
    defer window.deinit();
    window.w = 630;
    window.h = 460;
    window.search_visible = true;
    window.focus = .search;
    openEditor(&window, .size, .funnel);
    setDraft(&window, 0, "12");
    const min_unit = testWidget(&window, .min_unit).?;
    const max_unit = testWidget(&window, .max_unit).?;
    try std.testing.expectEqual([2]Unit{ .mib, .mib }, window.search_filter_ui.popup.?.units);
    testPress(&window, min_unit, left_button);
    testPress(&window, max_unit, right_button);
    try std.testing.expectEqual([2]Unit{ .gib, .kib }, window.search_filter_ui.popup.?.units);
    testPress(&window, min_unit, right_button);
    testPress(&window, min_unit, right_button);
    try std.testing.expectEqual([2]Unit{ .kib, .kib }, window.search_filter_ui.popup.?.units);
    testPress(&window, max_unit, right_button);
    testPress(&window, max_unit, right_button);
    try std.testing.expectEqual([2]Unit{ .kib, .tib }, window.search_filter_ui.popup.?.units);
    testPress(&window, max_unit, left_button);
    try std.testing.expectEqual([2]Unit{ .kib, .bytes }, window.search_filter_ui.popup.?.units);
    testPress(&window, testWidget(&window, .apply).?, right_button);
    try std.testing.expect(window.search_filter_ui.popup != null);
    try std.testing.expectEqualStrings("12", window.search_filter_ui.edit[0].text.items);
    try std.testing.expect(!window.search_filters.hasAny());
}
