//! `get_settings_state` and `settings_action`: the compositor's half of
//! rediwm-settings (`protocol_settings.zig` has the types and the rules).
const std = @import("std");
const Server = @import("../Server.zig");
const Output = @import("../Output.zig");
const Pointer = @import("../Pointer.zig");
const Client = @import("server.zig").Client;
const protocol = @import("protocol.zig");
const settings = @import("protocol_settings.zig");
const libinput = @import("../libinput.zig");
const zones = @import("../hybrid_zones.zig");
const workspaces = @import("../workspaces.zig");
const vrr = @import("../output/vrr.zig");
const hdr = @import("../output/hdr.zig");
const modes = @import("../output_modes.zig");
const jobs = @import("../config_runtime/save_jobs.zig");
const transformFromWl = @import("../output_transform_wl.zig").fromWl;
const config_apply = @import("../config_runtime/apply.zig");
const pointer_change = @import("../pointer_change.zig");
const A = std.mem.Allocator;

const wlr = @import("wlroots");
extern fn glGetString(name: c_uint) ?[*:0]const u8;

fn glString(name: c_uint) []const u8 {
    const value = std.mem.span(glGetString(name) orelse return "");
    return if (std.unicode.utf8ValidateSlice(value)) value else "";
}

fn diagnostics(server: *Server) settings.Diagnostics {
    const data = @import("handlers_data.zig");
    const stats = &@import("stats.zig").global_stats;
    const renderer = server.renderer;
    const drm = renderer.getDrmFd();
    const gl_renderer = 0x1F01;
    const gl_version = 0x1F02;
    server.ensureGpuTimer();
    if (server.gpu_timer) |timer| timer.collect(&server.gpu_recent);
    const cpu = stats.cpu_frame.summary();
    const gpu = stats.gpu_elapsed.summary();
    const timing = stats.timing();
    return .{
        .backend = data.getBackendName(server.backend),
        .renderer = data.getRendererName(renderer),
        .gl_renderer = if (renderer.isGles2()) glString(gl_renderer) else "",
        .gl_version = if (renderer.isGles2()) glString(gl_version) else "",
        .drm = if (drm >= 0) @import("../gl_vendor.zig").fdRdev(drm) else null,
        .dmabuf = drm >= 0 and renderer.getTextureFormats(@backingInt(wlr.BufferCap.dmabuf)) != null,
        .xwayland = server.xwayland != null,
        .qt_colors = server.qt_app_colors,
        .cpu_samples = cpu.samples,
        .cpu_ms = cpu.avg_ms,
        .gpu_samples = gpu.samples,
        .gpu_ms = gpu.avg_ms,
        .interval_ms = timing.frame_time_ms,
        .missed = timing.missed_frames,
    };
}

pub fn state(server: *Server, a: A, include_diagnostics: bool) !protocol.Response {
    var result: settings.State = .{
        .scale_override = server.scale_override,
        .xwayland_scale = server.xwaylandScale(),
        .xwayland_scale_pending = server.xwaylandScalePending(),
        .renderer = if (server.renderer.isGles2()) .gles2 else .vulkan,
        .renderer_fallback = server.renderer_fallback,
        .renderer_forced = server.environ.getPosix("WLR_RENDERER") != null,
        .vulkan_available = @import("../server/renderer.zig").available(server),
        .lid = server.input.lid.present(),
        .key_repeat_delay = @intCast(@min(server.config.input.key_repeat_delay, std.math.maxInt(i32))),
        .key_repeat_rate = @intCast(@min(server.config.input.key_repeat_rate, std.math.maxInt(i32))),
        .cursor_theme = server.input.cursorThemeName(),
        .hyprcursor_theme = server.input.hyprcursorThemeName(),
        .hyprcursor_available = !server.greeter_mode,
        .active_layout = if (server.input_sources) |sources| sources.active_group else 0,
        .panorama = server.world.panorama.requested(),
        .brightness = server.brightness.level,
        .brightness_failed = server.brightness.failed,
        .keyboard_brightness = server.keyboard_brightness.level,
        .transfers = if (server.transfers) |client| client.model.present() else false,
    };
    if (server.config.compositor.desktop_mode != server.persisted_desktop_mode) result.temporary_mode = server.config.compositor.desktop_mode;
    result.theme_path = server.theme_path;
    result.wallpaper_source = server.wallpaper_source;
    if (server.audio) |audio| {
        const bass = audio.getBass();
        result.bass = .{ .gain = bass.gain, .treble = bass.treble, .available = bass.available, .save_failed = bass.save_failed };
    }
    result.radios_before = server.rfkill_before;
    if (server.input.keyboards.first()) |keyboard| {
        const repeat = keyboard.device.toKeyboard().repeat_info;
        result.key_repeat_delay = repeat.delay;
        result.key_repeat_rate = repeat.rate;
    }
    if (server.getDefaultOutput()) |output| {
        result.default_output = std.mem.span(output.wlr_output.name);
        result.active_workspace = @max(1, output.workspace_id);
    }
    if (server.effectivePrimaryOutput()) |output| result.primary_output = std.mem.span(output.wlr_output.name);
    if (include_diagnostics) result.diagnostics = diagnostics(server);
    result.outputs = try outputs(server, a, include_diagnostics);
    result.pointers = try pointers(server, a);
    result.touchscreens = try touchscreens(server, a);
    result.workspaces = try workspaceList(server, a);
    result.power = try power(server, a);
    result.app_colors = appColors(server);
    return .{ .ok = .{ .settings_state = result } };
}

