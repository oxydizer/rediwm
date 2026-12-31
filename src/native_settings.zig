//! Clint's half of rediwm-settings, as `ipc/settings_state.zig` is the
//! wlroots compositor's: `get_settings_state` and `settings_action`. The types
//! and the rules are in `ipc/protocol_settings.zig`; the pages belong to
//! Settings. What this desktop does not have (zones, Panorama,
//! automatic power actions) is left at the state's defaults, and an action
//! for it answers `Unsupported`.
const std = @import("std");
const native = @import("c_native");
const ui = @import("ui");
const config = @import("config");
const platform = @import("platform");
const settings = @import("ipc/protocol_settings.zig");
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
    // Publish the catalog on the existing worker, not on the main thread.
    // IPC launches and catalog waits must not need a prior Start click.
    if (self.app) |*app| app.worker.enqueue(.{ .kind = .catalog, .path = "" });
    const test_input = @import("native_options").test_input and kms and @import("native_test_motion.zig").fixture(self);
    self.ipc = try Ipc.create(self.loop, self.env, self.socket, .{
        .context = self,
        .desktop_events = true,
        .managed_seat = self.managed_seat,
        .can_restart = self.can_restart,
        .xwayland = @import("native_options").xwayland,
        .session_action = @import("native_ipc_session.zig").action,
        .storage = if (@import("builtin").os.tag == .linux) @import("native_ipc_jobs.zig").storage else null,
        .fixture_reads = if (kms and @import("native_options").test_input) @import("native_test_motion.zig").fixtureReads else null,
        .observer = .{
            .epoch = @import("native_ipc.zig").windowEpoch,
            .matches = @import("native_ipc.zig").matches,
            .frame_layout = if (@import("native_options").test_waits and self.preferences != null and self.preferences.?.ipc.automation) @import("native_ipc.zig").frameLayout else null,
            .launch_token = if (test_input) @import("native_ipc.zig").launchToken else null,
            .launch_started = if (test_input) @import("native_ipc.zig").launchStarted else null,
            .widget_wait = if (test_input) @import("native_ipc.zig").widgetWait else null,
            .output_exists = @import("native_ipc.zig").outputExists,
        },
        .test_gestures = if (test_input) .{
            .available = @import("native_test_gesture.zig").available,
            .dispatch = @import("native_test_gesture.zig").dispatch,
            .close = @import("native_test_gesture.zig").close,
        } else null,
        .test_motion = if (test_input) @import("native_test_motion.zig").dispatch else null,
        .test_input_state = if (test_input) @import("native_test_motion.zig").inputState else null,
        .test_capture = if (@import("native_test_screenshot.zig").enabled(self)) @import("native_test_screenshot.zig").Manager.request else null,
        .test_sample = if (@import("native_test_screenshot.zig").enabled(self)) @import("native_test_screenshot.zig").sample else null,
        .test_capture_close = if (@import("native_test_screenshot.zig").enabled(self)) @import("native_test_screenshot.zig").Manager.close else null,
        .test_dump = if (@import("native_test_screenshot.zig").enabled(self)) @import("native_test_buffer.zig").dump else null,
        .test_key = if (test_input) @import("native_test_motion.zig").key else null,
        .test_key_close = if (test_input) @import("native_test_motion.zig").keyClose else null,
        .test_click = if (test_input) @import("native_test_motion.zig").click else null,
        .test_button = if (test_input) @import("native_test_motion.zig").button else null,
        .test_button_close = if (test_input) @import("native_test_motion.zig").buttonClose else null,
        .test_drag = if (test_input)
            .{ .prepare = @import("native_test_motion.zig").dragPrepare, .step = @import("native_test_motion.zig").dragStep, .cancel = @import("native_test_motion.zig").buttonClose }
        else
            null,
        .test_settings_panel = if (test_input and installed()) @import("native_ipc.zig").settingsPanel else null,
        .locked = locked,
        .allowed = allowed,
        .query = @import("native_ipc.zig").query,
        .reload_config = reload.reloadForClient,
        .config_loaded = reload.configLoaded,
        .service_query = @import("native_ipc_services.zig").query,
        .service_action = @import("native_ipc_services.zig").action,
        .window_action = @import("native_ipc.zig").windowAction,
        .canvas_available = canvasAvailable,
        .window_zoom_available = @import("native_ipc_windows.zig").zoomAvailable,
        .shell_action = @import("native_ipc_shell.zig").action,
        .state = state,
        .action = action,
        .spawn = spawn,
        .open_menu = openMenu,
        .gone = gone,
    });
    if (@import("native_test_screenshot.zig").enabled(self)) {
        const ipc = self.ipc.?;
        ipc.inspection = @import("native_client_inspection.zig").create(ipc, self) catch |err| {
            std.log.warn("client inspection unavailable: {t}", .{err});
            return;
        };
    }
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

