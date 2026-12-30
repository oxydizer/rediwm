//! Server construction and ownership rollback.

const std = @import("std");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const battery_mod = @import("../taskbar/battery.zig");
const ImageBuffer = @import("../ImageBuffer.zig");
const Output = @import("../Output.zig");
const sn = @import("../node.zig");
const icon_theme = @import("../icon_theme.zig");
const icon_service_mod = @import("../icon_service.zig");
const glass = @import("../glass.zig");
const scene_output_mod = @import("../scene_output.zig");
const scene_outputs_mod = @import("../scene_outputs.zig");
const explicit_sync = @import("../explicit_sync.zig");
const screenshot = @import("../screenshot/capture.zig");
const capture = @import("../capture/manager.zig");
const config_loader = @import("config").loader;
const watcher_mod = @import("../config_runtime/watcher.zig");
const ui_theme = @import("ui").theme;
const idle_mod = @import("../session/idle.zig");
const power_mod = @import("../session/power.zig");
const services_mod = @import("../session/services.zig");
const VirtualInput = @import("../input/virtual.zig").VirtualInput;
const applications = @import("../start_menu/applications.zig");
const Xwayland = @import("../Xwayland.zig");
const startup = @import("../startup.zig");
const server_wakeups = @import("wakeups.zig");
const server_wallpaper = @import("wallpaper.zig");
const log = std.log.scoped(.compositor);
const handleBatteryUevent = server_wakeups.handleBatteryUevent;
const themeColorArgb = server_wallpaper.themeColorArgb;
const handleCatalogWake = server_wallpaper.handleCatalogWake;
const handleIconWake = server_wallpaper.handleIconWake;
const Server = @import("../Server.zig");
const wl_display_set_default_max_buffer_size = Server.wl_display_set_default_max_buffer_size;
const CompositorError = Server.CompositorError;
const loadGreeterConfig = Server.loadGreeterConfig;
const enablePolygons = Server.enablePolygons;

