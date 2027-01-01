#pragma once
#include "protocols.h"
// Declare the parent objects before the seat structures that name them.
#include "pointer-constraints-client.h"
#include "pointer-constraints-server.h"
#include "pointer-warp-client.h"
#include "pointer-warp-server.h"
#include "relative-pointer-client.h"
#include "relative-pointer-server.h"
#include "pointer-gestures-server.h"
#include "seat_internal.h"
#include "xdg-activation-server.h"
#include "ext-idle-notify-server.h"
#include "idle-inhibit-server.h"
#include "shortcuts-inhibit-server.h"
#include "cursor-shape-server.h"
#include "cursor-shape-client.h"
#include "text-input-client.h"
#include "text-input-server.h"
#include "input-method-server.h"
#include "virtual-keyboard-server.h"
#include "output-management-server.h"
#include "virtual-pointer-server.h"
#include <sys/stat.h>
#include <unistd.h>
#include "primary-selection-server.h"
#include "ext-data-control-server.h"
#include "drag.h"
#include "xdg-client.h"
#include "viewporter-client.h"
#include "fractional-scale-client.h"
#include "presentation-protocol-client.h"
#ifdef REDIWM_NATIVE_GPU
#include <gbm.h>
#include "linux-dmabuf-client.h"
#endif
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
#if defined(REDIWM_NATIVE_VULKAN) && defined(__linux__)
#include <sys/sysmacros.h>
#endif
#include <libinput.h>
#include <poll.h>
#include <libseat.h>
#include <libudev.h>
#include <xkbcommon/xkbcommon.h>
#include "direct_input.h"
#include "direct_motion.h"
#include "direct_pointer.h"
#include "direct_touch.h"
#include "kms_connectors.h"
#ifdef REDIWM_NATIVE_GPU
#include "kms_gpu.h"
#include "kms_hdr.h"
#endif
#endif
