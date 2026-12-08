/* A test-only Wayland carrier for the proposed association exchange.
 * It has no installed protocol or production registration.
 */
#include <stdint.h>
#include <stdlib.h>
#include <wayland-client-protocol.h>
#include <wayland-server-core.h>

enum { CHALLENGE_BYTES = 16 };

static const struct wl_interface *present_types[] = {
    NULL, &wl_surface_interface, &wl_data_device_interface,
};
static const struct wl_message requests[] = { { "present", "uoo", present_types } };
static const struct wl_message events[] = { { "challenge", "a", NULL } };
static const struct wl_interface association_interface = {
    "rediwm_test_association_v1", 1, 1, requests, 1, events,
};

typedef void (*present_fn)(void *, struct wl_resource *, uint32_t, struct wl_resource *, struct wl_resource *);

struct association {
    struct wl_global *global;
    struct wl_client *provisioned;
    struct wl_resource *resource;
    void *data;
    present_fn on_present;
};

static void present(struct wl_client *client, struct wl_resource *resource,
    uint32_t receiver, struct wl_resource *surface, struct wl_resource *device) {
    struct association *fixture = wl_resource_get_user_data(resource);
    if (client == fixture->provisioned)
        fixture->on_present(fixture->data, resource, receiver, surface, device);
}

static const struct {
    void (*present)(struct wl_client *, struct wl_resource *, uint32_t, struct wl_resource *, struct wl_resource *);
} implementation = { present };

static void resource_destroyed(struct wl_resource *resource) {
    struct association *fixture = wl_resource_get_user_data(resource);
    fixture->resource = NULL;
}

static void bind_client(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
    struct association *fixture = data;
    if (client != fixture->provisioned || fixture->resource != NULL) {
        wl_client_post_implementation_error(client, "test association endpoint unavailable");
        return;
    }
    fixture->resource = wl_resource_create(client, &association_interface, version, id);
    if (fixture->resource == NULL) {
        wl_client_post_no_memory(client);
        return;
    }
    wl_resource_set_implementation(fixture->resource, &implementation, fixture, resource_destroyed);
}

struct association *rediwm_association_create(struct wl_display *display, struct wl_client *provisioned,
    void *data, present_fn on_present) {
    struct association *fixture = calloc(1, sizeof *fixture);
    if (fixture == NULL)
        return NULL;
    fixture->provisioned = provisioned;
    fixture->data = data;
    fixture->on_present = on_present;
    fixture->global = wl_global_create(display, &association_interface, 1, fixture, bind_client);
    if (fixture->global == NULL) {
        free(fixture);
        return NULL;
    }
    return fixture;
}

void rediwm_association_destroy(struct association *fixture) {
    wl_global_destroy(fixture->global);
    if (fixture->resource != NULL)
        wl_resource_destroy(fixture->resource);
    free(fixture);
}

int rediwm_association_global(const struct wl_global *global) {
    return wl_global_get_interface(global) == &association_interface;
}

void rediwm_association_send(struct wl_resource *resource, const uint8_t *challenge) {
    struct wl_array array = { CHALLENGE_BYTES, CHALLENGE_BYTES, (void *)challenge };
    wl_resource_post_event(resource, 0, &array);
}

struct wl_proxy *rediwm_association_bind(struct wl_registry *registry, uint32_t name,
    void (**listener)(void), void *data) {
    struct wl_proxy *proxy = wl_registry_bind(registry, name, &association_interface, 1);
    if (proxy != NULL && wl_proxy_add_listener(proxy, listener, data) != 0) {
        wl_proxy_destroy(proxy);
        return NULL;
    }
    return proxy;
}

void rediwm_association_present(struct wl_proxy *proxy, uint32_t receiver,
    struct wl_surface *surface, struct wl_data_device *device) {
    wl_proxy_marshal_flags(proxy, 0, NULL, 1, 0, receiver, surface, device);
}

void rediwm_association_proxy_destroy(struct wl_proxy *proxy) {
    wl_proxy_destroy(proxy);
}
