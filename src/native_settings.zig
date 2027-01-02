//! Clint's half of rediwm-settings, as `ipc/settings_state.zig` is the
//! wlroots compositor's: `get_settings_state` and `settings_action`. The types
//! and the rules are in `ipc/protocol_settings.zig`; the pages belong to
//! Settings. What this desktop does not have (zones, Panorama, scrolling,
//! automatic power actions) is left at the state's defaults, and an action
//! for it answers `Unsupported`.
const std = @import("std");
const native = @import("c_native");
const ui = @import("ui");
const config = @import("config");
const platform = @import("platform");
const settings = @import("ipc/protocol_settings.zig");
const protocol = @import("ipc/protocol.zig");
const Ipc = @import("ipc/native_server.zig");
const SandboxCaller = @import("ipc/socket.zig").SandboxCaller;
const reload = @import("native_config_reload.zig");
const outputs_change = @import("native_output_change.zig");
const pointer_change = @import("pointer_change.zig");
const Host = @import("native_desktop.zig").Host;
const from = Host.from;
const A = std.mem.Allocator;
const kms = @import("native_options").kms;
const device_config = if (kms) @import("libinput_device.zig") else struct {};
const c = if (kms) @import("c_libinput") else struct {};

const max_devices = 64;
const workspace_count = native.NATIVE_WORKSPACE_COUNT;

/// The same table as `config_runtime/apply.zig`'s, for bare libinput devices.
const pointer_settings = if (kms) .{
    .{ "pointer_speed", device_config.getPointerSpeed, device_config.setPointerSpeed },
    .{ "natural_scroll", device_config.getNaturalScroll, device_config.setNaturalScroll },
    .{ "left_handed", device_config.getLeftHanded, device_config.setLeftHanded },
    .{ "tap_to_click", device_config.getTapToClick, device_config.setTapToClick },
    .{ "tap_drag", device_config.getTapDrag, device_config.setTapDrag },
    .{ "click_lock", device_config.getClickLock, device_config.setClickLock },
    .{ "tap_button_map", device_config.getTapButtonMap, device_config.setTapButtonMap },
    .{ "tap_drag_fingers", device_config.getTapDragFingers, device_config.setTapDragFingers },
    .{ "disable_while_typing", device_config.getDisableWhileTyping, device_config.setDisableWhileTyping },
} else .{};

pub fn start(self: *Host) !void {
    self.ipc = try Ipc.create(self.loop, self.env, self.socket, .{
        .context = self,
        .observer = if (@import("native_options").test_waits and self.preferences != null and self.preferences.?.ipc.automation)
            .{ .epoch = @import("native_ipc.zig").epoch, .matches = @import("native_ipc.zig").matches, .frame_layout = @import("native_ipc.zig").frameLayout,  .output_exists = @import("native_ipc.zig").outputExists, .launch_token = if (@import("native_options").test_input and kms and @import("native_test_motion.zig").fixture(self)) @import("native_ipc.zig").launchToken else null, .launch_started = if (@import("native_options").test_input and kms and @import("native_test_motion.zig").fixture(self)) @import("native_ipc.zig").launchStarted else null, .widget_wait = if (@import("native_options").test_input and kms and @import("native_test_motion.zig").fixture(self)) @import("native_ipc.zig").widgetWait else null }
        else
            null,
        .test_motion = if (@import("native_options").test_input and kms and @import("native_test_motion.zig").fixture(self)) @import("native_test_motion.zig").dispatch else null,
        .test_input_state = if (@import("native_options").test_input and kms and @import("native_test_motion.zig").fixture(self)) @import("native_test_motion.zig").inputState else null,
        .test_capture = if (@import("native_test_screenshot.zig").enabled(self)) @import("native_test_screenshot.zig").Manager.request else null,
        .test_sample = if (@import("native_test_screenshot.zig").enabled(self)) @import("native_test_screenshot.zig").sample else null,
        .test_capture_close = if (@import("native_test_screenshot.zig").enabled(self)) @import("native_test_screenshot.zig").Manager.close else null,
        .test_key = if (@import("native_options").test_input and kms and @import("native_test_motion.zig").fixture(self)) @import("native_test_motion.zig").key else null,
        .test_key_close = if (@import("native_options").test_input and kms and @import("native_test_motion.zig").fixture(self)) @import("native_test_motion.zig").keyClose else null,
        .test_click = if (@import("native_options").test_input and kms and @import("native_test_motion.zig").fixture(self)) @import("native_test_motion.zig").click else null,
        .test_button = if (@import("native_options").test_input and kms and @import("native_test_motion.zig").fixture(self)) @import("native_test_motion.zig").button else null,
        .test_button_close = if (@import("native_options").test_input and kms and @import("native_test_motion.zig").fixture(self)) @import("native_test_motion.zig").buttonClose else null,
        .test_drag = if (@import("native_options").test_input and kms and @import("native_test_motion.zig").fixture(self))
            .{ .prepare = @import("native_test_motion.zig").dragPrepare, .step = @import("native_test_motion.zig").dragStep, .cancel = @import("native_test_motion.zig").buttonClose }
        else
            null,
        .test_settings_panel = if (@import("native_options").test_input and kms and @import("native_test_motion.zig").fixture(self) and installed()) @import("native_ipc.zig").settingsPanel else null,
        .locked = locked,
        .allowed = allowed,
        .query = @import("native_ipc.zig").query,
        .night_light = self.managed_seat,
        .reload_config = reload.reloadForClient,
        .config_loaded = reload.configLoaded,
        .state = state,
        .sound = @import("native_sounds.zig").request,
        .themes = @import("native_theme_packs.zig").request,
        .window = @import("native_window_ipc.zig").dispatch,
        .window_wait = @import("native_ipc.zig").matches,
        .audio = if (self.audio.manager != null) @import("native_ipc.zig").audio else null,
        .action = action,
        .spawn = spawn,
        .open_menu = openMenu,
        .gone = gone,
    });
}

