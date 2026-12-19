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
      if (item->viewport.width && !wlr_box_contains_point(&item->viewport, gx, gy)) continue;
      const struct rediwm_bend bend = item->content.bend;
      const int offset = rediwm_bend_offset(bend, (int)floor(bend.vertical ? gx : gy));
      const struct rediwm_liquid *flow = &item->content.liquid;
      double local_x = gx - (bend.vertical ? 0 : offset);
      double local_y = gy - (bend.vertical ? offset : 0);
      if (flow->frame.width) {
        local_x -= flow->frame.x;
        local_y -= flow->frame.y;
        liquid_point(flow, &local_x, &local_y, true);
        local_x += flow->frame.x;
        local_y += flow->frame.y;
      }
      const double px = floor(local_x), py = floor(local_y);
      const struct rediwm_snap s = rediwm_edges_snap(item->edges);
      if (s.width <= 0 || s.height <= 0 || px < s.x || px >= s.x + s.width || py < s.y ||
          py >= s.y + s.height)
        continue;
      if (item->has_reveal) {
        const struct rediwm_snap reveal = rediwm_edges_snap(item->reveal);
        if (reveal.width <= 0 || reveal.height <= 0 ||
            px < reveal.x || px >= reveal.x + reveal.width ||
            py < reveal.y || py >= reveal.y + reveal.height) continue;
      }
      if (item->home_output) {
        if (!checked_output) {
          picked_output = pick_output(p->outputs, floor(lx), floor(ly));
          checked_output = true;
        }
        if (!picked_output || item->home_output != picked_output->serial) continue;
      }
      double x = local_x - s.x, y = local_y - s.y;
      if (l->source->type == REDIWM_NODE_BUFFER) {
        x *= (double)item->width / s.width;
        y *= (double)item->height / s.height;
        // A window's rounded corners are transparent: a point the shape cuts away
        // goes to what is below. The point is in source units; the shape is in
        // layout space.
        if (item->clip && item->width > 0 && item->height > 0) {
          const struct rediwm_edges *e = &item->edges;
          const double cx = e->x1 + x * (e->x2 - e->x1) / item->width;
          const double cy = e->y1 + y * (e->y2 - e->y1) / item->height;
          if (rediwm_clip_distance(item->clip, cx, cy) > 0) continue;
        }
        struct rediwm_buffer *own = rediwm_buffer_from_node(l->own);
        if (own->point_accepts_input && !own->point_accepts_input(own, &x, &y)) continue;
      }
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
