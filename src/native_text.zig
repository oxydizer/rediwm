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
    const input = active(relay) orelse return;
    if (relay.direct) {
        relay.active = null;
        if (directMethod(relay)) |method| method.deactivate();
        return;
    }
    leave(input, input.parent, null);
    c.zwp_text_input_v3_destroy(input.parent);
    input.parent = null;
    input.parent_commits = 0;
    relay.active = null;
    if (input.seat.server.*.publish != null) c.nested_flush(input.seat.server);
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
    serial: u32 = 0,
    enabled: bool = false,
    pending: Pending = .{},
    held: [768]bool = @splat(false),

    fn done(self: *Method) void {
        self.serial +%= 1;
        c.zwp_input_method_v2_send_done(self.resource);
    }

    fn activate(self: *Method) void {
        self.pending.reset();
        self.enabled = true;
        c.zwp_input_method_v2_send_activate(self.resource);
        if (self.grab != null) self.sendModifiers();
    }

    fn publish(self: *Method, input: *Input) void {
        const field = &input.current;
        if (field.text) |s| c.zwp_input_method_v2_send_surrounding_text(self.resource, s.ptr, @intCast(field.cursor), @intCast(field.anchor));
        if (field.content) c.zwp_input_method_v2_send_content_type(self.resource, field.hints, field.purpose);
        c.zwp_input_method_v2_send_text_change_cause(self.resource, field.cause);
        field.cause = 0;
        self.done();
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
        if (!self.enabled) return;
        self.releaseHeld();
        self.enabled = false;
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
    const input = method.liveInput() orelse return;
    const pending = &method.pending;
    const preedit_text = pending.preedit orelse "";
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
    if (method.liveInput() != null) method.sendModifiers();
}

// Popup and virtual-keyboard role publication follow in the next increment.
// No managed production seat enables the direct globals until that is ready.
const popup_requests = c.struct_zwp_input_popup_surface_v2_interface{ .destroy = wl.destroy_request };
fn getPopup(client: Client, _: R, id: u32, _: R) callconv(.c) void {
    _ = wl.create_resource(client, id, &c.zwp_input_popup_surface_v2_interface, &popup_requests, null, null);
}
fn clearComposition(input: *Input) void {
    if (input.entered == null or input.entered != input.seat.focus or input.seat.server.*.locker != null or !input.seat.active) return;
    c.zwp_text_input_v3_send_preedit_string(input.resource, "", 0, 0);
    c.zwp_text_input_v3_send_done(input.resource, input.commits);
}

fn methodGone(resource: R) callconv(.c) void {
    const method = wl.owner(Method, resource) orelse return;
    const seat = method.seat;
    if (method.grab != null) c.wl_resource_destroy(method.grab);
    method.pending.reset();
    if (directMethod(&seat.text) == method) {
        if (active(&seat.text)) |input| clearComposition(input);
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
    const method = directMethod(&seat.text) orelse return false;
    if (code >= method.held.len or method.grab == null or method.liveInput() == null) return false;
    const pressed = state == c.WL_KEYBOARD_KEY_STATE_PRESSED;
    if (!pressed and !method.held[code]) return false;
    if (pressed and method.held[code]) return true;
    method.held[code] = pressed;
    c.zwp_input_method_keyboard_grab_v2_send_key(method.grab, nextSerial(seat), time, code, state);
    return true;
}
fn directModifiers(raw: [*c]c.struct_seat) callconv(.c) bool {
    const seat: *c.struct_seat = raw;
    const method = directMethod(&seat.text) orelse return false;
    if (method.grab == null or method.liveInput() == null) return false;
    method.sendModifiers();
    return true;
}
fn directKeymap(raw: [*c]c.struct_seat) callconv(.c) void {
    const seat: *c.struct_seat = raw;
    if (directMethod(&seat.text)) |method| method.sendKeymap();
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
    seat.text.direct = true;
    seat.text.key_event = directKey;
    seat.text.modifiers_event = directModifiers;
    seat.text.keymap_event = directKeymap;
    seat.text.repeat_event = directRepeat;
    return true;
}
