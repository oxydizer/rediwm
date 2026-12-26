#pragma once
#include <stdbool.h>
#include <stdint.h>

struct server;
struct wl_resource;

bool capture_init(struct server *);
void capture_sync(struct server *);
bool capture_requested(struct server *, unsigned head);
bool capture_needs_cpu(struct server *, unsigned head);
bool capture_needs_gpu(struct server *, unsigned head);
struct gpu_image;
uint64_t capture_submit_gpu(struct server *, unsigned head, struct gpu_image *,
                            pixman_image_t *cursor, struct rediwm_snap cursor_box);
uint64_t capture_submit(struct server *, unsigned head);
void capture_presented(struct server *, uint64_t ticket, uint32_t hi, uint32_t lo, uint32_t ns);
void capture_discarded(struct server *, uint64_t ticket);
uint64_t foreign_handle_id(struct wl_resource *);
