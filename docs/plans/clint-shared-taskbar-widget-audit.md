# Shared taskbar widgets: migration inventory

Baseline: 5c88699ddfe0605724910bbd13254eec80ba1c86. The file sizes below
include tests and adapters; they are not a measurement of duplicate lines.
The target is a shared widget and action model, with backend-specific scene,
capture, output lifetime, authorization, and presentation scheduling hooks.
Do not copy Classic compositor handles into Clint or create a second timer.

| Priority | Widget | Classic / Clint adapter size (lines) | Shared today / next seam |
|---|---|---|---|
| 1 | Start open-app drill and window previews | menu_windows.zig 397, taskbar/preview.zig 481, preview_hover.zig 154 / native_start.zig 1411, native_start_windows.zig 109 | menu_view_windows.zig 430. Share stable selection (this change). Actual preview provider, hover deadlines and live window controls remain. Native stable identity and fail-closed route supersede Classic positional selection; Classic offers actual move, split, close and float actions that native lacks. |
| 2 | Network | network/popup.zig 941 / native_network.zig 959 | Shared manager, sonar, row_view. Extract row state and action contracts, retaining Native AP path identity and credential/seat fencing. Classic animated scanning and status views are missing in native. Keep scene and raster adapters. |
| 3 | Taskbar shell and chips | Taskbar.zig 747, layout 500, paint 774, pointer 463, tick 300 / native.zig 591, native_bar_layout 249, native_bar_paint 357, native_bar_input 251 | Shared shape, metrics, chip_button, chip_text, raster, start_button, taskbar item config and controls_geometry. Share chip order, drag/reconcile, widget hit and layout policy. Classic material/scene versus native raster/output lifecycle remain adapters. |
| 4 | Volume | volume_popup.zig 876 / native_volume.zig 712 | volume_view 502, volume_snapshot 216, volume_media 330 already shared. Remaining placement, dispatch, popup lifetime and dirty state. |
| 5 | Battery and power profiles | battery.zig 303 / native_battery.zig 300 | battery_view and power_profiles shared. Share warning/profile action model without losing Native owner epoch or press authorization. |
| 6 | Calendar | calendar.zig 342 / native_calendar.zig 216 | calendar_view 218, controls and world clocks shared. Merge month/navigation and hit policy. Host positioning and timer remain distinct. |
| 7 | Power menu | power_menu.zig 468 / native_power_menu.zig 272 | Common view 143. Share actual capabilities and confirmation state; session-specific actions remain in hosts. |
| 8 | App tray | app_tray.zig 156 / native_app_tray.zig 589 | tray_service 897 shared; menu hit/actions and lifetime adapter are next. |
| 9 | Transfers, notifications, emoji | transfers/popup.zig 555 / native_transfers.zig 368; native_notifications 927; native_emoji 551 | Transfers model/panel_contract, notification center painter, emoji model and start_menu/emoji_view 180 already shared. Remaining host lifecycle, launch and entry/action routes. Notification migration is separately owned. |
| 10 | Workspace and window menus | window_menu.zig 740 / native_window_menu 168, native_workspace_menu 251 | Native capability gaps and Classic input-source view require real action-route contracts, not placeholder controls. |
| 11 | Clock | taskbar/clock.zig 202 | clock_layout 50 already shared. |

## Preview architecture

Classic switcher/preview.zig borrows real live scene content through a binding.
It does not take a frame readback or restore a window. Native needs its own
retained-content binding to that same presentation contract; never add a
capture loop, fake screenshot, or unsupported action to make a preview appear.
Native taskbar still has no actual live window preview host. Keep the shared
preview_hover.zig deadline/warm-grace policy and let each host's existing
frame/scene authority perform the rendering.

## First extraction

Both running-app drill adapters now call one bounded desktop identity and
stable row selection model. Action identity is separate from row index; window
removal must not implicitly select a launch or close action. Both hosts still
supply their real inventory and authorize their own actions. A running app
whose exact desktop identity exceeds the bound must not be launched again
because the drill cannot represent it. The Native host still provides only
New Window; Classic retains actual move/close/float/split routes.

Next: qualify both actual hosts, then build the real preview binding and
qualified window control routes. No claim of completed widget parity or
deduplicated-line count is implied.
