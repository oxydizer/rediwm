# Private classic capture qualification

From the stacked checkout on an isolated x86_64 Linux test machine, build
with `nix build --no-link .#classic-capture-fixture`. Run as a non-root
test user with access to a DRM render node.

```sh
nix run .#classic-capture-fixture -- /dev/dri/renderD128
```

Only this opt-in package instruments a scratch copy. The ordinary compositor
and session have no trigger. The runner starts with an empty environment,
private home and runtime directories, two headless GLES outputs and no
session startup or login. It does not take a password or start a provider.
The outer timeout can only fail the run.

A successful run requires all of the following.

* The existing Server entry closes admission once. A real v1 screencopy
  request is pending before closure. The recorder uses a separate private
  Wayland endpoint with its normal disconnect listener. The pending frame,
  recorder endpoint, preview hover, IPC frame wait and queued screenshot
  must be gone before creating the checkerboard.
* A second synthetic job reaches the real worker before inhibition. Its
  encoded data must reach the raw callback and be removed before publication.
  The IPC peer must receive exactly three constant errors for the wait and
  two screenshots. Inspection, IPC and screenshot admission stay blocked.
* Two distinct output IDs must each complete a scene commit and report
  successful presentation of that exact commit sequence with the pattern
  attached, then with the masked panel and after removal. The worker pool
  must drain. The fixture exits with the server fence still closed.
* Each masked commit must have a readable scale-one ARGB8888 tile at the
  output origin. The fixture compares all 4096 pixels of the actual buffer
  about to be submitted with the opaque four-dot panel. Retirement requires
  two matching clean presents, both sensitive panel destruction callbacks,
  and solid black at every pixel of both replacement tiles. Only then may
  those two clean copies reach the screenshot PNG encoder. Each PNG must
  equal the clean reference. No display copy is saved.

On GLES the node drops its CPU buffer lock when the upload succeeds.
The destroy notification runs inside `base.finish()`, before the sensitive
storage is cleared. The disposable build checks the entire allocation
immediately after the wipe and before free. It holds no extra producer
reference. After both masked presents each live node must instead own a
distinct texture on the expected renderer, with no retained CPU buffer or
shared upload reference.

The fixture waits for submitted GL work with `glFinish` in the scene
renderer’s checked EGL context before detaching. It then requires both
node destruction signals and matching returns from `wlr_texture_destroy`
during that detach. After both clean replacement presents it waits again
and checks the closed capture fence. Keep the `masked-gles-complete` and
`clean-gles-complete` diagnostics. These waits apply only in this isolated
fixture. They cannot prove erasure of driver allocations, retirement on
other contexts or hardware scanout.

Retain all three sets of output IDs and commit sequences, the
`CLASSIC_MASK_OK shown=2 clean=2 released=2` line, the final
`CLASSIC_FENCE_OK blocked=true heads=2 rejected=2` line and a zero exit.
A missing line, missing device or timeout is never a pass.

## Limits

Run `zig build test-classic-prompt-capture` separately for CPU raster and
worker coverage without DRM. The picker and IPC must be refused during
the mask. A test-only local fence reopens after checking every CPU pixel
is clean. The worker PNG must match its pre-mask baseline.

Headless readback checks submitted pixels and matching backend events. This does not verify
scanout pixels, compositor overlays or GPU retirement. The pending
screencopy has no destination buffer. The recorder has no encoder child.
The preview is a pending hover and inspection tests new admission only.
No pre-existing snapshot chunks, live thumbnail, disk publication, SDR
copy, image-copy stream or focus/lock/hotplug cancellation is qualified.
Exercise those separately before considering production admission or
reopening. The ordinary worker-only test does not run this compositor.
