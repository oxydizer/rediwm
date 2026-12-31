const std = @import("std");
const alloc = std.heap.c_allocator;
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const R = wl.Resource;
const Client = wl.Client;
const Parent = ?*c.struct_zwp_text_input_v3;
const Field = struct {
    text: ?[:0]u8 = null,
    cursor: i32 = 0,
    anchor: i32 = 0,
    hints: u32 = 0,
    purpose: u32 = 0,
    cause: u32 = 0,
    content: bool = false,
    rect: ?c.struct_rediwm_snap = null,

    fn reset(self: *Field) void {
        if (self.text) |s| {
            std.crypto.secureZero(u8, s);
            alloc.free(s);
        }
        self.* = .{};
    }
};
const Input = struct {
    seat: *c.struct_seat,
    link: c.struct_wl_list = .{},
    resource: R = null,
    entered: [*c]c.struct_surface = null,
    parent: Parent = null,
    pending: Field = .{},
    current: Field = .{},
    change: enum { unchanged, enable, disable } = .unchanged,
    enabled: u64 = 0,
    commits: u32 = 0,
    parent_commits: u32 = 0,
    x: i32 = 0,
    y: i32 = 0,
    inside: bool = false,

    fn publish(self: *Input, initial: bool) void {
        const p = self.parent;
        const f = &self.current;
        if (initial) c.zwp_text_input_v3_enable(p);
        if (f.text) |s| c.zwp_text_input_v3_set_surrounding_text(p, s.ptr, f.cursor, f.anchor);
        if (f.content) c.zwp_text_input_v3_set_content_type(p, f.hints, f.purpose);
        if (f.cause != 0) c.zwp_text_input_v3_set_text_change_cause(p, f.cause);
        f.cause = 0;
        const box = self.entered.*.visual.box;
        self.x = box.x;
        self.y = box.y;
        if (f.rect) |r| c.zwp_text_input_v3_set_cursor_rectangle(p, c.rediwm_node_coordinate(@as(i64, self.x) + r.x), c.rediwm_node_coordinate(@as(i64, self.y) + r.y), r.width, r.height);
        c.zwp_text_input_v3_commit(p);
        self.parent_commits +%= 1;
        c.nested_flush(self.seat.server);
    }
};

fn from(data: ?*anyopaque) *Input {
    return @ptrCast(@alignCast(data.?));
}
fn enter(data: ?*anyopaque, _: Parent, _: ?*c.struct_wl_surface) callconv(.c) void {
    const input = from(data);
    input.inside = true;
    input.publish(true);
}
fn leave(data: ?*anyopaque, p: Parent, _: ?*c.struct_wl_surface) callconv(.c) void {
    const input = from(data);
    if (!input.inside) return;
    input.inside = false;
    c.zwp_text_input_v3_disable(p);
    c.zwp_text_input_v3_commit(p);
    input.parent_commits +%= 1;
    if (input.seat.server.*.publish != null) c.nested_flush(input.seat.server);
}
fn preedit(data: ?*anyopaque, _: Parent, s: [*c]const u8, b: i32, e: i32) callconv(.c) void {
    const input = from(data);
    if (input.inside) c.zwp_text_input_v3_send_preedit_string(input.resource, s, b, e);
}
fn string(data: ?*anyopaque, _: Parent, s: [*c]const u8) callconv(.c) void {
    const input = from(data);
    if (input.inside) c.zwp_text_input_v3_send_commit_string(input.resource, s);
}
fn delete(data: ?*anyopaque, _: Parent, b: u32, a: u32) callconv(.c) void {
    const input = from(data);
    if (input.inside) c.zwp_text_input_v3_send_delete_surrounding_text(input.resource, b, a);
}
fn done(data: ?*anyopaque, _: Parent, serial: u32) callconv(.c) void {
    const input = from(data);
    // Caret moves and focus recovery add parent-only commits. Preserve reply lag.
    const lag = input.parent_commits -% serial;
    if (input.inside) c.zwp_text_input_v3_send_done(input.resource, input.commits -% lag);
}
const events = c.struct_zwp_text_input_v3_listener{ .enter = enter, .leave = leave, .preedit_string = preedit, .commit_string = string, .delete_surrounding_text = delete, .done = done };

fn active(relay: *c.struct_text_relay) ?*Input {
    return @ptrCast(@alignCast(relay.active));
}
fn deactivate(relay: *c.struct_text_relay) void {
    if (relay.direct) {
        if (relay.active == null and relay.shell_token == 0) return;
        relay.active = null;
        if (directMethod(relay)) |method| {
            if (relay.shell_token != 0) {
                const host = method.seat.server.*.desktop_input;
                if (host != null) if (host.*.ime_clear) |clear| clear(host.*.context, relay.shell_token);
            }
            relay.shell_token = 0;
            method.deactivate();
        } else relay.shell_token = 0;
        return;
    }
    const input = active(relay) orelse return;
    leave(input, input.parent, null);
    c.zwp_text_input_v3_destroy(input.parent);
    input.parent = null;
    input.parent_commits = 0;
    relay.active = null;
    if (input.seat.server.*.publish != null) c.nested_flush(input.seat.server);
}

fn shellField(seat: *c.struct_seat) ?c.struct_desktop_ime_field {
    if (!seat.text.direct or !seat.active or !seat.desktop_focus or seat.server.*.locker != null) return null;
    const host = seat.server.*.desktop_input;
    if (host == null or host.*.ime_apply == null or host.*.ime_clear == null) return null;
    const query = host.*.ime_field orelse return null;
    var field: c.struct_desktop_ime_field = .{};
    if (!query(host.*.context, &field) or field.token == 0) return null;
    return field;
}

