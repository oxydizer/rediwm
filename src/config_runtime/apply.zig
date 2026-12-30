//! Apply parsed configuration to the running compositor. Kept outside the config module.
const std = @import("std");
const Pointer = @import("../Pointer.zig");
const Server = @import("../Server.zig");
const loader = @import("config").loader;
const Config = loader.Config;
const InputConfig = loader.InputConfig;
const window_rules = loader.window_rules;
const keybinds = @import("config").keybinds;
const actions = @import("actions.zig");
const libinput = @import("../libinput.zig");
const camera_mod = @import("../camera.zig");
const theme_mod = @import("ui").theme;
const ui_input = @import("ui").input;
const ui_wheel = @import("ui").wheel;
const anim = @import("ui").anim;
const log = std.log.scoped(.config);
const outputsLayoutEql = loader.outputsLayoutEql;
const outputsColorEql = loader.outputsColorEql;
const nightLightEql = loader.nightLightEql;
const inputEql = loader.inputEql;
const themeEql = loader.themeEql;
const wheelAccel = loader.wheelAccel;
pub const applyInactiveOpacity = applyWindowOpacity;
pub fn applyDiff(server: *Server, old: Config, new: Config) void {
    if (old.automount_removable != new.automount_removable) @import("../storage/session_owner.zig").configure(server, new.automount_removable);
    @import("../taskbar/preview.zig").configChanged(server, &old.compositor, &new.compositor);
    server.world.overview.cancel(&server.world);
    const pack_changed = !std.mem.eql(u8, old.theme_base, new.theme_base) or
        !std.mem.eql(u8, if (old.theme_pack) |pack| pack.root else "", if (new.theme_pack) |pack| pack.root else "") or
        !std.mem.eql(u8, if (old.theme_pack) |pack| pack.bytes else "", if (new.theme_pack) |pack| pack.bytes else "");
    if (old.compositor.window_gap != new.compositor.window_gap or old.compositor.scroll_center != new.compositor.scroll_center or
        old.compositor.scroll_column_width != new.compositor.scroll_column_width) server.world.workspaces.tiler.schedule(server);
    if (old.compositor.title_rail_width != new.compositor.title_rail_width) @import("../toplevel/rail.zig").applyWidth(server);
    if (!std.meta.eql(old.region, new.region)) applyRegion(server);
    if (old.compositor.dialog_button_order != new.compositor.dialog_button_order) applyDialogButtonOrder(server);
    if (!std.meta.eql(old.compositor.buttonUnderglow(), new.compositor.buttonUnderglow())) applyButtonUnderglow(server);
    if (old.compositor.window_controls != new.compositor.window_controls) applyWindowControls(server);
    if (!std.mem.eql(u8, old.compositor.default_file_manager, new.compositor.default_file_manager) or
        !std.mem.eql(u8, old.compositor.default_terminal, new.compositor.default_terminal))
    {
        var output_it = server.outputs.iterator(.forward);
        while (output_it.next()) |output| output.dock.invalidate();
        server.settingsChanged();
    }
    if (server.ipc) |ipc| {
        ipc.checkSandboxAllowances();
    }
    if (old.ipc.automation != new.ipc.automation) log.warn("[ipc] automation = {} takes effect after restart", .{new.ipc.automation});
    if (old.polkit.enable != new.polkit.enable or !std.mem.eql(u8, old.polkit.helper_socket, new.polkit.helper_socket)) server.configurePolkit(new.polkit);
    if (!outputsLayoutEql(old.outputs, new.outputs)) {
        // Those that are on come first: the windows of one that goes off need
        // a place.
        const Output = @import("../Output.zig");
        Output.keepOneOnFirst(server);
        for ([_]bool{ true, false }) |on| {
            var output_it = server.outputs.iterator(.forward);
            while (output_it.next()) |output| {
                const saved = Output.configured(server, output.wlr_output);
                if ((output.kept_on or (if (saved) |config| config.enabled else true)) == on) output.applyConfig();
            }
        }
        Output.syncLayout(server);
        Output.keepOneOn(server);
    }
    // Adaptive sync is decided per frame (output/vrr.zig); a frame applies it.
    if (!loader.outputsAdaptiveSyncEql(old.outputs, new.outputs)) server.scheduleFrames();
    // Linear blending switches at once (output/hdr.zig), not with the next damage.
    if (!loader.outputsHdrEql(old.outputs, new.outputs)) {
        @import("../output/hdr.zig").syncAll(server);
        server.queueLoginHdr();
    }
    if (!outputsColorEql(old.outputs, new.outputs) or !nightLightEql(old.night_light, new.night_light)) {
        server.night_light.reconfigure(new.night_light);
    }
    @import("ui").shell_icons.configure(server.io, if (new.theme_pack) |pack| pack.root else "");
    if (pack_changed or !std.mem.eql(u8, old.compositor.icon_theme, new.compositor.icon_theme)) @import("theme_pack.zig").configureIcons(server);
    theme_mod.global = new.theme;
    theme_mod.taskbar_override = if (new.taskbar_theme) |chosen| theme_mod.taskbarTokens(chosen) else null;
    @import("ui").text.setFontPreferences(theme_mod.global.font, theme_mod.global.mono_font, theme_mod.global.font_rendering);
    const previous_zoom = server.world.camera.targetZoom();
    const saved_zoom = server.world.workspaces.saved_camera.targetZoom();
    camera_mod.configureZoom(new.compositor);

    // Clamp zoom indices to the new table without creating undo entries.
    {
        server.undo.applying = true;
        defer server.undo.applying = false;
        const max_index = camera_mod.zoom_levels.len - 1;
        var tops = server.world.toplevels.iterator(.forward);
        while (tops.next()) |top| {
            if (top.zoom_index > max_index) {
                top.setZoom(max_index, server.input.cursor.x, server.input.cursor.y);
            }
        }
    }

    if (!inputEql(old.input, new.input) or !@import("config").input_device.eql(old.input_devices, new.input_devices)) {
        applyInputConfig(server, new.input);
        // Touchscreen mapping reads the records, not [input]; remapping also
        // cancels active points, so only a real record change triggers it.
        if (!@import("config").input_device.eql(old.input_devices, new.input_devices)) server.input.touch.remap();
    }
    if (!@import("config").keymap.namesEqual(old.input, new.input)) {
        if (new.keyboard_keymap) |map| {
            var keyboards = server.input.keyboards.iterator(.forward);
            while (keyboards.next()) |keyboard| {
                if (server.virtual_input) |virtual_input| if (keyboard.device == &virtual_input.keyboard.wlr_kbd.base) continue;
                _ = keyboard.device.toKeyboard().setKeymap(map);
            }
        }
    }
    if (!@import("config").keymap.namesEqual(old.input, new.input) or !std.mem.eql(u8, old.input.xkb_labels, new.input.xkb_labels)) {
        if (server.input_sources) |sources| sources.reload();
    }

    if (old.compositor.minimumZoomPercent() != new.compositor.minimumZoomPercent() or
        !std.mem.eql(u8, old.compositor.zoom_percents, new.compositor.zoom_percents))
    {
        const world = &server.world;
        world.workspaces.saved_camera.zoom_index = camera_mod.nearestIndex(saved_zoom);
        world.camera.zoom_index = camera_mod.nearestIndex(previous_zoom);
        if (world.camera.focus_zoom != null) world.camera.focus_zoom = camera_mod.clampZoom(previous_zoom);
        @import("../Output.zig").recomputeWorldBounds(server);
        server.settingsChanged();
    }

    if (old.compositor.clipboard_history and !new.compositor.clipboard_history) server.clipboard_history.clear();
    if (old.compositor.desktop_icons_fixed != new.compositor.desktop_icons_fixed) {
        server.scheduleFrames();
        server.settingsChanged();
    }

    if (old.compositor.mini_map_enabled != new.compositor.mini_map_enabled or
        old.compositor.mini_map_position != new.compositor.mini_map_position or
        old.compositor.mini_map_hide_ms != new.compositor.mini_map_hide_ms)
    {
        server.world.mini_map.reconfigure();
        server.scheduleFrames();
        server.settingsChanged();
    }
    server.world.workspaces.tiler.schedule(server);
    var any_taskbar_changed = false;
    var iterator = server.world.toplevels.iterator(.forward);
    while (iterator.next()) |toplevel| {
        if (!toplevel.rules_resolved) continue;
        const prev_rules = toplevel.live_rules;
        const was_on_top = @import("../window_stacking.zig").alwaysOnTop(toplevel);
        const resolved = window_rules.resolve(new.window_rules, toplevel.currentIdentity());
        toplevel.live_rules = window_rules.LiveRules.fromResolved(resolved);
        toplevel.matched_rules = resolved.matched_rules;
        @import("../auto_tiling.zig").observe(toplevel);
        @import("../window_stacking.zig").rulesChanged(toplevel, was_on_top);

        if (toplevel.live_rules.decorations != prev_rules.decorations or old.compositor.other_app_chrome != new.compositor.other_app_chrome or
            old.compositor.titlebar_visibility != new.compositor.titlebar_visibility)
            toplevel.refreshDecorations();
        if (toplevel.live_rules.skip_taskbar != prev_rules.skip_taskbar) {
            any_taskbar_changed = true;
        }
    }

    server.world.workspaces.setMode(server, new.compositor.desktop_mode);
    if (old.compositor.workspace_window_chrome != new.compositor.workspace_window_chrome)
        @import("workspace_controls.zig").refreshWindowChrome(server);
    if (old.compositor.panorama_angle != new.compositor.panorama_angle or
        old.compositor.panorama_width != new.compositor.panorama_width or
        old.compositor.panorama_peripheral_height != new.compositor.panorama_peripheral_height or
        old.compositor.panorama_height != new.compositor.panorama_height or
        old.compositor.panorama_zoom != new.compositor.panorama_zoom or
        old.compositor.panorama_peripheral_zoom != new.compositor.panorama_peripheral_zoom)
    {
        server.world.panorama.sync(server);
        server.settingsChanged();
    }
    if (old.compositor.focus_zoom != new.compositor.focus_zoom) {
        server.world.refreshFocusZoom();
        server.settingsChanged();
    }
    applyWindowOpacity(server);
    if (old.compositor.drag_feedback != new.compositor.drag_feedback or
        old.compositor.drag_scale != new.compositor.drag_scale)
    {
        server.scheduleFrames();
        server.settingsChanged();
    }
    if (old.compositor.inactive_opacity != new.compositor.inactive_opacity or
        old.compositor.terminal_opacity != new.compositor.terminal_opacity)
    {
        server.settingsChanged();
    }
    if (old.compositor.inactive_dim != new.compositor.inactive_dim or
        old.compositor.inactive_dim_amount != new.compositor.inactive_dim_amount)
    {
        // The windows ease to the new dim; a hand edit while settings is open
        // must show in its toggle.
        server.scheduleFrames();
        server.settingsChanged();
    }

    if (server.idle) |idle| {
        var desired = new.idle;
        if (server.power_policy.enabled()) {
            desired = @import("config").power.idle(new.power.profile(server.power_policy.source orelse .plugged_in), new.idle);
            if (new.power.enabled) |active| desired.enabled = active;
        } else if (new.power.enabled == false) desired.enabled = false;
        if (!std.meta.eql(idle.config, desired)) idle.applyConfig(desired);
    }
    server.power_policy.reload();
    server.syncDesktop();

    if (!std.mem.eql(u8, old.notifications.daemon, new.notifications.daemon)) {
        log.warn("notification daemon selection changed; restart RediWM to apply it", .{});
    }
    if (server.notifications) |notifications| {
        notifications.dnd = new.notifications.dnd;
        notifications.default_timeout_ms = new.notifications.default_timeout_ms;
    }
    if (!std.mem.eql(u8, old.compositor.wallpaper, new.compositor.wallpaper) or pack_changed) server.reloadWallpaper();
    if (old.compositor.dark_mode != new.compositor.dark_mode) {
        @import("../session/settings_portal.zig").emitColorScheme(server);
        // A hand edit while settings is open: rebuild so the toggle agrees.
        server.settingsChanged();
    }

    if (old.compositor.projection_outline_trace != new.compositor.projection_outline_trace or
        old.compositor.text_field_focus_trace != new.compositor.text_field_focus_trace)
    {
        server.settingsChanged();
        server.scheduleFrames();
    }

    if (!old.animations.eql(new.animations)) {
        const portal = @import("../session/settings_portal.zig");
        const old_served = anim.servedEnableAnimations(old.animations);
        @import("../ipc/animations.zig").reloadSettings(server, new.animations);
        const new_served = anim.servedEnableAnimations(new.animations);
        if (!std.meta.eql(old_served, new_served)) portal.emitEnableAnimations(server, new_served);
        server.settingsChanged();
    }

    if (old.effects.window_move.enabled != new.effects.window_move.enabled or
        old.effects.minimize().enabled != new.effects.minimize().enabled or
        old.effects.resize().enabled != new.effects.resize().enabled or
        !std.meta.eql(old.effects.find(old.effects.window_move.preset), new.effects.find(new.effects.window_move.preset)) or
        !std.meta.eql(old.effects.find(old.effects.minimize().preset), new.effects.find(new.effects.minimize().preset)) or
        !std.meta.eql(old.effects.find(old.effects.resize().preset), new.effects.find(new.effects.resize().preset)) or
        @import("../effects/laser_scene.zig").wanted(old.compositor) != @import("../effects/laser_scene.zig").wanted(new.compositor))
        @import("../effects/window_move.zig").configure(server);
    // Surface materials are applied per frame (the bars' `syncMaterial`
    // reconciliation), so a settings change that nothing else repaints must
    // still get a frame, or the transition lingers until unrelated activity.
    // This includes the taskbar's glyph-layer policy, which follows the
    // taskbar-owned preset and enable key.
    if (old.compositor.taskbar_material_enabled != new.compositor.taskbar_material_enabled or
        old.compositor.taskbar_material != new.compositor.taskbar_material or
        old.compositor.taskbar_material_intensity != new.compositor.taskbar_material_intensity or
        old.compositor.popup_material_enabled != new.compositor.popup_material_enabled or
        old.compositor.popup_material != new.compositor.popup_material or
        old.compositor.popup_material_intensity != new.compositor.popup_material_intensity or
        old.compositor.popup_material_animated != new.compositor.popup_material_animated)
        server.scheduleFrames();

    const start_projection_changed = old.compositor.start_projection != new.compositor.start_projection;
    const start_presentation_changed = start_projection_changed or
        old.compositor.projection_blur != new.compositor.projection_blur or
        old.compositor.projection_surface_opacity != new.compositor.projection_surface_opacity or
        old.compositor.popup_material_enabled != new.compositor.popup_material_enabled or
        old.compositor.popup_material != new.compositor.popup_material or
        old.compositor.popup_material_animated != new.compositor.popup_material_animated or
        old.compositor.popup_material_intensity != new.compositor.popup_material_intensity;
    const theme_changed = pack_changed or !themeEql(old.theme, new.theme) or old.compositor.border_radius != new.compositor.border_radius;
    const taskbar_theme_changed = !theme_mod.taskbarOverrideEql(old.taskbar_theme, new.taskbar_theme);
    if (theme_changed or old.compositor.follow_app_colors != new.compositor.follow_app_colors or old.compositor.dark_mode != new.compositor.dark_mode) {
        @import("app_colors.zig").sync(server);
        server.settingsChanged();
    }
    if (theme_changed) {
        var zone_outputs = server.outputs.iterator(.forward);
        while (zone_outputs.next()) |out| out.zone_headers.invalidate();
        server.saveLoginTheme();
        if (server.notifications) |manager| manager.themeChanged();
        if (server.desktop) |desktop| desktop.themeChanged();
        if (server.locker) |lock| lock.themeChanged();
        server.refreshTaskbarsGeometry();
        var top_it = server.world.toplevels.iterator(.forward);
        while (top_it.next()) |toplevel| {
            toplevel.refreshTheme();
            if (toplevel.isMaximized()) {
                if (toplevel.resolveTargetOutput()) |out| toplevel.setMaximizedOn(out);
            }
        }
        // Widgets capture colors and metrics at construction time.
        server.settingsChanged();
        if (server.input.open_start_menu) |menu| {
            if (start_presentation_changed) {
                menu.presentationConfigChanged(start_projection_changed);
            } else {
                menu.buildTree();
                menu.relayout();
            }
        }
    } else if (taskbar_theme_changed) {
        // Only the bar's colors moved; its picker in Appearance follows.
        server.refreshTaskbarsGeometry();
        server.settingsChanged();
    } else if (any_taskbar_changed) {
        server.refreshTaskbars();
    }

    if (!theme_changed and start_presentation_changed) {
        if (server.input.open_start_menu) |menu| menu.presentationConfigChanged(start_projection_changed);
    }

    if (!std.meta.eql(old.compositor.taskbar_items, new.compositor.taskbar_items) or
        old.compositor.taskbar_alignment != new.compositor.taskbar_alignment)
    {
        if (!theme_changed) server.refreshTaskbarsGeometry();
        server.settingsChanged();
    }

    // A docked dock keeps windows out of its strip: refit them as it comes, goes or moves.
    const dock = @import("../Dock.zig");
    const dock_strip_moved = (dock.reserves(&old.compositor) or dock.reserves(&new.compositor)) and
        (old.compositor.dock_enabled != new.compositor.dock_enabled or
            old.compositor.dock_auto_hide != new.compositor.dock_auto_hide or
            old.compositor.dock_position != new.compositor.dock_position or
            old.compositor.dock_height != new.compositor.dock_height);
    if (old.compositor.taskbar_position != new.compositor.taskbar_position or
        old.compositor.taskbar_icons_only != new.compositor.taskbar_icons_only or dock_strip_moved) server.applyTaskbarPosition();

    // An auto-hiding taskbar floats over its strip: refit windows as it comes
    // or goes, and schedule a frame so a parked bar can reappear.
    if (old.compositor.taskbar_auto_hide != new.compositor.taskbar_auto_hide) {
        server.applyTaskbarPosition();
        server.scheduleFrames();
    }

    if (old.compositor.dock_enabled != new.compositor.dock_enabled) {
        server.scheduleFrames();
        server.settingsChanged();
    }

    if (old.compositor.dock_position != new.compositor.dock_position or
        old.compositor.dock_height != new.compositor.dock_height or
        old.compositor.dock_hover_zoom != new.compositor.dock_hover_zoom or
        old.compositor.dock_auto_hide != new.compositor.dock_auto_hide or
        !std.meta.eql(old.compositor.dock_opacity, new.compositor.dock_opacity) or
        old.compositor.dock_active_highlight != new.compositor.dock_active_highlight or
        old.compositor.dock_show_trash != new.compositor.dock_show_trash or
        !stringListsEql(old.compositor.dock_hidden_shortcuts, new.compositor.dock_hidden_shortcuts) or
        !stringListsEql(old.compositor.dock_pinned_apps, new.compositor.dock_pinned_apps))
    {
        if (server.input.window_menu.dock != null) server.input.window_menu.close();
        var output_it = server.outputs.iterator(.forward);
        while (output_it.next()) |output| output.dock.invalidate();
        // A parked dock schedules no frame of its own.
        if (old.compositor.dock_position != new.compositor.dock_position or old.compositor.dock_auto_hide != new.compositor.dock_auto_hide) server.scheduleFrames();
        if (old.compositor.dock_position != new.compositor.dock_position or old.compositor.dock_height != new.compositor.dock_height or old.compositor.dock_hover_zoom != new.compositor.dock_hover_zoom or old.compositor.dock_auto_hide != new.compositor.dock_auto_hide) {
            server.settingsChanged();
        }
    }

    logKeybindDiff(old, new);

    for (new.autostart) |cmd| {
        if (!containsCmd(old.autostart, cmd)) {
            log.info("autostart: spawning new '{s}'", .{cmd});
            actions.spawnAutostartCommand(server, cmd);
        }
    }
}

