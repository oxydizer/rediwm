// Proxy outputs (virtual_output.c) against the installed wlroots: born enabled
// without buffers, mirrored commits and present events, refused buffers,
// configuration without allocation, frame requests, cursor plane hand-over,
// globals once the Head leaves the layout, and a Head that goes first.
#define _POSIX_C_SOURCE 200809L
#define WLR_USE_UNSTABLE
#include "virtual_output.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wayland-server-core.h>
#include <wlr/interfaces/wlr_buffer.h>
#include <wlr/interfaces/wlr_output.h>
#include <wlr/render/allocator.h>
#include <wlr/render/pixman.h>
#include <wlr/render/swapchain.h>
#include <wlr/render/wlr_renderer.h>
#include <wlr/types/wlr_buffer.h>
#include <wlr/types/wlr_output.h>
#include <wlr/types/wlr_output_layout.h>

#define ARGB8888 0x34325241 // DRM_FORMAT_ARGB8888

// A Head with a cursor plane that records what reaches it.
struct fake_head {
  struct wlr_output output;
  struct wlr_buffer *cursor;
  int set_cursor_calls, hotspot_x, hotspot_y;
  int x, y;
};

static struct fake_head *fake_from(struct wlr_output *output) {
  return wl_container_of(output, (struct fake_head *)NULL, output);
}

static bool head_commit(struct wlr_output *output, const struct wlr_output_state *state) {
  (void)output;
  (void)state;
  return true;
}

static bool head_set_cursor(struct wlr_output *output, struct wlr_buffer *buffer, int hx, int hy) {
  struct fake_head *head = fake_from(output);
  wlr_buffer_unlock(head->cursor);
  head->cursor = buffer ? wlr_buffer_lock(buffer) : NULL;
  head->hotspot_x = hx;
  head->hotspot_y = hy;
  head->set_cursor_calls++;
  return true;
}

static bool head_move_cursor(struct wlr_output *output, int x, int y) {
  struct fake_head *head = fake_from(output);
  head->x = x;
  head->y = y;
  return true;
}

static void head_destroy(struct wlr_output *output) {
  struct fake_head *head = fake_from(output);
  wlr_output_finish(output);
  wlr_buffer_unlock(head->cursor);
  free(head);
}

static const struct wlr_output_impl head_impl = {
    .commit = head_commit,
    .set_cursor = head_set_cursor,
    .move_cursor = head_move_cursor,
    .destroy = head_destroy,
};
static const struct wlr_output_impl planeless_head_impl = {
    .commit = head_commit,
    .destroy = head_destroy,
};

static struct fake_head *head_create(struct wlr_backend *backend, struct wl_event_loop *loop,
                                     const struct wlr_output_impl *impl, const char *name) {
  struct fake_head *head = calloc(1, sizeof(*head));
  assert(head);
  struct wlr_output_state state;
  wlr_output_state_init(&state);
  wlr_output_state_set_enabled(&state, true);
  wlr_output_state_set_custom_mode(&state, 1920, 1080, 60000);
  wlr_output_init(&head->output, backend, impl, loop, &state);
  wlr_output_state_finish(&state);
  wlr_output_set_name(&head->output, name);
  wlr_output_set_description(&head->output, "Panel");
  head->output.make = strdup("Make");
  head->output.phys_width = 600;
  head->output.phys_height = 340;
  return head;
}

// A plain memory buffer for cursor images and refused commits.
struct mem_buffer {
  struct wlr_buffer base;
  uint32_t data[32 * 32];
};

static void mem_destroy(struct wlr_buffer *buffer) { free(wl_container_of(buffer, (struct mem_buffer *)NULL, base)); }

static bool mem_begin(struct wlr_buffer *buffer, uint32_t flags, void **data, uint32_t *format, size_t *stride) {
  (void)flags;
  struct mem_buffer *mem = wl_container_of(buffer, (struct mem_buffer *)NULL, base);
  *data = mem->data;
  *format = ARGB8888;
  *stride = 32 * 4;
  return true;
}

static void mem_end(struct wlr_buffer *buffer) { (void)buffer; }

static const struct wlr_buffer_impl mem_impl = {
    .destroy = mem_destroy,
    .begin_data_ptr_access = mem_begin,
    .end_data_ptr_access = mem_end,
};

