// Test-only external Wayland drop target. No filesystem transfer operations.
#include "xdg-shell-client-protocol.h"
#include "viewporter-client-protocol.h"
#include "single-pixel-buffer-client-protocol.h"
#include <wayland-client.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <stdbool.h>

static struct wl_display *display;
static struct wl_compositor *compositor;
static struct wl_seat *seat;
static struct wl_data_device_manager *manager;
static struct xdg_wm_base *wm;
static struct wp_viewporter *viewporter;
static struct wp_single_pixel_buffer_manager_v1 *pixels;
static struct wl_surface *surface;
static struct wp_viewport *viewport;
static struct wl_buffer *buffer;
static struct wl_data_offer *active;
static const char *mode;
static bool uri;
static unsigned action;
static struct wl_data_device *device;
static struct wl_data_source *producer;
static const char *payload;
static unsigned producer_action;
static void producer_target(void *d, struct wl_data_source *s, const char *mime_type) {
    (void)d; (void)s; printf("target %s\n", mime_type ? mime_type : "none");
}
static void producer_send(void *d, struct wl_data_source *s, const char *mime_type, int32_t fd) {
    (void)d; (void)s;
    if (!strcmp(mime_type, "text/uri-list")) {
        size_t len = strlen(payload);
        if (write(fd, payload, len) != (ssize_t)len) { close(fd); exit(3); }
        puts("sent-uri");
    }
    close(fd);
}
static void producer_cancel(void *d, struct wl_data_source *s) {
    (void)d; puts("source-cancelled"); wl_data_source_destroy(s); producer = NULL;
}
static void producer_drop(void *d, struct wl_data_source *s) {
    (void)d; (void)s; printf("source-drop %u\n", producer_action);
}
static void producer_finish(void *d, struct wl_data_source *s) {
    (void)d; puts("source-finished"); wl_data_source_destroy(s); producer = NULL;
}
static void producer_selected(void *d, struct wl_data_source *s, uint32_t a) {
    (void)d; (void)s; producer_action = a; printf("source-action %u\n", a);
}
static const struct wl_data_source_listener producer_listener = {
    producer_target, producer_send, producer_cancel, producer_drop, producer_finish, producer_selected
};
static void pointer_enter(void *d, struct wl_pointer *p, uint32_t serial, struct wl_surface *s, wl_fixed_t x, wl_fixed_t y) {
    (void)d; (void)p; (void)serial; (void)s; (void)x; (void)y;
}
static void pointer_leave(void *d, struct wl_pointer *p, uint32_t serial, struct wl_surface *s) {
    (void)d; (void)p; (void)serial; (void)s;
}
static void pointer_motion(void *d, struct wl_pointer *p, uint32_t t, wl_fixed_t x, wl_fixed_t y) {
    (void)d; (void)p; (void)t; (void)x; (void)y;
}
static void pointer_button(void *d, struct wl_pointer *p, uint32_t serial, uint32_t t, uint32_t button, uint32_t state) {
    (void)d; (void)p; (void)t;
    if (!payload || producer || button != 272 || state != WL_POINTER_BUTTON_STATE_PRESSED) return;
    producer_action = 0;
    producer = wl_data_device_manager_create_data_source(manager);
    wl_data_source_add_listener(producer, &producer_listener, NULL);
    wl_data_source_offer(producer, "text/uri-list");
    wl_data_source_set_actions(producer, !strcmp(mode, "source-copy") ? 1 : 2);
    wl_data_device_start_drag(device, producer, surface, NULL, serial);
    puts("source-start");
}
static void pointer_axis(void *d, struct wl_pointer *p, uint32_t t, uint32_t axis, wl_fixed_t value) {
    (void)d; (void)p; (void)t; (void)axis; (void)value;
}
static const struct wl_pointer_listener pointer_listener = {
    .enter=pointer_enter, .leave=pointer_leave, .motion=pointer_motion,
    .button=pointer_button, .axis=pointer_axis
};