fn stringListsEql(first: []const []const u8, second: []const []const u8) bool {
    if (first.len != second.len) return false;
    for (first, second) |left, right| if (!std.mem.eql(u8, left, right)) return false;
    return true;
}

pub fn applyInputConfig(server: *Server, cfg: InputConfig) void {
    // The UI engine keeps its own copy so `ui/` need not import this file;
    // pushing it here means a hot reload retimes the caret with everything
    // else, without a second change-detection path.
    ui_input.caret_config = .{
        .blink_ms = cfg.caret_blink_ms,
        .blink_timeout_s = cfg.caret_blink_timeout,
        .motion_ms = cfg.caret_motion_ms,
    };
    ui_wheel.accel = wheelAccel(cfg);

    server.input.applyCursorTheme(cfg.cursor_theme, cfg.cursor_size);
    server.input.updateAccel(cfg.accel_profile, cfg.accel_p1, cfg.accel_p2, cfg.accel_max_speed);

    var pit = server.input.pointers.iterator(.forward);
    while (pit.next()) |pointer| _ = applyPointerDevice(pointer);

    var kit = server.input.keyboards.iterator(.forward);
    while (kit.next()) |keyboard| {
        keyboard.device.toKeyboard().setRepeatInfo(@intCast(cfg.key_repeat_rate), @intCast(cfg.key_repeat_delay));
    }
}

