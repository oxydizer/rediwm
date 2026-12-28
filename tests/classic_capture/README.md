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
  attached, with an empty field, with the masked panel and after removal. The worker pool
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

The private owner waits for both empty-field pixel checks and exact
presents before consuming its one-use claim. A synthetic seat sequence
uses the shared ledger. Only its four-dot view reaches the masked raster.
The scratch keyboard callback challenges the modal with a fixed marker
for each edge from the server's synthetic keyboard before entry, after
entry and after loss. No event contents are translated.

One build runs three fresh processes. Every case must wipe the modal and
retire its observer synchronously, refuse a replay, retain capture exclusion,
and finish the two clean presents and resource drain.

* `lock` calls the real power link lock callback. The scratch copy stops
  inside Lock.start before account lookup. It cannot claim lock coverage.
* `deactivate` calls the real sleep-start callback into deactivateSession,
  also used on VT loss. No login manager or real power event is involved.
* `focus` creates a roleless, bufferless surface over a private socketpair.
  Creation must leave the prompt visible. Keyboard focus entering that
  surface must revoke through the existing shortcut inhibitor listener.
  This exercises loss notification only. A production focus barrier would
  also have to prevent delivery before the listener observes the change.

The scratch manager skips its bus connection. The older device and pipe
paths remain in the binary. No external keyboard is enrolled.

Retain all four sets of output IDs and commit sequences, the
`CLASSIC_MASK_OK shown=2 clean=2 released=2` line,
`CLASSIC_LIFECYCLE_OK cause=<case> revoked=true replay=0 drained=true`,
`CLASSIC_SEAT_OK empty=2 synthetic_rejected=6 revoked=true drained=true`,
the final
`CLASSIC_FENCE_OK blocked=true heads=2 rejected=2` line and a zero exit.
A missing line, missing device or timeout is never a pass.

## Compositor ownership boundary

Classic now sends negative lifecycle notifications to the existing capture
fence. Only the disposable fixture registers a borrowed cancellation target.
The first loss after closure sticks even before registration. The fence
forgets its target before calling out, rejects reentry and stays closed.
The fixture releases its borrowed registration before the owner leaves scope.
A watched device is only an identity for removal. It cannot establish trust.
There is no installed owner, positive grant, key listener or capture reopen.

Run `zig test src/prompt_owner_tests.zig -lc --test-filter "classic prompt"`
for the locked-field wipe, reentry and lifetime regression without DRM.
These tests also belong to `test-classic-prompt-capture`. The updated
linked fixture still needs qualification with the ordinary host callbacks.

### Remaining acceptance order

1. Bind a checked supervisor publication and current login owner to the
   exact active local seat and directly enrolled keyboard. Reject queued,
   virtual, nested and stale generations. Require a fresh challenge after
   any loss. Login observation alone cannot authorize input.
2. Establish exclusive routing before focus, grabs, modifiers, repeat,
   IME or inspection can deliver anything. Verify both output visibility
   and teardown with in-flight captures and topology changes. Keep the
   fence closed on missing evidence and qualify Clint independently.
3. Qualify the private editor and worker with synthetic setup and unlock,
   verified terminal retirement and no late success. Exercise libsecret
   then Signal with a disposable profile and verify encrypted persistence,
   cancellation and restart without fallback. Review activation separately.

## Earlier hardware receipts

Petar reported exit 0 on AMD two-head headless GLES using
ae02c20810e0e19b3e34d00ab78a95b7445d0b17, tree
826d21b18d022766cb87191052913c679bd4eb31. In each process output 1/2
commits were pattern 3/2, empty 4/3, masked 5/4 and removed 6/5. Both
CPU sources were wiped, both exact texture destructions and clean GLES
completion passed. Every case had the seat, mask and fence markers below.

```
CLASSIC_LIFECYCLE_OK cause=lock revoked=true replay=0 drained=true
CLASSIC_LIFECYCLE_OK cause=deactivate revoked=true replay=0 drained=true
CLASSIC_LIFECYCLE_OK cause=focus revoked=true replay=0 drained=true
```

These results cover the previous injected cancellation calls only.


Petar ran the private inert keyboard removal fixture at
61d65d1de9324e92f87f260ef62e68f6f4f4126b on AMD headless GLES.
Output 1/2 commits were pattern 3/2, empty 4/3, masked 5/4 and removed 6/5.
Both CPU sources were wiped, both exact texture destructions and both GLES
completion checks passed. The runner repeated all four markers and exited 0.

```
CLASSIC_DEVICE_LOSS_OK unrelated=1 revoked=1 replay=0 drained=true
CLASSIC_SEAT_OK empty=2 synthetic_rejected=6 revoked=true drained=true
CLASSIC_MASK_OK shown=2 clean=2 released=2
CLASSIC_FENCE_OK blocked=true heads=2 rejected=2
```


Petar ran the private synthetic seat fixture at
0b105f203e2701ab21c795c9b5fda2287785e8ef on AMD headless GLES.
Output 1/2 pattern, empty, masked and removed commits were 3/2, 4/3,
5/4 and 6/5. Both CPU sources were destroyed then wiped on mask upload.
Masked GLES completion, both exact texture destruction callbacks during
detach and clean GLES completion passed. The seat, mask and fence markers
above appeared with exit 0. The runner repeated those lines via grep.
That run covered pipe disconnect.


Petar reported exit 0 on Renoir renderD128 with the previous disposable
GLES fixture at 778c7283dbdafe6452266c7ba3ae5fd3d67583fb, based on
5c88699d. Output 1/2 pattern commits were 3/2, masked 4/3 and removed
5/4. Both CPU sources were wiped on upload, distinct textures survived
to detach, both destruction callbacks fired, and masked and clean GLES
completion and the mask and fence markers passed. This predates the empty
phase and seat checks.

## Limits

`zig build test-secret-observer-revocation` exercises the private owner
offline with synthetic head receipts, mock login evidence, scripted losses
and real pipe EOF on a Wayland event loop. The mock desktop unlock remains
a fixture assumption. No physical source is enrolled. No host focus,
login or power events are connected. The installed relay stays null.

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