// Give each focused field its own proxy so stale replies cannot cross clients.
fn syncFields(seat: *c.struct_seat, changed: ?*Input) void {
    const relay = &seat.text;
    var best: ?*Input = null;
    var it = wl.Iterator(Input, "link").init(&relay.inputs);
    while (it.next()) |input| {
        var target = seat.focus;
        if (seat.server.*.locker != null or (relay.direct and (!seat.active or seat.desktop_focus)) or (target != null and (target.*.base == null or c.wl_resource_get_client(target.*.base) != c.wl_resource_get_client(input.resource)))) target = null;
        if (input.entered != target) {
            if (active(relay) == input) deactivate(relay);
            if (input.entered != null and input.entered.*.base != null) c.zwp_text_input_v3_send_leave(input.resource, input.entered.*.base);
            if (relay.direct) {
                // Direct clients must enable afresh for each entered surface.
                // A previous field's text and enable cannot cross a focus epoch.
                input.current.reset();
                input.pending.reset();
                input.enabled = 0;
                input.change = .unchanged;
            }
            input.entered = target;
            if (target != null) c.zwp_text_input_v3_send_enter(input.resource, target.*.base);
        }
        if (target != null and input.enabled != 0 and (best == null or input.enabled > best.?.enabled)) best = input;
    }
    // Do not fall back to another enabled object when the newest focused
    // field is sensitive. No previous field's text may escape on that path.
    if (relay.direct) if (best) |field| {
        if (sensitive(&field.current)) best = null;
    };
    if (relay.direct) {
        if (shellField(seat)) |field| {
            if (active(relay)) |old| {
                clearComposition(old);
                deactivate(relay);
            }
            const method = directMethod(relay) orelse return;
            if (relay.shell_token == field.token and !field.interrupted) return;
            deactivate(relay);
            // Reset an interruption before the newly activated compose epoch.
            if (field.interrupted) {
                const host = seat.server.*.desktop_input;
                host.*.ime_clear.?(host.*.context, field.token);
            }
            relay.shell_token = field.token;
            method.activate();
            method.done();
            return;
        }
        if (relay.shell_token != 0) deactivate(relay);
    }
    if (active(relay) != best) {
        if (relay.direct) if (active(relay)) |old| clearComposition(old);
        deactivate(relay);
    }
    const field = best orelse return;
    if (relay.direct) {
        const method = directMethod(relay) orelse return;
        const initial = active(relay) != field;
        if (initial) {
            relay.active = @ptrCast(field);
            method.activate();
        }
        if (initial or field == changed) method.publish(field);
        return;
    }
    if (seat.parent == null) return;
    if (field.parent == null) {
        field.parent = c.zwp_text_input_manager_v3_get_text_input(relay.manager, seat.parent) orelse return c.wl_resource_post_no_memory(field.resource);
        relay.active = @ptrCast(field);
        _ = c.zwp_text_input_v3_add_listener(field.parent, &events, field);
        c.nested_flush(seat.server);
    } else if (field.inside) {
        const box = field.entered.*.visual.box;
        if (field == changed or (field.current.rect != null and (field.x != box.x or field.y != box.y))) field.publish(false);
    }
}
export fn text_sync(seat: *c.struct_seat) void {
    if (seat.server.*.publish != null and (seat.text.direct or seat.text.manager != null)) syncFields(seat, null);
}

fn enable(_: Client, r: R) callconv(.c) void {
    const input = wl.owner(Input, r).?;
    input.pending.reset();
    input.change = .enable;
}
fn disable(_: Client, r: R) callconv(.c) void {
    const input = wl.owner(Input, r).?;
    input.pending.reset();
    input.change = .disable;
}
fn surrounding(client: Client, r: R, s: [*c]const u8, cursor: i32, anchor: i32) callconv(.c) void {
    if (s == null) return;
    const bytes = std.mem.span(s);
    if (bytes.len > 4000 or cursor < 0 or anchor < 0 or cursor > bytes.len or anchor > bytes.len or !std.unicode.utf8ValidateSlice(bytes) or !boundary(bytes, @intCast(cursor)) or !boundary(bytes, @intCast(anchor))) return;
    const pending = &wl.owner(Input, r).?.pending;
    const copy = alloc.dupeSentinel(u8, bytes, 0) catch return c.wl_client_post_no_memory(client);
    if (pending.text) |old| {
        std.crypto.secureZero(u8, old);
        alloc.free(old);
    }
    pending.text = copy;
    pending.cursor = cursor;
    pending.anchor = anchor;
}
fn cause(_: Client, r: R, value: u32) callconv(.c) void {
    wl.owner(Input, r).?.pending.cause = value;
}
fn content(_: Client, r: R, hints: u32, purpose: u32) callconv(.c) void {
    const pending = &wl.owner(Input, r).?.pending;
    pending.content = true;
    pending.hints = hints;
    pending.purpose = purpose;
}
fn rectangle(_: Client, r: R, x: i32, y: i32, w: i32, h: i32) callconv(.c) void {
    wl.owner(Input, r).?.pending.rect = .{ .x = x, .y = y, .width = w, .height = h };
}
fn commit(_: Client, r: R) callconv(.c) void {
    const input = wl.owner(Input, r).?;
    const f = &input.current;
    const p = &input.pending;
    input.commits +%= 1;
    if (input.seat.text.direct and (input.entered == null or input.entered != input.seat.focus or !input.seat.active or input.seat.server.*.locker != null)) {
        input.current.reset();
        input.pending.reset();
        input.change = .unchanged;
        input.enabled = 0;
        return;
    }
    switch (input.change) {
        .enable => {
            if (input.enabled == 0) f.reset();
            input.seat.text.order +%= 1;
            input.enabled = input.seat.text.order;
        },
        .disable => {
            f.reset();
            input.enabled = 0;
        },
        .unchanged => {},
    }
    input.change = .unchanged;
    if (p.text) |s| {
        if (f.text) |old| {
            std.crypto.secureZero(u8, old);
            alloc.free(old);
        }
        f.text = s;
        p.text = null;
        f.cursor = p.cursor;
        f.anchor = p.anchor;
    }
    if (p.content) {
        f.content = true;
        f.hints = p.hints;
        f.purpose = p.purpose;
    }
    if (p.rect) |rect| f.rect = rect;
    f.cause = p.cause;
    p.reset();
    syncFields(input.seat, input);
}
fn gone(r: R) callconv(.c) void {
    const input = wl.owner(Input, r).?;
    const seat = input.seat;
    if (active(&seat.text) == input) deactivate(&seat.text);
    c.wl_list_remove(&input.link);
    input.pending.reset();
    input.current.reset();
    alloc.destroy(input);
    text_sync(seat);
}
const requests = c.struct_zwp_text_input_v3_interface{ .destroy = wl.destroy_request, .enable = enable, .disable = disable, .commit = commit, .set_surrounding_text = surrounding, .set_text_change_cause = cause, .set_content_type = content, .set_cursor_rectangle = rectangle };
fn getInput(client: Client, _: R, id: u32, binding: R) callconv(.c) void {
    const input = alloc.create(Input) catch return c.wl_client_post_no_memory(client);
    input.* = .{ .seat = wl.owner(c.struct_seat, binding).? };
    input.resource = wl.create_resource(client, id, &c.zwp_text_input_v3_interface, &requests, input, gone);
    if (input.resource == null) return alloc.destroy(input);
    c.wl_list_insert(&input.seat.text.inputs, &input.link);
    text_sync(input.seat);
}
const manager = c.struct_zwp_text_input_manager_v3_interface{ .destroy = wl.destroy_request, .get_text_input = getInput };
fn bind(client: Client, data: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
    _ = wl.create_resource(client, id, &c.zwp_text_input_manager_v3_interface, &manager, data, null);
}
export fn text_bind_parent(seat: *c.struct_seat, registry: ?*c.struct_wl_registry, name: u32) void {
    if (seat.text.manager != null) return;
    seat.text.manager = @ptrCast(c.wl_registry_bind(registry, name, &c.zwp_text_input_manager_v3_interface, 1) orelse return);
    if (c.wl_global_create(seat.server.*.display, &c.zwp_text_input_manager_v3_interface, 1, seat, bind) == null) {
        seat.server.*.failed = 1;
        c.wl_display_terminate(seat.server.*.display);
    }
}
export fn text_finish(seat: *c.struct_seat) void {
    deactivate(&seat.text);
    if (seat.text.direct) {
        if (seat.server.*.ime_refresh_idle) |idle| _ = c.wl_event_source_remove(idle);
        seat.server.*.ime_refresh_idle = null;
        seat.server.*.ime_order = null;
    }
    if (seat.text.manager != null) c.zwp_text_input_manager_v3_destroy(seat.text.manager);
}

