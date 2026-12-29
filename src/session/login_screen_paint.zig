//! Shared paint-only login/lock view. No backend nodes, account lookup,
//! PAM/DM channel or mutable editor state. All input is borrowed for this draw.
const i18n = @import("i18n");
const ui = @import("ui");
const text = ui.text;
const text_field = ui.widgets.field;
const policy = @import("login_screen_focus.zig");
const presentation = @import("login_screen_presentation.zig");
const field_options = @import("login_screen_layout.zig").fieldOptions(text_field.Options);
const focus_account = policy.focus_account;
const focus_session = policy.focus_session;

pub const Choices = struct {
    users: usize,
    sessions: usize,
    idle: bool,
    session_name: ?[]const u8,
};

pub const Screen = struct {
    time: []const u8,
    period: []const u8,
    date: []const u8,
    name: []const u8,
    user: []const u8,
    avatar_image: ?ui.paint.Image,
    focus: u8,
    busy: bool,
    prompting: bool,
    reveal: bool,
    /// Without it the field has no eye.
    can_reveal: bool = true,
    status: []const u8,
    layout_label: []const u8,
    choices: ?Choices,
};

pub fn lockBackground() [4]f32 {
    var background = ui.theme.global.lock_bg;
    background[3] = 1;
    return background;
}

pub fn label(renderer: *ui.paint.Renderer, cx: f32, y: f32, width: f32, height: f32, value: []const u8, size: f32, color: [4]f32) void {
    const measured = text.measureWidthF(value, .manrope, size, renderer.scale) catch width;
    const w = @min(width, measured + 1);
    renderer.drawText(cx - w / 2, y, w, height, .{ .content = value, .font_size = size, .color = color });
}

/// Where the field's caret went, in design units `factor` layout pixels
/// wide; the caret itself is the view's overlay.
pub const Painted = struct { caret: ?ui.widgets.secret_input.Input.CaretPlace, factor: f32 };

pub fn paint(renderer: *ui.paint.Renderer, screen: Screen, input: *const ui.widgets.secret_input.Input, geo: anytype) Painted {
    const foreground = ui.theme.global.lock_fg;
    const muted = ui.theme.global.lock_dim;
    const w = geo.w;
    const h = geo.h;
    const scale = geo.s;
    const y = geo.top;
    const cx = w / 2;
    const time_width = text.measureWidthF(screen.time, .manrope, 100 * scale, renderer.scale) catch 220 * scale;
    const period_width = text.measureWidthF(screen.period, .manrope, 64 * scale, renderer.scale) catch 100 * scale;
    const period_gap: f32 = if (screen.period.len == 0) 0 else 20 * scale;
    const start = cx - (time_width + period_width + period_gap) / 2;
    renderer.drawText(start, y, time_width + 2, 110 * scale, .{ .content = screen.time, .font_size = 100 * scale, .color = foreground });
    renderer.drawText(start + time_width + period_gap, y + 24 * scale, period_width + 2, 86 * scale, .{ .content = screen.period, .font_size = 64 * scale, .color = muted });
    label(renderer, cx, y + 110 * scale, w, 45 * scale, screen.date, 30 * scale, muted);
    renderer.fillRect(cx - 35 * scale, y + 174 * scale, 70 * scale, 2 * scale, .{ .color = muted });
    // Shared components draw in the 600x900 design units the layout uses.
    var zoomed = renderer.zoomed(scale);
    zoomed.palette = ui.theme.shellPalette();
    ui.widgets.avatar.paint(&zoomed, cx / scale - 60, y / scale + 214, 120, .{ .image = screen.avatar_image, .ring = true });
    label(renderer, cx, y + 343 * scale, 500 * scale, 36 * scale, if (screen.name.len > 0) screen.name else screen.user, 25 * scale, foreground);
    label(renderer, cx, y + 380 * scale, 500 * scale, 30 * scale, screen.user, 18 * scale, muted);
    if (screen.choices) |choices| paintChoices(renderer, screen.focus, choices, geo, h);
    var options = field_options;
    if (!screen.can_reveal) options.trailing = .none;
    const field = text_field.paintSecret(&zoomed, geo.field(), options, presentation.fieldState(text_field.State, screen.focus, screen.busy, screen.reveal), input, if (screen.prompting) i18n.tr("Response") else i18n.tr("Password"));
    const action = switch (presentation.submit(screen.choices != null, screen.busy, screen.prompting)) {
        .sign_in => i18n.tr("Signing in…"),
        .continue_prompt => i18n.tr("Continue"),
        .log_in => i18n.tr("Log In"),
        .checking => i18n.tr("Checking…"),
        .unlock => i18n.tr("Unlock"),
    };
    ui.widgets.button.paint(&zoomed, geo.submit(), .{
        .variant = .primary,
        .size = .lg,
        .label = action,
        .trailing_icon = .chevron_right,
    }, .{ .pointer = if (screen.busy) .disabled else .idle, .focused = screen.focus == 2 });
    label(renderer, cx, y + 590 * scale, w - 20, 32 * scale, screen.status, 16 * scale, muted);
    for (0..2) |i| ui.widgets.button.paint(&zoomed, geo.powerAction(i), .{
        .variant = .ghost,
        .size = .sm,
        .stacked = true,
        .leading_icon = if (i == 0) .power else .reboot,
        // This button powers off, unlike the Power page in Settings.
        .label = if (i == 0) i18n.trc("lock screen button", "Power") else i18n.tr("Restart"),
    }, .{ .focused = screen.focus == 3 + i });
    renderer.fillRect(w - 120 * scale, h - 90 * scale, scale, 34 * scale, .{ .color = ui.theme.global.lock_divider });
    if (screen.layout_label.len > 0) ui.widgets.button.paint(&zoomed, geo.layoutButton(), .{
        .variant = .ghost,
        .size = .sm,
        .stacked = true,
        .leading_icon = .keyboard,
        .label = screen.layout_label,
    }, .{ .focused = screen.focus == policy.focus_layout });
    return .{ .caret = field.caret, .factor = scale };
}