/// Something Settings shows changed. Cheap: nothing without a subscriber.
pub fn changed(self: *Host) void {
    if (@import("native_options").test_input and kms and self.ipc != null) {
        @import("native_test_motion.zig").revokeInvalid(self);
        revokeLaunches(self);
    }
    if (@import("native_options").test_capture and self.ipc != null and !@import("native_test_screenshot.zig").enabled(self))
        @import("native_test_screenshot.zig").Manager.revoke(self);
    if (self.ipc) |ipc| ipc.changed();
}

/// Volume and streams change often and Settings reads those itself.
pub fn audioChanged(self: *Host) void {
    const now = bassState(self);
    if (std.meta.eql(now, self.settings_bass)) return;
    self.settings_bass = now;
    changed(self);
}

fn bassState(self: *Host) settings.Bass {
    const manager = self.audio.manager orelse return .{};
    const bass = manager.getBass();
    return .{ .gain = bass.gain, .treble = bass.treble, .available = bass.available, .save_failed = bass.save_failed };
}

pub fn stateChanged(context: ?*anyopaque) callconv(.c) void {
    const self = from(context);
    changed(self);
    windowWaitChanged(context);
    // `step` tries a waiting input change again.
    if (self.pointer_refresh_pending or self.keyboard_refresh_pending) if (self.app) |*app|
        @import("desktop/watcher.zig").Worker.signal(app.worker.wake_main);
}

fn revokeLaunches(self: *Host) void {
    if (!@import("native_options").test_input) return;
    const current: ?u64 = if (@import("native_ipc.zig").launchEpoch(self)) |value| value else |_| null;
    if (self.app) |*app| self.fixture_launches.cancelStale(app.worker, current) else self.fixture_launches = .{};
}

pub fn windowWaitChanged(context: ?*anyopaque) callconv(.c) void {
    const self = from(context);
    revokeLaunches(self);
    if (self.ipc) |ipc| ipc.windowsChanged();
}

fn locked(context: *anyopaque) bool {
    return from(context).session_locked;
}

fn allowed(context: *anyopaque, caller: SandboxCaller) bool {
    const prefs = if (from(context).preferences) |*loaded| loaded else return false;
    return prefs.sandboxAllowGroups(caller.app_id, caller.engine).contains(.ipc);
}

