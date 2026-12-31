#pragma once
#include <stdbool.h>
#include <wayland-client.h>
struct window_observer {
  struct wl_surface *surface, *popup_surface;
  struct wl_compositor *compositor;
  struct wl_buffer *popup_buffer, *cursor_buffer;
  struct wl_surface *cursor;
  struct wp_cursor_shape_manager_v1 *shapes;
  struct wp_cursor_shape_device_v1 *device;
  uint32_t enter_serial;
  struct xdg_wm_base *shell;
  struct xdg_surface *role, *popup_role;
  struct wl_seat *seat;
  struct xdg_toplevel *top;
  struct wp_viewport *viewport;
  bool commit, maximized;
};
/* Set before the pointer enters. Button 0x118 then asks for the text shape,
   0x119 with an old serial for the pointer shape. */
extern struct wp_cursor_shape_manager_v1 *observed_shapes;
/* Set before the seat has a pointer to print its gestures too. */
extern struct zwp_pointer_gestures_v1 *observed_gestures;
void observe_input(struct wl_registry *registry, uint32_t global, uint32_t version, struct window_observer *window);
struct test_output {
  struct wl_output *output;
  int x, y, width;
  uint32_t global;
  char name[32];
};
struct wl_output *observe_output(struct wl_registry *, uint32_t, uint32_t, struct test_output *);
void observe_membership(struct wl_surface *surface, struct wl_output *output);

struct drop_target {
  struct wl_display *display;
  struct wl_data_offer *offer;
  bool uris, png;
  const char *png_path;
};

void observe_drop(struct drop_target *, struct wl_display *, struct wl_seat *, struct wl_data_device_manager *);