/// Greeter: account arrows beside the picture, session chooser bottom-left.
pub fn paintChoices(renderer: *ui.paint.Renderer, focus: u8, greeter: Choices, geo: anytype, h: f32) void {
    const foreground = ui.theme.global.lock_fg;
    const muted = ui.theme.global.lock_dim;
    const scale = geo.s;
    const cx = geo.w / 2;
    const ay = geo.top + 214 * scale;
    const idle = greeter.idle;
    if (greeter.users > 1) {
        if (focus == focus_account) renderer.fillRect(cx - 150 * scale, ay - 6 * scale, 300 * scale, 205 * scale, .{ .color = .{ 0, 0, 0, 0 }, .radius = 14 * scale, .border_width = scale, .border_color = foreground });
        if (idle) {
            var zoomed = renderer.zoomed(scale);
            zoomed.palette = ui.theme.shellPalette();
            for ([_]f32{ -1, 1 }) |side| ui.widgets.button.paint(&zoomed, .{ .x = cx / scale + side * 110 - 22, .y = ay / scale + 30, .w = 44, .h = 60 }, .{
                .variant = .ghost,
                .icon = if (side < 0) .chevron_left else .chevron_right,
                .icon_scale = 0.7,
                .label = if (side < 0) i18n.tr("Previous account") else i18n.tr("Next account"),
            }, .{});
        }
    }
    const session = greeter.session_name orelse return;
    const color = if (focus == focus_session) foreground else muted;
    const x = 30 * scale;
    const name_w = @min(280 * scale, (text.measureWidthF(session, .manrope, 16 * scale, renderer.scale) catch 280 * scale) + 1);
    renderer.drawText(x, h - 90 * scale, name_w, 30 * scale, .{ .content = session, .font_size = 16 * scale, .color = if (focus == focus_session) foreground else ui.theme.global.lock_session_fg });
    const caption = if (greeter.sessions > 1) i18n.tr("Session  ›") else i18n.tr("Session");
    const caption_w = (text.measureWidthF(caption, .manrope, 13 * scale, renderer.scale) catch 90 * scale) + 1;
    renderer.drawText(x, h - 54 * scale, caption_w, 24 * scale, .{ .content = caption, .font_size = 13 * scale, .color = color });
    if (focus == focus_session) renderer.fillRect(x - 12 * scale, h - 96 * scale, @max(name_w, caption_w) + 24 * scale, 76 * scale, .{ .color = .{ 0, 0, 0, 0 }, .radius = 10 * scale, .border_width = scale, .border_color = foreground });
}
