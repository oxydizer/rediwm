// A bounded, static, translucent desktop scene for the physical resize A/B.
// Each independent bottom-layer panel must receive presentation feedback.
// No timers, frame callbacks, pointer input or new buffers after setup.
#define _GNU_SOURCE
#include <wayland-client.h>
#include "resize-layer-client.h"
#include "resize-presentation-client.h"
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

enum { PANEL_COUNT = 12 };
struct scene;
struct panel {
    struct scene *scene;
    struct wl_surface *surface;
    struct zwlr_layer_surface_v1 *role;
    unsigned index, width, height, x, y;
    int configured, presented;
};
struct scene {
    struct wl_display *display;
    struct wl_compositor *compositor;
    struct wl_shm *shm;
    struct zwlr_layer_shell_v1 *shell;
    struct wp_presentation *presentation;
    struct panel panels[PANEL_COUNT];
    unsigned shown;
};

static void released(void *data, struct wl_buffer *buffer) {
    (void)data;
    wl_buffer_destroy(buffer);
}
static const struct wl_buffer_listener releases = {.release = released};

static uint32_t pixel(unsigned index, unsigned x, unsigned y, unsigned w, unsigned h) {
    // Premultiplied ARGB. Translucency prevents opaque culling of lower
    // layers. Draw distinct title strips, rows, a chart and a tinted border.
    unsigned a = 176, r = 18 + index * 7, g = 36 + index * 5, b = 70 + index * 6;
    if (x < 3 || y < 3 || x >= w - 3 || y >= h - 3) {
        a = 220; r = 190; g = 168; b = 105;
    } else if (y < 34) {
        a = 210; r = 55 + index * 9; g = 120; b = 150;
    } else if (x > 18 && x < w / 2 && y >= 40 && (y - 40) % 24 < 3) {
        r = 128; g = 148; b = 155;
    } else if (x > w / 2 && y > h / 4 &&
               y > h - 20 - ((x / 16 + index * 3) % 13) * (h / 19)) {
        a = 192; r = 42; g = 166; b = 132;
    }
    return a << 24 | r * a / 255 << 16 | g * a / 255 << 8 | b * a / 255;
}

static void output(void *data, struct wp_presentation_feedback *feedback, struct wl_output *head) {
    (void)data; (void)feedback; (void)head;
}
static void presented(void *data, struct wp_presentation_feedback *feedback,
                      uint32_t hi, uint32_t lo, uint32_t ns, uint32_t refresh,
                      uint32_t seq_hi, uint32_t seq_lo, uint32_t flags) {
    (void)hi; (void)lo; (void)ns; (void)refresh; (void)seq_hi; (void)seq_lo;
    struct panel *p = data;
    // Clint reports VSYNC for physical KMS completion. Do not require flags
    // (HW_COMPLETION/HW_CLOCK) that its current backend does not advertise.
    assert(flags & WP_PRESENTATION_FEEDBACK_KIND_VSYNC);
    assert(!p->presented);
    p->presented = 1;
    wp_presentation_feedback_destroy(feedback);
    printf("resize-background-presented index=%u x=%u y=%u width=%u height=%u\n",
           p->index, p->x, p->y, p->width, p->height);
    if (++p->scene->shown == PANEL_COUNT)
        printf("resize-background-ready panels=%u\n", p->scene->shown);
}
static void discarded(void *data, struct wp_presentation_feedback *feedback) {
    (void)data; (void)feedback;
    fputs("resize-background: panel presentation discarded\n", stderr);
    exit(1);
}
static const struct wp_presentation_feedback_listener presentations = {
    .sync_output = output, .presented = presented, .discarded = discarded,
};

