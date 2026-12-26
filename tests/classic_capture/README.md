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
  attached, then again after its tree is destroyed. The worker pool must
  drain. The fixture exits with the fence still closed.

Retain both sets of output IDs and commit sequences, the final
`CLASSIC_FENCE_OK blocked=true heads=2 rejected=2` line and a zero exit.
A missing line, missing device or timeout is never a pass.

## Limits

Headless presentation confirms backend events only. This does not verify
scanout pixels, compositor overlays or GPU retirement. The pending
screencopy has no destination buffer. The recorder has no encoder child.
The preview is a pending hover and inspection tests new admission only.
No pre-existing snapshot chunks, live thumbnail, disk publication, SDR
copy, image-copy stream or focus/lock/hotplug cancellation is qualified.
Exercise those separately before considering production admission or
reopening. The ordinary worker-only test does not run this compositor.
