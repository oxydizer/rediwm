# Native paired presentation proof (unqualified WIP)

This proof is separate from installed fifth and the small qualified follow-up.
It does not change client configure or acquired-buffer truth. Do not stage or
merge this source until the linked regression and host gates pass.

Base: exact previously qualified shared model tree
`eaf31b0313996d0c9f45bfaa4fc6024906f44bca` (installed fifth ancestor
`0d8f8b353e8b9d666e0ba4c7f3b719f3104a167b`). The native lease tracks both
manual half intents by map IDs and geometry, publishes only after both real
configure serials change, retains staged display geometry across release, and
retires both members together. It refuses an unsupported or incompatible
anchor, popup, owned dialog, subsurface, constraint, workspace, output, rim
or layout change instead of stretching a client buffer. The first proof
covers ordinary two-root XDG manual halves only, not automatic groups or
Xwayland.

The staged rim draws use existing native chrome painting and logical frame
geometry. The old acquired client remains anchored at its actual outer edge;
`desktop_model.paired_presentation.retained` supplies the visible crop. The
input path checks the same half-open crop and still uses the original actual
surface mapping and input region. A feather above old pixels is input inert;
a missing strip or visual-only rim cannot issue new client input authority.
`displayedFrame` reports actual painted chrome, while `appliedFrame` refuses
a visual-only rim and `window_bounds`/ACK serial remain acquired only. The
existing composed output path uses the crop; per-window capture remains the
committed content contract. Single-window live overlay promotion is refused
while a pair presentation exists, retaining ordinary composited primary
fallback and existing scheduler.

The extended linked transaction fixture stages the two target outer boxes
while both acquired client bounds remain unchanged, samples old pixels and
the gradient, rejects hit on missing pixels and checks retained right client
coordinates. It releases before the slow peer commits, commits the fast
peer, blocks acquire on the slow peer, resumes acquisition, checks both rims
and no extra damage, then invalidates one member. This is a linked software
scene fixture, not a real hardware or paused process timing measurement.
The existing external `tests/paired_resize.py` SIGSTOP harness is the next
acceptance test: both directions, 100/125/150/200%, paused and fast peer,
release before ACK, lock/unmap/output/retile/cancel and pixel/gradient checks.

**Qualification at checkpoint:** the previous shared geometry tree passed
14/14 Debug tests. The native WIP source passed AST/format/diff checks, but
fresh cloud `zig translate-c` exceeded a bounded 180s before the linked
transaction test compiled. No native linked test, actual desktop build,
GPU/physical behavior, or ReleaseSafe claim is made. Preserve as WIP only.

**Reconciliation warnings:** rounded managed frame/group clipping work also
changes `native_band`, `native_tree` and `native_render_views`; the two
presentation mechanisms need one shared clipping and input mapping policy,
not competing overrides. The floating resize reach proof also touches
`native_band` and seat-grab/input paths. Preserve its applied-frame and
cursor/press authority. Validate unclipped and translated child surfaces,
subsurface groups, crop source transform, alpha, ordinary capture,
allocation rollback, reentrancy, all reset routes, and no additional idle
repaint before widening this conservative proof.
