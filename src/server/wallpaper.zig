//! Server wallpaper and catalog loading, and icon wake.

const std = @import("std");
const Server = @import("../Server.zig");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const pixman = @import("pixman");
const sn = @import("../node.zig");
const ImageBuffer = @import("../ImageBuffer.zig");
const ui_theme = @import("ui").theme;
const wallpaper_load = @import("../wallpaper_load.zig");
const wallpapers = @import("../wallpapers.zig");
const startup = @import("../startup.zig");
const png = @import("../png.zig");
const log = std.log.scoped(.compositor);

/// Runs on the compositor thread, woken by `IconService`'s worker thread
/// finishing a decode (see `icon_service.zig`'s module comment). Does not
/// know or care which consumer wanted the icon that just became ready — it
/// rechecks live consumers. Chrome/taskbar memos and the menu's visible icon
/// IDs avoid repainting when nothing relevant changed, so touching them is safe and
/// avoids tracking per-request subscriber pointers into windows/panels that
/// could be destroyed before their icon arrives.
pub fn themeColorArgb(color: [4]f32) u32 {
    const a = std.math.clamp(color[3], 0, 1);
    const a8: u32 = @intFromFloat(@round(a * 255.0));
    const r8: u32 = @intFromFloat(@round(std.math.clamp(color[0] * a, 0, 1) * 255.0));
    const g8: u32 = @intFromFloat(@round(std.math.clamp(color[1] * a, 0, 1) * 255.0));
    const b8: u32 = @intFromFloat(@round(std.math.clamp(color[2] * a, 0, 1) * 255.0));
    return (a8 << 24) | (r8 << 16) | (g8 << 8) | b8;
}

/// The wallpaper on screen: uploaded once into a texture that every output's
/// background and the lock screen share, with no pixels kept in memory (the
/// decoded image was 6 MB for the default wallpaper and 33 MB for a 4K photo,
/// plus a texture per node, 2026-11-25). Nothing reads it back on the CPU.
pub const Wallpaper = struct {
    /// A texture buffer (`sn.Buffer.textureBuffer`); this holds one lock.
    buffer: *wlr.Buffer,
    /// Without alpha: hides what is below, as the decoded image's format said.
    opaque_image: bool,
    arctic_fog: bool = false,

    pub fn width(w: Wallpaper) i32 {
        return w.buffer.width;
    }

    pub fn height(w: Wallpaper) i32 {
        return w.buffer.height;
    }

    /// Shows it on `node`, `width` x `height` (its destination size). A
    /// texture buffer cannot tell whether it is opaque, so the node is told.
    pub fn attach(w: Wallpaper, node: *sn.Buffer, dest_width: i32, dest_height: i32) void {
        node.setBuffer(w.buffer);
        node.setDestSize(dest_width, dest_height);
        if (w.opaque_image and dest_width > 0 and dest_height > 0) {
            var region: pixman.Region32 = undefined;
            region.initRect(0, 0, @intCast(dest_width), @intCast(dest_height));
            defer region.deinit();
            node.setOpaqueRegion(&region);
        } else node.setOpaqueRegion(null);
    }

    /// Fills the box with a centered crop while preserving the aspect ratio.
    pub fn attachCover(w: Wallpaper, node: *sn.Buffer, box: wlr.Box) void {
        node.node.setPosition(box.x, box.y);
        w.attach(node, box.width, box.height);
        const image_width: f64 = @floatFromInt(w.width());
        const image_height: f64 = @floatFromInt(w.height());
        const dest_width: f64 = @floatFromInt(box.width);
        const dest_height: f64 = @floatFromInt(box.height);
        const scale = @max(dest_width / image_width, dest_height / image_height);
        const source_width = @min(dest_width / scale, image_width);
        const source_height = @min(dest_height / scale, image_height);
        node.setSourceBox(&.{
            .x = (image_width - source_width) / 2,
            .y = (image_height - source_height) / 2,
            .width = source_width,
            .height = source_height,
        });
    }

    pub fn release(w: Wallpaper) void {
        w.buffer.unlock();
    }

    pub fn fromDecoded(server: *Server, decoded: png.Image) ?Wallpaper {
        const image = ImageBuffer.createFromDecoded(decoded) catch |err| {
            log.warn("wallpaper upload: {}", .{err});
            decoded.deinit(@import("../main.zig").gpa);
            return null;
        };
        return fromImage(server, image);
    }

    /// Uploads `image` and drops it (freeing its pixels).
    pub fn fromImage(server: *Server, image: *ImageBuffer) ?Wallpaper {
        defer image.base.drop();
        const buffer = sn.Buffer.textureBuffer(server.renderer, &image.base) orelse {
            log.warn("wallpaper: could not upload a {d}x{d} image", .{ image.width, image.height });
            return null;
        };
        return .{ .buffer = buffer, .opaque_image = image.format == ImageBuffer.drm_format_xrgb8888 };
    }
};