static void mime(void *d, struct wl_data_offer *o, const char *type) {
    (void)d; (void)o;
    if (!strcmp(type, "text/uri-list")) uri = true;
    printf("mime %s\n", type);
}
static void source_actions(void *d, struct wl_data_offer *o, uint32_t a) {
    (void)d; (void)o; printf("source-actions %u\n", a);
}
static void selected(void *d, struct wl_data_offer *o, uint32_t a) {
    (void)d; (void)o; action = a; printf("action %u\n", a);
}
static const struct wl_data_offer_listener offer_listener = {mime, source_actions, selected};
static void offer(void *d, struct wl_data_device *dev, struct wl_data_offer *o) {
    (void)d; (void)dev;
    uri = false; action = 0;
    wl_data_offer_add_listener(o, &offer_listener, NULL);
}
static void enter(void *d, struct wl_data_device *dev, uint32_t serial,
                  struct wl_surface *s, wl_fixed_t x, wl_fixed_t y, struct wl_data_offer *o) {
    (void)d; (void)dev; (void)s; (void)x; (void)y;
    active = o;
    if (!o) { puts("enter-no-offer"); return; }
    puts("enter");
    if (!strcmp(mode, "disconnect")) {
        puts("disconnect");
        wl_display_disconnect(display);
        exit(0);
    }
    if (!strcmp(mode, "copy-only") && uri) {
        wl_data_offer_accept(o, serial, "text/uri-list");
        wl_data_offer_set_actions(o, 1, 1);
        puts("accept-copy");
    } else if (!strcmp(mode, "move-only") && uri) {
        wl_data_offer_accept(o, serial, "text/uri-list");
        wl_data_offer_set_actions(o, 2, 2);
        puts("accept-move");
    } else if (!strcmp(mode, "ask-only") && uri) {
        wl_data_offer_accept(o, serial, "text/uri-list");
        wl_data_offer_set_actions(o, 4, 4);
        puts("accept-ask");
    } else {
        wl_data_offer_accept(o, serial, NULL);
        wl_data_offer_set_actions(o, 0, 0);
        puts("reject");
    }
}
static void leave(void *d, struct wl_data_device *dev) {
    (void)d; (void)dev; puts("leave");
    if (active) wl_data_offer_destroy(active);
    active = NULL;
}
static void motion(void *d, struct wl_data_device *dev, uint32_t t, wl_fixed_t x, wl_fixed_t y) {
    (void)d; (void)dev; (void)t; (void)x; (void)y;
}
static void drop(void *d, struct wl_data_device *dev) {
    (void)d; (void)dev; printf("drop %u\n", action);
    if (!active || !uri || !((!strcmp(mode, "copy-only") && action == 1) ||
                            (!strcmp(mode, "move-only") && action == 2))) exit(2);
    // Capture the offered URI bytes, not the referenced files. Never unlink.
    int fds[2];
    if (pipe(fds)) exit(3);
    wl_data_offer_receive(active, "text/uri-list", fds[1]);
    close(fds[1]);
    if (wl_display_flush(display) < 0) exit(3);
    char bytes[4096];
    ssize_t n;
    size_t total = 0;
    while ((n = read(fds[0], bytes, sizeof bytes)) > 0) {
        if (fwrite(bytes, 1, (size_t)n, stdout) != (size_t)n) exit(3);
        total += (size_t)n;
    }
    close(fds[0]);
    if (n < 0 || !total) exit(3);
    printf("\nreceived %zu\n", total);
    wl_data_offer_finish(active);
    wl_data_offer_destroy(active);
    active = NULL;
    puts("finish");
}
static void selection(void *d, struct wl_data_device *dev, struct wl_data_offer *o) {
    (void)d; (void)dev;
    if (o) wl_data_offer_destroy(o);
}
static const struct wl_data_device_listener device_listener = {offer, enter, leave, motion, drop, selection};
static void ping(void *d, struct xdg_wm_base *b, uint32_t serial) {
    (void)d; xdg_wm_base_pong(b, serial);
}
static const struct xdg_wm_base_listener wm_listener = {ping};
static void configure(void *d, struct xdg_surface *s, uint32_t serial) {
    (void)d; xdg_surface_ack_configure(s, serial);
    wp_viewport_set_destination(viewport, 320, 240);
    wl_surface_attach(surface, buffer, 0, 0);
    wl_surface_damage(surface, 0, 0, 320, 240);
    wl_surface_commit(surface);
}
static const struct xdg_surface_listener surface_listener = {configure};
static void top_configure(void *d, struct xdg_toplevel *t, int32_t w, int32_t h, struct wl_array *a) {
    (void)d; (void)t; (void)w; (void)h; (void)a;
}
static void top_close(void *d, struct xdg_toplevel *t) { (void)d; (void)t; exit(0); }
static const struct xdg_toplevel_listener top_listener = {.configure=top_configure, .close=top_close};
static void global(void *d, struct wl_registry *r, uint32_t id, const char *i, uint32_t v) {
    (void)d;
    if (!strcmp(i,"wl_compositor")) compositor=wl_registry_bind(r,id,&wl_compositor_interface,1);
    else if (!strcmp(i,"wl_seat")) seat=wl_registry_bind(r,id,&wl_seat_interface,1);
    else if (!strcmp(i,"wl_data_device_manager") && v>=3) manager=wl_registry_bind(r,id,&wl_data_device_manager_interface,3);
    else if (!strcmp(i,"xdg_wm_base")) wm=wl_registry_bind(r,id,&xdg_wm_base_interface,1);
    else if (!strcmp(i,"wp_viewporter")) viewporter=wl_registry_bind(r,id,&wp_viewporter_interface,1);
    else if (!strcmp(i,"wp_single_pixel_buffer_manager_v1")) pixels=wl_registry_bind(r,id,&wp_single_pixel_buffer_manager_v1_interface,1);
}
static void removed(void *d, struct wl_registry *r, uint32_t id) { (void)d; (void)r; (void)id; }
static const struct wl_registry_listener registry_listener = {global, removed};
int main(int argc, char **argv) {
    if (argc == 3 && (!strcmp(argv[1], "source-copy") || !strcmp(argv[1], "source-move"))) payload = argv[2];
    else if (argc != 2 || (strcmp(argv[1],"reject") && strcmp(argv[1],"copy-only") && strcmp(argv[1],"disconnect") && strcmp(argv[1],"move-only") && strcmp(argv[1],"ask-only"))) return 2;
    mode=argv[1];
    setvbuf(stdout,NULL,_IONBF,0);
    display=wl_display_connect(NULL);
    if (!display) return 2;
    struct wl_registry *r=wl_display_get_registry(display);
    wl_registry_add_listener(r,&registry_listener,NULL);
    if (wl_display_roundtrip(display)<0 || !compositor || !seat || !manager || !wm || !viewporter || !pixels) return 2;
    xdg_wm_base_add_listener(wm,&wm_listener,NULL);
    struct wl_data_device *dev=wl_data_device_manager_get_data_device(manager,seat);
    device = dev;
    wl_data_device_add_listener(dev,&device_listener,NULL);
    if (payload) {
        struct wl_pointer *pointer = wl_seat_get_pointer(seat);
        wl_pointer_add_listener(pointer, &pointer_listener, NULL);
    }
    surface=wl_compositor_create_surface(compositor);
    viewport=wp_viewporter_get_viewport(viewporter,surface);
    buffer=wp_single_pixel_buffer_manager_v1_create_u32_rgba_buffer(pixels,0x44444444,0x88888888,0xaaaaaaaa,0xffffffff);
    struct xdg_surface *xs=xdg_wm_base_get_xdg_surface(wm,surface);
    xdg_surface_add_listener(xs,&surface_listener,NULL);
    struct xdg_toplevel *top=xdg_surface_get_toplevel(xs);
    xdg_toplevel_add_listener(top,&top_listener,NULL);
    xdg_toplevel_set_app_id(top,"rediwm.dnd-target-fixture");
    xdg_toplevel_set_title(top,"DnD QA target");
    wl_surface_commit(surface);
    while (wl_display_dispatch(display)>=0) {}
    return 2;
}
