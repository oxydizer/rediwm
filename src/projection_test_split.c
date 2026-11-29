// A split display (docs/plans/virtual-monitors.md): two views on one target
// share one layout-to-device mapping, and their damage, collection and blurs
// stay inside each view. Included by projection_test.c, after
// projection_test_output.c (which includes scene_output_internal.h).

static struct wlr_output *split_output(struct wlr_backend *backend, int width, int height) {
  struct wlr_output *output = wlr_headless_add_output(backend, width, height);
  assert(output);
  struct wlr_output_state state;
  wlr_output_state_init(&state);
  wlr_output_state_set_enabled(&state, true);
  assert(wlr_output_commit_state(output, &state));
  wlr_output_state_finish(&state);
  return output;
}

static void rotate(struct wlr_output *output, enum wl_output_transform transform) {
  struct wlr_output_state state;
  wlr_output_state_init(&state);
  wlr_output_state_set_transform(&state, transform);
  assert(wlr_output_commit_state(output, &state));
  wlr_output_state_finish(&state);
}

static bool box_eq(struct wlr_box a, int x, int y, int width, int height) {
  return a.x == x && a.y == y && a.width == width && a.height == height;
}

static size_t collected(struct rediwm_projection *p, struct rediwm_scene_output *out, struct rediwm_node *node) {
  struct rediwm_output_renderer renderer = {.projection = p};
  wl_array_init(&renderer.entries);
  struct output_view v;
  rediwm_scene_output_view(out, out->target->output->width, out->target->output->height,
                           out->target->output->scale, out->target->output->transform, &v);
  pixman_region32_t covered;
  pixman_region32_init(&covered);
  assert(scene_output_collect_frame(&renderer, out, &v, &covered));
  size_t found = 0;
  struct entry *e;
  wl_array_for_each(e, &renderer.entries) if (e->transport == node) found++;
  pixman_region32_fini(&covered);
  scene_output_clear_entries(&renderer);
  wl_array_release(&renderer.entries);
  return found;
}

