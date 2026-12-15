// A wl_touch peer for touch_mapping.py: maps a fullscreen window, binds
// wl_touch and reports every touch event on stdout. No host-session access.
#define _GNU_SOURCE
#include "xdg-shell-client-protocol.h"
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include <wayland-client.h>

static struct wl_display *display;
static struct wl_compositor *compositor;
static struct wl_shm *shm;
static struct wl_seat *seat;
static struct xdg_wm_base *wm;
static struct wl_surface *surface;
static struct xdg_surface *xdg;
static struct xdg_toplevel *toplevel;
static struct wl_touch *touch;
static int configured;
static int fs_configured;
static int fs_width = 400, fs_height = 400;

static void ping(void *d, struct xdg_wm_base *b, uint32_t serial) {
    (void)d;
    xdg_wm_base_pong(b, serial);
}
static const struct xdg_wm_base_listener wm_listener = {ping};

static void configure(void *d, struct xdg_surface *s, uint32_t serial) {
    (void)d;
    xdg_surface_ack_configure(s, serial);
    configured = 1;
}
static const struct xdg_surface_listener xdg_listener = {configure};

static void top_configure(void *d, struct xdg_toplevel *t, int32_t w, int32_t h, struct wl_array *states) {
    (void)d; (void)t; (void)states;
    // The fullscreen size; 0 keeps the last known or the default.
    if (w) fs_width = w;
    if (h) fs_height = h;
    if (w && h) fs_configured = 1;
    printf("configure %d %d\n", w, h);
}
static void top_close(void *d, struct xdg_toplevel *t) {
    (void)d; (void)t;
    puts("close");
}
static const struct xdg_toplevel_listener top_listener = {
    .configure = top_configure,
    .close = top_close,
};

static void touch_down(void *d, struct wl_touch *t, uint32_t serial, uint32_t time, struct wl_surface *s,
                       int32_t id, wl_fixed_t x, wl_fixed_t y) {
    (void)d; (void)t; (void)s;
    printf("touch-down %u %u %d %f %f\n", serial, time, id,
           wl_fixed_to_double(x), wl_fixed_to_double(y));
}
static void touch_up(void *d, struct wl_touch *t, uint32_t serial, uint32_t time, int32_t id) {
    (void)d; (void)t;
    printf("touch-up %u %u %d\n", serial, time, id);
}
static void touch_motion(void *d, struct wl_touch *t, uint32_t time, int32_t id, wl_fixed_t x, wl_fixed_t y) {
    (void)d; (void)t;
    printf("touch-motion %u %d %f %f\n", time, id, wl_fixed_to_double(x), wl_fixed_to_double(y));
}
static void touch_frame(void *d, struct wl_touch *t) {
    (void)d; (void)t;
    puts("touch-frame");
}
static void touch_cancel(void *d, struct wl_touch *t) {
    (void)d; (void)t;
    puts("touch-cancel");
}
static const struct wl_touch_listener touch_listener = {
    .down = touch_down,
    .up = touch_up,
    .motion = touch_motion,
    .frame = touch_frame,
    .cancel = touch_cancel,
};

static void pointer_enter(void *d, struct wl_pointer *p, uint32_t serial, struct wl_surface *s,
                          wl_fixed_t x, wl_fixed_t y) {
    (void)d; (void)p; (void)serial; (void)s;
    printf("pointer-enter %f %f\n", wl_fixed_to_double(x), wl_fixed_to_double(y));
}
static void pointer_leave(void *d, struct wl_pointer *p, uint32_t serial, struct wl_surface *s) {
    (void)d; (void)p; (void)serial; (void)s;
    puts("pointer-leave");
}
static void pointer_button(void *d, struct wl_pointer *p, uint32_t serial, uint32_t time,
                           uint32_t button, uint32_t state) {
    (void)d; (void)p; (void)serial; (void)time;
    printf("pointer-button %u %s\n", button, state == WL_POINTER_BUTTON_STATE_PRESSED ? "press" : "release");
}
static void pointer_motion(void *d, struct wl_pointer *p, uint32_t time, wl_fixed_t x, wl_fixed_t y) {
    (void)d; (void)p;
    printf("pointer-motion %u %f %f\n", time, wl_fixed_to_double(x), wl_fixed_to_double(y));
}
static void pointer_axis(void *d, struct wl_pointer *p, uint32_t time, uint32_t axis, wl_fixed_t v) {
    (void)d; (void)p; (void)time; (void)axis; (void)v;
}
static void pointer_frame(void *d, struct wl_pointer *p) {
    (void)d; (void)p;
}
static const struct wl_pointer_listener pointer_listener = {
    .enter = pointer_enter,
    .leave = pointer_leave,
    .motion = pointer_motion,
    .button = pointer_button,
    .axis = pointer_axis,
    .frame = pointer_frame,
};

