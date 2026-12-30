# Clipboard pointer-enter serial regression

Physical predecessor: `0d8f8b353e8b9d666e0ba4c7f3b719f3104a167b`
(tree `d5af3c095ed0adf760a999e533782c7082a9eee7`).

A clean Firefox profile with an inert local image reproduced the failure:
right-button press/release, pointer enter on the menu, left-button
press/release, pointer leave 5115, pointer enter 5116 on both pointer
objects. The same client's ordinary image source requested selection twice
with serial 5116. The compositor cancelled the source without advertising
a selection. Ordinary text copy and a separate data-control MIME listing
worked. No data payload or user browser records were gathered.

Classic's exact wlroots 0.20.2 source (tag commit
`d783533489e1f75d6886c2ab5c5960090ef268f8`) records pointer-enter serials
in each seat client's serial set and validates selection events against it
(`types/seat/wlr_seat_pointer.c:167–179`,
`types/seat/wlr_seat.c:434–475`,
`types/data_device/wlr_data_device.c:132–151`).
Clint had only remembered button, key and touch serials in the general
input-action ring. This change adds a separate, single-use normal clipboard
capability for an actual enter delivered to the existing keyboard owner
on the same root. It does not add that serial to the input-action or
primary-selection rings. New pointer bindings replay their enter without
recording a grant. Another hover, input, selection replacement, protected
seat transition or keyboard focus transition retires the grant.

The test fixture uses real libwayland client/server socketpairs, synthetic
PNG, HTML, URI and text bytes, and a minimal seat fixture. A control client
publishes synthetic prior text. The ordinary client receives enter on two
real wl_pointer resources. The foreign client attempts the serial first,
then the keyboard owner sets a fresh image source twice. The replacement
must transfer the exact synthetic bytes, without reviving retired offers
or permitting another source to reuse the serial. A new enter is also
retired by a subsequent control selection replacement.

Commands:

```sh
make -C src/native -j1 test-clipboard-source test-serial ZIG_FLAGS=-ODebug
make -C src/native -j1 test-clipboard-source test-serial ZIG_FLAGS=-OReleaseSafe
make -C src/native -j1 test-seat test-protocols ZIG_FLAGS=-ODebug
make -C src/native -j1 test-seat test-protocols ZIG_FLAGS=-OReleaseSafe
```

The original exact native clipboard and native serial implementation
linked with the same fixture (using the new C seat layout for identical
ABI in the test); the test's weak optional grant symbol is absent, so
the old path still emits the real enter but cannot authorize it. Result:

```text
RED real focused pointer enter serial=5116 rejected, previous text retained
exit 3
```

Candidate Debug receipt:

```text
PASS focused pointer-enter serial permits exact normal image; foreign, replay and control-replaced grant rejected; no input-action or primary privilege
PASS exact synthetic PNG+HTML+URI normal/control data, same-source live, replacement, retired reassert no disconnect/selection change, stale EOF
```

The separate serial fixture checks exact one-shot consumption, wrong owner,
old/new enter, newer physical input, focus reset, lock, inactive seat and
capture suspension. The linked seat regression verifies actual emitted
hover-enter call placement and no grant from creating a new pointer
binding. Actual physical Firefox image paste requires a fresh build.
