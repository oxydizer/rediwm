<a name="top"></a>
<div align="center">
  <img src="https://github.com/user-attachments/assets/0c8ab1b7-32f7-4f7a-b5d5-715cccc6d0b9" alt="RediWM desktop environment" width="100%" />
  <h3>A complete desktop. A lighter footprint.</h3>
  <p>An independent Wayland desktop environment for Linux and FreeBSD.</p>
  <a href="#installation"><img src="https://img.shields.io/badge/TRY_REDIWM-ED233E?style=for-the-badge&amp;logo=linux&amp;logoColor=white" alt="TRY REDIWM" /></a>
  <a href="https://rediwm.redios.org/"><img src="https://img.shields.io/badge/BROWSER_DEMO-303640?style=for-the-badge" alt="BROWSER DEMO" /></a>
  <a href="https://github.com/oxydizer/rediwm/discussions"><img src="https://img.shields.io/badge/JOIN_THE_DISCUSSION-303640?style=for-the-badge&amp;logo=github&amp;logoColor=white" alt="JOIN THE DISCUSSION" /></a>
  <br /><br />
  <a href="https://github.com/oxydizer/rediwm/stargazers"><img src="https://img.shields.io/github/stars/oxydizer/rediwm?style=flat-square&amp;logo=github&amp;color=ED233E" alt="GitHub stars" /></a>
  <a href="#building-from-source"><img src="https://img.shields.io/badge/Zig-0.17-F7A41D?style=flat-square&amp;logo=zig&amp;logoColor=white&amp;labelColor=0B0E12" alt="Zig 0.17" /></a>
  <a href="#features"><img src="https://img.shields.io/badge/Desktop-Wayland-ED233E?style=flat-square&amp;logo=wayland&amp;logoColor=white&amp;labelColor=0B0E12" alt="Wayland" /></a>
  <a href="#installation"><img src="https://img.shields.io/badge/Linux-Supported-303640?style=flat-square&amp;logo=linux&amp;logoColor=white&amp;labelColor=0B0E12" alt="Linux" /></a>
  <a href="#freebsd"><img src="https://img.shields.io/badge/FreeBSD-Supported-ED233E?style=flat-square&amp;logo=freebsd&amp;logoColor=white&amp;labelColor=0B0E12" alt="FreeBSD" /></a>
  <a href="#architecture"><img src="https://img.shields.io/badge/Rendering-OpenGL_ES%20%7C%20Vulkan-303640?style=flat-square&amp;labelColor=0B0E12" alt="OpenGL ES and experimental Vulkan" /></a>
  <a href="https://gitlab.freedesktop.org/wlroots/wlroots"><img src="https://img.shields.io/badge/wlroots-0.20-ED233E?style=flat-square&amp;labelColor=0B0E12" alt="wlroots 0.20" /></a>
  <a href="#license"><img src="https://img.shields.io/badge/License-MIT%20OR%20Apache--2.0-303640?style=flat-square&amp;labelColor=0B0E12" alt="MIT or Apache 2.0" /></a>
  <br /><br />
  <a href="#features"><b>Features</b></a> &nbsp;·&nbsp;
  <a href="#built-in-apps"><b>Applications</b></a> &nbsp;·&nbsp;
  <a href="#themes"><b>Themes</b></a> &nbsp;·&nbsp;
  <a href="#installation"><b>Install</b></a> &nbsp;·&nbsp;
  <a href="#architecture"><b>Architecture</b></a> &nbsp;·&nbsp;
  <a href="#keyboard-shortcuts"><b>Shortcuts</b></a> &nbsp;·&nbsp;
  <a href="#configuration"><b>Configuration</b></a> &nbsp;·&nbsp;
  <a href="#ipc"><b>IPC</b></a> &nbsp;·&nbsp;
  <a href="#documentation"><b>Docs</b></a>
</div>

**RediWM** is an independent, open-source Wayland desktop environment built in Zig and C, with its own compositor, desktop shell, UI toolkit and suite of native applications.

