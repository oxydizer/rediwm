#pragma once
#include "server.h"

struct graphics *vulkan_start(struct server *);
bool vulkan_frame(struct server *server);
void vulkan_finish(struct graphics *graphics);
