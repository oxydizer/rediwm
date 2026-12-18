//! Wayland client lifecycle, buffer presentation, decoration negotiation and input loop for rediwm-pdf.
const std = @import("std");
const platform = @import("platform");
const ClientCursor = @import("ui").client_cursor;
const Inspection = @import("ui").client_inspection;
const Outputs = @import("app_kit").Outputs;
const BufferPool = @import("app_kit").window_buffer.Pool;
const wl = @import("wayland").client.wl;
const xdg = @import("wayland").client.xdg;
const zxdg = @import("wayland").client.zxdg;
const c = @import("c.zig");
const app_mod = @import("app.zig");
const key_repeat = @import("ui").key_repeat;
const ui_theme = @import("ui").theme;
const anim = @import("ui").anim;
const app_settings = @import("app_kit").settings;
const shell_ui = @import("ui").cairo;
const shell_text = @import("ui").text;
const client_window = @import("client_window.zig");
const client_input = @import("client_input.zig");
const client_render = @import("client_render.zig");
const client_print = @import("client_print.zig");

// `sandbox.c` calls the exported syscall policy.
comptime {
    _ = @import("syscall_policy.zig");
}

const a = std.heap.c_allocator;

pub const CSD_TITLEBAR_H: i32 = 32;

const DecorationMode = enum { unknown, client_side, server_side };

pub const Client = struct {
    display: *wl.Display,
    compositor: ?*wl.Compositor = null,
    shm: ?*wl.Shm = null,
    outputs: Outputs = .{},
    inspection: Inspection = .{},
    scale: i32 = 1,
    seat: ?*wl.Seat = null,
    pointer: ?*wl.Pointer = null,
    axis_source: wl.Pointer.AxisSource = .wheel,
    finger_navigation: @import("ui").trackpad_navigation.Gesture = .{},
    keyboard: ?*wl.Keyboard = null,
    keyboard_focused: bool = false,
    input_serial: u32 = 0,
    wm_base: ?*xdg.WmBase = null,
    activation: ?*xdg.ActivationV1 = null,
    decoration_manager: ?*zxdg.DecorationManagerV1 = null,
    data_manager: ?*wl.DataDeviceManager = null,
    data_device: ?*wl.DataDevice = null,
    clipboard_source: ?*ClipboardSource = null,
    surface: *wl.Surface = undefined,
    xdg_surface: *xdg.Surface = undefined,
    xdg_toplevel: *xdg.Toplevel = undefined,
    decoration: ?*zxdg.ToplevelDecorationV1 = null,
    decoration_mode: DecorationMode = .unknown,
    pointer_x: f64 = 0,
    pointer_y: f64 = 0,
    cursor: *ClientCursor,
    inside: bool = false,
    configured: bool = false,
    running: bool = true,
    buffers: BufferPool = .{ .name = "rediwm-pdf" },
    applied_scale: i32 = 0,
    /// Pending `wl_surface.frame` callback of the last commit. Glow-only
    /// frames wait for it, so they follow the display, not the pointer rate.
    frame_callback: ?*wl.Callback = null,
    xkb_context: ?*c.api.xkb_context = null,
    xkb_state: ?*c.api.xkb_state = null,
    key_repeat: key_repeat.KeyRepeat = .{},
    compose: @import("ui").compose.Compose = .{},
    /// LC_CTYPE of the session; picks the Compose table (´+c is ç in pt_BR).
    locale: []const u8 = "",
    /// Socket to the unsandboxed print helper, or -1 without one.
    print_fd: c_int = -1,
    app: app_mod.App,

    pub const registryEvent = client_window.registryEvent;
    const surfaceEvent = client_window.surfaceEvent;
    pub const recomputeScale = client_window.recomputeScale;
    const xdgSurfaceEvent = client_window.xdgSurfaceEvent;
    pub const wantsCsd = client_window.wantsCsd;
    pub const titlebarHeight = client_window.titlebarHeight;
    const decorationEvent = client_window.decorationEvent;
    const xdgToplevelEvent = client_window.xdgToplevelEvent;

    pub const pointerEvent = client_input.pointerEvent;
    pub const updateCursor = client_input.updateCursor;
    pub const handlePointerMotion = client_input.handlePointerMotion;
    pub const handlePointerButton = client_input.handlePointerButton;
    pub const handleTitlebarClick = client_input.handleTitlebarClick;
    pub const deliverKey = client_input.deliverKey;
    pub const appRepeats = client_input.appRepeats;
    const repeatDue = client_input.repeatDue;
    pub const keyboardEvent = client_input.keyboardEvent;
    pub const setCursor = client_input.setCursor;

    pub const render = client_render.render;
    pub const renderTitlebar = client_render.renderTitlebar;

    const requestPrint = client_print.requestPrint;
    const readPrintReplies = client_print.readPrintReplies;
    pub const closePrint = client_print.closePrint;
    const publishClipboard = client_print.publishClipboard;
};

