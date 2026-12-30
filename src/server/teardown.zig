//! Server destruction in dependency order.

const std = @import("std");
const glass = @import("../glass.zig");
const scene_output_mod = @import("../scene_output.zig");
const explicit_sync = @import("../explicit_sync.zig");
const log = std.log.scoped(.compositor);
const Server = @import("../Server.zig");

pub fn deinit(server: *Server) void {
    server.prompt_capture.lose(.end);
    if (server.layout_jobs) |worker| {
        server.layout_jobs = null;
        worker.finish();
    }
    if (server.config_disk) |disk| {
        server.config_disk = null;
        disk.destroy();
    }
    defer server.window_sizes.deinit();
    defer server.desktop_state_writes.finish(server.io);
    if (server.usesVulkan()) server.renderer_lost.link.remove();
    @import("../effects/window_move.zig").cancel(server);
    @import("../effects/window_minimize.zig").cancelAll(server);
    @import("../effects/desktop_cube.zig").cancelAll(server);
    if (server.theme_job) |job| job.deinit();
    server.theme_job = null;
    server.undo.clear();
    server.undo.applying = true;
    // terminate saved the layout before leaving the event loop. Only paths
    // such as restart_shell, which stop the display directly, need to save it
    // here. In both cases save before tearing down Xwayland or native clients.
    const already_terminating = server.shutting_down;
    server.shutting_down = true;
    @import("../taskbar/preview.zig").shutdown(server);
    if (server.media_lifecycle) |lifecycle| {
        server.media_lifecycle = null;
        lifecycle.destroy();
    }
    server.world.overview.cancel(&server.world);
    @import("../world/panorama.zig").close(server);
    server.startup_tasks.deinit();
    server.reveal.deinit();
    @import("../session/logout.zig").deinit();
    server.session_startup.deinit();
    server.app_colors.deinit();
    @import("../config_runtime/app_colors.zig").restoreGtkWindowControls(server);
    server.app_float_jobs.finish(server);
    if (!already_terminating) {
        if (server.layout_autosave) |autosave| autosave.saveNow();
    }
    server.screenshot_selector.cancel();
    server.recording.deinit();
    server.clipboard_history.deinit();
    @import("../clipboard.zig").cancelTransfers();
    if (server.settings_changed_idle) |idle| idle.remove();
    server.settings_changed_idle = null;
    if (server.systemd_client) |client| client.destroy();
    server.systemd_client = null;
    server.world.destroyClosing();
    server.night_light.deinit();
    server.power_policy.deinit();
    if (server.keyboard_backlight_watch) |watch| {
        watch.destroy();
        server.keyboard_backlight_watch = null;
    }
    server.brightness.deinit(server);
    server.keyboard_brightness.deinit(server);
    if (server.locker) |lock| {
        lock.destroy();
        server.locker = null;
    }
    server.startup_warmup.deinit();
    if (server.desktop) |desktop| desktop.destroy();
    server.desktop = null;
    if (server.catalog_wake_source) |source| {
        source.remove();
        server.catalog_wake_source = null;
    }
    server.stopWallpaperLoad();
    server.forgetWallpaperSource();
    @import("../session/login_hdr.zig").deinit(server);
    if (server.login_appearance_dir) |dir| @import("../main.zig").gpa.free(dir);
    server.login_appearance_dir = null;
    if (server.wallpaper_thumb) |thumb| thumb.deinit(@import("../main.zig").gpa);
    server.wallpaper_thumb = null;
    if (server.wallpaper_displayed_path) |path| @import("../main.zig").gpa.free(path);
    server.wallpaper_displayed_path = null;
    if (server.config_watcher) |*w| {
        w.deinit(@import("../main.zig").gpa);
        server.config_watcher = null;
    }
    if (server.xwayland) |xwayland| {
        server.xwayland = null;
        xwayland.destroy();
    }
    server.switcher.cancel();
    if (server.services) |services| {
        services.stopOwnedHelpers(1000);
    }
    server.wl_server.destroyClients();
    if (server.commit_timing) |timing| {
        server.commit_timing = null;
        timing.destroy();
    }
    if (!server.greeter_mode) server.set_gamma.link.remove();
    while (server.pending_launches.pop()) |pending| pending.destroy();
    server.pending_launches.deinit(@import("../main.zig").gpa);
    @import("../extra_protocols.zig").rediwm_protocols_destroy(server.extra_protocols);
    server.extra_protocols = null;
    if (server.fifo) |fifo| {
        server.fifo = null;
        fifo.destroy();
    }
    server.activation.deinit();
    server.launch_feedback.deinit();
    if (server.text_input) |relay| {
        relay.destroy();
        server.text_input = null;
    }
    if (server.input_sources) |sources| {
        server.input_sources = null;
        sources.deinit();
    }

    server.new_output.link.remove();
    server.new_layer.link.remove();
    server.shell.deinit();
    if (server.virtual_input) |virtual_input| {
        virtual_input.destroy();
        server.virtual_input = null;
    }
    if (server.screenshot_mgr) |screenshot_mgr| {
        screenshot_mgr.deinit();
        server.screenshot_mgr = null;
    }
    if (server.tray) |tray| tray.service.closing = true;
    if (server.polkit_dialog) |dialog| dialog.cancel();
    if (server.polkit) |agent| {
        agent.destroy();
        server.polkit = null;
    }
    if (server.notifications) |notifications| {
        notifications.deinit();
        server.notifications = null;
    }
    if (server.tray) |tray| {
        tray.deinit();
        server.tray = null;
    }
    destroyServices(server);
}