static void configure(void *data, struct zwlr_layer_surface_v1 *role,
                      uint32_t serial, uint32_t w, uint32_t h) {
    struct panel *p = data;
    struct scene *s = p->scene;
    // A changing output or panel size invalidates the matched scene.
    assert(!p->configured && w == p->width && h == p->height);
    p->configured = 1;
    zwlr_layer_surface_v1_ack_configure(role, serial);
    size_t bytes = (size_t)w * h * 4;
    int fd = memfd_create("clint-resize-background", MFD_CLOEXEC);
    assert(fd >= 0 && !ftruncate(fd, (off_t)bytes));
    uint32_t *pixels = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    assert(pixels != MAP_FAILED);
    for (unsigned y = 0; y < h; ++y)
        for (unsigned x = 0; x < w; ++x)
            pixels[(size_t)y * w + x] = pixel(p->index, x, y, w, h);
    assert(!munmap(pixels, bytes));
    struct wl_shm_pool *pool = wl_shm_create_pool(s->shm, fd, (int)bytes);
    assert(pool);
    close(fd);
    struct wl_buffer *buffer = wl_shm_pool_create_buffer(pool, 0, w, h, w * 4, WL_SHM_FORMAT_ARGB8888);
    wl_shm_pool_destroy(pool);
    assert(buffer);
    wl_buffer_add_listener(buffer, &releases, NULL);
    struct wp_presentation_feedback *receipt = wp_presentation_feedback(s->presentation, p->surface);
    assert(receipt);
    wp_presentation_feedback_add_listener(receipt, &presentations, p);
    wl_surface_attach(p->surface, buffer, 0, 0);
    wl_surface_damage(p->surface, 0, 0, w, h);
    wl_surface_commit(p->surface);
}
static void closed(void *data, struct zwlr_layer_surface_v1 *role) {
    (void)data; (void)role;
    fputs("resize-background: static panel closed\n", stderr);
    exit(1);
}
static const struct zwlr_layer_surface_v1_listener layers = {.configure = configure, .closed = closed};

static void global(void *data, struct wl_registry *registry, uint32_t name,
                   const char *interface, uint32_t version) {
    (void)version;
    struct scene *s = data;
    if (!strcmp(interface, wl_compositor_interface.name))
        s->compositor = wl_registry_bind(registry, name, &wl_compositor_interface, 1);
    else if (!strcmp(interface, wl_shm_interface.name))
        s->shm = wl_registry_bind(registry, name, &wl_shm_interface, 1);
    else if (!strcmp(interface, zwlr_layer_shell_v1_interface.name))
        s->shell = wl_registry_bind(registry, name, &zwlr_layer_shell_v1_interface, 1);
    else if (!strcmp(interface, wp_presentation_interface.name))
        s->presentation = wl_registry_bind(registry, name, &wp_presentation_interface, 1);
}
static void removed(void *data, struct wl_registry *registry, uint32_t name) {
    (void)data; (void)registry; (void)name;
}
static const struct wl_registry_listener globals = {.global = global, .global_remove = removed};
static void clock_id(void *data, struct wp_presentation *presentation, uint32_t clock) {
    (void)data; (void)presentation; (void)clock;
}
static const struct wp_presentation_listener clocks = {.clock_id = clock_id};
static unsigned minimum(unsigned a, unsigned b) { return a < b ? a : b; }

int resize_background(unsigned width, unsigned height) {
    assert(width >= 800 && width <= 4096 && height >= 600 && height <= 4096);
    struct scene s = {0};
    setbuf(stdout, NULL);
    s.display = wl_display_connect(getenv("WAYLAND_DISPLAY"));
    assert(s.display);
    struct wl_registry *registry = wl_display_get_registry(s.display);
    wl_registry_add_listener(registry, &globals, &s);
    assert(wl_display_roundtrip(s.display) >= 0 && s.compositor && s.shm && s.shell && s.presentation);
    wp_presentation_add_listener(s.presentation, &clocks, NULL);
    for (unsigned i = 0; i < PANEL_COUNT; ++i) {
        struct panel *p = &s.panels[i];
        p->scene = &s; p->index = i;
        p->width = minimum(width * 45 / 100, 960);
        p->height = minimum(height / 2, 640);
        p->x = 24 + (i % 4) * (width - p->width - 48) / 3;
        p->y = 24 + (i / 4) * (height - p->height - 88) / 2;
        p->surface = wl_compositor_create_surface(s.compositor);
        struct wl_region *empty = wl_compositor_create_region(s.compositor);
        wl_surface_set_input_region(p->surface, empty);
        wl_region_destroy(empty);
        p->role = zwlr_layer_shell_v1_get_layer_surface(s.shell, p->surface, NULL,
            ZWLR_LAYER_SHELL_V1_LAYER_BOTTOM, "clint-resize-static");
        zwlr_layer_surface_v1_add_listener(p->role, &layers, p);
        zwlr_layer_surface_v1_set_size(p->role, p->width, p->height);
        zwlr_layer_surface_v1_set_anchor(p->role, ZWLR_LAYER_SURFACE_V1_ANCHOR_TOP | ZWLR_LAYER_SURFACE_V1_ANCHOR_LEFT);
        zwlr_layer_surface_v1_set_margin(p->role, p->y, 0, 0, p->x);
        zwlr_layer_surface_v1_set_exclusive_zone(p->role, -1);
        zwlr_layer_surface_v1_set_keyboard_interactivity(p->role, ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_NONE);
        wl_surface_commit(p->surface);
    }
    while (wl_display_dispatch(s.display) >= 0) {}
    wl_display_disconnect(s.display);
    return 1;
}
