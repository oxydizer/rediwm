// Fail one acquire from the window fixture's swapchain, leaving its display running.
#define _GNU_SOURCE
#define WLR_USE_UNSTABLE
#include <assert.h>
#include <dlfcn.h>
#include <stdlib.h>
#include <unistd.h>
#include <wlr/render/swapchain.h>

struct wlr_buffer *wlr_swapchain_acquire(struct wlr_swapchain *swapchain) {
    const char *marker = getenv("REDIWM_TEST_WINDOW_ACQUIRE");
    if (swapchain->width == 200 && swapchain->height == 150 && marker && unlink(marker) == 0) return NULL;
    struct wlr_buffer *(*acquire)(struct wlr_swapchain *) = dlsym(RTLD_NEXT, "wlr_swapchain_acquire");
    assert(acquire);
    return acquire(swapchain);
}
