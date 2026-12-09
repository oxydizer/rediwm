//! Modal confirmation for closing a terminal tab or window with running jobs.
const std = @import("std");
const c = @import("c_gfx");
const ui = @import("ui");
const tr = @import("i18n").tr;
const App = @import("app.zig").App;
const sessions = @import("sessions.zig");

pub const Target = union(enum) { window, tab: u32 };
const Widget = ui.layout.Widget;
const Action = enum(usize) { cancel, close };
const dialog_footer = ui.widgets.dialog_footer;
const Footer = dialog_footer.Footer(Action);
/// Close (primary, destructive) and Cancel; built in the user's order.
const footer_actions = [_]Footer.Action{
    .{ .id = .close, .role = .primary, .destructive = true },
    .{ .id = .cancel, .role = .cancel },
};
const frame = ui.widgets.dialog;
const button = ui.widgets.button;
const shell = ui.cairo;

pub const Prompt = struct {
    target: ?Target = null,
    root: Widget = .{ .kind = .container, .gap = 8 },
    buttons: [2]Widget = undefined,
    input: ui.input.Dispatcher = .{},
    answer: ?Action = null,
    /// The order `buttons` were built in.
    order: dialog_footer.Order = .trailing,

    pub fn show(self: *Prompt, app: *App, target: Target) void {
        app.cancelDrag();
        @import("menus.zig").dismiss(app);
        app.repeat_tab = null;
        app.invalidateComposition();
        self.target = target;
        self.arrangeButtons(target);
        self.input.focus(&self.root, self.buttonFor(.cancel));
        repaint(app);
    }

    /// Builds the buttons in the user's order; their ids say what they do.
    fn arrangeButtons(self: *Prompt, target: Target) void {
        self.order = dialog_footer.preferred;
        const seq = Footer.sequence(&footer_actions, self.order);
        for (seq.slice(), &self.buttons) |index, *widget| {
            const action = footer_actions[index].id;
            widget.* = self.actionButton(action, switch (action) {
                .cancel => tr("Cancel"),
                .close => closeLabel(target),
            });
        }
        self.root.children = &self.buttons;
        self.root.linkParents();
    }

    fn buttonFor(self: *Prompt, action: Action) *Widget {
        for (&self.buttons) |*widget| if (widget.kind.button.id == @backingInt(action)) return widget;
        return &self.buttons[0];
    }

    /// The preference changed while the prompt is open: rebuild in the new
    /// order, drop a held press and keep focus on the same action.
    fn followOrder(self: *Prompt, target: Target) void {
        if (self.order == dialog_footer.preferred) return;
        const focused: Action = if (self.input.focused) |widget| @fromBackingInt(@intCast(widget.kind.button.id)) else .cancel;
        self.arrangeButtons(target);
        self.input.reset();
        self.input.focus(&self.root, self.buttonFor(focused));
    }

    pub fn dismiss(self: *Prompt, app: *App) void {
        self.target = null;
        self.answer = null;
        self.input.reset();
        repaint(app);
    }

    fn actionButton(self: *Prompt, action: Action, label: []const u8) Widget {
        return .{
            .width = .{ .flex = 1 },
            .height = .{ .fixed = 34 },
            .kind = .{ .button = .{
                .label = label,
                .destructive = action == .close,
                .on_click = answered,
                .owner = self,
                .id = @backingInt(action),
            } },
        };
    }

    fn answered(owner: ?*anyopaque, id: usize) void {
        const self: *Prompt = @ptrCast(@alignCast(owner.?));
        self.answer = @fromBackingInt(@intCast(id));
    }

    fn applyAnswer(self: *Prompt, app: *App) void {
        const action = self.answer orelse return;
        const target = self.target orelse return;
        self.dismiss(app);
        if (action == .close) sessions.confirmClose(app, target);
    }

    pub fn key(self: *Prompt, app: *App, sym: u32) void {
        switch (sym) {
            c.XKB_KEY_Escape => self.dismiss(app),
            c.XKB_KEY_Tab, c.XKB_KEY_ISO_Left_Tab, c.XKB_KEY_Left, c.XKB_KEY_Right => {
                _ = self.input.focusNext(&self.root, app.shift or sym == c.XKB_KEY_Left);
                repaint(app);
            },
            c.XKB_KEY_Return, c.XKB_KEY_KP_Enter, c.XKB_KEY_space => {
                if (self.input.focused) |focused| button.press(focused);
                self.applyAnswer(app);
            },
            else => {},
        }
    }

    pub fn handleButton(self: *Prompt, app: *App, pressed: bool) void {
        const box = self.arrange(app);
        const x: f32 = @floatCast(app.mouse_x - box.x);
        const y: f32 = @floatCast(app.mouse_y - box.y);
        if (pressed) {
            self.input.pointerButtonDown(&self.root, x, y);
            self.input.focus(&self.root, self.input.pressed orelse self.buttonFor(.cancel));
        } else self.input.pointerButtonUp(&self.root, x, y);
        self.applyAnswer(app);
        repaint(app);
    }

    pub fn motion(self: *Prompt, app: *App) void {
        const box = self.arrange(app);
        self.input.pointerMotion(&self.root, @floatCast(app.mouse_x - box.x), @floatCast(app.mouse_y - box.y));
        repaint(app);
    }

    pub fn cancelPointer(self: *Prompt, app: *App) void {
        if (self.target == null) return;
        self.input.pointerMotion(&self.root, -1, -1);
        self.input.pointerButtonUp(&self.root, -1, -1);
        repaint(app);
    }

    pub fn render(self: *Prompt, app: *App, cr: *c.cairo_t) void {
        const target = self.target orelse return;
        self.followOrder(target);
        const box = self.arrange(app);
        shell.setSource(cr, frame.backdropColor());
        c.cairo_paint(cr);
        var layer = shell.Layer.beginVisible(cr, box) orelse return;
        defer layer.finish();
        frame.paintFrame(&layer.renderer, layer.local());
        paintWarning(&layer.renderer, box.w - 32);
        self.buttonFor(.cancel).kind.button.label = tr("Cancel");
        self.buttonFor(.close).kind.button.label = closeLabel(target);
        const previous = ui.input.active_dispatcher;
        defer ui.input.active_dispatcher = previous;
        ui.input.active_dispatcher = &self.input;
        ui.paint.paint(&self.root, &layer.renderer);
    }

    fn arrange(self: *Prompt, app: *const App) shell.Rect {
        const w: f32 = @floatFromInt(app.w);
        const h: f32 = @floatFromInt(app.h);
        const width = @min(384, w - 16);
        const height: f32 = 100;
        const row_width = @min(272, width - 32);
        ui.arrange.arrange(&self.root, width - row_width - 16, height - 48, row_width, 34);
        return .{ .x = (w - width) / 2, .y = @max(0, (h - height) / 2), .w = width, .h = height };
    }
};

fn paintWarning(renderer: *ui.paint.Renderer, width: f32) void {
    const size = shell.textSize();
    const line_height = @min(22, size + 4);
    var style: ui.layout.TextStyle = .{
        .content = tr("Running jobs will end."),
        .font_size = size,
        .weight = 600,
        .color = ui.theme.global.window_fg,
    };
    const full_text = style.content;
    while (renderer.textWidth(style) > width) {
        const end = std.mem.lastIndexOfScalar(u8, style.content, ' ') orelse break;
        style.content = style.content[0..end];
    }
    renderer.drawText(16, 6, width, line_height, style);
    if (style.content.len < full_text.len) {
        style.content = std.mem.trimStart(u8, full_text[style.content.len..], " ");
        renderer.drawText(16, 6 + line_height, width, line_height, style);
    }
}

fn closeLabel(target: Target) []const u8 {
    return switch (target) {
        .tab => tr("Close tab"),
        .window => tr("Close window"),
    };
}

fn repaint(app: *App) void {
    app.damage = .whole;
    app.dirty = true;
}
