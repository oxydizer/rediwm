//! Native shell plain-text endpoints. Keep stable request IDs separate from
//! retained widget pointers, which are rebuilt after every query edit.
const std = @import("std");
const native = @import("c_native");
const c = @import("c_gfx");
const ui = @import("ui");
const Bar = @import("taskbar/native.zig");
const App = @import("desktop/app.zig").App;
const Field = @import("desktop/app_text_field.zig").TextField;

const Identity = union(enum) {
    start: u64,
    emoji: u64,
    desktop: struct { field: Field, item: u64, generation: u64, picker: u64 },
};

fn wants(bar: *Bar, app: *App) ?Identity {
    // Match the keyboard host's menu precedence. Unsupported menus (in
    // particular Wi-Fi authentication and the session lock) expose no field.
    if (bar.picker.open) return null;
    if (bar.emoji.open) {
        if (bar.emoji.emoji_picker.navigating) return null;
        const widget = bar.emoji.dispatch.focused orelse return null;
        return if (widget.kind == .text_input) .{ .emoji = bar.emoji.ime_epoch } else null;
    }
    if (bar.workspace_menu.open or bar.transfers.open or bar.settings.open or bar.volume.open or bar.tray.open() or bar.sources.open or bar.network.open or bar.battery.open or bar.calendar.open or bar.power_menu.open or bar.notices.open) return null;
    if (bar.start.open) {
        const widget = bar.start.dispatcher.focused orelse return null;
        return if (widget.kind == .text_input) .{ .start = bar.start.ime_epoch } else null;
    }
    if (bar.menuOpen()) return null;
    const field = app.focusedTextField() orelse return null;
    return .{ .desktop = .{ .field = field, .item = app.textFieldItem(field), .generation = app.ime_generation, .picker = app.open_with_token } };
}

fn preedit(bar: *Bar, app: *App, id: Identity) *ui.input.Preedit {
    return switch (id) {
        .start => &bar.start.dispatcher.preedit,
        .emoji => &bar.emoji.dispatch.preedit,
        .desktop => &app.preedit,
    };
}

fn clearAll(bar: *Bar, app: *App) void {
    const start = bar.start.dispatcher.setPreedit("", 0);
    const emoji = bar.emoji.dispatch.setPreedit("", 0);
    _ = app.setPreedit("", 0);
    if (start or emoji) bar.dirty = true;
}

fn coordinate(value: f64) i32 {
    if (!std.math.isFinite(value)) return 0;
    return @intFromFloat(@max(-8_000_000, @min(8_000_000, @round(value))));
}

fn setCaret(field: *native.struct_desktop_ime_field, x: f64, y: f64, w: f64, h: f64) void {
    if (!std.math.isFinite(x) or !std.math.isFinite(y) or !std.math.isFinite(h) or h <= 0) return;
    field.caret = true;
    field.x = coordinate(x);
    field.y = coordinate(y);
    field.width = @max(1, coordinate(w));
    field.height = @max(1, coordinate(@ceil(h)));
}

pub fn typable(text: []const u8) bool {
    if (text.len == 0 or text.len > 16384 or !std.unicode.utf8ValidateSlice(text)) return false;
    for (text) |byte| if (byte < 32 or byte == 127) return false;
    return true;
}