pub const ClipboardSource = struct {
    client: *Client,
    proxy: *wl.DataSource,
    text: [:0]const u8,

    pub fn destroy(self: *ClipboardSource) void {
        self.proxy.destroy();
        a.free(self.text);
        a.destroy(self);
    }

    pub fn event(proxy: *wl.DataSource, ev: wl.DataSource.Event, self: *ClipboardSource) void {
        switch (ev) {
            .send => |send| {
                defer _ = c.api.close(send.fd);
                _ = c.api.write(send.fd, self.text.ptr, self.text.len);
            },
            .cancelled => {
                if (self.client.clipboard_source == self) {
                    self.client.clipboard_source = null;
                }
                self.destroy();
            },
            else => {},
        }
        _ = proxy;
    }
};

pub fn dataDeviceEvent(_: *wl.DataDevice, _: wl.DataDevice.Event, _: *Client) void {}

pub fn run(init: std.process.Init.Minimal) !void {
    platform.process.ignoreBrokenPipes();
    const args = init.args.vector;

    if (args.len >= 2 and (std.mem.eql(u8, std.mem.span(args[1]), "--help") or std.mem.eql(u8, std.mem.span(args[1]), "-h"))) {
        std.debug.print(
            \\Usage: rediwm-pdf [--] FILE
            \\
            \\A sandboxed Wayland PDF viewer; one document per process.
            \\Open another document from Files to start a new viewer.
            \\
            \\Controls:
            \\  Wheel/Arrows: Scroll document
            \\  Ctrl+Wheel / +/-: Zoom in/out
            \\  0 / 9: Fit width / Fit page
            \\  R: Rotate 90° clockwise
            \\  Ctrl+L: Jump to page
            \\  Ctrl+P: Print
            \\  PageUp / PageDown / Space: Move viewport
            \\  Home / End: First / Last page
            \\  Ctrl+W / Esc: Close window / dialog
            \\
        , .{});
        return;
    }

    if (args.len >= 2 and std.mem.eql(u8, std.mem.span(args[1]), "--version")) {
        std.debug.print("rediwm-pdf 0.1.0\n", .{});
        return;
    }

    var i: usize = 1;
    if (args.len >= 2 and std.mem.eql(u8, std.mem.span(args[1]), "--")) i = 2;
    if (args.len != i + 1) {
        std.log.err("usage: rediwm-pdf [--] FILE; open another PDF from Files", .{});
        return error.ExpectedDocument;
    }
    const raw = std.mem.span(args[i]);
    const initial_path = try a.dupeSentinel(u8, raw, 0);
    defer a.free(initial_path);
    const document_fd = c.rediwm_pdf_open_document(initial_path.ptr);
    if (document_fd < 0) return error.CannotOpenRegularFile;
    defer _ = c.api.close(document_fd);
    // Printing needs the session bus, which the sandbox denies: fork the
    // helper now, while this process is unsandboxed and single-threaded.
    const print_fd = c.rediwm_pdf_print_start(document_fd, initial_path.ptr);
    if (print_fd < 0) std.log.warn("print helper unavailable; printing is disabled", .{});
    const force_csd = init.environ.getPosix("REDIWM_PDF_FORCE_CSD") != null;
    // Read before the sandbox closes the filesystem.
    if (app_settings.Settings.init(a, init.environ)) |initial| {
        var settings = initial;
        defer settings.deinit(a);
        if (settings.poll(a, std.Io.Threaded.global_single_threaded.io())) |update| update.apply();
        anim.applySettings(settings.animations);
    } else |_| {}
    defer app_settings.deinitTheme();
    // Open the selected faces now: user-installed fonts can live outside
    // the system font directories the sandbox permits.
    for ([_]shell_text.Font{ .manrope, .manrope_bold }) |font| {
        shell_text.warmGlyphs(font, shell_ui.textSize(), 1, "") catch {};
    }

    // The Compose table for dead keys is a file read; the first dead key
    // would come after the sandbox closed the filesystem.
    const locale = @import("ui").compose.localeFromEnviron(init.environ);
    @import("ui").compose.preload(locale);

    var cursor: ClientCursor = .{};
    const display = try @import("connection.zig").connect(&cursor);
    defer display.disconnect();
    defer cursor.deinit();
    cursor.preload(&.{ "default", "pointer", "text" });
    if (c.rediwm_pdf_sandbox_enter(document_fd, display.getFd(), print_fd) != 0) {
        std.log.err("required PDF sandbox could not be installed; refusing to parse the document", .{});
        return error.SandboxUnavailable;
    }

    var self = Client{
        .display = display,
        .cursor = &cursor,
        .print_fd = print_fd,
        .app = try app_mod.App.init(initial_path, document_fd),
        .locale = locale,
    };
    defer self.compose.deinit();
    defer self.closePrint();
    defer self.app.deinit();
    defer self.buffers.deinit();
    defer if (self.frame_callback) |callback| callback.destroy();

    const registry = try display.getRegistry();
    defer registry.destroy();
    self.outputs.onChange(*Client, &self, Client.recomputeScale);
    registry.setListener(*Client, Client.registryEvent, &self);

    if (display.roundtrip() != .SUCCESS) return error.DisplayFailed;
    if (self.compositor == null or self.shm == null or self.wm_base == null) {
        return error.MissingWaylandGlobals;
    }
    self.buffers.shm = self.shm.?;

    // Logical output sizes, for the first window size.
    if (self.outputs.manager != null and display.roundtrip() != .SUCCESS) return error.DisplayFailed;

    self.surface = try self.compositor.?.createSurface();
    defer self.surface.destroy();
    self.surface.setListener(*Client, Client.surfaceEvent, &self);
    self.inspection.attach(self.surface, &self, onInspection);
    defer self.inspection.deinit();

    try self.cursor.createFallback(self.compositor.?, self.shm.?);

    self.xdg_surface = try self.wm_base.?.getXdgSurface(self.surface);
    defer self.xdg_surface.destroy();
    self.xdg_surface.setListener(*Client, Client.xdgSurfaceEvent, &self);

    self.xdg_toplevel = try self.xdg_surface.getToplevel();
    defer self.xdg_toplevel.destroy();
    self.xdg_toplevel.setListener(*Client, Client.xdgToplevelEvent, &self);

    self.xdg_toplevel.setAppId("rediwm-pdf");
    self.xdg_toplevel.setTitle(self.app.getTitle());
    self.xdg_toplevel.setMinSize(480, 320 + CSD_TITLEBAR_H);

    if (self.decoration_manager) |mgr| {
        if (!force_csd) {
            self.decoration = mgr.getToplevelDecoration(self.xdg_toplevel) catch null;
            if (self.decoration) |dec| {
                dec.setListener(*Client, Client.decorationEvent, &self);
                dec.setMode(.server_side);
            }
        }
    }
    defer if (self.decoration) |dec| dec.destroy();

    self.surface.commit();

    try runLoop(&self);
}

