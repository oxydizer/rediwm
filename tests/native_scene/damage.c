#define _POSIX_C_SOURCE 200809L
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

static void bind_view(struct server *server, struct scene_view *view, struct rediwm_snap box, pixman_format_code_t format) {
  view->buffer = rediwm_buffer_create_bound(&server->scene->tree, NULL, NULL);
  assert(view->buffer);
  view->buffer->node.data = view;
  pixman_image_t *image = pixman_image_create_bits(format, box.width, box.height, NULL, 0);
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

static void coverage(void) {
  struct server server = {0};
  server.scene = rediwm_scene_create(NULL, &server);
  assert(server.scene);
  server.scene->buffer_damaged = image_changed;
  struct scene_view spanning = {.outputs = 3}, left = {0}, right = {0};
  struct scene_draw initial[] = {
      {.view = &spanning, .head = 0, .target = {0, 0, 80, 40}},
      {.view = &spanning, .head = 1, .target = {80, 0, 60, 40}},
      {.view = &left, .head = 0, .target = {0, 0, 40, 40}},
      {.view = &right, .head = 0, .target = {40, 0, 40, 40}},
  };
  bind_view(&server, &spanning, (struct rediwm_snap){0, 0, 140, 40}, PIXMAN_a8r8g8b8);
  bind_view(&server, &left, initial[2].target, PIXMAN_x8r8g8b8);
  bind_view(&server, &right, initial[3].target, PIXMAN_x8r8g8b8);
  struct scene_draw draws[4];
  server.draws.data = draws;
  memcpy(draws, initial, sizeof draws);
  server.draws.size = sizeof draws;
  cull_covered(&server);
  assert(server.draws.size == 3 * sizeof *draws);
  assert(draws[0].view == &spanning && draws[0].head == 1);
  assert(spanning.outputs == 3 && spanning.visible_outputs == 2 && pacing_head(&spanning) == 1);
  struct scene_view hidden = {.primary = 2};
  assert(pacing_head(&hidden) == 2);
  hidden.visible_outputs = (1u << 3) | (1u << 5);
  assert(pacing_head(&hidden) == 3);
  right.item.content.opacity = .5f;
  memcpy(draws, initial, sizeof draws);
  server.draws.size = sizeof draws;
  spanning.visible_outputs = 0;
  cull_covered(&server);
  assert(server.draws.size == sizeof draws);
  assert(spanning.visible_outputs == 3 && pacing_head(&spanning) == 0);
  rediwm_scene_destroy(server.scene);
}


// The viewport's physical image and its logical destination are distinct.
// This is the 125% fullscreen geometry observed on the physical Clint run.
static void fractional_coverage(void) {
  struct server server = {0};
  server.scene = rediwm_scene_create(NULL, &server);
  assert(server.scene);
  server.scene->buffer_damaged = image_changed;
  struct scene_view wallpaper = {0}, game = {0}, alpha = {0}, popup = {0};
  const struct rediwm_snap physical = {0, 0, 1920, 1200};
  bind_view(&server, &wallpaper, physical, PIXMAN_x8r8g8b8);
  bind_view(&server, &game, physical, PIXMAN_x8r8g8b8);
  bind_view(&server, &alpha, physical, PIXMAN_a8r8g8b8);
  bind_view(&server, &popup, (struct rediwm_snap){0, 0, 80, 40}, PIXMAN_a8r8g8b8);
  rediwm_buffer_set_dest_size(game.buffer, 1536, 960);
  rediwm_buffer_set_dest_size(alpha.buffer, 1536, 960);
  rediwm_item_set_buffer(&game.item, game.buffer, 1);
  rediwm_item_set_buffer(&alpha.item, alpha.buffer, 1);
  assert(game.item.width == 1536 && game.item.height == 960);
  assert(game.item.content.src_box.width == 1920 && game.item.content.src_box.height == 1200);
  const struct scene_draw base[] = {
      {.view = &wallpaper, .target = physical},
      {.view = &game, .target = physical, .source = {0, 0, 1536, 960, 1536, 960}},
      {.view = &popup, .target = {200, 150, 80, 40}},
  };
  struct scene_draw draws[3];
  server.draws.data = draws;
  for (int case_id = 0; case_id < 10; case_id++) {
    memcpy(draws, base, sizeof draws);
    server.draws.size = (case_id == 9 ? 3 : 2) * sizeof *draws;
    wallpaper.visible_outputs = game.visible_outputs = alpha.visible_outputs = popup.visible_outputs = 0;
    rediwm_item_set_buffer(&game.item, game.buffer, 1);
    game.mask = NULL;
    switch (case_id) {
    case 1: draws[1].view = &alpha; break;
    case 2: game.item.content.opacity = .5f; break;
    case 3: game.mask = popup.buffer->image; break;
    case 4: game.item.content.src_box.width = 1536; game.item.content.src_box.height = 960; break;
    case 5: game.item.content.transform = WL_OUTPUT_TRANSFORM_90; break;
    case 6: draws[1].source.x = 1; draws[1].source.width = 1535; break;
    case 7: draws[1].frame_clip.poly_count = 3; break;
    case 8: draws[1].target.width = 1919; break;
    default: break;
    }
    cull_covered(&server);
    if (case_id == 0) {
      assert(server.draws.size == sizeof *draws);
      assert(draws[0].view == &game && !wallpaper.visible_outputs && game.visible_outputs == 1);
    } else if (case_id == 9) {
      assert(server.draws.size == 2 * sizeof *draws);
      assert(draws[0].view == &game && draws[1].view == &popup);
      assert(!wallpaper.visible_outputs && popup.visible_outputs == 1);
    } else {
      assert(server.draws.size == 2 * sizeof *draws);
      assert(draws[0].view == &wallpaper && wallpaper.visible_outputs == 1);
    }
  }
  rediwm_scene_destroy(server.scene);
}

// Compare every pair of changes in a small padded head against the
// exact bounding rectangle. Neither edge has to occur on the first row.
static void compare_bounds(void) {
  const struct rediwm_snap head = {2, 1, 7, 5}, dirty = {0, 0, 7, 5};
  uint32_t previous[35] = {0}, pixels[12 * 7] = {0};
  pixman_image_t *image = pixman_image_create_bits(PIXMAN_a8r8g8b8, 11, 7, pixels, 12 * 4);
  assert(image);
  for (int first = 0; first < 35; first++) {
    for (int second = 0; second < 35; second++) {
      int x = first % 7, y = first / 7, u = second % 7, v = second / 7;
      pixels[(1 + y) * 12 + x + 2] = pixels[(1 + v) * 12 + u + 2] = 1;
      struct rediwm_snap box = output_damage(previous, image, head, dirty);
      assert(box.x == (x < u ? x : u) && box.y == (y < v ? y : v));
      assert(box.width == abs(x - u) + 1 && box.height == abs(y - v) + 1);
      pixels[(1 + y) * 12 + x + 2] = pixels[(1 + v) * 12 + u + 2] = 0;
    }
  }
  pixman_image_unref(image);
}

#ifdef REDIWM_NATIVE_GPU
#include "dmabuf.h"

static void imported_storage(void) {
  struct server server = {0};
  server.scene = rediwm_scene_create(NULL, &server);
  assert(server.scene);
  server.scene->buffer_damaged = image_changed;
  struct scene_view view = {0};
  bind_view(&server, &view, (struct rediwm_snap){0, 0, 4, 4}, PIXMAN_a8r8g8b8);
  struct texture imported = {.buffer = (struct dma_buffer *)&view};
  pixman_image_t *image = pixman_image_create_bits(PIXMAN_a8r8g8b8, 4, 4, NULL, 0);
  assert(image);
  pixman_image_set_destroy_function(image, NULL, &imported);
  view.changed_pixels.width = 99;
  replace_image(&view, image);
  assert(!view.compared_serial && view.changed_pixels.width == 99);
  pixman_image_unref(image);
  image = pixman_image_create_bits(PIXMAN_a8r8g8b8, 4, 4, NULL, 0);
  assert(image);
  replace_image(&view, image);
  assert(!view.compared_serial && view.changed_pixels.width == 99);
  pixman_image_unref(image);
  rediwm_scene_destroy(server.scene);
}
#endif

#ifdef REDIWM_NATIVE_GLES
static unsigned old_drops;
static void old_dropped(pixman_image_t *image, void *data) {
  (void)image;
  (void)data;
  old_drops++;
}

static void upload_predecessor(void) {
  struct server server = {0};
  server.scene = rediwm_scene_create(NULL, &server);
  assert(server.scene);
  server.scene->buffer_damaged = image_changed;
  struct scene_view view = {0};
  bind_view(&server, &view, (struct rediwm_snap){0, 0, 4, 4}, PIXMAN_a8r8g8b8);
  struct texture uploaded = {.name = 1, .uploaded = true};
  pixman_image_set_destroy_function(view.buffer->image, NULL, &uploaded);
  uint64_t old_serial = view.image_serial;
  patch(&view, 3, 2);
  assert(view.compared_serial == old_serial && view.upload_predecessor);
  assert(view.changed_pixels.x == 3 && view.changed_pixels.y == 2 &&
         view.changed_pixels.width == 1 && view.changed_pixels.height == 1);
  // The immediate predecessor was never uploaded. Do not infer its pixels
  // from the older successful upload, even though the dimensions still match.
  patch(&view, 0, 0);
  assert(view.compared_serial && !view.upload_predecessor);
  struct texture failed = {.name = 2};
  pixman_image_set_destroy_function(view.buffer->image, NULL, &failed);
  patch(&view, 1, 1);
  assert(view.compared_serial && !view.upload_predecessor);
  pixman_image_set_destroy_function(view.buffer->image, NULL, &uploaded);
  pixman_image_t *resized = pixman_image_create_bits(PIXMAN_a8r8g8b8, 5, 4, NULL, 0);
  assert(resized);
  replace_image(&view, resized);
  assert(!view.compared_serial && !view.upload_predecessor);
  pixman_image_unref(resized);
  // A real pending source owns one predecessor until first use or
  // destruction. Skipping its upload cannot build a chain of older images.
  struct surface owner = {0};
  view.surface = &owner;
  struct texture lineage = {.name = 3, .uploaded = true, .upload_context = (void *)1};
  pixman_image_t *old = view.buffer->image;
  pixman_image_set_destroy_function(old, old_dropped, &lineage);
  old_drops = 0;
  assert(!setenv("REDIWM_NATIVE_SHM_PARTIAL_UPLOAD", "1", 1));
  patch(&view, 1, 1);
  const struct texture *pending = pixman_image_get_destroy_data(view.buffer->image);
  assert(pending && pending->upload_source == old && !pending->name && !old_drops);
  patch(&view, 2, 2);
  assert(!pixman_image_get_destroy_data(view.buffer->image) && old_drops == 1);
  assert(!unsetenv("REDIWM_NATIVE_SHM_PARTIAL_UPLOAD"));
  rediwm_scene_destroy(server.scene);
}

static void retired_ancestry(void) {
  struct server server = {0};
  server.scene = rediwm_scene_create(NULL, &server);
  assert(server.scene);
  server.scene->buffer_damaged = image_changed;
  struct scene_view view = {0};
  struct surface owner = {0};
  view.surface = &owner;
  bind_view(&server, &view, (struct rediwm_snap){0, 0, 4, 4}, PIXMAN_a8r8g8b8);
  assert(!setenv("REDIWM_NATIVE_SHM_RETIRED_UPLOAD", "1", 1));
  patch(&view, 1, 1);
  const struct texture *first = pixman_image_get_destroy_data(view.buffer->image);
  assert(first && first->retire_pending && first->retire_serial && !first->retire_ancestors[0] && !first->upload_source);
  const uint64_t first_serial = first->retire_serial;
  patch(&view, 2, 1);
  const struct texture *second = pixman_image_get_destroy_data(view.buffer->image);
  assert(second && second->retire_serial != first_serial && second->retire_ancestors[0] == first_serial);
  const uint64_t second_serial = second->retire_serial;
  // Neither predecessor has uploaded, but exact pixel ancestry is retained.
  patch(&view, 3, 2);
  const struct texture *third = pixman_image_get_destroy_data(view.buffer->image);
  assert(third && third->retire_ancestors[0] == second_serial && third->retire_ancestors[1] == first_serial);
  assert(third->retire_deltas[0].x == 3 && third->retire_deltas[0].y == 2 &&
         third->retire_deltas[1].x == 2 && third->retire_deltas[1].y == 1);
  pixman_image_t *resized = pixman_image_create_bits(PIXMAN_a8r8g8b8, 5, 4, NULL, 0);
  assert(resized);
  replace_image(&view, resized);
  const struct texture *fresh = pixman_image_get_destroy_data(resized);
  assert(fresh && fresh->retire_serial && !fresh->retire_ancestors[0]);
  pixman_image_unref(resized);
  assert(!unsetenv("REDIWM_NATIVE_SHM_RETIRED_UPLOAD"));
  rediwm_scene_destroy(server.scene);
}
#endif

int main(void) {
  compare_bounds();
#ifdef REDIWM_NATIVE_GLES
  upload_predecessor();
  retired_ancestry();
#endif
#ifdef REDIWM_NATIVE_GPU
  imported_storage();
#endif
  coverage();
  fractional_coverage();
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

  // The two horizontal extremes can both be in interior rows. Equal
  // rows above and below must stay outside the returned rectangle.
  pixels[7 * 320 + 164] = pixels[9 * 320 + 162] = pixels[10 * 320 + 169] = 1;
  pixels[11 * 320 + 165] = 1;
  changed = output_damage(previous, server.output, head, (struct rediwm_snap){0, 6, 12, 6});
  assert(changed.x == 2 && changed.y == 7 && changed.width == 8 && changed.height == 5);
  changed = output_damage(previous, server.output, head, (struct rediwm_snap){2, 8, 8, 1});
  assert(!changed.width);
  changed = output_damage(previous, server.output, head, (struct rediwm_snap){4, 7, 1, 1});
  assert(changed.x == 4 && changed.y == 7 && changed.width == 1 && changed.height == 1);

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
    bind_view(&server, draws[i].view, box, PIXMAN_a8r8g8b8);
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