fn boundary(bytes: []const u8, offset: usize) bool {
    return offset <= bytes.len and (offset == bytes.len or bytes[offset] & 0xc0 != 0x80);
}

fn sensitive(field: *const Field) bool {
    return field.content and (field.hints & (c.ZWP_TEXT_INPUT_V3_CONTENT_HINT_HIDDEN_TEXT | c.ZWP_TEXT_INPUT_V3_CONTENT_HINT_SENSITIVE_DATA) != 0 or
        field.purpose == c.ZWP_TEXT_INPUT_V3_CONTENT_PURPOSE_PASSWORD or field.purpose == c.ZWP_TEXT_INPUT_V3_CONTENT_PURPOSE_PIN);
}

const Pending = struct {
    preedit: ?[:0]u8 = null,
    commit_text: ?[:0]u8 = null,
    begin: i32 = 0,
    end: i32 = 0,
    before: u32 = 0,
    after: u32 = 0,

    fn reset(self: *Pending) void {
        if (self.preedit) |s| {
            std.crypto.secureZero(u8, s);
            alloc.free(s);
        }
        if (self.commit_text) |s| {
            std.crypto.secureZero(u8, s);
            alloc.free(s);
        }
        self.* = .{};
    }
};

const Method = struct {
    seat: *c.struct_seat,
    resource: R,
    grab: R = null,
    virtual: ?*Virtual = null,
    popups: std.ArrayList(*ImePopup) = .empty,
    serial: u32 = 0,
    enabled: bool = false,
    pending: Pending = .{},
    held: [768]bool = @splat(false),
    shell_forward: [768]bool = @splat(false),

    fn done(self: *Method) void {
        self.serial +%= 1;
        c.zwp_input_method_v2_send_done(self.resource);
    }

    fn activate(self: *Method) void {
        self.pending.reset();
        self.shell_forward = @splat(false);
        self.enabled = true;
        c.zwp_input_method_v2_send_activate(self.resource);
        if (self.popups.items.len != 0) schedulePopup(self.seat.server);
        if (self.grab != null) self.sendModifiers();
    }

    fn publish(self: *Method, input: *Input) void {
        const field = &input.current;
        if (field.text) |s| c.zwp_input_method_v2_send_surrounding_text(self.resource, s.ptr, @intCast(field.cursor), @intCast(field.anchor));
        if (field.content) c.zwp_input_method_v2_send_content_type(self.resource, field.hints, field.purpose);
        c.zwp_input_method_v2_send_text_change_cause(self.resource, field.cause);
        field.cause = 0;
        self.done();
        if (self.popups.items.len != 0) schedulePopup(self.seat.server);
    }

    fn releaseHeld(self: *Method) void {
        if (self.grab != null) for (&self.held, 0..) |*held, code| {
            if (!held.*) continue;
            held.* = false;
            c.zwp_input_method_keyboard_grab_v2_send_key(self.grab, nextSerial(self.seat), 0, @intCast(code), c.WL_KEYBOARD_KEY_STATE_RELEASED);
        };
        self.held = @splat(false);
    }

    fn deactivate(self: *Method) void {
        self.pending.reset();
        self.shell_forward = @splat(false);
        if (!self.enabled) return;
        self.releaseHeld();
        if (self.virtual) |keyboard| keyboard.retire();
        self.enabled = false;
        for (self.popups.items) |popup| popup.hide();
        if (self.popups.items.len != 0) schedulePopup(self.seat.server);
        c.zwp_input_method_v2_send_deactivate(self.resource);
        self.done();
    }

    fn liveInput(self: *Method) ?*Input {
        const seat = self.seat;
        if (!self.enabled or !seat.active or seat.desktop_focus or seat.server.*.locker != null or directMethod(&seat.text) != self) return null;
        const input = active(&seat.text) orelse return null;
        if (input.enabled == 0 or input.entered == null or input.entered != seat.focus or sensitive(&input.current)) return null;
        return input;
    }

    fn liveShell(self: *Method) ?c.struct_desktop_ime_field {
        if (!self.enabled or directMethod(&self.seat.text) != self or self.seat.text.shell_token == 0) return null;
        const field = shellField(self.seat) orelse return null;
        if (field.token != self.seat.text.shell_token or field.interrupted) return null;
        return field;
    }

    fn live(self: *Method) bool {
        return self.liveInput() != null or self.liveShell() != null;
    }

    fn sendKeymap(self: *Method) void {
        const seat = self.seat;
        if (self.grab == null or seat.keymap < 0 or seat.size == 0) return;
        c.zwp_input_method_keyboard_grab_v2_send_keymap(self.grab, seat.format, seat.keymap, seat.size);
    }

    fn sendRepeat(self: *Method) void {
        if (self.grab != null) c.zwp_input_method_keyboard_grab_v2_send_repeat_info(self.grab, @max(0, self.seat.rate), @max(0, self.seat.delay));
    }

    fn sendModifiers(self: *Method) void {
        if (self.grab == null) return;
        const seat = self.seat;
        c.zwp_input_method_keyboard_grab_v2_send_modifiers(self.grab, nextSerial(seat), seat.depressed, seat.latched, seat.locked, seat.group);
    }
};