pub const State = struct {
    current: ?Identity = null,
    token: u64 = 0,

    /// The current shell endpoint's identity as seen by IPC. This is a
    /// passive read: calling query() here could retire composition.
    pub fn panelName(self: *const State, token: u64) ?[]const u8 {
        if (token == 0 or self.token != token) return null;
        return switch (self.current orelse return null) {
            .start => "start_menu",
            .emoji => "emoji_picker",
            .desktop => "desktop",
        };
    }

    pub fn retire(self: *State, bar: *Bar, app: *App) void {
        clearAll(bar, app);
        self.current = null;
    }

    pub fn query(self: *State, bar: *Bar, app: *App) ?native.struct_desktop_ime_field {
        const wanted = wants(bar, app);
        if (!std.meta.eql(self.current, wanted)) {
            clearAll(bar, app);
            self.current = wanted;
            self.token +%= 1;
            if (self.token == 0) self.token = 1;
        }
        const id = wanted orelse return null;
        var result: native.struct_desktop_ime_field = .{
            .token = self.token,
            .interrupted = preedit(bar, app, id).interrupted,
            .panel = id != .desktop,
        };
        switch (id) {
            .start => if (bar.start.dispatcher.caret.place) |place| {
                setCaret(&result, @as(f32, @floatFromInt(bar.start.box.x)) + place.x, @as(f32, @floatFromInt(bar.start.box.y)) + place.y, 1, place.h);
            },
            .emoji => if (bar.emoji.dispatch.caret.place) |place| {
                const scale = bar.emoji.factor;
                setCaret(&result, @as(f32, @floatFromInt(bar.emoji.box.x)) + place.x * scale, @as(f32, @floatFromInt(bar.emoji.box.y)) + place.y * scale, 1, place.h * scale);
            },
            .desktop => if (app.textFieldCaret()) |place| {
                setCaret(&result, place.x, place.y, place.w, place.h);
            },
        }
        return result;
    }

    pub fn clear(self: *State, bar: *Bar, app: *App, token: u64) void {
        if (self.token == token) clearAll(bar, app);
    }

    fn live(self: *State, bar: *Bar, app: *App, token: u64) ?Identity {
        const field = self.query(bar, app) orelse return null;
        if (field.token != token or field.interrupted) return null;
        return self.current;
    }

    pub fn interrupt(self: *State, bar: *Bar, app: *App) void {
        if (self.query(bar, app) == null) return;
        const id = self.current orelse return;
        if (preedit(bar, app, id).len == 0) return;
        switch (id) {
            .start => _ = bar.start.dispatcher.setPreedit("", 0),
            .emoji => _ = bar.emoji.dispatch.setPreedit("", 0),
            .desktop => _ = app.setPreedit("", 0),
        }
        preedit(bar, app, id).interrupted = true;
        bar.dirty = true;
    }

    pub fn composing(self: *State, bar: *Bar, app: *App, token: u64) bool {
        const id = self.live(bar, app, token) orelse return false;
        return preedit(bar, app, id).len != 0;
    }

    pub fn apply(self: *State, bar: *Bar, app: *App, token: u64, composing_text: []const u8, cursor: i32, committed: []const u8) bool {
        const id = self.live(bar, app, token) orelse return false;
        if (typable(committed)) switch (id) {
            .start => _ = bar.start.insertPasted(app, committed),
            .emoji => bar.emoji.key(0, committed, false, false),
            .desktop => app.insertComposed(committed),
        };
        // Editing can rebuild a tree. Deliver the preedit only if its
        // original identity still survives.
        if (self.live(bar, app, token)) |target| {
            const text = if (typable(composing_text)) composing_text else "";
            switch (target) {
                .start => _ = bar.start.dispatcher.setPreedit(text, cursor),
                .emoji => _ = bar.emoji.dispatch.setPreedit(text, cursor),
                .desktop => _ = app.setPreedit(text, cursor),
            }
        }
        bar.layoutMenu();
        bar.dirty = true;
        return true;
    }

    /// A virtual echo is never a launcher, notification action, keyboard
    /// shortcut, clipboard read, or confirmation. Only editing of the same
    /// plain-text field is accepted. Physical navigation still works.
    pub fn editKey(self: *State, bar: *Bar, app: *App, token: u64, sym: u32, text: []const u8, ctrl: bool, shift: bool, alt: bool, logo: bool) bool {
        const id = self.live(bar, app, token) orelse return false;
        if (alt or logo) return false;
        const permitted = switch (sym) {
            c.XKB_KEY_BackSpace, c.XKB_KEY_Delete, c.XKB_KEY_Left, c.XKB_KEY_Right, c.XKB_KEY_Home, c.XKB_KEY_End => !ctrl,
            c.XKB_KEY_a, c.XKB_KEY_A => ctrl or typable(text),
            c.XKB_KEY_Return, c.XKB_KEY_KP_Enter, c.XKB_KEY_Escape, c.XKB_KEY_Tab, c.XKB_KEY_ISO_Left_Tab => false,
            else => !ctrl and typable(text),
        };
        if (!permitted) return false;
        self.interrupt(bar, app);
        switch (id) {
            .start => bar.start.key(app, sym, if (ctrl) "" else text, ctrl, shift),
            .emoji => bar.emoji.key(sym, if (ctrl) "" else text, ctrl, shift),
            .desktop => {
                const old_ctrl, const old_shift = .{ app.ctrl, app.shift };
                app.ctrl = ctrl;
                app.shift = shift;
                app.key(sym, if (ctrl) "" else text);
                app.ctrl = old_ctrl;
                app.shift = old_shift;
            },
        }
        bar.layoutMenu();
        bar.dirty = true;
        return true;
    }
};

