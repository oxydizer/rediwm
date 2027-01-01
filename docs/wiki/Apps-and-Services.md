# Apps and Services

## Files (`rediwm-files`)

Space opens images, PDFs and text files. Right-click local files and
choose **Send to Device** to queue them in [RediDrop](#redidrop-rediwm-drop).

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
- **Thumbnails:** every picture is decoded in a separate sandboxed process.
  HEIC and AVIF need `libheif`. Shared freedesktop cache in
  `$XDG_CACHE_HOME/thumbnails`. `REDIWM_FILES_THUMBNAILS=0` turns them off.
- **Devices:** USB sticks and drives show up via UDisks2. Eject means unmount,
  the device stays listed, dimmed. `REDIWM_FILES_DEVICES=0` disables it.
- **Pins:** drop a folder on the PLACES sidebar to pin it. Stored one path per
  line in `$XDG_STATE_HOME/rediwm/files-places`.
- **Open/Save dialogs:** apps that ask the file chooser portal get Files as
  their dialog. It opens over the app's window, and clicking the app brings it
  back to the front until you're done, unless the app asked for a non-modal
  dialog. Dialogs for X11 apps open as windows of their own.
- **Search filters:** Press Ctrl+F, then use the funnel to filter by modified
  date, location, or size. The name field is optional. Click a filter in the
  status bar to edit it, or middle-click it to remove it. Automatic folder
  sizes are on by default and can be turned off in Settings or the Files menu.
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
| Ctrl+F / Ctrl+H | open Find / Find and Replace |
| F3 / Shift+F3 | next / previous match |
| Ctrl+backtick | toggle the Find and Replace drawer |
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

## RediLogs (`rediwm-logs`)

Select a source or choose **Applications** to browse processes by name.
**Ctrl+F** searches messages. **Regex** enables case-insensitive POSIX extended
expressions. Right-click a row to show only that process. Click a row for its
PID and full message, then **Copy entry** to copy it without redaction.

**Follow live** pauses when you scroll back. Turn it on again to catch up.
Use **+** beside **Saved filters** to store a named search, including its
source, process, level, time range and boot selection. Reusing a name updates
that filter. Searches are private to your account and can contain sensitive
text. The × beside a filter removes it.

**Export .txt** saves the filtered entries to a new private file. Edit the
destination before exporting. Redaction is on by default. It masks common
credential fields, email addresses, IPv4 addresses and home directory names.
Review the file before sharing it. Free-form messages can still identify you.

The app reads the newest 10,000 journal entries your account can access for
the current or previous boot. The previous boot requires a retained journal.
For the current boot it also reads up to 2,000 recent lines (512 KiB) each
from RediWM's `session.log` and readable pacman and dpkg logs. Session lines
without a wall clock show `--:--:--` and use the file modification time for
sorting and filtering. A rolling buffer holds up to 16,000 records or 32 MiB
of text. Oversized or unreadable journal records are counted as skipped.
Source categories use journal fields and process names. Applications that
write only to private files may be absent.

Open a saved `journalctl -o json` stream with `rediwm-logs --file PATH`.
This view reads the file alone. Time ranges for files and previous boots end
at the newest record.

## Clock (`rediwm-clock`)

Clock compares local times, schedules alarms, runs a countdown and records
stopwatch laps. Open it from the application menu or run `rediwm-clock`.
Press Ctrl+1 through Ctrl+4 to switch pages, Ctrl+F to find a city or Ctrl+N
to create an alarm on the Alarms page. Timers keep running after the window
closes until logout. Enabled alarms return at the next RediWM login. Clock
does not wake a sleeping machine. If the helper crashes while Clock is
closed, alerts pause until you reopen Clock. An overdue countdown then
fires once. The taskbar calendar shows up to four configured world cities.

After a manual or automatic clock step, alarms move to the next future
local occurrence. A forward step skips crossed alarms. A backward step
cannot repeat an alarm already delivered that day. Snoozes keep their
absolute deadlines and countdowns continue measuring elapsed time.

## RediFonts (`rediwm-fonts`)

Filter scalable fonts by family, style or filename. Select **A** or **B**
and choose a face to change that specimen. Edit the sample text or use
**−** and **+** to compare both faces at the same size.

Open a font file in RediFonts, drag it into the window, or enter its path
and choose **Preview**. Choose **Install** to copy the inspected file into
`$XDG_DATA_HOME/fonts` (normally `~/.local/share/fonts`) for your user only.
It will never replace an existing filename. Use **Refresh** after installing
fonts elsewhere. Some applications need a restart to discover a new font.

The installer accepts scalable TTF, OTF, TTC and OTC files up to 64 MiB.
It previews the first face of a collection and validates all its faces before
installing the collection. Replacing the staged preview with a catalog face
disables **Install**. Changing the other specimen keeps the staged font.
Install only fonts from trusted sources.
`rediwm-fonts --list [FILTER]` lists matching faces with file paths and
indices. `rediwm-fonts --install FILE...` installs files without a prompt.
## RediFlow (`rediwm-flow`)

Start with **Examples** or name a new workflow. Click a trigger under
**When**, then choose actions under **Then**. Drag an action into the
workflow to insert it, or click it to append. Drag an existing block onto
another to reorder it. Choose **…** and **Remove action** to delete a block.
The numbered blocks run in order. Closing the editor during a manual run
or retry cancels the remaining steps. Locking the session stops new actions
for all runs. An operation already sent to a service can finish. History
shows what completed and what was skipped.

**Add condition** lets you specify a weekday, a local time range, an open
app, or a Wi-Fi network name. Use the app picker for the exact app ID. A range like `22:00-06:00` includes the start and ends at 6 AM.
The trigger must fire and the conditions must match. **AND** is evaluated
before **OR**. For a weekend flow, choose Saturday **OR** Sunday. The
**Headphone mode** example shows this setup.

**Run** tries the current draft immediately, including its conditions.
For actions needing a real file, device or headset event, choose **Enabled** and **Save**, then cause that event.
Examples start disabled. A saved, enabled workflow can run with the editor
closed. RediWM restores the listener on the next verified primary login.
If an audio or USB monitor is unavailable, other triggers keep working.
Clint currently lacks window-open events, so app triggers need Classic. Turn off
**Enabled** and save to stop an automatic workflow. Global shortcuts are
registered in RediWM's shortcut settings and remain active with the editor
closed. Occupied shortcuts are rejected.

| Trigger | What to configure |
| --- | --- |
| Headphones connect | Optionally filter the device name. Leave Switch audio blank for the connected sink, then set volume from 0 to 100. Drop a song onto Music player to play it, or leave it empty to open the Music library in Files. Play and Pause control an open MPRIS player. |
| Screenshot saved | The default is Screenshots inside your Pictures directory. Save as WebP adds a lossless copy next to the PNG and keeps the original. |
| USB drive connects | Specify a filesystem UUID or label. Offer backup presents a confirmation for copying Documents through Files. Mounting an unmounted drive takes a separate click. Files checks the confirmed mount before copying and stops if it changes. |
| App opens | Pick an application with **…** or enter its exact window app ID. Use Power profile and Do Not Disturb for a game. A power profile requires a supporting system service. |
| Sunset | Enter latitude and longitude in degrees, separated by a comma. The calculation is local. Choose a theme with **…** and add Night light, which respects the desktop schedule. |
| Keyboard shortcut | Enter a chord such as `Super+Alt+F9`. Add multiple Open app blocks for a development environment. The shortcut must include Super, Ctrl or Alt. |
| Download finishes | Uses the XDG Downloads folder by default. Organize by type moves completed files to category subfolders. Common partial files, hidden files, and symlinks are skipped. Existing names are never replaced. |
| Time of day | Use local 24-hour time such as `17:30`. |
| Run manually | Choose Run or call `rediwm-flow --run "Workflow name"`. |

Open app accepts either an installed desktop entry from **…** or a program
and its arguments. Commands use RediWM's shortcut parser and run directly.
File, USB and window events never supply command text. Enable workflows
only from sources you trust. RediFlow uses the normal IPC socket and does
not require synthetic input or screen capture permissions. RediFlow rejects
recognizable app launch cycles using program names, desktop IDs and window
class names. Avoid indirect loops through scripts and launchers whose
windows use unrelated IDs.

**My flows** lists your saved workflows. Use the folder button beside the
name to assign a collection. Without a collection name, RediFlow groups
flows by trigger under Audio, Desktop, or Files.

**Run history** shows the last 100 attempts across the editor, command line,
shortcuts, and listener. Filter by flow, status, or date, or search by name,
file path, trigger, or error. Select a run to see where it stopped.
**Retry** starts the currently saved flow from the beginning with the original
event, so completed actions may run again. **Edit flow** opens the editor.
History includes event paths and device identifiers in the private file
`$XDG_STATE_HOME/rediwm/.flow-history.json`. Clear it in **Settings**.

The editor stores up to 64 workflows of 8 conditions and 16 steps each in
`$XDG_STATE_HOME/rediwm/flows.json`. Use `--list` to inspect the list,
`--check` to validate it and `--status` to check the background listener.
`--watch` runs the listener explicitly in an existing RediWM session.
`--run NAME FILE` supplies a file to a screenshot or download workflow.

## RediDrop (`rediwm-drop`)

Open RediDrop on both computers on the same local network. It runs as your
user while the window is open. Transfers use TLS without an account, a relay
or cloud storage.

1. Select the other computer in **Nearby computers** on both devices.
   Compare the two SHA-256 fingerprints on each screen. The local fingerprint on one must match the remote
   fingerprint on the other. Only then choose **Fingerprints match** on
   both. Discovery names and IP addresses are hints and can be imitated.
   If a computer has several RediDrop windows open, each appears with its
   address and port. Select the port shown in the intended window. Pairing
   applies to all windows using that certificate.
2. Drag a file onto a paired computer to send it immediately. To prepare a
   batch, choose **Browse files** or **Enter path**, drop files into RediDrop,
   or right-click a selection in Files and choose **Send to Device**.
   **Text or URL** and **Paste from clipboard** add text, links or clipboard
   images. Check the queue, select a computer, then choose **Send to** with
   that computer’s name.
3. Received items go into **RediDrop** inside the XDG Downloads directory.
   Choose **Open inbox** to open it in Files. Existing files are kept. Text and
   URLs arrive as text files. Nothing opens automatically or replaces the
   receiver's clipboard.
4. Paired computers can send files while the receiver is open. **Trusted devices**
   lists the local approvals, including offline devices. **Forget** removes
   an approval on this computer. The other computer manages its own list.

**History** shows the last 32 send results and received items in this
session. **Settings** lets you change the name other computers see until
you close RediDrop.

### A phone browser

Choose **Show QR code**. Scan the code with a phone on the
same LAN and keep RediDrop open. The computer uses a self-signed certificate.
If the browser shows a warning, compare its certificate's SHA-256 fingerprint
with the one below the code. Stop if you cannot verify it or if it differs.
Some mobile browsers do not allow inspecting or accepting a self-signed
certificate.

The phone page can download the queued files, upload files, or send text
and links. Anyone with the code has those permissions for up to ten minutes.
Changing the queue, stopping sharing, or closing RediDrop revokes the link.
Revocation stops new download chunks and unpublished uploads. Data already
in transit can still arrive. Rescan after a page reload. Phone invitations
never pair a computer.

### Network and storage

- RediDrop selects a private IPv4 interface. To choose another local
  interface, set `REDIDROP_BIND` to its IPv4 address or run
  `rediwm-drop --bind 192.168.1.42` with your own address. Use `--name`
  for a display name and `--port` for a fixed TCP port. By default the OS
  assigns the HTTPS port shown in the window. Discovery uses multicast
  `239.255.85.32` on UDP 43671. Guest Wi-Fi isolation and firewalls can
  prevent discovery or transfers.
- Queue up to 64 regular files, each up to 4 GiB. Symbolic links, directories,
  special files and filenames with control characters or backslashes are
  excluded. Clipboard text is limited to 1 MiB. PNG, JPEG and WebP
  clipboard images are limited to 32 MiB.
- Keep the identity in `$XDG_STATE_HOME/rediwm/drop/` private. The default
  state directory is `~/.local/state`. For direct addressing use
  `rediwm-drop --identity`, `--trust SHA256`, `--forget SHA256`, and
  `--send ADDRESS:PORT SHA256 -- FILE...` after verifying identities.
  `--serve` prints JSON to stdout and accepts `status`, `phone`, `revoke`
  and `quit` on stdin. It stops on EOF. Treat output containing an
  invitation as private.

## Theme Editor (`rediwm-theme-editor`)

Open **Theme Editor** from the launcher to create or edit a theme pack.
Start from a built-in theme, adjust colors, materials and lighting, and save
a copy with **Save As**. **Preview session** opens a separate RediWM desktop
with your draft and leaves your active desktop theme alone. See the
[theme guide](Theme.md#making-a-theme-the-theme-editor) for details.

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
  It does no Xwayland, autostart, IPC, tray, portal or services. With
  Plymouth, boot, login and logout hand over without a black frame; see
  [Boot Splash](Boot-Splash.md) for the splash themes and HDR.
- **Polkit:** RediWM is a polkit agent (`[polkit] enable`). Capture and screen
  sharing are refused during a prompt.
- **Accounts:** account management goes through `rediwm-accounts-helper` under
  `pkexec`. The compositor never runs as root.

## Screen capture and sharing

Press **Ctrl+Shift+S** and select **Video**, or press **Ctrl+Shift+R** to open
the picker in Video mode. Drag a region, select **Window** to record a native
Wayland window's isolated client content, or select **Record Screen** to
record that monitor. Closing or minimizing the selected window ends the
recording. Select the red Stop button in the taskbar or press **Ctrl+Shift+R**
again to save a silent MP4. The taskbar shows elapsed time before the Stop button
while recording. After a successful stop, the time slot contracts into a folder icon
and a close button for the latest saved capture.
RediWM uses its bundled `rediwm-recorder` with the system
FFmpeg libraries. Recordings are saved under the XDG videos directory
(`XDG_VIDEOS_DIR` from `~/.config/user-dirs.dirs`, `~/Videos` without one) in a
`Recordings` subdirectory, named `Recording-YYYY-MM-DD_HH-MM-SS.mp4` in local
time; a name that is already taken gets a numeric suffix. Screenshots follow
the same policy under `XDG_PICTURES_DIR` (`~/Pictures`) in `Screenshots`, named
`Screenshot-YYYY-MM-DD_HH-MM-SS.png` and are also copied to the clipboard.
Press **Ctrl+Shift+S** for a region, **Window** to select a single visible
window’s client content, or **Full Screen** to capture the output. Use the chevron next to the camera icon to select **Save to disk** or
**Clipboard only**. The same preference is available in
**Settings → Desktop** (or set
`screenshot_save_to_disk = false` under `[compositor]`) to copy interactive
screenshots without creating a file or directory. An explicit path given to
the IPC screenshot command is still used exactly as supplied; an IPC capture
without a path still returns its PNG data. The preference defaults to on.
The folder icon opens the actual containing directory and selects the latest
saved capture in RediWM Files. Other configured file managers receive the
containing directory. The close button dismisses the controls without
deleting the file. A newer successful capture replaces the receipt;
clipboard-only captures and explicit IPC screenshots never create one.

`wlr-screencopy` and `ext-image-copy-capture` work (grim, wf-recorder, OBS,
the portal). Other streams use the taskbar **Stop sharing** indicator. Capture
is refused while locked or during a polkit prompt. `stop_all_capture` over IPC
ends every recording and share.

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
