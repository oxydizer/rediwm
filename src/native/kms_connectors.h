#pragma once

#include <xf86drmMode.h>
#include "output.h"

struct desktop_host;
struct desktop_output_info;
// Every connected output, those switched off in the settings included.
struct kms_inventory {
  size_t count;
  struct desktop_output_info *outputs; // MAX_HEADS
  void *refusals; // native_kms_refusals.zig, or NULL
};
struct kms_path {
  uint32_t connector, crtc, crtc_index;
  float hdr_white;
  uint8_t vrr; /* as monitor_settings has it */
  drmModeModeInfo timing;
  struct output_mode mode;
};

int kms_discover(int fd, bool require_idle, const struct desktop_host *, struct kms_path paths[MAX_HEADS], struct kms_inventory *);
int kms_discover_managed(int fd, const struct desktop_host *, struct kms_path paths[MAX_HEADS], struct kms_inventory *);
