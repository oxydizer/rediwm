#pragma once
#include "protocols.h"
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
#include <string.h>
#include <libinput.h>
#include "direct_pointer.h"
#include "direct_touch.h"
#endif
