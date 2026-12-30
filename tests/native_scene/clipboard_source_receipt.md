# Retired ordinary clipboard source: real client receipt

The fixture is a private, in-process Wayland server and two ordinary client
connections over socketpairs. It uses the actual native clipboard and serial
implementations, a minimal compositor/seat fixture, and a generated 1-by-1 RGBA
PNG (70 bytes) with synthetic HTML and URI representations. It does not connect
to an existing compositor or read the user's clipboard. Drag callbacks are
stubs because this is not a drag test.

Run:

```sh
make -C src/native -j1 test-clipboard-source ZIG_FLAGS=-ODebug
make -C src/native -j1 test-clipboard-source ZIG_FLAGS=-OReleaseSafe
make -C src/native -j1 test-protocols ZIG_FLAGS=-ODebug
make -C src/native -j1 test-protocols ZIG_FLAGS=-OReleaseSafe
```

For red-before-green, copy only this test fixture and Makefile target to an
isolated checkout of the old implementation. Never run against a real browser.

## Recorded cloud receipt

Original physical bundle/source parent:
`3ea1a23dbdce644e11c7c1ef3e17de1feca9541d`.

Qualified implementation + request-table regression:
`50c84a4a9dcd798a42498c0debe4ea58460b22c6`
(tree `31e462bbc49bad179b608d0e06ee8902f67cf303`).

SDK: Zig 0.17.0; Debian Wayland development headers/scanner 1.23.1,
Pixman development headers 0.44.0; public wayland-protocols checkout
`18c75ca1ac8eb1aaa5f9ef0bb0ceaf01bf4fec95`.

Old source with the identical standalone fixture; exit 2:

```text
error in client communication (pid 38)
wl_data_source#9: error 1: selection source already used
RED protocol disconnect interface=wl_data_source id=9 code=1
```

Candidate source with the identical standalone fixture; exit 0:

```text
PASS exact synthetic PNG+HTML+URI normal/control data, same-source live, replacement, retired reassert no disconnect/selection change, stale EOF
```

The ordinary source advertised all three types. Both the ordinary and
privileged control offers received exact bytes and EOF for all three. The
replacement kept ownership and returned the exact PNG. A retired offer and an
unknown MIME both returned EOF without a send from the source. Live same-source
reassertion and the retired source reassertion did not change the selection;
there was one cancellation. In the candidate, destroying the retired source
did not clear the replacement.

The linked request-table suite on the old implementation plus exact new test
failed at `selection.zig:104` (`h.errors == 0`) following retired-source
reassertion. Candidate linked Debug and ReleaseSafe each passed 70 tests,
skipped 1, and failed 0 (71 total). This confirms the reported Firefox
Wayland protocol error without launching Firefox. Actual Firefox image
copy/paste on the user's installed build still requires physical verification.

The standalone Makefile target was also run successfully in Debug and
ReleaseSafe with the same PNG+HTML+URI PASS receipt and exit 0.