fn applyDecodedWallpaper(server: *Server, decoded: png.Image, path: []const u8) void {
    var shown = Wallpaper.fromDecoded(server, decoded) orelse {
        startup.markWallpaperFailed();
        return;
    };
    shown.arctic_fog = isArcticMountains(server, path);
    const old = server.wallpaper;
    server.wallpaper = shown;
    var iterator = server.outputs.iterator(.forward);
    while (iterator.next()) |output| {
        output.replaceWallpaper(server.wallpaper.?);
    }
    server.world.panorama.syncWallpaper(server);
    if (old) |prev| prev.release();
}

fn isArcticMountains(server: *Server, path: []const u8) bool {
    if (server.greeter_mode or !std.mem.eql(u8, std.fs.path.basename(path), "arctic-mountains.webp")) return false;
    const allocator = @import("../main.zig").gpa;
    const dir = wallpapers.bundledDir(allocator, server.io) catch return false;
    defer allocator.free(dir);
    return std.mem.eql(u8, dir, std.fs.path.dirname(path) orelse "");
}

pub fn handleCatalogWake(fd: c_int, mask: wl.EventMask, server: *Server) c_int {
    _ = fd;
    _ = mask;
    if (!server.start_menu_catalog.drainCompletions()) return 0;
    // New entries usually come with icons (a package install, or a launcher
    // sync such as arch-run's linking them into ~/.local/share/icons before
    // moving the entries in), which the cached theme index has not seen.
    server.iconRefreshInstalled();
    if (server.input.open_control_center) |cc| cc.refresh();
    var iterator = server.outputs.iterator(.forward);
    while (iterator.next()) |output| {
        output.dock.invalidate();
        if (output.start_menu) |start_menu| start_menu.refreshCatalog();
    }
    server.startup_warmup.onCatalogReady(server);
    if (server.ipc) |ipc| ipc.wait_mgr.checkAll();
    return 0;
}

/// Loads `[compositor] wallpaper` unless it is already shown or loading.
/// The current wallpaper stays until the new one has decoded.
pub fn reloadWallpaper(server: *Server) void {
    server.loadWallpaper(0);
}

pub fn saveLoginTheme(server: *Server) void {
    if (server.greeter_mode) return;
    const dir = server.login_appearance_dir orelse return;
    @import("../session/login_appearance.zig").saveTheme(@import("../main.zig").gpa, dir, ui_theme.global) catch |err| {
        log.warn("could not save login appearance: {s}", .{@errorName(err)});
    };
}

/// The greeter's copy of the HDR outputs, so it sends the signal the session
/// will and logging in switches nothing.
pub fn saveLoginHdr(server: *Server) void {
    if (server.greeter_mode) return;
    const dir = server.login_appearance_dir orelse return;
    @import("../session/login_appearance.zig").saveHdr(@import("../main.zig").gpa, dir, server.config.outputs) catch |err| {
        log.warn("could not save login HDR settings: {s}", .{@errorName(err)});
    };
}

