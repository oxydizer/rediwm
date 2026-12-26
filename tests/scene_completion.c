// Exercise the same completion policy used by the GLES pass without a GPU.
#include "../src/scene_completion.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

struct fixture {
    char trace[16];
    int retained, fd, export_result;
    bool implicit_ok, explicit_ok, drained, flushed, published;
};

static void record(struct fixture *f, char event) {
    size_t n = strlen(f->trace);
    assert(n + 1 < sizeof(f->trace));
    f->trace[n] = event;
}

static int export_fence(void *ctx) {
    struct fixture *f = ctx;
    record(f, 'E');
    assert(f->fd == -1);
    return f->fd = f->export_result;
}

static bool implicit(void *ctx, int fd) {
    struct fixture *f = ctx;
    record(f, 'I');
    assert(fd == f->fd && f->retained == 3);
    return f->implicit_ok;
}

static bool explicit_signal(void *ctx, int fd) {
    struct fixture *f = ctx;
    record(f, 'S');
    assert(fd == f->fd && f->retained == 3);
    return f->published = f->explicit_ok;
}

static void close_fence(void *ctx, int fd) {
    struct fixture *f = ctx;
    record(f, 'C');
    assert(fd == f->fd && fd >= 0);
    f->fd = -1;
}

static void flush(void *ctx) {
    struct fixture *f = ctx;
    record(f, 'F');
    f->flushed = true;
}

static void finish(void *ctx) {
    struct fixture *f = ctx;
    record(f, 'D');
    assert(f->fd == -1 && f->retained == 3);
    f->drained = true;
}

static void retire(void *ctx) {
    struct fixture *f = ctx;
    record(f, 'R');
    assert(f->fd == -1 && f->retained == 3);
    f->retained = 0;
}

static void check(bool failed, bool implicit_needed, bool explicit_needed,
        int fd, bool implicit_ok, bool explicit_ok, const char *trace, bool success) {
    struct fixture f = {.retained = 3, .fd = -1, .export_result = fd,
        .implicit_ok = implicit_ok, .explicit_ok = explicit_ok};
    const struct scene_completion_ops ops = {export_fence, implicit, explicit_signal,
        close_fence, flush, finish, retire};
    assert(scene_complete(&ops, &f, failed, implicit_needed, explicit_needed) == success);
    assert(strcmp(f.trace, trace) == 0);
    assert(f.retained == 0 && f.fd == -1);
    assert(f.drained == !success);
    assert(f.published == (success && explicit_needed));
    assert(f.flushed == (success && !implicit_needed && !explicit_needed));
}

int main(void) {
    check(false, true, true, 7, true, true, "EISCR", true);
    check(false, true, false, 7, true, true, "EICR", true);
    check(false, false, true, 7, true, true, "ESCR", true);
    check(false, false, false, 7, true, true, "FR", true);
    check(true, true, true, 7, true, true, "DR", false);
    check(true, false, false, 7, true, true, "DR", false);
    check(false, true, true, -1, true, true, "EDR", false);
    check(false, true, true, 7, false, true, "EICDR", false);
    check(false, true, true, 7, true, false, "EISCDR", false);
    puts("PASS: GLES completion publication, error drain and retained buffer retirement");
}
