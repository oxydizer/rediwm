// Noninstalled fixture: use a real 10-bit headless swapchain so wlroots
// negotiates recorder buffers exactly as it would on a 10-bit DRM output.
#define _GNU_SOURCE
#define WLR_USE_UNSTABLE
#include <assert.h>
#include <dlfcn.h>
#include <drm_fourcc.h>
#include <string.h>
#include <xf86drm.h>
#include <wlr/render/wlr_renderer.h>
#include <wlr/backend/headless.h>
#include <wlr/types/wlr_output.h>

bool wlr_output_commit_state(struct wlr_output *out, const struct wlr_output_state *state) {
    static bool (*commit)(struct wlr_output *, const struct wlr_output_state *);
    if (!commit) commit = dlsym(RTLD_NEXT, "wlr_output_commit_state");
    assert(commit);
    if (wlr_output_is_headless(out) && (state->committed & WLR_OUTPUT_STATE_ENABLED) && state->enabled) {
        struct wlr_output_state deep = *state;
        // Match the production choice on NVIDIA, whose GBM consumers need
        // XB30 even when Vulkan can supply either 10-bit output format.
        drmVersionPtr version = drmGetVersion(wlr_renderer_get_drm_fd(out->renderer));
        bool xb30 = version && strcmp(version->name, "nvidia-drm") == 0;
        if (version) drmFreeVersion(version);
        wlr_output_state_set_render_format(&deep, xb30 ? DRM_FORMAT_XBGR2101010 : DRM_FORMAT_XRGB2101010);
        if (commit(out, &deep)) return true;
        wlr_output_state_set_render_format(&deep, xb30 ? DRM_FORMAT_XRGB2101010 : DRM_FORMAT_XBGR2101010);
        return commit(out, &deep);
    }
    return commit(out, state);
}