We're challenging the perception that lightweight desktops need to look dated or offer fewer features. RediWM brings fluid animations, distinctive themes, responsive interfaces and a complete everyday desktop together with a focus on low CPU and memory usage.

Use traditional floating windows, dynamic tiling, scrolling layouts or spatial navigation. Mix window management modes on the same monitor with Split Mode. The desktop adapts to how you work, rather than asking you to adapt to it.

What began as a compositor grew into the desktop we wanted to use every day. From logging in to managing files, editing text, working in a terminal or watching a video, RediWM provides a cohesive experience without having to assemble a desktop from separate shell components.

**Lightweight doesn't have to mean minimal.**

<table width="100%">
  <tr>
    <td width="25%" align="center" valign="top"><h3>1–2s</h3><b>From start to desktop</b></td>
    <td width="25%" align="center" valign="top"><h3>&lt; 200 MB</h3><b>Idle RAM usage</b></td>
    <td width="25%" align="center" valign="top"><h3>&lt; 1% CPU</h3><b>Idle CPU usage</b></td>
    <td width="25%" align="center" valign="top"><h3>1 process</h3><b>Compositor + shell only</b></td>
  </tr>
</table>
<p align="center"><sub>Project-reported measurements; results depend on hardware and configuration. Native applications run as separate processes.</sub></p>

https://github.com/user-attachments/assets/a9f8529d-19c4-4a45-a4be-95a184bde15f

<a name="features"></a>
### Features

- **Stacking:** freely arrange, resize and overlap windows in a traditional desktop layout.
- **Tiling:** organise windows automatically for a more structured workflow.
- **Scrolling:** move through a scrollable arrangement of windows.
- **Split Mode:** use different window management modes on the same monitor.
- **Spatial navigation:** pan and zoom the desktop, navigate neighbouring workspaces and explore them in Panorama Mode.
- **Window interactions:** native window tabs, radial window switching, window zoom and custom animations.

### Everyday desktop essentials

<table width="100%">
  <tr>
    <td width="33%" valign="top"><h3>Desktop shell</h3>Taskbar, dock, launcher, desktop icons, sticky notes and graphical settings, designed together.</td>
    <td width="34%" valign="top"><h3>Lock / Login</h3>PAM authentication, screen locking and the optional <code>rediwm-dm</code> display manager and greeter.</td>
    <td width="33%" valign="top"><h3>Notifications</h3>Notification actions, images and do-not-disturb controls.</td>
  </tr>
  <tr>
    <td width="33%" valign="top"><h3>Sharp on HiDPI</h3>Native Xwayland scaling for sharp X11 applications on high-density displays.</td>
    <td width="34%" valign="top"><h3>Night light</h3>Adjust the colour temperature of your display.</td>
    <td width="33%" valign="top"><h3>Multi-monitor</h3>Use multiple displays within one desktop session.</td>
  </tr>
</table>

Keep using your favourite Wayland and Xwayland applications. RediWM also supports tools such as `wlr-randr`, `kanshi`, `swaylock`, `swayidle`, `grim`, `wf-recorder`, `wayvnc` and docks.

<a name="built-in-apps"></a>
### Sticky notes

Right-click empty desktop space and choose **New Sticky Note**. Start typing,
double-click the header for a title, or drag the header to move the note.
Drag an edge or corner to resize. The pin locks the position and size.
Right-click a note to change its accent colour or background opacity.

Notes stay below windows and out of the taskbar. They save automatically as plain text in
`$XDG_DATA_HOME/rediwm/sticky-notes.json` (normally
`~/.local/share/rediwm/sticky-notes.json`). Disabling the desktop hides them
until you enable it again. If a write fails, the note headers show **Unsaved**
and RediWM retries every five seconds. Check disk space and permissions
before logging out. Closing the session while writes still fail can lose edits.

## 📦 Native applications

RediWM comes with its own application suite, developed around a shared UI toolkit and visual language. These are standalone applications running in their own processes, not utilities embedded in the compositor.

