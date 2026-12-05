// A node owns an uploaded shm texture. An asynchronous scene pass may keep it
// alive across node replacement, without retaining the original shm buffer.
#pragma once
#include <stdlib.h>
#include <wlr/render/wlr_texture.h>

struct scene_texture_ref {
    struct wlr_texture *texture;
    unsigned refs;
};
static inline void scene_texture_unref(struct scene_texture_ref *ref) {
    if (ref && --ref->refs == 0) {
        wlr_texture_destroy(ref->texture);
        free(ref);
    }
}
