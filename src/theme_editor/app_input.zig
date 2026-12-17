//! The theme editor's pointer and keyboard input, and the callbacks of its
//! own widgets. Methods of `App` (`app.zig`).
const std = @import("std");
const ui = @import("ui");
const i18n = @import("i18n");
const c = @import("c_gfx");
const theme_pack = @import("config").theme_pack;
const cairo = ui.cairo;
const theme = ui.theme;
const catalogue = ui.theme_catalogue;
const W = ui.layout.Widget;
const tr = i18n.tr;
const packs = @import("packs.zig");
const material = @import("material.zig");
const items = @import("items.zig");
const toml_view = @import("toml_view.zig");
const preview_session = @import("preview_session.zig");
const pages = @import("../widget_factory/pages.zig");
const gallery = @import("../widget_factory/gallery.zig");
const app = @import("app.zig");
const App = app.App;
const Tab = app.Tab;
const Prompt = app.Prompt;
const Action = app.Action;
const a = app.a;
const bar_height = app.bar_height;
const tabs_height = app.tabs_height;
const prompt_height = app.prompt_height;
const margin = app.margin;
const panel_share = app.panel_share;
const preview_delay_ms = app.preview_delay_ms;

pub fn cancelDrag(self: *App) void {
    self.px = -1;
    self.py = -1;
    self.chrome.pressed = null;
    self.panel.dispatcher.pressed = null;
    self.preview_input.pressed = null;
    self.chrome.pointerLeave(&self.chrome_root);
    self.panel.dispatcher.pointerLeave(&self.panel.root);
    if (self.preview_page) |page| self.preview_input.pointerLeave(&page.live_root);
    self.dirty = true;
}

pub fn pointerLeave(self: *App) void {
    self.cancelDrag();
}

pub fn cursorName(self: *App) [*:0]const u8 {
    if (self.tab == .toml and self.toml.contains(self.px, self.py)) return "text";
    if (self.picker) |pick| if (pick.box.contains(self.px, self.py)) return if (self.picker_input.overText()) "text" else "default";
    for ([_]*ui.input.Dispatcher{ &self.chrome, &self.panel.dispatcher, &self.preview_input }) |dispatcher| {
        if (dispatcher.overText()) return "text";
        if (dispatcher.hovered != null) return "pointer";
    }
    return "default";
}

pub fn handleMotion(self: *App, x: f64, y: f64) void {
    self.ensure();
    self.px = @floatCast(x);
    self.py = @floatCast(y);
    if (self.dial_drag) {
        self.turnDial(self.px, self.py);
        return self.afterInput();
    }
    if (self.pickerMotion()) {
        // Nothing under the popup is hovered.
        self.panel.dispatcher.pointerLeave(&self.panel.root);
        return self.afterInput();
    }
    if (self.tab == .toml) self.toml.drag(self.px, self.py);
    self.chrome.pointerMotion(&self.chrome_root, self.px, self.py);
    const dragging = self.panel.dispatcher.pressed != null or self.panel.dispatcher.slider_drag != null;
    const covered = self.chromeListOpen();
    if (self.tab != .toml and !covered and (self.inPanel(self.px, self.py) or dragging))
        self.panel.dispatcher.pointerMotion(&self.panel.root, self.px, self.py)
    else
        self.panel.dispatcher.pointerLeave(&self.panel.root);
    if (self.preview_page) |page| {
        if ((!covered and self.inPreview(self.px, self.py)) or self.preview_input.pressed != null or self.preview_input.slider_drag != null)
            self.preview_input.pointerMotion(&page.live_root, self.px, self.py)
        else
            self.preview_input.pointerLeave(&page.live_root);
    }
    self.afterInput();
}

