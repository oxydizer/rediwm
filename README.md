<a name="top"></a>
<div align="center">
  <img src="docs/screenshots/hero.png" alt="RediWM 0.4: the Start menu projected from the taskbar over Files, Editor and Terminal tabs in one window" width="100%" />
  <h3>A complete desktop. A lighter footprint.</h3>
  <p>An independent Wayland desktop environment for Linux and FreeBSD.</p>
  <a href="#installation"><img src="https://img.shields.io/badge/TRY_REDIWM-ED233E?style=for-the-badge&amp;logo=linux&amp;logoColor=white" alt="TRY REDIWM" /></a>
  <a href="https://rediwm.redios.org/"><img src="https://img.shields.io/badge/BROWSER_DEMO-303640?style=for-the-badge" alt="BROWSER DEMO" /></a>
  <a href="https://github.com/oxydizer/rediwm/discussions"><img src="https://img.shields.io/badge/JOIN_THE_DISCUSSION-303640?style=for-the-badge&amp;logo=github&amp;logoColor=white" alt="JOIN THE DISCUSSION" /></a>
  <br /><br />
  <a href="https://github.com/oxydizer/rediwm/releases/latest"><img src="https://img.shields.io/github/v/release/oxydizer/rediwm?style=flat-square&amp;color=ED233E&amp;labelColor=0B0E12&amp;label=release" alt="Latest release" /></a>
  <a href="https://github.com/oxydizer/rediwm/stargazers"><img src="https://img.shields.io/github/stars/oxydizer/rediwm?style=flat-square&amp;logo=github&amp;color=303640" alt="GitHub stars" /></a>
  <a href="#building-from-source"><img src="https://img.shields.io/badge/Zig-0.17-F7A41D?style=flat-square&amp;logo=zig&amp;logoColor=white&amp;labelColor=0B0E12" alt="Zig 0.17" /></a>
  <a href="#features"><img src="https://img.shields.io/badge/Desktop-Wayland-ED233E?style=flat-square&amp;logo=wayland&amp;logoColor=white&amp;labelColor=0B0E12" alt="Wayland" /></a>
  <a href="#installation"><img src="https://img.shields.io/badge/Linux-Supported-303640?style=flat-square&amp;logo=linux&amp;logoColor=white&amp;labelColor=0B0E12" alt="Linux" /></a>
  <a href="#freebsd"><img src="https://img.shields.io/badge/FreeBSD-Supported-ED233E?style=flat-square&amp;logo=freebsd&amp;logoColor=white&amp;labelColor=0B0E12" alt="FreeBSD" /></a>
  <a href="#architecture"><img src="https://img.shields.io/badge/Rendering-OpenGL_ES%20%7C%20Vulkan-303640?style=flat-square&amp;labelColor=0B0E12" alt="OpenGL ES and experimental Vulkan" /></a>
  <a href="https://gitlab.freedesktop.org/wlroots/wlroots"><img src="https://img.shields.io/badge/wlroots-0.20-ED233E?style=flat-square&amp;labelColor=0B0E12" alt="wlroots 0.20" /></a>
  <a href="#license"><img src="https://img.shields.io/badge/License-MIT%20OR%20Apache--2.0-303640?style=flat-square&amp;labelColor=0B0E12" alt="MIT or Apache 2.0" /></a>
  <br /><br />
  <a href="#whats-new"><b>New in 0.4</b></a> &nbsp;·&nbsp;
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

**RediWM** is an independent, open-source Wayland desktop environment built in Zig and C. It has its own compositor, desktop shell, UI toolkit and native applications.

Lightweight desktops don't have to look dated or do less. RediWM combines fluid animations, distinctive themes and a complete everyday desktop with low CPU and memory use.

Use floating windows, dynamic tiling, scrolling layouts or spatial navigation, and mix them on one monitor with Split Mode. Snap a window by clicking its frame. Put Files, Editor and Terminal tabs in one window. The desktop adapts to how you work.

RediWM covers the whole session, from the boot splash to logout. Logging in, managing files, editing text, using a terminal, playing music or watching a video all feel like one desktop, without assembling it from separate shell components.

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

<!-- Replace with the 0.4 promo video: edit README.md on github.com and drag the .mp4 here. -->
https://github.com/user-attachments/assets/a9f8529d-19c4-4a45-a4be-95a184bde15f

