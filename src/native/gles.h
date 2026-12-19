#pragma once
#include "server.h"

struct graphics *gles_start(void);
bool gles_frame(struct server *server);
void gles_finish(struct graphics *graphics);