static void test_split_views(struct rediwm_scene_outputs *scene, struct wlr_backend *backend) {
  // A 640x240 panel shown as two 320x240 monitors at layout x 1000 and 1320.
  struct wlr_output *panel = split_output(backend, 640, 240);
  struct wlr_output *left_output = split_output(backend, 320, 240);
  struct wlr_output *right_output = split_output(backend, 320, 240);
  struct rediwm_scene_target *target = rediwm_scene_target_create(scene, panel);
  assert(target);
  struct rediwm_scene_output *left = rediwm_scene_output_create(scene, target, left_output, NULL);
  struct rediwm_scene_output *right = rediwm_scene_output_create(scene, target, right_output, NULL);
  assert(left && right && left->target == target && right->target == target);
  left->x = 1000;
  right->x = 1320;
  rediwm_scene_output_set_device_origin(right, 320, 0);
  assert(rediwm_scene_targets_get(scene, panel) == target && !rediwm_scene_targets_get(scene, left_output));

  // Equal scales give a continuous map across the seam.
  struct output_view lv, rv;
  rediwm_scene_output_view(left, 640, 240, 1, WL_OUTPUT_TRANSFORM_NORMAL, &lv);
  rediwm_scene_output_view(right, 640, 240, 1, WL_OUTPUT_TRANSFORM_NORMAL, &rv);
  assert(box_eq(lv.area, 1000, 0, 320, 240) && box_eq(rv.area, 1320, 0, 320, 240));
  assert(box_eq(lv.clip, 0, 0, 320, 240) && box_eq(rv.clip, 320, 0, 320, 240));
  assert(view_is_part(&lv) && view_is_part(&rv));
  const struct wlr_box seam = device_box((struct wlr_box){1310, 10, 20, 20}, &rv);
  assert(box_eq(seam, 310, 10, 20, 20));

  struct wlr_output_state scale_state;
  wlr_output_state_init(&scale_state);
  wlr_output_state_set_scale(&scale_state, 1.25);
  assert(wlr_output_commit_state(right_output, &scale_state));
  rediwm_scene_output_view(right, 640, 240, 1, WL_OUTPUT_TRANSFORM_NORMAL, &rv);
  assert(box_eq(rv.area, 1320, 0, 256, 192) && box_eq(rv.clip, 320, 0, 320, 240));
  assert(box_eq(device_box((struct wlr_box){1328, 16, 32, 24}, &rv), 330, 20, 40, 30));
  pixman_region32_t mixed;
  pixman_region32_init_rect(&mixed, 1328, 16, 32, 24);
  clear_damage(right);
  rediwm_scene_damage_layout(right, &mixed);
  assert(damaged(right, 331, 21) && !damaged(right, 318, 21) && !damaged(right, 375, 21));
  pixman_region32_fini(&mixed);
  wlr_output_state_set_scale(&scale_state, 1);
  assert(wlr_output_commit_state(right_output, &scale_state));
  wlr_output_state_finish(&scale_state);
  rediwm_scene_output_view(right, 640, 240, 1, WL_OUTPUT_TRANSFORM_NORMAL, &rv);

  // A rotated panel (its monitors rotate with it): the clips still tile the
  // buffer without overlap.
  rotate(left_output, WL_OUTPUT_TRANSFORM_90);
  rotate(right_output, WL_OUTPUT_TRANSFORM_90);
  struct output_view lr, rr;
  rediwm_scene_output_view(left, 640, 240, 1, WL_OUTPUT_TRANSFORM_90, &lr);
  rediwm_scene_output_set_device_origin(right, 0, 320);
  rediwm_scene_output_view(right, 640, 240, 1, WL_OUTPUT_TRANSFORM_90, &rr);
  struct wlr_box overlap;
  assert(!wlr_box_intersection(&overlap, &lr.clip, &rr.clip));
  assert(lr.clip.width * lr.clip.height + rr.clip.width * rr.clip.height == 640 * 240);
  pixman_region32_t tiles;
  pixman_region32_init_rect(&tiles, lr.clip.x, lr.clip.y, lr.clip.width, lr.clip.height);
  pixman_region32_union_rect(&tiles, &tiles, rr.clip.x, rr.clip.y, rr.clip.width, rr.clip.height);
  assert(pixman_region32_contains_rectangle(&tiles, &(pixman_box32_t){0, 0, 640, 240}) == PIXMAN_REGION_IN);
  pixman_region32_fini(&tiles);
  rotate(left_output, WL_OUTPUT_TRANSFORM_NORMAL);
  rotate(right_output, WL_OUTPUT_TRANSFORM_NORMAL);
  rediwm_scene_output_set_device_origin(right, 320, 0);

  // Layout damage lands at the view's place in the buffer and stays in its view.
  clear_damage(left);
  pixman_region32_t region;
  pixman_region32_init_rect(&region, 1330, 10, 5, 5);
  rediwm_scene_damage_layout(right, &region);
  assert(damaged(right, 331, 11) && !damaged(right, 11, 11));
  clear_damage(left);
  pixman_region32_clear(&region);
  pixman_region32_union_rect(&region, &region, 1310, 50, 20, 5);
  rediwm_scene_damage_layout(left, &region);
  assert(damaged(left, 315, 52) && !damaged(left, 325, 52));
  pixman_region32_fini(&region);

  // A proxy's own damage (its software cursor) moves to its place too.
  clear_damage(left);
  pixman_region32_t cursor;
  pixman_region32_init_rect(&cursor, 5, 5, 2, 2);
  struct wlr_output_event_damage event = {.output = right_output, .damage = &cursor};
  wl_signal_emit_mutable(&right_output->events.damage, &event);
  assert(damaged(right, 326, 6) && !damaged(right, 6, 6));
  pixman_region32_fini(&cursor);

  // A view's whole damage is its rectangle only.
  clear_damage(left);
  rediwm_scene_output_damage_whole(right);
  assert(damaged(right, 400, 100) && !damaged(right, 100, 100));
  clear_damage(left);

  // Collection: an unhomed item across the inner edge is in both views; a
  // homed one only in its home.
  struct rig rig = rig_create(scene);
  struct rediwm_projection *p = rediwm_projection_create(rig.own, rig.world, scene);
  assert(p);
  struct wlr_buffer *pixels = buffer_create(); // 200x120
  struct rediwm_buffer *across = rediwm_buffer_create(rig.world, pixels);
  rediwm_node_set_position(&across->node, 1220, 20);
  struct rediwm_tree *home = rediwm_tree_create(rig.world);
  struct rediwm_buffer *homed = rediwm_buffer_create(home, pixels);
  rediwm_node_set_position(&home->node, 1220, 100);
  assert(rediwm_projection_set_tree_output(&home->node, right));
  rediwm_projection_sync(p, 1, 0, 0, 0, 0);
  assert(collected(p, left, &across->node) == 1 && collected(p, right, &across->node) == 1);
  assert(collected(p, left, &homed->node) == 0 && collected(p, right, &homed->node) == 1);
  // Its damage reaches both views, at continuous device positions.
  assert(damaged(left, 300, 30) && damaged(right, 330, 30));

  // A blur's read region stays in its view; unsplit it is not cut.
  struct entry e = {.padded = {1300, 20, 60, 40}};
  assert(box_eq(effect_region(&e, &rv), 320, 20, 40, 40));
  assert(box_eq(effect_region(&e, &lv), 300, 20, 20, 40));
  struct output_view whole = lv;
  whole.clip = (struct wlr_box){0, 0, 640, 240};
  assert(!view_is_part(&whole) && box_eq(effect_region(&e, &whole), 300, 20, 60, 40));

  rediwm_projection_destroy(p);
  rig_destroy(&rig);
  wlr_buffer_drop(pixels);
  // Destroying the target destroys its views.
  rediwm_scene_target_destroy(target);
  assert(!rediwm_scene_outputs_get(scene, left_output) && !rediwm_scene_outputs_get(scene, right_output));
  wlr_output_destroy(left_output);
  wlr_output_destroy(right_output);
  wlr_output_destroy(panel);
}