<a name="whats-new"></a>
## ✨ New in 0.4

<table width="100%">
  <tr>
    <td width="50%" valign="top">
      <img src="docs/screenshots/start-menu.png" alt="The Start menu opening as a beam of light from the taskbar" width="100%" />
      <h3>A shell made of light</h3>
      Start, taskbar popups and live window previews open as a beam of light from the item you clicked. The control under the pointer is projected too. Choose Smoke, Frosted glass or Clear Air; in Clear Air, taskbar text adjusts its contrast to the wallpaper.
    </td>
    <td width="50%" valign="top">
      <img src="docs/screenshots/tabs.png" alt="Files, Editor and Terminal as tabs of one window" width="100%" />
      <h3>Different apps, one window</h3>
      Files, Editor and Terminal tabs share one titlebar strip. Drag a tab into another window, or tear it off into a window of its own.
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <img src="docs/screenshots/launcher.png" alt="The Super+Space launcher finding apps, open windows and commands" width="100%" />
      <h3>New Start menu and launcher</h3>
      Pinned and recent tiles, an A–Z list, and live previews of each app's windows. <kbd>Super</kbd> + <kbd>Space</kbd> searches apps, open windows and window commands in one place.
    </td>
    <td width="50%" valign="top">
      <img src="docs/screenshots/window-grid.png" alt="The window grid open over a window" width="100%" />
      <h3>The frame is the control</h3>
      Border controls turn the window frame into the controls: click an edge to snap to a half, a corner for a quarter, the top to maximize. <kbd>Super</kbd>+click opens the window grid.
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <img src="docs/screenshots/media.png" alt="The volume popup with a media player card" width="100%" />
      <h3>Media built in</h3>
      A native MPRIS controller, working media keys, and a player card with seeking in the volume popup. The audio and video players work with <code>playerctl</code>.
    </td>
    <td width="50%" valign="top">
      <img src="docs/screenshots/desktop.png" alt="Desktop with sticky notes, drives and the Clock app kept on top" width="100%" />
      <h3>A seamless start</h3>
      With Plymouth and the RediWM display manager, the boot splash, greeter and desktop can hand off without a black flash. The handoff also supports HDR on compatible setups.
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>Build your own theme</h3>
      The native <a href="docs/wiki/Theme.md#making-a-theme-the-theme-editor">Theme Editor</a> edits colors, lighting and relief. See changes on sample controls or in a separate RediWM preview session before applying the theme to your desktop.
    </td>
    <td width="50%" valign="top">
      <h3>Find files without knowing the name</h3>
      Filter Files by modified date, location or size, with or without a name. Active filters and the result count stay visible in the status bar.
    </td>
  </tr>
</table>