/// Every per-device setting: its config key, and how the device reads and takes it.
pub const pointer_settings = .{
    .{ "pointer_speed", libinput.getPointerSpeed, libinput.setPointerSpeed },
    .{ "natural_scroll", libinput.getNaturalScroll, libinput.setNaturalScroll },
    .{ "left_handed", libinput.getLeftHanded, libinput.setLeftHanded },
    .{ "tap_to_click", libinput.getTapToClick, libinput.setTapToClick },
    .{ "tap_drag", libinput.getTapDrag, libinput.setTapDrag },
    .{ "click_lock", libinput.getClickLock, libinput.setClickLock },
    .{ "tap_button_map", libinput.getTapButtonMap, libinput.setTapButtonMap },
    .{ "tap_drag_fingers", libinput.getTapDragFingers, libinput.setTapDragFingers },
    .{ "disable_while_typing", libinput.getDisableWhileTyping, libinput.setDisableWhileTyping },
};

/// False when the device refused a setting it supports.
pub fn applyPointerDevice(pointer: *Pointer) bool {
    const config = &pointer.input.server.config;
    const device = pointer.device;
    const effective = @import("config").input_device.resolve(config.input, config.input_devices, pointer.persistentId(), libinput.isTouchpad(device));
    var applied = true;
    inline for (pointer_settings) |setting| {
        // Unsupported settings inherit harmlessly; rejected supported values
        // are logged, and Settings reads the actual backend state.
        const wanted = @field(effective, setting[0]);
        // Every save reloads: leave the devices it is not about alone.
        const same = if (setting[1](device)) |now| now == wanted else false;
        if (!same and setting[2](device, wanted) == .failed) {
            applied = false;
            log.warn("could not apply pointer setting '{s}' to '{s}'", .{ setting[0], libinput.getName(device) orelse "pointer" });
        }
    }
    return applied;
}

