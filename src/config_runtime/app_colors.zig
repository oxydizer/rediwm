//! One compositor-owned exporter for manual snapshots and automatic following.
//! A burst of edits retains only the latest palette; closing Settings never
//! cancels synchronization. An unchanged palette performs no filesystem work.
const std = @import("std");
const Server = @import("../Server.zig");
const wl = @import("wayland").server.wl;
const app = @import("config").app_theme;
const worker = @import("app_theme.zig");
const theme = @import("ui").theme;

pub const State = struct {
    job: ?*worker.Job = null,
    source: ?*wl.EventSource = null,
    pending: bool = false,
    action: ?worker.Action = null,
    result: ?worker.Result = null,
    failure: ?anyerror = null,
    palette: ?app.Palette = null,
    /// The preference the last follow export chose Chromium's Qt colors for.
    exported_dark: ?bool = null,
    gtk_slot: ?u1 = null,
    qt_styles: worker.QtStyles = .{},
    /// The dialog button order must be written once the running job ends.
    dialog_pending: bool = false,
    gtk_window_controls_pending: bool = false,

    pub fn deinit(self: *State) void {
        if (self.source) |source| source.remove();
        if (self.job) |job| job.deinit();
        self.qt_styles.deinit();
        self.* = .{};
    }
};

pub fn gtkTheme(server: *Server) ?[]const u8 {
    if (server.greeter_mode or !server.config.compositor.follow_app_colors) return null;
    return if (server.app_colors.gtk_slot) |slot| app.follow.name(slot) else null;
}

/// `dark_mode` also picks the Chromium colors exported while following
/// (`app.browserPalette`), so a change to it exports again.
pub fn sync(server: *Server) void {
    const state = &server.app_colors;
    // Unsaved: `endPreview` syncs what is kept.
    if (server.settings_preview != null) return;
    if (server.greeter_mode or !server.config.compositor.follow_app_colors) {
        state.pending = false;
        state.palette = null;
        state.exported_dark = null;
        return;
    }
    if (state.job != null) {
        state.pending = true;
        return;
    }
    const palette = app.Palette.fromTheme(theme.global);
    if (state.palette) |last| {
        const same_dark = state.exported_dark == null or state.exported_dark.? == server.config.compositor.dark_mode;
        if (state.failure == null and same_dark and std.meta.eql(last, palette)) return;
    }
    start(server, .follow) catch |err| fail(server, err);
}

/// Writes `dialog_button_order` for Qt and GTK 3 apps
/// (`config.app_dialog_order`) on the same serialized worker, so it never
/// races a color export over qt5ct/qt6ct.conf.
pub fn syncDialogOrder(server: *Server) void {
    if (server.greeter_mode) return;
    const state = &server.app_colors;
    if (state.job != null) {
        state.dialog_pending = true;
        return;
    }
    launch(server, .dialog_order) catch |err| std.log.warn("dialog button order export failed: {}", .{err});
}

fn mayWriteGtkWindowControls(server: *Server) bool {
    const session = @import("../session/launch_policy.zig");
    // The backend's seat session is the proof that we own a real display.
    // Activation publication is a separate lease and may be disabled,
    // including on a direct DRM launch from a TTY.
    return !server.greeter_mode and server.session != null and
        !session.isNested(session.viewFromEnviron(server.environ));
}

pub fn syncGtkWindowControls(server: *Server) void {
    if (!mayWriteGtkWindowControls(server)) return;
    const state = &server.app_colors;
    if (state.job != null) {
        state.gtk_window_controls_pending = true;
        return;
    }
    launch(server, .gtk_window_controls) catch |err| std.log.warn("GTK window controls update failed: {}", .{err});
}

/// Called after the render loop and after joining the settings worker. A
/// normal logout leaves the user's original desktop preference in place.
pub fn restoreGtkWindowControls(server: *Server) void {
    if (!mayWriteGtkWindowControls(server)) return;
    const allocator = std.heap.c_allocator;
    const home = app.configHome(allocator, server.environ) catch return;
    defer allocator.free(home);
    @import("../settings_bridge.zig").apply(server.io, home, false) catch |err|
        std.log.warn("GTK window controls restore failed: {}", .{err});
}

fn launch(server: *Server, action: worker.Action) !void {
    const state = &server.app_colors;
    if (state.job != null) return error.AppColorsBusy;
    const job = try worker.Job.create(server.io, server.environ, action, app.Palette.fromTheme(theme.global), server.config.compositor.dark_mode, .{ state.qt_styles.qt5, state.qt_styles.qt6 }, server.config.compositor.dialog_button_order, server.config.compositor.window_controls == .border);
    errdefer job.deinit();
    const source = try server.wl_server.getEventLoop().addFd(*Server, job.fd, .{ .readable = true }, ready, server);
    errdefer source.remove();
    try job.start();
    state.job = job;
    state.source = source;
}

pub fn start(server: *Server, action: worker.Action) !void {
    if (server.greeter_mode) return error.GreeterMode;
    const state = &server.app_colors;
    try launch(server, action);
    state.action = action;
    state.failure = null;
    state.result = null;
    refresh(server);
}

pub fn fail(server: *Server, err: anyerror) void {
    server.app_colors.failure = err;
    std.log.warn("app colors export failed: {}", .{err});
    refresh(server);
}

fn refresh(server: *Server) void {
    server.settingsChanged();
}

fn ready(_: c_int, _: wl.EventMask, server: *Server) c_int {
    const state = &server.app_colors;
    const job = state.job orelse return 0;
    state.source.?.remove();
    state.source = null;
    state.job = null;
    job.join();
    defer job.deinit();
    const order_written = job.action != .gtk_window_controls and job.dialog_order == server.config.compositor.dialog_button_order;
    const gtk_written = job.action == .gtk_window_controls and job.border_controls == (server.config.compositor.window_controls == .border);
    defer runPending(server, order_written, gtk_written);
    if (job.action == .dialog_order or job.action == .gtk_window_controls) {
        if (job.result) |_| {} else |err| std.log.warn("{s} update failed: {}", .{ @tagName(job.action), err });
        return 0;
    }
    if (job.result) |result| {
        state.result = result;
        if (result.qt_error == null and (result.support.qt5 or result.support.qt6)) server.qt_app_colors = true;
        if (result.gtk_slot) |slot| {
            const changed = state.gtk_slot == null or state.gtk_slot.? != slot;
            state.gtk_slot = slot;
            state.palette = job.palette;
            state.exported_dark = if (result.qt_error == null and (result.support.qt5 or result.support.qt6)) job.dark else null;
            if (changed) @import("../session/settings_portal.zig").emitGtkTheme(server);
        } else {
            state.palette = null;
            state.exported_dark = null;
        }
    } else |err| fail(server, err);
    refresh(server);
    return 0;
}

fn runPending(server: *Server, order_written: bool, gtk_written: bool) void {
    const state = &server.app_colors;
    const pending = state.pending;
    const dialog = state.dialog_pending and !order_written;
    const gtk = state.gtk_window_controls_pending and !gtk_written;
    state.pending = false;
    state.dialog_pending = false;
    state.gtk_window_controls_pending = false;
    if (pending) sync(server);
    if (dialog) syncDialogOrder(server);
    if (gtk) syncGtkWindowControls(server);
}
