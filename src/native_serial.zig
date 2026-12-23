// Keyboard focus scopes the entire ring. A client can advertise both
// selections in one dispatch, so they consume separate prefixes.
const c = @import("native_scene");
const Seat = c.struct_seat;
const capacity: c_uint = c.INPUT_HISTORY;

pub export fn seat_reset_serials(seat: *Seat) void {
    seat.input_next = 0;
    seat.input_count = 0;
    seat.primary_count = 0;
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