pub fn init(server: *Server, scale: ?f32, icon_theme_cfg: icon_theme.Config, io: std.Io, environ: std.process.Environ, theme_path: ?[]const u8, argv: []const [*:0]const u8, greeter: bool, retry_gles: bool) CompositorError!void {
    const wl_server = wl.Server.create() catch return error.ServerCreateFailed;
    errdefer wl_server.destroy();
    // Let temporarily busy clients catch up with input/event bursts instead
    // of disconnecting when the default 4 KiB outgoing buffer fills. This is
    // a growth limit, not an allocation per client; keep it bounded at 1 MiB.
    wl_display_set_default_max_buffer_size(wl_server, 1024 * 1024);

    var config_load_error: ?[]const u8 = null;
    var loaded = (if (greeter) loadGreeterConfig(io, environ) else config_loader.loadDefault(@import("../main.zig").gpa, io, environ)) catch |err| blk: {
        config_load_error = @errorName(err);
        log.warn("config load failed: {}, using defaults", .{err});
        break :blk config_loader.default(@import("../main.zig").gpa) catch return error.ServerCreateFailed;
    };
    errdefer loaded.deinit();

    var session: ?*wlr.Session = null;
    // A session rediwm-dm starts beside the greeter asks for its VT from
    // inside the wait for an active seat below.
    @import("../session/dm_handoff.zig").requestVt(wl_server.getEventLoop(), environ);
    const backend = wlr.Backend.autocreate(wl_server.getEventLoop(), &session) catch return error.BackendCreateFailed;
    errdefer backend.destroy();

    const selection = @import("renderer.zig").select(loaded.compositor.renderer, greeter or retry_gles, backend, wl_server.getEventLoop(), io, environ, session != null) catch |err| {
        log.err("init: could not create renderer and output pass: {}", .{err});
        return error.RendererInitFailed;
    };
    errdefer selection.deinit();
    const renderer = selection.renderer;
    startup.markRendererReady(@import("renderer.zig").name(renderer), scale orelse 1);

    const output_layout = wlr.OutputLayout.create(wl_server) catch return error.OutputLayoutCreateFailed;
    errdefer output_layout.destroy();

    const scene_outputs = scene_outputs_mod.SceneOutputs.create(output_layout) catch return error.SceneCreateFailed;
    errdefer scene_outputs.destroy();
    // The projection resolves the scene into the graph the output pass draws.
    const nodes = sn.Scene.create() catch return error.SceneCreateFailed;
    errdefer nodes.destroy();
    nodes.outputs = scene_outputs;
    nodes.frame_callbacks = Output.frameCallbacksWanted;
    const background_tree = nodes.tree.createSceneTree() catch return error.SceneCreateFailed;
    const desktop_tree = nodes.tree.createSceneTree() catch return error.SceneCreateFailed;
    const world_tree = nodes.tree.createSceneTree() catch return error.SceneCreateFailed;
    const world_desktop_tree = world_tree.createSceneTree() catch return error.SceneCreateFailed;
    const projection = @import("../projection.zig");
    if (!projection.setTreePane(&world_desktop_tree.node, .desktop)) return error.SceneCreateFailed;
    const taskbar_tree = nodes.tree.createSceneTree() catch return error.SceneCreateFailed;
    const overlay_tree = nodes.tree.createSceneTree() catch return error.SceneCreateFailed;
    const ime_tree = nodes.tree.createSceneTree() catch return error.SceneCreateFailed;
    const lock_tree = nodes.tree.createSceneTree() catch return error.SceneCreateFailed;

    const configured_language = if (greeter) "" else loaded.region.language;
    _ = @import("i18n").setLanguage(@import("i18n").chosen(configured_language, environ), &@import("ui").text.canDraw);
    const locale_tag = @import("i18n").resolve(configured_language, environ);
    const catalog = applications.Catalog.init(@import("../main.zig").gpa, io, environ, !greeter, locale_tag) catch return error.ServerCreateFailed;
    errdefer catalog.deinit();
    if (greeter) {
        // The greeter shows no windows or desktop and speaks for no one on
        // the session bus; X11 and the authentication agent have no role.
        loaded.compositor.xwayland = false;
        loaded.desktop.enabled = false;
        loaded.polkit.enable = false;
    }
    if (!greeter) @import("ui").shell_icons.configure(io, if (loaded.theme_pack) |theme_pack| theme_pack.root else "");
    // The greeter keeps the default order: it never reads a user's preferences.
    if (!greeter) @import("ui").widgets.dialog_footer.preferred = loaded.compositor.dialog_button_order;
    @import("../chrome.zig").border_controls = loaded.compositor.window_controls == .border;
    ui_theme.global = loaded.theme;
    ui_theme.button_underglow = if (greeter) .{} else loaded.compositor.buttonUnderglow();
    ui_theme.taskbar_override = if (loaded.taskbar_theme) |chosen| ui_theme.taskbarTokens(chosen) else null;
    @import("ui").text.setFontPreferences(ui_theme.global.font, ui_theme.global.mono_font, ui_theme.global.font_rendering);
    // Caret timings are process-wide UI-engine state, like the theme, and the
    // panels paint before any input device exists to carry them in.
    @import("ui").input.caret_config = .{
        .blink_ms = loaded.input.caret_blink_ms,
        .blink_timeout_s = loaded.input.caret_blink_timeout,
        .motion_ms = loaded.input.caret_motion_ms,
    };
    @import("ui").wheel.accel = config_loader.wheelAccel(loaded.input);
    @import("ui").anim.applySettings(loaded.animations);
    @import("../camera.zig").configureZoom(loaded.compositor);
    startup.markConfigReady(@intCast(loaded.autostart.len));

    server.* = .{
        .wl_server = wl_server,
        .backend = backend,
        .renderer = renderer,
        .allocator = selection.allocator,
        .output_renderer = selection.output,
        .renderer_fallback = selection.fallback or retry_gles,
        .renderer_policy = selection.policy,
        .vulkan_available = selection.vulkanAvailable(retry_gles),
        .scene_outputs = scene_outputs,
        .nodes = nodes,
        .background_tree = background_tree,
        .desktop_tree = desktop_tree,
        .world_desktop_tree = world_desktop_tree,
        .taskbar_tree = taskbar_tree,
        .overlay_tree = overlay_tree,
        .ime_tree = ime_tree,
        .lock_tree = lock_tree,
        .output_layout = output_layout,
        .shell = undefined,
        .world = undefined,
        .input = undefined,
        .scale_override = scale,
        .icon_theme_cfg = icon_theme_cfg,
        .io = io,
        .environ = environ,
        .argv = argv,
        .theme_path = theme_path,
        .config = loaded,
        .persisted_desktop_mode = loaded.compositor.desktop_mode,
        .config_reload_error = config_load_error,
        .start_menu_catalog = catalog,
        .session = session,
        .greeter_mode = greeter,
    };

    if (server.usesVulkan()) renderer.events.lost.add(&server.renderer_lost);
    errdefer if (server.usesVulkan()) server.renderer_lost.link.remove();
    try initSession(server, world_tree);
    @import("../session/login_hdr.zig").start(server);
    server.saveLoginTheme();
    if (!greeter) {
        server.window_sizes.preload(io, environ) catch |err|
            log.warn("load window sizes: {s}", .{@errorName(err)});
        server.launcher_history.load(server);
        const app_float = @import("../app_float.zig");
        app_float.preload(app_float.contextOf(server));
    }
    @import("../config_runtime/app_colors.zig").sync(server);
    // Qt and GTK 3 apps follow the dialog button order too.
    @import("../config_runtime/app_colors.zig").syncDialogOrder(server);
    @import("../config_runtime/app_colors.zig").syncGtkWindowControls(server);
}