static struct wlr_buffer *mem_create(void) {
  struct mem_buffer *mem = calloc(1, sizeof(*mem));
  assert(mem);
  for (int i = 0; i < 32 * 32; i++) mem->data[i] = 0xff00ff00;
  wlr_buffer_init(&mem->base, &mem_impl, 32, 32);
  return &mem->base;
}

// A panel-sized frame: red on the left half, green on the right.
struct panel_buffer {
  struct wlr_buffer base;
  uint32_t *data;
};

static void panel_destroy(struct wlr_buffer *buffer) {
  struct panel_buffer *panel = wl_container_of(buffer, (struct panel_buffer *)NULL, base);
  free(panel->data);
  free(panel);
}

static bool panel_begin(struct wlr_buffer *buffer, uint32_t flags, void **data, uint32_t *format, size_t *stride) {
  (void)flags;
  struct panel_buffer *panel = wl_container_of(buffer, (struct panel_buffer *)NULL, base);
  *data = panel->data;
  *format = ARGB8888;
  *stride = (size_t)buffer->width * 4;
  return true;
}

static const struct wlr_buffer_impl panel_impl = {
    .destroy = panel_destroy,
    .begin_data_ptr_access = panel_begin,
    .end_data_ptr_access = mem_end,
};

static struct wlr_buffer *panel_create(int width, int height) {
  struct panel_buffer *panel = calloc(1, sizeof(*panel));
  assert(panel);
  panel->data = malloc((size_t)width * height * 4);
  assert(panel->data);
  for (int y = 0; y < height; y++)
    for (int x = 0; x < width; x++) panel->data[y * width + x] = x < width / 2 ? 0xffff0000 : 0xff00ff00;
  wlr_buffer_init(&panel->base, &panel_impl, width, height);
  return &panel->base;
}

// What a proxy committed: whether a buffer, its size and two of its pixels.
static struct {
  int commits, buffers, width, height;
  uint32_t first, last;
} seen[2];

static uint32_t pixel_at(struct wlr_buffer *buffer, int x, int y) {
  void *data;
  uint32_t format;
  size_t stride;
  assert(wlr_buffer_begin_data_ptr_access(buffer, WLR_BUFFER_DATA_PTR_ACCESS_READ, &data, &format, &stride));
  const uint32_t value = ((uint32_t *)((char *)data + (size_t)y * stride))[x] & 0x00ffffff;
  wlr_buffer_end_data_ptr_access(buffer);
  return value;
}

static void note_commit(int i, struct wlr_output_event_commit *event) {
  seen[i].commits++;
  if (!(event->state->committed & WLR_OUTPUT_STATE_BUFFER)) return;
  struct wlr_buffer *buffer = event->state->buffer;
  seen[i].buffers++;
  seen[i].width = buffer->width;
  seen[i].height = buffer->height;
  seen[i].first = pixel_at(buffer, 0, 0);
  seen[i].last = pixel_at(buffer, buffer->width - 1, buffer->height - 1);
}
static void on_commit_a(struct wl_listener *l, void *data) { (void)l; note_commit(0, data); }
static void on_commit_b(struct wl_listener *l, void *data) { (void)l; note_commit(1, data); }

static struct wlr_output_event_present last_present;
static int presents;
static void on_present(struct wl_listener *listener, void *data) {
  (void)listener;
  last_present = *(struct wlr_output_event_present *)data;
  presents++;
}

static int head_needs_frame;
static void on_head_needs_frame(struct wl_listener *listener, void *data) {
  (void)listener;
  (void)data;
  head_needs_frame++;
}

static struct wlr_output *proxy(struct wlr_backend *backend, struct fake_head *head, const char *name, int index,
                                int origin_x, struct wlr_allocator *allocator, struct wlr_renderer *renderer) {
  struct rediwm_virtual_output_desc desc = {
      .name = name,
      .index = index,
      .count = 2,
      .width = 960,
      .height = 1080,
      .scale = 1,
      .origin_x = origin_x,
  };
  return rediwm_virtual_output_create(backend, &head->output, &desc, allocator, renderer);
}

