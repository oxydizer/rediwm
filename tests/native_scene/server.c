// Private, scripted protocol fixture. Only the requests in client.c are supported.
#include <assert.h>
#include <stdio.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>
#include "xdg-server.h"
#include "surface_layout.h"

void run_client(int fd);

struct fixture {
  struct wl_display *display;
  struct wl_resource *surface, *role, *top, *pending, *frame;
  struct wl_listener disconnect;
  uint32_t serial;
  enum { INITIAL, CONFIGURED, ACKED, MAPPED, UNMAPPED } phase;
  bool attached, damaged;
};

// The client keeps its attachment alive through commit. No buffer is retained
// after copying. A null attachment repaints just the background.
static void paint(struct wl_shm_buffer *buffer) {
  int width = buffer ? wl_shm_buffer_get_width(buffer) : 0;
  int height = buffer ? wl_shm_buffer_get_height(buffer) : 0;
  struct surface_layout layout = {0, 0, width, height, width, height};
  pixman_region32_t opaque;
  pixman_region32_init_rect(&opaque, 0, 0, width, height);
  bool visible = surface_layout_apply(&layout, (struct surface_crop){1, 1, 2, 3}, &opaque);
  assert(visible == (buffer != NULL));

  const uint32_t background = 0xff112233;
  uint32_t output[4][4];
  for (int y = 0; y < 4; y++)
    for (int x = 0; x < 4; x++) output[y][x] = background;
  if (visible) {
    assert(wl_shm_buffer_get_format(buffer) == WL_SHM_FORMAT_XRGB8888);
    assert(width == 4 && height == 3);
    assert(layout.width == 2 && layout.height == 2);
    pixman_box32_t bounds = {0, 0, 2, 2};
    assert(pixman_region32_contains_rectangle(&opaque, &bounds) == PIXMAN_REGION_IN);
    assert(!pixman_region32_contains_point(&opaque, 2, 0, NULL));
    wl_shm_buffer_begin_access(buffer);
    pixman_image_t *source = pixman_image_create_bits(PIXMAN_x8r8g8b8, width, height,
        wl_shm_buffer_get_data(buffer), wl_shm_buffer_get_stride(buffer));
    pixman_image_t *target = pixman_image_create_bits(PIXMAN_a8r8g8b8, 4, 4, output[0], sizeof output[0]);
    assert(source && target);
    pixman_image_composite32(PIXMAN_OP_SRC, source, NULL, target, layout.x, layout.y,
                             0, 0, 1, 1, layout.dest_width, layout.dest_height);
    pixman_image_unref(target);
    pixman_image_unref(source);
    wl_shm_buffer_end_access(buffer);
  }
  pixman_region32_fini(&opaque);
  for (int y = 0; y < 4; y++) {
    for (int x = 0; x < 4; x++) {
      bool inside = buffer && x >= 1 && x <= 2 && y >= 1 && y <= 2;
      assert(output[y][x] == (inside ? (0xff000000u | (y << 8) | x) : background));
    }
  }
}

static void destroy(struct wl_client *client, struct wl_resource *resource) {
  (void)client;
  struct fixture *test = wl_resource_get_user_data(resource);
  assert(test->phase == UNMAPPED);
  if (resource == test->surface) test->surface = NULL;
  if (resource == test->role) test->role = NULL;
  if (resource == test->top) test->top = NULL;
  wl_resource_destroy(resource);
}

static void attach(struct wl_client *client, struct wl_resource *surface,
                   struct wl_resource *buffer, int32_t x, int32_t y) {
  (void)client;
  struct fixture *test = wl_resource_get_user_data(surface);
  assert(!x && !y && !test->attached);
  test->attached = true;
  test->pending = buffer;
}

static void damage(struct wl_client *client, struct wl_resource *surface,
                   int32_t x, int32_t y, int32_t width, int32_t height) {
  (void)client;
  struct fixture *test = wl_resource_get_user_data(surface);
  assert(!x && !y && width == 4 && height == 3);
  test->damaged = true;
}

static void frame(struct wl_client *client, struct wl_resource *surface, uint32_t id) {
  struct fixture *test = wl_resource_get_user_data(surface);
  assert(!test->frame);
  test->frame = wl_resource_create(client, &wl_callback_interface, 1, id);
  assert(test->frame);
}