/// The Settings app at `page`. It keeps one window and raises it itself.
pub fn open(context: *anyopaque, page: settings.Page) void {
    const self = from(context);
    if (self.app == null or locked(self)) return;
    // An open window is raised here and only gets the page: no new one will
    // appear to end the launch feedback.
    const id = "rediwm-settings";
    const raised = native.desktop_activate_app(self.server, id, id.len);
    requestExternal(self, std.meta.stringToEnum(settings.Page, @tagName(page)).?, raised) catch {};
}

/// Shared external launch (the worker resolves the installed executable).
/// A null page keeps the page in an already open instance. The worker copies
/// the command before the incoming IPC arena is retired.
pub fn requestExternal(self: *Host, page: ?settings.Page, raised: bool) !void {
    const app = if (self.app) |*value| value else return error.Unavailable;
    if (locked(self)) return error.SessionLocked;
    if (raised and page == null) return;
    const token = if (raised) 0 else app.beginLaunch();
    if (!app.worker.launchShortcut(.settings, if (page) |value| @tagName(value) else "", token)) {
        if (token != 0) app.endLaunch();
        return error.Unavailable;
    }
}

/// Installed beside this binary, as every other app of the shell.
pub fn installed() bool {
    var buffer: [platform.exe.max_path]u8 = undefined;
    return std.fs.path.isAbsolute(platform.exe.siblingOrName(&buffer, "rediwm-settings"));
}

fn spawn(context: *anyopaque, argv: []const []const u8) !void {
    const self = from(context);
    const app = if (self.app) |*value| value else return error.Unavailable;
    if (argv.len == 0) return error.InvalidRequest;
    const a = std.heap.c_allocator;
    for (argv) |arg| if (std.mem.indexOfScalar(u8, arg, 0) != null) return error.InvalidRequest;
    const joined = try std.mem.join(a, "\x00", argv);
    defer a.free(joined);
    // Without launch feedback: a program need not open a window to end it.
    if (!app.worker.launchShortcut(.argv, joined, 0)) return error.Unavailable;
}

fn openMenu(context: *anyopaque, caller: ?u64, launcher: bool) !void {
    const self = from(context);
    if (locked(context)) return error.SessionLocked;
    if (kms and @import("native_options").test_input) {
        const scene: *@import("native_scene").struct_server = @ptrCast(@alignCast(self.server));
        if (scene.cancel_test_buttons != null or scene.cancel_test_scroll != null) return error.Busy;
        if (scene.cancel_test_keys != null) {
            const menu = self.bar.activeMenu();
            if (launcher or (menu != .none and menu != .start) or !@import("native_ipc.zig").ownedStartKey(self, caller)) return error.Busy;
        }
    }
    if (!native.desktop_open_start_menu(self.server, launcher)) return error.Unavailable;
}

fn gone(context: *anyopaque, client: u64) void {
    const self = from(context);
    if (@import("native_options").test_input) {
        if (self.app) |*app| self.fixture_launches.cancelCaller(app.worker, client) else self.fixture_launches.close(client);
    }
    reload.endPreview(self, client);
}

// ----- state -----