/// Observe the direct relay's committed metadata and scene-owned popups.
/// The nested bridge cannot know the parent's actual IME state. Never
/// return surrounding text, pending composition, or sensitive-field length.
pub fn inspect(seat: *c.struct_seat, a: std.mem.Allocator, comptime Result: type, shell_name: ?[]const u8) !Result {
    const relay = &seat.text;
    if (!relay.direct) return error.Unsupported;
    if (seat.server.*.locker != null) return error.SessionLocked;
    var result: Result = .{};
    const method = directMethod(relay);
    if (method) |m| {
        result.input_method.connected = true;
        result.input_method.active = m.enabled;
        result.input_method.keyboard_grab = m.grab != null;
        if (m.enabled and relay.shell_token != 0) result.shell_field = shell_name;
    }
    if (seat.active and !seat.desktop_focus and seat.focus != null) {
        // Use the same focused enable-order precedence as syncFields. Even
        // without an IME, the input object and its committed metadata exist.
        var selected: ?*Input = null;
        var it = wl.Iterator(Input, "link").init(&relay.inputs);
        while (it.next()) |input| {
            if (input.entered != seat.focus) continue;
            if (selected == null or input.enabled > selected.?.enabled) selected = input;
        }
        if (selected) |input| {
            const f = &input.current;
            const rect = f.rect orelse c.struct_rediwm_snap{};
            const root = seat.focus.*.root;
            result.focused = .{
                .window_id = if (root != null and root.*.map_id != 0) root.*.map_id else null,
                .enabled = input.enabled != 0,
                // Match Classic's bit layout: surrounding, content, rectangle.
                .features = @as(u32, @intFromBool(f.text != null)) |
                    (@as(u32, @intFromBool(f.content)) << 1) |
                    (@as(u32, @intFromBool(f.rect != null)) << 2),
                .content_purpose = f.purpose,
                .content_hint = f.hints,
                .cursor_rectangle = .{ .x = rect.x, .y = rect.y, .width = rect.width, .height = rect.height },
                .surrounding_bytes = if (!sensitive(f)) (if (f.text) |bytes| bytes.len else 0) else 0,
                .pending = method == null or (input.enabled != 0 and active(relay) != input),
            };
        }
    }
    if (method) |m| {
        const rows = try a.alloc(std.meta.Elem(@FieldType(Result, "popups")), m.popups.items.len);
        for (m.popups.items, rows) |popup, *row| {
            row.* = .{ .mapped = false, .visible = false, .x = 0, .y = 0, .width = 0, .height = 0, .output = null };
            const surface = popup.surface orelse continue;
            if (surface.base == null or surface.tree == null or surface.visual.buffer == null) continue;
            const buffer = surface.visual.buffer;
            row.mapped = buffer.*.image != null;
            row.visible = row.mapped and surface.ime_visible and surface.tree.*.node.enabled;
            row.x = surface.tree.*.node.x;
            row.y = surface.tree.*.node.y;
            if (row.mapped) {
                row.width = buffer.*.dst_width;
                row.height = buffer.*.dst_height;
            }
            // An unpresented/hidden popup has no live output target.
            if (row.visible) for (seat.server.*.heads[0..seat.server.*.head_count]) |head| {
                if (row.x >= head.box.x and row.x < @as(i64, head.box.x) + head.box.width and
                    row.y >= head.box.y and row.y < @as(i64, head.box.y) + head.box.height)
                {
                    row.output = try a.dupe(u8, std.mem.sliceTo(&head.mode.name, 0));
                    break;
                }
            };
        }
        result.popups = rows;
        result.input_method.popup_count = rows.len;
    }
    return result;
}

fn nextSerial(seat: *c.struct_seat) u32 {
    return c.wl_display_next_serial(seat.server.*.display);
}
fn directMethod(relay: *c.struct_text_relay) ?*Method {
    return @ptrCast(@alignCast(relay.method));
}