| Everyday tools | Media & documents | System & development |
| :--- | :--- | :--- |
| File manager | Video player | Git client |
| Terminal emulator | Image viewer | Torrent client |
| Text editor | PDF viewer | System monitor |
| Calculator | | Settings |
| Clock | | |

**Clock** compares local times, schedules alarms, runs a countdown and records
stopwatch laps. Open it from the application menu or run `rediwm-clock`.
Press Ctrl+1 through Ctrl+4 to switch pages, Ctrl+F to find a city or Ctrl+N
to create an alarm on the Alarms page. Timers keep running after the window
closes until logout. Enabled alarms return at the next RediWM login. Clock
does not wake a sleeping machine. If the helper crashes while Clock is
closed, alerts pause until you reopen Clock. An overdue countdown then
fires once.

After a manual or automatic clock step, alarms move to the next future
local occurrence. A forward step skips crossed alarms. A backward step
cannot repeat an alarm already delivered that day. Snoozes keep their
absolute deadlines and countdowns continue measuring elapsed time.

<table align="center" width="100%">
  <tr>
    <th width="50%" align="center">⚙️ Settings</th>
    <th width="50%" align="center">📁 File manager</th>
  </tr>
  <tr>
    <td width="50%" align="center" valign="middle"><a href="https://github.com/user-attachments/assets/80af0119-b57c-4642-9092-3e4885aab92e"><img src="https://github.com/user-attachments/assets/80af0119-b57c-4642-9092-3e4885aab92e" alt="RediWM Settings" width="440" /></a></td>
    <td width="50%" align="center" valign="middle"><a href="https://github.com/user-attachments/assets/57d244a3-7ae1-4456-8139-f5320caa688c"><img src="https://github.com/user-attachments/assets/57d244a3-7ae1-4456-8139-f5320caa688c" alt="RediWM file manager" width="440" /></a></td>
  </tr>
  <tr>
    <th width="50%" align="center">🖼️ Image / PDF viewer</th>
    <th width="50%" align="center">📝 Text editor</th>
  </tr>
  <tr>
    <td width="50%" align="center" valign="middle"><a href="https://github.com/user-attachments/assets/47c51bdd-2879-4e52-b5e5-0faf2b85ec05"><img src="https://github.com/user-attachments/assets/47c51bdd-2879-4e52-b5e5-0faf2b85ec05" alt="RediWM image and PDF viewer" width="440" /></a></td>
    <td width="50%" align="center" valign="middle"><a href="https://github.com/user-attachments/assets/91b25a5d-140d-43ea-a33f-b8f1921e0288"><img src="https://github.com/user-attachments/assets/91b25a5d-140d-43ea-a33f-b8f1921e0288" alt="RediWM text editor" width="440" /></a></td>
  </tr>
  <tr>
    <th width="50%" align="center">System Monitor</th>
    <th width="50%" align="center">Dock (desktop shell)</th>
  </tr>
  <tr>
    <td width="50%" align="center" valign="middle"><a href="https://github.com/user-attachments/assets/68664e4d-fd05-481c-af06-3f29740397cc"><img src="https://github.com/user-attachments/assets/68664e4d-fd05-481c-af06-3f29740397cc" alt="RediWM system monitor" width="440" /></a></td>
    <td width="50%" align="center" valign="middle"><a href="https://github.com/user-attachments/assets/e9435010-4c3a-4424-bd56-c8a9e271ba11"><img src="https://github.com/user-attachments/assets/e9435010-4c3a-4424-bd56-c8a9e271ba11" alt="RediWM dock" width="440" /></a></td>
  </tr>
</table>

<a name="themes"></a>
## 🎨 Make it your desktop

Choose from a range of desktop themes, customise window decorations and animations, and adjust your desktop through graphical settings or configuration files. A lightweight desktop can still have personality.