fn state(context: *anyopaque, a: A) !settings.State {
    const self = from(context);
    const defaults: config.loader.InputConfig = .{};
    const input = if (self.preferences) |*prefs| prefs.input else defaults;
    var result: settings.State = .{
        .renderer = if (@import("native_options").vulkan) .vulkan else .gles2,
        // The running Vulkan sibling is positive availability evidence. GLES
        // cannot establish the sibling's hardware support without launching it.
        .vulkan_available = @import("native_options").vulkan,
        .diagnostics = .{ .backend = "native", .renderer = @import("native_options").renderer_name },
        // The build decides here, not the saved setting.
        .renderer_forced = true,
        .renderer_launcher_controlled = true,
        .key_repeat_delay = @intCast(@min(input.key_repeat_delay, std.math.maxInt(i32))),
        .key_repeat_rate = @intCast(@min(input.key_repeat_rate, std.math.maxInt(i32))),
        .cursor_theme = @import("native_session.zig").cursorSelection(self.env, if (self.preferences) |*prefs| prefs else null).name,
        .hyprcursor_theme = @import("native_cursor_theme.zig").activeId(self),
        .hyprcursor_available = self.managed_seat,
        .active_layout = self.sources.group orelse 0,
        .radios_before = self.radios_before,
        .bass = bassState(self),
        .transfers = if (self.transfer_client) |client| client.model.present() else false,
        .vault_password_change_available = @import("native_vault.zig").rotationAvailable(self),
    };
    if (self.brightnessAllowed()) {
        result.brightness = self.brightness.level;
        result.brightness_failed = self.brightness.failed;
        result.keyboard_brightness = self.keyboard_brightness.level;
    }
    if (effectiveMode(self) != self.config_reload.saved_mode) result.temporary_mode = effectiveMode(self);
    result.wallpaper_source = wallpaperSource(self);
    result.outputs = try outputs(self, a);
    const xscene: *const @import("native_scene").struct_server = @ptrCast(@alignCast(self.server));
    if (xscene.x11_scale > 0) result.xwayland_scale = xscene.x11_scale;
    result.xwayland_scale_pending = @import("native_desktop_session.zig").pendingX11Factor(self, xscene);
    for (result.outputs) |output| if (output.placed) {
        // Head zero has the taskbar and gets new windows.
        result.primary_output = primaryName(self, a) catch output.name;
        result.default_output = result.primary_output;
        break;
    };
    try devices(self, a, &result);
    if (kms and self.managed_seat and native.desktop_hardware_active(self.server)) {
        const scene: *const @import("native_scene").struct_server = @ptrCast(@alignCast(self.server));
        // The native proof registers this callback only when the explicitly
        // supplied absolute ABI1 library has loaded and created its state.
        result.touchpad_client_momentum = scene.cancel_kinetic_scroll != null and scene.test_fixture_card == null;
    }
    if (kms and self.managed_seat and native.desktop_pointer_settings_available(self.server))
        result.strict_disable_while_typing = self.pointerInput().strict_disable_while_typing;
    result.workspaces = try workspaces(self, a, result.primary_output, &result.active_workspace);
    result.power = try power(self, a);
    return result;
}

/// The file chosen, as Classic keeps it: also when a default shows in its
/// place, but none while nothing could be shown for it.
fn wallpaperSource(self: *Host) ?[]const u8 {
    const app = if (self.app) |*value| value else return null;
    const status = &app.wallpaper_status;
    const wanted = app.worker.wallpaper_request.load(.acquire);
    if (status.kept or status.request != wanted or app.worker.wallpaper_lost.load(.acquire) == wanted) return null;
    return status.resolved;
}

fn known(self: *Host, buffer: []native.struct_desktop_output_info) []native.struct_desktop_output_info {
    return buffer[0..native.desktop_outputs(self.server, buffer.ptr, buffer.len)];
}

/// Every connected display, off or on.
pub fn list(self: *Host, a: A) ![]native.struct_desktop_output_info {
    return known(self, try a.alloc(native.struct_desktop_output_info, outputs_change.max_outputs));
}

fn primaryName(self: *Host, a: A) ![]const u8 {
    for (try list(self, a)) |*info| if (info.enabled and info.head == 0) return a.dupe(u8, nameOf(info));
    return error.NoOutput;
}

pub fn nameOf(info: *const native.struct_desktop_output_info) []const u8 {
    return std.mem.sliceTo(&info.name, 0);
}

pub fn outputs(self: *Host, a: A) ![]const settings.Output {
    const found = try list(self, a);
    const result = try a.alloc(settings.Output, found.len);
    for (found, result) |*info, *output| {
        const modes = try a.alloc(settings.Mode, info.mode_count);
        for (info.modes[0..info.mode_count], modes) |mode, *entry| entry.* = .{ .width = mode.width, .height = mode.height, .refresh_mhz = mode.refresh_mhz };
        const saved = self.monitor(&info.name) orelse config.loader.OutputConfig{};
        output.* = .{
            .name = nameOf(info),
            .enabled = info.enabled,
            .placed = info.enabled and info.logical_width > 0 and info.logical_height > 0,
            .x = info.x,
            .y = info.y,
            .logical_width = info.logical_width,
            .logical_height = info.logical_height,
            .width = info.width,
            .height = info.height,
            .refresh_mhz = info.refresh_mhz,
            .scale = if (info.scale == 0) 1 else @as(f32, @floatFromInt(info.scale)) / 120,
            // wl_output numbers them in the order the config names them.
            .transform = std.enums.fromInt(config.output_transform.Transform, info.transform) orelse .normal,
            .modes = modes,
            .adaptive_sync = saved.adaptive_sync,
            .adaptive_sync_supported = info.vrr_supported,
            .adaptive_sync_active = info.vrr_active,
            .adaptive_sync_needs_modeset = info.vrr_needs_modeset,
            .scroll_direction = saved.scroll_direction,
            .hdr = saved.hdr,
            .hdr_supported = info.hdr_supported or info.hdr_active,
            .hdr_active = info.hdr_active,
            .hdr_refused = saved.hdr == .on and info.enabled and !info.hdr_active,
            .sdr_white = saved.sdr_white,
        };
    }
    return result;
}

