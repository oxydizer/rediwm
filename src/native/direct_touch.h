#pragma once
#include "server.h"

struct desktop_host;
struct libinput_device;

struct direct_touches {
  struct wl_list devices;
  const struct desktop_host *host;
};

struct touch_mapping {
  struct rediwm_snap box;
  bool output;
  enum wl_output_transform transform;
};

// Resolve current output boxes rather than retaining a connector pointer.
// Explicit unavailable targets suspend input; automatic mappings may fall back.
bool direct_touch_select(const struct output_head *, unsigned count, struct rediwm_snap layout,
                         bool configured, const char *wanted, bool reported, const char *backend,
                         struct touch_mapping *result);
// Absolute input is calibrated by libinput in the connector's physical
// orientation, then mapped into the upright logical output rectangle.
int direct_touch_input_width(const struct touch_mapping *);
int direct_touch_input_height(const struct touch_mapping *);
void direct_touch_position(const struct touch_mapping *, double local_x, double local_y, double *x, double *y);
void direct_touches_init(struct direct_touches *, const struct desktop_host *);
bool direct_touch_added(struct direct_touches *, struct libinput_device *, bool *collision);
// True when a device now works on another output, or on none.
bool direct_touches_refresh(struct direct_touches *);
bool direct_touch_removed(struct direct_touches *, struct libinput_device *);
void direct_touches_finish(struct direct_touches *);
bool direct_touch_mapping(struct direct_touches *, struct libinput_device *, const struct server *,
                          struct touch_mapping *);
