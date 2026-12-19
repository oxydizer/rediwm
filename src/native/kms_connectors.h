#pragma once

#include <xf86drmMode.h>
#include "output.h"

struct kms_path {
  uint32_t connector, crtc;
  drmModeModeInfo timing;
  struct output_mode mode;
};

unsigned kms_discover(int fd, struct kms_path paths[MAX_HEADS]);