fn liveDevices(self: *Host, buffer: *[max_devices]native.struct_desktop_input_device) []native.struct_desktop_input_device {
    return buffer[0..native.desktop_input_devices(self.server, buffer, buffer.len)];
}

fn idOf(device: *const native.struct_desktop_input_device) ?[]const u8 {
    const id = std.mem.sliceTo(&device.id, 0);
    return if (id.len == 0) null else id;
}

fn assignedOutput(self: *Host, id: ?[]const u8) ?[]const u8 {
    const prefs = if (self.preferences) |*value| value else return null;
    return config.input_device.findOutput(prefs.input_devices, id orelse return null);
}

/// Why a touchscreen works where it does, as `direct_touch_select` chose.
fn touchTarget(device: *const native.struct_desktop_input_device, assigned: bool) settings.TouchTarget {
    if (assigned) return if (device.touch_mapped) .configured else .suspended;
    if (device.output[0] == 0) return .layout;
    return if (device.touch_reported) .backend else .builtin;
}

/// IPC's `get_touchscreens`: with the name that the hardware has, like Classic.
pub fn touchList(self: *Host, a: A) ![]const protocol.TouchscreenData {
    if (comptime !kms) return &.{};
    var buffer: [max_devices]native.struct_desktop_input_device = undefined;
    var rows: std.ArrayList(protocol.TouchscreenData) = .empty;
    for (liveDevices(self, &buffer)) |*device| {
        if (!device.touch) continue;
        const id = if (idOf(device)) |text| try a.dupe(u8, text) else null;
        const assigned = assignedOutput(self, id);
        const output = std.mem.sliceTo(&device.output, 0);
        try rows.append(a, .{
            .id = id,
            .name = try a.dupe(u8, std.mem.span(c.libinput_device_get_name(@ptrCast(device.handle.?)))),
            .configured_output = assigned,
            .effective_output = if (output.len > 0) try a.dupe(u8, output) else null,
            .mapping = switch (touchTarget(device, assigned != null)) {
                inline else => |target| @field(@FieldType(protocol.TouchscreenData, "mapping"), @tagName(target)),
            },
        });
    }
    return rows.items;
}

test "native read IPC touchscreen says whether it, the panel or the user chose its display" {
    const t = std.testing;
    var device: native.struct_desktop_input_device = .{ .touch = true, .touch_mapped = true };
    try t.expect(touchTarget(&device, false) == .layout);
    try t.expect(touchTarget(&device, true) == .configured);
    @memcpy(device.output[0..5], "eDP-1");
    try t.expect(touchTarget(&device, false) == .builtin);
    device.touch_reported = true;
    try t.expect(touchTarget(&device, false) == .backend);
    device.touch_mapped = false;
    try t.expect(touchTarget(&device, true) == .suspended);
}

