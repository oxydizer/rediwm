#pragma once
#include "server.h"

struct timeline_wait;
struct timeline_manager *timeline_start(struct server *server, const char *node);
void timeline_finish(struct timeline_manager *manager);
bool timeline_validate(struct surface *surface);
bool timeline_attach(struct surface *surface, struct timeline_wait **wait);
void timeline_release(struct timeline_wait *wait);
