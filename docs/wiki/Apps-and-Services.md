# Apps and Services

## Files (`rediwm-files`)

The file manager. Space opens images, PDFs and text files.

- **Git:** detects repos, subfolders and linked worktrees. The sidebar shows
  the branch and ahead/behind from what's known locally. Badges: M modified,
  A added, D deleted, R renamed, U conflict, ? untracked. Click the repo name
  to jump to its root. It never fetches or changes anything, and never runs a
  repo's own programs. A repo whose config names filter or Git LFS commands
  (think archives and USB sticks) is shown as a plain folder.
- **Archives:** browse ZIP, TAR (gz, bz2, xz, zstd) and 7z like folders. They're
  read-only. Opening a member extracts just that file to private temp storage
  that's removed on exit. Context menu has **Extract** and **Extract to...**.
  Name clashes ask Skip/Rename/Cancel, nothing is overwritten, and paths
  outside the destination are rejected. No passworded archives, links or
  special files yet.
- **Thumbnails:** JPEG and PNG are decoded without GdkPixbuf (it's slow and
  goes through sandboxed loaders). Shared freedesktop cache in
  `$XDG_CACHE_HOME/thumbnails`. `REDIWM_FILES_THUMBNAILS=0` turns them off.
- **Devices:** USB sticks and drives show up via UDisks2. Eject means unmount,
  the device stays listed, dimmed. `REDIWM_FILES_DEVICES=0` disables it.
- **Pins:** drop a folder on the PLACES sidebar to pin it. Stored one path per
  line in `$XDG_STATE_HOME/rediwm/files-places`.
- **Open/Save dialogs:** apps that ask the file chooser portal get Files as
  their dialog. It opens over the app's window, and clicking the app brings it
  back to the front until you're done, unless the app asked for a non-modal
  dialog. Dialogs for X11 apps open as windows of their own.
- Drag a file out and the window slides aside (`dodge_file_drags`).
- File and folder icons open with one click in list and icons view, with a hand
  cursor on hover. Names select; Ctrl/Shift clicks and dragging still work.
  Turn this off in Settings → General (`files_single_click_open`).
- MP3, FLAC and WAV files show a play button (list view: right of the name; icons
  view: over the icon on hover) and open in the built-in audio player,
  `rediwm-player`, unless you picked another default application in Open With.
  The player goes on through the folder, which is a live playlist (files added
  or removed join or leave it); the toolbar's Repeat button cycles off, all and
  one. Playback continues after Files closes and can be controlled from the
  volume popup, media keys or any MPRIS client such as `playerctl`. Turn this
  off in Settings → General (`files_audio_player`).

## Text editor (`rediwm-editor [FILE ...]`)

Tabs, one window per display. UTF-8 files up to 4 GiB (they must fit in free
memory), keeps BOM and line endings, asks before discarding changes. Only the
lines on screen are ever laid out, so opening, scrolling and Find stay fast on
huge files, and a single line of many megabytes is folded onto several rows.
Editing near the start of a very large file moves the rest of the text, which
costs a few milliseconds per 100 MB per keystroke.

| Keys | Action |
| --- | --- |
| Ctrl+N / O / S | new tab / open / save |
| Ctrl+Shift+S | save as |
| Ctrl+PageUp/Down | switch tabs |
| Ctrl+W | close tab |
| Ctrl+F, F3 | find |
| F10 | menu (Open Recent is a submenu: Right opens it) |

**Open Recent** (in the menu) lists the last ten text files that still exist,
newest first, from the same freedesktop history (`recently-used.xbel`) that
Files' Recent view uses, so files opened from Files or saved with Save As appear
too. **Clear Recent** forgets the text files in that history, which also removes
them from Files' Recent; other kinds of files stay.

## Images (`rediwm-images`) and PDF (`rediwm-pdf FILE`)

Files, Images and the editor also run on other Wayland compositors.

The PDF viewer is sandboxed with Landlock (ABI 3 or newer) and needs a
compositor with `security-context-v1`, which RediWM has. It refuses to parse
a document if it can't isolate itself. Each PDF gets its own viewer. Web links
copy their address instead of opening.

