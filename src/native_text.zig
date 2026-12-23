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
        if (self.text) |s| alloc.free(s);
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
        if (seat.server.*.locker != null or (target != null and (target.*.base == null or c.wl_resource_get_client(target.*.base) != c.wl_resource_get_client(input.resource)))) target = null;
        if (input.entered != target) {
            if (active(relay) == input) deactivate(relay);
            if (input.entered != null and input.entered.*.base != null) c.zwp_text_input_v3_send_leave(input.resource, input.entered.*.base);
            input.entered = target;
            if (target != null) c.zwp_text_input_v3_send_enter(input.resource, target.*.base);
        }
        if (target != null and input.enabled != 0 and (best == null or input.enabled > best.?.enabled)) best = input;
    }
    if (active(relay) != best) deactivate(relay);
    const field = best orelse return;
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
    if (seat.server.*.publish != null and seat.text.manager != null) syncFields(seat, null);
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
    const bytes = std.mem.span(s);
    if (bytes.len > 4000 or cursor < 0 or anchor < 0 or cursor > bytes.len or anchor > bytes.len) return;
    const pending = &wl.owner(Input, r).?.pending;
    const copy = alloc.dupeSentinel(u8, bytes, 0) catch return c.wl_client_post_no_memory(client);
    if (pending.text) |old| alloc.free(old);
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
        if (f.text) |old| alloc.free(old);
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