int main(void) {
  struct wl_display *display = wl_display_create();
  struct wl_event_loop *loop = wl_display_get_event_loop(display);
  struct wlr_backend *heads = rediwm_virtual_backend_create(loop);
  struct wlr_backend *backend = rediwm_virtual_backend_create(loop);
  assert(heads && backend && !backend->features.timeline && wlr_backend_get_drm_fd(backend) < 0);
  struct wlr_renderer *renderer = wlr_pixman_renderer_create();
  struct wlr_allocator *allocator = wlr_allocator_autocreate(backend, renderer);
  assert(renderer && allocator);

  struct fake_head *head = head_create(heads, loop, &head_impl, "DP-1");
  struct wlr_output *a = proxy(backend, head, "DP-1.1", 1, 0, allocator, renderer);
  struct wlr_output *b = proxy(backend, head, "DP-1.2", 2, 960, allocator, renderer);
  assert(a && b);

  // Born enabled, sized and described, with nothing allocated.
  assert(rediwm_virtual_output_is(a) && !rediwm_virtual_output_is(&head->output));
  assert(rediwm_virtual_output_head(a) == &head->output);
  assert(a->enabled && a->width == 960 && a->height == 1080 && a->refresh == 60000 && a->scale == 1);
  assert(!strcmp(a->name, "DP-1.1") && !strcmp(b->description, "Panel (2 of 2)") && !strcmp(a->make, "Make"));
  assert(a->phys_width == 300 && a->phys_height == 340);
  assert(a->renderer == renderer && a->swapchain == NULL && a->commit_seq == 0);

  // Every Head commit is mirrored by an empty proxy commit.
  struct wlr_output_state empty;
  wlr_output_state_init(&empty);
  assert(wlr_output_commit_state(&head->output, &empty));
  assert(a->commit_seq == 1 && b->commit_seq == 1 && a->swapchain == NULL);

  // A Head present event arrives on each proxy with the proxy's commit sequence.
  struct wl_listener present = {.notify = on_present};
  wl_signal_add(&a->events.present, &present);
  assert(wlr_output_commit_state(&head->output, &empty));
  struct wlr_output_event_present event = {
      .commit_seq = head->output.commit_seq,
      .presented = true,
      .when = {.tv_sec = 5, .tv_nsec = 6},
      .refresh = 16666666,
      .seq = 42,
      .flags = 3,
  };
  wlr_output_send_present(&head->output, &event);
  assert(presents == 1 && last_present.output == a && last_present.commit_seq == a->commit_seq);
  assert(last_present.when.tv_sec == 5 && last_present.when.tv_nsec == 6 && last_present.refresh == 16666666);
  assert(last_present.seq == 42 && last_present.flags == 3 && last_present.presented);
  // Once only, and nothing for commits the proxy never mirrored.
  event.commit_seq = head->output.commit_seq;
  wlr_output_send_present(&head->output, &event);
  event.commit_seq = 999;
  wlr_output_send_present(&head->output, &event);
  assert(presents == 1);
  wl_list_remove(&present.link);

  // Buffers can be tested but not committed, so nobody can show the Head's
  // frame (or anything else) through a proxy.
  struct wlr_buffer *buffer = mem_create();
  struct wlr_output_state with_buffer;
  wlr_output_state_init(&with_buffer);
  wlr_output_state_set_buffer(&with_buffer, buffer);
  assert(!wlr_output_commit_state(a, &with_buffer));
  wlr_output_state_finish(&with_buffer);

  // configure changes the mode without allocating anything.
  struct wlr_output_state mode;
  wlr_output_state_init(&mode);
  wlr_output_state_set_custom_mode(&mode, 1280, 720, 60000);
  assert(rediwm_virtual_output_configure(a, &mode));
  assert(a->width == 1280 && a->height == 720 && a->swapchain == NULL && a->renderer == renderer);
  wlr_output_state_set_custom_mode(&mode, 960, 1080, 60000);
  wlr_output_state_set_scale(&mode, 1.5f);
  assert(rediwm_virtual_output_configure(a, &mode) && a->width == 960 && a->scale == 1.5f && a->swapchain == NULL);
  // Through wlroots alone, a mode change attaches a modeset buffer, and the
  // commit is refused (nobody but the proxy commits a buffer on it).
  wlr_output_state_set_custom_mode(&mode, 1280, 720, 60000);
  assert(!wlr_output_commit_state(a, &mode) && a->width == 960);
  wlr_output_state_finish(&mode);
  wlr_output_state_init(&mode);
  wlr_output_state_set_scale(&mode, 1);
  assert(rediwm_virtual_output_configure(a, &mode));
  wlr_output_state_finish(&mode);

  // A frame request on a proxy asks the Head.
  struct wl_listener needs_frame = {.notify = on_head_needs_frame};
  wl_signal_add(&head->output.events.needs_frame, &needs_frame);
  assert(wlr_output_commit_state(&head->output, &empty));
  assert(!head->output.needs_frame);
  wlr_output_schedule_frame(a);
  assert(head_needs_frame == 1 && head->output.needs_frame);
  // The Head may skip a redundant commit (no mirrored commit follows): later
  // requests on the proxy must still reach it.
  head->output.needs_frame = false;
  wlr_output_schedule_frame(a);
  assert(head_needs_frame == 2 && head->output.needs_frame);
  wl_list_remove(&needs_frame.link);

  // Capture: the proxy something captures commits a copy of its own half of
  // each Head frame and nothing more; the other proxy gets no buffer.
  struct wl_listener commit_a = {.notify = on_commit_a}, commit_b = {.notify = on_commit_b};
  wl_signal_add(&a->events.commit, &commit_a);
  wl_signal_add(&b->events.commit, &commit_b);
  wlr_output_lock_attach_render(b, true);
  struct wlr_buffer *panel = panel_create(1920, 1080);
  struct wlr_output_state frame;
  wlr_output_state_init(&frame);
  wlr_output_state_set_buffer(&frame, panel);
  assert(wlr_output_commit_state(&head->output, &frame));
  assert(seen[0].commits == 1 && seen[0].buffers == 0);
  assert(seen[1].commits == 1 && seen[1].buffers == 1 && seen[1].width == 960 && seen[1].height == 1080);
  assert(seen[1].first == 0x00ff00 && seen[1].last == 0x00ff00);
  // Nobody captures: back to empty commits.
  wlr_output_lock_attach_render(b, false);
  assert(wlr_output_commit_state(&head->output, &frame));
  assert(seen[1].commits == 2 && seen[1].buffers == 1);
  // The left half, while captured, is red.
  wlr_output_lock_attach_render(a, true);
  assert(wlr_output_commit_state(&head->output, &frame));
  assert(seen[0].buffers == 1 && seen[0].first == 0xff0000 && seen[0].last == 0xff0000);
  wlr_output_lock_attach_render(a, false);
  wlr_output_state_finish(&frame);
  wlr_buffer_drop(panel);
  wl_list_remove(&commit_a.link);
  wl_list_remove(&commit_b.link);

  // The cursor plane follows the proxy that holds the hotspot.
  struct wlr_output_cursor *cursor_a = wlr_output_cursor_create(a);
  struct wlr_output_cursor *cursor_b = wlr_output_cursor_create(b);
  wlr_output_cursor_move(cursor_a, 100, 50);
  wlr_output_cursor_move(cursor_b, 100 - 960, 50);
  assert(wlr_output_cursor_set_buffer(cursor_a, buffer, 2, 3));
  assert(wlr_output_cursor_set_buffer(cursor_b, buffer, 2, 3));
  assert(a->hardware_cursor == cursor_a && b->hardware_cursor == cursor_b);
  assert(head->cursor && head->hotspot_x == 2 && head->hotspot_y == 3);
  assert(head->x == 100 && head->y == 50);
  struct wlr_buffer *image_a = head->cursor;
  // Into the right half: the left proxy's move still lands on the panel, then
  // the right proxy takes the plane with its own image at its offset.
  wlr_output_cursor_move(cursor_a, 1000, 60);
  assert(head->x == 1000 && head->y == 60 && head->cursor == image_a);
  wlr_output_cursor_move(cursor_b, 41, 60);
  assert(head->x == 1001 && head->y == 60 && head->cursor && head->cursor != image_a);
  // Just past the edge the image still shows on the left proxy, which no
  // longer moves the plane.
  wlr_output_cursor_move(cursor_b, 1, 60);
  wlr_output_cursor_move(cursor_a, 961, 60);
  assert(cursor_a->visible && head->x == 961);
  wlr_output_cursor_move(cursor_a, 1001, 60);
  wlr_output_cursor_move(cursor_b, 41, 60);
  assert(head->x == 1001);
  // And takes it back when the hotspot returns.
  wlr_output_cursor_move(cursor_b, -10, 60);
  wlr_output_cursor_move(cursor_a, 950, 60);
  assert(head->x == 950 && head->y == 60);
  wlr_output_cursor_move(cursor_a, 1001, 60);
  wlr_output_cursor_move(cursor_b, 41, 60);
  assert(head->x == 1001 && head->cursor);

  // Capturing the panel with its cursor draws the proxy's cursor in the
  // frame, even though the physical Head has no wlroots cursor of its own.
  wlr_output_lock_software_cursors(&head->output, true);
  rediwm_virtual_output_follow_cursor_lock(a);
  rediwm_virtual_output_follow_cursor_lock(b);
  assert(a->hardware_cursor == NULL && b->hardware_cursor == NULL && head->cursor == NULL);
  assert(cursor_b->visible);
  rediwm_virtual_output_follow_cursor_lock(b);
  assert(b->software_cursor_locks == 1);
  wlr_output_lock_software_cursors(&head->output, false);
  rediwm_virtual_output_follow_cursor_lock(a);
  rediwm_virtual_output_follow_cursor_lock(b);
  assert(a->software_cursor_locks == 0 && b->software_cursor_locks == 0);
  assert(wlr_output_cursor_set_buffer(cursor_a, buffer, 2, 3));
  assert(wlr_output_cursor_set_buffer(cursor_b, buffer, 2, 3));
  assert(head->cursor);

  // Destroying the owner hides the plane until another proxy claims it.
  wlr_output_destroy(b);
  assert(head->cursor == NULL);
  wlr_output_cursor_move(cursor_a, 10, 10);
  assert(head->cursor && head->x == 10);

  // Without a plane on the Head, the proxy falls back to a software cursor.
  struct fake_head *bare = head_create(heads, loop, &planeless_head_impl, "HDMI-A-1");
  struct wlr_output *c = proxy(backend, bare, "HDMI-A-1.1", 1, 0, allocator, renderer);
  struct wlr_output_cursor *cursor_c = wlr_output_cursor_create(c);
  wlr_output_cursor_move(cursor_c, 10, 10);
  assert(wlr_output_cursor_set_buffer(cursor_c, buffer, 0, 0));
  assert(c->hardware_cursor == NULL && cursor_c->visible);

  // Globals: the Head's goes when it leaves the layout and the proxies' arrive.
  // It can be created again (for the capture socket) and later layout changes
  // leave it alone.
  struct wlr_output_layout *layout = wlr_output_layout_create(display);
  wlr_output_layout_add_auto(layout, &head->output);
  assert(head->output.global);
  b = proxy(backend, head, "DP-1.2", 2, 960, allocator, renderer);
  wlr_output_layout_add(layout, a, 0, 0);
  wlr_output_layout_add(layout, b, 960, 0);
  wlr_output_layout_remove(layout, &head->output);
  assert(!head->output.global && a->global && b->global);
  wlr_output_create_global(&head->output, display);
  assert(head->output.global);
  wlr_output_layout_add(layout, b, 970, 0);
  wlr_output_layout_remove(layout, b);
  wlr_output_layout_add(layout, b, 960, 0);
  assert(head->output.global && b->global);
  // An output can be in two layouts at once (one xdg-output manager each), but
  // leaving either withdraws the shared global.
  struct wlr_output_layout *capture = wlr_output_layout_create(display);
  wlr_output_layout_add(capture, &head->output, 0, 0);
  wlr_output_layout_add(layout, &head->output, 0, 2000);
  assert(wlr_output_layout_get(layout, &head->output) && wlr_output_layout_get(capture, &head->output));
  wlr_output_layout_remove(layout, &head->output);
  assert(wlr_output_layout_get(capture, &head->output) && !head->output.global);
  wlr_output_layout_destroy(capture);

  // A Head that goes first leaves its proxies inert until they are destroyed.
  wlr_output_destroy(&bare->output);
  assert(rediwm_virtual_output_head(c) == NULL);
  wlr_output_cursor_move(cursor_c, 20, 20);
  wlr_output_destroy(c);

  wlr_output_layout_destroy(layout);
  wlr_output_destroy(a);
  wlr_output_destroy(b);
  wlr_output_destroy(&head->output);
  wlr_buffer_drop(buffer);
  wlr_output_state_finish(&empty);
  wlr_allocator_destroy(allocator);
  wlr_renderer_destroy(renderer);
  wlr_backend_destroy(backend);
  wlr_backend_destroy(heads);
  wl_display_destroy(display);
  printf("virtual output tests passed\n");
  return 0;
}
