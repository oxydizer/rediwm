// Noninstalled two-display fixture. Delay the second display's real completion
// point until another client buffer has replaced the one both displays read.
#define _GNU_SOURCE
#define WLR_USE_UNSTABLE
#define WLR_PRIVATE private
#include <assert.h>
#include <dlfcn.h>
#include <drm.h>
#include <stdio.h>
#include <wlr/render/drm_syncobj.h>
#include <wlr/types/wlr_linux_drm_syncobj_v1.h>

static struct wlr_drm_syncobj_timeline_waiter waiter;
static struct wlr_drm_syncobj_timeline *client, *first_reader, *held_reader, *gate;
static uint64_t client_point, held_point;
static bool checked;

static void released(struct wlr_drm_syncobj_timeline_waiter *ready) {
    wlr_drm_syncobj_timeline_waiter_finish(ready);
    wlr_drm_syncobj_timeline_unref(client);
    fputs("client release waited for both outputs\n", stderr);
}

bool wlr_linux_drm_syncobj_v1_state_add_release_point(struct wlr_linux_drm_syncobj_surface_v1_state *state,
        struct wlr_drm_syncobj_timeline *reader, uint64_t point, struct wl_event_loop *loop) {
    static __typeof__(&wlr_linux_drm_syncobj_v1_state_add_release_point) add;
    if (!add) add = dlsym(RTLD_NEXT, "wlr_linux_drm_syncobj_v1_state_add_release_point");
    assert(add);
    if (checked || !state->private.release_timeline) return add(state, reader, point, loop);

    if (client != state->private.release_timeline || client_point != state->private.release_point) {
        if (gate) {
            // The old surface state has been replaced. Its client release
            // must still be pending, even if the first GPU read has finished.
            bool done;
            assert(wlr_drm_syncobj_timeline_check(client, client_point, DRM_SYNCOBJ_WAIT_FLAGS_WAIT_FOR_SUBMIT, &done));
            assert(!done);
            assert(wlr_drm_syncobj_timeline_waiter_init(&waiter, client, client_point, 0, loop, released));
            assert(wlr_drm_syncobj_timeline_transfer(gate, 1, held_reader, held_point));
            wlr_drm_syncobj_timeline_unref(held_reader);
            wlr_drm_syncobj_timeline_unref(gate);
            checked = true;
        } else {
            wlr_drm_syncobj_timeline_unref(client);
            client = wlr_drm_syncobj_timeline_ref(state->private.release_timeline);
            client_point = state->private.release_point;
            first_reader = reader;
        }
    } else if (!gate && reader != first_reader) {
        // Two distinct output timelines sampled the very same client commit.
        gate = wlr_drm_syncobj_timeline_create(reader->drm_fd);
        assert(gate);
        held_reader = wlr_drm_syncobj_timeline_ref(reader);
        held_point = point;
        return add(state, gate, 1, loop);
    }
    return add(state, reader, point, loop);
}
