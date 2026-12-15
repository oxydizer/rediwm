//! Compositor-owned authentication surface. Sensitive input never enters the
//! generic widget tree, clipboard, text cache or IPC inspection payloads.
const i18n = @import("i18n");
const std = @import("std");
const wlr = @import("wlroots");
const sn = @import("../node.zig");
const col = @import("../color.zig");
const xkb = @import("xkbcommon");
const Server = @import("../Server.zig");
const Agent = @import("agent.zig").Agent;
const Event = @import("helper.zig").Event;
const ui = @import("ui");
const PanelBuffer = @import("../panel_buffer.zig").PanelBuffer;
const field_trace = @import("../field_trace_overlay.zig");
const Trace = field_trace.Trace;
const CaretOverlay = @import("../caret_overlay.zig").CaretOverlay;
const anim = @import("ui").anim;
const gpa = @import("../main.zig").gpa;
extern fn rediwm_polkit_secret_new() ?*anyopaque;
extern fn rediwm_polkit_secret_free(*anyopaque) void;
const Focus = enum { input, cancel, unlock, action };
const field_box: ui.widgets.field.Rect = .{ .x = 28, .y = 284, .w = 504, .h = 56 };
const FooterAction = enum { cancel, unlock };
const Footer = ui.widgets.dialog_footer.Footer(FooterAction);
const footer_area: ui.widgets.field.Rect = .{ .x = 28, .y = 408, .w = 504, .h = 52 };