pub fn handleButton(self: *App, code: u32, pressed: bool) void {
    self.ensure();
    if (code != 0x110) return;
    if (self.pickerButton(pressed)) return self.afterInput();
    // An open list of the toolbar (the scheme picker) lies over the panel:
    // its clicks are the toolbar's alone.
    const toolbar = self.chromeHit() or self.chromeListOpen();
    const in_toml = !toolbar and self.tab == .toml and self.toml.contains(self.px, self.py);
    if (pressed) {
        self.toml.focused = in_toml;
        if (in_toml) self.toml.click(self.px, self.py, self.shift);
        if (!toolbar and self.tab == .material and self.onDial(self.px, self.py)) {
            self.dial_drag = true;
            self.turnDial(self.px, self.py);
            return self.afterInput();
        }
        self.chrome.pointerButtonDown(&self.chrome_root, self.px, self.py);
        if (!toolbar and self.tab != .toml and self.inPanel(self.px, self.py)) self.panel.dispatcher.pointerButtonDown(&self.panel.root, self.px, self.py) else self.panel.dispatcher.focus(&self.panel.root, null);
        if (self.preview_page) |page| if (!toolbar and self.inPreview(self.px, self.py)) self.preview_input.pointerButtonDown(&page.live_root, self.px, self.py);
        // One keyboard focus at a time.
        if (self.chrome.focused != null and !toolbar) self.chrome.focus(&self.chrome_root, null);
    } else {
        self.toml.release();
        if (self.dial_drag) {
            self.dial_drag = false;
            return self.afterInput();
        }
        self.chrome.pointerButtonUp(&self.chrome_root, self.px, self.py);
        if (self.tab != .toml) self.panel.dispatcher.pointerButtonUp(&self.panel.root, self.px, self.py);
        if (self.preview_page) |page| self.preview_input.pointerButtonUp(&page.live_root, self.px, self.py);
    }
    self.afterInput();
}

pub fn chromeHit(self: *const App) bool {
    for (self.chrome_boxes.items) |box| if (self.px >= box.x and self.px < box.x + box.w and self.py >= box.y and self.py < box.y + box.h) return true;
    return false;
}

/// Whether a dropdown of the toolbar is open.
pub fn chromeListOpen(self: *const App) bool {
    for (self.chrome_widgets.items) |widget| if (widget.kind == .select and widget.kind.select.open) return true;
    return false;
}

pub fn handleAxis(self: *App, _: f64, dy: f64) void {
    self.ensure();
    const delta: f32 = @floatCast(dy);
    if (self.tab == .toml and self.toml.contains(self.px, self.py)) {
        self.toml.wheel(dy);
    } else if (self.inPreview(self.px, self.py)) {
        self.preview_scroll = @max(0, self.preview_scroll + delta);
    } else if (self.tab != .toml and self.inPanel(self.px, self.py)) {
        if (!self.panel.dispatcher.scrollWheel(&self.panel.root, self.px, self.py, delta, ui.anim.nowMs()))
            self.panel.scroll = @max(0, self.panel.scroll + delta);
    }
    self.dirty = true;
}

/// Applies what callbacks asked for, once dispatch has returned.
pub fn afterInput(self: *App) void {
    if (self.panel.edited) {
        self.panel.edited = false;
        self.draftChanged(false);
    }
    if (self.panel.pick_request) |index| {
        self.panel.pick_request = null;
        self.openPicker(index, self.panel.pick_anchor);
    }
    self.dirty = true;
}

