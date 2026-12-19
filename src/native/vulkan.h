#pragma once
#include "server.h"

struct graphics *vulkan_start(void);
bool vulkan_frame(struct server *server);
void vulkan_finish(struct graphics *graphics);
