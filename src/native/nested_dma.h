#pragma once
#include "server.h"

struct nested_dma;
struct nested_dma *nested_dma_bind(struct wl_registry *registry, uint32_t name);
struct wl_buffer *nested_dma_draw(struct nested_dma *output, struct server *server);
void nested_dma_cancel(struct nested_dma *, struct wl_buffer *);
void nested_dma_finish(struct nested_dma *output);
