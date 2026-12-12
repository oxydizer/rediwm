// Noninstalled fixture for an older compositor. Keep the usual global
// filter and omit just the cursor-shape manager from registry adverts.
#define _GNU_SOURCE
#include <dlfcn.h>
#include <string.h>
#include <wayland-server-core.h>

static wl_display_global_filter_func_t original;

static bool without_shape(const struct wl_client *client,
                          const struct wl_global *global, void *data) {
    return strcmp(wl_global_get_interface(global)->name, "wp_cursor_shape_manager_v1") &&
           (!original || original(client, global, data));
}

void wl_display_set_global_filter(struct wl_display *display,
                                  wl_display_global_filter_func_t filter, void *data) {
    void (*install)(struct wl_display *, wl_display_global_filter_func_t, void *) =
        dlsym(RTLD_NEXT, "wl_display_set_global_filter");
    original = filter;
    install(display, without_shape, data);
}
