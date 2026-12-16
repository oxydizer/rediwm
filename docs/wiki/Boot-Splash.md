# Boot splash and seamless login

With `rediwm-dm` and Plymouth, the screen never goes black or shows the
console between power-on and the desktop, or back to the login screen at
logout:

1. Plymouth shows the boot splash.
2. The login screen fades in out of the splash.
3. After you sign in, the desktop rises out of the login screen.
4. At logout, the desktop fades to its wallpaper and the login screen fades
   in over it.

Each step keeps the previous picture on screen until the next one has drawn
over it. Nothing has to be set up for that beyond `rediwm-dm` itself (see
[Apps and Services](Apps-and-Services.md#lock-login-and-polkit)) and a
graphical Plymouth splash (`splash` on the kernel command line).

## The RediWM splash themes

RediWM installs a Plymouth theme for each built-in theme with neumorphic
relief, in that theme's colours: a raised disc with the RediWM logo, an inset
progress groove, and an inset field when the disk asks for a password. They
are named `rediwm-<theme>`:

`rediwm-amber-dawn`, `rediwm-amber-dusk`, `rediwm-arctic-blue`,
`rediwm-candy-arcade`, `rediwm-classic-95`, `rediwm-graphite-amber`,
`rediwm-graphite-scarlet`, `rediwm-gruvbox-ember`, `rediwm-lime-dusk`,
`rediwm-paper-slate`, `rediwm-rose-dusk`, `rediwm-teal-dusk`.

They work with any Plymouth. They are installed in
`/usr/share/plymouth/themes`, the only place Plymouth looks. To use one,
select it, then rebuild the initramfs, which carries the splash:

```sh
sudo plymouth-set-default-theme rediwm-graphite-scarlet
sudo mkinitcpio -P          # Arch; dracut: sudo dracut -f; Debian/Ubuntu: sudo update-initramfs -u
```

The splash shows no account data (no wallpaper or name): the initramfs is
built by root and readable at boot. The login screen's fade carries the boot
into the account's wallpaper.

## HDR displays: one modeset for the whole boot (optional)

When RediWM runs your display in HDR10, the signal has to switch from the
splash's SDR to HDR at some point. That switch is a full modeset: the monitor
goes dark for about half a second to a second while it resyncs. With stock
Plymouth it happens when the login screen starts.

A patched Plymouth can light the display in HDR10 from its first frame, so
the login screen and the desktop take over without any modeset. The patches
and an Arch package are in
[Mel34/plymouth-patches](https://github.com/Mel34/plymouth-patches).

**The patches were written by an AI (Claude).** They are not part of
upstream Plymouth. They were tested on one machine (amdgpu, one DisplayPort
HDR10 monitor). Use them if that is acceptable to you.

The package is built from Arch's `plymouth 26.134.222` with two patches:

- `0001`: HDR10 scan out, used only with `plymouth.hdr` on the kernel command
  line and only on monitors whose EDID lists HDR10 (PQ). Anything else
  falls back to the normal splash.
- `0002`: a fix for a Plymouth crash when kernel messages are lost (more
  likely with `drm.debug`). It is fixed upstream, but not yet in a release.

Then add to the kernel command line:

- `plymouth.hdr`: scan out HDR10 where the monitor takes it.
- `plymouth.hdr-white=<nits>` (80 to 1000, default 203): the splash's white
  level. Set it to the `sdr_white` of the display in RediWM (see
  [Configuration](Configuration.md)), so the splash and the desktop match.

The login screen remembers the selected account’s display mode, scale and
HDR state after a desktop session on that monitor. Choose the mode and HDR
setting in [Settings → Displays](Configuration.md#login-screen). A change
in signal or timing between Plymouth and the login screen can still cause
the monitor to resync.

## When it falls back

These still work, but show a black frame or the console, as before:

- No Plymouth, or no `splash` on the kernel command line: the login screen
  fades in from black.
- A session that is not RediWM: the login screen exits before it starts.
- Logging out of an automatic login, which shares the login screen's
  console: the desktop exits first, then the login screen starts.
- A login screen or session that crashes during a hand-over: `rediwm-dm`
  switches to the other one, or starts a new login screen.

## Checking it

`rediwm-dm` logs each hand-over:

```sh
journalctl -b -o short-monotonic -u rediwm-dm
```

To count full modesets on amdgpu, boot with `drm.debug=0x14` on the kernel
command line (remove it afterwards) and run:

```sh
journalctl -k -b -o short-monotonic | grep -E 'Atomic commit: (SET|RESET)'
```

Each line is one full modeset. With the patched Plymouth and HDR on, the
whole boot has one: Plymouth's own, when it first lights the display.
