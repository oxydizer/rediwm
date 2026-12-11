# wlroots patches

`0001-repair-window-titles.patch` repairs invalid bytes in xdg-toplevel titles
with `?` rather than disconnecting the client. Valid Unicode is unchanged.
The repair never increases the title's byte length, so forwarding a long title
cannot overflow Wayland's message-size limit.
App IDs and other protocol requests keep their upstream behavior. wlroots
validates titles before emitting `set_title`, so RediWM's title listener cannot
implement this policy itself.

`0002-keep-max-bpc-when-it-has-no-effect.patch` stops the DRM backend from
rewriting a connector's `max bpc` when the sink's EDID colour depth makes the
change a no-op. Any `max bpc` change is a full modeset in the kernel, and
wlroots writes 8 over the boot default of 12, so the first commit after boot
power-cycled eDP panels: 1.1-1.3 s of the greeter's start on i915
(`docs/greeter-readiness.md`). wlroots writes the property inside its atomic
commit, so RediWM cannot avoid it itself. RediOS builds the same patch into
its system wlroots (the redi overlay's `gui-libs/wlroots`); keep the copies
identical.

`0003-synchronize-vulkan-attachment-loads.patch` includes colour attachment
loads and writes in the subpass dependencies of wlroots 0.20.2. The Khronos
synchronization validator reports a read-after-write hazard on the attachment
layout transition in wlroots' own pass when preparing textures for the Vulkan
scene pass. The blending subpass also reads its input as an input attachment.

`0004-check-vulkan-plane-backing.patch` limits disjoint imports to supported
multi-planar formats. It checks the external-memory capabilities with the
actual disjoint flag and omits dedicated allocations for disjoint images.
RediWM's own RGB attachment importer separately checks that all modifier
planes refer to the same backing object. A system wlroots build needs the
equivalent client-side fix independently.

`scripts/build-wlroots.sh` applies these patches to the checksummed wlroots
release. Its build cache includes the patch contents. To enable the policy,
including on systems that already package wlroots:

```sh
scripts/build-wlroots.sh "$PWD/zig-out/wlroots"
scripts/with-wlroots.sh "$PWD/zig-out/wlroots" zig build -Dwlroots-prefix="$PWD/zig-out/wlroots"
umask 077
python3 tests/window_titles.py
```

Keep `-Dwlroots-prefix`, run through `scripts/with-wlroots.sh`, on subsequent
builds. The resulting binaries bundle
the patched library in `lib/rediwm`; the system wlroots package is unchanged.
Builds without a private prefix retain the system library's title policy.
Release tarballs (`scripts/make-release.sh`) are always built this way, so the
policy and the exact wlroots version are the same on every distro.
