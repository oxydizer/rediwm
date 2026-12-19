#pragma once
#include "server.h"

struct graphics *gles_start(struct server *server);
struct dma_formats *gles_formats(struct graphics *graphics);
bool gles_target_frame(struct server *server, unsigned texture, struct rediwm_snap repair);
bool gles_frame(struct server *server);
void gles_finish(struct graphics *graphics);