pub fn handleKey(self: *App, sym: u32, text: []const u8) void {
    self.ensure();
    defer self.afterInput();
    if (!self.ctrl and self.pickerKey(sym, text)) return;
    // Ctrl+A selects the picker's hex text; other shortcuts stay the editor's.
    if (self.ctrl and sym == c.XKB_KEY_a and self.picker != null and self.picker_input.focused != null and self.pickerKey(sym, text)) return;
    if (self.ctrl) switch (sym) {
        c.XKB_KEY_q, c.XKB_KEY_w => return self.requestClose(),
        c.XKB_KEY_z => return if (self.shift) self.redo() else self.undo(),
        c.XKB_KEY_Z, c.XKB_KEY_y => return self.redo(),
        c.XKB_KEY_s => return self.save(),
        c.XKB_KEY_Page_Down, c.XKB_KEY_Page_Up => {
            const tabs = std.enums.values(Tab);
            const index = @backingInt(self.tab);
            self.tab = tabs[if (sym == c.XKB_KEY_Page_Down) (index + 1) % tabs.len else (index + tabs.len - 1) % tabs.len];
            self.rebuild_panel = true;
            self.rebuild_chrome = true;
            return;
        },
        else => {},
    };
    if (self.toml.focused and self.tab == .toml) {
        if (self.ctrl and sym == c.XKB_KEY_v) {
            self.paste_requested = true;
            return;
        }
        if (self.ctrl and sym == c.XKB_KEY_a) {
            self.toml.selectAll();
            return;
        }
        if (self.ctrl and sym == c.XKB_KEY_c) {
            self.clipboard_revision +%= 1;
            return;
        }
        return self.tomlKey(sym, text);
    }
    if (sym == c.XKB_KEY_Escape and self.prompt != .none) {
        self.prompt = .none;
        self.rebuild_chrome = true;
        return;
    }
    const target: struct { *ui.input.Dispatcher, *W, std.mem.Allocator } = if (self.chrome.focused != null)
        .{ &self.chrome, &self.chrome_root, self.chrome_arena.allocator() }
    else
        .{ &self.panel.dispatcher, &self.panel.root, self.panel.allocator() };
    const dispatcher = target[0];
    if (sym == c.XKB_KEY_Tab or sym == c.XKB_KEY_ISO_Left_Tab) {
        _ = dispatcher.focusNext(target[1], self.shift or sym == c.XKB_KEY_ISO_Left_Tab);
        return;
    }
    const focused = dispatcher.focused orelse return;
    if ((sym == c.XKB_KEY_Return or sym == c.XKB_KEY_KP_Enter) and focused.kind == .text_input and focused.kind.text_input.id == @backingInt(Action.prompt_name)) return self.confirmPrompt();
    if (sym == c.XKB_KEY_Escape and focused.kind != .select) return dispatcher.focus(target[1], null);
    const activate = sym == c.XKB_KEY_Return or sym == c.XKB_KEY_KP_Enter or sym == c.XKB_KEY_space;
    if (activate) switch (focused.kind) {
        .button => return ui.widgets.button.press(focused),
        .toggle => return ui.widgets.toggle.toggle(focused),
        else => {},
    };
    const key: ?ui.input.Key = switch (sym) {
        c.XKB_KEY_BackSpace => .backspace,
        c.XKB_KEY_Delete => .delete,
        c.XKB_KEY_Left => .left,
        c.XKB_KEY_Right => .right,
        c.XKB_KEY_Up => .up,
        c.XKB_KEY_Down => .down,
        c.XKB_KEY_Home => .home,
        c.XKB_KEY_End => .end,
        c.XKB_KEY_Page_Up => .page_up,
        c.XKB_KEY_Page_Down => .page_down,
        c.XKB_KEY_Escape => .escape,
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => .enter,
        else => if (self.ctrl and sym == c.XKB_KEY_a) .select_all else if (!self.ctrl and !self.alt and text.len > 0) .{ .char = text } else null,
    };
    const k = key orelse return;
    const previous = ui.input.active_dispatcher;
    defer ui.input.active_dispatcher = previous;
    ui.input.active_dispatcher = dispatcher;
    _ = dispatcher.keyEvent(target[2], k, .{ .shift = self.shift }) catch {};
}

