#pragma once
#include "server.h"

struct graphics *gles_start(struct server *server);
bool gles_frame(struct server *server);
struct gpu_image;
bool gles_capture_copy(struct server *, struct gpu_image *source, struct gpu_image *target,
                       pixman_image_t *cursor, struct rediwm_snap cursor_box, int width, int height);
void gles_finish(struct graphics *graphics);
