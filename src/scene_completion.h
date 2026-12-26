// A successful output publication and retirement of issued GPU work are
// different obligations. This policy is independent of EGL and DRM handles.
#pragma once
#include <stdbool.h>

struct scene_completion_ops {
    int (*export_fence)(void *);
    bool (*publish_implicit)(void *, int);
    bool (*publish_explicit)(void *, int);
    void (*close_fence)(void *, int);
    void (*flush)(void *);
    void (*finish)(void *);
    void (*retire)(void *);
};

static inline bool scene_complete(const struct scene_completion_ops *ops, void *ctx,
        bool failed, bool implicit, bool explicit_signal) {
    bool ok = !failed;
    if (ok && (implicit || explicit_signal)) {
        int fd = ops->export_fence(ctx);
        ok = fd >= 0;
        if (ok && implicit) ok = ops->publish_implicit(ctx, fd);
        // Publish the explicit success point only after every implicit
        // dependency has been published. Nothing fallible follows it.
        if (ok && explicit_signal) ok = ops->publish_explicit(ctx, fd);
        if (fd >= 0) ops->close_fence(ctx, fd);
    } else if (ok) {
        ops->flush(ctx);
    }
    // Even an unsuccessful pass may have issued GPU reads and writes.
    if (!ok) ops->finish(ctx);
    ops->retire(ctx);
    return ok;
}
