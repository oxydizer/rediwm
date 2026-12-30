// Exercise both the C seat layout and the exported serial policy.
#include "seat.h"
#include <assert.h>

static char alice, bob;
struct wl_client *wl_resource_get_client(struct wl_resource *device) {
  return (struct wl_client *)device;
}

int main(void) {
  struct surface focus = {.base = (struct wl_resource *)&alice};
  struct seat seat = {0};
  struct wl_client *client = (struct wl_client *)&alice;
  remember_input(&seat, focus.base, 9);
  seat.focus = &focus;
  remember_input(&seat, (struct wl_resource *)&bob, 10);
  assert(!seat_take_serial(&seat, client, 9, INPUT_ACTION));
  assert(!seat_take_serial(&seat, client, 10, INPUT_ACTION));
  remember_input(&seat, focus.base, UINT32_MAX);
  remember_input(&seat, focus.base, 1);
  assert(!seat_take_serial(&seat, (struct wl_client *)&bob, 1, INPUT_ACTION));
  assert(seat_take_serial(&seat, client, UINT32_MAX, INPUT_ACTION));
  remember_input(&seat, focus.base, 1);
  assert(!seat_take_serial(&seat, client, 1, INPUT_ACTION));
  assert(seat_take_serial(&seat, client, 1, PRIMARY_SELECTION));
  assert(!seat_take_serial(&seat, client, UINT32_MAX, PRIMARY_SELECTION));
  seat.primary.owner_serial = 1;
  for (unsigned i = 2; i <= INPUT_HISTORY; ++i) remember_input(&seat, focus.base, i);
  assert(seat.primary.owner_serial == 1);
  remember_input(&seat, focus.base, INPUT_HISTORY + 1);
  assert(seat.primary.owner_serial == 0);
  assert(!seat_take_serial(&seat, client, 1, PRIMARY_SELECTION));
  assert(seat_take_serial(&seat, client, 2, INPUT_ACTION));
  seat_reset_serials(&seat);
  assert(!seat_take_serial(&seat, client, 2, PRIMARY_SELECTION));
  remember_input(&seat, focus.base, 3);
  assert(seat_take_serial(&seat, client, 3, PRIMARY_SELECTION));

  struct server server = {0};
  struct surface other = {.base = (struct wl_resource *)&bob};
  focus.root = &focus;
  other.root = &other;
  seat.server = &server;
  seat.active = true;
  seat.clipboard.focus = client;
  seat.hover = &focus;
  remember_selection_enter(&seat, focus.base, 5116);
  assert(!seat_take_serial(&seat, client, 5116, INPUT_ACTION));
  assert(!seat_take_serial(&seat, client, 5116, PRIMARY_SELECTION));
  assert(!seat_take_selection_enter(&seat, (struct wl_client *)&bob, 5116));
  assert(seat_take_selection_enter(&seat, client, 5116));
  assert(!seat_take_selection_enter(&seat, client, 5116));
  remember_selection_enter(&seat, focus.base, 5117);
  remember_selection_enter(&seat, focus.base, 5118);
  assert(!seat_take_selection_enter(&seat, client, 5117));
  assert(seat_take_selection_enter(&seat, client, 5118));
  remember_selection_enter(&seat, focus.base, 5119);
  remember_input(&seat, focus.base, 5120);
  assert(!seat_take_selection_enter(&seat, client, 5119));
  assert(seat_take_serial(&seat, client, 5120, INPUT_ACTION));
  remember_selection_enter(&seat, focus.base, 5121);
  seat_reset_serials(&seat);
  assert(!seat_take_selection_enter(&seat, client, 5121));
  seat.hover = &other;
  remember_selection_enter(&seat, other.base, 5122);
  assert(!seat_take_selection_enter(&seat, client, 5122));
  seat.hover = &focus;
  seat.active = false;
  remember_selection_enter(&seat, focus.base, 5123);
  assert(!seat_take_selection_enter(&seat, client, 5123));
  seat.active = true;
  server.locker = (void *)&server;
  remember_selection_enter(&seat, focus.base, 5124);
  assert(!seat_take_selection_enter(&seat, client, 5124));
  server.locker = NULL;
  server.capture_suspended = true;
  remember_selection_enter(&seat, focus.base, 5125);
  assert(!seat_take_selection_enter(&seat, client, 5125));
}
