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
}