fn initSession(server: *Server, world_tree: *sn.Tree) CompositorError!void {
    const greeter = server.greeter_mode;
    const session = server.session;
    const environ = server.environ;
    const io = server.io;
    const loaded = server.config;
    const renderer = server.renderer;
    const backend = server.backend;
    const wl_server = server.wl_server;
    if (!greeter and session != null) server.login_appearance_dir = @import("../session/login_appearance.zig").writableDirectory(@import("../main.zig").gpa);
    errdefer if (server.login_appearance_dir) |dir| @import("../main.zig").gpa.free(dir);

    if (!greeter) {
        const app_theme = @import("config").app_theme;
        const a = @import("../main.zig").gpa;
        if (app_theme.configHome(a, environ)) |home| {
            defer a.free(home);
            server.qt_app_colors = app_theme.qtEnabled(a, io, home) catch |err| blk: {
                log.warn("could not load app colors preference: {}", .{err});
                break :blk false;
            };
        } else |_| {}
        server.app_colors.qt_styles = @import("../config_runtime/app_theme.zig").findQtStyles(io);
    }

    if (!greeter) @import("../config_runtime/region.zig").applyTimezone(@import("../main.zig").gpa, loaded.region.timezone, environ.getPosix("TZ")) catch |err| {
        log.warn("could not apply personal timezone: {}", .{err});
    };

    // The syncobj global itself is created with the other globals below.
    // REDIWM_NO_EXPLICIT_SYNC=1 withholds it, to tell driver sync bugs apart.
    if (environ.getPosix("REDIWM_NO_EXPLICIT_SYNC") == null and explicit_sync.supported(renderer, backend)) {
        server.read_fence = explicit_sync.ReadFence.create(renderer, wl_server.getEventLoop());
    }
    errdefer explicit_sync.ReadFence.destroy(server.read_fence);

    // REDIWM_NO_GLASS=1 skips the backdrop blur for A/B frame-cost
    // measurements; every glass call already accepts a null engine. The greeter
    // has no glass and no clients, and each program it skips is a compile the
    // login screen would wait for (no shader cache there: main.zig).
    const want_glass = !greeter and environ.getPosix("REDIWM_NO_GLASS") == null;
    @import("../effects/window_move.zig").configure(server);
    if (!greeter and !server.output_renderer.enableExternal()) return error.RendererInitFailed;
    log.info("scene renderer: owned {s} output pass", .{if (server.usesVulkan()) "vulkan" else "gles2"});
    // The window shapes: rounded clip, ring and shadow. Built here, before any
    // window exists. Without them windows are square, with no ring or shadow.
    if (server.output_renderer.enableShapes()) {
        @import("../chrome.zig").shapes = true;
        @import("../chrome.zig").polygon_context = server;
        @import("../chrome.zig").polygon_enabler = &enablePolygons;
        // Glass (stage 5c of docs/plans/scene-graph.md); without the blur program
        // each glass surface shows its own tint.
        if (want_glass) {
            if (server.output_renderer.enableBackdrops()) {
                server.glass_engine = glass.Engine.create();
            } else {
                log.err("glass: blur program unavailable, glass surfaces show their tint", .{});
            }
        }
    } else {
        log.err("window frames: shaped programs unavailable, windows are drawn square", .{});
    }
    errdefer glass.Engine.destroy(server.glass_engine);
    server.outputs.init();
    server.layer_surfaces.init();
    try server.world.init(server, world_tree);
    errdefer server.world.deinit();
    try server.shell.init(server);
    errdefer server.shell.deinit();
    try server.input.init(server);
    errdefer server.input.deinit();
    if (!greeter) server.clipboard_history.start(server);
    errdefer server.clipboard_history.deinit();
    if (!greeter) server.extra_protocols = @import("../extra_protocols.zig").create(server) orelse return error.ExtraProtocolsCreateFailed;
    errdefer @import("../extra_protocols.zig").rediwm_protocols_destroy(server.extra_protocols);
    if (!greeter) server.fifo = @import("../fifo.zig").Manager.create(server) catch return error.FifoManagerCreateFailed;
    errdefer if (server.fifo) |fifo| {
        server.fifo = null;
        fifo.destroy();
    };
    if (!greeter) server.commit_timing = @import("../commit_timing.zig").create(server) catch return error.CommitTimingCreateFailed;
    errdefer if (server.commit_timing) |timing| {
        server.commit_timing = null;
        timing.destroy();
    };
    server.activation.init(server) catch return error.ActivationManagerCreateFailed;
    errdefer server.activation.deinit();
    server.launch_feedback.init(server);
    errdefer server.launch_feedback.deinit();
    server.text_input = @import("../input/text_input.zig").create(server) catch return error.TextInputManagerCreateFailed;
    errdefer if (server.text_input) |relay| relay.destroy();
    server.input_sources = @import("../input_sources.zig").Manager.create(server) catch null;
    errdefer if (server.input_sources) |sources| {
        server.input_sources = null;
        sources.deinit();
    };

    server.idle = idle_mod.IdleManager.create(server, server.config.idle) catch |err| blk: {
        log.warn("init: could not create idle manager: {}", .{err});
        break :blk null;
    };
    errdefer if (server.idle) |idle| idle.destroy();

    try server.night_light.init(server, server.config.night_light);
    errdefer server.night_light.deinit();

    try initServices(server);
}

