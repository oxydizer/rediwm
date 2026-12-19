// Exercise the actual damage history, including transitions whose final
// pixels a full-output screenshot alone cannot distinguish from a repaint.
#include <assert.h>
#include <stdio.h>
#include "server.h"

static void expect(struct server *server, int x, int y, int width, int height) {
  struct rediwm_snap area = frame_damage(server);
  if (area.x != x || area.y != y || area.width != width || area.height != height) {
    fprintf(stderr, "damage %d,%d %dx%d expected %d,%d %dx%d\n",
            area.x, area.y, area.width, area.height, x, y, width, height);
    abort();
  }
}

static void bind_view(struct server *server, struct scene_view *view, struct rediwm_snap box) {
  view->buffer = rediwm_buffer_create_bound(&server->scene->tree, NULL, NULL);
  assert(view->buffer);
  view->buffer->node.data = view;
  pixman_image_t *image = pixman_image_create_bits(PIXMAN_a8r8g8b8, box.width, box.height, NULL, 0);
  assert(image);
  rediwm_buffer_set_image(view->buffer, image);
  pixman_image_unref(image);
  rediwm_buffer_set_source(view->buffer, (struct rediwm_source_box){0, 0, box.width, box.height});
  view->item.scale = 1;
  rediwm_item_set_buffer(&view->item, view->buffer, 1);
  assert(view->image_serial);
}

static void patch(struct scene_view *view, int x, int y) {
  pixman_image_t *previous = view->buffer->image;
  int width = pixman_image_get_width(previous), height = pixman_image_get_height(previous);
  pixman_image_t *image = pixman_image_create_bits(PIXMAN_a8r8g8b8, width, height, NULL, 0);
  assert(image);
  memcpy(pixman_image_get_data(image), pixman_image_get_data(previous), (size_t)width * height * 4);
  pixman_image_get_data(image)[y * width + x] = 0xff008844;
  replace_image(view, image);
  pixman_image_unref(image);
}

int main(void) {
  struct server server = {.full_repaint = true};
  server.scene = rediwm_scene_create(NULL, &server);
  assert(server.scene);
  server.scene->buffer_damaged = image_changed;
  server.output = pixman_image_create_bits(PIXMAN_a8r8g8b8, 320, 240, NULL, 0);
  assert(server.output);
  // Only pixels within the accumulated damage on the second head may
  // enter the comparison. Its packed row stride differs from the scene.
  const struct rediwm_snap head = {160, 0, 160, 240};
  struct rediwm_snap dirty = {0};
  damage_include(&dirty, damage_local(head, (struct rediwm_snap){155, 5, 10, 2}));
  damage_include(&dirty, damage_local(head, (struct rediwm_snap){170, 12, 2, 1}));
  uint32_t *pixels = pixman_image_get_data(server.output);
  uint32_t previous[160 * 240] = {0};
  pixels[5 * 320 + 160] = pixels[12 * 320 + 171] = pixels[19 * 320 + 198] = 1;
  struct rediwm_snap changed = output_damage(previous, server.output, head, dirty);
  assert(changed.x == 0 && changed.y == 5 && changed.width == 12 && changed.height == 8);
  assert(!damage_local(head, (struct rediwm_snap){0, 0, 160, 240}).width);

  struct surface client = {0};
  struct scene_view wallpaper = {0}, panel = {0};
  client.visual.surface = &client;
  struct scene_draw draws[] = {
      {.view = &wallpaper, .target = {0, 0, 320, 240}},
      {.view = &client.visual, .target = {11, 19, 40, 32}},
      {.view = &panel, .target = {0, 210, 320, 30}},
  };
  for (unsigned i = 0; i < 3; i++) {
    struct rediwm_snap box = draws[i].target;
    bind_view(&server, draws[i].view, box);
    draws[i].source = (struct surface_layout){0, 0, box.width, box.height, box.width, box.height};
  }
  server.draws.data = draws;
  server.draws.size = sizeof draws;
  expect(&server, 0, 0, 320, 240);
  expect(&server, 0, 0, 0, 0);
  patch(&client.visual, 5, 7);
  expect(&server, 16, 26, 1, 1);
  patch(&client.visual, 5, 7);
  expect(&server, 0, 0, 0, 0);
  // The second comparison alone cannot account for the first update.
  patch(&client.visual, 1, 2);
  patch(&client.visual, 38, 30);
  expect(&server, 11, 19, 40, 32);
  draws[1].target.x += 4;
  expect(&server, 11, 19, 44, 32);
  assert(draw_intersects(&draws[0], draws[1].target));
  assert(!draw_intersects(&draws[2], draws[1].target));
  client.color.wide = true;
  expect(&server, 15, 19, 40, 32);
  client.visual.item.content.opacity = .5f;
  expect(&server, 15, 19, 40, 32);
  draws[1].source.x++;
  expect(&server, 15, 19, 40, 32);
  patch(&client.visual, 0, 1);
  expect(&server, 0, 0, 0, 0);
  patch(&client.visual, 1, 1);
  expect(&server, 15, 20, 1, 1);
  rediwm_buffer_damage(panel.buffer, NULL);
  expect(&server, 0, 210, 320, 30);
  // Remove the middle draw without invalidating the surviving panel.
  struct scene_draw window = draws[1];
  draws[1] = draws[2];
  server.draws.size -= sizeof *draws;
  expect(&server, 15, 19, 40, 32);
  draws[1] = window;
  server.draws.size = sizeof draws;
  expect(&server, 15, 19, 40, 32);
  draws[1] = draws[2];
  draws[2] = window;
  expect(&server, 0, 19, 320, 221);
  server.draws.size = 0;
  expect(&server, 0, 0, 320, 240);
  expect(&server, 0, 0, 0, 0);
  server.full_repaint = true;
  expect(&server, 0, 0, 320, 240);
  wl_array_release(&server.draw_history);
  rediwm_scene_destroy(server.scene);
  pixman_image_unref(server.output);
  puts("Native damage passed: bounds, content, movement, order, removal, reset and idle");
}
