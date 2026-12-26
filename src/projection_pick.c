#include "projection_internal.h"
#include <wlr/types/wlr_output_layout.h>

// Preserve layout order for overlapping outputs. A disabled connector may
// still have a layout box covering an enabled one.
static struct rediwm_scene_output *pick_output(struct rediwm_scene_outputs *outputs, double px, double py) {
  if (!outputs->layout) return NULL;
  struct wlr_output_layout_output *lo;
  wl_list_for_each(lo, &outputs->layout->outputs, link) {
    if (!lo->output->enabled) continue;
    struct wlr_box box = {.x = lo->x, .y = lo->y};
    wlr_output_effective_resolution(lo->output, &box.width, &box.height);
    if (!wlr_box_contains_point(&box, px, py)) continue;
    struct rediwm_scene_output *out = rediwm_scene_outputs_get(outputs, lo->output);
    if (out) return out;
  }
  return NULL;
}

// ---- Hit testing (stage 6 of docs/plans/scene-graph.md) --------------------------
// The topmost node at a layout point, from the graph: the items from the top of the
// paint order down, each tested at the pixels it covers once rounded, then against
// the window's shape and the node's own input rule.
// `only` restricts the pick to the leaves of one top-level subtree.
static bool pick_leaf(struct rediwm_projection *p, const struct group *only,
                 double lx, double ly, struct rediwm_hit *hit) {

  bool checked_output = false;
  struct rediwm_scene_output *picked_output = NULL;
  for (struct wl_list *gl = p->paint.prev; gl != &p->paint; gl = gl->prev) {
    struct group *g = wl_container_of(gl, g, paint);
    if (!g->enabled || (only && g != only)) continue;
    double gx = lx, gy = ly;
    // Cover-flow cards and their shade take no input: the switcher hit-tests
    // its cards itself.
    if (g->pane == REDIWM_PANE_CARDS || rediwm_pane_is_card(g->pane)) continue;
    if (g->pane == REDIWM_PANE_DESKTOP) {
      if (!checked_output) {
        picked_output = pick_output(p->outputs, floor(lx), floor(ly));
        checked_output = true;
      }
      if (picked_output &&
          wlr_box_contains_point(&picked_output->panorama.source, lx, ly) &&
          !rediwm_pane_unproject(&picked_output->panorama, REDIWM_PANE_CENTER, &gx, &gy))
        continue;
    } else if (rediwm_pane_is_view(g->pane)) {
      struct rediwm_scene_output *out;
      bool found = false;
      wl_list_for_each(out, &p->outputs->outputs, link) {
        if (out->serial != g->home_output || !out->panorama.source.width) continue;
        found = rediwm_pane_unproject(&out->panorama, g->pane, &gx, &gy);
        break;
      }
      if (!found) continue;
    }
    const double px = floor(gx), py = floor(gy);
    if (g->has_pick_bounds && (g->pick_bounds.width <= 0 || px < g->pick_bounds.x ||
        px >= g->pick_bounds.x + g->pick_bounds.width || py < g->pick_bounds.y ||
        py >= g->pick_bounds.y + g->pick_bounds.height))
      continue;
    for (struct wl_list *ll = g->items.prev; ll != &g->items; ll = ll->prev) {
      struct leaf *l = wl_container_of(ll, l, paint);
      const struct rediwm_item *item = &l->item;
      // An effect takes no input, and a leaf with no pixels once rounded is not shown.
      if (!item->enabled || item->kind == REDIWM_ITEM_EFFECT || item->kind == REDIWM_ITEM_RIBBON || l->inert) continue;
      if (item->home_output) {
        if (!checked_output) {
          picked_output = pick_output(p->outputs, floor(lx), floor(ly));
          checked_output = true;
        }
        if (!picked_output || item->home_output != picked_output->serial) continue;
      }
      struct rediwm_buffer *buffer = l->source->type == REDIWM_NODE_BUFFER
          ? rediwm_buffer_from_node(l->own) : NULL;
      double x, y;
      if (!rediwm_item_local(item, rediwm_edges_snap(item->edges), buffer, gx, gy, false, &x, &y)) continue;
      *hit = (struct rediwm_hit){.own = l->own, .x = x, .y = y};
      return true;
    }
  }
  return false;
}
bool rediwm_projection_node_at(struct rediwm_projection *p, double lx, double ly,
                               struct rediwm_hit *hit) {
  return pick_leaf(p, NULL, lx, ly, hit);
}
// The topmost leaf of one top-level subtree of a layer (a window's frame tree) at a
// point, whatever lies above it.
bool rediwm_projection_node_at_in(struct rediwm_projection *p, struct rediwm_node *subtree,
                                  double lx, double ly, struct rediwm_hit *hit) {
  struct rediwm_attachment *addon = rediwm_attachment_find(&subtree->attachments, p, &projection_group_source_impl);
  struct group *g;
  if (!addon) return false;
  g = wl_container_of(addon, g, source_lookup);
  return pick_leaf(p, g, lx, ly, hit);
}