test "native shell IME preserves selection on cancel, commits CJK, and fences retired Start and emoji fields" {
    const t = std.testing;
    const entries = [_]@import("start_menu/applications.zig").AppEntry{
        .{ .id = "alpha.desktop", .desktop_file_path = "/alpha.desktop", .name = "Alpha", .exec = "alpha" },
    };
    var app: App = .{ .worker = undefined, .catalog = &entries };
    defer app.deinit();
    var bar: Bar = .{};
    defer bar.deinit();
    bar.output = .{ .width = 900, .height = 700 };
    bar.work = .{ .width = 900, .height = 650 };
    bar.start.show(&app);
    bar.layoutMenu();
    var state: State = .{};
    const first = state.query(&bar, &app).?;
    try t.expect(first.panel and first.token != 0);
    try t.expect(state.apply(&bar, &app, first.token, "", 0, "alpha"));
    try t.expect(state.editKey(&bar, &app, first.token, c.XKB_KEY_a, "", true, false, false, false));
    try t.expect(state.apply(&bar, &app, first.token, "zhong", 5, ""));
    try t.expectEqualStrings("alpha", bar.start.model.query.items);
    try t.expect(state.composing(&bar, &app, first.token));
    try t.expect(state.apply(&bar, &app, first.token, "", 0, ""));
    try t.expectEqualStrings("alpha", bar.start.model.query.items);
    try t.expect(state.apply(&bar, &app, first.token, "", 0, "中文"));
    try t.expectEqualStrings("中文", bar.start.model.query.items);
    try t.expect(!state.editKey(&bar, &app, first.token, c.XKB_KEY_Return, "\r", false, false, false, false));
    bar.start.dismiss();
    bar.start.show(&app);
    bar.layoutMenu();
    const reopened = state.query(&bar, &app).?;
    try t.expect(first.token != reopened.token and !state.apply(&bar, &app, first.token, "", 0, "stale"));
    bar.start.dismiss();
    bar.emoji.show();
    bar.layoutMenu();
    const em = state.query(&bar, &app).?;
    try t.expect(em.token != reopened.token);
    try t.expect(state.apply(&bar, &app, em.token, "", 0, "happy"));
    try t.expectEqualStrings("happy", bar.emoji.emoji_picker.text());
    bar.emoji.emoji_picker.navigating = true;
    try t.expect(state.query(&bar, &app) == null);
    try t.expect(!state.apply(&bar, &app, em.token, "", 0, "stale"));
    bar.emoji.dismiss();
    bar.network.open = true;
    try t.expect(state.query(&bar, &app) == null);
    bar.network.open = false;
    app.edit = .folder;
    try app.rename_editor.begin("New folder", true);
    app.ime_generation +%= 1;
    const desktop = state.query(&bar, &app).?;
    try t.expect(!desktop.panel and desktop.caret);
    try t.expect(state.apply(&bar, &app, desktop.token, "wen", 3, ""));
    try t.expectEqualStrings("New folder", app.rename_editor.value());
    try t.expect(state.apply(&bar, &app, desktop.token, "", 0, "文件"));
    try t.expectEqualStrings("文件", app.rename_editor.value());
    app.ime_generation +%= 1;
    try t.expect(!state.apply(&bar, &app, desktop.token, "", 0, "stale"));
}

test "native shell IME edits sticky note only on commit and refuses interrupted focus" {
    const t = std.testing;
    const a = std.heap.c_allocator;
    var app: App = .{ .worker = undefined, .icon_only = true };
    defer app.deinit();
    var bar: Bar = .{};
    defer bar.deinit();
    const rect = @import("desktop/grid.zig").Rect{ .x = 20, .y = 20, .w = 360, .h = 180 };
    try app.notes.items.append(a, .{ .id = 1, .card = @import("desktop/note_card.zig").Card.init(), .output = try a.dupe(u8, ""), .rect = rect, .preferred = rect });
    app.notes.focus = .body;
    const note = app.notes.front();
    const editor = note.card.editor(.body);
    try editor.set(a, "keep this text");
    editor.anchor = 5;
    editor.cursor = 9;
    app.notes.needs_snapshot = false;
    app.notes.save_at = null;
    var state: State = .{};
    const field = state.query(&bar, &app).?;
    try t.expect(state.apply(&bar, &app, field.token, "zhe", 3, ""));
    try t.expectEqualStrings("keep this text", note.record().body);
    try t.expect(!app.notes.needs_snapshot);
    state.interrupt(&bar, &app);
    try t.expect(state.query(&bar, &app).?.interrupted);
    try t.expect(!state.apply(&bar, &app, field.token, "", 0, "stale"));
    try t.expectEqualStrings("keep this text", note.record().body);
    state.clear(&bar, &app, field.token);
    try t.expect(state.apply(&bar, &app, field.token, "zhe", 3, ""));
    try t.expect(state.apply(&bar, &app, field.token, "", 0, "这"));
    try t.expectEqualStrings("keep 这 text", note.record().body);
    try t.expect(app.notes.needs_snapshot and app.notes.save_at != null);
    app.notes.focus = .title;
    const new = state.query(&bar, &app).?;
    try t.expect(new.token != field.token and !state.apply(&bar, &app, field.token, "", 0, "stale"));
}
