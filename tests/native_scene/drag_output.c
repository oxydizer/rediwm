// Noninstalled fixture. Give only the isolated headless parent a chosen mode.
#define _GNU_SOURCE
#define WLR_USE_UNSTABLE
#include <assert.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <wlr/backend/headless.h>
#include <wlr/backend/multi.h>

static void add_output(struct wlr_backend *backend, void *data) {
  if (!wlr_backend_is_headless(backend)) return;
  unsigned width, height;
  assert(sscanf(getenv("REDIWM_TEST_DRAG_SIZE"), "%ux%u", &width, &height) == 2);
  assert(wlr_headless_add_output(backend, width, height));
}

bool wlr_backend_start(struct wlr_backend *backend) {
  bool (*start)(struct wlr_backend *) = dlsym(RTLD_NEXT, "wlr_backend_start");
  assert(start);
  if (wlr_backend_is_multi(backend)) wlr_multi_for_each_backend(backend, add_output, NULL);
  return start(backend);
}