fn replaceText(client: Client, target: *?[:0]u8, source: [*c]const u8) bool {
    if (target.*) |old| {
        std.crypto.secureZero(u8, old);
        alloc.free(old);
    }
    target.* = null;
    if (source == null) return true;
    const bytes = std.mem.span(source);
    if (bytes.len > 16384 or !std.unicode.utf8ValidateSlice(bytes)) return false;
    target.* = alloc.dupeSentinel(u8, bytes, 0) catch {
        c.wl_client_post_no_memory(client);
        return false;
    };
    return true;
}
fn methodCommitText(client: Client, resource: R, text: [*c]const u8) callconv(.c) void {
    const method = wl.owner(Method, resource) orelse return;
    _ = replaceText(client, &method.pending.commit_text, text);
}
fn methodPreedit(client: Client, resource: R, text: [*c]const u8, begin: i32, end: i32) callconv(.c) void {
    const method = wl.owner(Method, resource) orelse return;
    method.pending.begin = 0;
    method.pending.end = 0;
    if (!replaceText(client, &method.pending.preedit, text)) return;
    const value = method.pending.preedit orelse "";
    if ((begin == -1 and end == -1) or (begin >= 0 and end >= 0 and boundary(value, @intCast(begin)) and boundary(value, @intCast(end)))) {
        method.pending.begin = begin;
        method.pending.end = end;
    } else {
        method.pending.begin = 0;
        method.pending.end = 0;
    }
}
fn methodDelete(_: Client, resource: R, before: u32, after: u32) callconv(.c) void {
    const method = wl.owner(Method, resource) orelse return;
    method.pending.before = if (before <= 4000 and after <= 4000) before else 0;
    method.pending.after = if (before <= 4000 and after <= 4000) after else 0;
}
fn methodCommit(_: Client, resource: R, serial: u32) callconv(.c) void {
    const method = wl.owner(Method, resource) orelse return;
    defer method.pending.reset();
    if (serial != method.serial) return;
    const pending = &method.pending;
    const preedit_text = pending.preedit orelse "";
    if (method.liveShell()) |field| {
        const host = method.seat.server.*.desktop_input;
        const committed = pending.commit_text orelse "";
        // Shell fields do not advertise surrounding text: no method request
        // may erase an arbitrary range from the note or editor behind it.
        host.*.ime_apply.?(host.*.context, field.token, preedit_text.ptr, preedit_text.len, pending.end, committed.ptr, committed.len);
        if (method.seat.server.*.publish != null) c.desktop_changed(method.seat.server);
        schedulePopup(method.seat.server);
        return;
    }
    const input = method.liveInput() orelse {
        if (method.seat.text.shell_token != 0) syncFields(method.seat, null);
        return;
    };
    c.zwp_text_input_v3_send_preedit_string(input.resource, preedit_text.ptr, pending.begin, pending.end);
    if (pending.commit_text) |text| c.zwp_text_input_v3_send_commit_string(input.resource, text.ptr);
    if (input.current.text) |surrounding_text| {
        const cursor: usize = @intCast(input.current.cursor);
        if ((pending.before != 0 or pending.after != 0) and pending.before <= cursor and pending.after <= surrounding_text.len - cursor and boundary(surrounding_text, cursor - pending.before) and boundary(surrounding_text, cursor + pending.after))
            c.zwp_text_input_v3_send_delete_surrounding_text(input.resource, pending.before, pending.after);
    }
    c.zwp_text_input_v3_send_done(input.resource, input.commits);
}
fn grabGone(resource: R) callconv(.c) void {
    const method = wl.owner(Method, resource) orelse return;
    if (method.grab == resource) {
        method.grab = null;
        method.held = @splat(false);
        method.shell_forward = @splat(false);
        if (method.virtual) |keyboard| keyboard.retire();
    }
}
const grab_requests = c.struct_zwp_input_method_keyboard_grab_v2_interface{ .release = wl.destroy_request };
fn grabKeyboard(client: Client, resource: R, id: u32) callconv(.c) void {
    const method = wl.owner(Method, resource) orelse {
        _ = wl.create_resource(client, id, &c.zwp_input_method_keyboard_grab_v2_interface, &grab_requests, null, null);
        return;
    };
    if (method.grab != null) {
        c.wl_resource_destroy(method.grab);
    }
    method.grab = wl.create_resource(client, id, &c.zwp_input_method_keyboard_grab_v2_interface, &grab_requests, method, grabGone);
    method.sendKeymap();
    method.sendRepeat();
    if (method.live()) method.sendModifiers();
}

const ImePopup = struct {
    method: *Method,
    resource: R,
    surface: ?*c.struct_surface,
    last_rectangle: ?c.struct_rediwm_snap = null,

    fn hide(self: *ImePopup) void {
        self.last_rectangle = null;
        const surface = self.surface orelse return;
        if (surface.ime_visible or surface.tree.*.node.enabled) {
            surface.ime_visible = false;
            c.rediwm_node_set_enabled(&surface.tree.*.node, false);
            surface.server.*.ime_dirty = true;
        }
    }

    fn order(self: *ImePopup) void {
        const surface = self.surface orelse return;
        const server: *c.struct_server = surface.server;
        if (server.head_count == 0 or surface.base == null or surface.visual.buffer == null) return self.hide();
        var full = false;
        var primary: u32 = 0;
        const anchor: @import("input/ime_placement.zig").Box = if (self.method.liveShell()) |field| blk: {
            if (!field.caret or field.width <= 0 or field.height <= 0) return self.hide();
            const origin = if (field.panel) server.heads[0].box else server.logical;
            break :blk .{ .x = @as(i64, origin.x) + field.x, .y = @as(i64, origin.y) + field.y, .width = field.width, .height = field.height };
        } else blk: {
            const field = self.method.liveInput() orelse return self.hide();
            if (field.entered == null or field.entered.*.root == null or field.entered.*.visual.outputs == 0) return self.hide();
            const source = field.entered;
            const visual = &source.*.visual;
            const rect = field.current.rect orelse c.struct_rediwm_snap{ .width = source.*.client_width, .height = source.*.client_height };
            const root = source.*.root;
            primary = root.*.visual.primary;
            full = root.*.fullscreen;
            break :blk .{ .x = @as(i64, visual.box.x) + rect.x, .y = @as(i64, visual.box.y) + rect.y, .width = @max(0, rect.width), .height = @max(0, rect.height) };
        };
        var head = &server.*.heads[@min(primary, server.head_count - 1)];
        // Keep the candidate on the same output as its actual caret when a
        // window spans multiple monitors, without touching the other heads.
        for (server.*.heads[0..server.head_count]) |*candidate| {
            const box = candidate.box;
            if (anchor.x >= box.x and anchor.x < @as(i64, box.x) + box.width and anchor.y >= box.y and anchor.y < @as(i64, box.y) + box.height) {
                head = candidate;
                break;
            }
        }
        const bounds = if (full) head.box else if (head.usable.width > 0 and head.usable.height > 0) head.usable else head.box;
        if (bounds.width <= 0 or bounds.height <= 0) return self.hide();
        const width = @max(1, surface.visual.buffer.*.dst_width);
        const height = @max(1, surface.visual.buffer.*.dst_height);
        const place = @import("input/ime_placement.zig").place(anchor, .{ .x = bounds.x, .y = bounds.y, .width = bounds.width, .height = bounds.height }, width, height);
        const x = c.rediwm_node_coordinate(place.x);
        const y = c.rediwm_node_coordinate(place.y);
        const relative: c.struct_rediwm_snap = .{
            .x = c.rediwm_node_coordinate(anchor.x - x),
            .y = c.rediwm_node_coordinate(anchor.y - y),
            .width = c.rediwm_node_coordinate(anchor.width),
            .height = c.rediwm_node_coordinate(anchor.height),
        };
        if (self.last_rectangle == null or !std.meta.eql(self.last_rectangle.?, relative)) {
            c.zwp_input_popup_surface_v2_send_text_input_rectangle(self.resource, relative.x, relative.y, relative.width, relative.height);
            self.last_rectangle = relative;
        }
        // Oversized/unmapped candidates never spill onto a neighboring head.
        const visible = surface.visual.buffer.*.image != null and width <= bounds.width and height <= bounds.height;
        const node = &surface.tree.*.node;
        if (node.enabled != visible or surface.ime_visible != visible) {
            surface.ime_visible = visible;
            c.rediwm_node_set_enabled(node, visible);
            server.*.ime_dirty = true;
        }
        if (!visible) return;
        if (node.x != x or node.y != y) {
            c.rediwm_node_set_position(node, x, y);
            server.*.ime_dirty = true;
        }
        if (node.link.next != &server.*.scene.*.tree.children) {
            c.rediwm_node_raise_to_top(node);
            server.*.ime_dirty = true;
        }
    }
};

