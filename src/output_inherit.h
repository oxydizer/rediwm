#ifndef REDIWM_OUTPUT_INHERIT_H
#define REDIWM_OUTPUT_INHERIT_H

#include <stdint.h>

struct wlr_buffer;
struct wlr_output;

// The frame on the output's CRTC that another DRM master left there, as a
// dmabuf buffer (one reference, the caller's), or NULL: no lit CRTC, not
// the DRM master, or the export failed.
struct wlr_buffer *rediwm_output_inherit_frame(struct wlr_output *output);

// That buffer's DRM fourcc, or 0.
uint32_t rediwm_output_inherited_format(struct wlr_buffer *buffer);

#endif