/// Validate the connected output on the main thread. The serialized save
/// worker reads and patches the current file; the main thread remaps touch
/// only after the new configuration loads.
pub fn setTouchOutput(server: *Server, id: []const u8, output: ?[]const u8) !void {
    try requestTouchOutput(server, id, output, null);
}

pub fn requestTouchOutput(server: *Server, id: []const u8, output: ?[]const u8, reply: ?@import("save_jobs.zig").Reply) !void {
    try validateTouchOutput(server, id, output);
    try @import("save_jobs.zig").queue(server, saveTouchOutput, .{ id, output }, .{ .reload = true, .reply = reply });
}

pub fn setTouchOutputForSettings(
    server: *Server,
    id: []const u8,
    output: ?[]const u8,
    token: u64,
    comptime done: fn (*Server, u64, anyerror!void) void,
) !void {
    try validateTouchOutput(server, id, output);
    try @import("save_jobs.zig").queueWith(server, saveTouchOutput, .{ id, output }, .{ .reload = true }, token, done);
}

fn validateTouchOutput(server: *Server, id: []const u8, output: ?[]const u8) !void {
    const input_device = &@import("config").input_device;
    if (!input_device.validId(id)) return error.InvalidValue;
    if (output) |name| {
        if (!input_device.validOutput(name)) return error.InvalidValue;
        const target = Server.findOutputByName(server, name) orelse return error.UnknownOutput;
        if (!target.isLogicallyEnabled()) return error.UnknownOutput;
    }
}