fn devices(self: *Host, a: A, result: *settings.State) !void {
    if (comptime !kms) return;
    var buffer: [max_devices]native.struct_desktop_input_device = undefined;
    const live = liveDevices(self, &buffer);
    var pointers: std.ArrayList(settings.Pointer) = .empty;
    var touchscreens: std.ArrayList(settings.Touchscreen) = .empty;
    for (live) |*device| {
        const handle: *c.libinput_device = @ptrCast(device.handle.?);
        const name = (device_config.friendlyName(a, handle) catch null) orelse "";
        const sysname = try a.dupe(u8, std.mem.span(c.libinput_device_get_sysname(handle)));
        const id = if (idOf(device)) |text| try a.dupe(u8, text) else null;
        if (device.touch) {
            const wanted = assignedOutput(self, id);
            const output = std.mem.sliceTo(&device.output, 0);
            try touchscreens.append(a, .{
                .id = device.token,
                .name = name,
                .sysname = sysname,
                .persistent_id = id,
                .configured_output = wanted,
                .target = touchTarget(device, wanted != null),
                .target_output = try a.dupe(u8, output),
            });
            continue;
        }
        var primary = device_config.isSettingsPointer(handle);
        for (live) |*other| {
            if (other != device and !other.touch and device_config.isTouchpadCompanion(handle, @ptrCast(other.handle.?))) primary = false;
        }
        try pointers.append(a, .{
            .id = device.token,
            .name = name,
            .sysname = sysname,
            .kind = switch (@import("libinput_identity.zig").kind(handle)) {
                .mouse, .pointer => .mouse,
                .touchpad => .touchpad,
                .trackball => .trackball,
            },
            .persistent_id = id,
            .primary = primary,
            .values = pointer_change.read(pointer_settings, handle),
        });
    }
    result.pointers = pointers.items;
    result.touchscreens = touchscreens.items;
}

/// Workspaces are shared by all displays, and each is split or floating.
fn workspaces(self: *Host, a: A, primary: ?[]const u8, active: *u8) !settings.Workspaces {
    var now: native.struct_desktop_workspace_state = .{};
    native.desktop_workspace_state(self.server, &now);
    active.* = @intCast(@max(1, now.current));
    const items = try a.alloc(settings.Workspace, workspace_count);
    for (items, 0..) |*item, index| {
        const bit = @as(u32, 1) << @intCast(index);
        const exists = now.existing & bit != 0;
        item.* = .{
            .exists = exists,
            .output = if (exists) primary else null,
            .layout = if (!now.split_mode or now.floating & bit != 0) .floating else if (now.scrolling & bit != 0) .scrolling else .split,
        };
    }
    return .{ .active = now.split_mode, .default_layout = if (now.split_mode) .split else .floating, .items = items };
}

fn power(self: *Host, a: A) !settings.Power {
    const battery = self.battery.state;
    var result: settings.Power = .{
        .battery = battery.present,
        .percent = battery.percent,
        .health = battery.health,
        .status = if (battery.present) battery.status() else "",
        .source = if (battery.external_power) |external| (if (external) .plugged_in else .on_battery) else null,
        .charge_supported = self.battery.charge.supported,
        .charge_writable = self.battery.charge.writable,
        .charge_percent = self.battery.charge.percent,
    };
    if (self.battery.limit_failed) {
        result.message = @import("i18n").tr("Charging limit could not be changed. Check hardware support, permissions and the start threshold.");
    } else if (self.power_policy.message()) |text| {
        result.message = text;
    }
    var buffer: [192]u8 = undefined;
    if (battery.estimate(&buffer)) |text| result.estimate = try a.dupe(u8, text);
    if (self.power_profiles) |manager| {
        if (manager.active) |profile| result.profile = @backingInt(profile);
        for (&result.profiles, 0..) |*supported, i| supported.* = manager.supports(@fromBackingInt(@intCast(i)));
    }
    return result;
}

// ----- actions -----

/// The split mode, or windows that overlap. Canvas and Scrolling fall back to
/// the latter, which `temporary_mode` tells Settings.
pub fn effectiveMode(self: *Host) config.loader.DesktopMode {
    if (!native.desktop_layout_enabled(self.server)) return .classic;
    return if (native.desktop_layout_scrolling(self.server)) .scrolling else .tiling;
}