<table align="center" width="100%">
  <tr>
    <td width="50%" align="center" valign="middle"><a href="https://github.com/user-attachments/assets/b4cbd48c-ccab-452e-8457-2d1b8c096def"><img src="https://github.com/user-attachments/assets/b4cbd48c-ccab-452e-8457-2d1b8c096def" alt="RediWM desktop theme 1" width="440" height="275" /></a></td>
    <td width="50%" align="center" valign="middle"><a href="https://github.com/user-attachments/assets/a65979e4-17d5-488d-8d0a-fc1a8d2d2c82"><img src="https://github.com/user-attachments/assets/a65979e4-17d5-488d-8d0a-fc1a8d2d2c82" alt="RediWM desktop theme 3" width="440" height="275" /></a></td>
  </tr>
  <tr>
    <td width="50%" align="center" valign="middle"><a href="https://github.com/user-attachments/assets/10f9becc-bcd9-4089-872b-4a03d1dba818"><img src="https://github.com/user-attachments/assets/10f9becc-bcd9-4089-872b-4a03d1dba818" alt="RediWM desktop theme 2" width="440" height="275" /></a></td>
    <td width="50%" align="center" valign="middle"><a href="https://github.com/user-attachments/assets/dd0cdae7-4c4d-401c-9624-80895897d0de"><img src="https://github.com/user-attachments/assets/dd0cdae7-4c4d-401c-9624-80895897d0de" alt="RediWM desktop theme 4" width="440" height="275" /></a></td>
  </tr>
</table>
<p align="center"><a href="https://rediwm.redios.org/"><b>Explore the themes and drag a window in your browser ↗</b></a></p>

<a name="installation"></a>
## 🚀 Get RediWM

**Arch, Artix, CachyOS and other Arch derivatives · Debian · Ubuntu · Fedora**

Install a prebuilt release using the project installer:

```sh
curl -fsSL https://rediwm.redios.org/install.sh | sh
```

