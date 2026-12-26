// Private physical benchmark client. A new, correctly sized SHM image is
// committed for every changed xdg configure. No viewport or stale scaling.
#define _GNU_SOURCE
#include <wayland-client.h>
#include "resize-xdg-client.h"
#include <assert.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

struct fixture {
    struct wl_display *display;
    struct wl_compositor *compositor;
    struct wl_shm *shm;
    struct xdg_wm_base *shell;
    struct wl_surface *surface;
    int width, height, drawn_width, drawn_height;
    int resizing, running, alpha_fixture;
    unsigned pending, probe, revision;
    uint64_t received_ns;
};

static uint64_t now_ns(void) {
    struct timespec now;
    assert(clock_gettime(CLOCK_MONOTONIC, &now) == 0);
    return (uint64_t)now.tv_sec * 1000000000 + now.tv_nsec;
}

static void release(void *data, struct wl_buffer *buffer) {
    struct fixture *f = data;
    assert(f->pending);
    f->pending--;
    wl_buffer_destroy(buffer);
}

static const struct wl_buffer_listener releases = {.release = release};

static void draw(struct fixture *f) {
    assert(f->width >= 320 && f->width <= 560 && f->height >= 240 && f->height <= 360);
    assert(f->pending < 32);
    int stride = f->width * 4 + (f->probe ? 16 : 0);
    int offset = f->probe ? 8 : 0;
    int bytes = offset + stride * f->height;
    int fd = memfd_create("clint-resize", MFD_CLOEXEC);
    assert(fd >= 0 && !ftruncate(fd, bytes));
    uint32_t *pixels = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    assert(pixels != MAP_FAILED);
    for (int y = 0; y < f->height; ++y)
        for (int x = 0; x < f->width; ++x)
            pixels[(offset + y * stride) / 4 + x] = x < 4 || y < 4 || x >= f->width - 4 || y >= f->height - 4 ?
                0x00ffffff : (((x / 32) ^ (y / 32)) & 1 ? 0x001753bb : 0x00ffb12a);
    if (f->probe) {
        for (int y = 0; y < f->height; ++y)
            for (int x = 0; x < f->width; ++x) {
                // Toggle two adjacent patches independently. Each revision
                // changes exactly one 16x16 area, while a two-frame-old
                // retired name needs their 32x16 bounding union.
                int changed = f->probe == 2 ? (f->revision & 1) :
                    (y >= 32 && y < 48 &&
                     ((x >= 32 && x < 48 && (((f->revision + 1) / 2) & 1)) ||
                      (x >= 48 && x < 64 && ((f->revision / 2) & 1))));
                pixels[(offset + y * stride) / 4 + x] = changed ?
                    0x80502010 : 0x80204060; // premultiplied ARGB
            }
    } else if (f->alpha_fixture) {
        // Actual transparent and premultiplied translucent areas inside the
        // window, not merely decorative or capacity padding pixels.
        for (int y = 0; y < f->height; ++y)
            for (int x = 0; x < f->width; ++x) {
                uint32_t *pixel = &pixels[(offset + y * stride) / 4 + x];
                *pixel |= 0xff000000u;
                if (x >= 16 && x < 64 && y >= 16 && y < 64) *pixel = 0;
                if (x >= 80 && x < 128 && y >= 16 && y < 64) *pixel = 0x80402010u;
            }
    }
    assert(!munmap(pixels, bytes));
    struct wl_shm_pool *pool = wl_shm_create_pool(f->shm, fd, bytes);
    assert(pool);
    close(fd);
    struct wl_buffer *buffer = wl_shm_pool_create_buffer(pool, offset, f->width, f->height, stride, (f->probe || f->alpha_fixture) ? WL_SHM_FORMAT_ARGB8888 : WL_SHM_FORMAT_XRGB8888);
    wl_shm_pool_destroy(pool);
    assert(buffer);
    wl_buffer_add_listener(buffer, &releases, f);
    f->pending++;
    wl_surface_attach(f->surface, buffer, 0, 0);
    if (f->probe == 1 && f->revision)
        wl_surface_damage(f->surface, (f->revision & 1) ? 32 : 48, 32, 16, 16);
    else
        wl_surface_damage(f->surface, 0, 0, f->width, f->height);
    f->drawn_width = f->width;
    f->drawn_height = f->height;
}

static void ping(void *data, struct xdg_wm_base *shell, uint32_t serial) {
    (void)data;
    xdg_wm_base_pong(shell, serial);
}
static const struct xdg_wm_base_listener pings = {.ping = ping};

static void config_size(void *data, struct xdg_toplevel *top, int32_t width, int32_t height, struct wl_array *states) {
    (void)top;
    struct fixture *f = data;
    f->received_ns = now_ns();
    if (width > 0 && height > 0) {
        f->width = width;
        f->height = height;
    }
    f->resizing = 0;
    uint32_t *state;
    wl_array_for_each(state, states)
        if (*state == XDG_TOPLEVEL_STATE_RESIZING) f->resizing = 1;
}

static void closed(void *data, struct xdg_toplevel *top) {
    (void)top;
    ((struct fixture *)data)->running = 0;
}
static const struct xdg_toplevel_listener sizes = {.configure = config_size, .close = closed};