pub const Dialog = struct {
    server: *Server,
    output: *wlr.Output,
    scrim: *sn.Rect,
    node: *sn.Buffer,
    /// The response field's caret, above `node`.
    caret: CaretOverlay,
    trace: Trace,
    paint_ready: bool = false,
    /// Last key into the dialog: restarts the caret's blink phase.
    caret_edit_ms: i64 = 0,
    memory: *anyopaque,
    input: ui.widgets.secret_input.Input,
    action: []u8,
    message: []u8,
    account: @import("identity.zig").Account,
    prompt: [512]u8 = @splat(0),
    status: [512]u8 = @splat(0),
    attempt: u8 = 1,
    waiting: bool = true,
    ended: bool = false,
    hidden: bool = true,
    message_pending: bool = false,
    status_error: bool = false,
    focus: Focus = .input,
    /// A held Cancel or Authenticate; dropped if the button order changes.
    press: Footer.Press = .{},
    panel_box: wlr.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    fit: f32 = 1,

    pub fn opened(owner: ?*anyopaque, agent: *Agent, action: []const u8, message: []const u8) void {
        const server: *Server = @ptrCast(@alignCast(owner.?));
        if (server.polkit_dialog) |old| old.destroy();
        if (server.locker != null) return agent.cancel();
        const output = server.output_layout.outputAt(server.input.cursor.x, server.input.cursor.y) orelse {
            agent.cancel();
            return;
        };
        const dialog = create(server, output, agent, action, message) catch {
            agent.cancel();
            return;
        };
        server.polkit_dialog = dialog;
        @import("../taskbar/preview.zig").closeAll(server);
        server.input.start_key = null;
        if (server.xwayland) |xwayland| xwayland.pointer_queue.reset(xwayland);
        @import("../extra_protocols.zig").rediwm_protocols_revoke(server.extra_protocols);
        // End active capture before any authentication pixels are presented.
        if (server.capture_mgr) |manager| manager.stopAll();
        server.world.overview.cancel(&server.world);
        server.switcher.cancel();
        server.screenshot_selector.cancel();
        server.input.clearGrab();
        server.input.pan_session = null;
        server.input.cursor_mode = .passthrough;
        server.input.active_buttons = 0;
        server.input.gesture = .none;
        server.input.finger_pan = false;
        server.world.cancelPan();
        var keyboards = server.input.keyboards.iterator(.forward);
        while (keyboards.next()) |keyboard| keyboard.cancelHardware();
        server.input.seat.keyboardEndGrab();
        server.input.seat.pointerEndGrab();
        server.input.window_menu.close();
        server.input.seat.keyboardClearFocus();
        server.input.seat.pointerClearFocus();
        server.input.setDefaultCursor();
        ui.input.reset();
        dialog.relayout();
        if (server.ipc) |ipc| @import("../ipc/events.zig").onPolkitPrompt(ipc, true);
    }
    fn create(server: *Server, output: *wlr.Output, agent: *Agent, action: []const u8, message: []const u8) !*Dialog {
        if (action.len > 4096 or message.len > 8192 or !std.unicode.utf8ValidateSlice(action) or !std.unicode.utf8ValidateSlice(message)) return error.InvalidDescription;
        const self = try gpa.create(Dialog);
        errdefer gpa.destroy(self);
        const memory = rediwm_polkit_secret_new() orelse return error.SecretMemory;
        errdefer rediwm_polkit_secret_free(memory);
        const owned_action = try gpa.dupe(u8, action);
        errdefer gpa.free(owned_action);
        const owned_message = try gpa.dupe(u8, message);
        errdefer gpa.free(owned_message);
        const scrim = try col.createRect(server.lock_tree, 0, 0, col.Straight.fromRgba(ui.theme.global.polkit_backdrop).premultiply());
        errdefer scrim.node.destroy();
        const node = try server.lock_tree.createSceneBuffer(null);
        errdefer node.node.destroy();
        node.setFilterMode(.bilinear);
        const caret = try CaretOverlay.create(server.lock_tree);
        errdefer caret.node.node.destroy();
        const trace = try Trace.create(server.lock_tree);
        self.* = .{ .server = server, .output = output, .scrim = scrim, .node = node, .caret = caret, .trace = trace, .memory = memory, .input = .{ .storage = @as([*]u8, @ptrCast(memory))[0..510] }, .action = owned_action, .message = owned_message, .account = agent.active.?.account };
        self.attempt = agent.active.?.attempt;
        if (self.attempt > 1) {
            set(&self.status, i18n.tr("Authentication failed. Please try again."));
            self.message_pending = true;
            self.status_error = true;
        } else set(&self.status, i18n.tr("Waiting for authentication service…"));
        return self;
    }
    pub fn destroy(self: *Dialog) void {
        const server = self.server;
        server.polkit_dialog = null;
        if (server.ipc) |ipc| @import("../ipc/events.zig").onPolkitPrompt(ipc, false);
        self.input.clear();
        rediwm_polkit_secret_free(self.memory);
        self.scrim.node.destroy();
        self.caret.destroy();
        self.trace.node.node.destroy();
        self.node.node.destroy();
        gpa.free(self.action);
        gpa.free(self.message);
        gpa.destroy(self);
        // Resolve the current toplevel rather than retaining a possibly dead one.
        if (server.locker == null) if (server.world.toplevels.first()) |top| server.world.focusSurface(top, null);
    }
    pub fn cancel(self: *Dialog) void {
        const server = self.server;
        if (server.polkit) |agent| agent.cancel();
        if (server.polkit_dialog) |dialog| dialog.destroy();
    }
    pub fn event(owner: ?*anyopaque, agent: *Agent, happened: Event) void {
        const server: *Server = @ptrCast(@alignCast(owner.?));
        const self = server.polkit_dialog orelse return;
        if (agent.restart) {
            self.input.clear();
            self.waiting = true;
        }
        switch (happened) {
            .success, .cancelled => {
                self.destroy();
                return;
            },
            .failure, .transport_error => {
                self.input.clear();
                self.waiting = true;
                self.ended = true;
                self.focus = .cancel;
                set(&self.status, if (happened == .failure) i18n.tr("Authentication failed.") else i18n.tr("Authentication service unavailable."));
            },
            .prompt_hidden, .prompt_visible => |prompt| {
                self.input.clear();
                self.hidden = happened == .prompt_hidden;
                self.waiting = false;
                self.focus = .input;
                set(&self.prompt, prompt);
                if (!self.message_pending) {
                    set(&self.status, i18n.tr("Administrator privileges are required to continue."));
                    self.status_error = false;
                }
                self.message_pending = false;
            },
            .info, .error_message => |message| {
                set(&self.status, message);
                self.message_pending = true;
                self.status_error = happened == .error_message;
            },
        }
        self.paint();
    }
    pub fn relayout(self: *Dialog) void {
        self.trace.hide();
        self.paint_ready = false;
        var box: wlr.Box = undefined;
        self.server.output_layout.getBox(self.output, &box);
        self.fit = @max(0.1, @min(1, @min(@as(f32, @floatFromInt(box.width - 24)) / 560, @as(f32, @floatFromInt(box.height - 24)) / 480)));
        self.panel_box.width = @intFromFloat(@round(560 * self.fit));
        self.panel_box.height = @intFromFloat(@round(480 * self.fit));
        self.panel_box.x = box.x + @divTrunc(box.width - self.panel_box.width, 2);
        self.panel_box.y = box.y + @divTrunc(box.height - self.panel_box.height, 2);
        self.node.node.setPosition(self.panel_box.x, self.panel_box.y);
        self.server.output_layout.getBox(null, &box);
        self.scrim.node.setPosition(box.x, box.y);
        self.scrim.setSize(box.width, box.height);
        self.paint();
    }
    fn submit(self: *Dialog) void {
        if (self.waiting) return;
        const agent = self.server.polkit orelse return;
        agent.respond(self.input.value()) catch {
            self.input.clear();
            set(&self.status, i18n.tr("Could not send response. Please try again."));
            self.paint();
            return;
        };
        self.input.clear();
        self.waiting = true;
        set(&self.status, i18n.tr("Authenticating…"));
        self.paint();
    }
    /// Only the response field repeats; a held Return must not answer twice.
    pub fn keyRepeats(self: *const Dialog, keysym: xkb.Keysym, utf8: []const u8) bool {
        return self.focus == .input and !self.waiting and @import("../input/repeat_keys.zig").editing(keysym, utf8);
    }

    pub fn key(self: *Dialog, sym: xkb.Keysym, utf8: []const u8, mods: wlr.Keyboard.ModifierMask) void {
        self.caret_edit_ms = anim.nowMs();
        if (sym == xkb.Keysym.Escape) return self.cancel();
        if (sym == xkb.Keysym.Tab or sym == xkb.Keysym.ISO_Left_Tab) {
            const order = self.focusOrder();
            const current = std.mem.indexOfScalar(Focus, &order, self.focus) orelse 0;
            self.focus = order[(current + (if (mods.shift or sym == xkb.Keysym.ISO_Left_Tab) @as(usize, 3) else 1)) % 4];
        } else if (self.focus == .action and mods.ctrl and sym == xkb.Keysym.c) {
            @import("../clipboard.zig").copyText(self.server, self.action);
        } else if (sym == xkb.Keysym.Return or sym == xkb.Keysym.KP_Enter or (sym == xkb.Keysym.space and self.focus != .input)) {
            if (self.focus == .cancel) return self.cancel();
            if (self.focus == .input or self.focus == .unlock) return self.submit();
        } else if (self.focus == .input and !self.waiting and !mods.alt and !mods.logo) {
            if (mods.ctrl) {
                if (sym == xkb.Keysym.u) self.input.clear();
            } else switch (sym) {
                xkb.Keysym.BackSpace => self.input.backspace(),
                xkb.Keysym.Delete => self.input.delete(),
                xkb.Keysym.Left => self.input.left(),
                xkb.Keysym.Right => self.input.right(),
                xkb.Keysym.Home => self.input.cursor = 0,
                xkb.Keysym.End => self.input.cursor = self.input.len,
                else => {
                    _ = self.input.insert(utf8);
                },
            }
        }
        self.paint();
    }
    /// Cancel and Authenticate, in the user's order. Authenticate is the
    /// declared Enter action from the field; it cannot run while waiting.
    fn footer(self: *const Dialog) Footer.Layout {
        const actions = [_]Footer.Action{
            .{ .id = .cancel, .role = .cancel },
            .{ .id = .unlock, .role = .primary, .enabled = !self.waiting },
        };
        return Footer.layout(&actions, ui.widgets.dialog_footer.preferred, footer_area, .{ .arrangement = .fill, .gap = 16, .height = footer_area.h });
    }

    fn focusOf(action: FooterAction) Focus {
        return switch (action) {
            .cancel => .cancel,
            .unlock => .unlock,
        };
    }

    /// Tab order: the field, the buttons as displayed, then the action id.
    fn focusOrder(self: *const Dialog) [4]Focus {
        const placed = self.footer();
        var order: [4]Focus = .{ .input, .cancel, .unlock, .action };
        for (placed.displayed(), 1..) |slot, i| order[i] = focusOf(slot.action.id);
        return order;
    }

    /// The preference changed while the dialog is open: a held button is
    /// released without acting, focus stays on the same control.
    pub fn footerOrderChanged(self: *Dialog) void {
        self.press.cancel();
        self.paint();
    }

    fn hit(self: *Dialog, lx: f64, ly: f64) ?Focus {
        const x = (lx - @as(f64, @floatFromInt(self.panel_box.x))) / self.fit;
        const y = (ly - @as(f64, @floatFromInt(self.panel_box.y))) / self.fit;
        if (x < 28 or x > 532) return null;
        if (y >= 126 and y <= 154) return .action;
        if (y >= field_box.y and y <= field_box.y + field_box.h) return .input;
        if (self.footer().slotAt(x, y)) |slot| return focusOf(slot.action.id);
        return null;
    }
    /// Panel-local, unscaled coordinates of a layout-space point.
    fn local(self: *const Dialog, lx: f64, ly: f64) struct { x: f64, y: f64 } {
        return .{
            .x = (lx - @as(f64, @floatFromInt(self.panel_box.x))) / self.fit,
            .y = (ly - @as(f64, @floatFromInt(self.panel_box.y))) / self.fit,
        };
    }
    pub fn button(self: *Dialog, down: bool, lx: f64, ly: f64) void {
        const point = self.local(lx, ly);
        const placed = self.footer();
        if (down) {
            if (self.hit(lx, ly)) |target| self.focus = target;
            _ = self.press.begin(&placed, point.x, point.y);
            self.paint();
        } else {
            const was_pressed = self.press.active();
            if (self.press.release(&placed, point.x, point.y)) |action| switch (action) {
                .cancel => return self.cancel(),
                .unlock => return self.submit(),
            };
            if (was_pressed) self.paint();
        }
    }
    fn label(renderer: *ui.paint.Renderer, value: []const u8, x: f32, y: f32, w: f32, h: f32, size: f32, color: [4]f32) void {
        renderer.drawText(x, y, w, h, .{ .content = value, .font_size = size, .color = color });
    }
    pub fn paint(self: *Dialog) void {
        const scale = self.output.scale * self.fit;
        const buf = PanelBuffer.create(560, 480, scale) catch return;
        // Echo-on prompts can rasterize a sensitive response; never pool pixels.
        buf.sensitive = true;
        var renderer = ui.paint.Renderer.init(buf.pixels, buf.width, buf.height, scale);
        const palette = ui.theme.shellPalette();
        renderer.palette = palette;
        const dialog = ui.widgets.dialog;
        // Pair shell text and controls with the shell background, kept opaque.
        var background = palette.window_bg;
        background[3] = 1;
        dialog.paintFrameWithBackground(&renderer, .{ .x = 0, .y = 0, .w = 560, .h = 480 }, background);
        dialog.paintHeader(&renderer, 28, 28, 504, .{
            .icon = .lock,
            .title = if (self.hidden) i18n.tr("Enter Password") else i18n.tr("Authentication"),
            .subtitle = i18n.tr("Authentication required"),
        });
        label(&renderer, self.message, 28, 100, 504, 28, 15, palette.fg);
        if (self.focus == .action) renderer.fillRect(26, 129, 508, 24, .{ .color = .{ palette.accent[0], palette.accent[1], palette.accent[2], 0.16 }, .radius = 4 });
        label(&renderer, self.action, 28, 128, 504, 26, 12, palette.dim);
        dialog.paintInset(&renderer, .{ .x = 28, .y = 170, .w = 504, .h = 72 });
        ui.widgets.avatar.paint(&renderer, 44, 185, 42, .{});
        const name = std.mem.sliceTo(&self.account.name, 0);
        label(&renderer, if (name.len != 0) name else self.account.username(), 100, 181, 404, 28, 18, palette.fg);
        label(&renderer, self.account.username(), 100, 209, 404, 22, 13, palette.dim);
        label(&renderer, std.mem.sliceTo(&self.prompt, 0), 28, 252, 504, 24, 14, palette.dim);
        const field = ui.widgets.field.paintSecret(&renderer, field_box, .{ .size = .lg }, .{
            .focused = self.focus == .input,
            .disabled = self.waiting,
            .revealed = !self.hidden,
            .external_caret = true,
        }, &self.input, if (self.waiting) i18n.tr("Waiting…") else i18n.tr("Enter your response"));
        label(&renderer, std.mem.sliceTo(&self.status, 0), 28, 350, 504, 28, 13, if (self.ended or self.status_error) palette.danger else palette.dim);
        var attempt_text: [32]u8 = undefined;
        const attempt = i18n.fmt(&attempt_text, i18n.tr("Attempt {attempt} of 3"), .{ .attempt = self.attempt }) catch "";
        label(&renderer, attempt, 28, 379, 504, 20, 11, palette.dim);
        const buttons = ui.widgets.button;
        const placed = self.footer();
        for (placed.displayed()) |slot| {
            const id = slot.action.id;
            buttons.paint(&renderer, slot.rect, switch (id) {
                .cancel => .{ .size = .lg, .label = if (self.ended) i18n.tr("Close") else i18n.tr("Cancel") },
                .unlock => .{ .variant = .primary, .size = .lg, .label = i18n.tr("Authenticate") },
            }, .{
                .pointer = if (!slot.action.enabled) .disabled else if (self.press.id == id) .press else .idle,
                .focused = self.focus == focusOf(id),
            });
        }
        buf.publish(self.node, scale, null);
        self.paint_ready = true;
        self.node.setDestSize(self.panel_box.width, self.panel_box.height);
        buf.base.drop();
        self.caret.update(anim.nowMs(), if (field.caret) |place| .{
            .caret = place,
            .origin_x = @floatFromInt(self.panel_box.x),
            .origin_y = @floatFromInt(self.panel_box.y),
            .factor = self.fit,
            .scale = self.output.scale,
            .color = palette.caretColor(),
        } else null, self.caret_edit_ms);
        self.output.scheduleFrame();
    }

    /// The caret's blink and glide, from the output's frame handler.
    pub fn frame(self: *Dialog, now_ms: i64) bool {
        const target: ?Trace.Box = if (self.server.polkit_dialog == self and self.server.locker == null and
            self.paint_ready and self.node.node.enabled and self.focus == .input and !self.waiting and !self.ended and
            self.server.config.compositor.text_field_focus_trace and field_trace.ownsKeys(self.server, .polkit)) .{
            .x = @as(f32, @floatFromInt(self.panel_box.x)) + field_box.x * self.fit,
            .y = @as(f32, @floatFromInt(self.panel_box.y)) + field_box.y * self.fit,
            .w = field_box.w * self.fit, .h = field_box.h * self.fit,
            .radius = ui.widgets.field.metrics(.lg, ui.theme.shellPalette()).radius * self.fit,
            .scale = self.output.scale,
        } else null;
        const tracing = self.trace.frame(now_ms, target);
        return self.caret.frame(now_ms) or tracing;
    }
};
fn set(out: []u8, value: []const u8) void {
    @memset(out, 0);
    var length = @min(out.len - 1, value.len);
    while (length > 0 and length < value.len and value[length] & 0xc0 == 0x80) length -= 1;
    @memcpy(out[0..length], value[0..length]);
    for (out[0..length]) |*byte| if (byte.* < 32 or byte.* == 127) {
        byte.* = ' ';
    };
}
