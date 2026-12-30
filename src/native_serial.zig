// Keyboard focus scopes the entire ring. A client can advertise both
// selections in one dispatch, so they consume separate prefixes.
const c = @import("native_scene");
const Seat = c.struct_seat;
const capacity: c_uint = c.INPUT_HISTORY;

pub export fn seat_reset_serials(seat: *Seat) void {
    seat.input_next = 0;
    seat.input_count = 0;
    seat.primary_count = 0;
    seat.selection_enter_serial = 0;
}

fn focusedClient(seat: *Seat) ?*c.struct_wl_client {
    if (seat.focus == null or seat.focus.*.base == null) return null;
    return c.wl_resource_get_client(seat.focus.*.base);
}

fn previous(seat: *Seat, offset: c_uint) c_uint {
    return (seat.input_next + capacity - 1 - offset) % capacity;
}

pub export fn remember_input(seat: *Seat, device: *c.struct_wl_resource, serial: u32) void {
    const client = focusedClient(seat) orelse return;
    if (c.wl_resource_get_client(device) != client) return;
    seat.selection_enter_serial = 0;
    if ((seat.input_count != 0 or seat.primary_count != 0) and
        seat.input_serials[previous(seat, 0)] == serial) return;
    const slot = &seat.input_serials[seat.input_next];
    if (seat.primary.owner_serial == slot.*) seat.primary.owner_serial = 0;
    slot.* = serial;
    seat.input_next = (seat.input_next + 1) % capacity;
    seat.input_count = @min(capacity, seat.input_count + 1);
    seat.primary_count = @min(capacity, seat.primary_count + 1);
}

pub export fn seat_take_serial(seat: *Seat, client: *c.struct_wl_client, serial: u32, use: c.enum_serial_use) bool {
    if (focusedClient(seat) != client) return false;
    const count = if (use == c.PRIMARY_SELECTION) &seat.primary_count else &seat.input_count;
    for (0..count.*) |i| {
        if (seat.input_serials[previous(seat, @intCast(i))] != serial) continue;
        count.* = 0;
        return true;
    }
    return false;
}

// A context menu can close before GTK asks to publish a selection. The
// resulting pointer enter is a legitimate serial, but must never authorize
// activation, DnD, move/resize, or primary selection.
fn selectionEnterOwner(seat: *Seat, client: *c.struct_wl_client) bool {
    if (!seat.active or seat.server == null or seat.server.*.locker != null or seat.server.*.capture_suspended) return false;
    if (focusedClient(seat) != client or seat.clipboard.focus != client) return false;
    if (seat.hover == null or seat.hover.*.base == null or seat.focus.*.root == null or seat.hover.*.root != seat.focus.*.root) return false;
    return c.wl_resource_get_client(seat.hover.*.base) == client;
}

pub export fn remember_selection_enter(seat: *Seat, resource: *c.struct_wl_resource, serial: u32) void {
    const client = c.wl_resource_get_client(resource) orelse return;
    if (serial != 0 and selectionEnterOwner(seat, client)) seat.selection_enter_serial = serial;
}

pub export fn seat_take_selection_enter(seat: *Seat, client: *c.struct_wl_client, serial: u32) bool {
    if (serial == 0 or seat.selection_enter_serial != serial or !selectionEnterOwner(seat, client)) return false;
    seat.selection_enter_serial = 0;
    // Keep ordinary selection's existing consumption of the input-action
    // prefix; do not give this enter serial to either existing serial ring.
    seat.input_count = 0;
    return true;
}