static void configure(void *data, struct xdg_surface *role, uint32_t serial) {
    struct fixture *f = data;
    xdg_surface_ack_configure(role, serial);
    int changed = f->width != f->drawn_width || f->height != f->drawn_height;
    if (changed) {
        draw(f);
        xdg_surface_set_window_geometry(role, 0, 0, f->width, f->height);
    }
    wl_surface_commit(f->surface);
    assert(wl_display_flush(f->display) >= 0);
    printf("resize-client serial=%u width=%d height=%d resizing=%d changed=%d receive_ns=%llu submit_ns=%llu\n",
           serial, f->width, f->height, f->resizing, changed,
           (unsigned long long)f->received_ns, (unsigned long long)now_ns());
}
static const struct xdg_surface_listener configs = {.configure = configure};

static void global(void *data, struct wl_registry *registry, uint32_t name, const char *interface, uint32_t version) {
    (void)version;
    struct fixture *f = data;
    if (!strcmp(interface, wl_compositor_interface.name))
        f->compositor = wl_registry_bind(registry, name, &wl_compositor_interface, 1);
    else if (!strcmp(interface, wl_shm_interface.name))
        f->shm = wl_registry_bind(registry, name, &wl_shm_interface, 1);
    else if (!strcmp(interface, xdg_wm_base_interface.name))
        f->shell = wl_registry_bind(registry, name, &xdg_wm_base_interface, 1);
}
static void removed(void *data, struct wl_registry *registry, uint32_t name) {
    (void)data; (void)registry; (void)name;
}
static const struct wl_registry_listener globals = {.global = global, .global_remove = removed};

int resize_background(unsigned width, unsigned height);

static void painted(void *data, struct wl_callback *callback, uint32_t time) {
    (void)time;
    *(int *)data = 1;
    wl_callback_destroy(callback);
}
static const struct wl_callback_listener frames = {.done = painted};

// Wait for a frame callback on every commit. No physical input is needed;
// exact receipt count makes the small/full damage workloads comparable.
static void upload_probe(struct fixture *f) {
    while (!f->drawn_width && f->running)
        assert(wl_display_dispatch(f->display) >= 0);
    assert(f->running && f->drawn_width == 320 && f->drawn_height == 240);
    for (unsigned frame = 1; frame <= 241; ++frame) {
        int done = 0;
        struct wl_callback *callback = wl_surface_frame(f->surface);
        assert(callback);
        wl_callback_add_listener(callback, &frames, &done);
        if (frame > 1) {
            f->revision++;
            draw(f);
        }
        wl_surface_commit(f->surface);
        while (!done && f->running)
            assert(wl_display_dispatch(f->display) >= 0);
        assert(f->running && done);
    }
    printf("shm-fixture-PASS updates=%u width=%d height=%d patch_pixels=%d\n", f->revision, f->width, f->height, f->probe == 1 ? 256 : f->width * f->height);
}


int main(int argc, char **argv) {
    // Do not open an inherited desktop or a host Wayland socket.
    const char *display = getenv("WAYLAND_DISPLAY");
    assert(display && !strncmp(display, "native-session-", 15) && !getenv("WAYLAND_SOCKET"));
    if (argc == 4 && !strcmp(argv[1], "--background")) {
        char *end_w, *end_h;
        unsigned long w = strtoul(argv[2], &end_w, 10), h = strtoul(argv[3], &end_h, 10);
        assert(!*end_w && !*end_h && w >= 800 && w <= 4096 && h >= 600 && h <= 4096);
        return resize_background((unsigned)w, (unsigned)h);
    }
    unsigned probe = 0;
    if (argc == 3 && !strcmp(argv[1], "--shm-probe")) {
        if (!strcmp(argv[2], "small")) probe = 1;
        if (!strcmp(argv[2], "full")) probe = 2;
        assert(probe);
    } else assert(argc == 1);
    struct fixture f = {.width = 320, .height = 240, .running = 1, .probe = probe, .alpha_fixture = getenv("REDIWM_NATIVE_OVERLAY_MODIFIER_ALPHA") != NULL};
    assert(!f.probe || !f.alpha_fixture);
    setbuf(stdout, NULL);
    f.display = wl_display_connect(display);
    assert(f.display);
    struct wl_registry *registry = wl_display_get_registry(f.display);
    wl_registry_add_listener(registry, &globals, &f);
    assert(wl_display_roundtrip(f.display) >= 0 && f.compositor && f.shm && f.shell);
    xdg_wm_base_add_listener(f.shell, &pings, &f);
    f.surface = wl_compositor_create_surface(f.compositor);
    struct xdg_surface *role = xdg_wm_base_get_xdg_surface(f.shell, f.surface);
    struct xdg_toplevel *top = xdg_surface_get_toplevel(role);
    xdg_toplevel_add_listener(top, &sizes, &f);
    xdg_surface_add_listener(role, &configs, &f);
    xdg_toplevel_set_title(top, "clint-resize-benchmark");
    xdg_toplevel_set_app_id(top, "clint-resize-benchmark");
    xdg_toplevel_set_min_size(top, 320, 240);
    xdg_toplevel_set_max_size(top, 560, 360);
    wl_surface_commit(f.surface);
    if (probe) {
        upload_probe(&f);
        wl_display_disconnect(f.display);
        return 0;
    }
    while (f.running && wl_display_dispatch(f.display) >= 0) {}
    wl_display_disconnect(f.display);
    return f.running ? 1 : 0;
}
