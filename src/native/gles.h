#pragma once
#include "server.h"

struct graphics *gles_start(struct server *server);
bool gles_frame(struct server *server);
struct gpu_image;
bool gles_capture_copy(struct server *, struct gpu_image *source, struct gpu_image *target,
                       pixman_image_t *cursor, struct rediwm_snap cursor_box, int width, int height);
// Render only the window group into an ARGB target, retaining alpha.
bool gles_window_overlay(struct server *, struct surface *, struct gpu_image *, struct rediwm_snap);
bool gles_window_overlay_zero_padding(struct server *, struct surface *, struct gpu_image *, struct rediwm_snap, bool wait);
bool gles_window_overlay_live(struct server *, struct surface *, struct gpu_image *, struct rediwm_snap);
bool gles_window_overlay_padded(struct server *, struct surface *, struct gpu_image *, struct rediwm_snap, bool wait);
bool gles_overlay_background(struct server *, struct surface *, struct gpu_image *, unsigned head);
bool gles_overlay_background_area(struct server *, struct surface *, struct gpu_image *, unsigned head, struct rediwm_snap);
// Private proof: read the completed RGB target while it is still off screen.
bool gles_probe_tiled_pattern(struct server *, struct gpu_image *);
bool gles_read_target(struct server *, struct gpu_image *, pixman_image_t *);
// Private resize benchmark; no queries in the normal render path.
bool gles_resize_timer_start(struct server *);
void gles_resize_timer_stop(struct server *);
bool gpu_backdrops(const struct graphics *);
void gles_finish(struct graphics *graphics);