pub fn tomlKey(self: *App, sym: u32, text: []const u8) void {
    const key: ?toml_view.View.Key = switch (sym) {
        c.XKB_KEY_BackSpace => .backspace,
        c.XKB_KEY_Delete => .delete,
        c.XKB_KEY_Left => .left,
        c.XKB_KEY_Right => .right,
        c.XKB_KEY_Up => .up,
        c.XKB_KEY_Down => .down,
        c.XKB_KEY_Home => if (self.ctrl) .doc_start else .home,
        c.XKB_KEY_End => if (self.ctrl) .doc_end else .end,
        c.XKB_KEY_Page_Up => .page_up,
        c.XKB_KEY_Page_Down => .page_down,
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => .enter,
        c.XKB_KEY_Tab => .tab,
        c.XKB_KEY_Escape => {
            self.toml.focused = false;
            return;
        },
        else => null,
    };
    const was_edited = self.toml.edited;
    if (key) |k| self.toml.key(k, self.shift) else if (!self.ctrl and !self.alt and text.len > 0) self.toml.insert(text);
    if (self.toml.edited != was_edited) self.rebuild_chrome = true;
}

pub fn onClick(owner: ?*anyopaque, id: usize) void {
    const self: *App = @ptrCast(@alignCast(owner.?));
    switch (@as(Action, @fromBackingInt(@intCast(id)))) {
        .save => self.save(),
        .save_as => self.openPrompt(.save_as),
        .delete => self.openPrompt(.delete),
        .undo => self.undo(),
        .redo => self.redo(),
        .preview => self.togglePreview(),
        .more => {
            self.more = !self.more;
            self.rebuild_panel = true;
        },
        .derive => self.deriveRelief(),
        .prompt_confirm => self.confirmPrompt(),
        .prompt_cancel => {
            self.prompt = .none;
            self.pending_scheme = null;
            self.rebuild_chrome = true;
        },
        .toml_apply => self.applyToml(),
        .toml_revert => {
            self.toml.edited = false;
            self.toml_revision = std.math.maxInt(u64);
            self.rebuild_chrome = true;
        },
        else => {},
    }
    self.dirty = true;
}

pub fn onIndex(owner: ?*anyopaque, id: usize, index: usize) void {
    const self: *App = @ptrCast(@alignCast(owner.?));
    switch (@as(Action, @fromBackingInt(@intCast(id)))) {
        .scheme => if (index != self.selected) {
            if (self.unsaved()) {
                self.pending_scheme = index;
                self.openPrompt(.discard);
            } else self.open(index);
        },
        .tab => {
            self.closePicker();
            self.tab = std.enums.values(Tab)[@min(index, 3)];
            self.rebuild_panel = true;
            self.rebuild_chrome = true;
        },
        .item => {
            self.closePicker();
            self.item = std.enums.values(catalogue.Group)[@min(index, std.enums.values(catalogue.Group).len - 1)];
            self.more = false;
            self.rebuild_panel = true;
        },
        .style => self.setStyle(index == 1),
        else => {},
    }
    self.dirty = true;
}

pub fn onText(owner: ?*anyopaque, id: usize, value: []const u8) void {
    const self: *App = @ptrCast(@alignCast(owner.?));
    switch (@as(Action, @fromBackingInt(@intCast(id)))) {
        .search => {
            self.search.clearRetainingCapacity();
            self.search.appendSlice(a, value) catch {};
            self.rebuild_panel = true;
        },
        .prompt_name => {
            self.prompt_name.clearRetainingCapacity();
            self.prompt_name.appendSlice(a, value) catch {};
        },
        else => {},
    }
    self.dirty = true;
}

/// Whether (`x`, `y`) is on the light dial.
pub fn onDial(self: *const App, x: f32, y: f32) bool {
    const dial = self.dialGeometry();
    return std.math.hypot(x - dial.x, y - dial.y) <= dial.radius + 8;
}

/// Points the light at (`x`, `y`) (`dial.angleAt`: whole degrees, snapped
/// to the 45° detents).
pub fn turnDial(self: *App, x: f32, y: f32) void {
    const geometry = self.dialGeometry();
    const degrees = @import("dial.zig").angleAt(x - geometry.x, y - geometry.y) orelse return;
    self.draft.setNumber("relief_light_angle", degrees, ui.anim.nowMs());
    self.panel.last_key = "relief_light_angle";
    self.draftChanged(false);
}