fn initServices(server: *Server) CompositorError!void {
    const greeter = server.greeter_mode;
    const environ = server.environ;
    const io = server.io;
    const catalog = server.start_menu_catalog;
    if (server.config.path.len > 0 and !greeter) {
        server.config_watcher = watcher_mod.init(server.config.path, server) catch |err| blk: {
            log.warn("config watcher: {}", .{err});
            break :blk null;
        };
    }

    server.virtual_input = VirtualInput.create(server, @import("../main.zig").gpa) catch |err| blk: {
        log.err("init: could not create virtual input: {}", .{err});
        break :blk null;
    };

    server.screenshot_mgr = screenshot.Manager.create(server, @import("../main.zig").gpa) catch |err| blk: {
        log.err("init: could not create screenshot manager: {}", .{err});
        break :blk null;
    };

    server.power = power_mod.Manager.create(server, @import("../main.zig").gpa) catch |err| blk: {
        log.warn("init: could not create power manager: {}", .{err});
        break :blk null;
    };

    if (!greeter and @import("../session/app_scope.zig").enabled(environ))
        server.app_scopes = @import("../session/app_scope.zig").Scopes.create(@import("../main.zig").gpa, server.wl_server.getEventLoop(), environ) catch null;

    if (!greeter) server.services = services_mod.Manager.create(server, @import("../main.zig").gpa) catch |err| blk: {
        log.warn("init: could not create services manager: {}", .{err});
        break :blk null;
    };

    if (!greeter) server.layout_autosave = @import("../session/layout_autosave.zig").Autosave.create(server) catch |err| blk: {
        log.warn("init: could not create workspace autosave: {}", .{err});
        break :blk null;
    };
    if (!greeter) removeWindowTabApps(server);

    server.power_policy.init(server);
    errdefer server.power_policy.deinit();
    errdefer server.brightness.deinit(server);
    errdefer server.keyboard_brightness.deinit(server);
    if (battery_mod.openUeventSocket()) |fd| {
        server.battery_uevent_fd = fd;
        server.battery_uevent_source = server.wl_server.getEventLoop().addFd(*Server, fd, .{ .readable = true }, handleBatteryUevent, server) catch |err| blk: {
            log.warn("init: could not register power_supply uevent fd: {}", .{err});
            break :blk null;
        };
    } else {
        log.warn("init: no kernel uevent socket; taskbar battery updates once a minute", .{});
    }

    server.icon_service = icon_service_mod.IconService.create(@import("../main.zig").gpa, server.icon_theme_cfg, io) catch |err| blk: {
        log.warn("init: could not start icon service, icons disabled: {}", .{err});
        break :blk null;
    };
    @import("../config_runtime/theme_pack.zig").configureIcons(server);
    if (server.icon_service) |svc| {
        server.icon_wake_source = server.wl_server.getEventLoop().addFd(*Server, svc.wakeFd(), .{ .readable = true }, handleIconWake, server) catch |err| blk: {
            log.warn("init: could not register icon wake fd: {}", .{err});
            break :blk null;
        };
    }

    server.wallpaper = if (ImageBuffer.createSolid(1, 1, themeColorArgb(ui_theme.global.bg))) |image|
        server_wallpaper.Wallpaper.fromImage(server, image)
    else |err| blk: {
        log.warn("init: failed to create solid wallpaper: {}", .{err});
        break :blk null;
    };
    errdefer if (server.wallpaper) |image| image.release();

    const loop = server.wl_server.getEventLoop();
    server.catalog_wake_source = loop.addFd(*Server, catalog.wakeFd(), .{ .readable = true }, handleCatalogWake, server) catch |err| blk: {
        log.warn("init: could not register catalog wake fd: {}", .{err});
        break :blk null;
    };
    errdefer if (server.catalog_wake_source) |source| source.remove();
    if (!greeter) catalog.attachWatch(loop);

    server.loadWallpaper(startup.envDelayNs(environ, "REDIWM_WALLPAPER_DECODE_DELAY_MS"));
    errdefer {
        server.stopWallpaperLoad();
        server.forgetWallpaperSource();
    }

    try initProtocols(server);
}

