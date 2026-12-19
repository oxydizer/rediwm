const std = @import("std");
const kit = @import("app_kit");
const ui = kit.ui;
const c = kit.c;

pub fn main(init: std.process.Init) !void {
    defer _ = kit.memory.deinit();
    defer ui.text.deinit();
    defer ui.shell_icons.deinit();
    var app: App = .{};
    try kit.window.run(App, &app, init, .{
        .app_id = "rediwm-toolkit-counter",
        .default_width = 320,
        .default_height = 220,
        .min_width = 180,
        .min_height = 100,
    });
}

const App = struct {
    w: i32 = 320,
    h: i32 = 220,
    scale: i32 = 1,
    density: f64 = 1,
    dirty: bool = true,
    closed: bool = false,
    suspended: bool = false,
    focused: bool = false,
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,

    count: u64 = 0,
    label: [32]u8 = undefined,
    root: ui.layout.Widget = .{ .kind = .container },
    controls: [1]ui.layout.Widget = undefined,
    dispatcher: ui.input.Dispatcher = .{},
    pointer_x: f32 = -1,
    pointer_y: f32 = -1,

    fn ensureWidgets(self: *App) void {
        if (self.root.children.len != 0) return;
        self.controls[0] = .{ .name = "increment", .kind = .{ .button = .{
            .label = "Count: 0",
            .size = .lg,
            .variant = .primary,
            .owner = self,
            .on_click = increment,
        } } };
        self.root.children = &self.controls;
        self.root.linkParents();
        self.layout();
    }

    fn layout(self: *App) void {
        const width: f32 = @floatFromInt(self.w);
        const height: f32 = @floatFromInt(self.h);
        self.root.computed_width = width;
        self.root.computed_height = height;
        const natural = ui.widgets.button.metrics(.lg, ui.theme.global);
        const button_width = @min(width, 184);
        const button_height = @min(height, natural.height);
        ui.arrange.arrange(&self.controls[0], (width - button_width) / 2, (height - button_height) / 2, button_width, button_height);
    }

    fn increment(owner: ?*anyopaque, _: usize) void {
        const self: *App = @ptrCast(@alignCast(owner.?));
        self.count +|= 1;
        self.controls[0].kind.button.label = std.fmt.bufPrint(&self.label, "Count: {d}", .{self.count}) catch unreachable;
        self.dirty = true;
    }

    pub fn getTitle(_: *App) [*:0]const u8 {
        return "Toolkit Counter";
    }
    pub fn requestClose(self: *App) void {
        self.closed = true;
    }
    pub fn setSuspended(self: *App, suspended: bool) void {
        self.suspended = suspended;
        if (suspended) self.cancelDrag();
        self.dirty = true;
    }
    pub fn resize(self: *App, width: i32, height: i32) void {
        self.w = width;
        self.h = height;
        self.dirty = true;
        if (self.root.children.len != 0) self.layout();
    }
    pub fn cancelDrag(self: *App) void {
        if (self.dispatcher.pressed) |button| ui.widgets.button.setState(button, .idle);
        self.dispatcher.pressed = null;
        if (self.root.children.len != 0) self.handleMotion(-1, -1);
    }
    pub fn cursorName(self: *App) [*:0]const u8 {
        return if (self.dispatcher.hovered != null) "pointer" else "default";
    }
    pub fn handleMotion(self: *App, x: f64, y: f64) void {
        self.ensureWidgets();
        self.pointer_x = @floatCast(x);
        self.pointer_y = @floatCast(y);
        self.dispatcher.pointerMotion(&self.root, self.pointer_x, self.pointer_y);
        self.dirty = true;
    }
    pub fn handleButton(self: *App, code: u32, pressed: bool) void {
        const left_button = 0x110; // Wayland uses evdev button codes.
        if (code != left_button) return;
        self.ensureWidgets();
        if (pressed) {
            self.dispatcher.pointerButtonDown(&self.root, self.pointer_x, self.pointer_y);
        } else {
            self.dispatcher.pointerButtonUp(&self.root, self.pointer_x, self.pointer_y);
        }
        self.dirty = true;
    }
    pub fn handleKey(self: *App, symbol: u32, _: []const u8) void {
        if (!self.focused or self.ctrl or self.alt) return;
        self.ensureWidgets();
        self.dirty = true;
        switch (symbol) {
            c.XKB_KEY_Tab, c.XKB_KEY_ISO_Left_Tab => {
                _ = self.dispatcher.focusNext(&self.root, self.shift or symbol == c.XKB_KEY_ISO_Left_Tab);
            },
            c.XKB_KEY_Return, c.XKB_KEY_KP_Enter, c.XKB_KEY_space => {
                if (self.dispatcher.focused) |button| ui.widgets.button.press(button);
            },
            else => {},
        }
    }
    pub fn keyRepeats(_: *App, _: u32, _: []const u8) bool {
        return false;
    }
    pub fn render(self: *App, cr: *c.cairo_t) void {
        self.ensureWidgets();
        self.layout();
        c.cairo_set_operator(cr, c.CAIRO_OPERATOR_SOURCE);
        ui.cairo.setSource(cr, ui.theme.global.app_bg);
        c.cairo_paint(cr);
        c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);

        const previous = ui.input.active_dispatcher;
        ui.input.active_dispatcher = if (self.focused) &self.dispatcher else null;
        defer ui.input.active_dispatcher = previous;
        if (ui.cairo.Layer.begin(cr, .{ .x = 0, .y = 0, .w = @floatFromInt(self.w), .h = @floatFromInt(self.h) })) |value| {
            var layer = value;
            ui.paint.paint(&self.root, &layer.renderer);
            layer.finish();
        }
    }
};