fn saveTouchOutput(a: std.mem.Allocator, io: std.Io, path: []const u8, id: []const u8, output: ?[]const u8) !void {
    const save = @import("config").setting_save;
    const result = if (output) |name| save.saveTouchOutput(a, io, path, id, name) else save.unsetTouchOutput(a, io, path, id);
    return result catch |err| switch (err) {
        error.InvalidConfig => error.AmbiguousTouchIdentity,
        else => err,
    };
}

pub fn applyWindowOpacity(server: *Server) void {
    const now_ms = @import("ui").anim.nowMs();
    var iterator = server.world.toplevels.iterator(.forward);
    while (iterator.next()) |toplevel| toplevel.applyOpacity(now_ms);
}

pub fn applyZoomTable(server: *Server) void {
    camera_mod.configureZoom(server.config.compositor);
}

fn containsCmd(list: []const []const u8, cmd: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, cmd)) return true;
    return false;
}

fn logKeybindDiff(old: Config, new: Config) void {
    var buf: [64]u8 = undefined;
    for (new.keybinds) |bind| {
        const key = keybinds.pack(bind.modifiers, bind.sym);
        const prev = old.lookup.get(key);
        if (prev == null) {
            log.debug("keybind added: {s}", .{keybinds.describeAction(bind.action, &buf)});
        }
    }
    for (old.keybinds) |bind| {
        const key = keybinds.pack(bind.modifiers, bind.sym);
        if (new.lookup.get(key) == null) {
            log.debug("keybind removed: {s}", .{keybinds.describeAction(bind.action, &buf)});
        }
    }
}

