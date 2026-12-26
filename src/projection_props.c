// Tree properties: zoom, scale, clip, shadow, dim, unclipped and inert, kept in
// one addon per source tree (see struct tree_props). Part of projection.c.
#include "projection_internal.h"

static void destroy_tree_props(struct rediwm_attachment *addon) {
  struct tree_props *props = wl_container_of(addon, props, addon);
  if (props->slot) *props->slot = NULL;
  rediwm_attachment_finish(addon);
  free(props);
}
const struct rediwm_attachment_type projection_tree_props_impl = {
    .name = "rediwm tree presentation", .destroy = destroy_tree_props};
static struct tree_props *tree_props_get(struct wl_list *set, void **slot) {
  struct tree_props *props = tree_props_find(set, slot);
  if (props) return props;
  props = calloc(1, sizeof(*props));
  if (!props) return NULL;
  props->slot = slot;
  if (slot) *slot = props;
  rediwm_attachment_init(&props->addon, set, NULL, &projection_tree_props_impl);
  return props;
}
// Set by a setter that changed something, so the wrappers below ask for a frame only
// then: a window's zoom and clip are applied every frame and mostly unchanged.
static bool props_changed;
static bool set_tree_zoom(struct wl_list *set, void **slot, double scale) {
  struct tree_props *props = tree_props_get(set, slot);
  if (!props) return false;
  if (!props->has_zoom || props->zoom != scale) props_changed = true;
  props->zoom = scale;
  props->has_zoom = true;
  return true;
}
static bool set_tree_scale(struct wl_list *set, void **slot, double factor) {
  if (factor <= 0) return false;
  struct tree_props *props = tree_props_get(set, slot);
  if (!props) return false;
  if (!props->has_scale || props->scale != factor) props_changed = true;
  props->scale = factor;
  props->has_scale = true;
  return true;
}
static bool finite_at_least_zero(double value) { return isfinite(value) && value >= 0; }
// Field by field, not memcmp: zig cc lowers memcmp() != 0 to compiler-rt's bytewise
// bcmp, and a window's clip and shadow (about 430 bytes each, mostly unused polygon
// vertices) are applied on every client commit.
static bool doubles_equal(const double *a, const double *b, int n) {
  for (int i = 0; i < n; i++)
    if (a[i] != b[i]) return false;
  return true;
}
static bool floats_equal(const float *a, const float *b, int n) {
  for (int i = 0; i < n; i++)
    if (a[i] != b[i]) return false;
  return true;
}
static bool polygons_equal(const double a[][2], const double b[][2], int count) {
  return doubles_equal(&a[0][0], &b[0][0], 2 * count);
}
static bool clip_spec_equal(const struct rediwm_clip_spec *a, const struct rediwm_clip_spec *b) {
  return a->width == b->width && a->height == b->height && a->poly_count == b->poly_count &&
      doubles_equal(a->radii, b->radii, 4) && a->border == b->border &&
      floats_equal(a->border_color, b->border_color, 4) && a->glow_x == b->glow_x &&
      a->glow_y == b->glow_y && a->glow_radius == b->glow_radius && a->glow_depth == b->glow_depth &&
      floats_equal(a->glow_color, b->glow_color, 4) && polygons_equal(a->poly, b->poly, a->poly_count) &&
      doubles_equal(a->sector.center, b->sector.center, 2) && doubles_equal(a->sector.radii, b->sector.radii, 2) &&
      doubles_equal(a->sector.axis, b->sector.axis, 2) &&
      doubles_equal(a->sector.half_angle, b->sector.half_angle, 2) &&
      a->sector_texture_height == b->sector_texture_height;
}
static bool shadow_spec_equal(const struct rediwm_shadow_spec *a, const struct rediwm_shadow_spec *b) {
  return a->width == b->width && a->height == b->height && a->poly_count == b->poly_count &&
      doubles_equal(a->radii, b->radii, 4) && a->offset_x == b->offset_x && a->offset_y == b->offset_y &&
      a->softness == b->softness && floats_equal(a->color, b->color, 4) &&
      polygons_equal(a->poly, b->poly, a->poly_count);
}
// 0 is no polygon. Otherwise 3 to REDIWM_POLY_MAX finite vertices inside the box,
// none the same as the next (a zero-length edge has no direction).
static bool valid_polygon(const double v[][2], int count, int width, int height) {
  if (count == 0) return true;
  if (count < 3 || count > REDIWM_POLY_MAX) return false;
  for (int i = 0; i < count; i++) {
    const double *a = v[i], *b = v[i + 1 < count ? i + 1 : 0];
    if (!isfinite(a[0]) || !isfinite(a[1]) || a[0] < 0 || a[1] < 0 || a[0] > width || a[1] > height) return false;
    if (a[0] == b[0] && a[1] == b[1]) return false;
  }
  return true;
}
static bool set_tree_clip(struct wl_list *set, void **slot,
                                     const struct rediwm_clip_spec *spec) {
  if (!spec) {
    struct tree_props *props = tree_props_find(set, slot);
    if (props && props->has_clip) props_changed = true;
    if (props) props->has_clip = false;
    return true;
  }
  if (spec->width <= 0 || spec->height <= 0 || !finite_at_least_zero(spec->border)) return false;
  if (!valid_polygon(spec->poly, spec->poly_count, spec->width, spec->height)) return false;
  if (!rediwm_sector_valid(&spec->sector) || (spec->sector.radii[1] > 0 && spec->poly_count != 0)) return false;
  if (!finite_at_least_zero(spec->sector_texture_height) ||
      (spec->sector_texture_height > 0 && spec->sector.radii[1] <= 0)) return false;
  for (int i = 0; i < 4; i++)
    if (!finite_at_least_zero(spec->radii[i]) || !isfinite(spec->border_color[i]) ||
        !isfinite(spec->glow_color[i]))
      return false;
  if (!isfinite(spec->glow_x) || !isfinite(spec->glow_y) || !finite_at_least_zero(spec->glow_radius) ||
      !finite_at_least_zero(spec->glow_depth))
    return false;
  struct tree_props *props = tree_props_get(set, slot);
  if (!props) return false;
  if (!props->has_clip || !clip_spec_equal(&props->clip, spec)) props_changed = true;
  props->clip = *spec;
  props->has_clip = true;
  return true;
}
static bool set_tree_shadow(struct wl_list *set, void **slot,
                                       const struct rediwm_shadow_spec *spec) {
  if (!spec) {
    struct tree_props *props = tree_props_find(set, slot);
    if (props && props->has_shadow) props_changed = true;
    if (props) props->has_shadow = false;
    return true;
  }
  if (spec->width <= 0 || spec->height <= 0 || !finite_at_least_zero(spec->softness) ||
      !isfinite(spec->offset_x) || !isfinite(spec->offset_y))
    return false;
  if (!valid_polygon(spec->poly, spec->poly_count, spec->width, spec->height)) return false;
  for (int i = 0; i < 4; i++)
    if (!finite_at_least_zero(spec->radii[i]) || !isfinite(spec->color[i])) return false;
  struct tree_props *props = tree_props_get(set, slot);
  if (!props) return false;
  if (!props->has_shadow || !shadow_spec_equal(&props->shadow, spec)) props_changed = true;
  props->shadow = *spec;
  props->has_shadow = true;
  return true;
}
static bool set_tree_dim(struct wl_list *set, void **slot, float brightness, float saturation) {
  if (!isfinite(brightness) || !isfinite(saturation) || brightness < 0 || brightness > 1 ||
      saturation < 0 || saturation > 1)
    return false;
  if (brightness == 0 && saturation == 0) {
    // Nothing taken away is no dim; a tree that has none gets no addon for it.
    struct tree_props *props = tree_props_find(set, slot);
    if (props && props->has_dim) props_changed = true;
    if (props) props->has_dim = false;
    return true;
  }
  struct tree_props *props = tree_props_get(set, slot);
  if (!props) return false;
  if (!props->has_dim || props->dim.brightness != brightness || props->dim.saturation != saturation) props_changed = true;
  props->dim = (struct dim){brightness, saturation};
  props->has_dim = true;
  return true;
}
static bool set_tree_unclipped(struct wl_list *set, void **slot, bool unclipped) {
  struct tree_props *props = unclipped ? tree_props_get(set, slot) : tree_props_find(set, slot);
  if (unclipped && !props) return false;
  if (props && props->unclipped != unclipped) props_changed = true;
  if (props) props->unclipped = unclipped;
  return true;
}
static bool set_tree_inert(struct wl_list *set, void **slot, bool inert) {
  struct tree_props *props = inert ? tree_props_get(set, slot) : tree_props_find(set, slot);
  if (inert && !props) return false;
  if (props && props->inert != inert) props_changed = true;
  if (props) props->inert = inert;
  return true;
}