pub fn loadWallpaper(server: *Server, delay_ns: u64) void {
    const gpa = @import("../main.zig").gpa;
    const path = @import("../config_runtime/theme_pack.zig").wallpaperPath(server, gpa) catch |err| {
        log.warn("wallpaper '{s}': {}", .{ server.config.compositor.wallpaper, err });
        return;
    };
    if (server.wallpaper_source) |current| {
        if (std.mem.eql(u8, current, path) and !server.wallpaper_failed) {
            gpa.free(path);
            return;
        }
        gpa.free(current);
    }
    server.wallpaper_source = path;
    server.stopWallpaperLoad();

    // A missing or broken choice falls back to the bundled image.
    const default = wallpapers.resolve(gpa, server.io, "") catch null;
    defer if (default) |value| gpa.free(value);
    var candidates: [2][]const u8 = .{ path, undefined };
    var count: usize = 1;
    if (default) |value| {
        if (!std.mem.eql(u8, value, path)) {
            candidates[1] = value;
            count = 2;
        }
    }
    const loader = wallpaper_load.Loader.start(gpa, server.io, candidates[0..count], .{ .delay_ns = delay_ns, .login_appearance_dir = server.login_appearance_dir }) catch |err| {
        server.wallpaper_failed = true;
        log.warn("wallpaper decode worker failed: {}", .{err});
        server.forgetWallpaperSource();
        return;
    };
    server.wallpaper_failed = false;
    server.wallpaper_loader = loader;
    startup.markWallpaperDecoding();
    server.wallpaper_wake_source = server.wl_server.getEventLoop().addFd(*Server, loader.wakeFd(), .{ .readable = true }, handleWallpaperWake, server) catch |err| {
        server.wallpaper_failed = true;
        log.warn("could not register wallpaper wake fd: {}", .{err});
        server.stopWallpaperLoad();
        server.forgetWallpaperSource();
        return;
    };
}

pub fn stopWallpaperLoad(server: *Server) void {
    if (server.wallpaper_wake_source) |source| source.remove();
    server.wallpaper_wake_source = null;
    if (server.wallpaper_loader) |loader| loader.deinit();
    server.wallpaper_loader = null;
}

pub fn forgetWallpaperSource(server: *Server) void {
    if (server.wallpaper_source) |path| @import("../main.zig").gpa.free(path);
    server.wallpaper_source = null;
}

pub fn handleWallpaperWake(fd: c_int, mask: wl.EventMask, server: *Server) c_int {
    _ = fd;
    _ = mask;
    const gpa = @import("../main.zig").gpa;
    const loader = server.wallpaper_loader orelse return 0;
    if (loader.take()) |result| {
        startup.markWallpaperDecoded(loader.decode_ns);
        if (server.wallpaper_displayed_path) |path| gpa.free(path);
        server.wallpaper_displayed_path = gpa.dupe(u8, loader.paths[result.path_index]) catch null;
        server.wallpaper_failed = result.path_index != 0;
        applyDecodedWallpaper(server, result.image, loader.paths[result.path_index]);
        if (server.wallpaper_thumb) |old| old.deinit(gpa);
        server.wallpaper_thumb = result.thumb;
    } else if (loader.takeFailed()) {
        server.wallpaper_failed = true;
        // Later failures keep the wallpaper already on screen.
        if (startup.marks.wallpaper_state != .presented) startup.markWallpaperFailed();
        server.forgetWallpaperSource();
    } else return 0;
    // Removing the source from its own callback is safe; the worker is done.
    server.stopWallpaperLoad();
    server.reveal.onWallpaper();
    if (server.input.open_control_center) |cc| cc.refresh();
    if (server.ipc) |ipc| ipc.wait_mgr.checkAll();
    return 0;
}

pub fn handleIconWake(fd: c_int, mask: wl.EventMask, server: *Server) c_int {
    _ = fd;
    _ = mask;
    const service = server.icon_service orelse return 0;
    service.drainCompletions();

    const now = @import("../Toplevel.zig").nowMs();
    var toplevel_it = server.world.toplevels.iterator(.forward);
    while (toplevel_it.next()) |toplevel| {
        toplevel.syncChrome(false, now) catch |err| {
            log.warn("handleIconWake: syncChrome failed: {}", .{err});
        };
    }

    var output_it = server.outputs.iterator(.forward);
    while (output_it.next()) |output| {
        if (output.taskbar) |bar| bar.notifyToplevelsChanged();
        output.dock.invalidate();
        if (output.start_menu) |start_menu| start_menu.iconsReady();
        if (output.volume_popup) |popup| popup.requestPaint();
    }
    if (server.notifications) |mgr| mgr.iconsReady();
    server.input.window_menu.iconsReady();
    if (server.input.open_control_center) |cc| @import("../control_center/sections/appearance.zig").iconsReady(&cc.appearance);
    if (server.tray) |tray| tray.changed();
    server.scheduleFrames();
    return 0;
}
