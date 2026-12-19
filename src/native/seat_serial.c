#include "seat_internal.h"

// A button release can precede the client's reply to its press. Keep a
// short history scoped to keyboard focus. Qt advertises the clipboard
// and primary selection with the same serial in one dispatch. Each has
// its own consumption boundary in this ring.
void remember_input(struct seat *seat, struct wl_resource *device, uint32_t serial) {
  if (!owns(device, seat->focus)) return;
  if ((seat->input_count || seat->primary_count) && seat->input_serials[(seat->input_next + INPUT_HISTORY - 1) % INPUT_HISTORY] == serial) return;
  if (seat->primary.owner_serial == seat->input_serials[seat->input_next]) seat->primary.owner_serial = 0;
  seat->input_serials[seat->input_next] = serial;
  seat->input_next = (seat->input_next + 1) % INPUT_HISTORY;
  if (seat->input_count < INPUT_HISTORY) seat->input_count++;
  if (seat->primary_count < INPUT_HISTORY) seat->primary_count++;
}

bool seat_take_serial(struct seat *seat, struct wl_client *client, uint32_t serial, enum serial_use use) {
  if (!seat->focus || !seat->focus->base || wl_resource_get_client(seat->focus->base) != client) return false;
  unsigned *count = use == PRIMARY_SELECTION ? &seat->primary_count : &seat->input_count;
  for (unsigned i = 0; i < *count; i++) {
    unsigned slot = (seat->input_next + INPUT_HISTORY - i - 1) % INPUT_HISTORY;
    if (seat->input_serials[slot] != serial) continue;
    *count = 0;
    return true;
  }
  return false;
}