fn refreshPopup(ctx: ?*anyopaque) callconv(.c) void {
    const server: *c.struct_server = @ptrCast(@alignCast(ctx.?));
    server.ime_refresh_idle = null;
    @import("native_repaint_origin.zig").emit(server, .text_refresh_popup);
}
fn schedulePopup(server: *c.struct_server) void {
    if (server.scene == null or server.display == null or server.publish == null or server.ime_refresh_idle != null) return;
    server.ime_refresh_idle = c.wl_event_loop_add_idle(c.wl_display_get_event_loop(server.display), refreshPopup, server);
}
fn orderIme(raw: [*c]c.struct_server) callconv(.c) bool {
    const server: *c.struct_server = raw;
    if (server.seat) |seat| if (directMethod(&seat.*.text)) |method| {
        for (method.popups.items) |popup| popup.order();
    };
    const dirty = server.ime_dirty;
    server.ime_dirty = false;
    return dirty;
}
fn popupSurfaceGone(raw: [*c]c.struct_surface) callconv(.c) void {
    const surface: *c.struct_surface = raw;
    const popup: *ImePopup = @ptrCast(@alignCast(surface.ime_popup orelse return));
    popup.hide();
    popup.surface = null;
    surface.ime_popup = null;
    surface.ime_popup_gone = null;
    schedulePopup(surface.server);
}
fn popupGone(resource: R) callconv(.c) void {
    const popup = wl.owner(ImePopup, resource) orelse return;
    const method = popup.method;
    if (popup.surface) |surface| popupSurfaceGone(surface);
    for (method.popups.items, 0..) |item, i| if (item == popup) {
        _ = method.popups.orderedRemove(i);
        break;
    };
    alloc.destroy(popup);
}
const popup_requests = c.struct_zwp_input_popup_surface_v2_interface{ .destroy = wl.destroy_request };
fn getPopup(client: Client, resource: R, id: u32, base: R) callconv(.c) void {
    const method = wl.owner(Method, resource) orelse {
        _ = wl.create_resource(client, id, &c.zwp_input_popup_surface_v2_interface, &popup_requests, null, null);
        return;
    };
    const surface = wl.owner(c.struct_surface, base) orelse return;
    if (c.wl_resource_get_client(base) != client or surface.server != method.seat.server or surface.constructed or surface.role != null or surface.was_child or surface.layer_role or surface.xwayland or surface.lock_role or surface.cursor_role or surface.drag_role or surface.ime_role)
        return c.wl_resource_post_error(resource, c.ZWP_INPUT_METHOD_V2_ERROR_ROLE, "surface already has a role");
    if (method.popups.items.len >= 16) return c.wl_client_post_no_memory(client);
    const popup = alloc.create(ImePopup) catch return c.wl_client_post_no_memory(client);
    method.popups.append(alloc, popup) catch {
        alloc.destroy(popup);
        return c.wl_client_post_no_memory(client);
    };
    const created = wl.create_resource(client, id, &c.zwp_input_popup_surface_v2_interface, &popup_requests, popup, popupGone);
    if (created == null) {
        _ = method.popups.pop();
        alloc.destroy(popup);
        return;
    }
    popup.* = .{ .method = method, .resource = created, .surface = surface };
    surface.ime_role = true;
    surface.constructed = true;
    surface.ime_popup = popup;
    surface.ime_popup_gone = popupSurfaceGone;
    schedulePopup(surface.server);
}
fn clearComposition(input: *Input) void {
    if (input.entered == null or input.entered != input.seat.focus or input.seat.server.*.locker != null or !input.seat.active) return;
    c.zwp_text_input_v3_send_preedit_string(input.resource, "", 0, 0);
    c.zwp_text_input_v3_send_done(input.resource, input.commits);
}

fn methodGone(resource: R) callconv(.c) void {
    const method = wl.owner(Method, resource) orelse return;
    const seat = method.seat;
    if (method.virtual) |keyboard| {
        keyboard.retire();
        keyboard.method = null;
        method.virtual = null;
    }
    if (method.grab != null) c.wl_resource_destroy(method.grab);
    while (method.popups.items.len > 0) c.wl_resource_destroy(method.popups.items[method.popups.items.len - 1].resource);
    method.popups.deinit(alloc);
    method.pending.reset();
    if (directMethod(&seat.text) == method) {
        if (active(&seat.text)) |input| clearComposition(input);
        if (seat.text.shell_token != 0) {
            const host = seat.server.*.desktop_input;
            if (host != null) if (host.*.ime_clear) |clear| clear(host.*.context, seat.text.shell_token);
        }
        seat.text.shell_token = 0;
        seat.text.active = null;
        seat.text.method = null;
    }
    alloc.destroy(method);
}
const method_requests = c.struct_zwp_input_method_v2_interface{
    .commit_string = methodCommitText,
    .set_preedit_string = methodPreedit,
    .delete_surrounding_text = methodDelete,
    .commit = methodCommit,
    .get_input_popup_surface = getPopup,
    .grab_keyboard = grabKeyboard,
    .destroy = wl.destroy_request,
};
fn getMethod(client: Client, manager_resource: R, binding: R, id: u32) callconv(.c) void {
    const seat = wl.owner(c.struct_seat, manager_resource) orelse return;
    if (wl.owner(c.struct_seat, binding) != seat or directMethod(&seat.text) != null) {
        const unavailable = wl.create_resource(client, id, &c.zwp_input_method_v2_interface, &method_requests, null, null);
        if (unavailable != null) c.zwp_input_method_v2_send_unavailable(unavailable);
        return;
    }
    const method = alloc.create(Method) catch return c.wl_client_post_no_memory(client);
    const resource = wl.create_resource(client, id, &c.zwp_input_method_v2_interface, &method_requests, method, methodGone);
    if (resource == null) return alloc.destroy(method);
    method.* = .{ .seat = seat, .resource = resource };
    seat.text.method = method;
    text_sync(seat);
}
const method_manager = c.struct_zwp_input_method_manager_v2_interface{ .get_input_method = getMethod, .destroy = wl.destroy_request };
fn bindMethod(client: Client, data: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
    _ = wl.create_resource(client, id, &c.zwp_input_method_manager_v2_interface, &method_manager, data, null);
}

