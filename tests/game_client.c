// A fullscreen game, for wlr_protocols_client.c. Each line from stdin is one
// commit: "frame" a new picture, "async" and "vsync" one with that hint. It
// prints "shown N flags" once the picture is on the display, where flags are
// those of wp_presentation: 1 is a frame that waited for the refresh.
#include "presentation-time-client-protocol.h"
static struct wp_presentation *presentation;
static bool game_shown;
static int game_frames;

static void game_sync(void *d, struct wp_presentation_feedback *f, struct wl_output *o) { (void)d; (void)f; (void)o; }
static void game_presented(void *d, struct wp_presentation_feedback *f, uint32_t hi, uint32_t lo, uint32_t ns,
                           uint32_t refresh, uint32_t seq_hi, uint32_t seq_lo, uint32_t flags) {
  (void)d; (void)hi; (void)lo; (void)ns; (void)refresh; (void)seq_hi; (void)seq_lo;
  printf("shown %d %u\n", game_frames, flags & WP_PRESENTATION_FEEDBACK_KIND_VSYNC);
  fflush(stdout);
  wp_presentation_feedback_destroy(f);
  game_shown = true;
}
static void game_discarded(void *d, struct wp_presentation_feedback *f) {
  (void)d; (void)f; fprintf(stderr, "game frame discarded\n"); abort();
}
static const struct wp_presentation_feedback_listener game_feedback = {game_sync, game_presented, game_discarded};

static bool bind_game(struct wl_registry *r, uint32_t name, const char *iface) {
  if (!strcmp(iface, "wp_presentation")) presentation = wl_registry_bind(r, name, &wp_presentation_interface, 1);
  else if (!strcmp(iface, "wp_tearing_control_manager_v1")) tearing_manager = wl_registry_bind(r, name, &wp_tearing_control_manager_v1_interface, 1);
  else if (!strcmp(iface, "wp_content_type_manager_v1")) content_manager = wl_registry_bind(r, name, &wp_content_type_manager_v1_interface, 1);
  else return false;
  return true;
}

static int run_game(void) {
  assert(xdg && presentation && tearing_manager && content_manager);
  struct wl_surface *surface = wl_compositor_create_surface(compositor);
  struct xdg_surface *xs = xdg_wm_base_get_xdg_surface(xdg, surface);
  xdg_surface_add_listener(xs, &surface_listener, NULL);
  struct xdg_toplevel *top = xdg_surface_get_toplevel(xs);
  xdg_toplevel_add_listener(top, &top_listener, NULL);
  xdg_toplevel_set_app_id(top, "rediwm.game");
  xdg_toplevel_set_fullscreen(top, NULL);
  struct wp_content_type_v1 *content = wp_content_type_manager_v1_get_surface_content_type(content_manager, surface);
  wp_content_type_v1_set_content_type(content, WP_CONTENT_TYPE_V1_TYPE_GAME);
  struct wp_tearing_control_v1 *tearing = wp_tearing_control_manager_v1_get_tearing_control(tearing_manager, surface);
  wl_surface_commit(surface);
  dispatch_until(&configured);
  assert(hdr_width > 0 && hdr_height > 0);
  struct wl_buffer *buffers[2];
  for (int i = 0; i < 2; i++)
    buffers[i] = create_buffer(WL_SHM_FORMAT_XRGB8888, hdr_width, hdr_height, hdr_width * 4, i ? 0xff225588 : 0xff885522, NULL);
  char line[80] = "frame\n";
  do {
    if (!strcmp(line, "async\n") || !strcmp(line, "vsync\n"))
      wp_tearing_control_v1_set_presentation_hint(tearing, line[0] == 'a' ? WP_TEARING_CONTROL_V1_PRESENTATION_HINT_ASYNC
                                                                          : WP_TEARING_CONTROL_V1_PRESENTATION_HINT_VSYNC);
    else if (!strcmp(line, "window\n")) xdg_toplevel_unset_fullscreen(top);
    else if (strcmp(line, "frame\n")) break;
    game_frames++;
    game_shown = false;
    wp_presentation_feedback_add_listener(wp_presentation_feedback(presentation, surface), &game_feedback, NULL);
    wl_surface_attach(surface, buffers[game_frames % 2], 0, 0);
    wl_surface_damage(surface, 0, 0, hdr_width, hdr_height);
    wl_surface_commit(surface);
    dispatch_until(&game_shown);
  } while (fgets(line, sizeof line, stdin));
  wl_display_disconnect(display);
  return 0;
}