You can [review the installer](https://rediwm.redios.org/install.sh) before running it. The RediWM display manager is optional.

**Want to try it first?** Explore the [interactive browser demo](https://rediwm.redios.org/) or [run RediWM nested](#building-from-source) in your existing Wayland session without replacing your current desktop.

<details>
<summary><b>Include the optional RediWM display manager</b></summary>

```sh
curl -fsSL https://rediwm.redios.org/install.sh | sh -s -- --dm
```

</details>

<details>
<summary><b>Arch Linux · Build a native package</b></summary>

A community-contributed [PKGBUILD](packaging/arch/PKGBUILD) is available directly from the repository, without requiring the AUR. From a checkout of RediWM:

```sh
cd packaging/arch
makepkg -si
```

See [installation and packaging](docs/installation.md) for details.

</details>

<details>
<summary><b>NixOS · x86_64</b></summary>

Use the [flake and NixOS module](docs/nix.md) rather than the Linux shell installer. To build the package alone:

```sh
nix build github:oxydizer/rediwm
```

</details>

<a name="freebsd"></a>
<details>
<summary><b>FreeBSD · Community-maintained support</b></summary>

RediWM runs on FreeBSD. A community contributor is maintaining the FreeBSD port, which is currently awaiting inclusion in the FreeBSD Ports collection. The Linux installer above is not intended for FreeBSD.

See the [FreeBSD development notes](docs/plans/freebsd.md) or [join the community](https://github.com/oxydizer/rediwm/discussions) for current packaging and setup information.

</details>

[Build from source](#building-from-source) · [Installation and packaging](docs/installation.md) · [Latest releases](https://github.com/oxydizer/rediwm/releases) · [Ask the community](https://github.com/oxydizer/rediwm/discussions)

RediWM is a young, actively developed desktop. Feedback on hardware compatibility, reliability and everyday use is welcome.

<div align="center">
  <p><b>Like the idea of a desktop built this way?</b><br />A ⭐ on GitHub helps other people discover RediWM, even if you're not ready to switch.</p>
</div>

<a name="architecture"></a>
## 🛠️ Architecture

RediWM is developed as an integrated desktop rather than a collection of independently configured shell services. Its architecture is designed to support visual consistency, efficient rendering and a responsive interface.

| Component | Implementation |
| :--- | :--- |
| Core | Zig and C |
| Desktop session | Compositor and desktop shell in one process |
| Native applications | Independent application processes, with a shared UI toolkit |
| Scene graph | Custom scene graph |
| Rendering | OpenGL ES 2.0 (automatic/default selection); optional experimental Vulkan backend |
| Wayland infrastructure | [wlroots](https://gitlab.freedesktop.org/wlroots/wlroots), with reliance on it being progressively reduced |
| Configuration | Graphical settings and live-reloaded TOML |
| Automation | JSON IPC via `rediwm-msg` |
| Platforms | Linux and FreeBSD |

The integrated session does **not** mean all applications share the compositor's process. The file manager, terminal, calculator and other native applications run independently.

See the [renderer measurements and qualification status](docs/plans/rendering-backend.md), [testing documentation](TESTING.md) and [security design](SECURITY.md) for technical details.

Development is AI-assisted. Contributions, review, testing and feedback are welcome. Virtual displays are in development and are not presented as a released feature.

<a name="community"></a>
## 🤝 Help shape RediWM

RediWM has grown through everyday use and community feedback. You can help without writing a line of Zig.

| If you want to… | Where to go |
| :--- | :--- |
| Propose a feature or share an idea | [Ideas](https://github.com/oxydizer/rediwm/discussions/categories/ideas) |
| Share your desktop, themes or configuration | [Show and tell](https://github.com/oxydizer/rediwm/discussions/categories/show-and-tell) |
| Ask questions or get help | [Q&A](https://github.com/oxydizer/rediwm/discussions/categories/q-a) |
| Report bugs or hardware compatibility problems | [Issues](https://github.com/oxydizer/rediwm/issues) |
| Contribute code, documentation or packaging | [Pull requests](https://github.com/oxydizer/rediwm/pulls) |

For bug reports, please include your operating system or distribution, GPU, RediWM version and reproduction steps where possible.

<div align="center">
  <a href="https://github.com/oxydizer/rediwm/discussions"><img src="https://img.shields.io/badge/JOIN_THE_DISCUSSION-ED233E?style=for-the-badge&amp;logo=github&amp;logoColor=white" alt="JOIN THE DISCUSSION" /></a>
</div>

---

<a name="building-from-source"></a>
## Build it yourself

The build requires **Zig 0.17**, **wlroots 0.20**, Python 3 and the libraries listed below. To build with optional Vulkan support, install the Vulkan headers and loader and use a Vulkan-enabled build of wlroots. The standard build includes the SPIR-V binaries stored in the repository.

<details>
<summary><b>📦 Full dependency list</b></summary>

Wayland, wayland-protocols, xkbcommon, libxcb (including xcb-xinput), libdrm, GBM, EGL, GLES, pixman, FreeType, HarfBuzz, Fontconfig, librsvg/GdkPixbuf, PangoCairo, libinput, PAM, libpulse, libpipewire-0.3, Poppler GLib, libarchive, libjpeg, libpng, libwebp and GNU Readline.

</details>

With the required dependencies installed:

```sh
git clone https://github.com/oxydizer/rediwm.git
cd rediwm

# Try it nested inside your current Wayland session (with foot installed)
zig build run -- foot

# Build for daily use and measurements
zig build -Doptimize=ReleaseSafe
```

<details>
<summary><b>Install the session from source</b></summary>

```sh
# Install the session and restart the running session
sh scripts/install-session.sh

# Or install without restarting, including rediwm-dm
sh scripts/install-session.sh --no-restart --dm
```

</details>

For alternative prefixes and distribution packages, refer to [installation layouts and packaging](docs/installation.md).

<a name="keyboard-shortcuts"></a>
## ⌨️ Keyboard shortcuts

| Keys | Action |
| :--- | :--- |
| <kbd>Super</kbd> + <kbd>Space</kbd> | Open the centred app launcher |
| <kbd>Super</kbd> + <kbd>T</kbd> / <kbd>E</kbd> / <kbd>B</kbd> | Terminal / Files / browser |
| <kbd>Super</kbd> + <kbd>Q</kbd> / <kbd>F</kbd> / <kbd>M</kbd> | Close / fullscreen / maximise |
| <kbd>Super</kbd> + <kbd>←</kbd> <kbd>→</kbd> <kbd>↑</kbd> <kbd>↓</kbd> | Slide to the neighbouring desktop |
| <kbd>Super</kbd> + <kbd>Ctrl</kbd> + <kbd>arrows</kbd> | Focus the window in that direction |
| <kbd>Super</kbd> + <kbd>P</kbd> | Toggle Panorama Mode |
| <kbd>Alt</kbd> + <kbd>Tab</kbd> | Switch windows |
| <kbd>Super</kbd> + <kbd>1…5</kbd> or <kbd>=</kbd> / <kbd>-</kbd> / <kbd>0</kbd> | Zoom a window |
| <kbd>Super</kbd> + <kbd>Shift</kbd> + <kbd>=</kbd> / <kbd>-</kbd> / <kbd>0</kbd> | Zoom the desktop |
| <kbd>Super</kbd> + <kbd>L</kbd> | Lock the screen |
| <kbd>Ctrl</kbd> + <kbd>Shift</kbd> + <kbd>S</kbd> / <kbd>Print</kbd> | Region / full-screen screenshot |
| <kbd>Super</kbd> + <kbd>Z</kbd> | Undo the last window move or resize |
| <kbd>Super</kbd> + <kbd>Shift</kbd> + <kbd>E</kbd> | Quit RediWM |

Configure canvas shortcuts in `[keybinds]`. Assign `"noop"` to disable a shortcut.

<a name="configuration"></a>
## 🎛️ Configuration

Personalise the desktop in Settings or edit its TOML configuration file:

```text
$XDG_CONFIG_HOME/rediwm/config.toml
```

RediWM creates documented defaults on first launch. Changes reload when the file is saved; invalid configurations leave the last successfully loaded settings in effect. Use `REDIWM_CONFIG` to select another configuration path.

To select a renderer, go to **Settings → Displays → Graphics & Rendering**. The experimental Vulkan backend requires a new login session (`renderer = "vulkan"` in `[compositor]`). Automatic selection currently uses OpenGL ES 2.0. See [renderer measurements and qualification status](docs/plans/rendering-backend.md).

To try either RediWM renderer inside an existing Wayland session, run one of these commands from a built checkout. The parent compositor must accept DMA-BUFs.

```sh
WLR_BACKENDS=wayland WLR_RENDERER=owned-vulkan REDIWM_SCALE=1 ./zig-out/bin/rediwm
WLR_BACKENDS=wayland WLR_RENDERER=owned-gles2 REDIWM_SCALE=1 ./zig-out/bin/rediwm
```

Each override lasts for one launch. Check the `renderer` field with `rediwm-msg runtime` inside that session. The saved GLES2 and Vulkan settings continue to use the wlroots renderers. On a hybrid machine, add `WLR_RENDER_DRM_DEVICE=/dev/dri/renderD128` with the desired render node. See the [Vulkan](TESTING.md#rediwm-vulkan-renderer) and [GLES2](TESTING.md#rediwm-gles-renderer) checks for requirements and qualification limits.

<details>
<summary><b>🗂️ Configuration sections</b></summary>

`[theme]` · `[input]` · `[input_method]` · `[compositor]` · `[region]` · `[idle]` · `[night_light]` · `[notifications]` · `[desktop]` · `[polkit]` · `[ipc]` · and more.

</details>

<details>
<summary><b>🪟 Per-window rules and a Picture-in-Picture example</b></summary>

Window rules match using glob patterns. For each property, the last matching rule wins.

Firefox's picture-in-picture windows (also Floorp and Firefox's Flatpak, Wayland or X11) float, stay **Always on Top** and open without taking focus, so a video can play over a fullscreen game. The built-in rule matches Firefox's English title `Picture-in-Picture` (hyphenated, capital P) together with its app ID; a localized Firefox is not matched. Any rule of yours that matches the window wins. Chromium-based browsers title theirs `Picture in picture` (spaces, small p) and give it no app ID on Wayland, so they need a rule of your own, matched on the title alone; check the window first with `rediwm-msg windows`:

```toml
[[window_rules]]
title = "Picture in picture"   # Chromium, Chrome, Brave, Edge, Vivaldi (en-US)
always_on_top = true
floating = true
focus = false
```

Any window can be kept on top from its window menu (taskbar button, dock or titlebar icon), and rediwm apps offer it in their own menu. That choice lasts until the window closes and wins over the rules, also after a config reload; a newly opened window follows the rules again.

**Matchers:** `app_id`, `title`, `x11_class`, `x11_instance`, `backend`, `dialog` and `exclude_*`.

**Properties:** `output`, `x`, `y`, `center`, `width`, `height`, `maximized`, `fullscreen`, `focus`, `depth`, `opacity`, `decorations`, `skip_taskbar`, `floating` and `always_on_top`.

</details>

<a name="ipc"></a>
### Touchscreen display assignment

In Settings → Input, select a connected touchscreen and its display. Automatic
mapping uses the backend association, then the built-in panel when applicable,
otherwise the desktop layout. An explicit assignment persists across restarts.
If its display is unavailable, touch delivery pauses until it returns.

To inspect or change an assignment from the command line:

```sh
rediwm-msg touchscreens
rediwm-msg touch-mapping <touchscreen-id> DP-1
rediwm-msg touch-mapping <touchscreen-id> auto
```

Replace the placeholder with the stable id reported by `touchscreens` and use
an available display name from `rediwm-msg outputs`. Devices without an
unambiguous stable identity cannot store assignments. The equivalent TOML
record is:

```toml
[[input_device]]
id = "<touchscreen-id>"
output = "DP-1"
```

Omit `output` to restore automatic mapping. The Settings and IPC commands save
changes to the configuration automatically.

## 🔌 Scriptable desktop

Inspect and automate the desktop using the JSON IPC and `rediwm-msg`:

```sh
rediwm-msg outputs
rediwm-msg output-config DP-1 --scale 1.5
rediwm-msg notifications
```

The default socket path is `$XDG_RUNTIME_DIR/rediwm-<WAYLAND_DISPLAY>.sock`. Override it with `REDIWM_SOCKET`; its parent directory must remain private. See the [IPC protocol reference](src/ipc/protocol.zig).

<details>
<summary><b>📡 Wire format and request examples</b></summary>

Version 1 of the IPC protocol exchanges newline-delimited UTF-8 JSON, with one request or response on each line. Command names are case-sensitive `snake_case`.

```json
{"version":1,"id":1,"command":"windows"}
{"version":1,"id":2,"command":"move_cursor","params":{"x":100,"y":200}}
```

</details>

**Automation is opt-in.** Synthetic input and pixel reads require `automation = true` in `[ipc]` or `REDIWM_IPC_AUTOMATION=1`. All IPC requests are refused while the desktop is locked.

<a name="documentation"></a>
## 📚 Documentation

| Explore | What is inside |
| :--- | :--- |
| [Security](SECURITY.md) | Security boundaries and design decisions |
| [Testing](TESTING.md) | Unit and headless integration tests |
| [Installation and packaging](docs/installation.md) | Custom prefixes and distribution packages |
| [NixOS](docs/nix.md) | Flake and NixOS module |
| [FreeBSD](docs/plans/freebsd.md) | FreeBSD development notes |
| [Rendering backends](docs/plans/rendering-backend.md) | Renderer qualification and measurements |
| [D-Bus transport](src/dbus/README.md) | D-Bus integration |
| [Polkit agent](src/polkit/README.md) | Polkit integration |
| [IPC protocol](src/ipc/protocol.zig) | Command and message reference |

### Credits

Fonts: **Manrope** and **JetBrains Mono** (SIL OFL 1.1). Cursor theme: [phinger-cursors](https://github.com/phisch/phinger-cursors) (CC BY-SA 4.0).

<a name="license"></a>
### License

Original RediWM code is dual-licensed under [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE), at your option. Bundled fonts (`assets/fonts`) retain their SIL OFL 1.1 licence and bundled cursors (`assets/cursors`) retain CC BY-SA 4.0.
