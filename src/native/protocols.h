#pragma once
#include "server.h"
#include "capture-copy-server.h"
#include "capture-source-server.h"
#include "color-management-server.h"
#include "single-pixel-buffer-server.h"
#include "alpha-modifier-server.h"
#include "../surface_transform.h"
#include "viewporter-server.h"
#include <time.h>
#include "fifo-server.h"
#include "commit-timing-server.h"
#include "presentation-protocol-server.h"
#include "fractional-scale-server.h"
#include "xdg-output-server.h"
#include "ext-foreign-list-server.h"
#include "xdg-server.h"
#include "xdg-dialog-server.h"
#ifdef REDIWM_NATIVE_GPU
#include <drm_fourcc.h>
#include <gbm.h>
#include <xf86drm.h>
#include "dmabuf.h"
#include "linux-dmabuf-server.h"
#include "sync.h"
#include "syncobj-server.h"
// The token-pasting macros have no direct Zig translation.
static const uint64_t NATIVE_MOD_INVALID = DRM_FORMAT_MOD_INVALID, NATIVE_MOD_LINEAR = DRM_FORMAT_MOD_LINEAR;
#endif
#include "desktop.h"
#include "session-lock-server.h"
#include "security-context-server.h"
#include <stdlib.h>
#include <sys/socket.h>
#include <sys/stat.h>
#ifdef REDIWM_NATIVE_GLES
#include "gles.h"
#elif defined(REDIWM_NATIVE_VULKAN)
#include "vulkan.h"
#endif
#include <poll.h>
#include <fcntl.h>
#include <errno.h>
#include "layer-shell-server.h"