fn onInspection(ctx: *anyopaque, serial: u32, _: u32, _: u32) void {
    const self: *Client = @ptrCast(@alignCast(ctx));
    const app = &self.app;
    const toolbar = app.toolbarRect();
    const titlebar_y: f64 = @floatFromInt(self.titlebarHeight());
    var controls: [app_mod.toolbar_buttons.len]Inspection.Control = undefined;
    var count: usize = 0;
    for (app_mod.toolbar_buttons) |button| {
        const rect = button.rect();
        const visible_width = @min(rect.w, toolbar.w - rect.x);
        if (visible_width <= 0) continue;
        controls[count] = .{
            .id = @tagName(button.act),
            .rect = .{ .x = rect.x, .y = titlebar_y + rect.y, .w = visible_width, .h = rect.h },
            .enabled = app.dialog == .none and switch (button.act) {
                .prev_page => app.current_page > 0,
                .next_page => app.current_page + 1 < app.n_pages,
                .print => app.n_pages > 0 and !app.loading,
                else => true,
            },
        };
        count += 1;
    }
    const viewport = app.canvasArea();
    const snapshot: Inspection.Snapshot = .{
        .width = app.w,
        .height = app.h + self.titlebarHeight(),
        .scale = self.scale,
        .folder = "",
        .list_view = false,
        .location_field = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
        .toolbar = controls[0..count],
        .breadcrumbs = &.{},
        .sidebar_rows = &.{},
        .viewport = .{ .x = viewport.x, .y = titlebar_y + viewport.y, .w = viewport.w, .h = viewport.h },
        .entries = &.{},
        .entries_offset = 0,
        .entries_total = 0,
    };
    _ = self.inspection.answer(serial, &snapshot, a);
}

