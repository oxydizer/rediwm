<a name="top"></a>
<div align="center">

  <img src="https://github.com/user-attachments/assets/0c8ab1b7-32f7-4f7a-b5d5-715cccc6d0b9" alt="RediWM — One process. A whole desktop." width="100%" />
  <br /><br />
  <a href="#installation"><img src="https://img.shields.io/badge/TRY_REDIWM-ED233E?style=for-the-badge&amp;logo=linux&amp;logoColor=white" alt="TRY REDIWM" /></a>
  <a href="https://rediwm.redios.org/"><img src="https://img.shields.io/badge/BROWSER_DEMO-303640?style=for-the-badge" alt="BROWSER DEMO" /></a>
  <a href="https://github.com/oxydizer/rediwm/discussions"><img src="https://img.shields.io/badge/JOIN_THE_DISCUSSION-303640?style=for-the-badge&amp;logo=github&amp;logoColor=white" alt="JOIN THE DISCUSSION" /></a>
  <br /><br />
  <a href="https://github.com/oxydizer/rediwm/stargazers"><img src="https://img.shields.io/github/stars/oxydizer/rediwm?style=flat-square&amp;logo=github&amp;color=ED233E" alt="GitHub stars" /></a>
  <a href="#building-from-source"><img src="https://img.shields.io/badge/Zig-0.17-F7A41D?style=flat-square&amp;logo=zig&amp;logoColor=white&amp;labelColor=0B0E12" alt="Zig 0.17" /></a>
  <a href="https://gitlab.freedesktop.org/wlroots/wlroots"><img src="https://img.shields.io/badge/wlroots-0.20-ED233E?style=flat-square&amp;labelColor=0B0E12" alt="wlroots 0.20" /></a>
  <a href="#features"><img src="https://img.shields.io/badge/Desktop-Wayland-ED233E?style=flat-square&amp;logo=wayland&amp;logoColor=white&amp;labelColor=0B0E12" alt="Wayland" /></a>
  <a href="#license"><img src="https://img.shields.io/badge/License-MIT%20OR%20Apache--2.0-303640?style=flat-square&amp;labelColor=0B0E12" alt="MIT or Apache 2.0" /></a>
  <br /><br />
  <a href="#features"><b>Features</b></a> &nbsp;·&nbsp;
  <a href="#themes"><b>Screenshots</b></a> &nbsp;·&nbsp;
  <a href="#built-in-apps"><b>Built-in apps</b></a> &nbsp;·&nbsp;
  <a href="#keyboard-shortcuts"><b>Shortcuts</b></a> &nbsp;·&nbsp;
  <a href="#configuration"><b>Configuration</b></a> &nbsp;·&nbsp;
  <a href="#ipc"><b>IPC</b></a> &nbsp;·&nbsp;
  <a href="#documentation"><b>Docs</b></a>

</div>

