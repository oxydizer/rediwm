// A window with linux-dmabuf buffers for cover_flow.py. Its memory is a memfd:
// the protocol, the import and the sampling are real, a kernel DMA-BUF is not.
// Commands on stdin: "color RRGGBB", "drop" (destroys the wl_buffer on show).
#define _GNU_SOURCE
#include <assert.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include "xdg-shell-client-protocol.h"
#include "linux-dmabuf-v1-client-protocol.h"

enum { W = 400, H = 260 };
static struct wl_compositor *compositor;
static struct xdg_wm_base *wm;
static struct zwp_linux_dmabuf_v1 *dma;
static struct wl_surface *surface;
static struct wl_buffer *shown;
static unsigned color, format = 0x34325241; /* AR24 */
static int upside_down, serial, configured, linear;

static void released(void *data, struct wl_buffer *buffer) {
    (void)buffer;
    printf("release %d\n", (int)(intptr_t)data);
}
static const struct wl_buffer_listener buffer_events = {released};

static void show(void) {
    int fd = memfd_create("card", MFD_CLOEXEC);
    assert(fd >= 0 && !ftruncate(fd, W * H * 4));
    uint32_t *pixels = mmap(NULL, W * H * 4, PROT_WRITE, MAP_SHARED, fd, 0);
    assert(pixels != MAP_FAILED);
    // A white band marks the top of the window, whatever the buffer's order.
    for (int y = 0; y < H; y++)
        for (int x = 0; x < W; x++)
            pixels[y * W + x] = (upside_down ? H - 1 - y : y) < H / 5 ? 0xffffffff : color;
    munmap(pixels, W * H * 4);
    struct zwp_linux_buffer_params_v1 *params = zwp_linux_dmabuf_v1_create_params(dma);
    zwp_linux_buffer_params_v1_add(params, fd, 0, 0, W * 4, 0, 0);
    shown = zwp_linux_buffer_params_v1_create_immed(params, W, H, format,
        upside_down ? ZWP_LINUX_BUFFER_PARAMS_V1_FLAGS_Y_INVERT : 0);
    zwp_linux_buffer_params_v1_destroy(params);
    close(fd);
    wl_buffer_add_listener(shown, &buffer_events, (void *)(intptr_t)++serial);
    wl_surface_attach(surface, shown, 0, 0);
    wl_surface_damage_buffer(surface, 0, 0, W, H);
    wl_surface_commit(surface);
    printf("shown %d\n", serial);
}

static void old_format(void *d, struct zwp_linux_dmabuf_v1 *m, uint32_t f) { (void)d; (void)m; (void)f; }
static void modifier(void *d, struct zwp_linux_dmabuf_v1 *m, uint32_t f, uint32_t high, uint32_t low) {
    (void)d; (void)m;
    if (f == format && !high && !low) linear = 1;
}
static const struct zwp_linux_dmabuf_v1_listener dma_events = {old_format, modifier};

static void ping(void *d, struct xdg_wm_base *b, uint32_t s) { (void)d; xdg_wm_base_pong(b, s); }
static const struct xdg_wm_base_listener wm_events = {ping};
static void configure(void *d, struct xdg_surface *s, uint32_t n) {
    (void)d;
    xdg_surface_ack_configure(s, n);
    if (!configured++) show();
    else wl_surface_commit(surface);
}
static const struct xdg_surface_listener xdg_events = {configure};
static void size(void *d, struct xdg_toplevel *t, int32_t w, int32_t h, struct wl_array *a) { (void)d; (void)t; (void)w; (void)h; (void)a; }
static void closed(void *d, struct xdg_toplevel *t) { (void)d; (void)t; exit(0); }
static const struct xdg_toplevel_listener top_events = {.configure = size, .close = closed};

static void global(void *d, struct wl_registry *r, uint32_t name, const char *i, uint32_t version) {
    (void)d; (void)version;
    if (!strcmp(i, "wl_compositor")) compositor = wl_registry_bind(r, name, &wl_compositor_interface, 4);
    if (!strcmp(i, "xdg_wm_base")) wm = wl_registry_bind(r, name, &xdg_wm_base_interface, 1);
    if (!strcmp(i, "zwp_linux_dmabuf_v1")) dma = wl_registry_bind(r, name, &zwp_linux_dmabuf_v1_interface, 3);
}
static void gone(void *d, struct wl_registry *r, uint32_t name) { (void)d; (void)r; (void)name; }
static const struct wl_registry_listener globals = {global, gone};

int main(int argc, char **argv) {
    // name, AARRGGBB, "inverted" or "opaque"
    assert(argc >= 3);
    setvbuf(stdout, NULL, _IOLBF, 0);
    color = (unsigned)strtoul(argv[2], NULL, 16);
    upside_down = argc > 3 && !strcmp(argv[3], "inverted");
    if (argc > 3 && !strcmp(argv[3], "opaque")) format = 0x34325258; /* XR24 */
    struct wl_display *display = wl_display_connect(NULL);
    assert(display);
    struct wl_registry *registry = wl_display_get_registry(display);
    wl_registry_add_listener(registry, &globals, NULL);
    wl_display_roundtrip(display);
    if (!dma) return puts("no dmabuf"), 3;
    zwp_linux_dmabuf_v1_add_listener(dma, &dma_events, NULL);
    wl_display_roundtrip(display);
    assert(linear);
    xdg_wm_base_add_listener(wm, &wm_events, NULL);
    surface = wl_compositor_create_surface(compositor);
    struct xdg_surface *xdg = xdg_wm_base_get_xdg_surface(wm, surface);
    xdg_surface_add_listener(xdg, &xdg_events, NULL);
    struct xdg_toplevel *top = xdg_surface_get_toplevel(xdg);
    xdg_toplevel_add_listener(top, &top_events, NULL);
    xdg_toplevel_set_app_id(top, argv[1]);
    xdg_toplevel_set_title(top, argv[1]);
    wl_surface_commit(surface);
    struct pollfd fds[2] = {{wl_display_get_fd(display), POLLIN, 0}, {0, POLLIN, 0}};
    char line[64];
    for (;;) {
        wl_display_flush(display);
        if (poll(fds, 2, -1) < 0) return 1;
        if (fds[0].revents && wl_display_dispatch(display) < 0) return 1;
        if (!fds[1].revents) continue;
        ssize_t n = read(0, line, sizeof line - 1);
        if (n <= 0) return 0;
        line[n] = 0;
        if (!strncmp(line, "color ", 6)) color = 0xff000000u | (unsigned)strtoul(line + 6, NULL, 16), show();
        if (!strncmp(line, "drop", 4)) wl_buffer_destroy(shown), shown = NULL, puts("dropped");
    }
}