// Chrome and shell windows hit-test in frame coordinates. Use the same
// layout-pixel bands as picking the client, in both directions.
void rediwm_projection_motion_point(const struct rediwm_node *node, double *x, double *y, bool inverse) {
  const struct tree_props *props = node->props;
  if (!props) return;
  if (!inverse) {
    *x *= 1 + props->stretch_x;
    *y *= 1 + props->stretch_y;
  }
  if (props->liquid.frame.width) liquid_point(&props->liquid, x, y, inverse);
  if (props->bend && props->motion_scale > 0) {
    const double cross = props->vertical ? *x : *y;
    const int at = (int)floor(props->cross_origin + cross * props->motion_scale);
    const double offset = rediwm_bend_offset(props->resolved_bend, at) / props->motion_scale;
    *(props->vertical ? y : x) += inverse ? -offset : offset;
  }
  if (inverse) {
    *x /= 1 + props->stretch_x;
    *y /= 1 + props->stretch_y;
  }
}
bool rediwm_projection_set_liquid(struct rediwm_node *node, const struct rediwm_liquid *flow) {
  struct tree_props *props = tree_props_get(&node->attachments, &node->props);
  if (!props) return false;
  if (flow) {
    if (flow->frame.width <= 0 || flow->frame.height <= 0) return false;
    for (int i = 0; i < 2; i++)
      if (!(fabs(flow->upper[i]) + fabs(flow->bow[i]) <= .2 &&
            fabs(flow->lower[i]) + fabs(flow->bow[i]) <= .2 &&
            flow->lift[i] >= 0 && flow->lift[i] <= .6f)) return false;
  }
  props->liquid = flow ? *flow : (struct rediwm_liquid){0};
  rediwm_node_touch(node);
  return true;
}
bool rediwm_projection_set_tree_motion(struct rediwm_node *node, double sx, double sy,
                                         const float *bend, double pin, double span, bool vertical) {
  if (!(sx >= .8 && sx <= 1.2 && sy >= .015625 && sy <= 1.2 && (!bend || span > 0) &&
        isfinite(pin) && isfinite(span) && span >= 0)) return false;
  if (bend) for (int i = 0; i < REDIWM_CLOTH_SEGMENTS; i++)
    if (!(fabs(bend[i]) <= 64)) return false;
  struct tree_props *props = tree_props_get(&node->attachments, &node->props);
  if (!props) return false;
  if (props->stretch_x == sx - 1 && props->stretch_y == sy - 1 && props->bend == (bend != NULL) &&
      (!bend || !memcmp(props->offsets, bend, sizeof(props->offsets))) &&
      props->pin == pin && props->span == span && props->vertical == vertical) return true;
  props->stretch_x = sx - 1;
  props->stretch_y = sy - 1;
  props->bend = bend != NULL;
  if (bend) memcpy(props->offsets, bend, sizeof(props->offsets));
  props->pin = pin;
  props->span = span;
  props->vertical = vertical;
  rediwm_node_touch(node);
  return true;
}
bool rediwm_projection_set_tree_zoom(struct rediwm_node *node, double scale) { props_changed = false; bool ok = set_tree_zoom(&node->attachments, &node->props, scale); if (props_changed) rediwm_node_touch(node); return ok; }
bool rediwm_projection_set_tree_scale(struct rediwm_node *node, double factor) { props_changed = false; bool ok = set_tree_scale(&node->attachments, &node->props, factor); if (props_changed) rediwm_node_touch(node); return ok; }
bool rediwm_projection_set_tree_clip(struct rediwm_node *node, const struct rediwm_clip_spec *spec) { props_changed = false; bool ok = set_tree_clip(&node->attachments, &node->props, spec); if (props_changed) rediwm_node_touch(node); return ok; }
bool rediwm_projection_set_tree_shadow(struct rediwm_node *node, const struct rediwm_shadow_spec *spec) { props_changed = false; bool ok = set_tree_shadow(&node->attachments, &node->props, spec); if (props_changed) rediwm_node_touch(node); return ok; }
bool rediwm_projection_set_tree_dim(struct rediwm_node *node, float brightness, float saturation) { props_changed = false; bool ok = set_tree_dim(&node->attachments, &node->props, brightness, saturation); if (props_changed) rediwm_node_touch(node); return ok; }
bool rediwm_projection_set_tree_unclipped(struct rediwm_node *node, bool unclipped) { props_changed = false; bool ok = set_tree_unclipped(&node->attachments, &node->props, unclipped); if (props_changed) rediwm_node_touch(node); return ok; }
bool rediwm_projection_set_tree_popup(struct rediwm_node *node, bool popup) {
  struct tree_props *props = popup
      ? tree_props_get(&node->attachments, &node->props)
      : tree_props_find(&node->attachments, &node->props);
  if (!props) return !popup;
  if (props->popup != popup) {
    props->popup = popup;
    rediwm_node_touch(node);
  }
  return true;
}
bool rediwm_projection_set_tree_inert(struct rediwm_node *node, bool inert) { props_changed = false; bool ok = set_tree_inert(&node->attachments, &node->props, inert); if (props_changed) rediwm_node_touch(node); return ok; }