static void caps(void *d, struct wl_seat *s, uint32_t capabilities) {
    (void)d;
    printf("caps %u\n", capabilities);
    if ((capabilities & WL_SEAT_CAPABILITY_POINTER)) {
        struct wl_pointer *pointer = wl_seat_get_pointer(s);
        wl_pointer_add_listener(pointer, &pointer_listener, NULL);
    }
    // REDIWM_TEST_NO_TOUCH: a client without wl_touch gets pointer emulation.
    if ((capabilities & WL_SEAT_CAPABILITY_TOUCH) && !touch && !getenv("REDIWM_TEST_NO_TOUCH")) {
        touch = wl_seat_get_touch(s);
        wl_touch_add_listener(touch, &touch_listener, NULL);
        puts("touch-bound");
    }
}
static void seat_name(void *d, struct wl_seat *s, const char *n) {
    (void)d; (void)s; (void)n;
}
static const struct wl_seat_listener seat_listener = {caps, seat_name};

static void global(void *d, struct wl_registry *r, uint32_t id, const char *interface, uint32_t version) {
    (void)d; (void)version;
    if (!strcmp(interface, "wl_compositor")) {
        compositor = wl_registry_bind(r, id, &wl_compositor_interface, 1);
    } else if (!strcmp(interface, "wl_shm")) {
        shm = wl_registry_bind(r, id, &wl_shm_interface, 1);
    } else if (!strcmp(interface, "wl_seat")) {
        seat = wl_registry_bind(r, id, &wl_seat_interface, 5);
        wl_seat_add_listener(seat, &seat_listener, NULL);
    } else if (!strcmp(interface, "xdg_wm_base")) {
        wm = wl_registry_bind(r, id, &xdg_wm_base_interface, 1);
        xdg_wm_base_add_listener(wm, &wm_listener, NULL);
    }
}
static void removed(void *d, struct wl_registry *r, uint32_t id) {
    (void)d; (void)r; (void)id;
}
static const struct wl_registry_listener registry_listener = {global, removed};

static void paint(int width, int height) {
    const size_t bytes = (size_t)width * height * 4;
    const char *name = "touch-client";
    int fd = shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600);
    assert(fd >= 0);
    shm_unlink(name);
    assert(ftruncate(fd, (off_t)bytes) == 0);
    unsigned *pixels = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    assert(pixels != MAP_FAILED);
    for (size_t i = 0; i < (size_t)width * height; i++) pixels[i] = 0xff3366aa;
    struct wl_shm_pool *pool = wl_shm_create_pool(shm, fd, (int32_t)bytes);
    struct wl_buffer *buffer = wl_shm_pool_create_buffer(pool, 0, width, height, width * 4, WL_SHM_FORMAT_ARGB8888);
    wl_shm_pool_destroy(pool);
    close(fd);
    wl_surface_attach(surface, buffer, 0, 0);
    wl_surface_damage(surface, 0, 0, width, height);
    wl_surface_commit(surface);
    wl_buffer_destroy(buffer);
}

int main(void) {
    setbuf(stdout, NULL);
    display = wl_display_connect(NULL);
    assert(display);
    struct wl_registry *r = wl_display_get_registry(display);
    wl_registry_add_listener(r, &registry_listener, NULL);
    wl_display_roundtrip(display);
    assert(compositor && shm && wm && seat);
    // The caps event follows the bind; a second roundtrip delivers it.
    wl_display_roundtrip(display);
    assert(touch || getenv("REDIWM_TEST_NO_TOUCH"));
    surface = wl_compositor_create_surface(compositor);
    xdg = xdg_wm_base_get_xdg_surface(wm, surface);
    xdg_surface_add_listener(xdg, &xdg_listener, NULL);
    toplevel = xdg_surface_get_toplevel(xdg);
    xdg_toplevel_add_listener(toplevel, &top_listener, NULL);
    xdg_toplevel_set_app_id(toplevel, "rediwm.touch-peer");
    xdg_toplevel_set_fullscreen(toplevel, NULL);
    wl_surface_commit(surface);
    while (!configured) assert(wl_display_dispatch(display) >= 0);
    wl_surface_commit(surface);
    while (!fs_configured) assert(wl_display_dispatch(display) >= 0);
    paint(fs_width, fs_height);
    wl_display_roundtrip(display);
    puts("ready");

    struct pollfd fds[2] = {
        {.fd = wl_display_get_fd(display), .events = POLLIN},
        {.fd = STDIN_FILENO, .events = POLLIN},
    };
    for (;;) {
        assert(wl_display_flush(display) >= 0);
        assert(poll(fds, 2, -1) >= 0);
        if (fds[0].revents & POLLIN) assert(wl_display_dispatch(display) >= 0);
        if (fds[1].revents & POLLIN) {
            char line[64];
            if (!fgets(line, sizeof(line), stdin)) break;
            if (!strcmp(line, "quit\n")) break;
            if (!strcmp(line, "sync\n")) {
                assert(wl_display_roundtrip(display) >= 0);
                puts("sync-done");
            }
        }
    }
    return 0;
}
