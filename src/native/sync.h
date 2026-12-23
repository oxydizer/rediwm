#pragma once
#include "server.h"

// Implemented in native_timeline.zig. Checks the points a commit relies on.
bool timeline_validate(struct surface *surface);
