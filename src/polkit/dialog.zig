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
const Focus = enum { input, reveal, details, cancel, unlock, action };
const Rect = ui.widgets.field.Rect;
const FooterAction = enum { cancel, unlock };
const Footer = ui.widgets.dialog_footer.Footer(FooterAction);
const width = 460;
const pad = 20;
const inner = width - 2 * pad;
const field_box: Rect = .{ .x = pad, .y = pad + ui.widgets.dialog.badge + 14, .w = inner, .h = ui.widgets.field.metrics(.md, .{}).height };
const details_box: Rect = .{ .x = pad, .y = field_box.y + field_box.h + 44, .w = 112, .h = ui.widgets.button.metrics(.md, .{}).height };
const footer_area: Rect = .{ .x = width - pad - 270, .y = details_box.y, .w = 270, .h = details_box.h };
const collapsed_height = details_box.y + details_box.h + pad;
const row_height = 26;
const Row = enum { request, action, user, uid };
const request_extra = 16;

fn rowBox(row: Row) Rect {
    const offset = if (row == .request) @as(f32, 0) else request_extra;
    return .{
        .x = pad,
        .y = collapsed_height + 12 + row_height * @as(f32, @floatFromInt(@backingInt(row))) + offset,
        .w = inner,
        .h = if (row == .request) row_height + request_extra else row_height,
    };
}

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
    revealed: bool = false,
    expanded: bool = false,
    accessory_press: ?Focus = null,
    details_control: ui.button_interaction.Control = .{},
    controls: [2]ui.button_interaction.Control = @splat(.{}),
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
        server.laser.noteInput(server, anim.nowMs());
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
        if (server.locker == null) if (server.world.toplevels.first()) |top| if (!top.desktop_hidden) server.world.focusSurface(top, null);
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
            .success, .canceled => {
                self.destroy();
                return;
            },
            .failure, .transport_error => {
                self.input.clear();
                self.waiting = true;
                self.ended = true;
                self.revealed = false;
                self.focus = .cancel;
                set(&self.status, if (happened == .failure) i18n.tr("Authentication failed.") else i18n.tr("Authentication service unavailable."));
            },
            .prompt_hidden, .prompt_visible => |prompt| {
                self.input.clear();
                self.revealed = false;
                self.accessory_press = null;
                self.hidden = happened == .prompt_hidden;
                self.waiting = false;
                self.focus = .input;
                set(&self.prompt, prompt);
                if (!self.message_pending) {
                    self.status[0] = 0;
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
    fn height(self: *const Dialog) f32 {
        const last = rowBox(.uid);
        return if (self.expanded) last.y + last.h + pad else collapsed_height;
    }

    pub fn relayout(self: *Dialog) void {
        self.press.cancel();
        self.accessory_press = null;
        self.trace.hide();
        self.paint_ready = false;
        var box: wlr.Box = undefined;
        self.server.output_layout.getBox(self.output, &box);
        self.fit = @max(0.1, @min(1, @min(@as(f32, @floatFromInt(box.width - 24)) / width, @as(f32, @floatFromInt(box.height - 24)) / self.height())));
        self.panel_box.width = @intFromFloat(@round(width * self.fit));
        self.panel_box.height = @intFromFloat(@round(self.height() * self.fit));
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
            self.revealed = false;
            self.status_error = true;
            set(&self.status, i18n.tr("Could not send response. Please try again."));
            self.paint();
            return;
        };
        self.input.clear();
        self.revealed = false;
        self.status_error = false;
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
            var storage: [6]Focus = undefined;
            const order = self.focusOrder(&storage);
            const current = std.mem.indexOfScalar(Focus, order, self.focus) orelse 0;
            self.focus = order[(current + (if (mods.shift or sym == xkb.Keysym.ISO_Left_Tab) order.len - 1 else 1)) % order.len];
        } else if (self.focus == .action and mods.ctrl and sym == xkb.Keysym.c) {
            @import("../clipboard.zig").copyText(self.server, self.action);
        } else if (sym == xkb.Keysym.Return or sym == xkb.Keysym.KP_Enter or (sym == xkb.Keysym.space and self.focus != .input)) {
            if (self.focus == .details or self.focus == .reveal) return self.toggle(self.focus);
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
        return Footer.layout(&actions, ui.widgets.dialog_footer.preferred, footer_area, .{ .arrangement = .fill, .gap = 10, .height = footer_area.h });
    }

    fn focusOf(action: FooterAction) Focus {
        return switch (action) {
            .cancel => .cancel,
            .unlock => .unlock,
        };
    }

    fn focusOrder(self: *const Dialog, order: *[6]Focus) []const Focus {
        var count: usize = 0;
        for ([_]Focus{ .input, .reveal, .details }) |target| {
            if (self.waiting and target != .details) continue;
            if (target == .reveal and !self.hidden) continue;
            order[count] = target;
            count += 1;
        }
        const placed = self.footer();
        for (placed.displayed()) |slot| {
            if (!slot.action.enabled) continue;
            order[count] = focusOf(slot.action.id);
            count += 1;
        }
        if (self.expanded) {
            order[count] = .action;
            count += 1;
        }
        return order[0..count];
    }

    fn toggle(self: *Dialog, target: Focus) void {
        if (target == .details) {
            self.expanded = !self.expanded;
            self.relayout();
        } else if (self.hidden and !self.waiting) {
            self.revealed = !self.revealed;
            self.paint();
        }
    }

    /// The preference changed while the dialog is open: a held button is
    /// released without acting, focus stays on the same control.
    pub fn footerOrderChanged(self: *Dialog) void {
        self.press.cancel();
        self.paint();
    }

    fn fieldOptions(self: *const Dialog) ui.widgets.field.Options {
        return .{ .trailing = if (self.hidden) .reveal else .none };
    }

    fn hit(self: *const Dialog, x: f64, y: f64) ?Focus {
        if (self.expanded and inside(rowBox(.action), x, y)) return .action;
        if (inside(details_box, x, y)) return .details;
        if (!self.waiting and inside(field_box, x, y)) {
            const slots = ui.widgets.field.arrange(field_box, self.fieldOptions(), ui.theme.shellPalette());
            if (slots.trailing) |eye| if (inside(eye, x, y)) return .reveal;
            return .input;
        }
        if (self.footer().hit(x, y)) |id| return focusOf(id);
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
            self.accessory_press = null;
            if (self.hit(point.x, point.y)) |target| {
                if (target == .details or target == .reveal) self.accessory_press = target;
                self.focus = if (target == .reveal) .input else target;
            }
            _ = self.press.begin(&placed, point.x, point.y);
            self.paint();
        } else {
            if (self.accessory_press) |target| {
                self.accessory_press = null;
                if (self.hit(point.x, point.y) == target) return self.toggle(target);
                return self.paint();
            }
            const was_pressed = self.press.active();
            if (self.press.release(&placed, point.x, point.y)) |action| switch (action) {
                .cancel => return self.cancel(),
                .unlock => return self.submit(),
            };
            if (was_pressed) self.paint();
        }
    }
    fn stepButtons(self: *Dialog, now: i64) ui.button_interaction.Frame {
        const point = self.local(self.server.input.cursor.x, self.server.input.cursor.y);
        var feedback = ui.button_interaction.Frame.init(now, .{ .x = 0, .y = 0, .w = width, .h = self.height() }, point.x, point.y);
        feedback.update(&self.details_control, details_box, .ghost, .{
            .pointer = if (self.accessory_press == .details) .press else .idle,
            .focused = self.focus == .details,
        });
        const placed = self.footer();
        for (placed.displayed()) |slot| {
            const id = slot.action.id;
            feedback.update(&self.controls[slot.declared], slot.rect, if (id == .unlock) .primary else .secondary, .{
                .pointer = if (!slot.action.enabled) .disabled else if (self.press.id == id) .press else .idle,
                .focused = self.focus == focusOf(id),
            });
        }
        return feedback;
    }

    fn paintDetails(self: *Dialog, renderer: *ui.paint.Renderer) void {
        const palette = renderer.palette.?;
        renderer.fillRect(pad, collapsed_height, inner, 1, .{ .color = palette.window_border });
        var uid: [16]u8 = undefined;
        const rows = [_]struct { id: Row, label: []const u8, value: []const u8 }{
            .{ .id = .request, .label = i18n.tr("Request"), .value = self.message },
            .{ .id = .action, .label = i18n.tr("Action"), .value = self.action },
            .{ .id = .user, .label = i18n.tr("User"), .value = self.account.username() },
            .{ .id = .uid, .label = i18n.tr("User ID"), .value = std.fmt.bufPrint(&uid, "{d}", .{self.account.uid}) catch unreachable },
        };
        for (rows) |row| {
            const box = rowBox(row.id);
            if (row.id == .action and self.focus == .action) renderer.fillRect(box.x, box.y, box.w, box.h, .{ .color = .{ palette.accent[0], palette.accent[1], palette.accent[2], 0.16 }, .radius = 4 });
            renderer.drawText(box.x + 4, box.y, 96, box.h, .{ .content = row.label, .font_size = palette.font_size, .color = palette.dim });
            const value: ui.layout.TextStyle = .{ .content = row.value, .font_size = palette.font_size, .color = palette.fg };
            const area: Rect = .{ .x = box.x + 108, .y = box.y, .w = box.w - 108, .h = box.h };
            if (row.id == .request) {
                ui.widgets.dialog.paintTwoLines(renderer, area, value, null);
            } else renderer.drawText(area.x, area.y, area.w, area.h, value);
        }
    }

    pub fn paint(self: *Dialog) void {
        const scale = self.output.scale * self.fit;
        const buf = PanelBuffer.create(width, @intFromFloat(self.height()), scale) catch return;
        // Echo-on prompts can rasterize a sensitive response; never pool pixels.
        buf.sensitive = true;
        var renderer = ui.paint.Renderer.init(buf.pixels, buf.width, buf.height, scale);
        const palette = ui.theme.shellPalette();
        renderer.palette = palette;
        const dialog = ui.widgets.dialog;
        var background = palette.window_bg;
        background[3] = 1;
        dialog.paintFrameWithBackground(&renderer, .{ .x = 0, .y = 0, .w = width, .h = self.height() }, background);
        const name = std.mem.sliceTo(&self.account.name, 0);
        const identity = if (name.len != 0) name else self.account.username();
        var subtitle: [512]u8 = undefined;
        dialog.paintHeader(&renderer, pad, pad, inner, .{
            .icon = .shield,
            .compact = true,
            .title = if (std.mem.eql(u8, self.action, "org.rediwm.firewall.manage")) i18n.tr("Change firewall settings") else if (self.message.len != 0) self.message else self.action,
            .subtitle = i18n.fmt(&subtitle, i18n.tr("Authenticate as {name}"), .{ .name = identity }) catch identity,
        });
        // PAM words the prompt, in English unless the system has this locale.
        const prompt = std.mem.trimEnd(u8, std.mem.sliceTo(&self.prompt, 0), " :");
        const field = ui.widgets.field.paintSecret(&renderer, field_box, self.fieldOptions(), .{
            .focused = self.focus == .input,
            .disabled = self.waiting,
            .invalid = self.status_error or self.ended,
            .revealed = !self.hidden or self.revealed,
            .trailing_focused = self.focus == .reveal,
            .external_caret = true,
        }, &self.input, if (self.waiting) i18n.tr("Waiting…") else if (std.mem.eql(u8, prompt, "Password")) i18n.tr("Password") else if (prompt.len != 0) prompt else i18n.tr("Enter your response"));
        var attempt_text: [96]u8 = undefined;
        const attempt = i18n.fmt(&attempt_text, i18n.tr("Attempt {attempt} of 3"), .{ .attempt = self.attempt }) catch "";
        const attempt_style: ui.layout.TextStyle = .{ .content = attempt, .font_size = palette.font_size, .color = palette.dim };
        const status_y = field_box.y + field_box.h;
        const status_h = details_box.y - status_y;
        const attempt_w = @min(inner / 2, @ceil(renderer.textWidth(attempt_style)) + 2);
        renderer.drawText(width - pad - attempt_w, status_y, attempt_w, status_h, attempt_style);
        renderer.drawText(pad, status_y, inner - attempt_w - 8, status_h, .{ .content = std.mem.sliceTo(&self.status, 0), .font_size = palette.font_size, .color = if (self.ended or self.status_error) palette.danger else palette.dim });
        _ = self.stepButtons(anim.nowMs());
        const buttons = ui.widgets.button;
        buttons.paint(&renderer, details_box, .{
            .variant = .ghost, .leading_icon = if (self.expanded) .chevron_down else .chevron_right, .label = i18n.tr("Details"),
        }, self.details_control.state);
        const placed = self.footer();
        for (placed.displayed()) |slot| {
            buttons.paint(&renderer, slot.rect, switch (slot.action.id) {
                .cancel => .{ .label = if (self.ended) i18n.tr("Close") else i18n.tr("Cancel") },
                .unlock => .{ .variant = .primary, .label = i18n.tr("Authenticate") },
            }, self.controls[slot.declared].state);
        }
        if (self.expanded) self.paintDetails(&renderer);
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
            .radius = ui.widgets.field.metrics(.md, ui.theme.shellPalette()).radius * self.fit,
            .scale = self.output.scale,
        } else null;
        const tracing = self.trace.frame(now_ms, self.server.laser.rim, target);
        const feedback = self.stepButtons(now_ms);
        if (!feedback.damage.isEmpty()) self.paint();
        return self.caret.frame(now_ms) or tracing or feedback.active;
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

fn inside(box: Rect, x: f64, y: f64) bool {
    return x >= box.x and x < box.x + box.w and y >= box.y and y < box.y + box.h;
}