Print (toolbar button or Ctrl+P) opens the print dialog of xdg-desktop-portal
(GTK's, by default). A helper started before the sandbox hands the portal the
file you opened; the sandboxed parser can only ask it to print.

## Network settings

Settings → Network talks to NetworkManager over D-Bus; nothing here runs `nmcli`.

- **Details:** the wired adapter and the connected Wi-Fi network list IPv4 and
  IPv6 addresses, gateway, DNS servers, search domains, MAC, whether the
  profile is automatic or manual, and for Wi-Fi the security, signal, band and
  channel, link speed and access point. Address rows have a copy button.
- **Saved connections:** Wi-Fi and Ethernet have **Edit settings…**. It sets
  connect-automatically, IPv4 and IPv6 (Automatic, Manual with address,
  prefix and gateway, Link-local only, or Disabled), DNS (automatic or your own
  servers), MTU and metered, and writes them back to the profile. Only those
  keys change; secrets and everything else in the profile are left as they were.
  Saving reapplies the connection if it is in use. **Forget** (two clicks)
  deletes the profile, and the Wi-Fi row also has **Disconnect**.
- **Unlock:** changing a saved connection needs the polkit action
  `org.freedesktop.NetworkManager.settings.modify.system`. The page asks once
  without interaction when it opens. Where policy already allows it (the usual
  default for a local session) nothing shows; otherwise the page offers
  **Unlock**, like Services, which asks through your polkit agent.
- **VPN:** NetworkManager VPN and WireGuard connections are listed with
  Connect, Disconnect and Remove. Add one with your VPN's NetworkManager plugin
  or `nmcli connection import`. RediWM has no secret agent, so a VPN that asks
  for a password at connect time needs its credentials saved in the profile.
- **Proxy:** Off, Manual (HTTP, HTTPS, SOCKS and a bypass list) or Automatic (a
  script address). It is stored in GSettings `org.gnome.system.proxy`, which GTK
  and GIO apps and Firefox's "system proxy" read, so it needs the
  gsettings-desktop-schemas package. A manual proxy is also exported as
  `http_proxy`, `https_proxy`, `all_proxy` and `no_proxy` (both cases) to apps
  RediWM starts afterwards; Off and Automatic export nothing and leave your own
  login environment alone. Proxy credentials are not stored here.
- **Airplane mode** soft-blocks every radio through `/dev/rfkill`, so
  NetworkManager and BlueZ both follow. Turning it off puts each radio back as
  it was before. It is hidden where there is no rfkill, and disabled while a
  hardware switch is blocking a radio.

## Desktop

Icons and wallpaper from `~/Desktop`, on by default (`[desktop] enabled`). A
`.desktop` launcher only runs if it's installed, owned by root and executable,
or an exact copy of an installed entry. Anything else shows as a plain file
until you pick **Allow Launching** in its menu. The wallpaper comes from
`wallpaper` in the config, Settings, or `set_wallpaper` over IPC.

## Notifications

RediWM is the notification daemon. Actions, images, do-not-disturb, history.
Rules go in `[[notification_rules]]`. If you'd rather use dunst, set
`[notifications] daemon = "dunst"` and restart. Inspect and drive them over
IPC: `notifications`, `set_dnd`, `dismiss_notification`,
`invoke_notification_action`.

## Lock, login and polkit

- **Lock:** see [Using RediWM](Using-RediWM.md#locking). Locks never unlock
  because of a crash: after a crash while locked, `rediwm-session` locks again
  before the backend even starts.
- **Greeter / `rediwm-dm`:** the greeter is a lock that never unlocks, only
  `rediwm-dm` decides. It runs as an unprivileged user on its own VT. To use
  it: install with `--dm`, disable your current display manager,
  `sudo systemctl enable rediwm-dm`, reboot. Options in `/etc/rediwm/dm.conf`.
  It does no Xwayland, autostart, IPC, tray, portal or services.
- **Polkit:** RediWM is a polkit agent (`[polkit] enable`). Capture and screen
  sharing are refused during a prompt.
- **Accounts:** account management goes through `rediwm-accounts-helper` under
  `pkexec`. The compositor never runs as root.

## Screen capture and sharing

Press **Ctrl+Shift+S** and select **Video**, or press **Ctrl+Shift+R** to open
the picker in Video mode. Drag a region or select **Record Screen** to record
that monitor. Select **Stop recording** in the taskbar or press **Ctrl+Shift+R**
again to save a silent MP4 in `~/Videos`. The taskbar shows elapsed time
while recording. RediWM uses its bundled `rediwm-recorder` with the system
FFmpeg libraries.

`wlr-screencopy` and `ext-image-copy-capture` work (grim, wf-recorder, OBS,
the portal). Other streams use the taskbar **Stop sharing** indicator. Capture
is refused while locked or during a polkit prompt. `stop_all_capture` over IPC
ends every recording and share.

## Warm applications

**Settings → General → Warm applications** lets you prepare apps after login.
All apps start at **Never**. Firefox has its own row when installed. Choose
**Add application…** under **Prelaunch at login** for another installed app.
Adding one selects **Always ready**. Change its mode or choose **Never**
to remove it. The same choices are available in `config.toml`.

```toml
[compositor]
warm_calculator = "automatic"
warm_system_monitor = "always_ready"
warm_prelaunch_apps = ["firefox.desktop", "automatic:org.example.App.desktop"]
```

| Choice | What happens |
| --- | --- |
| Never | Launch and close normally. Selecting this forgets the app's learned score and releases a hidden copy. An open window remains yours. |
| Automatic | Learn from repeated launches. Two opens in a session qualify an app when memory allows. The score fades over subsequent logins. |
| Always ready | Prepare after login when the desktop is ready. Give this app priority over automatic choices. |

Launch from Start, the app launcher, a dock pin, or a trusted desktop
shortcut with the installed name and command. Ctrl+Alt+Delete also opens
a prepared System Monitor. The first click during startup uses that same
process. An explicit New Window, a file or URL, a command in a terminal
and IPC launches follow their ordinary paths.

**Calculator and System Monitor** support clean-window retention. Closing
their window through RediWM discards its contents. If eligible,
the app prepares a fresh window in the same process. A calculation, search
or selection never carries over. **Ctrl+Q** quits. **Release warm apps**
in Settings frees all hidden copies. Either action pauses preparation until
you open the app again or start another session. Minimized windows stay open.

A ready app shows its proportional memory share (PSS) when it finished
preparing. Automatic is inactive on machines below 10 GiB of reported RAM.
Both modes respect memory pressure and power saver. RediWM stores only
bounded counters with keyed app identifiers for Automatic. Changing to
Never clears that app's counter.

**Other apps**, including Firefox, use experimental background prelaunch.
**Automatic** prepares the selected launcher at most once per login.
**Always ready** also starts a fresh hidden copy after the app exits normally,
including after Quit. Allow a few quiet seconds before reopening it. Closing
a window while the process keeps running does not start a second copy.
Choose **Never** to stop background starts.
**Prelaunched** means a window mapped and the Wayland client answered a
ping. Only cooperating apps report **Ready**. Click the icon to reveal the
existing window. Close and Quit go to the app as usual, including in private
browsing. RediWM never recycles third-party windows. Release warm apps asks
those clients to close normally. Under pressure, RediWM makes their windows
available as ordinary minimized windows so it never kills unverified work.

The picker uses desktop entries with an executable command. Terminal-wrapped,
D-Bus-only and private-mode launch actions are excluded. Background launch
uses native Wayland. A wrapper or existing instance that hands off to an
unrelated process can prevent window matching. Only a client from the live
launch or its descendants can be hidden. The choice follows the exact
desktop ID. For an automatic choice prefix that ID with `automatic:`.
Use the separate built-in settings for Calculator and System Monitor.

## App scopes

On a real session each app you launch is moved into its own
`app-rediwm-<id>-<pid>.scope` so systemd-oomd kills one runaway app and not
your whole session. Off in nested and headless sessions unless
`REDIWM_APP_SCOPES=1`.

## Bass and treble

Both sliders run through a PipeWire filter that applies to everything the sound
server plays. A nested or headless RediWM shares its host's sound server, so it
adds none and shows the sliders as Unavailable (`REDIWM_BASS_FILTER=1` forces
the filter).

Restarting or quitting RediWM moves playing audio off the filter before removing
it, so media keeps playing. After a crash WirePlumber may still pause it.

## Startup

The desktop renders before autostart runs, and audio and session environment
setup never block frames or input. Autostart entries go in `[[autostart]]`.
