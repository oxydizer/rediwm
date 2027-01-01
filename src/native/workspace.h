#pragma once
#include <stdbool.h>
#include <stdint.h>

enum { NATIVE_WORKSPACE_COUNT = 32 };
struct desktop_workspace_state {
  bool enabled, split_mode, split_active, scrolling_mode;
  uint32_t current, existing, occupied, floating, scrolling;
};
bool desktop_workspace_select(void *server, uint32_t id);
bool desktop_workspace_move(void *server, uint32_t id);
bool desktop_workspace_cycle(void *server, bool forward);
void desktop_workspace_state(void *server, struct desktop_workspace_state *state);

// Experimental split layout; stacking remains the default.
bool desktop_layout_enabled(void *server);
void desktop_layout_set(void *server, bool enabled);
// Tiled modes: whether workspaces scroll unless they have a layout of their own.
bool desktop_layout_scrolling(void *server);
void desktop_layout_set_scrolling(void *server, bool scrolling);

bool desktop_layout_workspace_toggle(void *server);
// A workspace's own layout, or the desktop mode's.
enum desktop_workspace_layout { WORKSPACE_LAYOUT_MODE, WORKSPACE_LAYOUT_FLOATING, WORKSPACE_LAYOUT_SPLIT, WORKSPACE_LAYOUT_SCROLLING };
// False: the desktop is not tiled, or the session is locked.
bool desktop_layout_workspace_set(void *server, uint32_t id, enum desktop_workspace_layout layout);