fn outputs(server: *Server, a: A, include_diagnostics: bool) ![]const settings.Output {
    var list: std.ArrayList(settings.Output) = .empty;
    var iterator = server.outputs.iterator(.forward);
    while (iterator.next()) |output| {
        const raw = output.wlr_output;
        var advertised: std.ArrayList(modes.Choice) = .empty;
        var mode_iterator = raw.modes.iterator(.forward);
        while (mode_iterator.next()) |mode| try advertised.append(a, modes.Choice.fromMode(mode));
        const count = advertised.items.len;
        // Tests timings with the driver, so once per mode change.
        const probed_at: [4]i32 = .{ @intFromBool(raw.enabled), raw.width, raw.height, raw.refresh };
        if (output.settings_modes_at == null or !std.meta.eql(output.settings_modes_at.?, probed_at)) {
            output.settings_modes.clearRetainingCapacity();
            var probed: std.ArrayList(modes.Choice) = .empty;
            try probed.appendSlice(a, advertised.items);
            modes.appendCustom(a, &probed, raw) catch {};
            for (probed.items[count..]) |choice| output.settings_modes.append(@import("../main.zig").gpa, .{ .width = choice.width, .height = choice.height, .refresh_mhz = choice.refresh }) catch break;
            output.settings_modes_at = probed_at;
        }
        const listed = try a.alloc(settings.Mode, count);
        for (advertised.items, listed) |mode, *entry| entry.* = .{ .width = mode.width, .height = mode.height, .refresh_mhz = mode.refresh };
        var box: @import("wlroots").Box = undefined;
        server.output_layout.getBox(raw, &box);
        try list.append(a, .{
            .name = std.mem.span(raw.name),
            .enabled = output.isLogicallyEnabled(),
            .placed = output.isAvailable() and box.width > 0 and box.height > 0,
            .x = box.x,
            .y = box.y,
            .logical_width = box.width,
            .logical_height = box.height,
            .width = raw.width,
            .height = raw.height,
            .refresh_mhz = raw.refresh,
            .scale = raw.scale,
            .transform = transformFromWl(raw.transform),
            .modes = listed,
            .custom_modes = try a.dupe(settings.Mode, output.settings_modes.items),
            .backend = if (!include_diagnostics) "" else if (raw.isDrm()) "DRM" else if (raw.isWl()) "Wayland" else if (raw.isHeadless()) "Headless" else @import("handlers_data.zig").getBackendName(server.backend),
            .scanout_allowed = if (include_diagnostics) raw.isDirectScanoutAllowed() else null,
            .direct_scanout = if (include_diagnostics) if (server.scene_outputs.get(raw)) |scene| scene.directScanout() else false else false,
            .adaptive_sync = vrr.mode(output),
            .adaptive_sync_supported = vrr.supported(output),
            .adaptive_sync_active = vrr.active(output),
            .adaptive_sync_needs_modeset = output.vrr.needs_modeset,
            .scroll_direction = @import("../scroll_tiling.zig").setting(output),
            .hdr = hdr.mode(output),
            .hdr_supported = hdr.supported(output),
            .hdr_active = hdr.active(output),
            .hdr_refused = hdr.refused(output),
            .sdr_white = hdr.sdrWhite(output),
        });
    }
    return list.items;
}

fn pointers(server: *Server, a: A) ![]const settings.Pointer {
    var list: std.ArrayList(settings.Pointer) = .empty;
    var iterator = server.input.pointers.iterator(.forward);
    while (iterator.next()) |pointer| {
        const device = pointer.device;
        var primary = libinput.isSettingsPointer(device);
        var others = server.input.pointers.iterator(.forward);
        while (others.next()) |other| {
            if (other != pointer and libinput.isTouchpadCompanion(device, other.device)) primary = false;
        }
        try list.append(a, .{
            .id = pointer.id,
            .name = try deviceName(a, device),
            .sysname = libinput.getSysname(device),
            .kind = switch (libinput.getKind(device)) {
                .mouse, .pointer => .mouse,
                .touchpad => .touchpad,
                .trackball => .trackball,
            },
            .persistent_id = pointer.persistentId(),
            .primary = primary,
            .values = pointer_change.read(config_apply.pointer_settings, device),
        });
    }
    return list.items;
}