/// Called by both Settings and config reload. The frame border changes width,
/// so decorated windows repaint and maximized, tiled and automatic windows
/// refit, as after a theme change.
pub fn applyWindowControls(server: *Server) void {
    const chrome = @import("../chrome.zig");
    const border = server.config.compositor.window_controls == .border;
    if (chrome.border_controls == border) return;
    chrome.border_controls = border;
    @import("app_colors.zig").syncGtkWindowControls(server);
    // A hovered titlebar button may be gone.
    server.input.setHover(null, null);
    var toplevels = server.world.toplevels.iterator(.forward);
    while (toplevels.next()) |toplevel| {
        // Border also decides whether other applications get a frame.
        toplevel.refreshDecorations();
        toplevel.refreshTheme();
        if (toplevel.isMaximized()) {
            if (toplevel.resolveTargetOutput()) |out| toplevel.setMaximizedOn(out);
        }
    }
    server.world.workspaces.tiler.schedule(server);
}

/// Called by both Settings and config reload. Open compositor dialogs drop any
/// held button press and lay their footers out again; app clients follow the
/// saved file through `app_kit.settings`.
pub fn applyDialogButtonOrder(server: *Server) void {
    if (server.greeter_mode) return;
    const footer = @import("ui").widgets.dialog_footer;
    if (footer.preferred == server.config.compositor.dialog_button_order) return;
    footer.preferred = server.config.compositor.dialog_button_order;
    if (server.polkit_dialog) |dialog| dialog.footerOrderChanged();
    if (server.desktop) |desktop| {
        desktop.app.invalidate();
        desktop.schedule();
    }
    var outputs = server.outputs.iterator(.forward);
    while (outputs.next()) |output| if (output.wifi_popup) |popup| popup.refresh();
    server.settingsChanged();
    @import("app_colors.zig").syncDialogOrder(server);
}

