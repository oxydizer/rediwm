#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
export WLR_RENDER_DRM_DEVICE="${WLR_RENDER_DRM_DEVICE:-/dev/dri/renderD128}"
exec python3 tests/taskbar_backdrop_perf.py --renderer vulkan --quick --build --out "zig-out/test-artifacts/bc5-vulkan-quick-$(date +%Y%m%d-%H%M%S)" "$@"