/// Empty when the device reports no name; Settings has its own words then.
fn deviceName(a: A, device: *@import("wlroots").InputDevice) ![]const u8 {
    if (libinput.getFriendlyName(a, device) catch null) |name| return name;
    return if (device.name) |name| std.mem.span(name) else "";
}

fn touchscreens(server: *Server, a: A) ![]const settings.Touchscreen {
    const touch = @import("../input/touch.zig");
    var list: std.ArrayList(settings.Touchscreen) = .empty;
    var iterator = server.input.touch.devices.iterator(.forward);
    while (iterator.next()) |tracked| {
        const resolved = touch.mapping(tracked);
        try list.append(a, .{
            .id = tracked.id,
            .name = try deviceName(a, tracked.device),
            .sysname = libinput.getSysname(tracked.device),
            .persistent_id = tracked.persistentId(),
            .configured_output = tracked.configuredOutput(),
            .target = switch (resolved.kind) {
                inline else => |kind| @field(settings.TouchTarget, @tagName(kind)),
            },
            .target_output = if (resolved.output) |output| std.mem.span(output.wlr_output.name) else "",
        });
    }
    return list.items;
}

fn workspaceList(server: *Server, a: A) !settings.Workspaces {
    const manager = &server.world.workspaces;
    const items = try a.alloc(settings.Workspace, workspaces.count);
    for (items, 1..) |*item, number| {
        const id: u8 = @intCast(number);
        const slot = manager.slots[id - 1];
        item.* = .{
            .exists = slot.exists,
            .output = if (slot.output) |output| std.mem.span(output.wlr_output.name) else null,
            .layout = manager.layoutOf(id),
        };
        if (slot.zones) |pair| {
            item.arrangement = if (pair.orientation == .rows) 1 else 2;
            item.zones = .{ zone(server, id + workspaces.count), zone(server, id) };
        }
    }
    return .{ .active = manager.active, .default_layout = manager.defaultLayout(), .last_tiled = manager.last_tiled, .items = items };
}

fn zone(server: *Server, id: u8) settings.Zone {
    const manager = &server.world.workspaces;
    const pair = manager.slots[zones.owner(id) - 1].zones orelse return .{};
    const wallpaper = (if (id > workspaces.count) pair.first else pair.second).wallpaper orelse return .{};
    const failed = if (manager.slots[zones.owner(id) - 1].output) |output|
        output.workspace_id == zones.owner(id) and output.zone_headers.wallpapers.forZone(id).failed(wallpaper)
    else
        false;
    return .{ .wallpaper = wallpaper, .wallpaper_failed = failed };
}

fn power(server: *Server, a: A) !settings.Power {
    const policy = &server.power_policy;
    const battery = policy.state;
    var result: settings.Power = .{
        .battery = battery.present,
        .percent = battery.percent,
        .health = battery.health,
        .status = if (battery.present) battery.status() else "",
        .source = policy.source,
        .message = policy.message,
        .enabled = policy.enabled(),
        .charge_supported = policy.charge_limit.supported,
        .charge_writable = policy.charge_limit.writable,
        .charge_percent = policy.charge_limit.percent,
    };
    var buf: [192]u8 = undefined;
    if (battery.estimate(&buf)) |text| result.estimate = try a.dupe(u8, text);
    if (server.power_profiles) |manager| {
        if (manager.active) |profile| result.profile = @backingInt(profile);
        for (&result.profiles, 0..) |*supported, i| supported.* = manager.supports(@fromBackingInt(@intCast(i)));
    }
    return result;
}

fn appColors(server: *Server) settings.AppColors {
    const colors = &server.app_colors;
    var result: settings.AppColors = .{ .busy = colors.job != null };
    if (colors.failure) |err| result.failure = @errorName(err);
    if (colors.action) |action| result.action = switch (action) {
        .gtk => .gtk,
        .qt => .qt,
        .follow => .follow,
        .dialog_order, .gtk_window_controls => null,
    };
    if (colors.result) |found| {
        result.done = true;
        result.qt_error = if (found.qt_error) |err| @errorName(err) else null;
        result.gtk_notified = found.gtk_notified;
        result.qt5 = found.support.qt5;
        result.qt6 = found.support.qt6;
    }
    return result;
}