static void commit(struct wl_client *client, struct wl_resource *surface) {
  (void)client;
  struct fixture *test = wl_resource_get_user_data(surface);
  if (test->phase == INITIAL) {
    assert(test->top && !test->attached);
    struct wl_array states;
    wl_array_init(&states);
    xdg_toplevel_send_configure(test->top, 4, 3, &states);
    test->serial = wl_display_next_serial(test->display);
    xdg_surface_send_configure(test->role, test->serial);
    test->phase = CONFIGURED;
    return;
  }
  assert(test->attached);
  test->attached = false;
  if (!test->pending) {
    assert(test->phase == MAPPED);
    paint(NULL);
    test->phase = UNMAPPED;
    return;
  }
  assert(test->phase == ACKED && test->damaged && test->frame);
  struct wl_shm_buffer *buffer = wl_shm_buffer_get(test->pending);
  assert(buffer);
  paint(buffer);
  test->phase = MAPPED;
  wl_buffer_send_release(test->pending);
  test->pending = NULL;
  wl_callback_send_done(test->frame, 42);
  wl_resource_destroy(test->frame);
  test->frame = NULL;
}

static struct wl_resource *create(struct wl_client *client, uint32_t id,
                                  const struct wl_interface *interface,
                                  const void *requests, void *data) {
  struct wl_resource *resource = wl_resource_create(client, interface, 1, id);
  assert(resource);
  wl_resource_set_implementation(resource, requests, data, NULL);
  return resource;
}

static void create_surface(struct wl_client *client, struct wl_resource *resource, uint32_t id) {
  static const struct wl_surface_interface requests = {
      .destroy = destroy, .attach = attach, .damage = damage, .frame = frame, .commit = commit};
  struct fixture *test = wl_resource_get_user_data(resource);
  test->surface = create(client, id, &wl_surface_interface, &requests, test);
}

static void get_toplevel(struct wl_client *client, struct wl_resource *resource, uint32_t id) {
  static const struct xdg_toplevel_interface requests = {.destroy = destroy};
  struct fixture *test = wl_resource_get_user_data(resource);
  test->top = create(client, id, &xdg_toplevel_interface, &requests, test);
}

static void ack(struct wl_client *client, struct wl_resource *resource, uint32_t serial) {
  (void)client;
  struct fixture *test = wl_resource_get_user_data(resource);
  assert(test->phase == CONFIGURED && serial == test->serial);
  test->phase = ACKED;
}

static void get_role(struct wl_client *client, struct wl_resource *resource,
                     uint32_t id, struct wl_resource *surface) {
  static const struct xdg_surface_interface requests = {
      .destroy = destroy, .get_toplevel = get_toplevel, .ack_configure = ack};
  struct fixture *test = wl_resource_get_user_data(resource);
  assert(surface == test->surface);
  test->role = create(client, id, &xdg_surface_interface, &requests, test);
}

static void bind_shell(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  (void)version;
  static const struct xdg_wm_base_interface requests = {.destroy = destroy, .get_xdg_surface = get_role};
  create(client, id, &xdg_wm_base_interface, &requests, data);
}

static void bind_compositor(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  (void)version;
  static const struct wl_compositor_interface requests = {.create_surface = create_surface};
  create(client, id, &wl_compositor_interface, &requests, data);
}

static void disconnected(struct wl_listener *listener, void *data) {
  (void)data;
  struct fixture *test = wl_container_of(listener, test, disconnect);
  wl_display_terminate(test->display);
}

int main(void) {
  int sockets[2];
  assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) == 0);
  pid_t child = fork();
  assert(child >= 0);
  alarm(10);
  if (!child) {
    close(sockets[0]);
    run_client(sockets[1]);
    return 0;
  }
  close(sockets[1]);
  struct fixture test = {.display = wl_display_create(), .disconnect.notify = disconnected};
  assert(test.display && wl_display_init_shm(test.display) == 0);
  assert(wl_global_create(test.display, &wl_compositor_interface, 1, &test, bind_compositor));
  assert(wl_global_create(test.display, &xdg_wm_base_interface, 1, &test, bind_shell));
  struct wl_client *client = wl_client_create(test.display, sockets[0]);
  assert(client);
  wl_client_add_destroy_listener(client, &test.disconnect);
  wl_display_run(test.display);
  int status;
  assert(waitpid(child, &status, 0) == child && WIFEXITED(status) && !WEXITSTATUS(status));
  assert(test.phase == UNMAPPED && !test.surface && !test.role && !test.top);
  wl_display_destroy(test.display);
  puts("native scene passed: configure, crop, pixels, release, frame, unmap, teardown");
}