/// Update the shared button painter once, not on every frame.
pub fn applyButtonUnderglow(server: *Server) void {
    if (server.greeter_mode) return;
    const prefs = server.config.compositor.buttonUnderglow();
    if (std.meta.eql(theme_mod.button_underglow, prefs)) return;
    theme_mod.button_underglow = prefs;
    if (server.desktop) |desktop| desktop.themeChanged();
    server.refreshTaskbars();
    if (server.input.open_start_menu) |menu| {
        menu.buildTree();
        menu.relayout();
    }
    server.settingsChanged();
    server.scheduleFrames();
}

/// Called by both Settings and config reload; no new clock timers.
pub fn applyRegion(server: *Server) void {
    if (server.greeter_mode) return;
    const configured_language = server.config.region.language;
    const language_changed = @import("i18n").setLanguage(@import("i18n").chosen(configured_language, server.environ), &@import("ui").text.canDraw);
    const locale_tag = @import("i18n").resolve(configured_language, server.environ);
    if (language_changed) @import("ui").text.languageChanged();
    server.start_menu_catalog.setLocale(locale_tag) catch |err| log.warn("could not update application language: {}", .{err});
    if (server.polkit) |agent| agent.setLocale(locale_tag) catch |err| log.warn("could not update authentication language: {}", .{err});
    @import("region.zig").applyTimezone(@import("../main.zig").gpa, server.config.region.timezone, server.environ.getPosix("TZ")) catch |err| {
        log.warn("could not apply personal timezone: {}", .{err});
    };
    if (server.desktop) |desktop| {
        updateDesktopEnv(server, desktop) catch |err| log.warn("could not update desktop launch environment: {}", .{err});
    }
    var outputs = server.outputs.iterator(.forward);
    while (outputs.next()) |output| {
        if (output.taskbar) |bar| bar.refreshClockSettings();
        if (output.calendar) |calendar| calendar.refresh();
        if (language_changed) {
            output.zone_headers.invalidate();
            if (output.start_menu) |menu| menu.refreshCatalog();
            if (output.power_menu) |menu| menu.refreshCapabilities();
            if (output.volume_popup) |popup| popup.themeChanged();
            if (output.battery_popup) |popup| popup.refresh();
            if (output.wifi_popup) |popup| popup.refresh();
            if (output.transfers_popup) |popup| popup.refresh();
            output.dock.invalidate();
        }
    }
    if (language_changed) {
        server.refreshTaskbars();
    }
    if (server.locker) |lock| lock.themeChanged();
    server.settingsChanged();
}

fn updateDesktopEnv(server: *Server, desktop: *@import("../desktop/embedded.zig").Desktop) !void {
    var env = try server.environ.createMap(std.heap.c_allocator);
    errdefer env.deinit();
    try server.applyChildEnv(&env);
    desktop.worker.updateChildEnv(env);
}