Also new: the **Clock** app with up to four world clocks in the taskbar calendar, the Editor’s sliding Find and Replace drawer, **Always on Top** (Firefox Picture-in-Picture stays on top on its own), **sticky notes**, drag and drop on the desktop, hardware video encoding in the recorder, the **Phinger Neumorph** cursors, opt-in [clipboard history](docs/wiki/Using-RediWM.md#clipboard-history), and background session logging and settings writes to reduce stalls under disk load. Read the [full release notes](https://github.com/oxydizer/rediwm/releases/latest).

<a name="features"></a>
## Features

### Window management

- **Classic and Canvas:** freely arrange, resize and overlap windows. Canvas adds pan, zoom and Panorama Mode.
- **Tiling:** organize windows automatically for a more structured workflow.
- **Scrolling:** move through a scrollable strip of windows.
- **Split Mode:** use different window management modes on the same monitor.
- **Border controls and the window grid:** snap, maximize and minimize from the window frame, or open the keypad-ordered grid with <kbd>Super</kbd>+click. In Scrolling mode, use a neighboring window’s rim to swap or stack it without taking keyboard focus. Drag the shared divider to resize adjacent tiles together.
- **Tabs and stacking:** tabs from different RediWM apps share one window. Any window can stay Always on Top or float.
- **Window interactions:** linear, circular or cover-flow window switching, window zoom and custom animations.

### Everyday desktop essentials

<table width="100%">
  <tr>
    <td width="33%" valign="top"><h3>Desktop shell</h3>Taskbar with live previews, Start menu, launcher, dock, desktop icons, drives and sticky notes, plus graphical settings, all designed together.</td>
    <td width="34%" valign="top"><h3>Boot, lock and login</h3>Plymouth splash themes, the optional <code>rediwm-dm</code> display manager and greeter, PAM authentication and screen locking, with a flicker-free handoff on supported setups.</td>
    <td width="33%" valign="top"><h3>Notifications</h3>Notification actions, images and do-not-disturb controls.</td>
  </tr>
  <tr>
    <td width="33%" valign="top"><h3>Media</h3>Media keys, a per-app mixer, device selection and a player card in the volume popup.</td>
    <td width="34%" valign="top"><h3>Displays</h3>Multiple monitors, HDR10, night light, and sharp X11 apps on HiDPI displays through native Xwayland scaling.</td>
    <td width="33%" valign="top"><h3>Capture</h3>Screenshots and screen recording with VA-API or NVENC hardware encoding, including from HDR displays.</td>
  </tr>
</table>

Keep using your favorite Wayland and Xwayland applications. RediWM also supports tools such as `wlr-randr`, `kanshi`, `swaylock`, `swayidle`, `grim`, `wf-recorder`, `wayvnc`, `playerctl` and docks.

<a name="built-in-apps"></a>
## 📦 Native applications

RediWM comes with its own applications, built on a shared UI toolkit and visual language. Each one is a standalone application in its own process, not a utility built into the compositor.

| Everyday tools | Media & documents | System & development |
| :--- | :--- | :--- |
| File manager | Audio player | Git client |
| Terminal emulator | Video player | Torrent client |
| Text editor | Image viewer | System monitor |
| Calculator | PDF viewer | Settings |
| Clock | Screen recorder | Theme Editor and theme installer |

The [Apps and Services](docs/wiki/Apps-and-Services.md) page describes each application, including Clock and sticky notes.

<table align="center" width="100%">
  <tr>
    <th width="50%" align="center">📁 File manager</th>
    <th width="50%" align="center">⚙️ Settings</th>
  </tr>
  <tr>
    <td width="50%" align="center" valign="middle"><a href="docs/screenshots/files.png"><img src="docs/screenshots/files.png" alt="RediWM file manager with search filters" width="440" /></a></td>
    <td width="50%" align="center" valign="middle"><a href="docs/screenshots/settings.png"><img src="docs/screenshots/settings.png" alt="RediWM Settings" width="440" /></a></td>
  </tr>
  <tr>
    <th width="50%" align="center">📝 Text editor</th>
    <th width="50%" align="center">⏰ Clock</th>
  </tr>
  <tr>
    <td width="50%" align="center" valign="middle"><a href="docs/screenshots/editor.png"><img src="docs/screenshots/editor.png" alt="RediWM text editor" width="440" /></a></td>
    <td width="50%" align="center" valign="middle"><a href="docs/screenshots/clock.png"><img src="docs/screenshots/clock.png" alt="RediWM Clock" width="440" /></a></td>
  </tr>
  <tr>
    <th width="50%" align="center">📊 System monitor</th>
    <th width="50%" align="center">🖼️ Image and PDF viewer</th>
  </tr>
  <tr>
    <td width="50%" align="center" valign="middle"><a href="docs/screenshots/system-monitor.png"><img src="docs/screenshots/system-monitor.png" alt="RediWM system monitor" width="440" /></a></td>
    <td width="50%" align="center" valign="middle"><a href="docs/screenshots/viewer.png"><img src="docs/screenshots/viewer.png" alt="RediWM image and PDF viewer" width="440" /></a></td>
  </tr>
</table>

<a name="themes"></a>
## 🎨 Make it your desktop

Choose from bundled themes ranging from soft relief and glass to retro, and adjust decorations, cursors and animations in Settings. Open **Theme Editor** from the launcher to build or remix a theme. Edit visually or in TOML, and use **Preview session** to try the draft without changing your active theme. See the [theme guide](docs/wiki/Theme.md#making-a-theme-the-theme-editor).

[![Theme Editor with a live widget preview](docs/screenshots/theme-editor.png)](docs/screenshots/theme-editor.png)

<table align="center" width="100%">
  <tr>
    <td width="50%" align="center" valign="middle"><a href="docs/screenshots/theme-1.png"><img src="docs/screenshots/theme-1.png" alt="RediWM theme: Amber Dusk" width="440" /></a></td>
    <td width="50%" align="center" valign="middle"><a href="docs/screenshots/theme-2.png"><img src="docs/screenshots/theme-2.png" alt="RediWM theme: Graphite Scarlet" width="440" /></a></td>
  </tr>
  <tr>
    <td width="50%" align="center" valign="middle"><a href="docs/screenshots/theme-3.png"><img src="docs/screenshots/theme-3.png" alt="RediWM theme: Arctic Blue" width="440" /></a></td>
    <td width="50%" align="center" valign="middle"><a href="docs/screenshots/theme-4.png"><img src="docs/screenshots/theme-4.png" alt="RediWM theme: Classic 95" width="440" /></a></td>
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

The compositor and built-in shell still share one process. The separate `rediwm-session` supervisor manages the session and writes its logs off the compositor’s event loop. The integrated session does **not** mean all applications share the compositor's process. The file manager, terminal, calculator and other native applications run independently.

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

Wayland, wayland-protocols, xkbcommon, libxcb (including xcb-xinput), pixman, libdrm, GBM, libudev, FreeType, HarfBuzz, Fontconfig, librsvg/GdkPixbuf, PangoCairo, libinput, PAM, libpulse, libpipewire-0.3, Poppler GLib, libarchive, libjpeg, libpng, libwebp, FFmpeg (libavformat, libavcodec, libavutil, libswscale, libswresample), libva, CUPS and GNU Readline.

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
| <kbd>Super</kbd> + <kbd>Space</kbd> | Open the centred launcher |
| <kbd>Super</kbd> + <kbd>V</kbd> | Open [clipboard history](docs/wiki/Using-RediWM.md#clipboard-history) when enabled |
| <kbd>Super</kbd> + <kbd>T</kbd> / <kbd>E</kbd> / <kbd>B</kbd> | Terminal / Files / browser |
| <kbd>Super</kbd> + <kbd>Q</kbd> / <kbd>F</kbd> / <kbd>M</kbd> | Close / fullscreen / maximise |
| <kbd>Super</kbd> + <kbd>Shift</kbd> + <kbd>arrows</kbd> | Tile to halves and quarters |
| <kbd>Super</kbd> + click, <kbd>Super</kbd> + <kbd>G</kbd> | Open the window grid |
| <kbd>Super</kbd> + <kbd>←</kbd> <kbd>→</kbd> <kbd>↑</kbd> <kbd>↓</kbd> | Slide to the neighboring desktop |
| <kbd>Super</kbd> + <kbd>Ctrl</kbd> + <kbd>arrows</kbd> | Focus the window in that direction |
| <kbd>Super</kbd> + <kbd>P</kbd> | Toggle Panorama Mode |
| <kbd>Alt</kbd> + <kbd>Tab</kbd> | Switch windows |
| <kbd>Super</kbd> + <kbd>1…5</kbd> or <kbd>=</kbd> / <kbd>-</kbd> / <kbd>0</kbd> | Zoom a window |
| <kbd>Super</kbd> + <kbd>Shift</kbd> + <kbd>=</kbd> / <kbd>-</kbd> / <kbd>0</kbd> | Zoom the desktop |
| <kbd>Super</kbd> + <kbd>L</kbd> | Lock the screen |
| <kbd>Ctrl</kbd> + <kbd>Shift</kbd> + <kbd>S</kbd> / <kbd>Print</kbd> | Capture picker / full-screen screenshot |
| <kbd>Ctrl</kbd> + <kbd>Shift</kbd> + <kbd>R</kbd> | Start or stop a screen recording |
| <kbd>Super</kbd> + <kbd>Z</kbd> | Undo the last window move or resize |
| <kbd>Super</kbd> + <kbd>Shift</kbd> + <kbd>E</kbd> | Quit RediWM |

The media keys control the active player. Configure shortcuts in `[keybinds]` and assign `"noop"` to disable one. See [Using RediWM](docs/wiki/Using-RediWM.md#keys) for the full list.

<a name="configuration"></a>
## 🎛️ Configuration

Personalize the desktop in Settings or edit its TOML configuration file:

```text
$XDG_CONFIG_HOME/rediwm/config.toml
```

RediWM creates documented defaults on first launch. Changes reload when the file is saved; invalid configurations leave the last successfully loaded settings in effect. Use `REDIWM_CONFIG` to select another configuration path. The [configuration reference](docs/wiki/Configuration.md) describes every key.

To select a renderer, go to **Settings → Displays → Graphics & Rendering**. The experimental Vulkan backend requires a new login session (`renderer = "vulkan"` in `[compositor]`). Automatic selection currently uses OpenGL ES 2.0. See [renderer measurements and qualification status](docs/plans/rendering-backend.md).

<details>
<summary><b>🗂️ Configuration sections</b></summary>

`[theme]` · `[input]` · `[input_method]` · `[compositor]` · `[region]` · `[idle]` · `[night_light]` · `[notifications]` · `[desktop]` · `[polkit]` · `[ipc]` · and more.

</details>

<details>
<summary><b>🪟 Per-window rules and a Picture-in-Picture example</b></summary>

Window rules match using glob patterns. For each property, the last matching rule wins.

Firefox's Picture-in-Picture window floats, stays **Always on Top** and opens without taking focus, so a video can play over a fullscreen game. This also covers Floorp and the Flatpak, Wayland and X11 builds of Firefox. The built-in rule matches the English title `Picture-in-Picture`, so a localized Firefox is not matched. Chromium-based browsers need a rule of your own, matched on the title alone; check the window first with `rediwm-msg windows`:

```toml
[[window_rules]]
title = "Picture in picture"   # Chromium, Chrome, Brave, Edge, Vivaldi (en-US)
always_on_top = true
floating = true
focus = false
```

Any window can be kept on top from its window menu (taskbar button, dock or titlebar icon) or with `rediwm-msg set-always-on-top <id> on`. That choice lasts until the window closes and wins over the rules.

**Matchers:** `app_id`, `title`, `x11_class`, `x11_instance`, `backend`, `dialog` and `exclude_*`.

**Properties:** `output`, `x`, `y`, `center`, `width`, `height`, `maximized`, `fullscreen`, `focus`, `depth`, `opacity`, `decorations`, `skip_taskbar`, `floating` and `always_on_top`.

</details>

Touchscreens are assigned to a display in **Settings → Input** or with `rediwm-msg touch-mapping`; see [Touchscreens](docs/wiki/Using-RediWM.md#touchscreens).

<a name="ipc"></a>
## 🔌 Scriptable desktop

Inspect and automate the desktop using the JSON IPC and `rediwm-msg`:

```sh
rediwm-msg outputs
rediwm-msg output-config DP-1 --scale 1.5
rediwm-msg open-launcher
rediwm-msg windows
rediwm-msg set-always-on-top 12 on
```

The default socket path is `$XDG_RUNTIME_DIR/rediwm-<WAYLAND_DISPLAY>.sock`. Override it with `REDIWM_SOCKET`; its parent directory must remain private. See the [`rediwm-msg` guide](docs/wiki/rediwm-msg.md) and the [command reference](docs/wiki/IPC-Commands.md).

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
| [Getting started](docs/wiki/Getting-Started.md) | First steps after installing |
| [Using RediWM](docs/wiki/Using-RediWM.md) | Shortcuts, desktop modes, window controls and tabs |
| [Apps and Services](docs/wiki/Apps-and-Services.md) | The native applications and desktop services |
| [Boot splash](docs/wiki/Boot-Splash.md) | Plymouth themes and the seamless boot and logout |
| [Themes](docs/wiki/Theme.md) and [Configuration](docs/wiki/Configuration.md) | Every theme token and configuration key |
| [IPC](docs/wiki/IPC.md) | Automation with `rediwm-msg` |
| [Security](SECURITY.md) | Security boundaries and design decisions |
| [Testing](TESTING.md) | Unit and headless integration tests |
| [Installation and packaging](docs/installation.md) | Custom prefixes and distribution packages |
| [NixOS](docs/nix.md) | Flake and NixOS module |
| [FreeBSD](docs/plans/freebsd.md) | FreeBSD development notes |
| [Rendering backends](docs/plans/rendering-backend.md) | Renderer qualification and measurements |

### Credits

Fonts: **Manrope** and **JetBrains Mono** (SIL OFL 1.1). Cursor themes: **Phinger Neumorph**, based on [phinger-cursors](https://github.com/phisch/phinger-cursors) (CC BY-SA 4.0).

<a name="license"></a>
### License

Original RediWM code is dual-licensed under [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE), at your option. Bundled fonts (`assets/fonts`) retain their SIL OFL 1.1 license and bundled cursors (`assets/cursors`) retain CC BY-SA 4.0.