test "the same button handles pointer and keyboard activation" {
    var app: App = .{ .focused = true };
    app.ensureWidgets();
    const button = &app.controls[0];
    const x = button.computed_x + button.computed_width / 2;
    const y = button.computed_y + button.computed_height / 2;
    app.handleMotion(x, y);
    app.handleButton(0x110, true);
    try std.testing.expectEqual(0, app.count);
    app.handleButton(0x110, false);
    try std.testing.expectEqual(1, app.count);
    app.handleKey(c.XKB_KEY_Tab, "");
    app.handleKey(c.XKB_KEY_space, "");
    try std.testing.expectEqual(2, app.count);
    app.focused = false;
    app.handleKey(c.XKB_KEY_Return, "");
    try std.testing.expectEqualStrings("Count: 2", button.kind.button.label);
}

test "canceling a pointer press does not increment" {
    var app: App = .{};
    app.ensureWidgets();
    const button = &app.controls[0];
    app.handleMotion(button.computed_x + button.computed_width / 2, button.computed_y + button.computed_height / 2);
    app.handleButton(0x110, true);
    app.cancelDrag();
    app.handleButton(0x110, false);
    try std.testing.expectEqual(0, app.count);
}

test "keyboard-only activation needs window and button focus and never repeats" {
    var app: App = .{};
    app.handleKey(c.XKB_KEY_Tab, "");
    app.focused = true;
    app.handleKey(c.XKB_KEY_Return, "");
    try std.testing.expectEqual(0, app.count);

    app.handleKey(c.XKB_KEY_ISO_Left_Tab, "");
    app.handleKey(c.XKB_KEY_Return, "");
    try std.testing.expectEqual(1, app.count);
    try std.testing.expect(!app.keyRepeats(c.XKB_KEY_Return, ""));
    try std.testing.expect(!app.keyRepeats(c.XKB_KEY_space, " "));

    app.focused = false;
    app.handleKey(c.XKB_KEY_space, " ");
    try std.testing.expectEqual(1, app.count);
    app.focused = true;
    app.handleKey(c.XKB_KEY_space, " ");
    try std.testing.expectEqual(2, app.count);
}