fn directKey(raw: [*c]c.struct_seat, time: u32, code: u32, state: u32) callconv(.c) bool {
    const seat: *c.struct_seat = raw;
    const pressed = state == c.WL_KEYBOARD_KEY_STATE_PRESSED;
    if (pressed and seat.desktop_focus) syncFields(seat, null);
    const method = directMethod(&seat.text) orelse return false;
    if (code >= method.held.len or method.grab == null or !method.live()) return false;
    if (pressed) if (method.liveShell()) |field| {
        const host = seat.server.*.desktop_input;
        if (host.*.ime_offer) |offer| if (!offer(host.*.context, field.token, code)) return false;
    };
    if (!pressed and !method.held[code]) return false;
    if (pressed and method.held[code]) return true;
    method.held[code] = pressed;
    if (pressed and method.liveShell() != null) method.shell_forward[code] = true;
    c.zwp_input_method_keyboard_grab_v2_send_key(method.grab, nextSerial(seat), time, code, state);
    return true;
}
fn directModifiers(raw: [*c]c.struct_seat) callconv(.c) bool {
    const seat: *c.struct_seat = raw;
    const method = directMethod(&seat.text) orelse return false;
    if (method.grab == null or !method.live()) return false;
    method.sendModifiers();
    return true;
}
fn directKeymap(raw: [*c]c.struct_seat) callconv(.c) void {
    const seat: *c.struct_seat = raw;
    if (directMethod(&seat.*.text)) |method| {
        method.shell_forward = @splat(false);
        if (method.virtual) |keyboard| {
            keyboard.retire();
            keyboard.ready = false;
        }
        method.sendKeymap();
    }
}
fn directRepeat(raw: [*c]c.struct_seat) callconv(.c) void {
    const seat: *c.struct_seat = raw;
    if (directMethod(&seat.text)) |method| method.sendRepeat();
}

export fn text_init_direct(seat: *c.struct_seat) bool {
    if (seat.text.direct) return true;
    if (seat.text.manager != null or seat.parent != null) return false;
    const display = seat.server.*.display;
    if (c.wl_global_create(display, &c.zwp_text_input_manager_v3_interface, 1, seat, bind) == null) return false;
    if (c.wl_global_create(display, &c.zwp_input_method_manager_v2_interface, 1, seat, bindMethod) == null) return false;
    if (c.wl_global_create(display, &c.zwp_virtual_keyboard_manager_v1_interface, 1, seat, bindVirtual) == null) return false;
    seat.text.direct = true;
    seat.text.key_event = directKey;
    seat.text.modifiers_event = directModifiers;
    seat.text.keymap_event = directKeymap;
    seat.text.repeat_event = directRepeat;
    seat.server.*.ime_order = orderIme;
    return true;
}

const Virtual = struct {
    method: ?*Method,
    resource: R,
    ready: bool = false,
    submitted: bool = false,
    target: ?*c.struct_surface = null,
    shell_token: u64 = 0,
    shell_mods: [4]u32 = @splat(0),
    held: [768]bool = @splat(false),
    modifiers_sent: bool = false,

    fn live(self: *Virtual) ?*Method {
        const method = self.method orelse return null;
        if (!self.ready or method.grab == null or method.virtual != self or !method.live()) return null;
        return method;
    }
    fn ensureTarget(self: *Virtual, method: *Method) void {
        const token = if (method.liveShell()) |field| field.token else 0;
        if (self.target == method.seat.focus and self.shell_token == token) return;
        self.retire();
        self.target = if (token == 0) method.seat.focus else null;
        self.shell_token = token;
        self.shell_mods = .{ method.seat.depressed, method.seat.latched, method.seat.locked, method.seat.group };
    }

    fn sendKey(self: *Virtual, method: *Method, time: u32, code: u32, state: u32) void {
        const seat = method.seat;
        if (self.shell_token != 0) {
            const field = method.liveShell() orelse return;
            if (field.token != self.shell_token or state != c.WL_KEYBOARD_KEY_STATE_PRESSED or !method.shell_forward[code]) return;
            method.shell_forward[code] = false;
            const host = seat.server.*.desktop_input;
            if (host.*.ime_key) |key| key(host.*.context, field.token, code, self.shell_mods[0], self.shell_mods[1], self.shell_mods[2], self.shell_mods[3]);
            if (seat.server.*.publish != null) c.desktop_changed(seat.server);
            return;
        }
        const target = self.target orelse return;
        const serial = nextSerial(seat);
        var keyboards = wl.Resources.init(&seat.keyboards);
        while (keyboards.next()) |resource| {
            if (!wl.owns(resource, target)) continue;
            // Virtual events must never mint physical-input action tokens,
            // activate shell shortcuts, enter a lock screen or loop into IME.
            c.wl_keyboard_send_key(resource, serial, time, code, state);
        }
    }

    fn sendModifiers(self: *Virtual, method: *Method, depressed: u32, latched: u32, locked: u32, group: u32) void {
        if (self.shell_token != 0) {
            self.shell_mods = .{ depressed, latched, locked, group };
            return;
        }
        const target = self.target orelse return;
        const serial = nextSerial(method.seat);
        var keyboards = wl.Resources.init(&method.seat.keyboards);
        while (keyboards.next()) |resource| {
            if (wl.owns(resource, target)) c.wl_keyboard_send_modifiers(resource, serial, depressed, latched, locked, group);
        }
    }

    fn retire(self: *Virtual) void {
        if (self.method) |method| {
            const seat = method.seat;
            // A keyboard leave resets the former client's keys. Never send
            // synthetic retirement events to the new target or lock surface.
            if (self.target != null and self.target == seat.focus and seat.active and seat.server.*.locker == null) {
                for (&self.held, 0..) |*held, code| if (held.*) {
                    self.sendKey(method, 0, @intCast(code), c.WL_KEYBOARD_KEY_STATE_RELEASED);
                };
                if (self.modifiers_sent) self.sendModifiers(method, seat.depressed, seat.latched, seat.locked, seat.group);
            }
        }
        self.held = @splat(false);
        self.target = null;
        self.shell_token = 0;
        self.shell_mods = @splat(0);
        self.modifiers_sent = false;
    }
};

