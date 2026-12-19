#pragma once
#include "server.h"

struct graphics *gles_start(struct server *server);
bool gles_frame(struct server *server);
void gles_finish(struct graphics *graphics);