fn destroyServices(server: *Server) void {
    if (server.power) |power| {
        power.deinit();
        server.power = null;
    }
    if (server.bluetooth) |bluetooth| {
        bluetooth.destroy();
        server.bluetooth = null;
    }
    if (server.network) |network| {
        network.destroy();
        server.network = null;
    }
    if (server.transfers) |client| {
        client.destroy();
        server.transfers = null;
    }
    if (server.power_profiles) |power_profiles| {
        power_profiles.deinit();
        server.power_profiles = null;
    }
    if (server.app_scopes) |scopes| {
        scopes.destroy();
        server.app_scopes = null;
    }
    if (server.services) |services| {
        services.deinit();
        server.services = null;
    }
    if (server.session != null) {
        server.session_active.link.remove();
    }
    if (server.layout_autosave) |autosave| {
        autosave.deinit();
        server.layout_autosave = null;
    }
    if (server.capture_mgr) |capture_mgr| {
        capture_mgr.deinit();
        server.capture_mgr = null;
    }
    if (server.output_management) |output_management| {
        output_management.destroy();
        server.output_management = null;
    }
    if (server.output_power) |output_power| {
        output_power.destroy();
        server.output_power = null;
    }
    if (server.session_lock) |session_lock| {
        session_lock.destroy();
        server.session_lock = null;
    }
    if (server.audio_wake_source) |source| {
        source.remove();
        server.audio_wake_source = null;
    }
    if (server.audio) |mgr| {
        mgr.deinit();
        server.audio = null;
    }
    if (server.battery_uevent_source) |source| {
        source.remove();
        server.battery_uevent_source = null;
    }
    if (server.battery_uevent_fd) |fd| {
        _ = std.posix.system.close(fd);
        server.battery_uevent_fd = null;
    }
    if (server.icon_wake_source) |source| {
        source.remove();
        server.icon_wake_source = null;
    }
    if (server.icon_service) |svc| {
        svc.deinit();
        server.icon_service = null;
    }
    if (server.idle) |idle| {
        idle.destroy();
        server.idle = null;
    }
    destroyRenderer(server);
}

fn destroyRenderer(server: *Server) void {
    // The display loop has stopped and lose(.end) detached the lease.
    // No safe in-process restart or allocator teardown with an unresolved
    // producer. Leave the intact device graph to kernel process teardown.
    server.output_renderer.shutdownPrompt();
    // Device/output destroy callbacks can still end gestures and hit-test.
    // Keep the seat and cursor alive until those callbacks have finished.
    // Detach this backend listener now; Input.deinit can then remove the
    // self-linked listener without touching the freed backend.
    server.input.new_input.link.remove();
    server.input.new_input.link.init();
    server.backend.destroy();
    server.input.deinit();
    server.world.deinit();
    @import("../effects/laser_scene.zig").deinit(server);
    server.nodes.destroy();
    server.start_menu_catalog.deinit();
    glass.Engine.destroy(server.glass_engine);
    scene_output_mod.Renderer.destroy(server.output_renderer);
    explicit_sync.ReadFence.destroy(server.read_fence);
    server.scene_outputs.destroy();
    server.output_layout.destroy();
    server.allocator.destroy();
    if (server.gpu_timer) |timer| timer.destroy();
    server.renderer.destroy();
    if (server.wallpaper) |image| image.release();
    server.config.deinit();
    server.wl_server.destroy();
    // The display is gone. Accepted Properties work may still be finishing.
    // Final shutdown deliberately drains it before the std.Io provider dies.
    if (server.desktop_properties_reaper) |reaper| {
        reaper.deinit();
        std.heap.c_allocator.destroy(reaper);
        server.desktop_properties_reaper = null;
    }
    log.info("compositor session teardown complete", .{});
}
