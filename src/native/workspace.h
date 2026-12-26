#pragma once
#include <stdbool.h>
#include <stdint.h>

enum { NATIVE_WORKSPACE_COUNT = 32 };
struct desktop_workspace_state {
  bool enabled, split_mode, split_active;
  uint32_t current, existing, occupied, floating;
};
bool desktop_workspace_select(void *server, uint32_t id);
bool desktop_workspace_move(void *server, uint32_t id);
bool desktop_workspace_cycle(void *server, bool forward);
void desktop_workspace_state(void *server, struct desktop_workspace_state *state);

// Experimental split layout; stacking remains the default.
bool desktop_layout_enabled(void *server);
void desktop_layout_set(void *server, bool enabled);

bool desktop_layout_workspace_toggle(void *server);
// False: split mode is off, or the session is locked.
bool desktop_layout_workspace_set(void *server, uint32_t id, bool split);