// A password change is not a general IPC command. The request must be from
// the unsandboxed focused native Settings process and consume its own input
// serial. An app_id string, a stale serial or a payload alone grants nothing.
fn rotateFromSettings(self: *Host, caller: Ipc.Caller, serial: u32) !void {
    const vault = @import("native_vault.zig");
    if (!vault.rotationAvailable(self)) return error.Unavailable;
    if (serial == 0 or self.vault.editor != null or self.vault.ticket != null or self.polkit.response != null) return error.Busy;
    const ipc = self.ipc orelse return error.Unavailable;
    const connection = ipc.find(caller.client) orelse return error.PermissionDenied;
    if (connection.sandbox != null) return error.PermissionDenied;
    const peer = platform.peer.of(connection.fd) orelse return error.PermissionDenied;
    if (peer.pid <= 0) return error.PermissionDenied;
    const process = platform.child.Handle.peer(connection.fd) orelse platform.child.Handle.open(peer.pid) catch return error.PermissionDenied;
    defer process.close();
    if (!process.alive()) return error.PermissionDenied;

    const scene_lib = @import("native_scene");
    const scene: *scene_lib.struct_server = @ptrCast(@alignCast(self.server));
    const seat = scene.seat orelse return error.Unavailable;
    if (!seat.*.active or seat.*.focus == null) return error.PermissionDenied;
    const focused = seat.*.focus;
    const root = if (focused.*.root != null) focused.*.root else focused;
    if (root == null or root.*.xwayland or root.*.top == null or root.*.app_id == null or focused.*.base == null) return error.PermissionDenied;
    if (!std.mem.eql(u8, std.mem.span(root.*.app_id), "rediwm-settings")) return error.PermissionDenied;
    const owner = scene_lib.wl_resource_get_client(focused.*.base) orelse return error.PermissionDenied;
    var pid: std.posix.pid_t = 0;
    var uid: std.posix.uid_t = 0;
    scene_lib.wl_client_get_credentials(owner, &pid, &uid, null);
    if (pid != peer.pid or uid != peer.uid) return error.PermissionDenied;

    // The app ID is chosen by the client. Check the running executable's
    // device and inode against the installed Settings sibling as well.
    var expected_path: [platform.exe.max_path]u8 = undefined;
    const path = platform.exe.sibling(&expected_path, "rediwm-settings") orelse return error.PermissionDenied;
    const expected = platform.fs.stat(path.ptr) orelse return error.PermissionDenied;
    var proc_path: [64]u8 = undefined;
    const proc = std.fmt.bufPrintSentinel(&proc_path, "/proc/{d}/exe", .{peer.pid}, 0) catch return error.PermissionDenied;
    const actual = platform.fs.stat(proc.ptr) orelse return error.PermissionDenied;
    if (expected.dev != actual.dev or expected.ino != actual.ino or !process.alive()) return error.PermissionDenied;
    if (!scene_lib.seat_take_serial(seat, owner, serial, scene_lib.INPUT_ACTION)) return error.PermissionDenied;
    try vault.requestRotation(self);
}