pub fn run(server: *Server, client: ?*Client, request_id: ?protocol.RequestId, action: settings.Action) !protocol.Response {
    const caller = client orelse return .{ .err = "ClientRequired" };
    const reply: @import("../output/persist.zig").Reply = .{ .ipc = .{ .client_id = caller.id, .request_id = request_id } };
    switch (action) {
        .output => |patch| {
            const output = server.findOutputByName(patch.output) orelse return .{ .err = "UnknownOutput" };
            output.applyAndPersist(patch, reply) catch |err| return .{ .err = @errorName(err) };
            return .{ .ok = .async_pending };
        },
        .arrange => |wanted| {
            var buf: [32]Output.Placement = undefined;
            if (wanted.len == 0 or wanted.len > buf.len) return .{ .err = "InvalidRequest" };
            for (wanted, buf[0..wanted.len]) |item, *placement|
                placement.* = .{ .output = server.findOutputByName(item.name) orelse return .{ .err = "UnknownOutput" }, .x = item.x, .y = item.y };
            Output.arrange(server, buf[0..wanted.len], reply) catch |err| return .{ .err = @errorName(err) };
            return .{ .ok = .async_pending };
        },
        .vault_password_change => return .{ .err = "Unsupported" },
        .volume_moved => server.sounds.volumeAsked(),
        .preview_sound => |name| return @import("../audio/sounds.zig").request(server, caller, request_id, .{ .preview = name }),
        .brightness => |level| {
            if (!std.math.isFinite(level) or level < 0.01 or level > 1) return .{ .err = "InvalidRequest" };
            server.brightness.set(server, level);
        },
        .query_brightness => {
            server.brightness.query(server);
            server.keyboard_brightness.query(server);
        },
        .desktop_mode => |mode| @import("../config_runtime/workspace_controls.zig").mode(server, mode, false) catch |err| return .{ .err = @errorName(err) },
        .pointer => |change| {
            const pointer = Pointer.find(&server.input, change.id) orelse return .{ .err = "UnknownDevice" };
            pointer_change.set(config_apply.pointer_settings, pointer.device, change.values) catch |err| return .{ .err = @errorName(err) };
        },
        .pointer_restore => |id| {
            const pointer = Pointer.find(&server.input, id) orelse return .{ .err = "UnknownDevice" };
            if (!config_apply.applyPointerDevice(pointer)) return .{ .err = "DeviceNotRestored" };
        },
        .workspace_layout => |choice| @import("../config_runtime/workspace_controls.zig").layout(server, choice.workspace, choice.layout),
        .zone_arrangement => |choice| zones.setArrangement(server, choice.workspace, choice.choice),
        .zone_wallpaper => |choice| {
            if (choice.path) |path| if (!std.fs.path.isAbsolute(path) or path.len > std.fs.max_path_bytes) return .{ .err = "InvalidRequest" };
            zones.setWallpaper(server, choice.zone, choice.path) catch |err| return .{ .err = @errorName(err) };
        },
        .cursor_theme => |theme| {
            const size = server.config.input.cursor_size;
            if (!server.input.applyCursorThemeImpl(theme.xcursor, theme.hyprcursor, size, false, true)) return .{ .err = "CursorThemeNotLoaded" };
        },
        .toggle_panorama => @import("../world/panorama.zig").toggle(server),
        .export_colors => |target| {
            if (target == .follow or server.app_colors.job != null or server.config.compositor.follow_app_colors) return .{ .err = "Busy" };
            const manager = @import("../config_runtime/app_colors.zig");
            manager.start(server, if (target == .gtk) .gtk else .qt) catch |err| manager.fail(server, err);
        },
        .bass, .treble => |value| {
            const audio = server.audio orelse return .{ .err = "Unavailable" };
            const applied = if (action == .bass) audio.setBass(value) else audio.setTreble(value);
            if (!applied) return .{ .err = "Unavailable" };
        },
        .balance => |value| {
            const audio = server.audio orelse return .{ .err = "Unavailable" };
            audio.setMasterBalance(value);
        },
        .proxy_changed => server.proxy_loaded = false,
        .reload_theme => @import("../config_runtime/watcher.zig").reloadActiveTheme(server),
        .remember_radios => |radios| server.rfkill_before = radios,
        .preview => |text| {
            try @import("../config_runtime/watcher.zig").previewConfig(server, text);
            server.settings_preview = caller.id;
        },
        .end_preview => endPreview(server, caller.id),
    }
    server.settingsChanged();
    return .{ .ok = .handled };
}

/// The saved file is what counts again: the preview ended, or its client is gone.
pub fn endPreview(server: *Server, client_id: u64) void {
    if (server.settings_preview != client_id) return;
    server.settings_preview = null;
    @import("../config_runtime/app_colors.zig").sync(server);
    server.saveLoginTheme();
    @import("../config_runtime/watcher.zig").reloadConfig(server);
}
