#pragma once
#include "server.h"

struct direct_input;
struct libseat;
struct direct_input *direct_input_start(struct server *, struct libseat *);
void direct_input_session_lost(struct direct_input *);
void direct_input_stop(struct direct_input *);
// The layout moved under the pointer without restarting the devices.
void direct_input_relocated(struct direct_input *);
// Called only by the opt-in private simulated-seat IPC host.
int direct_input_test_warp(struct direct_input *, uint64_t caller, double x, double y);
// Zero = handled; negative result enumerates a refused private key transition.
int direct_input_test_key(struct direct_input *, uint64_t caller, uint32_t code, bool pressed);
int direct_input_test_typing(struct direct_input *, uint64_t caller, const uint8_t *bytes, size_t len, bool text_mode);
int direct_input_test_click(struct direct_input *, uint64_t caller, uint32_t code);
int direct_input_test_button(struct direct_input *, uint64_t caller, uint32_t code, bool pressed);
void direct_input_test_button_close(struct direct_input *, uint64_t caller);
void direct_input_test_key_close(struct direct_input *, uint64_t caller);
int direct_input_test_scroll(struct direct_input *, uint64_t caller, double dx, double dy, bool finger);
void direct_input_test_scroll_close(struct direct_input *, uint64_t caller);
/* Read only the requesting fixture caller's held synthetic input. No physical
 * key or button ledger is exported; a different caller receives empty sets. */
int direct_input_test_held(struct direct_input *, uint64_t caller, uint32_t *keys, size_t capacity, uint32_t *button);
// Startup-only controlled overlay probe: dispatch the existing input context
// while the normal event loop is not yet running. Seat disable aborts the probe.
bool direct_input_probe_poll(struct direct_input *, int timeout_ms, uint64_t *event_ns, uint64_t *count);

struct cursor_stamp {
  struct rediwm_snap position;
  uint64_t revision;
};

struct direct_cursor {
  struct cursor_stamp stamp;
  struct rediwm_snap source;
  pixman_image_t *image, *mask;
  const pixman_transform_t *matrix;
};

struct direct_cursor direct_input_cursor(struct direct_input *, const struct output_head *, struct surface *window);
bool direct_cursor_paint(const struct direct_cursor *, pixman_image_t *target);
