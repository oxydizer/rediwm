#pragma once
#include "direct_input.h"
#include "kms_connectors.h"

struct kms_gpu;
struct kms_gpu *kms_gpu_create(struct server *, int fd, const struct kms_path *, unsigned head);
void kms_gpu_destroy(struct kms_gpu *);
bool kms_cursor_update(struct kms_gpu *, const struct direct_cursor *);
// Position-only: never allocate, upload, hide, or replace a cursor buffer.
bool kms_cursor_move_only(struct kms_gpu *, const struct direct_cursor *);
bool kms_cursor_hide(struct kms_gpu *);
uint32_t kms_client_frame(struct kms_gpu *, unsigned slot);
uint32_t kms_gpu_frame(struct kms_gpu *, unsigned slot, const struct direct_cursor *);
void kms_gpu_release(struct kms_gpu *, unsigned slot);
struct gpu_image *kms_gpu_capture_image(struct kms_gpu *, unsigned slot);
// Optional diagnostic: caller owns the exported single-plane DMA-BUF fd.
int kms_gpu_probe_fd(struct kms_gpu *, unsigned slot);
