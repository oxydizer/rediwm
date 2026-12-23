#pragma once
#include "server.h"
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
#include "dmabuf.h"
#endif
