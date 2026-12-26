/* A real multi-client ext-data-control peer, without input focus or serials. */
#include "ext-data-control-client.h"
#include <assert.h>
#include <poll.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <wayland-client.h>

#define MIME "text/plain;charset=utf-8"
struct source {
    struct ext_data_control_source_v1 *resource;
    const char *text;
    unsigned sends, cancellations;
};
struct peer {
    struct wl_display *display;
    struct wl_registry *registry;
    struct wl_seat *seat;
    struct ext_data_control_manager_v1 *manager;
    struct ext_data_control_device_v1 *device;
    struct ext_data_control_offer_v1 *selection, *primary;
    unsigned selections, primaries, mimes;
};
static void offer_mime(void *data, struct ext_data_control_offer_v1 *offer, const char *mime) {
    (void)offer;
    struct peer *p = data;
    if (!strcmp(mime, MIME)) p->mimes++;
}
static const struct ext_data_control_offer_v1_listener offer_events = { .offer = offer_mime };
static void new_offer(void *data, struct ext_data_control_device_v1 *device, struct ext_data_control_offer_v1 *offer) {
    (void)device;
    assert(ext_data_control_offer_v1_add_listener(offer, &offer_events, data) == 0);
}
static void selection(void *data, struct ext_data_control_device_v1 *device, struct ext_data_control_offer_v1 *offer) {
    (void)device;
    struct peer *p = data;
    p->selection = offer;
    p->selections++;
}
static void primary(void *data, struct ext_data_control_device_v1 *device, struct ext_data_control_offer_v1 *offer) {
    (void)device;
    struct peer *p = data;
    p->primary = offer;
    p->primaries++;
}
static void finished(void *data, struct ext_data_control_device_v1 *device) {
    (void)data; (void)device;
    assert(!"unexpected data-control device finished");
}
static const struct ext_data_control_device_v1_listener device_events = {
    .data_offer = new_offer, .selection = selection, .finished = finished, .primary_selection = primary,
};
static void global(void *data, struct wl_registry *registry, uint32_t name, const char *interface, uint32_t version) {
    (void)version;
    struct peer *p = data;
    if (!strcmp(interface, ext_data_control_manager_v1_interface.name))
        p->manager = wl_registry_bind(registry, name, &ext_data_control_manager_v1_interface, 1);
    if (!strcmp(interface, wl_seat_interface.name))
        p->seat = wl_registry_bind(registry, name, &wl_seat_interface, 1);
}
static void global_remove(void *data, struct wl_registry *registry, uint32_t name) {
    (void)data; (void)registry; (void)name;
}
static const struct wl_registry_listener registry_events = { .global = global, .global_remove = global_remove };
static void sync_peer(struct peer *p) {
    assert(wl_display_roundtrip(p->display) >= 0);
}
static void open_peer(struct peer *p, const char *path, bool allowed) {
    p->display = wl_display_connect(path);
    assert(p->display);
    p->registry = wl_display_get_registry(p->display);
    assert(wl_registry_add_listener(p->registry, &registry_events, p) == 0);
    sync_peer(p);
    assert(p->seat);
    assert((p->manager != NULL) == allowed);
    if (!allowed) return;
    p->device = ext_data_control_manager_v1_get_data_device(p->manager, p->seat);
    assert(ext_data_control_device_v1_add_listener(p->device, &device_events, p) == 0);
    sync_peer(p);
    assert(p->selections == 1 && p->primaries == 1);
}
static void close_peer(struct peer *p) {
    if (p->device) ext_data_control_device_v1_destroy(p->device);
    if (p->manager) ext_data_control_manager_v1_destroy(p->manager);
    wl_seat_destroy(p->seat);
    wl_registry_destroy(p->registry);
    wl_display_disconnect(p->display);
}
static void send_data(void *data, struct ext_data_control_source_v1 *resource, const char *mime, int32_t fd) {
    (void)resource;
    struct source *s = data;
    assert(!strcmp(mime, MIME));
    size_t length = strlen(s->text);
    assert(write(fd, s->text, length) == (ssize_t)length);
    assert(close(fd) == 0);
    s->sends++;
}
static void cancelled(void *data, struct ext_data_control_source_v1 *resource) {
    (void)resource;
    struct source *s = data;
    s->cancellations++;
}
static const struct ext_data_control_source_v1_listener source_events = { .send = send_data, .cancelled = cancelled };
static void create_source(struct peer *p, struct source *s, const char *text, bool is_primary) {
    s->text = text;
    s->resource = ext_data_control_manager_v1_create_data_source(p->manager);
    assert(ext_data_control_source_v1_add_listener(s->resource, &source_events, s) == 0);
    ext_data_control_source_v1_offer(s->resource, MIME);
    if (is_primary) ext_data_control_device_v1_set_primary_selection(p->device, s->resource);
    else ext_data_control_device_v1_set_selection(p->device, s->resource);
    sync_peer(p);
}
static void receive(struct peer *producer, struct peer *consumer,
                    struct ext_data_control_offer_v1 *offer, const char *mime, const char *expected) {
    assert(offer);
    int fds[2];
    assert(pipe(fds) == 0);
    ext_data_control_offer_v1_receive(offer, mime, fds[1]);
    assert(close(fds[1]) == 0);
    sync_peer(consumer);
    sync_peer(producer);
    struct pollfd p = { .fd = fds[0], .events = POLLIN };
    assert(poll(&p, 1, 1500) == 1);
    char bytes[128] = {0};
    ssize_t n = read(fds[0], bytes, sizeof bytes);
    assert(n == (ssize_t)strlen(expected));
    assert(!memcmp(bytes, expected, (size_t)n));
    assert(read(fds[0], bytes, sizeof bytes) == 0);
    assert(close(fds[0]) == 0);
}
int main(int argc, char **argv) {
    assert(argc == 2 || argc == 4);
    bool locking = !strcmp(argv[1], "lock");
    assert(locking || !strcmp(argv[1], "basic"));
    struct peer a = {0}, b = {0}, denied = {0}, allowed = {0};
    open_peer(&a, NULL, true);
    open_peer(&b, NULL, true);
    struct source clip = {0}, prim = {0}, replacement = {0};
    create_source(&a, &clip, "clipboard data", false);
    create_source(&a, &prim, "primary data", true);
    sync_peer(&b);
    struct ext_data_control_offer_v1 *old = b.selection, *old_primary = b.primary;
    assert(old && old_primary && b.mimes >= 2);
    receive(&a, &b, old, MIME, clip.text);
    receive(&a, &b, old_primary, MIME, prim.text);
    receive(&a, &b, old, "text/x-missing", "");
    assert(clip.sends == 1 && prim.sends == 1);
    if (locking) {
        puts("control-ready"); fflush(stdout);
        char command[64];
        assert(fgets(command, sizeof command, stdin) && !strcmp(command, "locked\n"));
        sync_peer(&a); sync_peer(&b);
        assert(!b.selection && !b.primary);
        receive(&a, &b, old, MIME, "");
        receive(&a, &b, old_primary, MIME, "");
        create_source(&b, &replacement, "denied", false);
        sync_peer(&a);
        assert(replacement.cancellations == 1 && clip.cancellations == 0);
        ext_data_control_device_v1_set_primary_selection(b.device, NULL);
        sync_peer(&b);
        puts("control-locked"); fflush(stdout);
        assert(fgets(command, sizeof command, stdin) && !strcmp(command, "unlocked\n"));
        sync_peer(&a); sync_peer(&b);
        assert(b.selection && b.primary);
        receive(&a, &b, old, MIME, "");
        receive(&a, &b, b.selection, MIME, clip.text);
        receive(&a, &b, b.primary, MIME, prim.text);
        puts("control-unlocked"); fflush(stdout);
    } else {
        assert(argc == 4);
        open_peer(&denied, argv[2], false);
        open_peer(&allowed, argv[3], true);
        receive(&a, &allowed, allowed.selection, MIME, clip.text);
        receive(&a, &allowed, allowed.primary, MIME, prim.text);
        create_source(&b, &replacement, "replacement", false);
        sync_peer(&a);
        assert(clip.cancellations == 1 && prim.cancellations == 0);
        receive(&a, &b, old, MIME, "");
        receive(&b, &a, a.selection, MIME, replacement.text);
        receive(&a, &b, b.primary, MIME, prim.text);
        ext_data_control_device_v1_set_selection(a.device, NULL);
        sync_peer(&a); sync_peer(&b);
        assert(!b.selection && replacement.cancellations == 1 && b.primary);
        ext_data_control_source_v1_destroy(prim.resource);
        prim.resource = NULL;
        sync_peer(&a); sync_peer(&b);
        assert(!b.primary);
        close_peer(&allowed); close_peer(&denied);
    }
    if (prim.resource) ext_data_control_source_v1_destroy(prim.resource);
    ext_data_control_source_v1_destroy(clip.resource);
    ext_data_control_source_v1_destroy(replacement.resource);
    ext_data_control_offer_v1_destroy(old);
    ext_data_control_offer_v1_destroy(old_primary);
    sync_peer(&b); sync_peer(&a);
    close_peer(&b); close_peer(&a);
    puts("data-control-PASS: independent selection, stale offers, access and descriptor lifetime");
    return 0;
}
