#pragma once
#include "server.h"
#include <sys/types.h>

enum { DMA_PLANES = 4 };
struct dma_layout {
  int width, height;
  uint32_t format;
  uint64_t modifier;
  unsigned planes;
  int fd[DMA_PLANES];
  uint32_t offset[DMA_PLANES], stride[DMA_PLANES];
};

// Named at file scope so that the Zig translation keeps their plain names.
struct dma_buffer;
struct timeline_wait;
struct gpu_image;
struct dma_formats;
struct gbm_bo;

// An attachment outlives the client's proxy. Only SHM images cache a GL
// name directly. Imported storage belongs to the shared GPU image.
struct texture {
  unsigned name;
  struct dma_buffer *buffer;
  struct gpu_image *image;
  struct timeline_wait *wait;
  bool inverted, copied, uploaded;
  bool rendered; /* drawn by the renderer; the image's own pixels are blank */
  // A pending upload owns exactly one immutable, already uploaded source.
  // Never transfer the source's GL name to the new image.
  pixman_image_t *upload_source;
  struct rediwm_snap upload_patch;
  void *upload_context;
  uint64_t uploaded_bytes, gpu_copy_bytes;
  bool partial_upload, partial_proof, partial_proof_failed;
  // Unique image revision, not a surface pointer or reusable buffer ID.
  uint64_t retire_serial, retire_context_epoch, retire_ancestors[4];
  struct rediwm_snap retire_deltas[4];
  int retire_width, retire_height;
  uint32_t retire_format;
  bool retire_pending, retire_requested;
};

struct dma_formats *dma_start(struct server *, struct graphics *);
bool dma_publish(struct server *, int target, int fence);
// The caller supplies the imported images actually sampled by this pass.
// Takes ownership of the fence, including on failure.
bool dma_publish_sampled(struct server *, int target, int fence,
                         pixman_image_t *const *images, size_t count);
// The same for a pass into a private texture: nothing is published, so no
// target gets the fence and no frame waits for it.
bool dma_hold_sampled(struct server *, int fence, pixman_image_t *const *images, size_t count);
void dma_finish(struct dma_formats *);
bool dma_offer(struct dma_formats *, uint32_t format, uint64_t modifier);
struct dma_format {
  uint32_t format;
  uint64_t modifier;
};
// Preferred scanout layouts, from all that a known live primary plane shows.
void dma_scanout_offer(struct server *, unsigned head, dev_t device,
                       const struct dma_format *plane, size_t count);
void dma_scanout_remove(struct server *, unsigned head);
void dma_scanout_clear(struct server *);
void dma_scanout_refresh(struct server *);
const char *dma_node(struct dma_formats *);
bool dma_resource(struct wl_resource *);
bool dma_capture_device(struct graphics *, dev_t *);
struct gpu_image *dma_capture_target(struct graphics *, struct wl_resource *, int width, int height);
pixman_image_t *dma_acquire(struct wl_client *, struct surface *);
const struct dma_layout *dma_scanout(pixman_image_t *);
bool dma_export(struct gbm_bo *, struct dma_layout *);
void dma_close(struct dma_layout *);

// Implemented by the selected renderer. A target is writable, a client
// image is sample-only and must never be used as an output attachment.
struct dma_formats *gpu_formats(struct graphics *);
const char *gpu_enumerate(struct graphics *, struct dma_formats *);
struct gpu_image *gpu_import(struct graphics *, const struct dma_layout *, bool target);
void gpu_drop(struct gpu_image *);
bool gpu_materialize(pixman_image_t *);
bool gpu_render(struct server *, struct gpu_image *, unsigned head, struct rediwm_snap repair, float hdr_white);
