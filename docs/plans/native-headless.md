# Native compositor migration

Only the standalone prototype below exists on this branch. The desktop still
uses wlroots. There is no production backend selector or new DRM path.

## Run the prototype

Build from the repository root with `make -C src/native`. This invokes Zig
0.17 for the entry point and shared platform clock, a C11 compiler, pkg-config
and wayland-scanner. Stock wayland-protocols supplies stable xdg-shell XML.
Stock libwayland-server supplies transport, resource dispatch and SHM. Pixman
composites the output. No desktop configuration, wlroots headers, libraries
or source checkout are needed. Only clients need libwayland-client.

Use a fresh private directory and an explicit socket basename starting with
`native-` (ASCII letters, digits, hyphens and underscores, up to 80 characters).
For example, run this in a subshell with wayland-info installed.

```sh
(
  set -eu
  umask 077
  export XDG_RUNTIME_DIR="$(mktemp -d)"
  export XDG_CONFIG_HOME="$XDG_RUNTIME_DIR"
  export WAYLAND_DISPLAY=native-demo
  unset WAYLAND_SOCKET DISPLAY DBUS_SESSION_BUS_ADDRESS
  zig-out/native-scene/rediwm-native-headless "$WAYLAND_DISPLAY" &
  pid=$!
  trap 'kill "$pid" 2>/dev/null || true; wait "$pid" || true; rmdir "$XDG_RUNTIME_DIR"' EXIT
  while [ ! -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" ]; do
    kill -0 "$pid"
    sleep 0.1
  done
  wayland-info
)
```

The server prints `ready NAME` after the initial repaint. It runs until
SIGINT or SIGTERM, including between clients. While running, open
`$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY.argb` afresh for each snapshot. Each
atomic replacement contains 320 × 240 native-endian 0xAARRGGBB words,
top row first, opaque black background. This file exposes all clients'
pixels. Use only trusted test clients in a disposable runtime directory.
There is no resource quota, sandbox, lock or capture policy.

## Protocol boundary

* wl_compositor v1, wl_surface v1 and wl_region v1. Creation order stacks
  newer surfaces above older ones at the origin. Attach offsets move the
  content. Full repaint ignores damage and region hints. There is no
  wl_output global, scale, transform, subsurface, input or frame pacing.
* The local libwayland advertises wl_shm v2 here. Clients can bind v1.
  XRGB8888 and premultiplied ARGB8888 up to 4096 pixels per side are copied
  at commit, then released. Replaced or destroyed pending buffers are
  discarded. Mapped commits complete queued callbacks synchronously.
* Stable xdg_wm_base v1 with an xdg_toplevel subset. Empty initial commit,
  client-chosen size, configure acknowledgment, null-buffer unmap and fresh
  configure on remap. Maximize and fullscreen requests receive unchanged
  state. Other window hints have no policy effect. Positioners and popups
  are unsupported and terminate the requesting connection. No general
  toolkit compatibility claim.

## Exit gates

1. **Standalone headless (this milestone).** Build independently. Compare
   complete SHM output for overlapping independent clients, callback and
   release counts, unmap, disconnect and reuse. Audit dependencies. See
   [testing](../../TESTING.md). The production adapter and native output
   share surface layout only.
2. **Nested output and seat.** Present to an isolated parent via
   libwayland-client. Verify resize, scale, damage, pointer and keyboard
   focus, serials, keymaps and disconnect with independent application clients.
3. **Native rendering and DMA-BUF.** Share the production scene pass.
   Compare SHM and GPU pixels, formats, modifiers, synchronization,
   delayed releases, failed frames and software fallback under load.
4. **DRM and hotplug.** On dedicated hardware validate modesets, page flips,
   session pause/resume, unplug/replug, multi-output and rollback. Keep
   device ownership separate from rendering.
5. **Launch-time A/B.** Add explicit opt-in selection with wlroots as default
   and fallback. Compare identical workloads, screenshots, event traces,
   frame timing and idle behavior. Prove startup failure releases resources
   before fallback and preserves lock state. No live backend swap.
6. **Practical parity before retirement.** Qualify capture permissions and
   pixels, lock/crash recovery, Xwayland focus and lifecycle, HDR and SDR
   output, FreeBSD builds and behavior, install, upgrade and packaging.
   Require independent native builds without wlroots and a reviewed rollback
   plan before considering a default change.