fn canvasAvailable(context: *anyopaque) bool {
    return native.desktop_canvas_available(from(context).server);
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

pub fn spawn(context: *anyopaque, argv: []const []const u8) !void {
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
        // The build decides here, not the saved setting.
        .renderer_forced = true,
        .key_repeat_delay = @intCast(@min(input.key_repeat_delay, std.math.maxInt(i32))),
        .key_repeat_rate = @intCast(@min(input.key_repeat_rate, std.math.maxInt(i32))),
        .cursor_theme = @import("native_session.zig").cursorSelection(self.env, if (self.preferences) |*prefs| prefs else null).name,
        .active_layout = self.sources.group orelse 0,
        .radios_before = self.radios_before,
        .bass = bassState(self),
        .transfers = if (self.transfer_client) |client| client.model.present() else false,
    };
    if (self.brightnessAllowed()) {
        result.brightness = self.brightness.level;
        result.brightness_failed = self.brightness.failed;
        result.keyboard_brightness = self.keyboard_brightness.level;
    }
    if (effectiveMode(self) != self.config_reload.saved_mode) result.temporary_mode = effectiveMode(self);
    result.outputs = try outputs(self, a);
    for (result.outputs) |output| if (output.placed) {
        // Head zero has the taskbar and gets new windows.
        result.primary_output = primaryName(self, a) catch output.name;
        result.default_output = result.primary_output;
        break;
    };
    try devices(self, a, &result);
    if (kms and self.managed_seat and native.desktop_pointer_settings_available(self.server))
        result.strict_disable_while_typing = self.pointerInput().strict_disable_while_typing;
    result.workspaces = try workspaces(self, a, result.primary_output, &result.active_workspace);
    result.power = try power(self, a);
    return result;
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

pub fn devices(self: *Host, a: A, result: *settings.State) !void {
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
            const wanted = if (self.preferences) |*prefs| if (id) |key| config.input_device.findOutput(prefs.input_devices, key) else null else null;
            const output = std.mem.sliceTo(&device.output, 0);
            try touchscreens.append(a, .{
                .id = device.token,
                .name = name,
                .sysname = sysname,
                .persistent_id = id,
                .configured_output = wanted,
                .target = if (wanted != null) (if (device.touch_mapped) .configured else .suspended) else if (output.len > 0) .backend else .layout,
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
            .layout = if (now.split_mode and now.floating & bit == 0) (if (now.scroll_mode) .scrolling else .split) else .floating,
        };
    }
    return .{ .active = now.split_mode, .default_layout = if (now.split_mode) (if (now.scroll_mode) .scrolling else .split) else .floating, .last_tiled = self.last_native_tiled, .items = items };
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

/// Report actual native placement; saved Scrolling can temporarily fall
/// back when no usable head remains. Canvas requires a single composed output on a qualified backend.
pub fn effectiveMode(self: *Host) config.loader.DesktopMode {
    return if (native.desktop_layout_canvas(self.server)) .canvas else if (native.desktop_layout_scrolling(self.server)) .scrolling else if (native.desktop_layout_enabled(self.server)) .tiling else .classic;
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
        .desktop_mode => |mode| try self.setNativeMode(mode),
        .workspace_layout => |choice| {
            if (choice.workspace == 0 or choice.workspace > workspace_count) return error.InvalidRequest;
            const scrolling = native.desktop_layout_scrolling(self.server);
            if ((choice.layout == .scrolling and !scrolling) or (choice.layout == .split and scrolling)) return error.Unsupported;
            if (!native.desktop_layout_workspace_set(self.server, choice.workspace, choice.layout != .floating)) return error.Unavailable;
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
            if (theme.hyprcursor.len != 0) return error.Unsupported;
            if (!cursorLoads(self, theme.xcursor)) return error.CursorThemeNotLoaded;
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
        // Clint sets no proxy variables for new apps; those that read the saved
        // preference themselves have it already.
        .proxy_changed, .zone_arrangement, .zone_wallpaper, .toggle_panorama, .export_colors => return error.Unsupported,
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
