# Settings → System Information

Add **System Information** under **System**, directly after **General**.
Open the page directly with `rediwm-settings --page system_info`. Keep **Copy summary** and **Export report** available on every tab.

## 1. Build Overview and sharing first

Register the page in `src/control_center/` alongside the existing sections
(`search_index.zig`, `sidebar.zig`, panel metadata, page state and tree).
Give each tab a stable search target so a search for “Vulkan” opens Graphics.
Use shared Settings controls, theme, translated labels and `panel.pageGrid`.
Let the cards stack and keep all six tabs keyboard accessible at narrow widths.

Show the device image, local hostname, manufacturer, model and uptime in a
full-width banner. Below it, arrange four cards in two columns.

| Card | Fields |
| --- | --- |
| Operating system | Distribution, kernel, architecture, boot mode |
| Desktop session | RediWM version, session, compositor backend, renderer, hardware or software acceleration |
| Hardware | CPU, cores and threads, RAM, storage |
| Graphics & display | Active GPU, driver, resolution, refresh rate, scale |

Link to **System Monitor** and the log viewer where available. **Run compatibility checks**
opens Compatibility and starts the read-only checks once implemented.

### Device detection

Use a saved device-type override first. **Automatic** clears it. On Linux,
check [systemd-detect-virt --vm](https://man7.org/linux/man-pages/man1/systemd-detect-virt.1.html)
when available, then fall back to `/sys/class/dmi/id/chassis_type`. Read
`sys_vendor`, `product_name` and `product_version` from the same directory.
Drop duplicate and placeholder values. The override affects the label and
artwork only, leaving detected hardware facts intact.

| Device | [Chassis ID](https://github.com/mirror/dmidecode/blob/master/dmidecode.c) or signal | Image |
| --- | --- | --- |
| Virtual machine | Positive VM detection | `generic.png` until `vm.png` is supplied |
| Laptop | 8, 9, 10, 14 | `laptop.png` |
| Desktop | 3, 4, 5, 6, 7 | `desktop.png` |
| Mini PC | 35 | `mini-pc.png` |
| Tablet | 30 | `tablet.png` |
| Server | 17, 23, 28 | `server.png` |
| All-in-one, convertible, detachable, embedded PC | 13, 31, 32, 34 respectively | Desktop, laptop, tablet, generic respectively |
| Unknown | Missing or unrecognized value | `generic.png` |

Embed the six PNGs in `src/control_center/sections/devices/` with Settings.
Use a generic device label when DMI is absent.

### Sharing

**Copy summary** copies the Overview and key RediWM diagnostics.
**Export report** saves a local snapshot of all sections, including the
latest check and benchmark results. Offer plain text, Markdown and versioned
JSON for both actions. Mark unavailable or unrun items explicitly. Export
must never trigger a benchmark.

Build both outputs from one allowlisted snapshot before formatting. Exclude
hostnames, usernames, home paths, IP and MAC addresses, serial numbers,
UUIDs, raw logs and arbitrary command output. Report counts for packages,
services, USB and PCI devices. Save private files in the XDG Downloads folder.

## 2. Add detailed inventory and diagnostics

| Tab | Content |
| --- | --- |
| Hardware | Motherboard, BIOS, memory modules, drives, battery, PCI and USB devices |
| Graphics | All GPUs and drivers, OpenGL ES, Vulkan, EGL, DRM, connected displays and acceleration. Separate support from current use for direct scanout, DMA-BUF, fractional scaling and VRR where observable. |
| Software | RediWM version, Git commit, build date, Zig compiler version, Wayland and XWayland versions, packages, services, libraries, desktop portal status and GTK/Qt integration |

Read active session facts with `get_settings_state` and its optional
`diagnostics` flag. Use the System Monitor memory reader and the existing
display and power snapshots. Capture build metadata at build time and
mark missing values unknown. Keep OS-specific probes behind platform APIs.
Fetch inventories on demand with the unprivileged Zig helper
`rediwm-system-info`. It uses system tools when available and C for the
offscreen EGL benchmark. Each request has a deadline.
Cancel on hide, lock or close. Keep idle Settings free of polling. Missing
tools or permissions should affect only the relevant rows.

## 3. Add Compatibility and Performance

* **Compatibility** lists driver issues, missing dependencies and unsupported
  features. Give each finding evidence, impact and a suggested fix. Keep
  inconclusive checks distinct from failures. Never apply fixes automatically.
* **Performance** shows boot history and compositor performance. Use
  `src/ipc/stats.zig` frame-work samples for average CPU frame time and GPU
  render time, with sample counts. Keep frame intervals separate. Offer
  explicit, cancellable CPU, GPU and storage speed tests outside the compositor.
  Bound runtime and disk use, use scratch files and clean up on cancellation.

## Acceptance checks

Extend Settings tests with live widget targets for search, tab navigation,
card reflow, override persistence and reset. Use fixtures for VM precedence,
missing DMI, multiple GPUs, software rendering and unavailable probes.
Seed identifiers and verify their absence in both actions across all three
formats. Check that closing Settings stops work and exporting runs no tests.
