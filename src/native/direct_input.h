#pragma once
#include "server.h"

struct direct_input;
struct libseat;
struct direct_input *direct_input_start(struct server *, struct libseat *);
void direct_input_stop(struct direct_input *);
bool direct_input_cursor(struct direct_input *, const struct output_head *, struct surface *window, pixman_image_t *target);