fn initProtocols(server: *Server) CompositorError!void {
    const wl_server = server.wl_server;
    const greeter = server.greeter_mode;
    _ = wlr.createFixes(wl_server, 1) orelse return error.FixesCreateFailed;
    server.renderer.initShm(wl_server) catch return error.ShmInitFailed;
    // wlroots' combined display initializer would also register a v4 DMA-BUF global.
    if (server.renderer.getTextureFormats(@backingInt(wlr.BufferCap.dmabuf)) != null and server.renderer.getDrmFd() >= 0) {
        _ = wlr.LinuxDmabufV1.createWithRenderer(wl_server, 5, server.renderer) catch return error.LinuxDmabufCreateFailed;
    }

    const compositor = wlr.Compositor.create(server.wl_server, 6, server.renderer) catch return error.CompositorCreateFailed;
    server.compositor = compositor;
    server.output_renderer.watchSurfaces(server.world.projection, compositor);
    _ = wlr.Subcompositor.create(server.wl_server) catch return error.SubcompositorCreateFailed;
    _ = wlr.DataDeviceManager.create(server.wl_server) catch return error.DataDeviceManagerCreateFailed;
    _ = wlr.DataControlManagerV1.create(server.wl_server) catch return error.DataControlManagerCreateFailed;
    _ = wlr.ExtDataControlManagerV1.create(server.wl_server, 1) catch return error.DataControlManagerCreateFailed;
    _ = wlr.PrimarySelectionDeviceManagerV1.create(server.wl_server) catch return error.PrimarySelectionManagerCreateFailed;
    _ = wlr.Viewporter.create(server.wl_server) catch return error.ViewporterCreateFailed;
    _ = wlr.FractionalScaleManagerV1.create(server.wl_server, 1) catch return error.FractionalScaleManagerCreateFailed;
    _ = wlr.SinglePixelBufferManagerV1.create(server.wl_server) catch return error.SinglePixelBufferManagerCreateFailed;
    // Explicit sync: the proprietary NVIDIA driver has no implicit sync, so
    // without it Xwayland and Vulkan clients flicker or show torn frames.
    // wlr_scene waits on acquire points and signals release points; the
    // compositor's own reads of client buffers go through server.read_fence.
    if (server.read_fence != null) {
        if (wlr.LinuxDrmSyncobjManagerV1.create(server.wl_server, 1, server.renderer.getDrmFd())) |_| {
            log.info("init: explicit sync (linux-drm-syncobj-v1) enabled", .{});
        } else {
            log.warn("init: could not create linux-drm-syncobj manager, explicit sync disabled", .{});
        }
    } else {
        log.info("init: explicit sync unavailable (renderer/backend lack timelines or disabled)", .{});
    }
    server.xdg_output_manager = wlr.XdgOutputManagerV1.create(server.wl_server, server.output_layout) catch return error.XdgOutputManagerCreateFailed;
    _ = wlr.Presentation.create(server.wl_server, server.backend, 2) catch return error.PresentationCreateFailed;
    server.capture_mgr = capture.Manager.create(server) catch |err| blk: {
        log.warn("init: could not create screen-capture manager, sharing disabled: {}", .{err});
        break :blk null;
    };
    if (!greeter) {
        if (!glass.createBackgroundEffect(wl_server, server.glass_engine)) return error.ExtraProtocolsCreateFailed;
        server.foreign_toplevels = wlr.ForeignToplevelManagerV1.create(server.wl_server) catch |err| blk: {
            log.warn("init: could not create wlr foreign-toplevel manager: {}", .{err});
            break :blk null;
        };
        server.output_management = @import("../output_management.zig").Manager.create(server) catch |err| blk: {
            log.warn("init: could not create output-management manager: {}", .{err});
            break :blk null;
        };
        server.output_power = @import("../output_power.zig").Manager.create(server) catch |err| blk: {
            log.warn("init: could not create output-power manager: {}", .{err});
            break :blk null;
        };
        server.session_lock = @import("../session/client_lock.zig").Manager.create(server) catch |err| blk: {
            log.warn("init: could not create session-lock manager: {}", .{err});
            break :blk null;
        };
        server.security_context = wlr.SecurityContextManagerV1.create(server.wl_server) catch |err| blk: {
            log.warn("init: could not create security-context manager: {}", .{err});
            break :blk null;
        };
        if (server.security_context) |mgr| {
            mgr.events.destroy.add(&server.security_context_destroy);
            mgr.events.commit.add(&server.security_context_commit);
        }
    }
    if (!greeter) @import("../output/gamma.zig").init(server) catch return error.ExtraProtocolsCreateFailed;
    errdefer if (!greeter) server.set_gamma.link.remove();
    _ = Xwayland.create(server);

    const layer_shell = wlr.LayerShellV1.create(wl_server, 5) catch return error.CompositorCreateFailed;
    layer_shell.events.new_surface.add(&server.new_layer);
    server.backend.events.new_output.add(&server.new_output);
    if (server.session) |session| {
        session.events.active.add(&server.session_active);
        @import("../Keyboard.zig").refreshPromptSeat(server);
    }
    @import("../global_filter.zig").install(server);
}

/// Compositor window tabs, now removed, kept every app ID they saw in the
/// state directory. Nothing reads that list any more.
fn removeWindowTabApps(server: *Server) void {
    const gpa = @import("../main.zig").gpa;
    const dir = (@import("../window_sizes.zig").resolveStateDir(gpa, server.environ) catch return) orelse return;
    defer gpa.free(dir);
    inline for (.{ "window_tab_apps", "window_tab_apps.tmp" }) |name| {
        const path = std.fmt.allocPrint(gpa, "{s}/" ++ name, .{dir}) catch return;
        defer gpa.free(path);
        std.Io.Dir.cwd().deleteFile(server.io, path) catch {};
    }
}