fn action(context: *anyopaque, caller: Ipc.Caller, change: settings.Action) !?void {
    const self = from(context);
    if (!native.desktop_hardware_active(self.server)) return error.Unavailable;
    switch (change) {
        .output => |patch| {
            try outputs_change.submit(self, caller, &.{patch});
            return null;
        },
        .arrange => |wanted| {
            if (wanted.len == 0 or wanted.len > outputs_change.max_outputs) return error.InvalidRequest;
            var patches: [outputs_change.max_outputs]config.output_config.Patch = undefined;
            for (wanted, patches[0..wanted.len]) |item, *patch| patch.* = .{ .output = item.name, .x = item.x, .y = item.y };
            try outputs_change.submit(self, caller, patches[0..wanted.len]);
            return null;
        },
        .pointer => |wanted| {
            if (comptime !kms) return error.UnknownDevice;
            // As for a reload: never change a mapping under a held button.
            if (!native.desktop_pointer_settings_idle(self.server)) return error.Busy;
            var buffer: [max_devices]native.struct_desktop_input_device = undefined;
            const device = findPointer(self, &buffer, wanted.id) orelse return error.UnknownDevice;
            try pointer_change.set(pointer_settings, @as(*c.libinput_device, @ptrCast(device.handle.?)), wanted.values);
        },
        .pointer_restore => |id| {
            if (comptime !kms) return error.UnknownDevice;
            var buffer: [max_devices]native.struct_desktop_input_device = undefined;
            const device = findPointer(self, &buffer, id) orelse return error.UnknownDevice;
            if (!native.desktop_pointer_settings_idle(self.server)) {
                // Settings asks once, after a failed save. Every device gets
                // its saved values as soon as the button is up.
                self.pointer_refresh_pending = !native.desktop_refresh_pointer_settings(self.server);
                return error.Busy;
            }
            const handle: *c.libinput_device = @ptrCast(device.handle.?);
            const touchpad = @import("libinput_identity.zig").kind(handle) == .touchpad;
            const records: []const config.input_device.Record = if (self.preferences) |*prefs| prefs.input_devices else &.{};
            const wanted = config.input_device.resolve(self.pointerInput(), records, idOf(device), touchpad);
            var restored = true;
            inline for (pointer_settings) |field| {
                const value = @field(wanted, field[0]);
                const same = if (field[1](handle)) |now| now == value else false;
                if (!same and field[2](handle, value) == .failed) restored = false;
            }
            if (!restored) return error.DeviceNotRestored;
        },
        .desktop_mode => |mode| switch (mode) {
            .classic, .tiling, .scrolling => self.setNativeMode(mode),
            .canvas => return error.Unsupported,
        },
        .workspace_layout => |choice| {
            if (choice.workspace == 0 or choice.workspace > workspace_count) return error.InvalidRequest;
            if (!native.desktop_layout_workspace_set(self.server, choice.workspace, @import("native_window_ipc.zig").layoutCode(choice.layout))) return error.Unavailable;
        },
        .vault_password_change => |serial| try rotateFromSettings(self, caller, serial),
        .volume_moved => self.sounds.volumeAsked(),
        .preview_sound => |name| {
            try @import("native_sounds.zig").request(self, caller, .{ .preview = name });
            return null;
        },
        .brightness => |level| {
            if (!std.math.isFinite(level) or level < 0.01 or level > 1) return error.InvalidRequest;
            if (!self.brightnessAllowed()) return error.Unavailable;
            self.brightness.set(self, level);
        },
        .query_brightness => if (self.brightnessAllowed()) {
            self.brightness.query(self);
            self.keyboard_brightness.query(self);
        },
        // Only that it loads: the save that follows is what applies it.
        .cursor_theme => |theme| {
            if (!cursorLoads(self, theme.xcursor)) return error.CursorThemeNotLoaded;
            if (theme.hyprcursor.len != 0) {
                if (!self.managed_seat) return error.Unsupported;
                var staged = @import("native_cursor_theme.zig").Hypr.load(self.io, theme.hyprcursor,
                    if (self.preferences) |*prefs| prefs.input.cursor_size else (config.loader.InputConfig{}).cursor_size) catch
                    return error.CursorThemeNotLoaded;
                staged.deinit();
            }
        },
        .bass, .treble => |value| {
            const manager = self.audio.manager orelse return error.Unavailable;
            if (!(if (change == .bass) manager.setBass(value) else manager.setTreble(value))) return error.Unavailable;
        },
        .balance => |value| (self.audio.manager orelse return error.Unavailable).setMasterBalance(value),
        .remember_radios => |radios| self.radios_before = radios,
        .reload_theme => reload.request(self, .theme),
        .preview => |text| try reload.preview(self, caller.client, text),
        .end_preview => reload.endPreview(self, caller.client),
        .proxy_changed => (self.app orelse return error.Unavailable).worker.refreshProxy(),
        .zone_arrangement, .zone_wallpaper, .toggle_panorama, .export_colors => return error.Unsupported,
    }
}

fn findPointer(self: *Host, buffer: *[max_devices]native.struct_desktop_input_device, id: u64) ?*native.struct_desktop_input_device {
    for (liveDevices(self, buffer)) |*device| if (device.token == id and !device.touch) return device;
    return null;
}

fn cursorLoads(self: *Host, name: []const u8) bool {
    var options = ui.xcursor.Theme.Options.environment();
    options.name = if (name.len == 0 or std.mem.eql(u8, name, "default")) self.env.getPosix("XCURSOR_THEME") orelse "default" else name;
    options.size = if (self.preferences) |*prefs| prefs.input.cursor_size else (config.loader.InputConfig{}).cursor_size;
    var theme = ui.xcursor.Theme.init(std.heap.c_allocator, options) catch return false;
    defer theme.deinit();
    return theme.get("default") != null;
}
