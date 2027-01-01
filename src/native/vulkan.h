#pragma once
#include "server.h"

struct graphics *vulkan_start(struct server *);
bool vulkan_frame(struct server *server);
bool gpu_backdrops(const struct graphics *);
void vulkan_finish(struct graphics *graphics);