bool rediwm_projection_set_reveal_clip(struct rediwm_node *node, const struct wlr_box *box) {
  if (node->type == REDIWM_NODE_TREE || (box && (box->width < 0 || box->height < 0))) return false;
  struct tree_props *props = node->props;
  if (!box) {
    if (props && props->has_reveal) {
      props->has_reveal = false;
      rediwm_node_touch(node);
    }
    return true;
  }
  if (!props) props = tree_props_get(&node->attachments, &node->props);
  if (!props) return false;
  if (!props->has_reveal || !wlr_box_equal(&props->reveal, box)) {
    props->reveal = *box;
    props->has_reveal = true;
    rediwm_node_touch(node);
  }
  return true;
}

bool rediwm_projection_set_tree_viewport(struct rediwm_node *node, const struct wlr_box *viewport, double scale, double tx, double ty) {
  struct tree_props *props = viewport ? tree_props_get(&node->attachments, &node->props) : node->props;
  if (!props) return viewport == NULL;
  const struct wlr_box box = viewport ? *viewport : (struct wlr_box){0};
  if (!wlr_box_equal(&props->viewport, &box) || (viewport && (props->view.scale != scale ||
      props->view.tx != tx || props->view.ty != ty))) {
    props->view = (struct rediwm_xform){scale, tx, ty};
    props->viewport = box;
    rediwm_node_touch(node);
  }
  return true;
}

