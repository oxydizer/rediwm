#pragma once
#include "protocols.h"
// Declare the parent objects before the seat structures that name them.
#include "pointer-constraints-client.h"
#include "pointer-constraints-server.h"
#include "pointer-warp-client.h"
#include "pointer-warp-server.h"
#include "relative-pointer-client.h"
#include "relative-pointer-server.h"
#include "seat_internal.h"
#include "xdg-activation-server.h"
#include "ext-idle-notify-server.h"
#include "idle-inhibit-server.h"
#include "cursor-shape-server.h"
#include "cursor-shape-client.h"
#include "text-input-client.h"
#include "text-input-server.h"
#include "primary-selection-server.h"
#include "drag.h"
#ifdef REDIWM_NATIVE_KMS
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include <drm_fourcc.h>
#include <xf86drm.h>
#include <libinput.h>
#include <libseat.h>
#include <libudev.h>
#include <xkbcommon/xkbcommon.h>
#include "direct_input.h"
#include "direct_motion.h"
#include "direct_pointer.h"
#include "direct_touch.h"
#include "kms_connectors.h"
#ifdef REDIWM_NATIVE_GPU
#include <gbm.h>
#include "kms_gpu.h"
#include "kms_hdr.h"
// The token-pasting macro has no direct Zig translation.
static const uint64_t NATIVE_MOD_INVALID = DRM_FORMAT_MOD_INVALID;
#endif
#endif