**RediWM** is a lightweight Wayland desktop built in Zig on top of [wlroots](https://gitlab.freedesktop.org/wlroots/wlroots). The compositor, desktop shell and everyday built-in apps work together in one process, giving you a familiar desktop without having to assemble one yourself.

No separate bar to configure. No launcher to bolt on. No notification daemon to wire up. **Built together. Not bolted together.**

<table width="100%">
  <tr>
    <td width="25%" align="center" valign="top"><h3>1–2s</h3><b>From start to desktop</b></td>
    <td width="25%" align="center" valign="top"><h3>1 process</h3><b>Compositor + desktop shell</b></td>
    <td width="25%" align="center" valign="top"><h3>&lt; 200 MB</h3><b>Idle RAM usage</b></td>
    <td width="25%" align="center" valign="top"><h3>&lt; 1% CPU</h3><b>Idle CPU usage</b></td>
  </tr>
</table>
<p align="center"><sub>Project-reported performance. Results vary by system.</sub></p>

https://github.com/user-attachments/assets/a9f8529d-19c4-4a45-a4be-95a184bde15f

<a name="installation"></a>
## 🚀 Get RediWM

**Arch, Artix, CachyOS and other Arch derivatives · Debian · Ubuntu · Fedora**

```sh
curl -fsSL https://rediwm.redios.org/install.sh | sh
```

The installer uses a prebuilt release. RediWM's own display manager (`rediwm-dm`) is optional. You can [inspect the installer](https://rediwm.redios.org/install.sh) before running it.

**Not ready to install?** [Play with the interactive browser demo](https://rediwm.redios.org/) to explore the look and feel, or [build and run RediWM nested](#building-from-source) inside your existing Wayland session.

RediWM is actively developed. If you're trying it for the first time, we'd love to hear how it works on your hardware, what you like and what could be better.

<details>
<summary><b>Include the optional RediWM display manager</b></summary>

```sh
curl -fsSL https://rediwm.redios.org/install.sh | sh -s -- --dm
```

</details>

<details>
<summary><b>NixOS · x86_64</b></summary>

Use the [flake and NixOS module](docs/nix.md) instead of the shell installer. To build the package without setting up a login session:

```sh
nix build github:oxydizer/rediwm
```

</details>

[Build from source](#building-from-source) · [Installation and packaging](docs/installation.md) · [Ask the community](https://github.com/oxydizer/rediwm/discussions)

<div align="center">
  <p><b>Like the idea of a desktop built this way?</b><br />Give RediWM a ⭐ on GitHub to help others discover it, even if you're not ready to switch.</p>
</div>

<a name="features"></a>
## Why RediWM?

- **A desktop, not a DIY shell stack.** The taskbar, launcher, desktop icons, notifications and settings are integrated, alongside the built-in applications.
- **Make it yours.** Choose your appearance, adjust displays and shortcuts, and use tiled or stacked window layouts.
- **More ways to work.** Explore neighbouring workspaces, Panorama Mode and window or desktop zoom.
- **Keep your favourite tools.** RediWM works with `wlr-randr`, `kanshi`, `swaylock`, `swayidle`, `grim`, `wf-recorder`, `wayvnc` and docks.

<table width="100%">
  <tr>
    <td width="33%" valign="top"><h3>Sharp on HiDPI</h3>Native Xwayland scaling for crisp X11 apps on high-density screens.</td>
    <td width="34%" valign="top"><h3>Lock / Login</h3>PAM-backed authentication, plus an optional <code>rediwm-dm</code> display manager.</td>
    <td width="33%" valign="top"><h3>Notifications</h3>Integrated notifications with actions, images and do-not-disturb controls.</td>
  </tr>
  <tr>
    <td width="33%" valign="top"><h3>Night light</h3>Adjust your display's colour temperature.</td>
    <td width="34%" valign="top"><h3>Multi-monitor</h3>Work across multiple displays in one session.</td>
    <td width="33%" valign="top"><h3>Tiling / stacking</h3>Arrange your windows the way you prefer.</td>
  </tr>
</table>

<a name="themes"></a>
## Make it your desktop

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

<a name="built-in-apps"></a>
## Built-in apps

The everyday essentials are already part of the desktop, with a consistent look and feel.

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
    <th width="50%" align="center">Dock</th>
  </tr>
  <tr>
    <td width="50%" align="center" valign="middle"><a href="https://github.com/user-attachments/assets/68664e4d-fd05-481c-af06-3f29740397cc"><img src="https://github.com/user-attachments/assets/68664e4d-fd05-481c-af06-3f29740397cc" alt="RediWM system monitor" width="440" /></a></td>
    <td width="50%" align="center" valign="middle"><a href="https://github.com/user-attachments/assets/e9435010-4c3a-4424-bd56-c8a9e271ba11"><img src="https://github.com/user-attachments/assets/e9435010-4c3a-4424-bd56-c8a9e271ba11" alt="RediWM dock" width="440" /></a></td>
  </tr>
</table>

<a name="community"></a>
## Help shape RediWM

RediWM is being built in the open, and the community is already sharing ideas, proposing features and exploring new possibilities. We'd love you to be part of it.

You don't need to know Zig to contribute:

| If you want to… | Where to go |
| :--- | :--- |
| Suggest a feature or discuss an idea | [Ideas](https://github.com/oxydizer/rediwm/discussions/categories/ideas) |
| Show off your desktop, theme or setup | [Show and tell](https://github.com/oxydizer/rediwm/discussions/categories/show-and-tell) |
| Ask a question or get help | [Q&A](https://github.com/oxydizer/rediwm/discussions/categories/q-a) |
| Report a bug or compatibility problem | [Issues](https://github.com/oxydizer/rediwm/issues) |
| Improve the code or documentation | [Pull requests](https://github.com/oxydizer/rediwm/pulls) |

When reporting a problem, include your distribution, GPU, RediWM version and steps to reproduce it where possible.

<div align="center">
  <a href="https://github.com/oxydizer/rediwm/discussions"><img src="https://img.shields.io/badge/JOIN_THE_DISCUSSION-ED233E?style=for-the-badge&amp;logo=github&amp;logoColor=white" alt="JOIN THE DISCUSSION" /></a>
</div>

---

<a name="building-from-source"></a>
## Build it yourself

Requires **Zig 0.17**, **wlroots 0.20**, Python 3 and the development libraries below. For the optional Vulkan backend, install the Vulkan headers and loader and use a Vulkan-enabled wlroots. The standard build embeds the SPIR-V already in the repository.

<details>
<summary><b>📦 Full dependency list</b></summary>

Wayland, wayland-protocols, xkbcommon, libxcb (including xcb-xinput), pixman, FreeType, HarfBuzz, Fontconfig, librsvg/GdkPixbuf, PangoCairo, libinput, PAM, libpulse, libpipewire-0.3, Poppler GLib, libarchive, libjpeg, libpng, libwebp and GNU Readline.

</details>

Once the dependencies are installed:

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

For custom prefixes and distro packages, see [Installation layouts and packaging](docs/installation.md).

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
| <kbd>Ctrl</kbd> + <kbd>Shift</kbd> + <kbd>S</kbd> | Open the screenshot and video capture picker |
| <kbd>Print</kbd> | Take a full-screen screenshot |
| <kbd>Ctrl</kbd> + <kbd>Shift</kbd> + <kbd>R</kbd> | Choose a region or monitor to record, or stop recording |
| <kbd>Super</kbd> + <kbd>Z</kbd> | Undo the last window move or resize |
| <kbd>Super</kbd> + <kbd>Shift</kbd> + <kbd>E</kbd> | Quit RediWM |

Canvas keybindings are configured under `[keybinds]`. Use `"noop"` to disable a binding.

<a name="configuration"></a>
## 🎛️ Configuration

Manage your desktop in Settings, or edit the TOML configuration directly:

```text
$XDG_CONFIG_HOME/rediwm/config.toml
```

On the first run, RediWM generates documented defaults. Saving the file reloads the configuration; if parsing fails, the last valid configuration stays active. Override the file path with `REDIWM_CONFIG`.

To change the renderer, open **Settings → Displays → Graphics & Rendering**. Vulkan is experimental and takes effect at the next sign-in (`renderer = "vulkan"` under `[compositor]`). Automatic selection currently uses OpenGL ES 2.0. See the [renderer measurements and qualification status](docs/plans/rendering-backend.md).

<details>
<summary><b>🗂️ Configuration sections</b></summary>

`[theme]` · `[input]` · `[input_method]` · `[compositor]` · `[region]` · `[idle]` · `[night_light]` · `[notifications]` · `[desktop]` · `[polkit]` · `[ipc]` · and more.

</details>

<details>
<summary><b>🪟 Per-window rules and a Picture-in-Picture example</b></summary>

Rules use glob matching; the final matching rule for each property takes precedence.

```toml
[[window_rules]]
app_id = ["firefox", "chromium"]
title = "*Picture-in-Picture*"
opacity = 0.9
skip_taskbar = true
focus = false
```

**Matchers:** `app_id`, `title`, `x11_class`, `x11_instance`, `backend`, `dialog` and `exclude_*`.

**Properties:** `output`, `x`, `y`, `center`, `width`, `height`, `maximized`, `fullscreen`, `focus`, `depth`, `opacity`, `decorations` and `skip_taskbar`.

</details>

<a name="ipc"></a>
## 🔌 Scriptable

Automate and inspect your desktop via the JSON IPC using `rediwm-msg`:

```sh
rediwm-msg outputs
rediwm-msg output-config DP-1 --scale 1.5
rediwm-msg notifications
```

The socket lives at `$XDG_RUNTIME_DIR/rediwm-<WAYLAND_DISPLAY>.sock`, unless overridden by `REDIWM_SOCKET`; the containing directory must be private. See the [IPC protocol reference](src/ipc/protocol.zig).

<details>
<summary><b>📡 Wire format and request examples</b></summary>

IPC v1 uses newline-delimited UTF-8 JSON, with a request and response per line. Commands use case-sensitive `snake_case` names.

```json
{"version":1,"id":1,"command":"windows"}
{"version":1,"id":2,"command":"move_cursor","params":{"x":100,"y":200}}
```

</details>

**Automation is opt-in.** To enable synthetic input or pixel reads, set `automation = true` under `[ipc]` or `REDIWM_IPC_AUTOMATION=1`. IPC refuses all requests while the desktop is locked.

<a name="documentation"></a>
## 📚 Docs

| Explore | What is inside |
| :--- | :--- |
| [Security](SECURITY.md) | Security boundaries and design decisions |
| [Testing](TESTING.md) | Unit and headless integration tests |
| [Installation and packaging](docs/installation.md) | Custom prefixes and distribution packages |
| [NixOS](docs/nix.md) | Flake and NixOS module |
| [D-Bus transport](src/dbus/README.md) | D-Bus integration |
| [Polkit agent](src/polkit/README.md) | Polkit integration |
| [IPC protocol](src/ipc/protocol.zig) | Command and message reference |

### Credits

Fonts: **Manrope** and **JetBrains Mono** (SIL OFL 1.1). Cursor theme: [phinger-cursors](https://github.com/phisch/phinger-cursors) (CC BY-SA 4.0).

<a name="license"></a>
### License

RediWM's original code is available under your choice of [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE). Bundled fonts (`assets/fonts`) remain under SIL OFL 1.1; bundled cursors (`assets/cursors`) remain under CC BY-SA 4.0.

---

<div align="center">
  <h3>One process. A whole desktop.</h3>
  <p><b>RediWM</b> · Built in Zig · Powered by wlroots</p>
  <p><a href="#installation">Try RediWM</a> &nbsp;·&nbsp; <a href="https://rediwm.redios.org/">Website</a> &nbsp;·&nbsp; <a href="https://github.com/oxydizer/rediwm/discussions">Community</a> &nbsp;·&nbsp; <a href="#top">↑ Back to the top</a></p>
</div>