bool rediwm_projection_set_tree_output(struct rediwm_node *node, struct rediwm_scene_output *out) {
  struct tree_props *props = out ? tree_props_get(&node->attachments, &node->props) : node->props;
  if (!props) return out == NULL;
  const uint64_t home = out ? out->serial : 0;
  if (props->home_output != home) {
    props->home_output = home;
    rediwm_node_touch(node);
  }
  return true;
}

bool rediwm_projection_set_tree_pane(struct rediwm_node *node, unsigned pane) {
  const bool cover_flow = pane == REDIWM_PANE_CARDS || rediwm_pane_is_card(pane);
  if ((pane > REDIWM_PANE_DESKTOP && !cover_flow) ||
      (node->type != REDIWM_NODE_TREE && pane && pane != REDIWM_PANE_DESKTOP)) return false;
  struct tree_props *props = node->props;
  if (!props && !pane) return true;
  if (props && props->pane == pane) return true;
  if (!props) props = tree_props_get(&node->attachments, &node->props);
  if (!props) return false;
  props->pane = pane;
  rediwm_node_touch(node);
  return true;
}

bool rediwm_projection_set_tree_card(struct rediwm_node *node, int card) {
  if (card >= REDIWM_CARDS_MAX) return false;
  return rediwm_projection_set_tree_pane(node, card < 0 ? REDIWM_PANE_CARDS : REDIWM_PANE_CARD + (unsigned)card);
}
