# Paint hardware UI qualification

The standard CI package build runs Paint's full CPU-side ReleaseSafe tests,
including native rendering, application actions, history, layers and project
and image codecs. It also verifies the installed executable's help entry point.
The two compositor-driven tests below require Classic with a readable,
writable real DRM render node. Classic does not offer a Pixman backend, and
Clint's private test IPC does not yet implement the client-tree queries these
tests use. A simulated KMS pass is not a substitute.

Run the following from a clean checkout of the exact candidate, using the
matching compiled Classic compositor and Paint client. No installation or
session change is required. Do not run as root.

```bash
set -euo pipefail
test -x zig-out/bin/rediwm
test -x zig-out/bin/rediwm-paint
node=${WLR_RENDER_DRM_DEVICE:-/dev/dri/renderD128}
test -c "$node" && test -r "$node" && test -w "$node"
export WLR_RENDER_DRM_DEVICE="$node"
export REDIWM_TEST_BACKEND=classic REDIWM_TEST_RENDERER=gles2
export REDIWM_TEST_SCALE=1.25
export REDIWM_TEST_BINARY="$PWD/zig-out/bin/rediwm"
export REDIWM_TEST_PAINT="$PWD/zig-out/bin/rediwm-paint"
for fixture in paint paint_v2; do
  timeout -k 10s 180s python3 "tests/$fixture.py"
done
```

Both tests must report PASS. They drive the real application via supported
Classic inspection and pointer/keyboard IPC, covering drawing alignment,
actual PNG round trips, document tabs, layers, dialogs, and dirty close.
Both failures print the bounded fixture log tail before cleanup.
