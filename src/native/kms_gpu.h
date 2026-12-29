#pragma once
#include "direct_input.h"
#include "kms_connectors.h"

struct kms_gpu;
struct kms_overlay_buffer;
struct kms_overlay_buffer *kms_overlay_create_live(struct kms_gpu *, unsigned width, unsigned height, uint32_t plane);
bool kms_gpu_overlay_experiment(struct kms_gpu *);
void kms_gpu_overlay_refused(struct kms_gpu *);
uint64_t kms_overlay_modifier(struct kms_overlay_buffer *);
bool kms_overlay_modifier_matches(struct kms_gpu *, struct kms_overlay_buffer *);
bool kms_overlay_validate_modifier(struct kms_gpu *, struct kms_overlay_buffer *, struct surface *, struct rediwm_snap, unsigned slot);
struct kms_overlay_buffer *kms_overlay_create(struct kms_gpu *, unsigned width, unsigned height);
bool kms_overlay_render(struct kms_gpu *, struct kms_overlay_buffer *, struct surface *, struct rediwm_snap);
bool kms_overlay_render_live(struct kms_gpu *, struct kms_overlay_buffer *, struct surface *, struct rediwm_snap);
// Opt-in bounded qualification only: compare the actual cropped linear BO
// against an exact-size render of the same unculled group.
bool kms_overlay_validate_crop(struct kms_gpu *, struct kms_overlay_buffer *, struct surface *, struct rediwm_snap);
bool kms_overlay_render_padded(struct kms_gpu *, struct kms_overlay_buffer *, struct surface *, struct rediwm_snap);
bool kms_overlay_validate_padded(struct kms_gpu *, struct kms_overlay_buffer *, struct surface *, struct rediwm_snap);
uint32_t kms_overlay_background(struct kms_gpu *, unsigned slot, struct surface *);
uint32_t kms_overlay_background_area(struct kms_gpu *, unsigned slot, struct surface *, struct rediwm_snap, bool proof);
uint32_t kms_overlay_fb(struct kms_overlay_buffer *);
int kms_overlay_probe_fd(struct kms_overlay_buffer *);
void kms_overlay_destroy(struct kms_gpu *, struct kms_overlay_buffer *);
struct kms_gpu *kms_gpu_create(struct server *, int fd, const struct kms_path *, unsigned head);
void kms_gpu_destroy(struct kms_gpu *);
bool kms_gpu_start_primary_modifier(struct kms_gpu *, const struct kms_path *, unsigned active_slot, const struct direct_cursor *);
bool kms_gpu_primary_experiment(struct kms_gpu *);
bool kms_gpu_primary_fallback(struct kms_gpu *);
bool kms_gpu_primary_presented(struct kms_gpu *, unsigned slot);
bool kms_gpu_probe_modifiers(struct kms_gpu *, const struct kms_path *, unsigned active_slot);
bool kms_cursor_update(struct kms_gpu *, const struct direct_cursor *);
// Position-only: never allocate, upload, hide, or replace a cursor buffer.
bool kms_cursor_move_only(struct kms_gpu *, const struct direct_cursor *);
bool kms_cursor_hide(struct kms_gpu *);
uint32_t kms_client_frame(struct kms_gpu *, unsigned slot);
// Bounded diagnostic only. All fields are zero until that stage is reached.
struct kms_scanout_admission {
  uint32_t reason, draws_at_least, pixel_format, drm_format;
  uint64_t modifier;
};
uint32_t kms_client_frame_diagnose(struct kms_gpu *, unsigned slot, struct kms_scanout_admission *);
uint32_t kms_gpu_frame(struct kms_gpu *, unsigned slot, const struct direct_cursor *);
uint32_t kms_gpu_repair_frame(struct kms_gpu *, unsigned slot, const struct direct_cursor *, struct rediwm_snap damage);
void kms_gpu_invalidate_repair(struct kms_gpu *);
void kms_gpu_release(struct kms_gpu *, unsigned slot);
struct gpu_image *kms_gpu_capture_image(struct kms_gpu *, unsigned slot);
// Optional diagnostic: caller owns the exported single-plane DMA-BUF fd.
int kms_gpu_probe_fd(struct kms_gpu *, unsigned slot);