// The direct IME may echo the current physical map; it cannot substitute
// untrusted keyboard descriptions into another application's wl_keyboard.
// Both maps must be bounded regular files, with identical bytes. We never
// retain the client's file descriptor or read from a pipe/socket.
fn sameKeymap(seat: *const c.struct_seat, format: u32, fd: c_int, size: u32) bool {
    if (fd < 0 or seat.keymap < 0 or size == 0 or size > 1024 * 1024 or size != seat.size or format != c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1 or format != seat.format) return false;
    var incoming: c.struct_stat = undefined;
    var physical: c.struct_stat = undefined;
    if (c.fstat(fd, &incoming) != 0 or c.fstat(seat.keymap, &physical) != 0 or
        incoming.st_mode & c.S_IFMT != c.S_IFREG or physical.st_mode & c.S_IFMT != c.S_IFREG or
        incoming.st_size < size or physical.st_size < size) return false;
    var a: [4096]u8 = undefined;
    var b: [4096]u8 = undefined;
    var offset: usize = 0;
    while (offset < size) {
        const count = @min(a.len, size - offset);
        if (!readMap(fd, a[0..count], offset) or !readMap(seat.keymap, b[0..count], offset) or !std.mem.eql(u8, a[0..count], b[0..count])) return false;
        offset += count;
    }
    return true;
}
fn readMap(fd: c_int, bytes: []u8, offset: usize) bool {
    var cursor: usize = 0;
    while (cursor < bytes.len) {
        const n = std.c.pread(fd, bytes[cursor..].ptr, bytes.len - cursor, @intCast(offset + cursor));
        if (n <= 0) return false;
        cursor += @intCast(n);
    }
    return true;
}

fn virtualKeymap(_: Client, resource: R, format: u32, fd: c_int, size: u32) callconv(.c) void {
    defer _ = std.c.close(fd);
    const keyboard = wl.owner(Virtual, resource) orelse return;
    keyboard.retire();
    keyboard.submitted = true;
    keyboard.ready = if (keyboard.method) |method| sameKeymap(method.seat, format, fd, size) else false;
}
fn virtualKey(_: Client, resource: R, time: u32, code: u32, state: u32) callconv(.c) void {
    const keyboard = wl.owner(Virtual, resource) orelse return;
    if (!keyboard.submitted) return c.wl_resource_post_error(resource, c.ZWP_VIRTUAL_KEYBOARD_V1_ERROR_NO_KEYMAP, "keymap required");
    const method = keyboard.live() orelse return;
    if (code >= keyboard.held.len or (state != c.WL_KEYBOARD_KEY_STATE_PRESSED and state != c.WL_KEYBOARD_KEY_STATE_RELEASED)) return;
    keyboard.ensureTarget(method);
    const pressed = state == c.WL_KEYBOARD_KEY_STATE_PRESSED;
    if (keyboard.held[code] == pressed) return;
    keyboard.held[code] = pressed;
    keyboard.sendKey(method, time, code, state);
}
fn virtualModifiers(_: Client, resource: R, depressed: u32, latched: u32, locked: u32, group: u32) callconv(.c) void {
    const keyboard = wl.owner(Virtual, resource) orelse return;
    if (!keyboard.submitted) return c.wl_resource_post_error(resource, c.ZWP_VIRTUAL_KEYBOARD_V1_ERROR_NO_KEYMAP, "keymap required");
    const method = keyboard.live() orelse return;
    if (group != method.seat.group) return;
    keyboard.ensureTarget(method);
    keyboard.modifiers_sent = true;
    keyboard.sendModifiers(method, depressed, latched, locked, group);
}
fn virtualGone(resource: R) callconv(.c) void {
    const keyboard = wl.owner(Virtual, resource) orelse return;
    keyboard.retire();
    if (keyboard.method) |method| if (method.virtual == keyboard) {
        method.virtual = null;
    };
    alloc.destroy(keyboard);
}
const virtual_requests = c.struct_zwp_virtual_keyboard_v1_interface{ .keymap = virtualKeymap, .key = virtualKey, .modifiers = virtualModifiers, .destroy = wl.destroy_request };
fn createVirtual(client: Client, resource: R, binding: R, id: u32) callconv(.c) void {
    const seat = wl.owner(c.struct_seat, resource) orelse return;
    const method = directMethod(&seat.text) orelse return c.wl_resource_post_error(resource, c.ZWP_VIRTUAL_KEYBOARD_MANAGER_V1_ERROR_UNAUTHORIZED, "input method required");
    if (wl.owner(c.struct_seat, binding) != seat or c.wl_resource_get_client(method.resource) != client or method.virtual != null)
        return c.wl_resource_post_error(resource, c.ZWP_VIRTUAL_KEYBOARD_MANAGER_V1_ERROR_UNAUTHORIZED, "not the active input method owner");
    const keyboard = alloc.create(Virtual) catch return c.wl_client_post_no_memory(client);
    const vk = wl.create_resource(client, id, &c.zwp_virtual_keyboard_v1_interface, &virtual_requests, keyboard, virtualGone);
    if (vk == null) return alloc.destroy(keyboard);
    keyboard.* = .{ .method = method, .resource = vk };
    method.virtual = keyboard;
}
const virtual_manager = c.struct_zwp_virtual_keyboard_manager_v1_interface{ .create_virtual_keyboard = createVirtual };
fn bindVirtual(client: Client, data: ?*anyopaque, _: u32, id: u32) callconv(.c) void {
    _ = wl.create_resource(client, id, &c.zwp_virtual_keyboard_manager_v1_interface, &virtual_manager, data, null);
}