fn fieldTraceFocus(self: *const Client) app_mod.Focus {
    if (!self.configured or !self.keyboard_focused or self.keyboard == null or
        !app_settings.textFieldFocusTrace() or !anim.enabled() or anim.reducedMotion()) return .none;
    return switch (self.app.focus) {
        .password => if (self.app.dialog == .password) .password else .none,
        .page_number => if (self.app.dialog == .none) .page_number else .none,
        .search => if (self.app.dialog == .none and self.app.search_open) .search else .none,
        .none => .none,
    };
}

fn stepFieldTrace(self: *Client, now: i64) void {
    const focus = fieldTraceFocus(self);
    const phase = if (focus != .none) anim.outlinePhase(now) else null;
    const previous = self.app.trace_focus;
    if (focus == previous and phase == self.app.trace_phase) return;
    self.app.trace_focus = focus;
    self.app.trace_phase = phase;
    if (previous != focus) {
        if (self.app.traceRect(previous)) |r| self.app.pointer_damage.add(.around(r.x, r.y, r.w, r.h));
    }
    if (self.app.traceRect(focus)) |r| self.app.pointer_damage.add(.around(r.x, r.y, r.w, r.h));
}

fn runLoop(self: *Client) !void {
    const display = self.display;
    while (self.running) {
        self.app.sync();
        if (self.app.clipboard_request) {
            self.publishClipboard();
        }
        if (self.app.print_request) self.requestPrint();
        if (self.app.closed) {
            self.running = false;
            break;
        }

        if (self.app.title_changed) {
            self.xdg_toplevel.setTitle(self.app.getTitle());
            self.app.title_changed = false;
        }

        const paint_now = key_repeat.nowMs();
        self.app.stepBar(paint_now);
        stepFieldTrace(self, paint_now);
        try self.render();

        while (!display.prepareRead()) {
            if (display.dispatchPending() != .SUCCESS) return error.DisplayFailed;
        }
        if (!self.running) {
            display.cancelRead();
            break;
        }

        const now = key_repeat.nowMs();
        const repeat_wait: c_int = if (self.key_repeat.timeoutMs(now)) |wait| @intCast(@min(wait, 60_000)) else -1;
        var timeout = self.cursor.pollTimeout(now, repeat_wait);
        const flushed = display.flush();
        if (flushed != .SUCCESS and flushed != .AGAIN) {
            display.cancelRead();
            return error.DisplayFailed;
        }

        var fds = [_]c.api.struct_pollfd{
            .{ .fd = display.getFd(), .events = @intCast(c.api.POLLIN | @as(c_int, if (flushed == .AGAIN) c.api.POLLOUT else 0)), .revents = 0 },
            .{ .fd = self.app.worker.fds[0], .events = c.api.POLLIN, .revents = 0 },
            // poll ignores a negative fd.
            .{ .fd = self.print_fd, .events = c.api.POLLIN, .revents = 0 },
        };
        if (self.app.barTimeout(now)) |wait| timeout = if (timeout < 0) @intCast(wait) else @min(timeout, @as(c_int, @intCast(wait)));
        if (fieldTraceFocus(self) != .none) {
            const wait: c_int = @intCast(anim.outline_tick_ms - @mod(now, anim.outline_tick_ms));
            timeout = if (timeout < 0) wait else @min(timeout, wait);
        } else if (self.app.trace_phase != null) timeout = 0;
        const result = c.api.poll(&fds, fds.len, timeout);
        if (result > 0 and (fds[0].revents & c.api.POLLIN != 0)) {
            if (display.readEvents() != .SUCCESS) return error.DisplayFailed;
        } else {
            display.cancelRead();
        }
        if ((fds[0].revents & (c.api.POLLERR | c.api.POLLHUP)) != 0) return error.DisplayFailed;
        if (fds[2].revents != 0) self.readPrintReplies();
        if (display.dispatchPending() != .SUCCESS) return error.DisplayFailed;
        self.repeatDue();
    }

    if (self.clipboard_source) |clipboard_source| clipboard_source.destroy();
    if (self.data_device) |data_device| data_device.release();

    self.outputs.deinit();
    if (self.xkb_state) |state| c.api.xkb_state_unref(state);
    if (self.xkb_context) |context| c.api.xkb_context_unref(context);
}
