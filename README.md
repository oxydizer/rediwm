<div align="center">

# RediWM

**Put the window border to work.**

An independent Wayland desktop for Linux and FreeBSD.<br>
Built in Zig and C, with its own shell, toolkit, and apps.

[![AUR](https://img.shields.io/aur/version/rediwm?label=AUR&logo=archlinux&logoColor=white&color=1793D1)](https://aur.archlinux.org/packages/rediwm)
[![AUR Git](https://img.shields.io/aur/version/rediwm-git?label=AUR%20git&logo=archlinux&logoColor=white&color=1793D1)](https://aur.archlinux.org/packages/rediwm-git)

**[Try it in your browser](https://rediwm.redios.org/)** · **[Install RediWM](#installation)** · [Releases](https://github.com/oxydizer/rediwm/releases)

</div>

![The RediWM desktop with Start projected over a group of Files, Editor, and Terminal tabs](docs/screenshots/hero.png)

**Watch RediWM 0.4 in motion.**

https://github.com/user-attachments/assets/c178aa61-dca9-4b3a-85f0-e080396f6baf

<a name="whats-new"></a>
<a name="features"></a>

## A window frame you can use

In **Border mode**, click an edge to tile a window to a half, or a corner to give it a quarter. In **Scrolling**, grab the seam between tiles to resize both together. You can even swap a neighboring window without moving your keyboard focus away from the one you’re using.

<table>
<tr>
<td width="50%"><img src="docs/screenshots/window-grid.png" alt="The keypad-ordered window grid over an Editor window" /><br><b>Snap by number.</b> Super+G opens the grid. The numbers match your numpad.</td>
<td width="50%"><img src="docs/screenshots/tabs.png" alt="Files, Editor, and Terminal sharing one tab bar" /><br><b>Tab the task, not just the app.</b> Drag Files into the same window as Editor and Terminal. Tear it off when you need it on its own again.</td>
</tr>
</table>

Prefer floating windows? Use **Classic**. Want to pan and zoom around an arrangement? Use **Canvas**. RediWM also has automatic tiling, and Split Mode lets you mix layouts on one monitor. [See how the layouts work](docs/wiki/Using-RediWM.md).

## Start where you clicked

In the projection style, Start opens like light spilling out of the taskbar. Press **Super+Space** when your hands are on the keyboard: the launcher searches apps, open windows, and window commands. An app’s live previews show which window you’re about to switch to.

![Start projected from the taskbar](docs/screenshots/start-menu.png)

The taskbar also gives you a per-app mixer and a player card you can seek from, without switching windows.

[See the volume popup](docs/screenshots/media.png) · [See the desktop with Clock and sticky notes](docs/screenshots/desktop.png) · [What changed in 0.4](https://github.com/oxydizer/rediwm/releases/latest)

<a name="built-in-apps"></a>

## The apps feel like they belong here

In **Files**, filter by modification date, location, or size even when you can’t remember the name. In **Editor**, Find and Replace slides out from below the tabs. Add cities in **Clock** and see up to four of them in the taskbar calendar.

<table>
<tr>
<td width="50%"><img src="docs/screenshots/files.png" alt="RediWM Files with its search controls" /><br><b>Files</b></td>
<td width="50%"><img src="docs/screenshots/editor.png" alt="RediWM Editor" /><br><b>Editor</b></td>
</tr>
</table>

[See Clock](docs/screenshots/clock.png) · [All native apps and services](docs/wiki/Apps-and-Services.md)

Terminal, PDF and image viewing, audio and video playback, and screen recording come with the desktop. Your usual Wayland and Xwayland apps still run alongside them.

<a name="themes"></a>

## Try a theme without switching to it

Change colors, lighting, and relief in **Theme Editor**. Its preview session opens a separate RediWM desktop, so you can open real windows and see how the theme behaves before applying it.

![The Theme Editor with a live widget preview](docs/screenshots/theme-editor.png)

[See Settings](docs/screenshots/settings.png) · [Theme guide](docs/wiki/Theme.md#making-a-theme-the-theme-editor)

<a name="installation"></a>

## Get RediWM

### Arch Linux, CachyOS, Artix and other Arch-based distributions

RediWM is available from the [Arch User Repository (AUR)](https://aur.archlinux.org/packages/rediwm).

Install the stable release with **paru**:

```sh
paru -S rediwm
```

Or with **yay**:

```sh
yay -S rediwm
```

| Package | Description |
| :--- | :--- |
| [rediwm](https://aur.archlinux.org/packages/rediwm) | Latest packaged stable release. Recommended for daily use. |
| [rediwm-git](https://aur.archlinux.org/packages/rediwm-git) | Latest development build from the master branch. |

<details>
<summary><b>Install the latest development build</b></summary>

Get the latest features and fixes directly from the master branch with `rediwm-git`.

```sh
paru -S rediwm-git
```

Or with yay:

```sh
yay -S rediwm-git
```

Development builds may be less stable. Choose either `rediwm` or `rediwm-git`.

</details>

<details>
<summary><b>Install without an AUR helper</b></summary>

Make sure `git` and `base-devel` are installed.

```sh
sudo pacman -S --needed git base-devel
```

Clone the AUR package and review the PKGBUILD:

```sh
git clone https://aur.archlinux.org/rediwm.git
cd rediwm
less PKGBUILD
```

Build and install the package:

```sh
makepkg -si
```

For the development build, replace `rediwm` with `rediwm-git` in the clone URL and directory name.

</details>

### Prebuilt Linux installer

**Debian · Ubuntu · Fedora · Arch Linux and derivatives**

Install a prebuilt release using the project installer:

```sh
curl -fsSL https://rediwm.redios.org/install.sh | sh
```

You can [review the installer](https://rediwm.redios.org/install.sh) before running it. The RediWM display manager is optional.

<details>
<summary><b>Include the optional RediWM display manager</b></summary>

```sh
curl -fsSL https://rediwm.redios.org/install.sh | sh -s -- --dm
```

</details>

### Other distributions and platforms

<details>
<summary><b>openSUSE Tumbleweed · Build from source</b></summary>

Tumbleweed uses a source build with the system wlroots 0.20 package. There is no prebuilt openSUSE archive. To install v0.4.3 on a fresh checkout, run the installer from that release with `--build`.

```sh
curl -fsSL https://raw.githubusercontent.com/oxydizer/rediwm/v0.4.3/scripts/install.sh | REDIWM_REF=v0.4.3 sh -s -- --build
```

The installer uses Zypper for build dependencies, including FFmpeg and libva. Leave `REDIWM_PRIVATE_WLROOTS` disabled on openSUSE. If you already have a RediWM source checkout, the installer reuses it; update that checkout first.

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

<a name="architecture"></a>

## How it fits together

The compositor and shell share a process. Native apps run separately and use the same UI toolkit. The session supervisor keeps disk logging off the compositor’s event loop. OpenGL ES is the default renderer; Vulkan is experimental. RediWM supports HDR10 on compatible displays and can hand off from Plymouth to the desktop without a black flash on supported setups.

<a name="building-from-source"></a>

<details>
<summary><b>Build from source and try it nested</b></summary>

The build requires **Zig 0.17**, **wlroots 0.20**, Python 3 and the libraries listed below. To build with optional Vulkan support, install the Vulkan headers and loader and use a Vulkan-enabled build of wlroots. The standard build includes the SPIR-V binaries stored in the repository.

<details>
<summary><b>Full dependency list</b></summary>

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

</details>

<a name="keyboard-shortcuts"></a>
<a name="configuration"></a>
<a name="ipc"></a>
<a name="documentation"></a>

## Keep exploring

| Looking for | Start here |
| :--- | :--- |
| First login, layouts, tab groups, and shortcuts | [Getting started](docs/wiki/Getting-Started.md) · [Using RediWM](docs/wiki/Using-RediWM.md) |
| Settings, live TOML config, and per-window rules | [Configuration](docs/wiki/Configuration.md) |
| JSON automation and `rediwm-msg` | [IPC guide](docs/wiki/IPC.md) · [Command reference](docs/wiki/IPC-Commands.md) |
| Boot splash, rendering, and testing | [Plymouth](docs/wiki/Boot-Splash.md) · [Renderer notes](docs/plans/rendering-backend.md) · [Testing](TESTING.md) |
| Security and contributions | [Security design](SECURITY.md) · [Pull requests](https://github.com/oxydizer/rediwm/pulls) |

<a name="community"></a>

**Running RediWM on your machine?** [Show us your desktop](https://github.com/oxydizer/rediwm/discussions/categories/show-and-tell), [ask a question](https://github.com/oxydizer/rediwm/discussions/categories/q-a), or [report a bug](https://github.com/oxydizer/rediwm/issues). For bugs, the OS, GPU, RediWM version, and steps to reproduce help most. Development is AI-assisted; contributions and testing are welcome.

<a name="license"></a>

## Credits and license

RediWM is dual-licensed under [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE). Bundled fonts Manrope and JetBrains Mono retain their SIL OFL 1.1 license. Phinger Neumorph is based on [phinger-cursors](https://github.com/phisch/phinger-cursors) and retains CC BY-SA 4.0.
